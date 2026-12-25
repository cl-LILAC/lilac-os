(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; ADR-011 Slice 3: Pluggable Common Lisp Session / Login Manager
;;;
;;; Replaces hardcoded shell/UID-1000 boot hacks with a clean CLOS provider
;;; inside lilac-hostd:
;;;   - Pure-data /etc/lilac/session.sexp (*read-eval* NIL, strict readtable)
;;;   - Pure-Lisp /etc/passwd lookup & runtime-dir/home preparation (zero shell)
;;;   - PAM authentication via lilac-auth (no setuid)
;;;   - Per-user cl-init --serve and optional compositor/command launch via
;;;     lilac-spawn
;;;   - Structured audit trail via audit-policy-event -> lilac-logd
;;; ---------------------------------------------------------------------------

(defparameter *default-session-config-path* "/etc/lilac/session.sexp")
(defparameter *default-session-spawn-helper* "/usr/local/libexec/lilac-spawn")
(defparameter *max-session-config-bytes* 65536)

(define-condition session-provider-error (error)
  ((type    :initarg :type    :reader session-error-type    :initform :operation-failed)
   (message :initarg :message :reader session-error-message :initform "Session operation failed"))
  (:report (lambda (c stream)
             (format stream "~S: ~A" (session-error-type c) (session-error-message c)))))

(defun %session-error (type fmt &rest args)
  (error 'session-provider-error
         :type type
         :message (apply #'format nil fmt args)))

;;; ---------------------------------------------------------------------------
;;; Abstract Session Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass session-provider (host-provider)
  ()
  (:default-initargs :domain :session)
  (:documentation "Abstract host provider managing OS login sessions, runtime dirs, and per-user supervisors."))

(defgeneric provider-list-sessions (provider)
  (:documentation "Return a list of active/locked OS-SESSION objects.")
  (:method ((provider session-provider))
    (%provider-unsupported provider :provider-list-sessions)))

(defgeneric provider-list-session-profiles (provider)
  (:documentation "Return plist (:DEFAULT keyword-or-nil :PROFILES list) describing configured login session profiles.")
  (:method ((provider session-provider))
    (%provider-unsupported provider :provider-list-session-profiles)))

(defgeneric provider-get-session (provider id)
  (:documentation "Return the OS-SESSION object for ID, or NIL if not found.")
  (:method ((provider session-provider) id)
    (declare (ignore id))
    (%provider-unsupported provider :provider-get-session)))

(defgeneric provider-login-session (provider username password &key seat vt command profile skip-auth)
  (:documentation "Authenticate USERNAME (unless SKIP-AUTH) and open a login session, returning OS-SESSION.")
  (:method ((provider session-provider) username password &key seat vt command profile skip-auth)
    (declare (ignore username password seat vt command profile skip-auth))
    (%provider-unsupported provider :provider-login-session)))

(defgeneric provider-logout-session (provider id)
  (:documentation "Terminate session ID, clean up owned resources, and return (:STOPPED T :ID id :USER user).")
  (:method ((provider session-provider) id)
    (declare (ignore id))
    (%provider-unsupported provider :provider-logout-session)))

(defgeneric provider-lock-session (provider id)
  (:documentation "Transition session ID to :LOCKED and return its updated OS-SESSION.")
  (:method ((provider session-provider) id)
    (declare (ignore id))
    (%provider-unsupported provider :provider-lock-session)))

(defgeneric provider-unlock-session (provider id password &key skip-auth)
  (:documentation "Verify session owner's PASSWORD (unless SKIP-AUTH), transition to :ACTIVE, and return OS-SESSION.")
  (:method ((provider session-provider) id password &key skip-auth)
    (declare (ignore id password skip-auth))
    (%provider-unsupported provider :provider-unlock-session)))

(defgeneric provider-reap-sessions (provider)
  (:documentation "Reap exited child processes and close sessions whose managed compositor exited.")
  (:method ((provider session-provider)) 0))

;;; ---------------------------------------------------------------------------
;;; Pure-Lisp Validators & /etc/passwd Lookup
;;; ---------------------------------------------------------------------------

(defun %session-ident-char-p (ch)
  (let ((code (char-code ch)))
    (or (<= (char-code #\A) code (char-code #\Z))
        (<= (char-code #\a) code (char-code #\z))
        (<= (char-code #\0) code (char-code #\9))
        (char= ch #\.)
        (char= ch #\_)
        (char= ch #\-))))

(defun %valid-session-username-p (username)
  (and (stringp username)
       (<= 1 (length username) 64)
       (char/= (char username 0) #\-)
       (string/= username ".")
       (string/= username "..")
       (null (search ".." username))
       (every #'%session-ident-char-p username)))

(defun %valid-session-id-p (id)
  (and (stringp id)
       (<= 1 (length id) 64)
       (char/= (char id 0) #\-)
       (string/= id ".")
       (string/= id "..")
       (null (search ".." id))
       (every #'%session-ident-char-p id)))

(defun %valid-session-seat-p (seat)
  (and (stringp seat)
       (<= 1 (length seat) 64)
       (char/= (char seat 0) #\-)
       (string/= seat ".")
       (string/= seat "..")
       (null (search ".." seat))
       (every #'%session-ident-char-p seat)))

(defun %valid-session-vt-p (vt)
  (or (null vt)
      (typep vt '(integer 1 63))))

(defun %valid-session-abs-path-p (path)
  (and (stringp path)
       (> (length path) 0)
       (char= (char path 0) #\/)
       (null (search ".." path))
       (not (find #\Nul path))
       (not (find #\Newline path))
       (not (find #\Return path))))

(defun %valid-session-command-p (cmd)
  (and (consp cmd)
       (%string-list-p cmd)
       (> (length (first cmd)) 0)
       (every (lambda (arg)
                (and (not (find #\Nul arg))))
              cmd)))

(defun resolve-user-passwd-entry (username &key (passwd-path "/etc/passwd"))
  "Pure-Lisp lookup of USERNAME in PASSWD-PATH.
Rejects invalid usernames (.., /, whitespace, empty, leading '-').
Returns (values uid gid home shell) or (values nil nil nil nil)."
  (unless (%valid-session-username-p username)
    (return-from resolve-user-passwd-entry (values nil nil nil nil)))
  (dolist (line (%policy-read-lines passwd-path))
    (when (and (> (length line) 0) (char/= (char line 0) #\#))
      (let ((fields (%policy-split-char line #\:)))
        (when (and (>= (length fields) 6)
                   (string= (first fields) username))
          (let ((uid (%policy-parse-nonneg-int (third fields)))
                (gid (%policy-parse-nonneg-int (fourth fields)))
                (home (sixth fields))
                (shell (if (and (>= (length fields) 7) (> (length (seventh fields)) 0))
                           (seventh fields)
                           "/bin/sh")))
            (when (and uid gid)
              (return-from resolve-user-passwd-entry
                (values uid
                        gid
                        (if (> (length home) 0) home "/")
                        shell))))))))
  (values nil nil nil nil))

;;; ---------------------------------------------------------------------------
;;; Pure-Data /etc/lilac/session.sexp Loader
;;; ---------------------------------------------------------------------------

(defun %valid-session-env-list-p (env)
  (and (%string-list-p env)
       (every (lambda (entry)
                (let ((eq-pos (position #\= entry)))
                  (and eq-pos (> eq-pos 0)
                       (not (find #\Nul entry))
                       (not (find #\Newline entry))
                       (not (find #\Return entry)))))
              env)))

(defun %valid-session-profile-id-p (id)
  (and (keywordp id)
       (let ((name (symbol-name id)))
         (and (<= 1 (length name) 64)
              (every #'%session-ident-char-p name)))))

(defun %valid-session-label-p (label)
  (and (stringp label)
       (<= 1 (length label) 128)
       (not (find #\Nul label))
       (not (find #\Newline label))
       (not (find #\Return label))))

(defun %valid-session-args-p (args)
  (and (%string-list-p args)
       (every (lambda (arg) (not (find #\Nul arg))) args)))

(defun %validate-session-profile-entry (entry)
  (unless (%plist-p entry)
    (error "Session profile entry must be a plist with unique keyword keys: ~S" entry))
  (loop for (k nil) on entry by #'cddr do
    (unless (member k '(:id :label :command :args :env :working-dir) :test #'eq)
      (error "Unknown key ~S in session profile entry" k)))
  (let* ((id (getf entry :id))
         (label-present (%plist-key-present-p entry :label))
         (label (if label-present
                    (getf entry :label)
                    (when (keywordp id) (string-capitalize (symbol-name id)))))
         (command (getf entry :command))
         (args (getf entry :args))
         (env (getf entry :env))
         (working-dir (getf entry :working-dir)))
    (unless (%valid-session-profile-id-p id)
      (error "Invalid session profile :id ~S (expected keyword)" id))
    (unless (%valid-session-label-p label)
      (error "Invalid session profile :label ~S for ~S" label id))
    (when (and command (not (%valid-session-command-p command)))
      (error "Invalid session profile :command ~S for ~S" command id))
    (when (and args (not (%valid-session-args-p args)))
      (error "Invalid session profile :args ~S for ~S" args id))
    (when (and env (not (%valid-session-env-list-p env)))
      (error "Invalid session profile :env ~S for ~S" env id))
    (when (and working-dir (not (%valid-session-abs-path-p working-dir)))
      (error "Invalid session profile :working-dir ~S for ~S" working-dir id))
    (list :id id
          :label label
          :command command
          :args args
          :env env
          :working-dir working-dir)))

(defun %default-disabled-session-config ()
  (list :version 1
        :mode :disabled
        :seat "seat0"
        :vt 1
        :autologin-user nil
        :manage-compositor nil
        :generation-slot nil
        :generations-root nil
        :runtime-dir-root "/run/user"
        :user-supervisor nil
        :compositor nil
        :compositor-env nil
        :working-dir nil
        :default-session nil
        :sessions nil))

(defun %plist-key-present-p (plist key)
  (loop for (k) on plist by #'cddr thereis (eq k key)))

(defun %validate-session-config (form)
  (unless (%plist-p form)
    (error "Session config must be a plist with unique keyword keys"))
  (loop for (k nil) on form by #'cddr do
    (unless (member k '(:version :mode :seat :vt :autologin-user :manage-compositor
                        :generation-slot :generations-root
                        :runtime-dir-root :user-supervisor :compositor :compositor-env :working-dir
                        :default-session :sessions)
                    :test #'eq)
      (error "Unknown key ~S in session config" k)))
  (let* ((version (if (%plist-key-present-p form :version) (getf form :version) 1))
         (mode (getf form :mode))
         (seat (if (%plist-key-present-p form :seat) (getf form :seat) "seat0"))
         (vt (if (%plist-key-present-p form :vt) (getf form :vt) 1))
         (autologin-user (getf form :autologin-user))
         (manage-compositor (getf form :manage-compositor))
         (generation-slot (getf form :generation-slot))
         (generations-root (getf form :generations-root))
         (runtime-dir-root (if (%plist-key-present-p form :runtime-dir-root)
                               (getf form :runtime-dir-root)
                               "/run/user"))
         (user-supervisor (getf form :user-supervisor))
         (compositor (getf form :compositor))
         (compositor-env (getf form :compositor-env))
         (working-dir (getf form :working-dir))
         (raw-default-session (getf form :default-session))
         (raw-sessions (getf form :sessions))
         (validated-sessions nil)
         (default-session nil))
    (unless (eql version 1)
      (error "Unsupported session config :version ~S (expected 1)" version))
    (unless (member mode '(:autologin :greeter :disabled) :test #'eq)
      (error "Invalid session config :mode ~S (expected :autologin, :greeter, or :disabled)" mode))
    (unless (%valid-session-seat-p seat)
      (error "Invalid session config :seat ~S" seat))
    (unless (%valid-session-vt-p vt)
      (error "Invalid session config :vt ~S (expected integer 1..63 or NIL)" vt))
    (when (and autologin-user (not (%valid-session-username-p autologin-user)))
      (error "Invalid session config :autologin-user ~S" autologin-user))
    (when (and (eq mode :autologin) (null autologin-user))
      (error "Session config :mode :autologin requires :autologin-user"))
    (unless (typep manage-compositor 'boolean)
      (error "Invalid session config :manage-compositor ~S (expected boolean)" manage-compositor))
    (when (and generation-slot (not (keywordp generation-slot)))
      (error "Invalid session config :generation-slot ~S (expected keyword or NIL)" generation-slot))
    (when (and generations-root (not (%valid-session-abs-path-p generations-root)))
      (error "Invalid session config :generations-root ~S" generations-root))
    (unless (and (%valid-session-abs-path-p runtime-dir-root)
                 (string/= (string-right-trim "/" runtime-dir-root) ""))
      (error "Invalid session config :runtime-dir-root ~S" runtime-dir-root))
    (when (and user-supervisor (not (%valid-session-command-p user-supervisor)))
      (error "Invalid session config :user-supervisor ~S" user-supervisor))
    (when (and compositor (not (%valid-session-command-p compositor)))
      (error "Invalid session config :compositor ~S" compositor))
    (when (and compositor-env (not (%valid-session-env-list-p compositor-env)))
      (error "Invalid session config :compositor-env ~S (expected list of KEY=VALUE strings)" compositor-env))
    (when (and working-dir (not (%valid-session-abs-path-p working-dir)))
      (error "Invalid session config :working-dir ~S" working-dir))
    (when raw-sessions
      (unless (and (listp raw-sessions) (null (cdr (last raw-sessions))))
        (error "Invalid session config :sessions ~S (expected proper list)" raw-sessions))
      (let ((seen-ids nil))
        (dolist (entry raw-sessions)
          (let* ((validated (%validate-session-profile-entry entry))
                 (id (getf validated :id)))
            (when (member id seen-ids :test #'eq)
              (error "Duplicate session profile :id ~S in :sessions" id))
            (push id seen-ids)
            (push validated validated-sessions)))
        (setf validated-sessions (nreverse validated-sessions))))
    (cond
      ((null raw-default-session)
       (setf default-session (when validated-sessions (getf (first validated-sessions) :id))))
      ((not (%valid-session-profile-id-p raw-default-session))
       (error "Invalid session config :default-session ~S (expected keyword)" raw-default-session))
      ((null validated-sessions)
       (error "Session config :default-session ~S requires non-empty :sessions" raw-default-session))
      ((not (find raw-default-session validated-sessions :key (lambda (e) (getf e :id)) :test #'eq))
       (error "Session config :default-session ~S does not match any entry in :sessions" raw-default-session))
      (t
       (setf default-session raw-default-session)))
    (list :version version
          :mode mode
          :seat seat
          :vt vt
          :autologin-user autologin-user
          :manage-compositor (and manage-compositor t)
          :generation-slot generation-slot
          :generations-root (when generations-root (string-right-trim "/" generations-root))
          :runtime-dir-root (string-right-trim "/" runtime-dir-root)
          :user-supervisor user-supervisor
          :compositor compositor
          :compositor-env compositor-env
          :working-dir working-dir
          :default-session default-session
          :sessions validated-sessions)))

(defun load-session-config (&key (path *default-session-config-path*))
  "Load and validate pure-data session config from PATH using *READ-EVAL* NIL
and a strict readtable rejecting #, ', `, comma, and |.
Missing PATH returns the safe :DISABLED default configuration."
  (when (null path)
    (return-from load-session-config (%default-disabled-session-config)))
  (check-type path (or string pathname))
  (let ((native (sb-ext:parse-native-namestring (namestring path))))
    (unless (probe-file native)
      (return-from load-session-config (%default-disabled-session-config)))
    (with-open-file (in native :direction :input :external-format :utf-8)
      (let ((len (file-length in)))
        (when (and len (> len *max-session-config-bytes*))
          (error "Session config ~A exceeds maximum size (~D bytes)" path *max-session-config-bytes*)))
      (let ((rt (%make-strict-policy-readtable)))
        (with-standard-io-syntax
          (let ((*readtable* rt)
                (*read-eval* nil)
                (*package* (find-package :cl-lblm)))
            (let* ((eof '#:eof)
                   (form (read in nil eof)))
              (when (eq form eof)
                (error "Session config ~A is empty" path))
              (unless (eq (read in nil eof) eof)
                (error "Session config ~A contains trailing forms" path))
              (%validate-session-config form))))))))

;;; ---------------------------------------------------------------------------
;;; Pure-Lisp Symlink-Safe Filesystem Helpers (Zero Shell)
;;; ---------------------------------------------------------------------------

(defun %session-mkdir-p (dir &optional (mode #o755))
  (let* ((trimmed (string-right-trim "/" dir))
         (parts (remove "" (%policy-split-char trimmed #\/) :test #'string=))
         (cur ""))
    (dolist (part parts)
      (setf cur (concatenate 'string cur "/" part))
      (handler-case
          (sb-posix:mkdir cur #o755)
        (sb-posix:syscall-error (c)
          (unless (= (sb-posix:syscall-errno c) sb-posix:eexist)
            (error c)))))
    (when (and mode (> (length trimmed) 0))
      (sb-posix:chmod trimmed mode))
    trimmed))

(defun %session-safe-chown (path uid gid)
  (handler-case
      (let ((st (sb-posix:lstat path)))
        (unless (sb-posix:s-islnk (sb-posix:stat-mode st))
          (sb-posix:chown path uid gid)))
    (error () nil)))

(defun %session-chown-tree (root uid gid &optional (depth 0))
  (when (> depth 8)
    (return-from %session-chown-tree nil))
  (handler-case
      (let ((st (sb-posix:lstat root)))
        (when (sb-posix:s-islnk (sb-posix:stat-mode st))
          (return-from %session-chown-tree nil))
        (ignore-errors (sb-posix:chown root uid gid))
        (when (sb-posix:s-isdir (sb-posix:stat-mode st))
          (let ((dir (sb-posix:opendir root)))
            (unwind-protect
                 (loop for ent = (sb-posix:readdir dir)
                       until (sb-alien:null-alien ent)
                       for name = (sb-posix:dirent-name ent)
                       unless (or (string= name ".") (string= name ".."))
                         do (%session-chown-tree (concatenate 'string root "/" name)
                                                 uid gid (1+ depth)))
              (ignore-errors (sb-posix:closedir dir))))))
    (error () nil)))

(defun %session-rm-rf-safe (path &optional (depth 0))
  "Recursively remove PATH without ever following symlinks (zero shell)."
  (when (> depth 16)
    (return-from %session-rm-rf-safe nil))
  (handler-case
      (let ((st (sb-posix:lstat path)))
        (if (sb-posix:s-isdir (sb-posix:stat-mode st))
            (progn
              (let ((dir (sb-posix:opendir path)))
                (unwind-protect
                     (loop for ent = (sb-posix:readdir dir)
                           until (sb-alien:null-alien ent)
                           for name = (sb-posix:dirent-name ent)
                           unless (or (string= name ".") (string= name ".."))
                             do (%session-rm-rf-safe (concatenate 'string path "/" name)
                                                     (1+ depth)))
                  (ignore-errors (sb-posix:closedir dir))))
              (sb-posix:rmdir path))
            (sb-posix:unlink path)))
    (error () nil)))

(defun %session-prepare-runtime-dir (runtime-dir uid gid chown-p)
  (%session-mkdir-p runtime-dir #o700)
  (sb-posix:chmod runtime-dir #o700)
  (when chown-p
    (%session-safe-chown runtime-dir uid gid))
  runtime-dir)

(defun %session-prepare-user-home (home uid gid chown-p)
  (when (and (%valid-session-abs-path-p home)
             (string/= (string-right-trim "/" home) ""))
    (let ((base (string-right-trim "/" home)))
      (ignore-errors
        (%session-mkdir-p (concatenate 'string base "/.cache") #o755))
      (ignore-errors
        (%session-mkdir-p (concatenate 'string base "/.config/lilac/services.d") #o755))
      (ignore-errors
        (%session-mkdir-p (concatenate 'string base "/.config/generix/plugins") #o755))
      (ignore-errors
        (%session-mkdir-p (concatenate 'string base "/.local/state") #o755))
      (when (and chown-p (probe-file base))
        (%session-chown-tree base uid gid)))))

;;; ---------------------------------------------------------------------------
;;; Linux Session Provider Implementation
;;; ---------------------------------------------------------------------------

(defstruct (%session-record (:constructor %make-session-record))
  (id nil :type (or null string))
  (seq 0 :type integer)
  (user "" :type string)
  (uid 0 :type integer)
  (gid 0 :type integer)
  (home "/" :type string)
  (shell "/bin/sh" :type string)
  (seat "seat0" :type string)
  (vt nil :type (or null integer))
  (state :opening :type keyword)
  (runtime-dir "" :type string)
  (user-supervisor-pid nil :type (or null integer))
  (compositor-pid nil :type (or null integer))
  (compositor-proc nil)
  ;; Capture the exact selection at launch. Never infer it from the active
  ;; generation at reap time; the user may already have chosen a successor.
  (world-slot nil)
  (world-ledger nil)
  (world-pin nil)
  (trial-token nil)
  (trial-deadline nil)
  (trial-ready-p nil)
  (started-at 0 :type integer)
  (metadata nil :type list))

(defun %session-record->os-session (rec)
  (make-instance 'os-session
                 :id (%session-record-id rec)
                 :user (%session-record-user rec)
                 :uid (%session-record-uid rec)
                 :gid (%session-record-gid rec)
                 :seat (%session-record-seat rec)
                 :vt (%session-record-vt rec)
                 :state (%session-record-state rec)
                 :runtime-dir (%session-record-runtime-dir rec)
                 :user-supervisor-pid (%session-record-user-supervisor-pid rec)
                 :compositor-pid (%session-record-compositor-pid rec)
                 :started-at (%session-record-started-at rec)
                 :metadata (copy-list (%session-record-metadata rec))))

(defclass linux-session-provider (session-provider)
  ((config-path               :initarg :config-path               :reader session-provider-config-path
                              :initform *default-session-config-path*)
   (passwd-path               :initarg :passwd-path               :reader session-provider-passwd-path
                              :initform "/etc/passwd")
   (group-path                :initarg :group-path                :reader session-provider-group-path
                              :initform "/etc/group")
   (runtime-dir-root          :initarg :runtime-dir-root          :reader session-provider-runtime-dir-root
                              :initform "/run/user")
   (runtime-dir-root-explicit :initarg :runtime-dir-root-explicit :reader %session-runtime-dir-root-explicit-p
                              :initform nil)
   (auth-helper               :initarg :auth-helper               :reader session-provider-auth-helper
                              :initform *default-auth-helper-path*)
   (pam-service               :initarg :pam-service               :reader session-provider-pam-service
                              :initform *default-pam-service*)
   (spawn-helper              :initarg :spawn-helper              :reader session-provider-spawn-helper
                              :initform *default-session-spawn-helper*)
   (user-supervisor-cmd       :initarg :user-supervisor-cmd       :reader session-provider-user-supervisor-cmd
                              :initform '("/usr/local/bin/cl-init" "--serve"))
   (user-supervisor-explicit  :initarg :user-supervisor-explicit  :reader %session-user-supervisor-explicit-p
                              :initform nil)
   (logd-socket-path          :initarg :logd-socket-path          :reader session-provider-logd-socket-path
                              :initform *default-logd-socket-path*)
   (cmdline-path              :initarg :cmdline-path              :reader session-provider-cmdline-path
                              :initform "/proc/cmdline")
   (generations-root          :initarg :generations-root          :reader session-provider-generations-root
                              :initform nil)
   (chown-p                   :initarg :chown-p                   :reader session-provider-chown-p
                              :initform (zerop (sb-posix:geteuid)))
   (spawn-fn                  :initarg :spawn-fn                  :reader session-provider-spawn-fn
                              :initform nil)
   (config                    :accessor %session-provider-config
                              :initform (%default-disabled-session-config))
   (next-seq                  :accessor %session-next-seq         :initform 1)
   (records                   :reader   %session-records
                              :initform (make-hash-table :test #'equal))
   (user-supervisors          :reader   %session-user-supervisors
                              :initform (make-hash-table :test #'eql)))
  (:default-initargs :name :linux-session :domain :session)
  (:documentation "Native Common Lisp Linux session/login manager provider for lilac-hostd."))

(defun make-linux-session-provider (&key (name :linux-session)
                                      (config-path *default-session-config-path*)
                                      (passwd-path "/etc/passwd")
                                      (group-path "/etc/group")
                                      (runtime-dir-root "/run/user" runtime-dir-root-supplied-p)
                                      (auth-helper *default-auth-helper-path*)
                                      (pam-service *default-pam-service*)
                                      (spawn-helper *default-session-spawn-helper*)
                                      (user-supervisor-cmd '("/usr/local/bin/cl-init" "--serve")
                                                           user-supervisor-cmd-supplied-p)
                                      (logd-socket-path *default-logd-socket-path*)
                                      (cmdline-path "/proc/cmdline")
                                      (generations-root nil)
                                      (chown-p (zerop (sb-posix:geteuid)))
                                      (spawn-fn nil))
  "Construct a LINUX-SESSION-PROVIDER with injectable paths for hermetic testing."
  (make-instance 'linux-session-provider
                 :name name
                 :config-path config-path
                 :passwd-path passwd-path
                 :group-path group-path
                 :runtime-dir-root (string-right-trim "/" runtime-dir-root)
                 :runtime-dir-root-explicit (and runtime-dir-root-supplied-p t)
                 :auth-helper auth-helper
                 :pam-service pam-service
                 :spawn-helper spawn-helper
                 :user-supervisor-cmd user-supervisor-cmd
                 :user-supervisor-explicit (and user-supervisor-cmd-supplied-p t)
                 :logd-socket-path logd-socket-path
                 :cmdline-path cmdline-path
                 :generations-root (when generations-root (string-right-trim "/" generations-root))
                 :chown-p (and chown-p t)
                 :spawn-fn spawn-fn))

(defun %session-effective-runtime-root (provider)
  (let* ((cfg (%session-provider-config provider))
         (cfg-root (and cfg (getf cfg :runtime-dir-root))))
    (string-right-trim "/"
                       (if (%session-runtime-dir-root-explicit-p provider)
                           (session-provider-runtime-dir-root provider)
                           (or cfg-root (session-provider-runtime-dir-root provider) "/run/user")))))

(defun %session-effective-user-supervisor (provider)
  (let* ((cfg (%session-provider-config provider))
         (cfg-sup (and cfg (getf cfg :user-supervisor))))
    (if (%session-user-supervisor-explicit-p provider)
        (session-provider-user-supervisor-cmd provider)
        (or cfg-sup (session-provider-user-supervisor-cmd provider)))))

(defun %session-resolve-executable (program)
  (when (and (stringp program) (> (length program) 0))
    (cond
      ((char= (char program 0) #\/)
       (when (and (probe-file program)
                  (ignore-errors (zerop (sb-posix:access program sb-posix:x-ok))))
         program))
      ((find #\/ program)
       nil)
      (t
       (dolist (dir '("/usr/local/sbin" "/usr/local/bin" "/usr/sbin" "/usr/bin" "/sbin" "/bin") nil)
         (let ((cand (concatenate 'string dir "/" program)))
           (when (and (probe-file cand)
                      (ignore-errors (zerop (sb-posix:access cand sb-posix:x-ok))))
             (return cand))))))))

(defun %session-read-cmdline-param (cmdline-path key)
  "Read a KEY=VALUE token from CMDLINE-PATH (e.g. /proc/cmdline), returning VALUE or NIL."
  (when (and (stringp cmdline-path) (probe-file cmdline-path))
    (handler-case
        (let* ((line (with-open-file (in cmdline-path :direction :input :external-format :utf-8)
                       (or (read-line in nil "") "")))
               (prefix (concatenate 'string key "="))
               (plen (length prefix)))
          (loop with i = 0
                with n = (length line)
                while (< i n) do
                  (loop while (and (< i n) (member (char line i) '(#\Space #\Tab #\Return))) do (incf i))
                  (let ((start i))
                    (loop while (and (< i n) (not (member (char line i) '(#\Space #\Tab #\Return)))) do (incf i))
                    (when (> i start)
                      (let ((tok (subseq line start i)))
                        (when (and (> (length tok) plen)
                                   (string= tok prefix :end1 plen))
                          (return-from %session-read-cmdline-param (subseq tok plen))))))))
      (error () nil))))

(defun %session-effective-sessions (cfg)
  "Return (values entries default-id) for CFG.
When CFG declares :sessions, return them verbatim. When CFG is a legacy managed
desktop config (:manage-compositor t, :generation-slot :desktop) with no explicit
:sessions list, synthesize :generix (default), :minimal (--minimal), :kms-bridge,
:kms, and :kms-minimal so upgraded hosts expose all optional sessions without
manual edits."
  (let ((explicit (getf cfg :sessions)))
    (cond
      (explicit
       (values explicit (or (getf cfg :default-session) (getf (first explicit) :id))))
      ((and (getf cfg :manage-compositor)
            (eq :desktop (getf cfg :generation-slot)))
       (values (list (list :id :generix :label "Generix Desktop"
                           :command nil :args nil :env nil :working-dir nil)
                     (list :id :minimal :label "Generix Minimal (cadrlet)"
                           :command nil :args '("--minimal") :env nil :working-dir nil)
                     (list :id :kms-bridge :label "Generix KMS + Wayland Bridge (experimental)"
                           :command nil :args '("--backend" "kms" "--with-wl-bridge")
                           :env '("GENERIX_HAL_BACKEND=kms" "GENERIX_WL_BRIDGE=1")
                           :working-dir nil)
                     (list :id :kms :label "Generix Pure KMS (no Wayland)"
                           :command nil :args '("--backend" "kms")
                           :env '("GENERIX_HAL_BACKEND=kms"
                                  "XDG_SESSION_TYPE=unspecified")
                           :working-dir nil)
                     (list :id :kms-minimal :label "Generix Minimal (Pure KMS, no Wayland)"
                           :command nil :args '("--backend" "kms" "--minimal")
                           :env '("GENERIX_HAL_BACKEND=kms"
                                  "LILAC_SESSION_PROFILE=minimal"
                                  "XDG_SESSION_TYPE=unspecified")
                           :working-dir nil))
               (or (getf cfg :default-session) :generix)))
      (t (values nil nil)))))

(defun %session-apply-cmdline-overrides (provider cfg)
  "Allow kernel cmdline overrides (lilac.session_mode=autologin|greeter,
lilac.autologin=<user>, lilac.session=<profile-id>) for automated smokes and recovery boots."
  (let* ((out (copy-list cfg))
         (cmdline (session-provider-cmdline-path provider))
         (mode-str (%session-read-cmdline-param cmdline "lilac.session_mode"))
         (auto-user (%session-read-cmdline-param cmdline "lilac.autologin"))
         (session-str (%session-read-cmdline-param cmdline "lilac.session")))
    (when (and auto-user (%valid-session-username-p auto-user))
      (setf (getf out :autologin-user) auto-user
            (getf out :mode) :autologin))
    (cond
      ((and mode-str (string-equal mode-str "autologin") (getf out :autologin-user))
       (setf (getf out :mode) :autologin))
      ((and mode-str (string-equal mode-str "greeter"))
       (setf (getf out :mode) :greeter))
      ((and mode-str (string-equal mode-str "disabled"))
       (setf (getf out :mode) :disabled)))
    (when (and session-str (plusp (length session-str)))
      (multiple-value-bind (entries default-id) (%session-effective-sessions out)
        (declare (ignore default-id))
        (when entries
          (let ((match (find-if (lambda (entry)
                                  (string-equal (symbol-name (getf entry :id)) session-str))
                                entries)))
            (when match
              (setf (getf out :default-session) (getf match :id)))))))
    out))

(defun %session-world-root (provider &optional (cfg (%session-provider-config provider)))
  (or (getf cfg :generations-root) (session-provider-generations-root provider)
      *default-generations-root*))

(defun %session-dir-exists-p (path)
  (and (stringp path)
       (ignore-errors
         (let ((st (sb-posix:stat path)))
           (= (logand (sb-posix:stat-mode st) #o170000) #o040000)))))

(defun %session-resolve-compositor-spec (provider cfg &optional uid)
  "Resolve the exact generation this authenticated user will run. Return
command, cwd, environment, id, slot directory, ledger directory and state."
  (let* ((slot (getf cfg :generation-slot))
         (directory (and slot (%slot-directory (%session-world-root provider cfg) slot))))
    (when (and directory (%exists-p directory))
      (multiple-value-bind (state ledger personal)
          (if (eq :desktop slot)
              (%call-with-generation-lock directory
                (lambda () (%world-login-selection directory uid)))
              (values (%read-state directory slot) directory nil))
        (let ((id (getf state :active)))
          (when id
            (multiple-value-bind (descriptor base)
                (%world-lookup directory uid id :global (not personal))
              (let* ((dir (format nil "~A/~A" base id))
                     (meta-wd (getf (getf descriptor :metadata) :working-dir))
                     (wd (cond ((and (%valid-session-abs-path-p meta-wd)
                                     (%session-dir-exists-p meta-wd)) meta-wd)
                               ((probe-file (format nil "~A/build/libhal_wlroots.so" dir)) dir)
                               (t (getf cfg :working-dir))))
                     (lib-dir (format nil "~A/lib" dir))
                     (bin-dir (format nil "~A/bin" dir))
                     (env (list (format nil "LILAC_DESKTOP_GENERATION=~A" id)
                                (format nil "LILAC_GENERATION_DIR=~A" dir))))
                (when (%session-dir-exists-p lib-dir)
                  (push (format nil "LD_LIBRARY_PATH=~A:/usr/local/lib:/usr/lib" lib-dir) env))
                (when (%session-dir-exists-p bin-dir)
                  (push (format nil "PATH=~A:/usr/local/bin:/usr/bin:/bin" bin-dir) env))
                (when (and (eq slot :desktop) (equal (getf state :trial) id))
                  (push "LILAC_WORLD_TRIAL=1" env))
                (return-from %session-resolve-compositor-spec
                  (values (getf descriptor :command) wd env id
                          (and (eq slot :desktop) directory) ledger state)))))))))
  (values (getf cfg :compositor) (getf cfg :working-dir) nil nil))

(defun %session-resolve-compositor-command (provider cfg)
  "Backwards-compatible wrapper returning the resolved compositor command."
  (nth-value 0 (%session-resolve-compositor-spec provider cfg)))

(defun %session-merge-env-strings (base extra)
  "Merge EXTRA KEY=VALUE strings onto BASE, replacing any duplicate keys."
  (if (null extra)
      base
      (flet ((env-key (s)
               (let ((pos (position #\= s)))
                 (if pos (subseq s 0 pos) s))))
        (let ((extra-keys (mapcar #'env-key extra)))
          (append (remove-if (lambda (s) (member (env-key s) extra-keys :test #'string=)) base)
                  extra)))))

(defun %session-default-lang ()
  "Read LANG=... from /etc/locale.conf when present, falling back to C.UTF-8."
  (or (handler-case
          (with-open-file (in "/etc/locale.conf" :direction :input :if-does-not-exist nil)
            (when in
              (loop for line = (read-line in nil nil)
                    while line
                    for trimmed = (string-trim '(#\Space #\Tab #\Return) line)
                    when (and (>= (length trimmed) 5)
                              (string= trimmed "LANG=" :end1 5))
                      do (let ((val (string-trim '(#\" #\') (subseq trimmed 5))))
                           (when (plusp (length val))
                             (return val))))))
        (error () nil))
      "C.UTF-8"))

(defun %session-build-env (username home shell runtime-dir session-id seat vt &optional extra-env)
  (%session-merge-env-strings
   (append (list (format nil "HOME=~A" home)
                 (format nil "USER=~A" username)
                 (format nil "SHELL=~A" shell)
                 "PATH=/usr/local/bin:/usr/bin:/bin"
                 (format nil "LANG=~A" (%session-default-lang))
                 (format nil "XDG_RUNTIME_DIR=~A" runtime-dir)
                 (format nil "DBUS_SESSION_BUS_ADDRESS=unix:path=~A/bus" runtime-dir)
                 (format nil "XDG_SESSION_ID=~A" session-id)
                 (format nil "XDG_SEAT=~A" seat))
           (when vt
             (list (format nil "XDG_VTNR=~D" vt))))
   extra-env))

(defun %session-open-log (path uid gid)
  "Replace only the directory entry. Never let root open an existing object
through a user-controlled compositor.log link or truncate a hard link."
  (when path
    (unless (%valid-session-abs-path-p path)
      (%session-error :operation-failed "Invalid compositor log path"))
    (when (%exists-p path) (sb-posix:unlink path))
    (let ((fd (sb-posix:open path (logior sb-posix:o-creat sb-posix:o-excl
                                          sb-posix:o-wronly sb-posix:o-nofollow)
                             #o600)))
      (handler-case
          (progn
            (when (zerop (sb-posix:geteuid)) (sb-posix:fchown fd uid gid))
            (sb-sys:make-fd-stream fd :output t :element-type '(unsigned-byte 8)))
        (error (cause)
          (sb-posix:close fd)
          (error cause))))))

(defun %session-spawn-child (provider cmd &key username uid gid home shell runtime-dir
                                               session-id seat vt working-dir
                                               extra-env log-path)
  "Spawn CMD as USERNAME (using lilac-spawn when running as root or when a custom
spawn-helper is injected, or directly via sb-ext:run-program in unprivileged tests).
Returns (values process-or-nil pid-or-nil)."
  (let* ((env (%session-build-env username home shell runtime-dir session-id seat vt extra-env))
         (chdir (cond
                  ((and working-dir (probe-file working-dir)) working-dir)
                  ((and home (probe-file home)) home)
                  (t nil)))
         (spawn-fn (session-provider-spawn-fn provider)))
    (when spawn-fn
      (let ((res (funcall spawn-fn cmd
                          :user username :uid uid :gid gid
                          :chdir chdir :env env)))
        (return-from %session-spawn-child
          (cond
            ((sb-ext:process-p res) (values res (sb-ext:process-pid res)))
            ((integerp res) (values nil res))
            (t (values nil nil))))))
    (let ((exe (%session-resolve-executable (first cmd))))
      (unless exe
        (return-from %session-spawn-child (values nil nil)))
      (let* ((spawn (session-provider-spawn-helper provider))
             (spawn-ok (and (stringp spawn)
                            (> (length spawn) 0)
                            (probe-file spawn)
                            (ignore-errors (zerop (sb-posix:access spawn sb-posix:x-ok)))))
             (use-spawn (and spawn-ok
                             (or (zerop (sb-posix:geteuid))
                                 (string/= spawn *default-session-spawn-helper*)))))
        (when (and (zerop (sb-posix:geteuid)) (not use-spawn))
          (%session-error :operation-failed "Missing session privilege-drop helper"))
        (let ((out (%session-open-log log-path uid gid)))
          (unwind-protect
               (let* ((args (when use-spawn
                              (append (list "--null-stdin" "--clear-env" "--user" username)
                                      (when chdir (list "--chdir" chdir))
                                      (loop for kv in env append (list "--env" kv))
                                      (list "--" exe) (rest cmd))))
                      (proc (if use-spawn
                                (sb-ext:run-program spawn args :input nil :output out
                                                    :error :output :search nil :wait nil)
                                (sb-ext:run-program exe (rest cmd)
                                                    :input nil :output out :error :output
                                                    :environment env
                                                    :directory (when chdir
                                                                 (sb-ext:parse-native-namestring
                                                                  chdir nil *default-pathname-defaults*
                                                                  :as-directory t))
                                                    :search nil :wait nil))))
                 (values proc (sb-ext:process-pid proc)))
            (when out (close out))))))))

(defun %session-proc-alive-p (proc)
  (and (sb-ext:process-p proc)
       (ignore-errors (sb-ext:process-alive-p proc))))

(defun %session-terminate-process (proc pid &key (grace-seconds 2.0))
  (cond
    ((sb-ext:process-p proc)
     (when (%session-proc-alive-p proc)
       (ignore-errors (sb-ext:process-kill proc sb-posix:sigterm))
       (let ((deadline (+ (monotonic-seconds) (float grace-seconds 1.0d0))))
         (loop while (and (%session-proc-alive-p proc)
                          (< (monotonic-seconds) deadline))
               do (sleep 0.02)))
       (when (%session-proc-alive-p proc)
         (ignore-errors (sb-ext:process-kill proc sb-posix:sigkill))
         (let ((kill-deadline (+ (monotonic-seconds) 0.5d0)))
           (loop while (and (%session-proc-alive-p proc)
                            (< (monotonic-seconds) kill-deadline))
                 do (sleep 0.02)))))
     (ignore-errors (sb-ext:process-close proc))
     t)
    ((and (integerp pid) (> pid 0))
     (ignore-errors (sb-posix:kill pid sb-posix:sigterm))
     t)
    (t nil)))

(defun %session-audit (provider decision op username uid gid &key details)
  (audit-policy-event decision
                      (list :uid uid :gid gid :user username :pid (sb-posix:getpid))
                      op
                      :details details
                      :logd-socket-path (session-provider-logd-socket-path provider)))

(defun %session-ensure-user-supervisor (provider username uid gid home shell runtime-dir session-id seat vt
                                        &key extra-env)
  (let* ((table (%session-user-supervisors provider))
         (existing (gethash uid table)))
    (when existing
      (let ((proc (getf existing :proc)))
        (if (or (null proc) (%session-proc-alive-p proc))
            (return-from %session-ensure-user-supervisor (getf existing :pid))
            (progn
              (ignore-errors (sb-ext:process-close proc))
              (remhash uid table)))))
    (let ((base (%session-effective-user-supervisor provider)))
      (when (and base
                 (or (session-provider-spawn-fn provider)
                     (%session-resolve-executable (first base))))
        (let ((cmd (append base
                           (list "--socket" (format nil "~A/cl-init.sock" runtime-dir)
                                 "--manifest" (format nil "~A/.config/lilac/services.lisp" home)
                                 "--manifest-dir" (format nil "~A/.config/lilac/services.d" home)))))
          (multiple-value-bind (proc pid)
              (%session-spawn-child provider cmd
                                    :username username :uid uid :gid gid
                                    :home home :shell shell
                                    :runtime-dir runtime-dir
                                    :session-id session-id
                                    :seat seat :vt vt
                                    :working-dir home
                                    :extra-env extra-env)
            (when pid
              (setf (gethash uid table)
                    (list :pid pid :proc proc :uid uid :user username
                          :runtime-dir runtime-dir
                          :socket (format nil "~A/cl-init.sock" runtime-dir)))
              pid)))))))

(defun %session-other-active-for-uid-p (provider uid exclude-id)
  (let ((found nil))
    (maphash (lambda (sid rec)
               (when (and (string/= sid exclude-id)
                          (= (%session-record-uid rec) uid)
                          (member (%session-record-state rec) '(:opening :active :locked) :test #'eq))
                 (setf found t)))
             (%session-records provider))
    found))

(defun %session-safe-remove-runtime-dir (provider uid runtime-dir)
  (let* ((root (%session-effective-runtime-root provider))
         (expected (format nil "~A/~D" root uid)))
    (when (and (%valid-session-abs-path-p root)
               (string/= root "")
               (string/= root "/")
               (string= runtime-dir expected)
               (probe-file runtime-dir))
      (%session-rm-rf-safe runtime-dir)
      t)))

(defmethod provider-capabilities ((provider linux-session-provider))
  '(:session-list :session-profiles :session-get :session-login :session-logout :session-lock :session-unlock))

(defmethod provider-list-session-profiles ((provider linux-session-provider))
  (let ((cfg (%session-provider-config provider)))
    (multiple-value-bind (entries default-id) (%session-effective-sessions cfg)
      (list :default default-id
            :profiles (mapcar (lambda (entry)
                                (let ((id (getf entry :id)))
                                  (list :id id
                                        :label (getf entry :label)
                                        :default-p (eq id default-id)
                                        :has-command-p (not (null (getf entry :command)))
                                        :args (copy-list (getf entry :args)))))
                              entries)))))

(defmethod provider-health ((provider linux-session-provider))
  (let ((cfg (%session-provider-config provider)))
    (list :healthy-p t
          :details (list :mode (getf cfg :mode)
                         :active-sessions (hash-table-count (%session-records provider))
                         :runtime-dir-root (%session-effective-runtime-root provider)))))

(defun %session-advanced-after-failure-p (before after)
  "A retry must consume a failure from this exact trial or switch to its
known-good. A failed known-good, unrelated error or stale trial stops here."
  (and (getf before :trial)
       (or (and (equal (getf before :trial) (getf after :trial))
                (equal (getf before :trial-token) (getf after :trial-token))
                (= (1+ (getf before :trial-failures)) (getf after :trial-failures)))
           (and (null (getf after :trial))
                (equal (getf after :active) (getf before :known-good))
                (member (getf before :trial) (getf after :unhealthy) :test #'equal)))))

(defun %session-start-autologin (provider)
  (let* ((cfg (%session-provider-config provider))
         (user (getf cfg :autologin-user))
         (uid (and user (resolve-user-passwd-entry
                         user :passwd-path (session-provider-passwd-path provider))))
         (slot (when (eq :desktop (getf cfg :generation-slot))
                 (%slot-directory (%session-world-root provider) :desktop))))
    (when (and uid (eq (getf cfg :mode) :autologin))
      ;; Handle immediate spawn failures as well as deaths reaped later.
      ;; Every iteration must advance the persisted budget. Once it runs
      ;; out there is exactly one attempt at the recovered known-good.
      (loop for before = (and slot (%world-selection slot uid))
            do (handler-case
                   (return (provider-login-session provider user ""
                                                   :seat (or (getf cfg :seat) "seat0")
                                                   :vt (getf cfg :vt) :skip-auth t))
                 (error (cause)
                   (unless (and (getf before :trial)
                                (%session-advanced-after-failure-p before (%world-selection slot uid)))
                     (error cause))))))))

(defmethod provider-start ((provider linux-session-provider))
  (let* ((raw-cfg (handler-case
                      (load-session-config :path (session-provider-config-path provider))
                    (error () (%default-disabled-session-config))))
         (cfg (%session-apply-cmdline-overrides provider raw-cfg)))
    (setf (%session-provider-config provider) cfg)
    (when (eq (getf cfg :mode) :autologin)
      (%session-start-autologin provider))
    t))

(defmethod provider-list-sessions ((provider linux-session-provider))
  (let ((recs nil))
    (maphash (lambda (_id rec)
               (declare (ignore _id))
               (when (member (%session-record-state rec) '(:opening :active :locked) :test #'eq)
                 (push rec recs)))
             (%session-records provider))
    (setf recs (sort recs #'< :key #'%session-record-seq))
    (mapcar #'%session-record->os-session recs)))

(defmethod provider-get-session ((provider linux-session-provider) id)
  (when (stringp id)
    (let ((rec (gethash id (%session-records provider))))
      (when rec
        (%session-record->os-session rec)))))

(defun %session-world-id (rec)
  (getf (%session-record-metadata rec) :desktop-generation))

(defun %session-live-world-p (rec)
  (and (%session-world-id rec)
       (member (%session-record-state rec) '(:active :locked))
       (%session-record-compositor-pid rec)
       (let ((proc (%session-record-compositor-proc rec)))
         (or (null proc) (%session-proc-alive-p proc)))))

(defun %session-user-world (provider uid &optional trial)
  (loop for rec being the hash-values of (%session-records provider)
        when (and (eql uid (%session-record-uid rec)) (%session-live-world-p rec)
                  (or (null trial)
                      (and (equal trial (%session-world-id rec))
                           (%session-record-trial-ready-p rec))))
          return rec))

(defun %session-record-world-outcome (provider rec success reason)
  (let ((slot (%session-record-world-slot rec)))
    (when (and slot (%session-record-trial-deadline rec))
      (let* ((uid (%session-record-uid rec))
             (id (%session-world-id rec))
             (state (%call-with-generation-lock slot
                      (lambda ()
                        (%world-finish-trial slot (%session-record-world-ledger rec) uid id
                                             (%session-record-trial-token rec) success)))))
        (setf (%session-record-trial-deadline rec) nil)
        (when state
          (%session-audit provider (if success :world-confirmed :world-failure)
                          :desktop-generation (%session-record-user rec) uid
                          (%session-record-gid rec)
                          :details (list :id id :reason reason :active (getf state :active)
                                         :trial-failures (getf state :trial-failures))))
        state))))

(defun %session-world-ready (provider uid pid id session-id)
  "Only the actual managed compositor can signal a first frame. Duplicate
notifications never extend a grace window or affect a subsequent trial."
  (let* ((rec (gethash session-id (%session-records provider)))
         (now (monotonic-seconds)))
    (unless (and rec (%session-live-world-p rec) (eql uid (%session-record-uid rec))
                 (eql pid (%session-record-compositor-pid rec))
                 (equal id (%session-world-id rec)) (%session-record-trial-deadline rec)
                 (< now (%session-record-trial-deadline rec)))
      (%session-error :permission-denied "No matching live trial compositor"))
    (let ((state (%world-current-trial (%session-record-world-ledger rec) id
                                       (%session-record-trial-token rec))))
      (unless state (%session-error :operation-failed "This trial has ended"))
      (unless (%session-record-trial-ready-p rec)
        (setf (%session-record-trial-ready-p rec) t
              (%session-record-trial-deadline rec) (+ now (getf state :grace-seconds))))
      (list :id id :ready-p t :grace-seconds (getf state :grace-seconds)))))

(defun %session-confirm-world (provider slot uid)
  "Manual confirmation is scoped to this peer's own, already ready trial."
  (let* ((personal (%world-user-directory slot uid))
         (trial (getf (%read-state personal :desktop) :trial))
         (rec (and trial (%session-user-world provider uid trial))))
    (unless (and rec (equal personal (%session-record-world-ledger rec))
                 (%session-record-world-outcome provider rec t :explicit-confirm))
      (%session-error :operation-failed "No ready personal desktop trial to confirm"))))

(defun %session-pin-world (rec)
  (let ((slot (%session-record-world-slot rec)))
    (when slot
      (let ((pin (format nil "~A/~~running/~A" slot (%world-token))))
        (%write-data-file pin (list :id (%session-world-id rec) :pid (sb-posix:getpid)))
        (setf (%session-record-world-pin rec) pin)))))

(defun %session-open-compositor (provider rec command working-dir env)
  (let* ((uid (%session-record-uid rec))
         (gid (%session-record-gid rec))
         (runtime-dir (%session-record-runtime-dir rec)))
    (%session-pin-world rec)
    (multiple-value-bind (proc pid)
        (%session-spawn-child provider command
                              :username (%session-record-user rec) :uid uid :gid gid
                              :home (%session-record-home rec) :shell (%session-record-shell rec)
                              :runtime-dir runtime-dir :session-id (%session-record-id rec)
                              :seat (%session-record-seat rec) :vt (%session-record-vt rec)
                              :working-dir working-dir :extra-env env
                              :log-path (format nil "~A/compositor.log" runtime-dir))
      (unless pid
        (%session-error :operation-failed "Cannot launch compositor ~A" (first command)))
      (setf (%session-record-compositor-proc rec) proc
            (%session-record-compositor-pid rec) pid))))

(defun %session-close-record (provider rec &key (reason :logout))
  (let* ((sid (%session-record-id rec))
         (uid (%session-record-uid rec))
         (gid (%session-record-gid rec))
         (user (%session-record-user rec))
         (runtime-dir (%session-record-runtime-dir rec))
         (comp-proc (%session-record-compositor-proc rec))
         (comp-pid (%session-record-compositor-pid rec)))
    (setf (%session-record-state rec) :closing)
    (when (or comp-proc comp-pid)
      (%session-terminate-process comp-proc comp-pid :grace-seconds 2.0)
      (setf (%session-record-compositor-proc rec) nil
            (%session-record-compositor-pid rec) nil))
    (unless (%session-other-active-for-uid-p provider uid sid)
      (let ((sup (gethash uid (%session-user-supervisors provider))))
        (when sup
          (%session-terminate-process (getf sup :proc) (getf sup :pid) :grace-seconds 2.0)
          (remhash uid (%session-user-supervisors provider))))
      (%session-safe-remove-runtime-dir provider uid runtime-dir))
    (when (%session-record-world-pin rec)
      (ignore-errors (sb-posix:unlink (%session-record-world-pin rec))))
    (setf (%session-record-state rec) :closed)
    (remhash sid (%session-records provider))
    (%session-audit provider :session-logout :session-logout user uid gid
                    :details (list :id sid :reason reason))
    (list :stopped t :id sid :user user)))

(defun %session-resolve-profile (cfg profile)
  "Resolve PROFILE (keyword or NIL for :default-session) against CFG's effective :sessions list.
Signals SESSION-PROVIDER-ERROR (:invalid-args) if an explicit PROFILE is not found."
  (multiple-value-bind (entries default-id) (%session-effective-sessions cfg)
    (cond
      (profile
       (unless (%valid-session-profile-id-p profile)
         (%session-error :invalid-args "Invalid session profile ~S" profile))
       (or (find profile entries :key (lambda (e) (getf e :id)) :test #'eq)
           (%session-error :invalid-args "Unknown session profile ~S" profile)))
      (entries
       (or (and default-id
                (find default-id entries :key (lambda (e) (getf e :id)) :test #'eq))
           (first entries)))
      (t nil))))

(defmethod provider-login-session ((provider linux-session-provider) username password
                                   &key seat vt command profile skip-auth)
  (unless (%valid-session-username-p username)
    (%session-error :invalid-args "Invalid username ~S" username))
  (unless (or skip-auth (stringp password))
    (%session-error :invalid-args "Password must be a string"))
  (when (and command profile)
    (%session-error :invalid-args "Cannot specify both :command and :profile"))
  (let* ((cfg (%session-provider-config provider))
         (eff-seat (or seat (getf cfg :seat) "seat0"))
         (eff-vt (if vt vt (getf cfg :vt)))
         (selected-profile
           (cond
             (command nil)
             (profile (%session-resolve-profile cfg profile))
             ((getf cfg :manage-compositor) (%session-resolve-profile cfg nil))
             (t nil))))
    (multiple-value-bind (uid gid home shell)
        (resolve-user-passwd-entry username :passwd-path (session-provider-passwd-path provider))
      (unless (and uid gid)
        (%session-audit provider :auth-failed :session-login username nil nil
                        :details (list :reason :unknown-user :seat eff-seat :vt eff-vt))
        (%session-error (if skip-auth :user-not-found :auth-failed)
                        "Authentication failed for user ~A" username))
      (unless skip-auth
        (unless (verify-user-password username password
                                      :auth-helper (session-provider-auth-helper provider)
                                      :pam-service (session-provider-pam-service provider))
          (%session-audit provider :auth-failed :session-login username uid gid
                          :details (list :reason :invalid-credentials :seat eff-seat :vt eff-vt))
          (%session-error :auth-failed "Authentication failed for user ~A" username)))
      (multiple-value-bind (resolved-cmd resolved-wd gen-env gen-id slot ledger state)
          (cond
            (command
             (values command (getf cfg :working-dir) nil nil nil nil nil))
            ((and selected-profile (getf selected-profile :command))
             (values (append (getf selected-profile :command)
                             (getf selected-profile :args))
                     (or (getf selected-profile :working-dir)
                         (getf cfg :working-dir))
                     nil nil nil nil nil))
            ((getf cfg :manage-compositor)
             (multiple-value-bind (base-cmd base-wd g-env g-id g-slot g-ledger g-state)
                 (%session-resolve-compositor-spec provider cfg uid)
               (values (if (and base-cmd selected-profile (getf selected-profile :args))
                           (append base-cmd (getf selected-profile :args))
                           base-cmd)
                       (or (and selected-profile (getf selected-profile :working-dir))
                           base-wd)
                       g-env g-id g-slot g-ledger g-state)))
            (t
             (values nil (getf cfg :working-dir) nil nil nil nil nil)))
        (let* ((eff-cmd resolved-cmd)
               (eff-wd (or resolved-wd (getf cfg :working-dir)))
               (profile-id (when selected-profile (getf selected-profile :id)))
               (profile-env
                 (when selected-profile
                   (%session-merge-env-strings
                    (list (format nil "LILAC_SESSION_PROFILE=~(~A~)" profile-id))
                    (getf selected-profile :env))))
               (comp-env
                 (%session-merge-env-strings
                  (%session-merge-env-strings (getf cfg :compositor-env) profile-env)
                  gen-env)))
          (unless (%valid-session-seat-p eff-seat)
            (%session-error :invalid-args "Invalid seat name ~S" eff-seat))
          (unless (%valid-session-vt-p eff-vt)
            (%session-error :invalid-args "Invalid VT ~S (expected integer 1..63 or NIL)" eff-vt))
          (when (and eff-cmd (not (%valid-session-command-p eff-cmd)))
            (%session-error :invalid-args "Invalid session command ~S" eff-cmd))
          (let* ((seq (%session-next-seq provider))
                 (sid (format nil "sess-~D" seq))
                 (root (%session-effective-runtime-root provider))
                 (runtime-dir (format nil "~A/~D" root uid))
                 (chown-p (session-provider-chown-p provider))
                 (rec (%make-session-record :id sid
                                            :seq seq
                                            :user username
                                            :uid uid
                                            :gid gid
                                            :home home
                                            :shell shell
                                            :seat eff-seat
                                            :vt eff-vt
                                            :state :opening
                                            :runtime-dir runtime-dir
                                            :world-slot slot :world-ledger ledger
                                            :trial-token (getf state :trial-token)
                                            :trial-deadline
                                            (when (and slot (equal gen-id (getf state :trial)))
                                              (+ (monotonic-seconds) (getf state :grace-seconds)))
                                            :started-at (get-universal-time)
                                            :metadata (append (list :autologin (and skip-auth t))
                                                              (when profile-id
                                                                (list :session-profile profile-id))
                                                              (when gen-id
                                                                (list :desktop-generation gen-id))))))
            (incf (%session-next-seq provider))
            (%session-prepare-runtime-dir runtime-dir uid gid chown-p)
            (%session-prepare-user-home home uid gid chown-p)
            (let ((sup-pid (%session-ensure-user-supervisor
                            provider username uid gid home shell runtime-dir sid eff-seat eff-vt
                            :extra-env gen-env)))
              (setf (%session-record-user-supervisor-pid rec) sup-pid))
            (when eff-cmd
              (handler-case
                  (%session-open-compositor
                   provider rec eff-cmd (or eff-wd home) comp-env)
                (error (cause)
                  (unwind-protect
                       (%session-record-world-outcome provider rec nil :launch-failed)
                    (%session-close-record provider rec :reason :launch-failed))
                  (error cause))))
            (setf (%session-record-state rec) :active
                  (gethash sid (%session-records provider)) rec)
            (%session-audit provider :session-login :session-login username uid gid
                            :details (list :id sid
                                           :seat eff-seat
                                           :vt eff-vt
                                           :runtime-dir runtime-dir
                                           :session-profile profile-id
                                           :desktop-generation gen-id
                                           :autologin (and skip-auth t)
                                           :user-supervisor-pid (%session-record-user-supervisor-pid rec)
                                           :compositor-pid (%session-record-compositor-pid rec)))
            (%session-record->os-session rec)))))))

(defmethod provider-logout-session ((provider linux-session-provider) id)
  (unless (%valid-session-id-p id)
    (%session-error :invalid-args "Invalid session id ~S" id))
  (let ((rec (gethash id (%session-records provider))))
    (unless rec
      (%session-error :session-not-found "Session ~A not found" id))
    (%session-close-record provider rec :reason :logout)))

(defmethod provider-lock-session ((provider linux-session-provider) id)
  (unless (%valid-session-id-p id)
    (%session-error :invalid-args "Invalid session id ~S" id))
  (let ((rec (gethash id (%session-records provider))))
    (unless rec
      (%session-error :session-not-found "Session ~A not found" id))
    (setf (%session-record-state rec) :locked)
    (%session-audit provider :session-lock :session-lock
                    (%session-record-user rec)
                    (%session-record-uid rec)
                    (%session-record-gid rec)
                    :details (list :id id))
    (%session-record->os-session rec)))

(defmethod provider-unlock-session ((provider linux-session-provider) id password &key skip-auth)
  (unless (%valid-session-id-p id)
    (%session-error :invalid-args "Invalid session id ~S" id))
  (unless (or skip-auth (stringp password))
    (%session-error :invalid-args "Password must be a string"))
  (let ((rec (gethash id (%session-records provider))))
    (unless rec
      (%session-error :session-not-found "Session ~A not found" id))
    (let ((user (%session-record-user rec))
          (uid (%session-record-uid rec))
          (gid (%session-record-gid rec)))
      (unless skip-auth
        (unless (verify-user-password user password
                                      :auth-helper (session-provider-auth-helper provider)
                                      :pam-service (session-provider-pam-service provider))
          (%session-audit provider :auth-failed :session-unlock user uid gid
                          :details (list :id id :reason :invalid-credentials))
          (%session-error :auth-failed "Failed to unlock session ~A: invalid password" id)))
      (setf (%session-record-state rec) :active)
      (%session-audit provider :session-unlock :session-unlock user uid gid
                      :details (list :id id))
      (%session-record->os-session rec))))

(defmethod provider-reap-sessions ((provider linux-session-provider))
  (let ((reaped 0)
        (to-close nil)
        (dead-sup-uids nil))
    ;; Check liveness before the timer. An exit before the first frame is
    ;; a failed start even if the process returned status zero. Generix's
    ;; ordinary Quit Session returns zero after readiness.
    (maphash
     (lambda (_id rec)
       (declare (ignore _id))
       (let ((proc (%session-record-compositor-proc rec))
             (deadline (%session-record-trial-deadline rec)))
         (cond
           ((and proc (not (%session-proc-alive-p proc)))
            (let ((clean (and (%session-record-trial-ready-p rec)
                              (eq :exited (sb-ext:process-status proc))
                              (eql 0 (sb-ext:process-exit-code proc)))))
              (push (cons rec (if clean :logout :compositor-exited)) to-close)))
           ((and deadline (>= (monotonic-seconds) deadline))
            (cond ((%session-record-trial-ready-p rec)
                   (%session-record-world-outcome provider rec t :grace-elapsed))
                  ((%world-current-trial (%session-record-world-ledger rec)
                                         (%session-world-id rec) (%session-record-trial-token rec))
                   (push (cons rec :readiness-timeout) to-close))
                  (t (setf (%session-record-trial-deadline rec) nil)))))))
     (%session-records provider))
    (loop for (rec . reason) in to-close
          for outcome = (unless (eq reason :logout)
                          (%session-record-world-outcome provider rec nil reason))
          do (%session-close-record provider rec :reason reason)
             (incf reaped)
             (when (and outcome (getf (%session-record-metadata rec) :autologin)
                        (eq :autologin (getf (%session-provider-config provider) :mode))
                        (equal (%session-record-user rec)
                               (getf (%session-provider-config provider) :autologin-user))
                        (not (%session-other-active-for-uid-p provider (%session-record-uid rec)
                                                             (%session-record-id rec))))
               (%session-start-autologin provider)))
    ;; Check per-user supervisor processes
    (maphash (lambda (uid sup)
               (let ((sproc (getf sup :proc)))
                 (when (and sproc (not (%session-proc-alive-p sproc)))
                   (push uid dead-sup-uids))))
             (%session-user-supervisors provider))
    (dolist (uid dead-sup-uids)
      (let ((sup (gethash uid (%session-user-supervisors provider))))
        (when (and sup (getf sup :proc))
          (ignore-errors (sb-ext:process-close (getf sup :proc))))
        (remhash uid (%session-user-supervisors provider))
        (maphash (lambda (_id rec)
                   (declare (ignore _id))
                   (when (= (%session-record-uid rec) uid)
                     (setf (%session-record-user-supervisor-pid rec) nil)))
                 (%session-records provider))
        (incf reaped)))
    reaped))

(defmethod provider-stop ((provider linux-session-provider))
  (let ((all-recs nil))
    (maphash (lambda (_id rec)
               (declare (ignore _id))
               (push rec all-recs))
             (%session-records provider))
    (dolist (rec all-recs)
      (ignore-errors (%session-close-record provider rec :reason :hostd-shutdown)))
    ;; Stop any remaining user supervisors defensively
    (let ((leftover nil))
      (maphash (lambda (uid sup) (push (cons uid sup) leftover))
               (%session-user-supervisors provider))
      (dolist (pair leftover)
        (let ((sup (cdr pair)))
          (ignore-errors (%session-terminate-process (getf sup :proc) (getf sup :pid) :grace-seconds 1.0)))
        (remhash (car pair) (%session-user-supervisors provider)))))
  t)
