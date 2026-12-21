(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Signed Generation Registry & Pluggable Transport Providers (ADR-013 Slice 2)
;;;
;;; Pure-data, fail-closed generation distribution layer:
;;;   - Pure-data `*read-eval* nil` schemas for `registries.sexp` and `index.sexp`
;;;   - OpenSSH Ed25519 signing & verification (`ssh-keygen -Y sign/verify`,
;;;     namespace "lilac-generation-registry", zero new crypto dependencies)
;;;   - SHA-256 content-addressed blob integrity verification
;;;   - Host ABI compatibility preflight (`:arch`, `:glibc-min`, `:wlroots`)
;;;   - Pluggable CLOS `generation-registry-provider` protocol:
;;;       * `local-dir-registry-provider` (:local-dir)
;;;       * `ssh-registry-provider`       (:ssh)
;;;       * `http-registry-provider`      (:http, read-only)
;;;   - GUI-ready orchestrators (`publish-generation-to-registry`,
;;;     `plan-generation-pull`, `fetch-verified-generation-bundle`)
;;;     emitting structured `:on-progress` plists
;;; ---------------------------------------------------------------------------

(defparameter *default-registries-config-path* "/etc/lilac/registries.sexp"
  "Default path for system-wide generation registry client configuration.")

(defparameter *registry-signature-namespace* "lilac-generation-registry"
  "OpenSSH `ssh-keygen -Y` signature namespace for LILAC registry indexes.")

(defparameter *registry-allowed-arches* '(:x86_64 :aarch64 :i686)
  "Supported target CPU architectures in registry channel definitions.")

(defparameter *package-allowed-arches* '(:any :x86_64 :aarch64 :i686)
  "Supported target architectures in Tier 2 live package channels.")

(defvar *reg-unique-counter* 0
  "Monotonic counter preventing same-tick temp-file or scratch-package collisions.")

(defun %reg-next-nonce ()
  (format nil "~D-~D-~D"
          (sb-posix:getpid)
          (get-internal-real-time)
          (incf *reg-unique-counter*)))

(define-condition registry-error (simple-error)
  ((stage   :initarg :stage   :reader registry-error-stage   :initform nil)
   (message :initarg :message :reader registry-error-message :initform ""))
  (:report (lambda (c stream)
             (format stream "LILAC registry error~@[ [~(~A~)]~]: ~A"
                     (registry-error-stage c)
                     (registry-error-message c))))
  (:documentation "Signaled when registry parsing, verification, ABI preflight, or transport fails."))

(defun %reg-error (stage control &rest args)
  (error 'registry-error
         :stage stage
         :message (apply #'format nil control args)))

(defun %reg-emit-progress (on-progress stage step total status message &key detail)
  (%emit-build-progress on-progress stage step total status message :detail detail))

;;; ---------------------------------------------------------------------------
;;; Low-level safe string, path, temp-dir, and subprocess helpers
;;; ---------------------------------------------------------------------------

(defun %reg-trim (s)
  (if (stringp s)
      (string-trim '(#\Space #\Tab #\Newline #\Return) s)
      ""))

(defun %reg-safe-token-p (s &key (allow-slash nil))
  (and (stringp s)
       (plusp (length s))
       (not (char= (char s 0) #\/))
       (not (char= (char s (1- (length s))) #\/))
       (not (search ".." s))
       (every (lambda (ch)
                (or (alphanumericp ch)
                    (find ch "._-")
                    (and allow-slash (char= ch #\/))))
              s)))

(defun %reg-hex64-p (s)
  (and (stringp s)
       (= (length s) 64)
       (every (lambda (ch)
                (or (and (char>= ch #\0) (char<= ch #\9))
                    (and (char>= ch #\a) (char<= ch #\f))))
              s)))

(defun %reg-safe-blob-relpath-p (s)
  (and (stringp s)
       (> (length s) (length "blobs/"))
       (string= s "blobs/" :end1 (length "blobs/"))
       (let ((leaf (subseq s (length "blobs/"))))
         (and (plusp (length leaf))
              (not (find #\/ leaf))
              (not (search ".." leaf))
              (%reg-safe-token-p leaf)))))

(defun %reg-valid-slot-p (slot)
  (and (keywordp slot)
       (%reg-safe-token-p (string-downcase (symbol-name slot)))))

(defun %reg-valid-ssh-pubkey-p (s)
  (and (stringp s)
       (not (find #\Newline s))
       (not (find #\Return s))
       (let ((trimmed (%reg-trim s)))
         (and (> (length trimmed) 20)
              (or (and (>= (length trimmed) 12)
                       (string= trimmed "ssh-ed25519 " :end1 12))
                  (and (>= (length trimmed) 27)
                       (string= trimmed "sk-ssh-ed25519@openssh.com " :end1 27)))))))

(defun %reg-write-file-atomic (path content &key (mode #o644))
  "Atomically write UTF-8 text CONTENT to PATH via sibling temp file + rename."
  (let* ((clean (string-right-trim "/" path))
         (tmp (format nil "~A.tmp.~A" clean (%reg-next-nonce))))
    (ensure-directories-exist (sb-ext:parse-native-namestring clean))
    (unwind-protect
         (progn
           (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                :direction :output
                                :if-exists :supersede
                                :external-format :utf-8)
             (write-string content out))
           (when mode
             (sb-posix:chmod tmp mode))
           (sb-posix:rename tmp clean)
           (setf tmp nil)
           clean)
      (when (and tmp (%exists-p tmp))
        (ignore-errors (sb-posix:unlink tmp))))))

(defun %reg-read-text-file (path stage)
  (unless (%build-file-p path)
    (%reg-error stage "File not found: ~A" path))
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input
                          :external-format :utf-8)
        (let ((out (make-string-output-stream)))
          (loop for line = (read-line in nil nil)
                while line
                do (write-string line out)
                   (write-char #\Newline out))
          (get-output-stream-string out)))
    (error (e)
      (%reg-error stage "Failed to read ~A: ~A" path e))))

(defun %reg-make-temp-dir (prefix)
  (let ((dir (format nil "/tmp/~A-~A" prefix (%reg-next-nonce))))
    (sb-posix:mkdir dir #o700)
    dir))

(defun %reg-remove-tree (path)
  (when (and (stringp path) (%exists-p path))
    ;; A staged checkout can contain links. Clean up the link itself without
    ;; walking into the linked directory, even when the target still exists.
    (if (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
        (let ((dir (sb-posix:opendir path)))
          (unwind-protect
               (loop for dirent = (sb-posix:readdir dir)
                     until (sb-alien:null-alien dirent)
                     for entry = (sb-posix:dirent-name dirent)
                     unless (or (string= entry ".") (string= entry ".."))
                       do (%reg-remove-tree (format nil "~A/~A" (string-right-trim "/" path) entry)))
            (sb-posix:closedir dir))
          (ignore-errors (sb-posix:rmdir path)))
        (ignore-errors (sb-posix:unlink path)))))

(defun %reg-run (program args &key input (check t) stage)
  "Run PROGRAM with explicit ARGS via SB-EXT:RUN-PROGRAM (never /bin/sh).
INPUT may be NIL or a native file path string redirected to stdin."
  (let ((exe (%build-find-program program)))
    (unless exe
      (%reg-error (or stage :exec) "Required registry tool not found: ~A" program))
    (let ((stdout-str "")
          (stderr-str "")
          (code 1)
          (in-arg (when input
                    (sb-ext:parse-native-namestring input))))
      (with-output-to-string (out-s)
        (with-output-to-string (err-s)
          (let ((proc (sb-ext:run-program
                       exe args
                       :input in-arg
                       :output out-s
                       :error err-s
                       :search nil
                       :wait t)))
            (setf code (sb-ext:process-exit-code proc)))
          (setf stderr-str (get-output-stream-string err-s)))
        (setf stdout-str (get-output-stream-string out-s)))
      (when (and check (not (zerop code)))
        (%reg-error (or stage :exec)
                    "Command failed (exit ~D): ~A~{ ~A~}~@[~%stdout: ~A~]~@[~%stderr: ~A~]"
                    code exe args
                    (when (plusp (length stdout-str))
                      (%reg-trim stdout-str))
                    (when (plusp (length stderr-str))
                      (%reg-trim stderr-str))))
      (values code stdout-str stderr-str))))

;;; ---------------------------------------------------------------------------
;;; Pure-data S-expression reader (*read-eval* nil + sharp-macro rejection)
;;; ---------------------------------------------------------------------------

(defparameter *registry-data-readtable*
  (let ((rt (copy-readtable nil)))
    (flet ((reject-macro (stream char)
             (declare (ignore stream))
             (%reg-error :parse "Reader macro ~S is forbidden in pure-data registry files" char)))
      (dolist (ch '(#\# #\' #\` #\,))
        (set-macro-character ch #'reject-macro nil rt)))
    rt)
  "Locked-down readtable rejecting #, ', `, and , in pure-data registry files.")

(defun %reg-delim-char-p (ch)
  (or (char= ch #\Space) (char= ch #\Tab) (char= ch #\Newline)
      (char= ch #\Return) (char= ch #\Page) (char= ch #\Vt)
      (char= ch #\() (char= ch #\)) (char= ch #\") (char= ch #\;)))

(defun %reg-prescan-text (text stage)
  "Reject forbidden reader macros and package-qualified symbols outside strings/comments."
  (let ((in-string nil)
        (escaped nil)
        (in-comment nil)
        (prev-delim t)
        (len (length text)))
    (loop for i from 0 below len
          for ch = (char text i) do
      (cond
        (in-comment
         (when (char= ch #\Newline)
           (setf in-comment nil prev-delim t)))
        (in-string
         (cond
           (escaped (setf escaped nil))
           ((char= ch #\\) (setf escaped t))
           ((char= ch #\") (setf in-string nil prev-delim t))))
        ((char= ch #\;)
         (setf in-comment t prev-delim t))
        ((char= ch #\")
         (setf in-string t prev-delim nil))
        ((find ch "#'`,")
         (%reg-error stage "Reader macro ~S is forbidden in pure-data registry files" ch))
        ((char= ch #\:)
         ;; Allow only single leading ':' for keywords (reject pkg:sym and ::foo)
         (when (or (not prev-delim)
                   (and (< (1+ i) len) (char= (char text (1+ i)) #\:)))
           (%reg-error stage "Package-qualified symbol syntax is forbidden in pure-data registry files"))
         (setf prev-delim nil))
        ((%reg-delim-char-p ch)
         (setf prev-delim t))
        (t
         (setf prev-delim nil))))))

(defun %reg-pure-data-p (form)
  "Return T iff FORM contains only pure data (NIL, T, keywords, strings, integers, proper lists)."
  (cond
    ((or (null form) (eq form t) (keywordp form) (stringp form) (integerp form)) t)
    ((consp form)
     (loop for cell = form then (cdr cell)
           while (consp cell)
           always (%reg-pure-data-p (car cell))
           finally (return (null cell))))
    (t nil)))

(defun %reg-read-pure-data-string (text stage)
  (unless (stringp text)
    (%reg-error stage "Expected string content, got ~S" (type-of text)))
  (%reg-prescan-text text stage)
  (let ((scratch-pkg (make-package (format nil "CL-LBLM-REG-PARSE-~A" (%reg-next-nonce))
                                   :use nil)))
    (import '(cl:t cl:nil) scratch-pkg)
    (unwind-protect
         (handler-case
             (let ((*read-eval* nil)
                   (*readtable* *registry-data-readtable*)
                   (*package* scratch-pkg))
               (with-input-from-string (in text)
                 (let ((form (read in nil :%eof%)))
                   (when (eq form :%eof%)
                     (%reg-error stage "Empty registry S-expression"))
                   (let ((extra (read in nil :%eof%)))
                     (unless (eq extra :%eof%)
                       (%reg-error stage "Unexpected trailing form in registry S-expression: ~S" extra)))
                   (unless (%reg-pure-data-p form)
                     (%reg-error stage "Non-pure-data atom in registry S-expression: ~S" form))
                   form)))
           (registry-error (e) (error e))
           (error (e)
             (%reg-error stage "Failed to parse registry S-expression: ~A" e)))
      (ignore-errors (delete-package scratch-pkg)))))

(defun %reg-plist-p (form)
  (and (listp form)
       (evenp (length form))
       (loop for (k nil) on form by #'cddr
             always (keywordp k))))

(defun %reg-unique-plist-p (form)
  (and (%reg-plist-p form)
       (loop for (key nil . rest) on form by #'cddr
             never (loop for (other nil) on rest by #'cddr thereis (eq key other)))))

(defun %reg-plist-has-key-p (plist key)
  (loop for (k nil) on plist by #'cddr
        thereis (eq k key)))

(defun %reg-check-known-keys (plist allowed stage context)
  (unless (%reg-unique-plist-p plist)
    (%reg-error stage "~A must be a keyword plist, got ~S" context plist))
  (loop for (k nil) on plist by #'cddr
        unless (member k allowed :test #'eq)
          do (%reg-error stage "Unknown key ~S in ~A" k context)))

;;; ---------------------------------------------------------------------------
;;; Client configuration schema (`registries.sexp`)
;;; ---------------------------------------------------------------------------

(defun default-registries-config ()
  "Return an empty, valid v1 registries configuration plist."
  (list :version 1 :registries nil))

(defun parse-ssh-registry-url (url)
  "Parse `ssh://[user@]host[:port]/abs/path` into a plist (:user :host :port :path).
Signals REGISTRY-ERROR on malformed URLs or unsafe characters."
  (unless (and (stringp url)
               (> (length url) (length "ssh://"))
               (string= url "ssh://" :end1 (length "ssh://")))
    (%reg-error :config "SSH registry URL must start with ssh:// (got ~S)" url))
  (let* ((rest (subseq url (length "ssh://")))
         (slash (position #\/ rest)))
    (unless (and slash (plusp slash))
      (%reg-error :config "SSH registry URL must include an absolute path: ~S" url))
    (let* ((authority (subseq rest 0 slash))
           (path (subseq rest slash))
           (at (position #\@ authority))
           (user (when at (subseq authority 0 at)))
           (hostport (if at (subseq authority (1+ at)) authority))
           (colon (position #\: hostport))
           (host (if colon (subseq hostport 0 colon) hostport))
           (port-str (when colon (subseq hostport (1+ colon))))
           (port (when port-str
                   (handler-case
                       (let ((p (parse-integer port-str :junk-allowed nil)))
                         (unless (<= 1 p 65535)
                           (%reg-error :config "Invalid SSH port in ~S" url))
                         p)
                     (error ()
                       (%reg-error :config "Invalid SSH port in ~S" url))))))
      (when (and user (not (%reg-safe-token-p user)))
        (%reg-error :config "Unsafe SSH username ~S in ~S" user url))
      (unless (and (plusp (length host))
                   (every (lambda (ch) (or (alphanumericp ch) (find ch ".-"))) host)
                   (not (char= (char host 0) #\-)))
        (%reg-error :config "Unsafe SSH hostname ~S in ~S" host url))
      (unless (and (> (length path) 1)
                   (char= (char path 0) #\/)
                   (not (search ".." path))
                   (every (lambda (ch) (or (alphanumericp ch) (find ch "/._-"))) path))
        (%reg-error :config "Unsafe SSH remote path ~S in ~S" path url))
      (list :user user
            :host host
            :port port
            :path (string-right-trim "/" path)))))

(defun %reg-validate-registry-entry (entry)
  (%reg-check-known-keys entry
                         '(:name :kind :url :trusted-keys :priority :enabled :token-file :token-env :ca-cert)
                         :config "registry entry")
  (let ((name (getf entry :name))
        (kind (getf entry :kind))
        (url (getf entry :url))
        (keys (getf entry :trusted-keys))
        (priority (if (%reg-plist-has-key-p entry :priority) (getf entry :priority) 100))
        (enabled (if (%reg-plist-has-key-p entry :enabled) (getf entry :enabled) t))
        (token-file (getf entry :token-file))
        (token-env (getf entry :token-env))
        (ca-cert (getf entry :ca-cert)))
    (unless (%reg-safe-token-p name)
      (%reg-error :config "Invalid registry :name ~S" name))
    (unless (member kind '(:local-dir :ssh :http :herbarium) :test #'eq)
      (%reg-error :config "Unsupported registry :kind ~S for ~A (expected :local-dir, :ssh, :http, or :herbarium)"
                  kind name))
    (unless (and (stringp url) (plusp (length url)))
      (%reg-error :config "Registry ~A requires non-empty string :url" name))
    (ecase kind
      (:ssh (parse-ssh-registry-url url))
      ((:http :herbarium)
       (unless (or (and (>= (length url) 7) (string= url "http://" :end1 7))
                   (and (>= (length url) 8) (string= url "https://" :end1 8)))
         (%reg-error :config "HTTP/Herbarium registry ~A :url must start with http:// or https:// (got ~S)"
                     name url)))
      (:local-dir
       (when (search ".." url)
         (%reg-error :config "Local-dir registry ~A :url must not contain '..': ~S" name url))))
    (unless (and (listp keys) (every #'%reg-valid-ssh-pubkey-p keys))
      (%reg-error :config "Registry ~A :trusted-keys must be a list of ssh-ed25519 public key strings"
                  name))
    (unless (integerp priority)
      (%reg-error :config "Registry ~A :priority must be an integer, got ~S" name priority))
    (unless (typep enabled 'boolean)
      (%reg-error :config "Registry ~A :enabled must be T or NIL, got ~S" name enabled))
    (when token-file
      (unless (and (stringp token-file) (plusp (length token-file)) (not (search ".." token-file)))
        (%reg-error :config "Registry ~A :token-file must be a safe path string" name)))
    (when token-env
      (unless (and (stringp token-env) (plusp (length token-env))
                   (every (lambda (ch) (or (alphanumericp ch) (char= ch #\_))) token-env))
        (%reg-error :config "Registry ~A :token-env must be a valid env var name" name)))
    (when ca-cert
      (unless (and (stringp ca-cert) (plusp (length ca-cert)) (not (search ".." ca-cert)))
        (%reg-error :config "Registry ~A :ca-cert must be a safe path string" name)))
    (append (list :name name
                  :kind kind
                  :url url
                  :trusted-keys (mapcar #'%reg-trim keys)
                  :priority priority
                  :enabled enabled)
            (when token-file (list :token-file token-file))
            (when token-env (list :token-env token-env))
            (when ca-cert (list :ca-cert ca-cert)))))

(defun validate-registries-config (spec)
  "Validate and normalize a registries.sexp pure-data plist."
  (%reg-check-known-keys spec '(:version :registries) :config "registries config")
  (let ((version (getf spec :version))
        (regs (getf spec :registries)))
    (unless (eql version 1)
      (%reg-error :config "Unsupported registries config :version ~S (expected 1)" version))
    (unless (listp regs)
      (%reg-error :config ":registries must be a list"))
    (let ((seen (make-hash-table :test #'equal))
          (normalized nil))
      (dolist (entry regs)
        (let* ((norm (%reg-validate-registry-entry entry))
               (name (getf norm :name)))
          (when (gethash name seen)
            (%reg-error :config "Duplicate registry :name ~S" name))
          (setf (gethash name seen) t)
          (push norm normalized)))
      (list :version 1 :registries (nreverse normalized)))))

(defun read-registries-config-string (text)
  "Parse and validate a registries.sexp string with *READ-EVAL* NIL."
  (validate-registries-config (%reg-read-pure-data-string text :config)))

(defun read-registries-config (&optional (path *default-registries-config-path*))
  "Read and validate registries.sexp from PATH."
  (read-registries-config-string (%reg-read-text-file path :config)))

;;; ---------------------------------------------------------------------------
;;; Registry index schema (`index.sexp`)
;;; ---------------------------------------------------------------------------

(defun empty-registry-index (&key (registry "default") (updated-at (get-universal-time)))
  "Return an empty, valid v1 registry index plist."
  (validate-registry-index
   (list :version 1
         :registry registry
         :updated-at updated-at
         :channels nil)))

(defun %reg-validate-abi-requires (abi &key (allowed-arches *registry-allowed-arches*))
  (when abi
    (%reg-check-known-keys abi '(:arch :glibc-min :wlroots) :index ":abi-requires")
    (let ((arch (getf abi :arch))
          (glibc (getf abi :glibc-min))
          (wlr (getf abi :wlroots)))
      (when (and arch (not (member arch allowed-arches :test #'eq)))
        (%reg-error :index "Unsupported :arch ~S in :abi-requires" arch))
      (when (and glibc (not (and (stringp glibc) (plusp (length glibc)))))
        (%reg-error :index ":glibc-min must be a non-empty version string, got ~S" glibc))
      (when (and wlr (not (and (stringp wlr) (plusp (length wlr)))))
        (%reg-error :index ":wlroots must be a non-empty version string, got ~S" wlr)))
    abi))

(defun %reg-restore-id-p (value)
  (and (stringp value) (= 32 (length value))
       (every (lambda (ch) (find ch "0123456789ABCDEF")) value)))

(defun %reg-entry-world (entry)
  "Read the optional lineage attached to Generix's v1 source record."
  (let ((seen nil))
    (dolist (row (getf entry :git) seen)
      (let ((world (getf row :world)))
        (when world
          (unless (and (not seen) (equal "generix" (getf row :repo))
                       (%reg-unique-plist-p world)
                       (loop for (k nil) on world by #'cddr
                             always (member k '(:parent :parent-sha256 :os-snapshot :os-restore-id :sbcl-version)))
                       (%slug-p (getf world :parent))
                       (not (equal (getf entry :id) (getf world :parent)))
                       (%reg-hex64-p (getf world :parent-sha256))
                       (or (null (getf world :os-snapshot)) (%slug-p (getf world :os-snapshot)))
                       (or (null (getf world :os-restore-id))
                           (and (getf world :os-snapshot)
                                (%reg-restore-id-p (getf world :os-restore-id))))
                       (typep (getf world :sbcl-version) '(or null string)))
            (%reg-error :index "Invalid signed world ancestry for ~A" (getf entry :id)))
          (setf seen world))))))

(defun %reg-validate-index-entry (entry &key (allowed-arches *registry-allowed-arches*))
  (%reg-check-known-keys entry
                         '(:id :created-at :description :blob :sha256 :size-bytes :abi-requires :git)
                         :index "channel entry")
  (let ((id (getf entry :id))
        (created-at (getf entry :created-at))
        (description (getf entry :description))
        (blob (getf entry :blob))
        (sha256 (getf entry :sha256))
        (size-bytes (getf entry :size-bytes))
        (abi (getf entry :abi-requires))
        (git (getf entry :git)))
    (unless (%slug-p id)
      (%reg-error :index "Invalid generation :id ~S" id))
    (unless (and (integerp created-at) (>= created-at 0))
      (%reg-error :index "Entry ~A :created-at must be a non-negative integer" id))
    (when (and description (not (stringp description)))
      (%reg-error :index "Entry ~A :description must be a string or NIL" id))
    (unless (%reg-safe-blob-relpath-p blob)
      (%reg-error :index "Entry ~A has unsafe :blob path ~S (must be blobs/<safe-name>)" id blob))
    (unless (%reg-hex64-p sha256)
      (%reg-error :index "Entry ~A :sha256 must be 64 lowercase hex characters, got ~S" id sha256))
    (unless (and (integerp size-bytes) (>= size-bytes 0))
      (%reg-error :index "Entry ~A :size-bytes must be a non-negative integer" id))
    (%reg-validate-abi-requires abi :allowed-arches allowed-arches)
    (when (and git (not (and (listp git) (every #'%reg-unique-plist-p git))))
      (%reg-error :index "Entry ~A :git must be a list of plists" id))
    (%reg-entry-world entry)
    (append (list :id id
                  :created-at created-at
                  :description (or description "")
                  :blob blob
                  :sha256 sha256
                  :size-bytes size-bytes)
            (when abi (list :abi-requires abi))
            (when git (list :git git)))))

(defun %reg-validate-index-channel (ch &key (allowed-arches *registry-allowed-arches*))
  (%reg-check-known-keys ch '(:name :slot :arch :latest :entries) :index "channel")
  (let ((name (getf ch :name))
        (slot (getf ch :slot))
        (arch (getf ch :arch))
        (latest (getf ch :latest))
        (entries (getf ch :entries)))
    (unless (%reg-safe-token-p name :allow-slash t)
      (%reg-error :index "Invalid channel :name ~S" name))
    (unless (%reg-valid-slot-p slot)
      (%reg-error :index "Channel ~A has invalid :slot ~S" name slot))
    (unless (member arch allowed-arches :test #'eq)
      (%reg-error :index "Channel ~A has unsupported :arch ~S" name arch))
    (unless (listp entries)
      (%reg-error :index "Channel ~A :entries must be a list" name))
    (let ((seen-ids (make-hash-table :test #'equal))
          (norm-entries nil))
      (dolist (e entries)
        (let* ((ne (%reg-validate-index-entry e :allowed-arches allowed-arches))
               (eid (getf ne :id)))
          (when (gethash eid seen-ids)
            (%reg-error :index "Duplicate entry :id ~S in channel ~A" eid name))
          (setf (gethash eid seen-ids) t)
          (push ne norm-entries)))
      (setf norm-entries (nreverse norm-entries))
      (when latest
        (unless (and (stringp latest) (gethash latest seen-ids))
          (%reg-error :index "Channel ~A :latest ~S does not match any entry" name latest)))
      (list :name name
            :slot slot
            :arch arch
            :latest latest
            :entries norm-entries))))

(defun validate-registry-index (index &key (allowed-arches *registry-allowed-arches*))
  "Validate and normalize an index.sexp pure-data plist."
  (%reg-check-known-keys index '(:version :registry :updated-at :channels) :index "registry index")
  (let ((version (getf index :version))
        (registry (getf index :registry))
        (updated-at (getf index :updated-at))
        (channels (getf index :channels)))
    (unless (eql version 1)
      (%reg-error :index "Unsupported registry index :version ~S (expected 1)" version))
    (unless (%reg-safe-token-p registry)
      (%reg-error :index "Invalid :registry name ~S" registry))
    (unless (and (integerp updated-at) (>= updated-at 0))
      (%reg-error :index ":updated-at must be a non-negative integer"))
    (unless (listp channels)
      (%reg-error :index ":channels must be a list"))
    (let ((seen (make-hash-table :test #'equal))
          (norm-channels nil))
      (dolist (ch channels)
        (let* ((nch (%reg-validate-index-channel ch :allowed-arches allowed-arches))
               (cname (getf nch :name)))
          (when (gethash cname seen)
            (%reg-error :index "Duplicate channel :name ~S" cname))
          (setf (gethash cname seen) t)
          (push nch norm-channels)))
      (list :version 1
            :registry registry
            :updated-at updated-at
            :channels (nreverse norm-channels)))))

(defun read-registry-index-string (text &key (allowed-arches *registry-allowed-arches*))
  "Parse and validate an index.sexp string with *READ-EVAL* NIL."
  (validate-registry-index (%reg-read-pure-data-string text :index)
                           :allowed-arches allowed-arches))

(defun read-registry-index (path &key (allowed-arches *registry-allowed-arches*))
  "Read and validate index.sexp from PATH."
  (read-registry-index-string (%reg-read-text-file path :index)
                              :allowed-arches allowed-arches))

(defun render-registry-index-string (index &key (allowed-arches *registry-allowed-arches*))
  "Serialize a validated registry index plist into canonical pure-data S-expression text."
  (let ((norm (validate-registry-index index :allowed-arches allowed-arches)))
    (with-standard-io-syntax
      (let ((*print-case* :downcase)
            (*print-pretty* t)
            (*print-right-margin* 100)
            (*print-readably* nil))
        (format nil "~S~%" norm)))))

(defun write-registry-index (index path &key (allowed-arches *registry-allowed-arches*))
  "Atomically write a validated registry index plist to PATH."
  (%reg-write-file-atomic path (render-registry-index-string index :allowed-arches allowed-arches) :mode #o644))

(defun registry-index-find-channel (index channel-name)
  "Find channel plist by CHANNEL-NAME in INDEX, or NIL."
  (find channel-name (getf index :channels)
        :key (lambda (ch) (getf ch :name))
        :test #'string=))

(defun registry-index-find-entry (channel &optional gen-id)
  "Find entry plist by GEN-ID (or channel's :latest when GEN-ID is NIL)."
  (let ((target (or gen-id (getf channel :latest))))
    (when target
      (find target (getf channel :entries)
            :key (lambda (e) (getf e :id))
            :test #'string=))))

(defun registry-index-upsert-entry (index &key channel slot arch entry (set-latest t)
                                          (updated-at (get-universal-time))
                                          (allowed-arches *registry-allowed-arches*))
  "Return a new validated registry index with ENTRY inserted/updated under CHANNEL."
  (let* ((norm-index (validate-registry-index index :allowed-arches allowed-arches))
         (norm-entry (%reg-validate-index-entry entry :allowed-arches allowed-arches))
         (entry-id (getf norm-entry :id))
         (existing-ch (registry-index-find-channel norm-index channel))
         (new-channels nil))
    (if existing-ch
        (progn
          (when (and slot (not (eq slot (getf existing-ch :slot))))
            (%reg-error :index "Channel ~A has :slot ~S, cannot publish :slot ~S"
                        channel (getf existing-ch :slot) slot))
          (when (and arch (not (eq arch (getf existing-ch :arch))))
            (%reg-error :index "Channel ~A has :arch ~S, cannot publish :arch ~S"
                        channel (getf existing-ch :arch) arch))
          (let ((prior (registry-index-find-entry existing-ch entry-id)))
            (when (and prior (or (%reg-entry-world prior) (%reg-entry-world norm-entry))
                       (or (not (equal (getf prior :sha256) (getf norm-entry :sha256)))
                           (not (equal (%reg-entry-world prior) (%reg-entry-world norm-entry)))))
              (%reg-error :publish "A saved world id cannot be reassigned. Publish a new id.")))
          (let* ((filtered (remove entry-id (getf existing-ch :entries)
                                   :key (lambda (e) (getf e :id))
                                   :test #'string=))
                 (updated-ch (list :name channel
                                   :slot (getf existing-ch :slot)
                                   :arch (getf existing-ch :arch)
                                   :latest (if set-latest entry-id (or (getf existing-ch :latest) entry-id))
                                   :entries (cons norm-entry filtered))))
            (setf new-channels
                  (mapcar (lambda (ch)
                            (if (string= (getf ch :name) channel) updated-ch ch))
                          (getf norm-index :channels)))))
        (let ((created-ch (list :name channel
                                :slot slot
                                :arch arch
                                :latest entry-id
                                :entries (list norm-entry))))
          (setf new-channels (append (getf norm-index :channels) (list created-ch)))))
    (validate-registry-index
     (list :version 1
           :registry (getf norm-index :registry)
           :updated-at updated-at
           :channels new-channels)
     :allowed-arches allowed-arches)))

;;; ---------------------------------------------------------------------------
;;; SHA-256 checksums & OpenSSH Ed25519 signing / verification (`ssh-keygen -Y`)
;;; ---------------------------------------------------------------------------

(defun compute-file-sha256 (path)
  "Compute the lowercase 64-char SHA-256 hex digest of PATH via `sha256sum`."
  (unless (%build-file-p path)
    (%reg-error :checksum "Cannot hash missing file: ~A" path))
  (multiple-value-bind (rc out err)
      (%reg-run "sha256sum" (list "--" path) :check nil :stage :checksum)
    (unless (zerop rc)
      (%reg-error :checksum "sha256sum failed for ~A: ~A" path (%reg-trim err)))
    (let* ((trimmed (%reg-trim out))
           (space (position #\Space trimmed))
           (digest (string-downcase (if space (subseq trimmed 0 space) trimmed))))
      (unless (%reg-hex64-p digest)
        (%reg-error :checksum "Unexpected sha256sum output for ~A: ~S" path trimmed))
      digest)))

(defun verify-file-sha256 (path expected-sha256)
  "Verify PATH matches EXPECTED-SHA256. Returns (values match-p actual-sha256)."
  (let* ((expected (string-downcase (%reg-trim expected-sha256)))
         (actual (compute-file-sha256 path)))
    (values (and (%reg-hex64-p expected) (string= actual expected))
            actual)))

(defun sign-registry-index-file (index-path private-key-path
                                 &key output-sig-path
                                      (namespace *registry-signature-namespace*))
  "Sign INDEX-PATH with OpenSSH Ed25519 PRIVATE-KEY-PATH via `ssh-keygen -Y sign`.
Atomically writes the `.sig` file to OUTPUT-SIG-PATH (default `<index-path>.sig`)."
  (unless (%build-file-p index-path)
    (%reg-error :sign "Index file not found: ~A" index-path))
  (unless (%build-file-p private-key-path)
    (%reg-error :sign "Signing private key not found: ~A" private-key-path))
  (let* ((sig-dest (or output-sig-path (format nil "~A.sig" index-path)))
         (tmp-dir (%reg-make-temp-dir "lilac-reg-sign"))
         (staged (format nil "~A/index.sexp" tmp-dir))
         (staged-sig (format nil "~A/index.sexp.sig" tmp-dir)))
    (unwind-protect
         (progn
           (%build-copy-file index-path staged #o600)
           (%reg-run "ssh-keygen"
                     (list "-Y" "sign"
                           "-f" private-key-path
                           "-n" namespace
                           staged)
                     :check t :stage :sign)
           (unless (%build-file-p staged-sig)
             (%reg-error :sign "ssh-keygen did not produce signature file"))
           (%reg-write-file-atomic sig-dest (%reg-read-text-file staged-sig :sign) :mode #o644)
           sig-dest)
      (%reg-remove-tree tmp-dir))))

(defun verify-registry-index-signature (index-path sig-path trusted-keys
                                        &key (namespace *registry-signature-namespace*))
  "Verify SIG-PATH over INDEX-PATH against TRUSTED-KEYS (fail-closed).
Returns (:verified t :principal <str> :detail <str>) or signals REGISTRY-ERROR."
  (when (null trusted-keys)
    (%reg-error :verify "Fail-closed: no trusted Ed25519 keys configured"))
  (unless (every #'%reg-valid-ssh-pubkey-p trusted-keys)
    (%reg-error :verify "Invalid Ed25519 public key in trusted-keys"))
  (unless (%build-file-p index-path)
    (%reg-error :verify "Missing index file to verify: ~A" index-path))
  (unless (%build-file-p sig-path)
    (%reg-error :verify "Fail-closed: missing signature file ~A" sig-path))
  (let* ((tmp-dir (%reg-make-temp-dir "lilac-reg-verify"))
         (allowed-path (format nil "~A/allowed_signers" tmp-dir)))
    (unwind-protect
         (progn
           (with-open-file (out (sb-ext:parse-native-namestring allowed-path)
                                :direction :output
                                :if-exists :supersede
                                :external-format :utf-8)
             (loop for key in trusted-keys
                   for idx from 1
                   do (format out "lilac-signer-~D ~A~%" idx (%reg-trim key))))
           (sb-posix:chmod allowed-path #o600)
           (multiple-value-bind (rc-fp out-fp err-fp)
               (%reg-run "ssh-keygen"
                         (list "-Y" "find-principals"
                               "-f" allowed-path
                               "-s" sig-path)
                         :check nil :stage :verify)
             (let* ((trimmed (%reg-trim out-fp))
                    (nl (position #\Newline trimmed))
                    (principal (if nl (subseq trimmed 0 nl) trimmed)))
               (when (or (not (zerop rc-fp)) (zerop (length principal)))
                 (%reg-error :verify "Signature key is not in trusted-keys~@[ (~A)~]"
                             (when (plusp (length (%reg-trim err-fp)))
                               (%reg-trim err-fp))))
               (multiple-value-bind (rc-v out-v err-v)
                   (%reg-run "ssh-keygen"
                             (list "-Y" "verify"
                                   "-f" allowed-path
                                   "-I" principal
                                   "-n" namespace
                                   "-s" sig-path)
                             :input index-path
                             :check nil :stage :verify)
                 (unless (zerop rc-v)
                   (%reg-error :verify "Ed25519 signature verification failed~@[ (~A)~]"
                               (let ((msg (%reg-trim (if (plusp (length err-v)) err-v out-v))))
                                 (when (plusp (length msg)) msg))))
                 (list :verified t
                       :principal principal
                       :detail (%reg-trim out-v))))))
      (%reg-remove-tree tmp-dir))))

;;; ---------------------------------------------------------------------------
;;; Host ABI detection & preflight compatibility checks
;;; ---------------------------------------------------------------------------

(defun %reg-parse-version-parts (v)
  (when (and (stringp v) (plusp (length v)))
    (let ((parts nil)
          (start 0)
          (len (length v)))
      (loop
        (let* ((dot (position #\. v :start start))
               (seg (subseq v start (or dot len))))
          (when (or (zerop (length seg)) (not (every #'digit-char-p seg)))
            (return-from %reg-parse-version-parts nil))
          (push (parse-integer seg) parts)
          (if dot
              (setf start (1+ dot))
              (return (nreverse parts))))))))

(defun version>= (actual required)
  "Compare dot-separated numeric version strings (e.g. \"2.44\" >= \"2.9\")."
  (let ((a (%reg-parse-version-parts actual))
        (r (%reg-parse-version-parts required)))
    (unless (and a r)
      (return-from version>= nil))
    (loop for i from 0 below (max (length a) (length r))
          for av = (or (nth i a) 0)
          for rv = (or (nth i r) 0)
          do (cond ((> av rv) (return t))
                   ((< av rv) (return nil)))
          finally (return t))))

(defun detect-host-arch ()
  "Detect the running machine's architecture keyword (:x86_64, :aarch64, or :i686)."
  (let ((raw (when (%build-find-program "uname")
               (multiple-value-bind (rc out)
                   (%reg-run "uname" '("-m") :check nil :stage :abi)
                 (when (zerop rc) (%reg-trim out))))))
    (cond
      ((or (equal raw "x86_64") (and (null raw) (member :x86-64 *features*))) :x86_64)
      ((or (equal raw "aarch64") (equal raw "arm64") (and (null raw) (member :arm64 *features*))) :aarch64)
      ((or (equal raw "i686") (equal raw "i386") (and (null raw) (member :x86 *features*))) :i686)
      (t :x86_64))))

(defun %reg-detect-host-glibc ()
  (when (%build-find-program "ldd")
    (multiple-value-bind (rc out)
        (%reg-run "ldd" '("--version") :check nil :stage :abi)
      (when (and (zerop rc) (plusp (length out)))
        (let* ((nl (position #\Newline out))
               (first-line (%reg-trim (if nl (subseq out 0 nl) out)))
               (sp (position #\Space first-line :from-end t))
               (tok (if sp (subseq first-line (1+ sp)) first-line)))
          (when (%reg-parse-version-parts tok)
            tok))))))

(defun %reg-detect-host-wlroots ()
  (when (%build-find-program "ldconfig")
    (multiple-value-bind (rc out)
        (%reg-run "ldconfig" '("-p") :check nil :stage :abi)
      (when (zerop rc)
        (let ((best nil)
              (prefix "libwlroots-"))
          (with-input-from-string (in out)
            (loop for line = (read-line in nil nil)
                  while line
                  for pos = (search prefix line)
                  when pos do
                    (let* ((vstart (+ pos (length prefix)))
                           (so-pos (search ".so" line :start2 vstart)))
                      (when (and so-pos (> so-pos vstart))
                        (let ((ver (subseq line vstart so-pos)))
                          (when (and (%reg-parse-version-parts ver)
                                     (or (null best) (version>= ver best)))
                            (setf best ver)))))))
          best)))))

(defun detect-host-abi ()
  "Detect the running host's ABI capabilities as a pure-data plist."
  (list :arch (detect-host-arch)
        :glibc (%reg-detect-host-glibc)
        :wlroots (%reg-detect-host-wlroots)))

(defun check-generation-abi (entry-or-requires &key (host-abi (detect-host-abi)) entry-arch)
  "Check whether ENTRY-OR-REQUIRES is ABI-compatible with HOST-ABI.
Returns (values compatible-p reasons-list)."
  (let* ((reqs (if (%reg-plist-has-key-p entry-or-requires :abi-requires)
                   (getf entry-or-requires :abi-requires)
                   (if (%reg-plist-has-key-p entry-or-requires :id)
                       nil
                       entry-or-requires)))
         (req-arch (or entry-arch (getf reqs :arch)))
         (req-glibc (getf reqs :glibc-min))
         (req-wlr (getf reqs :wlroots))
         (host-arch (getf host-abi :arch))
         (host-glibc (getf host-abi :glibc))
         (host-wlr (getf host-abi :wlroots))
         (reasons nil))
    (when (and req-arch (not (eq req-arch :any)) (not (eq req-arch host-arch)))
      (push (format nil "Architecture mismatch: bundle requires ~(~A~), host is ~(~A~)"
                    req-arch host-arch)
            reasons))
    (when req-glibc
      (cond
        ((null host-glibc)
         (push (format nil "glibc mismatch: bundle requires >= ~A, host glibc version unknown"
                       req-glibc)
               reasons))
        ((not (version>= host-glibc req-glibc))
         (push (format nil "glibc too old: bundle requires >= ~A, host has ~A"
                       req-glibc host-glibc)
               reasons))))
    (when req-wlr
      (cond
        ((null host-wlr)
         (push (format nil "wlroots missing: bundle requires libwlroots-~A.so" req-wlr)
               reasons))
        ((not (string= host-wlr req-wlr))
         (push (format nil "wlroots SONAME mismatch: bundle requires ~A, host has ~A"
                       req-wlr host-wlr)
               reasons))))
    (setf reasons (nreverse reasons))
    (values (null reasons) reasons)))

;;; ---------------------------------------------------------------------------
;;; Pluggable CLOS `generation-registry-provider` protocol
;;; ---------------------------------------------------------------------------

(defclass generation-registry-provider ()
  ((name         :initarg :name         :reader registry-name         :type string)
   (kind         :initarg :kind         :reader registry-kind         :type keyword)
   (url          :initarg :url          :reader registry-url          :type string)
   (trusted-keys :initarg :trusted-keys :reader registry-trusted-keys :initform nil)
   (priority     :initarg :priority     :reader registry-priority     :initform 100)
   (enabled-p    :initarg :enabled-p    :reader registry-enabled-p    :initform t))
  (:documentation "Base CLOS protocol class for pluggable generation registry transports."))

(defgeneric registry-fetch-index (provider)
  (:documentation "Fetch index.sexp and optional index.sexp.sig from PROVIDER.
Returns (values index-text sig-text-or-nil). Signals REGISTRY-ERROR if index is missing."))

(defgeneric registry-fetch-blob (provider blob-rel-path dest-path &key on-progress)
  (:documentation "Fetch BLOB-REL-PATH from PROVIDER into DEST-PATH. Returns DEST-PATH."))

(defgeneric registry-publish-bundle (provider &key blob-path blob-rel-path index-text sig-text on-progress)
  (:documentation "Publish BLOB-PATH, INDEX-TEXT, and optional SIG-TEXT atomically to PROVIDER."))

;;; --- 1. Local directory provider (:local-dir) ---

(defclass local-dir-registry-provider (generation-registry-provider)
  ((root-dir :initarg :root-dir :reader registry-root-dir))
  (:default-initargs :kind :local-dir))

(defun make-local-dir-registry-provider (&key (name "local") root-dir trusted-keys (priority 100) (enabled-p t))
  (let* ((clean (if (and (>= (length root-dir) 7) (string= root-dir "file://" :end1 7))
                    (subseq root-dir 7)
                    root-dir))
         (norm (string-right-trim "/" clean)))
    (make-instance 'local-dir-registry-provider
                   :name name
                   :kind :local-dir
                   :url root-dir
                   :root-dir norm
                   :trusted-keys trusted-keys
                   :priority priority
                   :enabled-p enabled-p)))

(defmethod registry-fetch-index ((provider local-dir-registry-provider))
  (let* ((root (registry-root-dir provider))
         (idx-path (format nil "~A/index.sexp" root))
         (sig-path (format nil "~A/index.sexp.sig" root)))
    (values (%reg-read-text-file idx-path :fetch)
            (when (%build-file-p sig-path)
              (%reg-read-text-file sig-path :fetch)))))

(defmethod registry-fetch-blob ((provider local-dir-registry-provider) blob-rel-path dest-path &key on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :fetch "Unsafe blob path: ~S" blob-rel-path))
  (let ((src (format nil "~A/~A" (registry-root-dir provider) blob-rel-path)))
    (unless (%build-file-p src)
      (%reg-error :fetch "Blob not found in local registry: ~A" src))
    (%build-copy-file src dest-path #o644)
    dest-path))

(defmethod registry-publish-bundle ((provider local-dir-registry-provider)
                                    &key blob-path blob-rel-path index-text sig-text on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :publish "Unsafe blob path: ~S" blob-rel-path))
  (unless (%build-file-p blob-path)
    (%reg-error :publish "Source bundle file missing: ~A" blob-path))
  (let* ((root (registry-root-dir provider))
         (blobs-dir (format nil "~A/blobs" root))
         (blob-dest (format nil "~A/~A" root blob-rel-path))
         (blob-tmp (format nil "~A.tmp.~A" blob-dest (%reg-next-nonce)))
         (idx-path (format nil "~A/index.sexp" root))
         (sig-path (format nil "~A/index.sexp.sig" root)))
    (%build-ensure-dir root #o755)
    (%build-ensure-dir blobs-dir #o755)
    ;; Upload blob first (atomic tmp + rename)
    (unwind-protect
         (progn
           (%build-copy-file blob-path blob-tmp #o644)
           (sb-posix:rename blob-tmp blob-dest)
           (setf blob-tmp nil))
      (when (and blob-tmp (%exists-p blob-tmp))
        (ignore-errors (sb-posix:unlink blob-tmp))))
    ;; Write signature (if present) and index atomically
    (when sig-text
      (%reg-write-file-atomic sig-path sig-text :mode #o644))
    (%reg-write-file-atomic idx-path index-text :mode #o644)
    (list :blob-dest blob-dest :index-path idx-path :sig-path (when sig-text sig-path))))

;;; --- 2. SSH / SCP provider (:ssh) ---

(defclass ssh-registry-provider (generation-registry-provider)
  ((ssh-user :initarg :ssh-user :reader registry-ssh-user :initform nil)
   (ssh-host :initarg :ssh-host :reader registry-ssh-host)
   (ssh-port :initarg :ssh-port :reader registry-ssh-port :initform nil)
   (remote-path :initarg :remote-path :reader registry-remote-path))
  (:default-initargs :kind :ssh))

(defun make-ssh-registry-provider (&key (name "ssh") url trusted-keys (priority 100) (enabled-p t))
  (let ((parsed (parse-ssh-registry-url url)))
    (make-instance 'ssh-registry-provider
                   :name name
                   :kind :ssh
                   :url url
                   :ssh-user (getf parsed :user)
                   :ssh-host (getf parsed :host)
                   :ssh-port (getf parsed :port)
                   :remote-path (getf parsed :path)
                   :trusted-keys trusted-keys
                   :priority priority
                   :enabled-p enabled-p)))

(defun %ssh-target (provider)
  (if (registry-ssh-user provider)
      (format nil "~A@~A" (registry-ssh-user provider) (registry-ssh-host provider))
      (registry-ssh-host provider)))

(defun %ssh-base-args (provider)
  (append '("-o" "BatchMode=yes")
          (when (registry-ssh-port provider)
            (list "-p" (princ-to-string (registry-ssh-port provider))))
          (list (%ssh-target provider))))

(defun %scp-base-args (provider)
  (append '("-B" "-q")
          (when (registry-ssh-port provider)
            (list "-P" (princ-to-string (registry-ssh-port provider))))))

(defmethod registry-fetch-index ((provider ssh-registry-provider))
  (let* ((tmp-dir (%reg-make-temp-dir "lilac-ssh-reg"))
         (local-idx (format nil "~A/index.sexp" tmp-dir))
         (local-sig (format nil "~A/index.sexp.sig" tmp-dir))
         (target (%ssh-target provider))
         (rpath (registry-remote-path provider)))
    (unwind-protect
         (progn
           (%reg-run "scp"
                     (append (%scp-base-args provider)
                             (list (format nil "~A:~A/index.sexp" target rpath)
                                   local-idx))
                     :check t :stage :fetch)
           (multiple-value-bind (rc-sig)
               (%reg-run "scp"
                         (append (%scp-base-args provider)
                                 (list (format nil "~A:~A/index.sexp.sig" target rpath)
                                       local-sig))
                         :check nil :stage :fetch)
             (values (%reg-read-text-file local-idx :fetch)
                     (when (and (zerop rc-sig) (%build-file-p local-sig))
                       (%reg-read-text-file local-sig :fetch)))))
      (%reg-remove-tree tmp-dir))))

(defmethod registry-fetch-blob ((provider ssh-registry-provider) blob-rel-path dest-path &key on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :fetch "Unsafe blob path: ~S" blob-rel-path))
  (ensure-directories-exist (sb-ext:parse-native-namestring dest-path))
  (%reg-run "scp"
            (append (%scp-base-args provider)
                    (list (format nil "~A:~A/~A"
                                  (%ssh-target provider)
                                  (registry-remote-path provider)
                                  blob-rel-path)
                          dest-path))
            :check t :stage :fetch)
  dest-path)

(defmethod registry-publish-bundle ((provider ssh-registry-provider)
                                    &key blob-path blob-rel-path index-text sig-text on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :publish "Unsafe blob path: ~S" blob-rel-path))
  (unless (%build-file-p blob-path)
    (%reg-error :publish "Source bundle file missing: ~A" blob-path))
  (let* ((tmp-dir (%reg-make-temp-dir "lilac-ssh-pub"))
         (local-idx (format nil "~A/index.sexp" tmp-dir))
         (local-sig (format nil "~A/index.sexp.sig" tmp-dir))
         (target (%ssh-target provider))
         (rpath (registry-remote-path provider))
         (stamp (%reg-next-nonce))
         (rblob (format nil "~A/~A" rpath blob-rel-path))
         (rblob-tmp (format nil "~A.tmp.~A" rblob stamp))
         (ridx (format nil "~A/index.sexp" rpath))
         (ridx-tmp (format nil "~A.tmp.~A" ridx stamp))
         (rsig (format nil "~A/index.sexp.sig" rpath))
         (rsig-tmp (format nil "~A.tmp.~A" rsig stamp)))
    (unwind-protect
         (progn
           (%reg-write-file-atomic local-idx index-text :mode #o644)
           (when sig-text
             (%reg-write-file-atomic local-sig sig-text :mode #o644))
           ;; Ensure remote root & blobs/ exist (paths are strictly validated [A-Za-z0-9/._-])
           (%reg-run "ssh"
                     (append (%ssh-base-args provider)
                             (list (format nil "mkdir -p ~A/blobs" rpath)))
                     :check t :stage :publish)
           ;; Upload blob to temp path and atomically rename
           (%reg-run "scp"
                     (append (%scp-base-args provider)
                             (list blob-path (format nil "~A:~A" target rblob-tmp)))
                     :check t :stage :publish)
           (%reg-run "ssh"
                     (append (%ssh-base-args provider)
                             (list (format nil "mv -f ~A ~A" rblob-tmp rblob)))
                     :check t :stage :publish)
           ;; Upload sig (when present) and index to temp paths, then rename
           (when sig-text
             (%reg-run "scp"
                       (append (%scp-base-args provider)
                               (list local-sig (format nil "~A:~A" target rsig-tmp)))
                       :check t :stage :publish))
           (%reg-run "scp"
                     (append (%scp-base-args provider)
                             (list local-idx (format nil "~A:~A" target ridx-tmp)))
                     :check t :stage :publish)
           (%reg-run "ssh"
                     (append (%ssh-base-args provider)
                             (list (if sig-text
                                       (format nil "mv -f ~A ~A && mv -f ~A ~A"
                                               rsig-tmp rsig ridx-tmp ridx)
                                       (format nil "mv -f ~A ~A" ridx-tmp ridx))))
                     :check t :stage :publish)
           (list :blob-dest rblob :index-path ridx :sig-path (when sig-text rsig)))
      (%reg-remove-tree tmp-dir))))

;;; --- 3. HTTP/HTTPS read-only provider (:http) & Herbarium server provider (:herbarium) ---

(defclass http-registry-provider (generation-registry-provider)
  ((base-url   :initarg :base-url   :reader registry-base-url)
   (token-file :initarg :token-file :reader registry-token-file :initform nil)
   (token-env  :initarg :token-env  :reader registry-token-env  :initform nil)
   (ca-cert    :initarg :ca-cert    :reader registry-ca-cert    :initform nil))
  (:default-initargs :kind :http))

(defun make-http-registry-provider (&key (name "http") url trusted-keys (priority 100) (enabled-p t)
                                         token-file token-env ca-cert)
  (unless (and (stringp url)
               (or (and (>= (length url) 7) (string= url "http://" :end1 7))
                   (and (>= (length url) 8) (string= url "https://" :end1 8))))
    (%reg-error :config "HTTP registry URL must start with http:// or https:// (got ~S)" url))
  (make-instance 'http-registry-provider
                 :name name
                 :kind :http
                 :url url
                 :base-url (string-right-trim "/" url)
                 :token-file token-file
                 :token-env token-env
                 :ca-cert ca-cert
                 :trusted-keys trusted-keys
                 :priority priority
                 :enabled-p enabled-p))

(defun %reg-expand-home (path)
  (if (and (stringp path) (>= (length path) 2) (string= path "~/" :end1 2))
      (let ((home (sb-ext:posix-getenv "HOME")))
        (if (and home (plusp (length home)))
            (format nil "~A/~A" (string-right-trim "/" home) (subseq path 2))
            path))
      path))

(defun %reg-resolve-auth-token (provider)
  "Resolve bearer token from :token-env or :token-file (never exposed on argv)."
  (let* ((env-name (registry-token-env provider))
         (env-val (when env-name (sb-ext:posix-getenv env-name))))
    (cond
      ((and env-val (plusp (length (%reg-trim env-val))))
       (%reg-trim env-val))
      ((registry-token-file provider)
       (let ((p (%reg-expand-home (registry-token-file provider))))
         (when (%build-file-p p)
           (let ((v (%reg-trim (%reg-read-text-file p :auth))))
             (when (plusp (length v)) v)))))
      (t nil))))

(defun %reg-with-curl-auth-args (provider fn)
  "Invoke FN with extra curl argv containing --cacert (when configured) and a 0600 temp -K config file when a bearer token is present."
  (let* ((tok (%reg-resolve-auth-token provider))
         (ca-raw (registry-ca-cert provider))
         (ca-path (when ca-raw (%reg-expand-home ca-raw)))
         (ca-args (when ca-path
                    (unless (%build-file-p ca-path)
                      (%reg-error :config "Registry ~A :ca-cert file not found: ~A"
                                  (registry-name provider) ca-path))
                    (list "--cacert" ca-path))))
    (if (null tok)
        (funcall fn ca-args)
        (progn
          (when (or (find #\" tok) (find #\Newline tok) (find #\Return tok))
            (%reg-error :auth "Invalid character in bearer token for registry ~A" (registry-name provider)))
          (let* ((tmp-dir (%reg-make-temp-dir "lilac-curl-auth"))
                 (cfg-file (format nil "~A/curl.cfg" tmp-dir)))
            (unwind-protect
                 (progn
                   (%reg-write-file-atomic cfg-file
                                           (format nil "header = \"Authorization: Bearer ~A\"~%" tok)
                                           :mode #o600)
                   (funcall fn (append ca-args (list "-K" cfg-file))))
              (%reg-remove-tree tmp-dir)))))))

(defmethod registry-fetch-index ((provider http-registry-provider))
  (let* ((base (registry-base-url provider))
         (idx-url (format nil "~A/index.sexp" base))
         (sig-url (format nil "~A/index.sexp.sig" base)))
    (%reg-with-curl-auth-args
     provider
     (lambda (auth-args)
       (multiple-value-bind (rc out)
           (%reg-run "curl" (append auth-args (list "-fsSL" "--" idx-url)) :check t :stage :fetch)
         (declare (ignore rc))
         (multiple-value-bind (rc-sig out-sig)
             (%reg-run "curl" (append auth-args (list "-fsSL" "--" sig-url)) :check nil :stage :fetch)
           (values out
                   (when (and (zerop rc-sig) (plusp (length out-sig)))
                     out-sig))))))))

(defmethod registry-fetch-blob ((provider http-registry-provider) blob-rel-path dest-path &key on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :fetch "Unsafe blob path: ~S" blob-rel-path))
  (ensure-directories-exist (sb-ext:parse-native-namestring dest-path))
  (%reg-with-curl-auth-args
   provider
   (lambda (auth-args)
     (%reg-run "curl"
               (append auth-args
                       (list "-fsSL" "-o" dest-path "--"
                             (format nil "~A/~A" (registry-base-url provider) blob-rel-path)))
               :check t :stage :fetch)))
  dest-path)

(defmethod registry-publish-bundle ((provider http-registry-provider)
                                    &key blob-path blob-rel-path index-text sig-text on-progress)
  (declare (ignore blob-path blob-rel-path index-text sig-text on-progress))
  (%reg-error :publish "HTTP registry ~A is read-only; publish using :herbarium, :ssh, or :local-dir"
              (registry-name provider)))

;;; --- 4. Authenticated Herbarium HTTP/1.1 provider (:herbarium) ---

(defclass herbarium-registry-provider (http-registry-provider)
  ()
  (:default-initargs :kind :herbarium))

(defun make-herbarium-registry-provider (&key (name "herbarium") url trusted-keys (priority 100)
                                              (enabled-p t) token-file token-env ca-cert)
  (unless (and (stringp url)
               (or (and (>= (length url) 7) (string= url "http://" :end1 7))
                   (and (>= (length url) 8) (string= url "https://" :end1 8))))
    (%reg-error :config "Herbarium registry URL must start with http:// or https:// (got ~S)" url))
  (make-instance 'herbarium-registry-provider
                 :name name
                 :kind :herbarium
                 :url url
                 :base-url (string-right-trim "/" url)
                 :token-file token-file
                 :token-env token-env
                 :ca-cert ca-cert
                 :trusted-keys trusted-keys
                 :priority priority
                 :enabled-p enabled-p))

(defun %reg-herbarium-post-sexp (provider endpoint payload stage)
  (unless (typep provider 'herbarium-registry-provider)
    (%reg-error stage "Operation ~A requires a :herbarium registry provider (got ~S)"
                endpoint (registry-kind provider)))
  (let* ((url (format nil "~A~A" (registry-base-url provider) endpoint))
         (text (with-standard-io-syntax
                 (let ((*print-case* :downcase)
                       (*print-pretty* nil)
                       (*print-readably* nil))
                   (format nil "~S~%" payload))))
         (tmp-dir (%reg-make-temp-dir "lilac-herb-post"))
         (body-file (format nil "~A/body.sexp" tmp-dir)))
    (unwind-protect
         (%reg-with-curl-auth-args
          provider
          (lambda (auth-args)
            (%reg-write-file-atomic body-file text :mode #o600)
            (multiple-value-bind (rc out)
                (%reg-run "curl"
                          (append auth-args
                                  (list "-fsSL" "-X" "POST"
                                        "-H" "Content-Type: application/x-sexp"
                                        "--data-binary" (format nil "@~A" body-file)
                                        "--" url))
                          :check t :stage stage)
              (declare (ignore rc))
              (let ((resp (%reg-read-pure-data-string out stage)))
                (unless (getf resp :ok)
                  (%reg-error stage "Herbarium ~A rejected: ~S" endpoint resp))
                resp))))
      (%reg-remove-tree tmp-dir))))

(defun herbarium-list-channels (provider)
  "Fetch compact channel summary from a :herbarium provider via GET /v1/channels."
  (unless (typep provider 'herbarium-registry-provider)
    (%reg-error :fetch "herbarium-list-channels requires a :herbarium registry provider"))
  (let ((url (format nil "~A/v1/channels" (registry-base-url provider))))
    (%reg-with-curl-auth-args
     provider
     (lambda (auth-args)
       (multiple-value-bind (rc out)
           (%reg-run "curl" (append auth-args (list "-fsSL" "--" url)) :check t :stage :fetch)
         (declare (ignore rc))
         (let ((resp (%reg-read-pure-data-string out :fetch)))
           (unless (getf resp :ok)
             (%reg-error :fetch "Herbarium /v1/channels failed: ~S" resp))
           resp))))))

(defun promote-remote-generation (provider &key from-channel to-channel gen-id (set-latest t))
  "Promote GEN-ID (or source :latest) from FROM-CHANNEL to TO-CHANNEL on a :herbarium server."
  (unless (and (%reg-safe-token-p from-channel :allow-slash t)
               (%reg-safe-token-p to-channel :allow-slash t))
    (%reg-error :promote "Invalid source or target channel name"))
  (when (and gen-id (not (%slug-p gen-id)))
    (%reg-error :promote "Invalid generation ID: ~S" gen-id))
  (%reg-herbarium-post-sexp
   provider "/v1/promote"
   (append (list :from-channel from-channel
                 :to-channel to-channel
                 :set-latest (and set-latest t))
           (when gen-id (list :id gen-id)))
   :promote))

(defun gc-remote-registry (provider &key keep-per-channel (grace-seconds 300) (dry-run t))
  "Run mark-and-sweep GC on a :herbarium server (dry-run T by default)."
  (when (and keep-per-channel (not (and (integerp keep-per-channel) (plusp keep-per-channel))))
    (%reg-error :gc ":keep-per-channel must be a positive integer"))
  (unless (and (integerp grace-seconds) (>= grace-seconds 0))
    (%reg-error :gc ":grace-seconds must be a non-negative integer"))
  (%reg-herbarium-post-sexp
   provider "/v1/gc"
   (append (list :grace-seconds grace-seconds :dry-run (and dry-run t))
           (when keep-per-channel (list :keep-per-channel keep-per-channel)))
   :gc))

;;; --- Provider factory & config loader ---

(defun make-registry-provider-from-spec (spec)
  "Construct a concrete GENERATION-REGISTRY-PROVIDER from a validated registry entry plist."
  (let* ((norm (%reg-validate-registry-entry spec))
         (name (getf norm :name))
         (kind (getf norm :kind))
         (url (getf norm :url))
         (keys (getf norm :trusted-keys))
         (prio (getf norm :priority))
         (en (getf norm :enabled))
         (tfile (getf norm :token-file))
         (tenv (getf norm :token-env))
         (cacert (getf norm :ca-cert)))
    (ecase kind
      (:local-dir
       (make-local-dir-registry-provider :name name :root-dir url
                                         :trusted-keys keys :priority prio :enabled-p en))
      (:ssh
       (make-ssh-registry-provider :name name :url url
                                   :trusted-keys keys :priority prio :enabled-p en))
      (:http
       (make-http-registry-provider :name name :url url
                                    :trusted-keys keys :priority prio :enabled-p en
                                    :token-file tfile :token-env tenv :ca-cert cacert))
      (:herbarium
       (make-herbarium-registry-provider :name name :url url
                                         :trusted-keys keys :priority prio :enabled-p en
                                         :token-file tfile :token-env tenv :ca-cert cacert)))))

(defun load-registry-providers (&key (path *default-registries-config-path*) (include-disabled nil))
  "Load configured registry providers from PATH, sorted by ascending priority."
  (let* ((cfg (read-registries-config path))
         (providers (loop for spec in (getf cfg :registries)
                          when (or include-disabled (getf spec :enabled))
                            collect (make-registry-provider-from-spec spec))))
    (stable-sort providers #'< :key #'registry-priority)))

(defun default-registry-channel (slot &optional (arch (detect-host-arch)))
  "Return the standard multi-arch registry channel name for SLOT and ARCH (e.g. \"desktop/x86_64\")."
  (unless (%reg-valid-slot-p slot)
    (%reg-error :config "Invalid generation slot ~S" slot))
  (unless (member arch *registry-allowed-arches* :test #'eq)
    (%reg-error :config "Unsupported registry arch ~S" arch))
  (format nil "~(~A~)/~(~A~)" slot arch))

(defun host-abi-requires (&optional (host-abi (detect-host-abi)))
  "Build an :abi-requires plist from HOST-ABI (omitting unknown fields)."
  (let ((glibc (getf host-abi :glibc))
        (wlr (getf host-abi :wlroots)))
    (append (when glibc (list :glibc-min glibc))
            (when wlr (list :wlroots wlr)))))

(defun resolve-registries-config-path (&optional explicit-path)
  "Resolve registries.sexp path: EXPLICIT-PATH > $LILAC_REGISTRIES_CONFIG > ~/.config/lilac/registries.sexp > /etc/lilac/registries.sexp."
  (cond
    ((and (stringp explicit-path) (plusp (length explicit-path)))
     explicit-path)
    ((let ((env (sb-ext:posix-getenv "LILAC_REGISTRIES_CONFIG")))
       (when (and env (plusp (length env))) env)))
    ((let ((home (sb-ext:posix-getenv "HOME")))
       (when (and home (plusp (length home)))
         (let ((user-cfg (format nil "~A/.config/lilac/registries.sexp"
                                 (string-right-trim "/" home))))
           (when (%build-file-p user-cfg)
             user-cfg)))))
    (t *default-registries-config-path*)))

(defun %reg-direct-url-kind (target)
  (cond
    ((not (stringp target)) nil)
    ((and (>= (length target) 6) (string= target "ssh://" :end1 6)) :ssh)
    ((or (and (>= (length target) 7) (string= target "http://" :end1 7))
         (and (>= (length target) 8) (string= target "https://" :end1 8))) :http)
    ((or (and (>= (length target) 7) (string= target "file://" :end1 7))
         (and (plusp (length target)) (char= (char target 0) #\/))) :local-dir)
    (t nil)))

(defun resolve-registry-provider (name-or-url &key config-path (include-disabled nil) trusted-keys)
  "Resolve NAME-OR-URL to a GENERATION-REGISTRY-PROVIDER.
Accepts an existing provider instance, a direct URL/path (ssh://, http(s)://, file://, /dir),
a configured registry name from registries.sexp, or NIL for the highest-priority enabled registry."
  (when (typep name-or-url 'generation-registry-provider)
    (return-from resolve-registry-provider name-or-url))
  (let ((direct-kind (%reg-direct-url-kind name-or-url)))
    (when direct-kind
      (return-from resolve-registry-provider
        (make-registry-provider-from-spec
         (list :name "direct"
               :kind direct-kind
               :url name-or-url
               :trusted-keys (or trusted-keys nil)
               :priority 0
               :enabled t)))))
  (let* ((cfg-path (resolve-registries-config-path config-path))
         (providers (load-registry-providers :path cfg-path :include-disabled include-disabled)))
    (when (null providers)
      (%reg-error :config "No enabled registries configured in ~A" cfg-path))
    (if (null name-or-url)
        (first providers)
        (or (find name-or-url providers :key #'registry-name :test #'string=)
            (%reg-error :config "Registry ~S not found in ~A (configured: ~{~A~^, ~})"
                        name-or-url cfg-path (mapcar #'registry-name providers))))))

(defun list-remote-generations (provider &key slot arch channel
                                              (host-abi (detect-host-abi))
                                              (require-signature t))
  "Fetch index from PROVIDER, verify Ed25519 signature (fail-closed by default),
and return (values entries signature-result index) where each entry is a pure-data plist
annotated with :registry, :channel, :slot, :arch, :latest-p, :abi-compatible-p, and :abi-reasons."
  (multiple-value-bind (index-text sig-text)
      (registry-fetch-index provider)
    (let ((sig-result nil))
      (when require-signature
        (unless sig-text
          (%reg-error :verify "Fail-closed: registry ~A returned no index.sexp.sig"
                      (registry-name provider)))
        (let* ((tmp-dir (%reg-make-temp-dir "lilac-reg-list"))
               (tmp-idx (format nil "~A/index.sexp" tmp-dir))
               (tmp-sig (format nil "~A/index.sexp.sig" tmp-dir)))
          (unwind-protect
               (progn
                 (%reg-write-file-atomic tmp-idx index-text :mode #o600)
                 (%reg-write-file-atomic tmp-sig sig-text :mode #o600)
                 (setf sig-result
                       (verify-registry-index-signature
                        tmp-idx tmp-sig (registry-trusted-keys provider))))
            (%reg-remove-tree tmp-dir))))
      (let* ((index (read-registry-index-string index-text))
             (rows nil))
        (dolist (ch (getf index :channels))
          (let ((ch-name (getf ch :name))
                (ch-slot (getf ch :slot))
                (ch-arch (getf ch :arch))
                (ch-latest (getf ch :latest)))
            (when (and (or (null channel) (string= channel ch-name))
                       (or (null slot) (eq slot ch-slot))
                       (or (null arch) (eq arch ch-arch)))
              (dolist (entry (getf ch :entries))
                (multiple-value-bind (compat-p reasons)
                    (check-generation-abi entry :host-abi host-abi :entry-arch ch-arch)
                  (push (list :registry (registry-name provider)
                              :channel ch-name
                              :slot ch-slot
                              :arch ch-arch
                              :id (getf entry :id)
                              :latest-p (and ch-latest (string= ch-latest (getf entry :id)))
                              :created-at (getf entry :created-at)
                              :size-bytes (getf entry :size-bytes)
                              :sha256 (getf entry :sha256)
                              :blob (getf entry :blob)
                              :description (or (getf entry :description) "")
                              :abi-requires (getf entry :abi-requires)
                              :abi-compatible-p compat-p
                              :abi-reasons reasons
                              :world (%reg-entry-world entry)
                              :git (getf entry :git))
                        rows))))))
        (values (nreverse rows) sig-result index)))))

;;; ---------------------------------------------------------------------------
;;; GUI-ready high-level orchestrators (publish / plan-pull / fetch-verified)
;;; ---------------------------------------------------------------------------

(defun %herbarium-publish-payload (&key channel slot arch id sha256 description
                                        set-latest abi-requires git lease-id)
  "Build pure-data S-expression payload plist for Herbarium /v1/publish endpoints."
  (when lease-id
    (unless (%reg-safe-token-p lease-id)
      (%reg-error :publish "Invalid Herbarium :lease-id ~S" lease-id)))
  (append (list :channel channel
                :slot slot
                :arch arch
                :id id
                :sha256 sha256
                :description (or description "")
                :set-latest (and set-latest t))
          (when abi-requires (list :abi-requires abi-requires))
          (when git (list :git git))
          (when lease-id (list :lease-id lease-id))))

(defgeneric publish-generation-to-registry
    (provider &key bundle-path channel slot arch gen-id description abi-requires git signing-key
                   lease-id set-latest created-at on-progress)
  (:documentation "Hash, index, sign, and atomically publish BUNDLE-PATH to PROVIDER.
Returns a pure-data summary plist."))

(defmethod publish-generation-to-registry ((provider generation-registry-provider)
                                           &key bundle-path channel (slot :desktop)
                                                (arch (detect-host-arch))
                                                gen-id (description "")
                                                abi-requires git signing-key lease-id
                                                (set-latest t)
                                                (created-at (get-universal-time))
                                                on-progress)
  (declare (ignore lease-id))
  (unless (%build-file-p bundle-path)
    (%reg-error :publish "Bundle archive not found: ~A" bundle-path))
  (unless (%reg-safe-token-p channel :allow-slash t)
    (%reg-error :publish "Invalid channel name: ~S" channel))
  (unless (%slug-p gen-id)
    (%reg-error :publish "Invalid generation ID: ~S" gen-id))
  (let ((total 5))
    (%reg-emit-progress on-progress :hash 1 total :running
                        (format nil "Hashing ~A" bundle-path))
    (let* ((sha256 (compute-file-sha256 bundle-path))
           (size-bytes (or (%build-file-size bundle-path) 0))
           (blob-rel (format nil "blobs/~A.tar.zst" sha256)))
      (%reg-emit-progress on-progress :hash 1 total :done
                          (format nil "SHA-256 ~A (~D bytes)" (subseq sha256 0 12) size-bytes))
      (%reg-emit-progress on-progress :fetch-index 2 total :running
                          (format nil "Fetching existing index from ~A" (registry-name provider)))
      (let ((base-index
              (handler-case
                  (multiple-value-bind (idx-text)
                      (registry-fetch-index provider)
                    (read-registry-index-string idx-text))
                (registry-error ()
                  (empty-registry-index :registry (registry-name provider)
                                        :updated-at created-at)))))
        (%reg-emit-progress on-progress :update-index 3 total :running
                            (format nil "Updating channel ~A -> ~A" channel gen-id))
        (let* ((entry (append (list :id gen-id
                                    :created-at created-at
                                    :description description
                                    :blob blob-rel
                                    :sha256 sha256
                                    :size-bytes size-bytes)
                              (when abi-requires (list :abi-requires abi-requires))
                              (when git (list :git git))))
               (new-index (registry-index-upsert-entry
                           base-index
                           :channel channel
                           :slot slot
                           :arch arch
                           :entry entry
                           :set-latest set-latest
                           :updated-at created-at))
               (index-text (render-registry-index-string new-index))
               (sig-text nil)
               (tmp-dir (%reg-make-temp-dir "lilac-reg-pub")))
          (unwind-protect
               (progn
                 (when signing-key
                   (%reg-emit-progress on-progress :sign 4 total :running
                                       "Signing index.sexp with Ed25519 key")
                   (let* ((tmp-idx (format nil "~A/index.sexp" tmp-dir))
                          (tmp-sig (format nil "~A/index.sexp.sig" tmp-dir)))
                     (%reg-write-file-atomic tmp-idx index-text :mode #o644)
                     (sign-registry-index-file tmp-idx signing-key :output-sig-path tmp-sig)
                     (setf sig-text (%reg-read-text-file tmp-sig :sign))))
                 (%reg-emit-progress on-progress :upload 5 total :running
                                     (format nil "Publishing ~A to ~A" gen-id (registry-name provider)))
                 (registry-publish-bundle provider
                                          :blob-path bundle-path
                                          :blob-rel-path blob-rel
                                          :index-text index-text
                                          :sig-text sig-text
                                          :on-progress on-progress)
                 (%reg-emit-progress on-progress :upload 5 total :done
                                     (format nil "Published ~A to ~A/~A"
                                             gen-id (registry-name provider) channel))
                 (list :registry (registry-name provider)
                       :channel channel
                       :slot slot
                       :arch arch
                       :id gen-id
                       :blob blob-rel
                       :sha256 sha256
                       :size-bytes size-bytes
                       :signed-p (not (null sig-text))
                       :index new-index))
            (%reg-remove-tree tmp-dir)))))))

(defmethod publish-generation-to-registry ((provider herbarium-registry-provider)
                                           &key bundle-path channel (slot :desktop)
                                                (arch (detect-host-arch))
                                                gen-id (description "")
                                                abi-requires git signing-key lease-id
                                                (set-latest t)
                                                created-at
                                                on-progress)
  (declare (ignore signing-key created-at))
  (unless (%build-file-p bundle-path)
    (%reg-error :publish "Bundle archive not found: ~A" bundle-path))
  (unless (%reg-safe-token-p channel :allow-slash t)
    (%reg-error :publish "Invalid channel name: ~S" channel))
  (unless (%slug-p gen-id)
    (%reg-error :publish "Invalid generation ID: ~S" gen-id))
  (let ((total 3))
    (%reg-emit-progress on-progress :hash 1 total :running
                        (format nil "Hashing ~A" bundle-path))
    (let* ((sha256 (compute-file-sha256 bundle-path))
           (size-bytes (or (%build-file-size bundle-path) 0))
           (blob-rel (format nil "blobs/~A.tar.zst" sha256))
           (base (registry-base-url provider))
           (put-url (format nil "~A/v1/blobs/~A.tar.zst" base sha256))
           (pub-url (format nil "~A/v1/publish" base))
           (payload (%herbarium-publish-payload
                     :channel channel :slot slot :arch arch :id gen-id
                     :sha256 sha256 :description description
                     :set-latest set-latest :abi-requires abi-requires
                     :git git :lease-id lease-id))
           (payload-text (with-standard-io-syntax
                           (let ((*print-case* :downcase)
                                 (*print-pretty* nil)
                                 (*print-readably* nil))
                             (format nil "~S~%" payload))))
           (tmp-dir (%reg-make-temp-dir "lilac-herb-pub"))
           (payload-file (format nil "~A/publish.sexp" tmp-dir)))
      (%reg-emit-progress on-progress :hash 1 total :done
                          (format nil "SHA-256 ~A (~D bytes)" (subseq sha256 0 12) size-bytes))
      (unwind-protect
           (%reg-with-curl-auth-args
            provider
            (lambda (auth-args)
              (%reg-emit-progress on-progress :upload-blob 2 total :running
                                  (format nil "Uploading ~A to Herbarium ~A"
                                          blob-rel (registry-name provider)))
              (%reg-run "curl"
                        (append auth-args (list "-fsSL" "-X" "PUT" "-T" bundle-path "--" put-url))
                        :check t :stage :publish)
              (%reg-emit-progress on-progress :publish 3 total :running
                                  (format nil "Registering ~A on ~A/~A"
                                          gen-id (registry-name provider) channel))
              (%reg-write-file-atomic payload-file payload-text :mode #o600)
              (multiple-value-bind (rc out)
                  (%reg-run "curl"
                            (append auth-args
                                    (list "-fsSL" "-X" "POST"
                                          "-H" "Content-Type: application/x-sexp"
                                          "--data-binary" (format nil "@~A" payload-file)
                                          "--" pub-url))
                            :check t :stage :publish)
                (declare (ignore rc))
                (let ((resp (%reg-read-pure-data-string out :publish)))
                  (unless (getf resp :ok)
                    (%reg-error :publish "Herbarium publish rejected: ~S" resp))
                  (%reg-emit-progress on-progress :publish 3 total :done
                                      (format nil "Published ~A to Herbarium ~A/~A"
                                              gen-id (registry-name provider) channel))
                  (list :registry (registry-name provider)
                        :channel channel
                        :slot slot
                        :arch arch
                        :id gen-id
                        :blob blob-rel
                        :sha256 sha256
                        :size-bytes size-bytes
                        :signed-p (and (getf resp :signed-p) t))))))
        (%reg-remove-tree tmp-dir)))))

(defun plan-generation-pull (provider
                             &key channel gen-id
                                  (host-abi (detect-host-abi))
                                  (require-signature t)
                                  (allow-abi-mismatch nil)
                                  include-receipt on-progress)
  "Fetch index, verify Ed25519 signature (fail-closed by default), select entry,
and run ABI compatibility preflight. Returns a pure-data pull plan plist."
  (let ((total 3))
    (%reg-emit-progress on-progress :fetch-index 1 total :running
                        (format nil "Fetching index from ~A" (registry-name provider)))
    (multiple-value-bind (index-text sig-text)
        (registry-fetch-index provider)
      (let ((sig-result nil))
        (when require-signature
          (%reg-emit-progress on-progress :verify-signature 2 total :running
                              "Verifying Ed25519 index signature")
          (unless sig-text
            (%reg-error :verify "Fail-closed: registry ~A returned no index.sexp.sig"
                        (registry-name provider)))
          (let* ((tmp-dir (%reg-make-temp-dir "lilac-reg-plan"))
                 (tmp-idx (format nil "~A/index.sexp" tmp-dir))
                 (tmp-sig (format nil "~A/index.sexp.sig" tmp-dir)))
            (unwind-protect
                 (progn
                   (%reg-write-file-atomic tmp-idx index-text :mode #o600)
                   (%reg-write-file-atomic tmp-sig sig-text :mode #o600)
                   (setf sig-result
                         (verify-registry-index-signature
                          tmp-idx tmp-sig (registry-trusted-keys provider))))
              (%reg-remove-tree tmp-dir))))
        (%reg-emit-progress on-progress :preflight 3 total :running
                            (format nil "Checking channel ~A and ABI compatibility" channel))
        (let* ((index (read-registry-index-string index-text))
               (ch (registry-index-find-channel index channel)))
          (unless ch
            (%reg-error :plan "Channel ~S not found in registry ~A" channel (registry-name provider)))
          (let ((entry (registry-index-find-entry ch gen-id)))
            (unless entry
              (%reg-error :plan "Generation ~A not found in channel ~A of registry ~A"
                          (or gen-id "<latest>") channel (registry-name provider)))
            (multiple-value-bind (compat-p reasons)
                (check-generation-abi entry :host-abi host-abi :entry-arch (getf ch :arch))
              (when (and (not compat-p) (not allow-abi-mismatch))
                (%reg-error :abi "ABI incompatibility for ~A/~A: ~{~A~^; ~}"
                            channel (getf entry :id) reasons))
              (%reg-emit-progress on-progress :preflight 3 total :done
                                  (format nil "Ready to fetch ~A (~D bytes)"
                                          (getf entry :id) (getf entry :size-bytes)))
              (list :registry (registry-name provider)
                    :channel channel
                    :slot (getf ch :slot)
                    :arch (getf ch :arch)
                    :id (getf entry :id)
                    :blob (getf entry :blob)
                    :sha256 (getf entry :sha256)
                    :size-bytes (getf entry :size-bytes)
                    :description (getf entry :description)
                    :abi-requires (getf entry :abi-requires)
                    :abi-compatible-p compat-p
                    :abi-reasons reasons
                    :signature sig-result
                    :receipt (when (and include-receipt sig-result)
                               (let* ((principal (getf sig-result :principal))
                                      (n (parse-integer principal :start (length "lilac-signer-"))))
                                 (list :index index-text :signature sig-text
                                       :key (nth (1- n) (registry-trusted-keys provider)))))
                    :entry entry))))))))

(defun fetch-verified-generation-bundle (provider plan dest-path &key on-progress)
  "Download the bundle described by PLAN to DEST-PATH, verify byte size and SHA-256,
and atomically move into place. Deletes partial/corrupt files on failure."
  (let* ((blob (getf plan :blob))
         (expected-sha (getf plan :sha256))
         (expected-size (getf plan :size-bytes))
         (clean-dest (string-right-trim "/" dest-path))
         (tmp-dest (format nil "~A.part.~A" clean-dest (%reg-next-nonce))))
    (unless (and (%reg-safe-blob-relpath-p blob) (%reg-hex64-p expected-sha))
      (%reg-error :fetch "Invalid pull plan: missing :blob or :sha256"))
    (ensure-directories-exist (sb-ext:parse-native-namestring clean-dest))
    (unwind-protect
         (progn
           (%reg-emit-progress on-progress :download 1 2 :running
                               (format nil "Downloading ~A" blob))
           (registry-fetch-blob provider blob tmp-dest :on-progress on-progress)
           (%reg-emit-progress on-progress :verify-blob 2 2 :running
                               "Verifying bundle size and SHA-256 digest")
           (let ((actual-size (%build-file-size tmp-dest)))
             (when (and expected-size (not (eql actual-size expected-size)))
               (%reg-error :verify "Bundle size mismatch for ~A: expected ~D bytes, got ~D"
                           blob expected-size actual-size)))
           (multiple-value-bind (ok actual-sha)
               (verify-file-sha256 tmp-dest expected-sha)
             (unless ok
               (%reg-error :verify "Bundle SHA-256 mismatch for ~A: expected ~A, got ~A"
                           blob expected-sha actual-sha)))
           (sb-posix:rename tmp-dest clean-dest)
           (setf tmp-dest nil)
           (%reg-emit-progress on-progress :verify-blob 2 2 :done
                               (format nil "Verified ~A -> ~A" (getf plan :id) clean-dest))
           clean-dest)
      (when (and tmp-dest (%exists-p tmp-dest))
        (ignore-errors (sb-posix:unlink tmp-dest))))))

;;; ---------------------------------------------------------------------------
;;; Tier 2 Live Packages Index (/v1/packages/*) — Option A
;;;
;;; Separate signed index (`packages-index.sexp` + `.sig`, exposed at
;;; `/v1/packages/index.sexp`, `/v1/packages/index.sexp.sig`, and
;;; `/v1/packages/publish` on Herbarium) so legacy clients reading `/index.sexp`
;;; never see `:arch :any` channels. Shares Herbarium's Ed25519 key and blobs/.
;;; ---------------------------------------------------------------------------

(defun %reg-pkg-channel-p (channel)
  (and (%reg-safe-token-p channel :allow-slash t)
       (> (length channel) 4)
       (string= channel "pkg/" :end1 4)))

(defgeneric registry-fetch-packages-index (provider)
  (:documentation "Fetch packages-index.sexp and optional packages-index.sexp.sig from PROVIDER.
Returns (values index-text sig-text-or-nil). Signals REGISTRY-ERROR if missing."))

(defgeneric registry-publish-package-bundle (provider &key blob-path blob-rel-path index-text sig-text on-progress)
  (:documentation "Publish a package blob, packages-index.sexp, and optional .sig atomically to PROVIDER."))

(defmethod registry-fetch-packages-index ((provider local-dir-registry-provider))
  (let* ((root (registry-root-dir provider))
         (idx-path (format nil "~A/packages-index.sexp" root))
         (sig-path (format nil "~A/packages-index.sexp.sig" root)))
    (values (%reg-read-text-file idx-path :fetch)
            (when (%build-file-p sig-path)
              (%reg-read-text-file sig-path :fetch)))))

(defmethod registry-publish-package-bundle ((provider local-dir-registry-provider)
                                            &key blob-path blob-rel-path index-text sig-text on-progress)
  (declare (ignore on-progress))
  (unless (%reg-safe-blob-relpath-p blob-rel-path)
    (%reg-error :publish "Unsafe blob path: ~S" blob-rel-path))
  (unless (%build-file-p blob-path)
    (%reg-error :publish "Source bundle file missing: ~A" blob-path))
  (let* ((root (registry-root-dir provider))
         (blobs-dir (format nil "~A/blobs" root))
         (blob-dest (format nil "~A/~A" root blob-rel-path))
         (blob-tmp (format nil "~A.tmp.~A" blob-dest (%reg-next-nonce)))
         (idx-path (format nil "~A/packages-index.sexp" root))
         (sig-path (format nil "~A/packages-index.sexp.sig" root)))
    (%build-ensure-dir root #o755)
    (%build-ensure-dir blobs-dir #o755)
    (unwind-protect
         (progn
           (%build-copy-file blob-path blob-tmp #o644)
           (sb-posix:rename blob-tmp blob-dest)
           (setf blob-tmp nil))
      (when (and blob-tmp (%exists-p blob-tmp))
        (ignore-errors (sb-posix:unlink blob-tmp))))
    (when sig-text
      (%reg-write-file-atomic sig-path sig-text :mode #o644))
    (%reg-write-file-atomic idx-path index-text :mode #o644)
    (list :blob-dest blob-dest :index-path idx-path :sig-path (when sig-text sig-path))))

(defmethod registry-fetch-packages-index ((provider http-registry-provider))
  (let* ((base (registry-base-url provider))
         (idx-url (format nil "~A/v1/packages/index.sexp" base))
         (sig-url (format nil "~A/v1/packages/index.sexp.sig" base)))
    (%reg-with-curl-auth-args
     provider
     (lambda (auth-args)
       (multiple-value-bind (rc out)
           (%reg-run "curl" (append auth-args (list "-fsSL" "--" idx-url)) :check t :stage :fetch)
         (declare (ignore rc))
         (multiple-value-bind (rc-sig out-sig)
             (%reg-run "curl" (append auth-args (list "-fsSL" "--" sig-url)) :check nil :stage :fetch)
           (values out
                   (when (and (zerop rc-sig) (plusp (length out-sig)))
                     out-sig))))))))

(defmethod registry-publish-package-bundle ((provider http-registry-provider)
                                            &key blob-path blob-rel-path index-text sig-text on-progress)
  (declare (ignore blob-path blob-rel-path index-text sig-text on-progress))
  (%reg-error :publish "HTTP registry ~A is read-only; publish packages using :herbarium or :local-dir"
              (registry-name provider)))

(defun list-remote-packages (provider &key channel arch
                                           (host-abi (detect-host-abi))
                                           (require-signature t))
  "Fetch packages-index.sexp from PROVIDER, verify Ed25519 signature (fail-closed by default),
and return (values entries signature-result index)."
  (multiple-value-bind (index-text sig-text)
      (registry-fetch-packages-index provider)
    (let ((sig-result nil))
      (when require-signature
        (unless sig-text
          (%reg-error :verify "Fail-closed: registry ~A returned no packages-index.sexp.sig"
                      (registry-name provider)))
        (let* ((tmp-dir (%reg-make-temp-dir "lilac-pkg-list"))
               (tmp-idx (format nil "~A/packages-index.sexp" tmp-dir))
               (tmp-sig (format nil "~A/packages-index.sexp.sig" tmp-dir)))
          (unwind-protect
               (progn
                 (%reg-write-file-atomic tmp-idx index-text :mode #o600)
                 (%reg-write-file-atomic tmp-sig sig-text :mode #o600)
                 (setf sig-result
                       (verify-registry-index-signature
                        tmp-idx tmp-sig (registry-trusted-keys provider))))
            (%reg-remove-tree tmp-dir))))
      (let* ((index (read-registry-index-string index-text :allowed-arches *package-allowed-arches*))
             (rows nil))
        (dolist (ch (getf index :channels))
          (let ((ch-name (getf ch :name))
                (ch-slot (getf ch :slot))
                (ch-arch (getf ch :arch))
                (ch-latest (getf ch :latest)))
            (when (and (eq ch-slot :pkg)
                       (or (null channel) (string= channel ch-name))
                       (or (null arch) (eq arch ch-arch) (eq ch-arch :any)))
              (dolist (entry (getf ch :entries))
                (multiple-value-bind (compat-p reasons)
                    (check-generation-abi entry :host-abi host-abi :entry-arch ch-arch)
                  (push (list :registry (registry-name provider)
                              :channel ch-name
                              :slot ch-slot
                              :arch ch-arch
                              :id (getf entry :id)
                              :latest-p (and ch-latest (string= ch-latest (getf entry :id)))
                              :created-at (getf entry :created-at)
                              :size-bytes (getf entry :size-bytes)
                              :sha256 (getf entry :sha256)
                              :blob (getf entry :blob)
                              :description (or (getf entry :description) "")
                              :abi-requires (getf entry :abi-requires)
                              :abi-compatible-p compat-p
                              :abi-reasons reasons
                              :git (getf entry :git))
                        rows))))))
        (values (nreverse rows) sig-result index)))))

(defgeneric publish-package-to-registry
    (provider &key bundle-path channel arch entry-id description abi-requires git signing-key
                   lease-id set-latest created-at on-progress)
  (:documentation "Hash, index, sign, and atomically publish a Tier 2 package bundle to PROVIDER."))

(defmethod publish-package-to-registry ((provider generation-registry-provider)
                                        &key bundle-path channel (arch :any) entry-id
                                             (description "") abi-requires git signing-key lease-id
                                             (set-latest t) (created-at (get-universal-time))
                                             on-progress)
  (declare (ignore lease-id))
  (unless (%build-file-p bundle-path)
    (%reg-error :publish "Package bundle archive not found: ~A" bundle-path))
  (unless (%reg-pkg-channel-p channel)
    (%reg-error :publish "Package channel must start with pkg/ (got ~S)" channel))
  (unless (member arch *package-allowed-arches* :test #'eq)
    (%reg-error :publish "Unsupported package arch ~S" arch))
  (unless (%slug-p entry-id)
    (%reg-error :publish "Invalid package entry ID: ~S" entry-id))
  (let* ((sha256 (compute-file-sha256 bundle-path))
         (size-bytes (or (%build-file-size bundle-path) 0))
         (blob-rel (format nil "blobs/~A.tar.zst" sha256))
         (base-index
           (handler-case
               (multiple-value-bind (idx-text)
                   (registry-fetch-packages-index provider)
                 (read-registry-index-string idx-text :allowed-arches *package-allowed-arches*))
             (registry-error ()
               (empty-registry-index :registry (registry-name provider)
                                     :updated-at created-at))))
         (entry (append (list :id entry-id
                              :created-at created-at
                              :description description
                              :blob blob-rel
                              :sha256 sha256
                              :size-bytes size-bytes)
                        (when abi-requires (list :abi-requires abi-requires))
                        (when git (list :git git))))
         (new-index (registry-index-upsert-entry
                     base-index
                     :channel channel
                     :slot :pkg
                     :arch arch
                     :entry entry
                     :set-latest set-latest
                     :updated-at created-at
                     :allowed-arches *package-allowed-arches*))
         (index-text (render-registry-index-string new-index :allowed-arches *package-allowed-arches*))
         (sig-text nil)
         (tmp-dir (%reg-make-temp-dir "lilac-pkg-pub")))
    (unwind-protect
         (progn
           (when signing-key
             (let* ((tmp-idx (format nil "~A/packages-index.sexp" tmp-dir))
                    (tmp-sig (format nil "~A/packages-index.sexp.sig" tmp-dir)))
               (%reg-write-file-atomic tmp-idx index-text :mode #o644)
               (sign-registry-index-file tmp-idx signing-key :output-sig-path tmp-sig)
               (setf sig-text (%reg-read-text-file tmp-sig :sign))))
           (registry-publish-package-bundle provider
                                            :blob-path bundle-path
                                            :blob-rel-path blob-rel
                                            :index-text index-text
                                            :sig-text sig-text
                                            :on-progress on-progress)
           (list :registry (registry-name provider)
                 :channel channel
                 :slot :pkg
                 :arch arch
                 :id entry-id
                 :blob blob-rel
                 :sha256 sha256
                 :size-bytes size-bytes
                 :signed-p (not (null sig-text))
                 :index new-index))
      (%reg-remove-tree tmp-dir))))

(defmethod publish-package-to-registry ((provider herbarium-registry-provider)
                                        &key bundle-path channel (arch :any) entry-id
                                             (description "") abi-requires git signing-key lease-id
                                             (set-latest t) created-at on-progress)
  (declare (ignore signing-key created-at))
  (unless (%build-file-p bundle-path)
    (%reg-error :publish "Package bundle archive not found: ~A" bundle-path))
  (unless (%reg-pkg-channel-p channel)
    (%reg-error :publish "Package channel must start with pkg/ (got ~S)" channel))
  (unless (member arch *package-allowed-arches* :test #'eq)
    (%reg-error :publish "Unsupported package arch ~S" arch))
  (unless (%slug-p entry-id)
    (%reg-error :publish "Invalid package entry ID: ~S" entry-id))
  (let* ((sha256 (compute-file-sha256 bundle-path))
         (size-bytes (or (%build-file-size bundle-path) 0))
         (blob-rel (format nil "blobs/~A.tar.zst" sha256))
         (base (registry-base-url provider))
         (put-url (format nil "~A/v1/blobs/~A.tar.zst" base sha256))
         (pub-url (format nil "~A/v1/packages/publish" base))
         (payload (%herbarium-publish-payload
                   :channel channel :slot :pkg :arch arch :id entry-id
                   :sha256 sha256 :description description
                   :set-latest set-latest :abi-requires abi-requires
                   :git git :lease-id lease-id))
         (payload-text (with-standard-io-syntax
                         (let ((*print-case* :downcase)
                               (*print-pretty* nil)
                               (*print-readably* nil))
                           (format nil "~S~%" payload))))
         (tmp-dir (%reg-make-temp-dir "lilac-herb-pkg-pub"))
         (payload-file (format nil "~A/publish.sexp" tmp-dir)))
    (unwind-protect
         (%reg-with-curl-auth-args
          provider
          (lambda (auth-args)
            (%reg-emit-progress on-progress :upload-blob 1 2 :running
                                (format nil "Uploading ~A to Herbarium ~A"
                                        blob-rel (registry-name provider)))
            (%reg-run "curl"
                      (append auth-args (list "-fsSL" "-X" "PUT" "-T" bundle-path "--" put-url))
                      :check t :stage :publish)
            (%reg-emit-progress on-progress :publish 2 2 :running
                                (format nil "Registering ~A on ~A/~A"
                                        entry-id (registry-name provider) channel))
            (%reg-write-file-atomic payload-file payload-text :mode #o600)
            (multiple-value-bind (rc out)
                (%reg-run "curl"
                          (append auth-args
                                  (list "-fsSL" "-X" "POST"
                                        "-H" "Content-Type: application/x-sexp"
                                        "--data-binary" (format nil "@~A" payload-file)
                                        "--" pub-url))
                          :check t :stage :publish)
              (declare (ignore rc))
              (let ((resp (%reg-read-pure-data-string out :publish)))
                (unless (getf resp :ok)
                  (%reg-error :publish "Herbarium /v1/packages/publish rejected: ~S" resp))
                (list :registry (registry-name provider)
                      :channel channel
                      :slot :pkg
                      :arch arch
                      :id entry-id
                      :blob blob-rel
                      :sha256 sha256
                      :size-bytes size-bytes
                      :signed-p (and (getf resp :signed-p) t))))))
      (%reg-remove-tree tmp-dir))))

(defun plan-package-pull (provider &key channel entry-id
                                        (host-abi (detect-host-abi))
                                        (require-signature t)
                                        (allow-abi-mismatch nil)
                                        include-receipt on-progress)
  "Fetch packages-index.sexp, verify Ed25519 signature (fail-closed by default), select entry,
and run ABI compatibility preflight (with :arch :any compatible on all hosts)."
  (multiple-value-bind (index-text sig-text)
      (registry-fetch-packages-index provider)
    (let ((sig-result nil))
      (when require-signature
        (unless sig-text
          (%reg-error :verify "Fail-closed: registry ~A returned no packages-index.sexp.sig"
                      (registry-name provider)))
        (let* ((tmp-dir (%reg-make-temp-dir "lilac-pkg-plan"))
               (tmp-idx (format nil "~A/packages-index.sexp" tmp-dir))
               (tmp-sig (format nil "~A/packages-index.sexp.sig" tmp-dir)))
          (unwind-protect
               (progn
                 (%reg-write-file-atomic tmp-idx index-text :mode #o600)
                 (%reg-write-file-atomic tmp-sig sig-text :mode #o600)
                 (setf sig-result
                       (verify-registry-index-signature
                        tmp-idx tmp-sig (registry-trusted-keys provider))))
            (%reg-remove-tree tmp-dir))))
      (%reg-emit-progress on-progress :preflight 1 1 :running
                          (format nil "Checking package channel ~A" channel))
      (let* ((index (read-registry-index-string index-text :allowed-arches *package-allowed-arches*))
             (ch (registry-index-find-channel index channel)))
        (unless ch
          (%reg-error :plan "Package channel ~S not found in registry ~A" channel (registry-name provider)))
        (unless (eq (getf ch :slot) :pkg)
          (%reg-error :plan "Channel ~S is not a :pkg channel (slot ~S)" channel (getf ch :slot)))
        (let ((entry (registry-index-find-entry ch entry-id)))
          (unless entry
            (%reg-error :plan "Package ~A not found in channel ~A of registry ~A"
                        (or entry-id "<latest>") channel (registry-name provider)))
          (multiple-value-bind (compat-p reasons)
              (check-generation-abi entry :host-abi host-abi :entry-arch (getf ch :arch))
            (when (and (not compat-p) (not allow-abi-mismatch))
              (%reg-error :abi "ABI incompatibility for ~A/~A: ~{~A~^; ~}"
                          channel (getf entry :id) reasons))
            (list :registry (registry-name provider)
                  :channel channel
                  :slot :pkg
                  :arch (getf ch :arch)
                  :id (getf entry :id)
                  :blob (getf entry :blob)
                  :sha256 (getf entry :sha256)
                  :size-bytes (getf entry :size-bytes)
                  :description (getf entry :description)
                  :abi-requires (getf entry :abi-requires)
                  :abi-compatible-p compat-p
                  :abi-reasons reasons
                  :signature sig-result
                  :receipt (when (and include-receipt sig-result)
                             (let* ((principal (getf sig-result :principal))
                                    (n (parse-integer principal :start (length "lilac-signer-"))))
                               (list :index index-text :signature sig-text
                                     :key (nth (1- n) (registry-trusted-keys provider)))))
                  :entry entry)))))))

(defun fetch-verified-package-bundle (provider plan dest-path &key on-progress)
  "Download and SHA-256 verify the package bundle described by PLAN to DEST-PATH."
  (fetch-verified-generation-bundle provider plan dest-path :on-progress on-progress))
