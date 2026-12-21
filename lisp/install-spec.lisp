(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Declarative Install Specification (ADR-009)
;;;
;;; Pure-data v1 install-spec reader, validator, and deterministic install
;;; planner. Planning is 100% pure (zero destructive disk side effects) and
;;; enforces hard safety guards before anything touches a block device.
;;; ---------------------------------------------------------------------------

(define-condition install-spec-error (error)
  ((message :initarg :message :reader install-spec-error-message :initform ""))
  (:report (lambda (condition stream)
             (format stream "Install spec error: ~A"
                     (install-spec-error-message condition))))
  (:documentation "Signaled when an install-spec is malformed, unsafe, or unsupported."))

(define-condition install-error (error)
  ((message :initarg :message :reader install-error-message :initform ""))
  (:report (lambda (condition stream)
             (format stream "Install error: ~A"
                     (install-error-message condition))))
  (:documentation "Signaled when install planning or execution fails or is refused for safety."))

(defun %ispec-error (control &rest args)
  (error 'install-spec-error :message (apply #'format nil control args)))

(defun %install-error (control &rest args)
  (error 'install-error :message (apply #'format nil control args)))

;;; ---------------------------------------------------------------------------
;;; Default v1 spec
;;; ---------------------------------------------------------------------------

(defun default-install-spec (&key (disk "/dev/vdb") (hostname "lilac-box") (profile :minimal))
  "Return a fresh v1 pure-data install-spec plist matching ADR-009."
  (let* ((hw-p (eq profile :hardware))
         (headless-p (eq profile :headless))
         (baremetal-p (or hw-p headless-p))
         (desktop-like-p (or hw-p (eq profile :desktop))))
    (list :version 1
          :target (list :disk disk
                        :wipe-mode :gpt-fresh
                        :esp-mib 512
                        :swap nil
                        :encryption nil)
          :storage (list :filesystem :btrfs
                         :mount-options "compress=zstd:1,noatime"
                         :subvolumes (append
                                      (list (list :name "@root"
                                                  :mount "/"
                                                  :snapshot-with :os)
                                            (list :name "@home"
                                                  :mount "/home"
                                                  :snapshot-with :home)
                                            (list :name "@var-log"
                                                  :mount "/var/log"
                                                  :snapshot-with :never)
                                            (list :name "@lilac-generations"
                                                  :mount "/var/lib/lilac"
                                                  :snapshot-with :never))
                                      (when headless-p
                                        (list (list :name "@containers"
                                                    :mount "/var/lib/containers"
                                                    :snapshot-with :never)
                                              (list :name "@srv"
                                                    :mount "/srv"
                                                    :snapshot-with :never))))
                         :generations (list :keep-os 5
                                            :keep-desktop 5
                                            :grace-seconds 15.0))
          :boot (list :firmware :uefi
                      :initrd :lilac-initrd
                      :kernel-cmdline-extra (if baremetal-p
                                                (list "console=tty0" "loglevel=3" "lilac.log_dev=/dev/tty3")
                                                (list "console=ttyS0,115200n8")))
          :source (list :kind :live-rootfs)
          :system (list :hostname hostname
                        :timezone "UTC"
                        :locale (if baremetal-p "en_US.UTF-8" "C.UTF-8")
                        :keymap "us"
                        :profile profile)
          :users (list (list :name "lilac"
                             :uid 1000
                             :groups (cond
                                       (desktop-like-p
                                        (list "wheel" "seat" "video" "input" "audio" "render"))
                                       (headless-p
                                        (list "wheel"))
                                       (t
                                        (list "wheel" "seat" "video" "input" "audio")))
                             :shell (cond
                                      (desktop-like-p "/usr/local/bin/glish")
                                      (headless-p "/bin/bash")
                                      (t "/bin/sh"))
                             :auth (list :method :dev-autologin)
                             :autologin-seat (not baremetal-p)))
          :network (list :mode :dhcp))))

;;; ---------------------------------------------------------------------------
;;; Strict pure-data reader (*read-eval* NIL, no reader macros or pkg qualifiers)
;;; ---------------------------------------------------------------------------

(defvar *install-spec-readtable*
  (let ((rt (copy-readtable nil)))
    (flet ((reject-macro (stream char)
             (declare (ignore stream))
             (%ispec-error "Disallowed reader macro ~S in install-spec" char)))
      (dolist (ch '(#\# #\' #\` #\,))
        (set-macro-character ch #'reject-macro nil rt)))
    rt)
  "Standard readtable stripped of #, ', `, and , for pure-data install specs.")

(defun %ispec-whitespace-char-p (ch)
  (or (char= ch #\Space) (char= ch #\Tab) (char= ch #\Newline)
      (char= ch #\Return) (char= ch #\Page) (char= ch #\Vt)))

(defun %ispec-control-char-p (ch)
  (let ((code (char-code ch)))
    (or (< code 32) (= code 127))))

(defun %ispec-numeric-token-p (tok)
  "True when TOK is a plain integer or decimal float literal."
  (let ((len (length tok))
        (i 0)
        (digits-before 0)
        (digits-after 0)
        (saw-dot nil))
    (when (zerop len)
      (return-from %ispec-numeric-token-p nil))
    (when (or (char= (char tok i) #\+) (char= (char tok i) #\-))
      (incf i))
    (loop while (and (< i len) (digit-char-p (char tok i)))
          do (incf digits-before)
             (incf i))
    (when (and (< i len) (char= (char tok i) #\.))
      (setf saw-dot t)
      (incf i)
      (loop while (and (< i len) (digit-char-p (char tok i)))
            do (incf digits-after)
               (incf i)))
    (when (and (zerop digits-before) (zerop digits-after))
      (return-from %ispec-numeric-token-p nil))
    (when (and saw-dot (zerop digits-after) (zerop digits-before))
      (return-from %ispec-numeric-token-p nil))
    (when (< i len)
      (let ((exp-ch (char tok i)))
        (unless (find exp-ch "eEdDfFsSlL")
          (return-from %ispec-numeric-token-p nil))
        (incf i)
        (when (and (< i len) (or (char= (char tok i) #\+) (char= (char tok i) #\-)))
          (incf i))
        (let ((exp-digits 0))
          (loop while (and (< i len) (digit-char-p (char tok i)))
                do (incf exp-digits)
                   (incf i))
          (when (zerop exp-digits)
            (return-from %ispec-numeric-token-p nil)))))
    (= i len)))

(defun %ispec-prescan-text (text)
  "Lexically reject reader macros, escapes, package qualifiers, and bare non-boolean
symbols outside strings and ; comments before READ touches any package."
  (unless (stringp text)
    (%ispec-error "Install spec input must be a string"))
  (let ((len (length text))
        (i 0))
    (loop while (< i len) do
      (let ((ch (char text i)))
        (cond
          ((%ispec-whitespace-char-p ch)
           (incf i))
          ;; ; line comment
          ((char= ch #\;)
           (loop while (and (< i len) (not (char= (char text i) #\Newline)))
                 do (incf i)))
          ;; Double-quoted string literal
          ((char= ch #\")
           (incf i)
           (let ((closed nil))
             (loop while (< i len) do
               (let ((c (char text i)))
                 (cond
                   ((char= c #\\)
                    (incf i 2)
                    (when (> i len)
                      (%ispec-error "Unterminated escape in string literal")))
                   ((char= c #\")
                    (setf closed t)
                    (incf i)
                    (return))
                   (t (incf i)))))
             (unless closed
               (%ispec-error "Unterminated string literal in install-spec"))))
          ;; List delimiters
          ((or (char= ch #\() (char= ch #\)))
           (incf i))
          ;; Disallowed syntax / reader macros / escapes
          ((find ch "#'`,|\\")
           (%ispec-error "Disallowed syntax character ~S in install-spec" ch))
          ;; Atom token
          (t
           (let ((start i))
             (loop while (and (< i len)
                              (let ((c (char text i)))
                                (not (or (%ispec-whitespace-char-p c)
                                         (find c "()\";#'`,|\\")))))
                   do (incf i))
             (when (< i len)
               (let ((stop (char text i)))
                 (when (find stop "#'`,|\\")
                   (%ispec-error "Disallowed syntax character ~S in install-spec" stop))))
             (let ((tok (subseq text start i)))
               (cond
                 ;; Keyword check: single leading colon, no internal colons
                 ((position #\: tok)
                  (unless (and (> (length tok) 1)
                               (char= (char tok 0) #\:)
                               (null (position #\: tok :start 1)))
                    (%ispec-error "Package qualifier or invalid colon token ~S is not allowed in install-spec"
                                  tok)))
                 ;; Booleans
                 ((or (string-equal tok "t") (string-equal tok "nil"))
                  t)
                 ;; Numbers
                 ((%ispec-numeric-token-p tok)
                  t)
                 ;; Reject dotted-pair dot and arbitrary bare symbols
                 (t
                  (%ispec-error "Disallowed symbol or token ~S in install-spec (only keywords, T, NIL, strings, numbers, and lists are permitted)"
                                tok)))))))))))

(defun %ispec-pure-data-p (value)
  "True when VALUE is pure data: keywords, booleans, strings, finite reals, and proper lists thereof."
  (let ((budget 8192))
    (labels ((walk (node)
               (when (<= (decf budget) 0)
                 (return-from %ispec-pure-data-p nil))
               (typecase node
                 ((or keyword boolean string integer) t)
                 (rational t)
                 (float (not (or (sb-ext:float-infinity-p node)
                                 (sb-ext:float-nan-p node))))
                 (cons (and (%proper-list-p node)
                            (every #'walk node)))
                 (t nil))))
      (walk value))))

;;; ---------------------------------------------------------------------------
;;; Field validators
;;; ---------------------------------------------------------------------------

(defun %ispec-plist-present-p (plist key)
  (not (eq (getf plist key :%ispec-absent%) :%ispec-absent%)))

(defun %ispec-require-plist (value label)
  (unless (and (listp value) (%proper-list-p value) (%plist-p value))
    (%ispec-error "~A must be a property list with unique keyword keys" label))
  value)

(defun %ispec-no-whitespace-or-ctrl-p (str)
  (and (stringp str)
       (plusp (length str))
       (notany (lambda (ch) (or (%ispec-whitespace-char-p ch) (%ispec-control-char-p ch))) str)))

(defun %ispec-no-ctrl-p (str)
  (and (stringp str)
       (plusp (length str))
       (notany #'%ispec-control-char-p str)))

(defun %ispec-valid-disk-path-p (disk)
  (and (%ispec-no-whitespace-or-ctrl-p disk)
       (> (length disk) 5)
       (string= disk "/dev/" :end1 5)
       (not (search ".." disk))
       (not (search "//" disk))
       (not (char= (char disk (1- (length disk))) #\/))
       (every (lambda (ch)
                (or (char<= #\a ch #\z)
                    (char<= #\A ch #\Z)
                    (char<= #\0 ch #\9)
                    (find ch "/_.-")))
              disk)))

(defun %ispec-valid-subvol-name-p (name)
  (and (stringp name)
       (<= 1 (length name) 128)
       (not (string= name "."))
       (not (string= name "@"))
       (not (find #\/ name))
       (not (search ".." name))
       (let ((first (char name 0)))
         (or (char= first #\@)
             (char<= #\a first #\z)
             (char<= #\A first #\Z)
             (char<= #\0 first #\9)
             (find first "_-")))
       (every (lambda (ch)
                (or (char<= #\a ch #\z)
                    (char<= #\A ch #\Z)
                    (char<= #\0 ch #\9)
                    (find ch "._-")))
              (if (char= (char name 0) #\@) (subseq name 1) name))))

(defun %ispec-valid-abs-path-p (path)
  (and (%ispec-no-whitespace-or-ctrl-p path)
       (char= (char path 0) #\/)
       (not (search ".." path))
       (not (search "//" path))
       (or (= (length path) 1)
           (not (char= (char path (1- (length path))) #\/)))))

(defun %ispec-valid-hostname-p (name)
  (and (stringp name)
       (<= 1 (length name) 63)
       (not (char= (char name 0) #\-))
       (not (char= (char name (1- (length name))) #\-))
       (every (lambda (ch)
                (or (char<= #\a ch #\z)
                    (char<= #\A ch #\Z)
                    (char<= #\0 ch #\9)
                    (char= ch #\-)))
              name)))

(defun %ispec-valid-username-p (name)
  (and (stringp name)
       (<= 1 (length name) 32)
       (let ((first (char name 0)))
         (or (char<= #\a first #\z) (char= first #\_)))
       (every (lambda (ch)
                (or (char<= #\a ch #\z)
                    (char<= #\0 ch #\9)
                    (char= ch #\_)
                    (char= ch #\-)))
              name)))

(defun %ispec-valid-uuid-p (str)
  (and (stringp str)
       (= (length str) 36)
       (loop for i from 0 below 36
             for ch = (char str i)
             always (if (member i '(8 13 18 23))
                        (char= ch #\-)
                        (digit-char-p ch 16)))))

;;; ---------------------------------------------------------------------------
;;; Full spec validator
;;; ---------------------------------------------------------------------------

(defun %ispec-validate-target (target)
  (%ispec-require-plist target ":target")
  (let ((disk (getf target :disk))
        (wipe-mode (getf target :wipe-mode))
        (esp-mib (if (%ispec-plist-present-p target :esp-mib) (getf target :esp-mib) 512))
        (swap (getf target :swap))
        (encryption (getf target :encryption)))
    (unless (%ispec-valid-disk-path-p disk)
      (%ispec-error "Invalid :target :disk ~S (must start with /dev/ and contain no .., whitespace, or control chars)"
                    disk))
    (unless (eq wipe-mode :gpt-fresh)
      (%ispec-error "Unsupported :target :wipe-mode ~S (v1 only supports :gpt-fresh)" wipe-mode))
    (unless (and (integerp esp-mib) (<= 128 esp-mib 8192))
      (%ispec-error "Invalid :target :esp-mib ~S (must be an integer between 128 and 8192)" esp-mib))
    (when swap
      (%ispec-error "Unsupported :target :swap ~S (v1 requires :swap nil)" swap))
    (when encryption
      (%ispec-error "Disk encryption (:target :encryption ~S) is not supported in install-spec v1 (must be nil)"
                    encryption))
    (list :disk disk
          :wipe-mode :gpt-fresh
          :esp-mib esp-mib
          :swap nil
          :encryption nil)))

(defun %ispec-validate-subvolumes (subvolumes)
  (unless (and (consp subvolumes) (%proper-list-p subvolumes))
    (%ispec-error ":storage :subvolumes must be a non-empty list of subvolume plists"))
  (let ((seen-names (make-hash-table :test #'equal))
        (seen-mounts (make-hash-table :test #'equal))
        (normalized nil))
    (dolist (entry subvolumes)
      (%ispec-require-plist entry "Subvolume entry")
      (let ((name (getf entry :name))
            (mount (getf entry :mount))
            (snap (if (%ispec-plist-present-p entry :snapshot-with)
                      (getf entry :snapshot-with)
                      :never)))
        (unless (%ispec-valid-subvol-name-p name)
          (%ispec-error "Invalid subvolume :name ~S (must start with @ or ASCII slug, no / or ..)" name))
        (when (string= name "@snapshots")
          (%ispec-error "Subvolume name \"@snapshots\" is reserved by the installer"))
        (when (gethash name seen-names)
          (%ispec-error "Duplicate subvolume :name ~S" name))
        (setf (gethash name seen-names) t)
        (unless (%ispec-valid-abs-path-p mount)
          (%ispec-error "Invalid subvolume :mount ~S (must be a clean absolute path)" mount))
        (when (gethash mount seen-mounts)
          (%ispec-error "Duplicate subvolume :mount ~S" mount))
        (setf (gethash mount seen-mounts) t)
        (unless (member snap '(:os :home :never) :test #'eq)
          (%ispec-error "Invalid :snapshot-with ~S for subvolume ~S (expected :os, :home, or :never)"
                        snap name))
        (push (list :name name :mount mount :snapshot-with snap) normalized)))
    ;; Enforce mandatory 4-way split (ADR-005 / ADR-009)
    (dolist (required '("/" "/home" "/var/log" "/var/lib/lilac"))
      (unless (gethash required seen-mounts)
        (%ispec-error ":storage :subvolumes is missing mandatory mount ~S (required to prevent monolithic OS rollback data loss)"
                      required)))
    (nreverse normalized)))

(defun %ispec-validate-storage (storage)
  (%ispec-require-plist storage ":storage")
  (let ((fs (getf storage :filesystem))
        (opts (if (%ispec-plist-present-p storage :mount-options)
                  (getf storage :mount-options)
                  "compress=zstd:1,noatime"))
        (subvols (%ispec-validate-subvolumes (getf storage :subvolumes)))
        (gens (getf storage :generations)))
    (unless (eq fs :btrfs)
      (%ispec-error "Unsupported :storage :filesystem ~S (v1 only supports :btrfs)" fs))
    (unless (%ispec-no-whitespace-or-ctrl-p opts)
      (%ispec-error "Invalid :storage :mount-options ~S (must be a non-empty string with no whitespace or control chars)"
                    opts))
    (let ((keep-os 5)
          (keep-desktop 5)
          (grace-seconds 15.0))
      (when gens
        (%ispec-require-plist gens ":storage :generations")
        (when (%ispec-plist-present-p gens :keep-os)
          (setf keep-os (getf gens :keep-os)))
        (when (%ispec-plist-present-p gens :keep-desktop)
          (setf keep-desktop (getf gens :keep-desktop)))
        (when (%ispec-plist-present-p gens :grace-seconds)
          (setf grace-seconds (getf gens :grace-seconds)))
        (unless (and (integerp keep-os) (>= keep-os 1))
          (%ispec-error "Invalid :storage :generations :keep-os ~S (must be integer >= 1)" keep-os))
        (unless (and (integerp keep-desktop) (>= keep-desktop 1))
          (%ispec-error "Invalid :storage :generations :keep-desktop ~S (must be integer >= 1)" keep-desktop))
        (unless (and (realp grace-seconds) (> grace-seconds 0))
          (%ispec-error "Invalid :storage :generations :grace-seconds ~S (must be positive real)" grace-seconds)))
      (list :filesystem :btrfs
            :mount-options opts
            :subvolumes subvols
            :generations (list :keep-os keep-os
                               :keep-desktop keep-desktop
                               :grace-seconds (float grace-seconds 1.0))))))

(defun %ispec-validate-boot (boot)
  (%ispec-require-plist boot ":boot")
  (let ((firmware (getf boot :firmware))
        (initrd (getf boot :initrd))
        (extra (getf boot :kernel-cmdline-extra)))
    (unless (eq firmware :uefi)
      (%ispec-error "Unsupported :boot :firmware ~S (v1 only supports :uefi)" firmware))
    (unless (eq initrd :lilac-initrd)
      (%ispec-error "Unsupported :boot :initrd ~S (v1 only supports :lilac-initrd)" initrd))
    (unless (%string-list-p extra)
      (%ispec-error ":boot :kernel-cmdline-extra must be a list of strings"))
    (dolist (arg extra)
      (unless (%ispec-no-ctrl-p arg)
        (%ispec-error "Invalid :boot :kernel-cmdline-extra entry ~S (must be non-empty with no newlines or control chars)"
                      arg)))
    (list :firmware :uefi
          :initrd :lilac-initrd
          :kernel-cmdline-extra (copy-list extra))))

(defun %ispec-validate-source (source)
  (%ispec-require-plist source ":source")
  (let ((kind (getf source :kind)))
    (unless (eq kind :live-rootfs)
      (%ispec-error "Unsupported :source :kind ~S (v1 only supports :live-rootfs)" kind))
    (list :kind :live-rootfs)))

(defun %ispec-validate-system (system)
  (%ispec-require-plist system ":system")
  (let ((hostname (getf system :hostname))
        (timezone (if (%ispec-plist-present-p system :timezone) (getf system :timezone) "UTC"))
        (locale (if (%ispec-plist-present-p system :locale) (getf system :locale) "C.UTF-8"))
        (keymap (if (%ispec-plist-present-p system :keymap) (getf system :keymap) "us"))
        (profile (getf system :profile)))
    (unless (%ispec-valid-hostname-p hostname)
      (%ispec-error "Invalid :system :hostname ~S (must match [a-zA-Z0-9-], 1..63 chars, no leading/trailing '-')"
                    hostname))
    (unless (and (%ispec-no-whitespace-or-ctrl-p timezone) (not (search ".." timezone)))
      (%ispec-error "Invalid :system :timezone ~S" timezone))
    (unless (%ispec-no-whitespace-or-ctrl-p locale)
      (%ispec-error "Invalid :system :locale ~S" locale))
    (unless (%ispec-no-whitespace-or-ctrl-p keymap)
      (%ispec-error "Invalid :system :keymap ~S" keymap))
    (unless (member profile '(:minimal :desktop :hardware :headless) :test #'eq)
      (%ispec-error "Invalid :system :profile ~S (expected :minimal, :desktop, :hardware, or :headless)" profile))
    (list :hostname hostname
          :timezone timezone
          :locale locale
          :keymap keymap
          :profile profile)))

(defun %ispec-validate-user (user seen-names seen-uids)
  (%ispec-require-plist user "User entry")
  (when (%ispec-plist-present-p user :password)
    (%ispec-error "Plaintext :password keys are forbidden in install-spec; use :auth (:method :password-hash|:ssh-keys|:dev-autologin)"))
  (let ((name (getf user :name))
        (uid (getf user :uid))
        (groups (getf user :groups))
        (shell (if (%ispec-plist-present-p user :shell) (getf user :shell) "/bin/sh"))
        (auth (getf user :auth))
        (autologin-seat (getf user :autologin-seat)))
    (unless (%ispec-valid-username-p name)
      (%ispec-error "Invalid user :name ~S (must match [a-z_][a-z0-9_-]*)" name))
    (when (gethash name seen-names)
      (%ispec-error "Duplicate user :name ~S" name))
    (setf (gethash name seen-names) t)
    (unless (and (integerp uid) (>= uid 1000) (<= uid 65533))
      (%ispec-error "Invalid :uid ~S for user ~S (must be an integer >= 1000)" uid name))
    (when (gethash uid seen-uids)
      (%ispec-error "Duplicate user :uid ~D" uid))
    (setf (gethash uid seen-uids) t)
    (unless (%string-list-p groups)
      (%ispec-error ":groups for user ~S must be a list of strings" name))
    (dolist (grp groups)
      (unless (%ispec-valid-username-p grp)
        (%ispec-error "Invalid group name ~S for user ~S" grp name)))
    (unless (%ispec-valid-abs-path-p shell)
      (%ispec-error "Invalid :shell ~S for user ~S" shell name))
    (%ispec-require-plist auth (format nil ":auth for user ~S" name))
    (when (%ispec-plist-present-p auth :password)
      (%ispec-error "Plaintext :password keys are forbidden inside :auth for user ~S" name))
    (let ((method (getf auth :method)))
      (unless (member method '(:dev-autologin :password-hash :ssh-keys) :test #'eq)
        (%ispec-error "Invalid :auth :method ~S for user ~S (expected :dev-autologin, :password-hash, or :ssh-keys)"
                      method name))
      (case method
        (:password-hash
         (let ((hash (getf auth :hash)))
           (unless (%ispec-no-whitespace-or-ctrl-p hash)
             (%ispec-error "User ~S with :password-hash requires a non-empty :hash string" name))))
        (:ssh-keys
         (let ((keys (getf auth :keys)))
           (unless (and (consp keys) (%string-list-p keys) (every #'%ispec-no-ctrl-p keys))
             (%ispec-error "User ~S with :ssh-keys requires a non-empty :keys list of strings" name))))))
    (unless (typep autologin-seat 'boolean)
      (%ispec-error ":autologin-seat for user ~S must be a boolean" name))
    (list :name name
          :uid uid
          :groups (copy-list groups)
          :shell shell
          :auth (copy-list auth)
          :autologin-seat autologin-seat)))

(defun %ispec-validate-users (users)
  (unless (and (listp users) (%proper-list-p users))
    (%ispec-error ":users must be a proper list of user plists"))
  (let ((seen-names (make-hash-table :test #'equal))
        (seen-uids (make-hash-table :test #'eql)))
    (mapcar (lambda (u) (%ispec-validate-user u seen-names seen-uids)) users)))

(defun %ispec-validate-network (network)
  (%ispec-require-plist network ":network")
  (let ((mode (getf network :mode)))
    (unless (member mode '(:dhcp :static) :test #'eq)
      (%ispec-error "Invalid :network :mode ~S (expected :dhcp or :static)" mode))
    (copy-list network)))

(defun validate-install-spec (spec)
  "Validate a pure-data v1 install-spec plist and return a normalized copy.
Signals INSTALL-SPEC-ERROR on any schema, safety, or v1 constraint violation."
  (unless (%ispec-pure-data-p spec)
    (%ispec-error "Install spec must consist solely of pure data"))
  (%ispec-require-plist spec "Install spec")
  (let ((version (getf spec :version)))
    (unless (eql version 1)
      (%ispec-error "Unsupported install-spec :version ~S (expected 1)" version)))
  (list :version 1
        :target (%ispec-validate-target (getf spec :target))
        :storage (%ispec-validate-storage (getf spec :storage))
        :boot (%ispec-validate-boot (getf spec :boot))
        :source (%ispec-validate-source (getf spec :source))
        :system (%ispec-validate-system (getf spec :system))
        :users (%ispec-validate-users (getf spec :users))
        :network (%ispec-validate-network (getf spec :network))))

(defun read-install-spec-string (text)
  "Parse TEXT as a strictly pure-data install-spec, validate it, and return the normalized plist."
  (%ispec-prescan-text text)
  (let ((form
          (handler-case
              (with-standard-io-syntax
                (let ((*read-eval* nil)
                      (*readtable* *install-spec-readtable*)
                      (*package* (find-package :cl-lblm)))
                  (with-input-from-string (in text)
                    (let* ((eof (gensym "EOF"))
                           (first-form (read in nil eof)))
                      (when (eq first-form eof)
                        (%ispec-error "Install spec is empty"))
                      (let ((extra (read in nil eof)))
                        (unless (eq extra eof)
                          (%ispec-error "Unexpected trailing form in install-spec: ~S" extra)))
                      first-form))))
            (install-spec-error (e) (error e))
            (error (e)
              (%ispec-error "Failed to read install-spec: ~A" e)))))
    (unless (%ispec-pure-data-p form)
      (%ispec-error "Install spec contains non-pure-data objects"))
    (validate-install-spec form)))

(defun read-install-spec (path)
  "Read, parse, and validate an install-spec .sexp file from PATH."
  (let ((native (if (pathnamep path)
                    path
                    (sb-ext:parse-native-namestring path))))
    (let ((text
            (handler-case
                (with-open-file (in native :direction :input :external-format :utf-8)
                  (let ((out (make-string-output-stream)))
                    (loop for line = (read-line in nil nil)
                          while line
                          do (write-line line out))
                    (get-output-stream-string out)))
              (error (e)
                (%ispec-error "Unable to read install-spec file ~A: ~A" path e)))))
      (read-install-spec-string text))))

;;; ---------------------------------------------------------------------------
;;; Planning helpers: UUIDv4, device naming, mount safety, text generation
;;; ---------------------------------------------------------------------------

(defun %ispec-generate-uuidv4 ()
  "Return a lowercase RFC-4122 UUIDv4 string using /dev/urandom with a pure fallback."
  (let ((bytes (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0))
        (filled nil))
    (handler-case
        (with-open-file (in "/dev/urandom"
                            :direction :input
                            :element-type '(unsigned-byte 8))
          (let ((n (read-sequence bytes in)))
            (when (= n 16)
              (setf filled t))))
      (error () nil))
    (unless filled
      (let ((rng (make-random-state t)))
        (dotimes (i 16)
          (setf (aref bytes i) (random 256 rng)))))
    ;; Version 4 & RFC-4122 variant 10xx
    (setf (aref bytes 6) (logior #x40 (logand (aref bytes 6) #x0f)))
    (setf (aref bytes 8) (logior #x80 (logand (aref bytes 8) #x3f)))
    (format nil "~(~2,'0x~2,'0x~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x~2,'0x~2,'0x~2,'0x~2,'0x~)"
            (aref bytes 0) (aref bytes 1) (aref bytes 2) (aref bytes 3)
            (aref bytes 4) (aref bytes 5)
            (aref bytes 6) (aref bytes 7)
            (aref bytes 8) (aref bytes 9)
            (aref bytes 10) (aref bytes 11) (aref bytes 12) (aref bytes 13)
            (aref bytes 14) (aref bytes 15))))

(defun %ispec-partition-device (disk part-number)
  "Compute Linux partition device path for DISK and PART-NUMBER (1-based).
Disks ending in a digit (nvme0n1, mmcblk0, loop0) get p<N>; others get <N>."
  (if (digit-char-p (char disk (1- (length disk))))
      (format nil "~Ap~D" disk part-number)
      (format nil "~A~D" disk part-number)))

(defun %ispec-read-proc-mount-sources (&optional (path "/proc/mounts"))
  "Return the list of source device strings from /proc/mounts."
  (let ((sources nil))
    (handler-case
        (with-open-file (in path :direction :input :if-does-not-exist nil)
          (when in
            (loop for line = (read-line in nil nil)
                  while line
                  for fields = (%split-whitespace line)
                  when (first fields)
                    do (push (first fields) sources))))
      (error () nil))
    (nreverse sources)))

(defun %ispec-source-on-disk-p (source disk)
  "True if mounted SOURCE equals DISK or names a partition on DISK."
  (and (stringp source) (stringp disk) (plusp (length disk))
       (or (string= source disk)
           (and (> (length source) (length disk))
                (string= source disk :end1 (length disk))
                (let ((suffix (subseq source (length disk))))
                  (or (and (not (digit-char-p (char disk (1- (length disk)))))
                           (digit-char-p (char suffix 0)))
                      (and (>= (length suffix) 2)
                           (char= (char suffix 0) #\p)
                           (digit-char-p (char suffix 1)))))))))

(defun %ispec-check-disk-not-mounted (disk mounted-sources)
  (dolist (src mounted-sources)
    (when (%ispec-source-on-disk-p src disk)
      (%install-error "Refusing to wipe active disk ~A: mounted source ~A is currently in use"
                      disk src))))

(defun %ispec-detect-kernel-version ()
  (or (%read-trimmed-file "/proc/sys/kernel/osrelease")
      "unknown"))

(defun %ispec-mount-depth (mount)
  (if (string= mount "/")
      0
      (count #\/ mount)))

(defun %ispec-sort-subvolumes (subvolumes)
  (stable-sort (copy-list subvolumes) #'< :key (lambda (s) (%ispec-mount-depth (getf s :mount)))))

(defun %ispec-root-partition-type-guid ()
  #+arm64 "B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
  #-arm64 "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709")

(defun %ispec-build-sfdisk-script (esp-mib esp-partuuid root-partuuid)
  (format nil "label: gpt~%size=~DMiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=~A, name=\"ESP\"~%type=~A, uuid=~A, name=\"lilac-root\"~%"
          esp-mib
          esp-partuuid
          (%ispec-root-partition-type-guid)
          root-partuuid))

(defun %ispec-build-fstab (subvolumes mount-options esp-partuuid root-partuuid)
  (with-output-to-string (out)
    (format out "# Generated by lilac-install~%")
    (dolist (sub (%ispec-sort-subvolumes subvolumes))
      (format out "PARTUUID=~A ~A btrfs subvol=~A,~A 0 0~%"
              root-partuuid
              (getf sub :mount)
              (getf sub :name)
              mount-options))
    (format out "PARTUUID=~A /efi vfat umask=0077,noatime 0 2~%"
            esp-partuuid)))

(defun %ispec-token-key (token)
  (let ((eq-pos (position #\= token)))
    (if eq-pos (subseq token 0 (1+ eq-pos)) token)))

(defun %ispec-build-cmdline (root-partuuid root-subvol mount-options hostname extra-args &key (profile :minimal))
  (let* ((extra-tokens (loop for item in extra-args
                             append (%split-whitespace item)))
         (extra-keys (mapcar #'%ispec-token-key extra-tokens))
         (base-tokens
           (remove nil
                   (list (format nil "root=PARTUUID=~A" root-partuuid)
                         "rootfstype=btrfs"
                         (format nil "rootflags=subvol=~A,~A" root-subvol mount-options)
                         "rw"
                         (unless (member "init=" extra-keys :test #'string=)
                           "init=/usr/local/bin/cl-init")
                         (unless (or (member profile '(:hardware :headless) :test #'eq)
                                     (member "lilac.control_dev=" extra-keys :test #'string=))
                           "lilac.control_dev=/dev/ttyS1")
                         (unless (member "lilac.hostname=" extra-keys :test #'string=)
                           (format nil "lilac.hostname=~A" hostname)))))
         (seen (make-hash-table :test #'equal))
         (final nil))
    (dolist (tok (append base-tokens extra-tokens))
      (unless (gethash tok seen)
        (setf (gethash tok seen) t)
        (push tok final)))
    (with-output-to-string (out)
      (loop for (tok . more) on (nreverse final)
            do (write-string tok out)
               (when more (write-char #\Space out))))))

(defun %ispec-detect-ucode-initrds (&optional (boot-dir "/boot"))
  "Return available CPU microcode initrd basenames under BOOT-DIR in load order."
  (loop for name in '("amd-ucode.img" "intel-ucode.img")
        for full = (format nil "~A/~A" (string-right-trim "/" boot-dir) name)
        when (ignore-errors (probe-file (sb-ext:parse-native-namestring full)))
          collect name))

(defun %ispec-build-boot-entry (hostname kver root-partuuid root-subvol mount-options extra-args
                                &key (profile :minimal) ucode-initrds)
  (with-output-to-string (out)
    (format out "title LILAC OS (~A)~%" hostname)
    (format out "version ~A~%" kver)
    (format out "linux /lilac/~A/vmlinuz~%" kver)
    (dolist (uc ucode-initrds)
      (format out "initrd /lilac/~A~%" uc))
    (format out "initrd /lilac/lilac-initrd.cpio.zst~%")
    (format out "initrd /lilac/~A/kernel-modules.initrd~%" kver)
    (format out "options ~A~%"
            (%ispec-build-cmdline root-partuuid root-subvol mount-options hostname extra-args
                                  :profile profile))))

;;; ---------------------------------------------------------------------------
;;; Public planner & plan renderer
;;; ---------------------------------------------------------------------------

(defun plan-install (spec &key esp-partuuid root-partuuid kernel-version
                               (ucode-initrds nil ucode-initrds-supplied-p)
                               (mounted-sources nil mounted-sources-supplied-p))
  "Validate SPEC and compute a deterministic, auditable installation plan plist.
Refuses (signals INSTALL-ERROR) if any mounted source resides on the target disk."
  (let* ((norm (validate-install-spec spec))
         (target (getf norm :target))
         (storage (getf norm :storage))
         (boot (getf norm :boot))
         (system (getf norm :system))
         (disk (getf target :disk))
         (esp-mib (getf target :esp-mib))
         (mount-options (getf storage :mount-options))
         (subvolumes (%ispec-sort-subvolumes (getf storage :subvolumes)))
         (root-subvol (getf (find "/" subvolumes :key (lambda (s) (getf s :mount)) :test #'string=)
                            :name))
         (hostname (getf system :hostname))
         (profile (getf system :profile))
         (extra-cmdline (getf boot :kernel-cmdline-extra))
         (ucodes (if ucode-initrds-supplied-p
                     ucode-initrds
                     (%ispec-detect-ucode-initrds)))
         (esp-uuid (if esp-partuuid
                       (if (%ispec-valid-uuid-p esp-partuuid)
                           (string-downcase esp-partuuid)
                           (%ispec-error "Invalid :esp-partuuid ~S" esp-partuuid))
                       (%ispec-generate-uuidv4)))
         (root-uuid (if root-partuuid
                        (if (%ispec-valid-uuid-p root-partuuid)
                            (string-downcase root-partuuid)
                            (%ispec-error "Invalid :root-partuuid ~S" root-partuuid))
                        (%ispec-generate-uuidv4)))
         (kver (or kernel-version (%ispec-detect-kernel-version)))
         (sources (if mounted-sources-supplied-p
                      mounted-sources
                      (%ispec-read-proc-mount-sources)))
         (esp-dev (%ispec-partition-device disk 1))
         (root-dev (%ispec-partition-device disk 2)))
    (when (string= esp-uuid root-uuid)
      (%install-error "ESP and root partition UUIDs must be distinct (~A)" esp-uuid))
    (unless (and (%ispec-no-whitespace-or-ctrl-p kver)
                 (not (find #\/ kver))
                 (not (search ".." kver)))
      (%ispec-error "Invalid :kernel-version ~S" kver))
    ;; Safety check: refuse to plan a wipe of any disk with active mounts.
    (%ispec-check-disk-not-mounted disk sources)
    (unless mounted-sources-supplied-p
      (let ((resolved (ignore-errors (namestring (truename disk)))))
        (when (and resolved (string/= resolved disk))
          (%ispec-check-disk-not-mounted resolved sources))))
    (let* ((sfdisk-script (%ispec-build-sfdisk-script esp-mib esp-uuid root-uuid))
           (fstab-text (%ispec-build-fstab subvolumes mount-options esp-uuid root-uuid))
           (loader-conf (format nil "default lilac.conf~%timeout 3~%"))
           (boot-entry-text (%ispec-build-boot-entry hostname kver root-uuid root-subvol
                                                     mount-options extra-cmdline
                                                     :profile profile
                                                     :ucode-initrds ucodes))
           (subvol-names (mapcar (lambda (s) (getf s :name)) subvolumes))
           (steps (list
                   (format nil "Verify ~A is an unmounted block device" disk)
                   (format nil "Wipe ~A and write fresh GPT (~DMiB ESP + btrfs root)" disk esp-mib)
                   (format nil "Format ESP ~A as FAT32 (PARTUUID=~A)" esp-dev esp-uuid)
                   (format nil "Format root ~A as btrfs (PARTUUID=~A)" root-dev root-uuid)
                   (format nil "Create btrfs subvolumes: ~{~A~^, ~}, @snapshots" subvol-names)
                   (format nil "Mount target subvolumes and ESP under mount root")
                   (format nil "Clone live rootfs into target (preserving symlinks, fresh /var/log/lilac)")
                   (format nil "Write /etc/hostname (~A), /etc/hosts, /etc/machine-id, timezone (~A), locale (~A), keymap (~A), /etc/fstab, users, and OS generation state"
                           hostname (getf system :timezone) (getf system :locale) (getf system :keymap))
                   (format nil "Install systemd-boot, kernel (~A), microcode (~:[none~;~{~A~^, ~}~]), lilac-initrd, and boot entries on ESP"
                           kver ucodes ucodes)
                   (format nil "Create read-only baseline snapshot @snapshots/os-001 of ~A" root-subvol)
                   (format nil "Sync and cleanly unmount all target filesystems"))))
      (list :spec norm
            :disk disk
            :esp-dev esp-dev
            :root-dev root-dev
            :esp-partuuid esp-uuid
            :root-partuuid root-uuid
            :kernel-version kver
            :ucode-initrds ucodes
            :sfdisk-script sfdisk-script
            :fstab-text fstab-text
            :loader-conf loader-conf
            :boot-entry-text boot-entry-text
            :subvolumes subvolumes
            :steps steps))))

(defun render-install-plan (plan &optional (stream *standard-output*))
  "Print a clean, auditable summary of PLAN to STREAM."
  (let* ((spec (getf plan :spec))
         (target (getf spec :target))
         (storage (getf spec :storage))
         (system (getf spec :system))
         (users (getf spec :users))
         (profile (getf system :profile)))
    (format stream "=== LILAC OS Install Plan ===~%")
    (format stream "  Target disk:    ~A (wipe-mode: ~(~A~))~%"
            (getf plan :disk) (getf target :wipe-mode))
    (format stream "  ESP partition:  ~A (~D MiB, PARTUUID=~A)~%"
            (getf plan :esp-dev) (getf target :esp-mib) (getf plan :esp-partuuid))
    (format stream "  Root partition: ~A (btrfs, PARTUUID=~A)~%"
            (getf plan :root-dev) (getf plan :root-partuuid))
    (format stream "  Mount options:  ~A~%" (getf storage :mount-options))
    (format stream "  Hostname:       ~A (profile: ~(~A~))~%"
            (getf system :hostname) profile)
    (format stream "  System config:  tz=~A locale=~A keymap=~A~%"
            (getf system :timezone) (getf system :locale) (getf system :keymap))
    (format stream "  Kernel version: ~A~@[ (ucode: ~{~A~^, ~})~]~%"
            (getf plan :kernel-version) (getf plan :ucode-initrds))
    (when (and (member profile '(:desktop :hardware) :test #'eq)
               (some (lambda (u) (eq (getf (getf u :auth) :method) :dev-autologin)) users))
      (format stream "  NOTE: :dev-autologin clears user password; for PAM greeter login set :auth (:method :password-hash :hash \"...\") or run chpasswd before reboot.~%"))
    (format stream "~%Subvolumes:~%")
    (dolist (sub (getf plan :subvolumes))
      (format stream "  ~20A -> ~16A (snapshot-with: ~(~A~))~%"
              (getf sub :name) (getf sub :mount) (getf sub :snapshot-with)))
    (format stream "  ~20A -> ~16A (read-only OS snapshots)~%"
            "@snapshots" "(top-level)")
    (format stream "~%Execution steps:~%")
    (loop for step in (getf plan :steps)
          for idx from 1
          do (format stream "  ~2D. ~A~%" idx step))
    (format stream "~%--- sfdisk GPT script ---~%~A" (getf plan :sfdisk-script))
    (format stream "~%--- /etc/fstab ---~%~A" (getf plan :fstab-text))
    (format stream "~%--- /efi/loader/loader.conf ---~%~A" (getf plan :loader-conf))
    (format stream "~%--- /efi/loader/entries/lilac.conf ---~%~A" (getf plan :boot-entry-text))
    (finish-output stream)
    plan))
