(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; lilac-hostd — Consolidated Privileged Host Daemon
;;;
;;; Runs as an ordinary supervised service ABOVE PID 1 (lilac-init):
;;;   - Hosts pluggable domain providers (starting with linux-network-provider)
;;;     behind a single narrow, auditable privileged Unix socket plane.
;;;   - Serves /run/lilac/hostd.sock (chmod 0666) with newline-delimited
;;;     pure-data s-expressions, *READ-EVAL* strictly NIL, 64 KiB max line,
;;;     and 64 max concurrent clients.
;;;   - Signals readiness to lilac-init via LILAC_NOTIFY_FD after socket bind
;;;     and provider startup.
;;; ---------------------------------------------------------------------------

(defvar *default-hostd-socket-path* "/run/lilac/hostd.sock")
(defparameter +hostd-protocol-version+ 0)
(defparameter *max-hostd-line-bytes* 65536)
(defparameter *max-hostd-clients* 64)

(defclass %hostd-client ()
  ((socket   :initarg :socket   :reader   %hostd-client-socket)
   (peer-pid :initarg :peer-pid :reader   %hostd-client-peer-pid :initform nil)
   (peer-uid :initarg :peer-uid :reader   %hostd-client-peer-uid :initform nil)
   (peer-gid :initarg :peer-gid :reader   %hostd-client-peer-gid :initform nil)
   (power-watch :accessor %power-watch :initform nil)
   (buffer   :initarg :buffer   :accessor %hostd-client-buffer
             :initform (make-array 256 :element-type '(unsigned-byte 8)
                                   :adjustable t :fill-pointer 0))
   (closed-p :initarg :closed-p :accessor %hostd-client-closed-p :initform nil)))

(defclass hostd-server ()
  ((socket-path        :initarg :socket-path        :reader   hostd-server-socket-path
                       :initform *default-hostd-socket-path*)
   (policy-path        :initarg :policy-path        :reader   hostd-server-policy-path
                       :initform *default-hostd-policy-path*)
   (policy-rules       :initarg :policy-rules       :accessor hostd-server-policy-rules
                       :initform nil)
   (power-policy-path :initarg :power-policy-path :reader %power-policy-path :initform nil)
   (power-policy :accessor %power-policy :initform (copy-list *default-power-policy*))
   (inhibitors :accessor %inhibitors :initform nil)
   (host-check :initform :initial :accessor %host-check)
   (host-notice :initform nil :accessor %host-notice)
   (epoch-requests :initform nil :accessor %epoch-requests)
   (ticket-store       :initarg :ticket-store       :reader   hostd-server-ticket-store
                       :initform (make-auth-ticket-store))
   (auth-helper        :initarg :auth-helper        :reader   hostd-server-auth-helper
                       :initform *default-auth-helper-path*)
   (pam-service        :initarg :pam-service        :reader   hostd-server-pam-service
                       :initform *default-pam-service*)
   (passwd-path        :initarg :passwd-path        :reader   hostd-server-passwd-path
                       :initform "/etc/passwd")
   (group-path         :initarg :group-path         :reader   hostd-server-group-path
                       :initform "/etc/group")
   (spawn-helper       :initarg :spawn-helper       :reader   hostd-server-spawn-helper
                       :initform "/usr/local/libexec/lilac-spawn")
   (logd-socket-path   :initarg :logd-socket-path   :reader   hostd-server-logd-socket-path
                       :initform *default-logd-socket-path*)
   (enforce-policy-p   :initarg :enforce-policy-p   :accessor hostd-server-enforce-policy-p
                       :initform t)
   (owner-is-admin-p   :initarg :owner-is-admin-p   :accessor hostd-server-owner-is-admin-p
                       :initform (/= (sb-posix:geteuid) 0))
   (providers          :accessor %hostd-providers          :initform nil)
   (listen-socket      :accessor %hostd-listen-socket      :initform nil)
   (clients            :accessor %hostd-clients            :initform nil)
   (running-p          :accessor hostd-server-running-p    :initform nil)
   (shutdown-requested :accessor %hostd-shutdown-requested :initform nil)
   (started-at         :accessor %hostd-started-at         :initform nil)
   (recv-scratch       :reader   %hostd-recv-scratch
                       :initform (make-array 4096 :element-type '(unsigned-byte 8))))
  (:documentation "Single-threaded non-blocking consolidated host daemon."))

;;; ---------------------------------------------------------------------------
;;; Provider Registry
;;; ---------------------------------------------------------------------------

(defun register-host-provider (srv provider)
  "Register PROVIDER in SRV, replacing any existing provider with the same name."
  (check-type srv hostd-server)
  (check-type provider host-provider)
  (let* ((name (provider-name provider))
         (existing (remove name (%hostd-providers srv) :key #'provider-name :test #'eq)))
    (setf (%hostd-providers srv) (append existing (list provider)))
    provider))

(defun find-host-provider (srv key)
  "Find a registered provider in SRV by exact PROVIDER-NAME or PROVIDER-DOMAIN."
  (check-type srv hostd-server)
  (or (find key (%hostd-providers srv) :key #'provider-name :test #'eq)
      (find key (%hostd-providers srv) :key #'provider-domain :test #'eq)))

(defun list-registered-host-providers (srv)
  "Return a fresh list of all registered HOST-PROVIDER instances in SRV."
  (check-type srv hostd-server)
  (copy-list (%hostd-providers srv)))

(defun make-hostd-server (&key (socket-path *default-hostd-socket-path*)
                            (providers nil providers-supplied-p)
                            (sys-net-dir "/sys/class/net")
                            (resolv-conf-path "/etc/resolv.conf")
                            (network-config-path "/etc/lilac/network.sexp")
                            (os-generations-dir "/var/lib/lilac/os-generations")
                            (session-config-path *default-session-config-path*)
                            (auto-dhcp t)
                            (dhcp-timeout 15)
                            power-policy-path
                            (policy-path *default-hostd-policy-path*)
                            (policy-rules nil policy-rules-supplied-p)
                            (ticket-store nil)
                            (auth-helper *default-auth-helper-path*)
                            (pam-service *default-pam-service*)
                            (passwd-path "/etc/passwd")
                            (group-path "/etc/group")
                            (spawn-helper "/usr/local/libexec/lilac-spawn")
                            (logd-socket-path *default-logd-socket-path*)
                            (enforce-policy-p t)
                            (owner-is-admin-p (/= (sb-posix:geteuid) 0)))
  "Construct a HOSTD-SERVER. Unless :PROVIDERS is explicitly supplied, registers
default LINUX-NETWORK-PROVIDER, BTRFS-SNAPSHOT-PROVIDER, LINUX-POWER-PROVIDER,
LINUX-AUDIO-PROVIDER, and LINUX-SESSION-PROVIDER instances."
  (check-type socket-path string)
  (let* ((rules (if policy-rules-supplied-p
                    (%validate-policy-rules policy-rules)
                    (if policy-path
                        (load-hostd-policy :path policy-path :if-does-not-exist :default)
                        (copy-tree *default-hostd-policy*))))
         (srv (make-instance 'hostd-server
                             :socket-path socket-path
                             :power-policy-path power-policy-path
                             :policy-path policy-path
                             :policy-rules rules
                             :ticket-store (or ticket-store (make-auth-ticket-store))
                             :auth-helper auth-helper
                             :pam-service pam-service
                             :passwd-path passwd-path
                             :group-path group-path
                             :spawn-helper spawn-helper
                             :logd-socket-path logd-socket-path
                             :enforce-policy-p (and enforce-policy-p t)
                             :owner-is-admin-p (and owner-is-admin-p t))))
    (when power-policy-path
      ;; A bad power file must not prevent login or enable unattended sleep.
      (handler-case
          (multiple-value-bind (settings present) (%btrfs-read-sexp-file power-policy-path)
            (when present
              (unless (%valid-power-changes-p settings) (error "Invalid policy fields"))
              (loop for (key value) on settings by #'cddr
                    do (setf (getf (%power-policy srv) key) value))))
        (error (e) (format *error-output* "~&Ignoring ~A, automatic sleep disabled (~A)~%"
                           power-policy-path e))))
    (if providers-supplied-p
        (dolist (p providers)
          (register-host-provider srv p))
        (progn
          (register-host-provider
           srv
           (make-linux-network-provider :sys-net-dir sys-net-dir
                                        :resolv-conf-path resolv-conf-path
                                        :config-path network-config-path
                                        :auto-dhcp auto-dhcp
                                        :dhcp-timeout dhcp-timeout))
          (register-host-provider
           srv
           (make-btrfs-snapshot-provider :generations-dir os-generations-dir))
          (register-host-provider
           srv
           (make-linux-power-provider))
          (register-host-provider
           srv
           (make-linux-audio-provider))
          (register-host-provider
           srv
           (make-linux-session-provider :config-path session-config-path
                                        :passwd-path passwd-path
                                        :group-path group-path
                                        :auth-helper auth-helper
                                        :pam-service pam-service
                                        :spawn-helper spawn-helper
                                        :logd-socket-path logd-socket-path))))
    srv))

;;; ---------------------------------------------------------------------------
;;; Readiness Notification (LILAC_NOTIFY_FD)
;;; ---------------------------------------------------------------------------

(defun %hostd-signal-notify-fd-if-present ()
  "If launched by lilac-spawn --notify-fifo, write ready\\n to LILAC_NOTIFY_FD."
  (let ((fd-str (sb-ext:posix-getenv "LILAC_NOTIFY_FD")))
    (when (and fd-str (> (length fd-str) 0))
      (let ((fd (ignore-errors (parse-integer fd-str))))
        (when (and (integerp fd) (>= fd 3))
          (ignore-errors
            (let ((oct (sb-ext:string-to-octets (format nil "ready~%") :external-format :utf-8)))
              (sb-sys:with-pinned-objects (oct)
                (sb-posix:write fd (sb-sys:vector-sap oct) (length oct))))
            (sb-posix:close fd)))))))

;;; ---------------------------------------------------------------------------
;;; Wire Serialization, Sanitization & Safe Request Parsing
;;; ---------------------------------------------------------------------------

(defun %hostd-single-line-string (str)
  (substitute-if #\Space
                 (lambda (ch) (or (char= ch #\Newline) (char= ch #\Return)))
                 str))

(defun %hostd-sanitize-wire (value &optional (depth 0))
  "Normalize VALUE into pure single-line s-expression data printable without
package qualifiers, reader macros, or embedded newlines."
  (cond
    ((>= depth 12) nil)
    ((or (null value) (eq value t) (keywordp value) (integerp value))
     value)
    ((realp value)
     (float value 1.0d0))
    ((stringp value)
     (%hostd-single-line-string value))
    ((symbolp value)
     (intern (symbol-name value) :keyword))
    ((consp value)
     (if (%proper-list-p value)
         (mapcar (lambda (item) (%hostd-sanitize-wire item (1+ depth))) value)
         (cons (%hostd-sanitize-wire (car value) (1+ depth))
               (%hostd-sanitize-wire (cdr value) (1+ depth)))))
    (t
     (%hostd-single-line-string (princ-to-string value)))))

(defun %hostd-serialize (form)
  (let* ((safe (%hostd-sanitize-wire form))
         (text (with-standard-io-syntax
                 (let ((*print-pretty* nil)
                       (*print-circle* nil)
                       (*print-gensym* nil)
                       (*print-readably* nil)
                       (*package* (find-package :cl-lblm)))
                   (format nil "~S~%" safe)))))
    (sb-ext:string-to-octets text :external-format :utf-8)))

(defun %hostd-send-conn (conn form)
  (unless (%hostd-client-closed-p conn)
    (handler-case
        (let* ((oct (%hostd-serialize form))
               (total (length oct))
               (sent 0)
               (sock (%hostd-client-socket conn)))
          (loop while (< sent total) do
            (let* ((slice (if (zerop sent) oct (subseq oct sent)))
                   (n (sb-bsd-sockets:socket-send sock slice (length slice) :nosignal t)))
              (unless (and n (> n 0))
                (error "Short write"))
              (incf sent n))))
      (error ()
        (setf (%hostd-client-closed-p conn) t)
        (ignore-errors (sb-bsd-sockets:socket-close (%hostd-client-socket conn)))))))

(defun %hostd-check-request-syntax (text)
  "Reject reader macros (#, #1=, #., #S, #(), ', `, comma, ;), package-qualified
symbols, excessive nesting, and unbalanced delimiters outside quoted strings."
  (let ((depth 0)
        (quote nil)
        (escaped nil)
        (token-length 0))
    (loop for ch across text do
      (cond
        (escaped (setf escaped nil))
        ((and quote (char= ch #\\)) (setf escaped t))
        (quote (when (char= ch quote) (setf quote nil)))
        ((char= ch #\") (setf quote #\" token-length 0))
        ((char= ch #\()
         (setf token-length 0)
         (when (> (incf depth) 64)
           (error "Excessive nesting in request")))
        ((char= ch #\))
         (setf token-length 0)
         (when (< (decf depth) 0)
           (error "Unbalanced closing parenthesis in request")))
        ((member ch '(#\Space #\Tab #\Return #\Page))
         (setf token-length 0))
        ((or (find ch "#';,`|\\")
             (and (char= ch #\:) (plusp token-length))
             (> (incf token-length) 1024))
         (error "Unsafe or invalid data token in request"))))
    (when (or quote escaped (not (zerop depth)))
      (error "Unterminated string or list in request"))))

(defun %hostd-safe-read-request (line)
  (%hostd-check-request-syntax line)
  (with-standard-io-syntax
    (let ((*read-eval* nil)
          (*package* (find-package :cl-lblm)))
      (multiple-value-bind (form pos) (read-from-string line)
        (let ((tail (string-trim '(#\Space #\Tab #\Return #\Page) (subseq line pos))))
          (when (> (length tail) 0)
            (error "Trailing data after request")))
        form))))

;;; ---------------------------------------------------------------------------
;;; Domain Object -> Wire Plist Encoders
;;; ---------------------------------------------------------------------------

(defun %host-provider->plist (provider)
  (let ((health (handler-case (provider-health provider)
                  (error (c)
                    (list :healthy-p nil
                          :details (list :error (%hostd-single-line-string (princ-to-string c))))))))
    (list :name (provider-name provider)
          :domain (provider-domain provider)
          :capabilities (provider-capabilities provider)
          :healthy-p (and (%plist-p health) (getf health :healthy-p) t)
          :details (and (%plist-p health) (getf health :details)))))

(defun %network-link->plist (link)
  (list :name (os-network-link-name link)
        :operstate (os-network-link-operstate link)
        :mac (os-network-link-mac link)
        :mtu (os-network-link-mtu link)
        :ipv4-addresses (os-network-link-ipv4-addresses link)
        :ipv6-addresses (os-network-link-ipv6-addresses link)
        :flags (os-network-link-flags link)))

(defun %network-route->plist (route)
  (list :destination (os-network-route-destination route)
        :gateway (os-network-route-gateway route)
        :device (os-network-route-device route)
        :protocol (os-network-route-protocol route)
        :metric (os-network-route-metric route)
        :scope (os-network-route-scope route)))

(defun %dns-config->plist (dns)
  (list :nameservers (os-dns-nameservers dns)
        :search-domains (os-dns-search-domains dns)
        :source (os-dns-source dns)))

(defun %os-snapshot->plist (snap)
  (list :id (os-snapshot-id snap)
        :subvol (os-snapshot-subvol snap)
        :status (os-snapshot-status snap)
        :active-p (and (os-snapshot-active-p snap) t)
        :known-good-p (and (os-snapshot-known-good-p snap) t)
        :trial-p (and (os-snapshot-trial-p snap) t)
        :unhealthy-p (and (os-snapshot-unhealthy-p snap) t)
        :pinned-p (and (os-snapshot-pinned-p snap) t)
        :description (or (os-snapshot-description snap) "")
        :created-at (os-snapshot-created-at snap)
        :metadata (os-snapshot-metadata snap)))

(defun %power-status->plist (status)
  (list :ac-online-p (os-power-ac-online-p status)
        :batteries (os-power-batteries status)
        :sleep-states (os-power-sleep-states status)
        :sleep-mode (os-power-sleep-mode status)
        :sleep-capabilities (os-power-sleep-capabilities status)
        :last-wake (os-power-last-wake status)
        :backlights (os-power-backlights status)
        :cpu-governor (os-power-cpu-governor status)
        :profile (os-power-profile status)))

(defun %audio-node->plist (node)
  (list :id (os-audio-node-id node)
        :name (os-audio-node-name node)
        :kind (os-audio-node-kind node)
        :volume (os-audio-node-volume node)
        :muted-p (and (os-audio-node-muted-p node) t)
        :default-p (and (os-audio-node-default-p node) t)
        :state (os-audio-node-state node)
        :metadata (os-audio-node-metadata node)))

(defun %audio-status->plist (status)
  (list :backend-kind (os-audio-backend-kind status)
        :sinks (mapcar #'%audio-node->plist (os-audio-sinks status))
        :sources (mapcar #'%audio-node->plist (os-audio-sources status))
        :cards (os-audio-cards status)
        :default-sink (os-audio-default-sink status)
        :default-source (os-audio-default-source status)))

(defun %os-session->plist (sess)
  (list :id (os-session-id sess)
        :user (os-session-user sess)
        :uid (os-session-uid sess)
        :gid (os-session-gid sess)
        :seat (os-session-seat sess)
        :vt (os-session-vt sess)
        :state (os-session-state sess)
        :runtime-dir (os-session-runtime-dir sess)
        :user-supervisor-pid (os-session-user-supervisor-pid sess)
        :compositor-pid (os-session-compositor-pid sess)
        :started-at (os-session-started-at sess)
        :metadata (os-session-metadata sess)))

;;; ---------------------------------------------------------------------------
;;; RPC Dispatch
;;; ---------------------------------------------------------------------------

(defun %hostd-error-reply (id type message)
  (list :id id :ok nil
        :error (list :type type
                     :message (%hostd-single-line-string message))))

(defun %require-network-provider (srv)
  (let ((p (find-host-provider srv :network)))
    (unless (typep p 'network-provider)
      (return-from %require-network-provider nil))
    p))

(defun %require-snapshot-provider (srv)
  (let ((p (find-host-provider srv :snapshot)))
    (unless (typep p 'snapshot-provider)
      (return-from %require-snapshot-provider nil))
    p))

(defun %require-power-provider (srv)
  (let ((p (find-host-provider srv :power)))
    (unless (typep p 'power-provider)
      (return-from %require-power-provider nil))
    p))

(defun %require-audio-provider (srv)
  (let ((p (find-host-provider srv :audio)))
    (unless (typep p 'audio-provider)
      (return-from %require-audio-provider nil))
    p))

(defun %require-session-provider (srv)
  (let ((p (find-host-provider srv :session)))
    (unless (typep p 'session-provider)
      (return-from %require-session-provider nil))
    p))

(defun %hostd-authorize-session-target (srv id op actual-peer policy-peer sess)
  "Fine-grained owner-or-admin authorization for :SESSION-LOCK / :SESSION-LOGOUT.
Returns NIL when allowed, or a hostd error reply plist when denied/auth-required."
  (when (hostd-server-enforce-policy-p srv)
    (let* ((peer-uid (getf policy-peer :uid))
           (actual-uid (getf actual-peer :uid))
           (session-uid (os-session-uid sess))
           (is-root (eql peer-uid 0))
           (is-owner (and (integerp actual-uid) (eql actual-uid session-uid)))
           (is-wheel (and (member "wheel" (getf policy-peer :groups) :test #'string=) t)))
      (cond
        ((or is-root is-owner)
         nil)
        (is-wheel
         (if (and (integerp actual-uid)
                  (auth-ticket-valid-p (hostd-server-ticket-store srv) actual-uid))
             (progn
               (audit-policy-event :allow actual-peer op
                                   :details (list :via :ticket
                                                  :session-id (os-session-id sess)
                                                  :target-uid session-uid)
                                   :logd-socket-path (hostd-server-logd-socket-path srv))
               nil)
             (progn
               (audit-policy-event :auth-required actual-peer op
                                   :details (list :reason :ticket-missing
                                                  :session-id (os-session-id sess)
                                                  :target-uid session-uid)
                                   :logd-socket-path (hostd-server-logd-socket-path srv))
               (%hostd-error-reply
                id :auth-required
                (format nil "Authentication required for ~S on session ~A; run 'lilac-ctl auth login'"
                        op (os-session-id sess))))))
        (t
         (audit-policy-event :deny actual-peer op
                             :details (list :reason :not-session-owner
                                            :session-id (os-session-id sess)
                                            :target-uid session-uid)
                             :logd-socket-path (hostd-server-logd-socket-path srv))
         (%hostd-error-reply
          id :permission-denied
          (format nil "Permission denied for ~S on session ~A (uid=~A, owner=~D)"
                  op (os-session-id sess) actual-uid session-uid)))))))

(defun %hostd-plist-key-present-p (plist key)
  (loop for (field) on plist by #'cddr thereis (eq field key)))

;;; ---------------------------------------------------------------------------
;;; Peer Resolution, Policy Gate & Privileged Command Execution (ADR-011)
;;; ---------------------------------------------------------------------------

(defparameter *hostd-readonly-ops*
  '(:ping :list-providers :net-links :net-routes :net-dns :net-status
    :os-list :host-status :power-status :power-policy :power-inhibitors :power-watch :audio-status :world-status :epoch-inventory :epoch-result
    :auth-status :auth-verify :auth-revoke
    :session-list :session-profiles :session-get :session-login :session-unlock
    :session-lock :session-logout))

(defparameter *hostd-exec-max-stdout-bytes* 16384)
(defparameter *hostd-exec-max-stderr-bytes* 8192)

(defparameter *hostd-default-root-env*
  '("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    "HOME=/root"
    "USER=root"
    "LANG=C.UTF-8"))

(defparameter *hostd-blocked-env-keys*
  '("LD_PRELOAD" "LD_LIBRARY_PATH" "LD_AUDIT" "LD_DEBUG" "LD_DYNAMIC_WEAK"
    "GCONV_PATH" "GETCONF_DIR" "HOSTALIASES" "LOCALDOMAIN" "LOCPATH"
    "MALLOC_TRACE" "NIS_PATH" "NLSPATH" "RESOLV_HOST_CONF" "RES_OPTIONS"
    "TMPDIR" "TZDIR" "BASH_ENV" "ENV" "IFS" "CDPATH" "GLOBIGNORE"
    "PATH" "HOME" "USER"))

(defun %hostd-resolve-client-peer (srv conn)
  "Resolve actual peer-info from CONN's SO_PEERCRED and policy-evaluation peer-info.
Returns (values actual-peer policy-peer)."
  (let* ((pid (and conn (%hostd-client-peer-pid conn)))
         (uid (and conn (%hostd-client-peer-uid conn)))
         (gid (and conn (%hostd-client-peer-gid conn))))
    (multiple-value-bind (user primary-gid groups)
        (if (and (integerp uid) (>= uid 0))
            (resolve-uid-info uid
                              :passwd-path (hostd-server-passwd-path srv)
                              :group-path (hostd-server-group-path srv))
            (values nil nil nil))
      (let* ((actual (list :pid pid
                           :uid uid
                           :gid (or gid primary-gid)
                           :user user
                           :groups groups))
             (owner-admin (and (hostd-server-owner-is-admin-p srv)
                               (/= (sb-posix:geteuid) 0)
                               (eql uid (sb-posix:geteuid))))
             (policy-peer (if owner-admin
                              (list :pid pid
                                    :uid 0
                                    :gid 0
                                    :user (or user "root")
                                    :groups (if (member "wheel" groups :test #'string=)
                                                groups
                                                (cons "wheel" groups)))
                              actual)))
        (values actual policy-peer)))))

(defun %hostd-default-ticket-ttl (srv policy-peer)
  (dolist (rule (hostd-server-policy-rules srv) 300)
    (when (and (eq (getf rule :action) :auth-required)
               (%policy-match-peer-p (getf rule :match) policy-peer)
               (integerp (getf rule :ticket-ttl)))
      (return (getf rule :ticket-ttl)))))

(defun %hostd-valid-exec-command-p (command)
  (and (consp command)
       (%string-list-p command)
       (> (length (first command)) 0)
       (every (lambda (arg)
                (and (not (find #\Nul arg))))
              command)))

(defun %hostd-valid-working-dir-p (dir)
  (or (null dir)
      (and (stringp dir)
           (> (length dir) 0)
           (char= (char dir 0) #\/)
           (not (find #\Nul dir))
           (not (find #\Newline dir))
           (not (find #\Return dir)))))

(defun %hostd-valid-exec-env-entry-p (entry)
  (and (stringp entry)
       (> (length entry) 1)
       (not (find #\Nul entry))
       (not (find #\Newline entry))
       (not (find #\Return entry))
       (let ((eq-pos (position #\= entry)))
         (and eq-pos
              (> eq-pos 0)
              (let ((key (subseq entry 0 eq-pos)))
                (and (every (lambda (ch)
                              (or (alpha-char-p ch) (digit-char-p ch) (char= ch #\_)))
                            key)
                     (not (digit-char-p (char key 0)))
                     (not (member key *hostd-blocked-env-keys* :test #'string-equal))))))))

(defun %hostd-resolve-exec-binary (program)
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
           (return cand)))))))

(defun %hostd-truncate-string (str max-bytes)
  (if (<= (length str) max-bytes)
      str
      (subseq str 0 max-bytes)))

(defun %hostd-split-newlines (str)
  (let ((lines nil)
        (start 0)
        (len (length str)))
    (loop for i from 0 below len do
      (when (char= (char str i) #\Newline)
        (push (subseq str start i) lines)
        (setf start (1+ i))))
    (push (subseq str start len) lines)
    (nreverse lines)))

(defun %hostd-run-privileged-command (srv peer-info command working-dir extra-env)
  (let ((exe (%hostd-resolve-exec-binary (first command))))
    (unless exe
      (error "Command not found or not executable: ~A" (first command)))
    (when (and working-dir (not (probe-file working-dir)))
      (error "Working directory does not exist: ~A" working-dir))
    (let* ((clean-env (append *hostd-default-root-env* extra-env))
           (spawn (hostd-server-spawn-helper srv))
           (use-spawn (and (stringp spawn)
                           (> (length spawn) 0)
                           (probe-file spawn)
                           (ignore-errors (zerop (sb-posix:access spawn sb-posix:x-ok)))))
           (out (make-string-output-stream))
           (err (make-string-output-stream))
           (proc
             (if use-spawn
                 (let ((spawn-args (list "--null-stdin" "--clear-env")))
                   (when working-dir
                     (setf spawn-args (append spawn-args (list "--chdir" working-dir))))
                   (dolist (kv clean-env)
                     (setf spawn-args (append spawn-args (list "--env" kv))))
                   (setf spawn-args (append spawn-args (list "--" exe) (rest command)))
                   (sb-ext:run-program spawn spawn-args
                                       :input nil
                                       :output out
                                       :error err
                                       :search nil
                                       :wait t))
                 (sb-ext:run-program exe (rest command)
                                     :input nil
                                     :output out
                                     :error err
                                     :environment clean-env
                                     :directory (when working-dir
                                                  (sb-ext:parse-native-namestring
                                                   working-dir nil *default-pathname-defaults*
                                                   :as-directory t))
                                     :search nil
                                     :wait t)))
           (exit-code (sb-ext:process-exit-code proc))
           (raw-out (%hostd-truncate-string (get-output-stream-string out)
                                            *hostd-exec-max-stdout-bytes*))
           (raw-err (%hostd-truncate-string (get-output-stream-string err)
                                            *hostd-exec-max-stderr-bytes*)))
      (audit-policy-event :exec-privileged peer-info :exec-privileged
                          :details (list :command command
                                         :working-dir working-dir
                                         :exit-code exit-code)
                          :logd-socket-path (hostd-server-logd-socket-path srv))
      (let ((res (list :exit-code exit-code
                       :stdout raw-out
                       :stderr raw-err)))
        (when (find #\Newline raw-out)
          (setf res (append res (list :stdout-lines (%hostd-split-newlines raw-out)))))
        (when (find #\Newline raw-err)
          (setf res (append res (list :stderr-lines (%hostd-split-newlines raw-err)))))
        res))))

;;; World RPCs accept IDs, not server directories or identities. The policy
;;; gate authorizes the operation; SO_PEERCRED selects the only mutable user
;;; namespace. System-wide :gen-install remains a separate administrative op.

(defun %hostd-world-args (op args)
  (let ((keys (case op
                (:gen-install '(:slot :id :bundle-path :activate-p :trial-p :proof))
                (:world-install '(:id :bundle-path :proof))
                (:world-ready '(:id :session-id))
                (:world-thaw '(:id :token))
                (:world-discard '(:id :confirm))
                ((:world-status :world-confirm) nil)
                (t '(:id)))))
    (unless (and (%proper-list-p args) (%plist-p args)
                 (loop for (key) on args by #'cddr always (member key keys))
                 (or (null (getf args :id)) (%slug-p (getf args :id)))
                 (typep (getf args :activate-p) 'boolean)
                 (typep (getf args :trial-p) 'boolean))
      (%session-error :invalid-args "Invalid or unsupported arguments for ~S" op))))

(defun %hostd-generation-result (g)
  (list :slot (os-generation-slot g) :id (os-generation-id g)
        :command (os-generation-command g) :description (os-generation-description g)
        :status (os-generation-status g) :active-p (os-generation-active-p g)
        :known-good-p (os-generation-known-good-p g) :trial-p (os-generation-trial-p g)
        :unhealthy-p (os-generation-unhealthy-p g) :created-at (os-generation-created-at g)
        :metadata (os-generation-metadata g)))

(defun %hostd-world-status (srv provider root uid)
  (let* ((slot (%slot-directory root :desktop))
         (personal (%world-user-directory slot uid))
         (local (%world-listed-ids personal uid))
         (system (%world-listed-ids slot nil))
         (all-ids (sort (union local system :test #'equal) #'string<))
         (work-root (%world-work-root root uid))
         (fork-ids (loop for id in all-ids
                         for path = (format nil "~A/~A" work-root id)
                         when (ignore-errors (%world-check-workspace path uid) t)
                           collect id))
         (system-state (ignore-errors (%read-state slot :desktop)))
         (system-active (getf system-state :active))
         (pkg-status (and (typep uid '(integer 1 *))
                          (ignore-errors (pkg-store-status root uid))))
         (pkg-storage (or (getf pkg-status :storage) :none))
         (active-pkgs
           (loop for p in (getf pkg-status :packages)
                 for active = (getf p :active)
                 for unhealthy = (getf p :unhealthy)
                 when (or (and (stringp active) (plusp (length active))) unhealthy)
                   collect (list :id (getf p :id)
                                 :version active
                                 :known-good (getf p :known-good)
                                 :unhealthy unhealthy)))
         (running (when provider (%session-user-world provider uid)))
         (snapshot (find-host-provider srv :snapshot))
         (os (when (typep snapshot 'btrfs-snapshot-provider) (%btrfs-running-id snapshot)))
         (os-meta (and os (getf (%btrfs-read-descriptor snapshot os) :metadata)))
         (state (copy-list (%world-selection slot uid)))
         (token (getf state :trial-token)))
    ;; Epoch checks the private identifiers from this same observation. Only
    ;; the primary value is public. Never put a trial token in an RPC reply.
    (remf state :trial-token)
    (values (append (list :generations-root root :user-generation-dir personal
                          :work-root work-root
                          :ids all-ids
                          :user-ids local :fork-ids fork-ids
                          :system-active system-active
                          :pkg-storage pkg-storage
                          :active-packages active-pkgs
                          :running (and running (%session-world-id running))
                          :ready-p (and running (%session-record-trial-ready-p running))
                          :os-snapshot os :os-restore-id (getf os-meta :restore-id))
                    state)
            (and running (%session-record-id running)) token)))

(defun %hostd-world-request (srv op args peer)
  (%hostd-world-args op args)
  (let* ((uid (getf peer :uid))
         (id (getf args :id))
         (sessions (find-host-provider srv :session))
         (provider (and (typep sessions 'linux-session-provider) sessions))
         (root (if provider (%session-world-root provider) *default-generations-root*))
         (slot (%slot-directory root :desktop)))
    (unless (and (typep uid '(integer 0 *))
                 (or (plusp uid) (member op '(:gen-install :world-status :world-ready))))
      (%session-error :permission-denied "A personal world requires a non-root peer"))
    (case op
      ((:gen-install :world-install)
       (let ((personal (eq op :world-install)))
         (unless (and (stringp (getf args :bundle-path))
                      (if personal id (getf args :slot)))
           (%session-error :invalid-args "Install requires a bundle path and valid target"))
         (%hostd-generation-result
          (install-generation-bundle-archive
           (if personal :desktop (getf args :slot)) (getf args :bundle-path)
           :root root :id id :owner-uid (and personal uid) :peer-uid uid
           :proof (getf args :proof) :activate-p (getf args :activate-p)
           :trial-p (getf args :trial-p t)))))
      (:world-status (%hostd-world-status srv provider root uid))
      ((:world-ready :world-confirm)
       (unless provider (%session-error :provider-not-found "No desktop session provider"))
       (if (eq op :world-ready)
           (%session-world-ready provider uid (getf peer :pid) id (getf args :session-id))
           (progn (%session-confirm-world provider slot uid)
                  (%hostd-world-status srv provider root uid))))
      (otherwise
       (unless (and (eq op :world-rollback) (null id)) (%world-check-id id))
       (%world-safe-directory slot)
       (%call-with-generation-lock slot
         (lambda ()
           (ecase op
             (:world-fork (%world-fork slot root uid (getf peer :gid) id))
             (:world-freeze (%world-freeze slot root uid id))
             (:world-thaw (%world-thaw root uid id (getf args :token)))
             (:world-discard (%world-discard root uid id (getf args :confirm)))
             ((:world-trial :world-rollback)
              (%world-select slot uid op id)
              (%hostd-world-status srv provider root uid)))))))))

;;; Sleep is serialized with synchronous snapshot/world writes by hostd's
;;; single dispatch loop. Epoch also has background workers, so consult their
;;; live state even when the caller may override application inhibitors.

(defun %active-inhibitors (srv &optional (now (monotonic-seconds)))
  (setf (%inhibitors srv)
        (delete-if (lambda (i) (<= (getf i :deadline) now)) (%inhibitors srv))))

(defun %public-inhibitor (item now)
  (list :id (getf item :id) :uid (getf item :uid) :reason (getf item :reason)
        :seconds (ceiling (- (getf item :deadline) now)) :hard nil))

(defun %sleep-inhibitors (srv)
  (let* ((now (monotonic-seconds))
         (items (mapcar (lambda (i) (%public-inhibitor i now)) (%active-inhibitors srv now))))
    (if (%epoch-busy-p srv)
        (cons '(:reason "Epoch approval or storage operation" :hard t) items)
        items)))

(defun %acquire-inhibitor (srv uid reason seconds)
  (unless (and (typep uid '(integer 0 *)) (%valid-inhibitor-p reason seconds))
    (%session-error :invalid-args "Expected peer UID, printable reason (1..160) and seconds (1..86400)"))
  (let* ((now (monotonic-seconds))
         (active (%active-inhibitors srv now)))
    (when (or (>= (length active) 128)
              (>= (count uid active :key (lambda (i) (getf i :uid))) 16))
      (%session-error :limit-exceeded "Too many sleep inhibitors"))
    (let ((item (list :id (%world-token) :uid uid :reason reason :deadline (+ now seconds))))
      (push item (%inhibitors srv))
      (%public-inhibitor item now))))

(defun %release-inhibitor (srv uid id)
  (let ((item (find id (%active-inhibitors srv) :test #'equal :key (lambda (i) (getf i :id)))))
    (unless (and item (or (eql uid 0) (eql uid (getf item :uid))))
      (%session-error :permission-denied "No such sleep inhibitor owned by this peer"))
    (setf (%inhibitors srv) (delete item (%inhibitors srv)))
    (list :released t :id id)))

(defun %compositor-peer-p (conn session)
  (and session (os-session-compositor-pid session)
       (eql (%hostd-client-peer-pid conn) (os-session-compositor-pid session))
       (eql (%hostd-client-peer-uid conn) (os-session-uid session))))

(defun %watch-power (srv conn session-id)
  (unless (and conn (or (null session-id) (%valid-session-id-p session-id)))
    (%session-error :invalid-args "Expected a live connection and optional session ID"))
  (when session-id
    (let ((sp (%require-session-provider srv)))
      (unless (and sp (%compositor-peer-p conn (provider-get-session sp session-id)))
        (%session-error :permission-denied "Only the session compositor can acknowledge locks")))
    ;; A plugin reload can briefly overlap the old connection.
    (dolist (old (%hostd-clients srv))
      (when (equal session-id (%power-watch old)) (setf (%power-watch old) nil))))
  (setf (%power-watch conn) (or session-id t))
  (list :watching t))

(defun %await-sleep-lock (conn token deadline)
  ;; Read only a bounded acknowledgement on this connection. Never re-enter
  ;; dispatch (which could start new work or another suspend during prepare).
  (ignore-errors
    (let ((line (%hostd-read-line nil :power-watch (%hostd-client-socket conn) deadline 128)))
      (equal (list :locked token)
             (%hostd-safe-read-request (sb-ext:octets-to-string line :external-format :utf-8))))))

(defun %broadcast-power (srv event)
  (let* ((prepare (eq (getf event :event) :prepare-sleep))
         (sp (and prepare (%require-session-provider srv)))
         (sessions (when sp (provider-list-sessions sp)))
         (token (when sessions (%world-token)))
         (locks nil))
    (dolist (conn (%hostd-clients srv))
      (let ((watch (%power-watch conn)))
        (when (and watch (not (%hostd-client-closed-p conn)))
          (let* ((session (find watch sessions :key #'os-session-id :test #'equal))
                 (lock (%compositor-peer-p conn session)))
            (when lock (push (cons session conn) locks))
            (%hostd-send-conn conn (list :id 0 :ok t :result
                                         (if lock (list* :lock-token token event) event)))))))
    ;; The hostd session :locked flag alone does not hide windows or grab
    ;; input. Require the compositor itself, even if that flag was set earlier.
    ;; Drain every acknowledgement, even if another desktop vetoes sleep.
    (let ((deadline (%hostd-deadline 3)) (failed nil))
      (dolist (session sessions)
        (when (os-session-compositor-pid session)
          (let ((conn (cdr (assoc session locks))))
            (unless (and conn (%await-sleep-lock conn token deadline))
              (push (os-session-id session) failed)))))
      (when failed
        (%session-error :lock-failed "No lock acknowledgement for ~{~A~^, ~}" failed)))))

(defun %hostd-sleep (srv provider target force)
  (unless (%valid-suspend-state-p target)
    (%session-error :invalid-args "Invalid sleep target ~S" target))
  (let ((blocker (find-if (lambda (i) (or (not force) (getf i :hard))) (%sleep-inhibitors srv))))
    (when blocker
      (%session-error :inhibited "Sleep inhibited by ~A" (getf blocker :reason))))
  (provider-suspend provider :state target :notify (lambda (event) (%broadcast-power srv event))))

(defun %hostd-sleep-request (srv op args peer conn)
  (let ((p (%require-power-provider srv))
        (uid (getf peer :uid)))
    (unless p (%session-error :provider-not-found "No :power provider registered"))
    (flet ((fields (&rest keys)
             (unless (and (%plist-p args) (loop for (k) on args by #'cddr always (member k keys)))
               (%session-error :invalid-args "Invalid fields for ~S" op))))
      (ecase op
        (:power-watch (fields :session) (%watch-power srv conn (getf args :session)))
        (:power-inhibitors (fields) (%sleep-inhibitors srv))
        (:power-inhibit
         (fields :reason :seconds)
         (%acquire-inhibitor srv uid (getf args :reason) (getf args :seconds 300)))
        (:power-release
         (fields :id)
         (unless (stringp (getf args :id)) (%session-error :invalid-args "Expected inhibitor ID"))
         (%release-inhibitor srv uid (getf args :id)))
        (:power-policy (fields) (%power-policy srv))
        (:power-set-policy
         (unless (%valid-power-changes-p args) (%session-error :invalid-args "Invalid sleep policy"))
         (let ((policy (copy-list (%power-policy srv))))
           (loop for (key value) on args by #'cddr do (setf (getf policy key) value))
           (when (%power-policy-path srv) (%write-data-file (%power-policy-path srv) policy))
           (setf (%power-policy srv) policy)))
        (:power-event
         (fields :event :idle-seconds)
         (let ((event (getf args :event)) (seconds (getf args :idle-seconds)))
           (unless (%valid-power-event-p event seconds) (%session-error :invalid-args "Invalid power event"))
           (when (typep p 'linux-power-provider) (%invalidate-power-cache p))
           (let ((target (power-policy-action (%power-policy srv) event
                                              (os-power-ac-online-p (provider-power-status p))
                                              :idle-seconds seconds)))
             (if (or (eq target :ignore)
                     (and (eq event :lid-close) (typep p 'linux-power-provider)
                          (%external-display-active-p p)))
                 '(:ignored t)
                 (%hostd-sleep srv p target nil)))))
        ((:power-suspend :power-suspend-force)
         (fields :state)
         (%hostd-sleep srv p (getf args :state :mem) (eq op :power-suspend-force)))))))

(defun %dispatch-hostd-request (srv req &optional conn)
  (let ((id (getf req :id))
        (op (getf req :op))
        (args (getf req :args)))
    (multiple-value-bind (actual-peer policy-peer)
        (%hostd-resolve-client-peer srv conn)
      ;; Policy gate before dispatch
      (when (hostd-server-enforce-policy-p srv)
        (multiple-value-bind (action rule)
            (evaluate-policy (hostd-server-policy-rules srv) policy-peer op)
          (declare (ignore rule))
          (case action
            (:deny
             (audit-policy-event :deny actual-peer op
                                 :details (list :reason :policy-deny)
                                 :logd-socket-path (hostd-server-logd-socket-path srv))
             (return-from %dispatch-hostd-request
               (%hostd-error-reply id :permission-denied
                                   (format nil "Permission denied for ~S (uid=~A)"
                                           op (getf actual-peer :uid)))))
            (:auth-required
             (let ((uid (getf actual-peer :uid)))
               (if (and (integerp uid)
                        (auth-ticket-valid-p (hostd-server-ticket-store srv) uid))
                   (audit-policy-event :allow actual-peer op
                                       :details (list :via :ticket)
                                       :logd-socket-path (hostd-server-logd-socket-path srv))
                   (progn
                     (audit-policy-event :auth-required actual-peer op
                                         :details (list :reason :ticket-missing)
                                         :logd-socket-path (hostd-server-logd-socket-path srv))
                     (return-from %dispatch-hostd-request
                       (%hostd-error-reply
                        id :auth-required
                        (format nil "Authentication required for ~S; run 'lilac-ctl auth login'"
                                op)))))))
            (:allow
             (unless (member op *hostd-readonly-ops* :test #'eq)
               (audit-policy-event :allow actual-peer op
                                   :details (list :via :policy)
                                   :logd-socket-path (hostd-server-logd-socket-path srv)))))))
      (handler-case
          (case op
          (:ping
           (list :id id :ok t
                 :result (list :pong t
                               :protocol-version +hostd-protocol-version+
                               :pid (sb-posix:getpid)
                               :uptime-seconds (if (%hostd-started-at srv)
                                                   (max 0 (- (get-universal-time)
                                                             (%hostd-started-at srv)))
                                                   0)
                               :providers (mapcar #'provider-name
                                                  (list-registered-host-providers srv)))))
          ((:epoch-inventory :epoch-request :epoch-result :epoch-cancel)
           (list :id id :ok t :result (%epoch-dispatch srv op args actual-peer)))
          (:list-providers
           (list :id id :ok t
                 :result (mapcar #'%host-provider->plist
                                 (list-registered-host-providers srv))))
          (:net-links
           (let ((p (%require-network-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (mapcar #'%network-link->plist (provider-list-links p)))
                 (%hostd-error-reply id :provider-not-found "No :network provider registered"))))
          (:net-routes
           (let ((p (%require-network-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (mapcar #'%network-route->plist (provider-list-routes p)))
                 (%hostd-error-reply id :provider-not-found "No :network provider registered"))))
          (:net-dns
           (let ((p (%require-network-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (%dns-config->plist (provider-get-dns p)))
                 (%hostd-error-reply id :provider-not-found "No :network provider registered"))))
          ((:net-up :net-down)
           (let ((p (%require-network-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :network provider registered"))
               ((not (and (%plist-p args) (valid-interface-name-p (getf args :name))))
                (%hostd-error-reply id :invalid-args
                                    (format nil "~S requires plist with valid interface :name" op)))
               (t
                (let ((link (if (eq op :net-up)
                                (provider-link-up p (getf args :name))
                                (provider-link-down p (getf args :name)))))
                  (list :id id :ok t
                        :result (if (typep link 'os-network-link)
                                    (%network-link->plist link)
                                    link)))))))
          (:net-dhcp
           (let ((p (%require-network-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :network provider registered"))
               ((not (and (%plist-p args) (valid-interface-name-p (getf args :name))))
                (%hostd-error-reply id :invalid-args
                                    ":net-dhcp requires plist with valid interface :name"))
               (t
                (list :id id :ok t
                      :result (provider-run-dhcp p (getf args :name)))))))
          (:net-set-dns
           (let ((p (%require-network-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :network provider registered"))
               ((not (%plist-p args))
                (%hostd-error-reply id :invalid-args
                                    ":net-set-dns requires plist with :nameservers"))
               (t
                (let ((nameservers (getf args :nameservers))
                      (search-domains (getf args :search-domains)))
                  (if (and (consp nameservers) (%string-list-p nameservers)
                           (every #'%valid-ip-string-p nameservers)
                           (%string-list-p search-domains)
                           (every #'%valid-search-domain-p search-domains))
                      (let ((dns (provider-set-dns p nameservers :search-domains search-domains)))
                        (list :id id :ok t
                              :result (if (typep dns 'os-dns-config)
                                          (%dns-config->plist dns)
                                          dns)))
                      (%hostd-error-reply id :invalid-args
                                          ":net-set-dns requires valid IP :nameservers and optional :search-domains")))))))
          (:net-status
           (let ((p (%require-network-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (list :links (mapcar #'%network-link->plist (provider-list-links p))
                                     :routes (mapcar #'%network-route->plist (provider-list-routes p))
                                     :dns (%dns-config->plist (provider-get-dns p))))
                 (%hostd-error-reply id :provider-not-found "No :network provider registered"))))
          (:os-list
           (let ((p (%require-snapshot-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (mapcar #'%os-snapshot->plist (provider-list-snapshots p)))
                 (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))))
          (:host-status
           (list :id id :ok t :result (%host-status-report srv)))
          (:host-stage
           (let ((p (%require-snapshot-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (%headless-host-stage-direct p args actual-peer))
                 (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))))
          (:os-create
           (let ((p (%require-snapshot-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))
               ((not (and (%plist-p args) (%valid-snapshot-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args
                                    ":os-create requires plist with valid snapshot :id"))
               ((not (and (typep (getf args :description) '(or null string))
                          (or (null (getf args :source-subvol))
                              (%valid-snapshot-subvol-p (getf args :source-subvol)))
                          (typep (getf args :pinned) 'boolean)))
                (%hostd-error-reply id :invalid-args
                                    ":os-create optional :description, :source-subvol, or :pinned invalid"))
               (t
                (let ((snap (provider-create-snapshot p (getf args :id)
                                                      :description (getf args :description)
                                                      :source-subvol (getf args :source-subvol)
                                                      :pinned (getf args :pinned))))
                  (list :id id :ok t
                        :result (if (typep snap 'os-snapshot)
                                    (%os-snapshot->plist snap)
                                    snap)))))))
          (:os-delete
           (let ((p (%require-snapshot-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))
               ((not (and (%plist-p args) (%valid-snapshot-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args
                                    ":os-delete requires plist with valid snapshot :id"))
               (t
                (list :id id :ok t
                      :result (provider-delete-snapshot p (getf args :id)))))))
          (:os-activate
           (let ((p (%require-snapshot-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))
               ((not (and (%plist-p args) (%valid-snapshot-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args
                                    ":os-activate requires plist with valid snapshot :id"))
               (t
                (let ((trial (if (%hostd-plist-key-present-p args :trial)
                                 (getf args :trial)
                                 t))
                      (max-boots (getf args :max-trial-boots)))
                  (if (and (typep trial 'boolean)
                           (or (null max-boots) (typep max-boots '(integer 1 *))))
                      (let ((snap (provider-activate-snapshot
                                   p (getf args :id)
                                   :trial trial
                                   :max-trial-boots (or max-boots 2))))
                        (list :id id :ok t
                              :result (if (typep snap 'os-snapshot)
                                          (%os-snapshot->plist snap)
                                          snap)))
                      (%hostd-error-reply id :invalid-args
                                          ":os-activate requires boolean :trial and positive integer :max-trial-boots")))))))
          (:os-confirm
           (let ((p (%require-snapshot-provider srv)))
             (if p
                 (let ((snap (provider-confirm-snapshot p)))
                   (list :id id :ok t
                         :result (if (typep snap 'os-snapshot)
                                     (%os-snapshot->plist snap)
                                     snap)))
                 (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))))
          (:os-rollback
           (let ((p (%require-snapshot-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))
               ((and args (not (%plist-p args)))
                (%hostd-error-reply id :invalid-args ":os-rollback args must be NIL or a plist"))
               ((and args (getf args :id) (not (%valid-snapshot-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args ":os-rollback :id must be a valid snapshot slug"))
               (t
                (list :id id :ok t
                      :result (provider-rollback-snapshot p :id (and args (getf args :id))))))))
          (:os-prune
           (let ((p (%require-snapshot-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :snapshot provider registered"))
               ((and args (not (%plist-p args)))
                (%hostd-error-reply id :invalid-args ":os-prune args must be NIL or a plist"))
               (t
                (let ((keep (if (and args (%hostd-plist-key-present-p args :keep))
                                (getf args :keep)
                                5)))
                  (if (typep keep '(integer 0 *))
                      (list :id id :ok t
                            :result (provider-prune-snapshots p :keep keep))
                      (%hostd-error-reply id :invalid-args
                                          ":os-prune :keep must be a non-negative integer")))))))
          ((:gen-install :world-install :world-status :world-ready :world-fork :world-freeze
            :world-thaw :world-discard :world-trial :world-confirm :world-rollback)
           (list :id id :ok t :result (%hostd-world-request srv op args actual-peer)))
          ((:pkg-status :pkg-install :pkg-activate :pkg-rollback :pkg-mark-unhealthy
            :pkg-remove :pkg-fork)
           (list :id id :ok t :result (%hostd-pkg-request srv op args actual-peer)))
          (:power-status
           (let ((p (%require-power-provider srv)))
             (if p
                 (let ((st (provider-power-status p)))
                   (list :id id :ok t
                         :result (if (typep st 'os-power-status)
                                     (%power-status->plist st)
                                     st)))
                 (%hostd-error-reply id :provider-not-found "No :power provider registered"))))
          (:power-set-backlight
           (let ((p (%require-power-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :power provider registered"))
               ((not (and (%plist-p args)
                          (%hostd-plist-key-present-p args :percent)
                          (%valid-backlight-percent-p (getf args :percent))
                          (or (null (getf args :device))
                              (%valid-sysfs-name-p (getf args :device)))))
                (%hostd-error-reply id :invalid-args
                                    ":power-set-backlight requires plist with integer :percent 0..100 and optional valid :device"))
               (t
                (list :id id :ok t
                      :result (provider-set-backlight p (getf args :percent)
                                                      :device (getf args :device)))))))
          (:power-set-profile
           (let ((p (%require-power-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :power provider registered"))
               ((not (and (%plist-p args)
                          (%valid-power-profile-p (getf args :profile))))
                (%hostd-error-reply id :invalid-args
                                    ":power-set-profile requires plist with :profile (:power-saver, :balanced, or :performance)"))
               (t
                (list :id id :ok t
                      :result (provider-set-power-profile p (getf args :profile)))))))
          ((:power-suspend :power-suspend-force :power-watch :power-policy :power-set-policy
            :power-event :power-inhibitors :power-inhibit :power-release)
           (list :id id :ok t :result (%hostd-sleep-request srv op args actual-peer conn)))
          (:audio-status
           (let ((p (%require-audio-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :audio provider registered"))
               ((and args (not (%plist-p args)))
                (%hostd-error-reply id :invalid-args ":audio-status args must be NIL or a plist"))
               ((and args (not (%valid-runtime-dir-p (getf args :runtime-dir))))
                (%hostd-error-reply id :invalid-args ":audio-status :runtime-dir must be NIL or a safe absolute path"))
               (t
                (let ((st (provider-audio-status p :runtime-dir (and args (getf args :runtime-dir)))))
                  (list :id id :ok t
                        :result (if (typep st 'os-audio-status)
                                    (%audio-status->plist st)
                                    st)))))))
          (:audio-set-volume
           (let ((p (%require-audio-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :audio provider registered"))
               ((not (and (%plist-p args)
                          (%valid-audio-node-id-p (getf args :node-id) :allow-default-alias t)
                          (%hostd-plist-key-present-p args :volume)
                          (%normalize-audio-volume (getf args :volume))
                          (%valid-runtime-dir-p (getf args :runtime-dir))))
                (%hostd-error-reply id :invalid-args
                                    ":audio-set-volume requires valid :node-id, :volume (0.0..1.5 or 0..150), and optional safe :runtime-dir"))
               (t
                (list :id id :ok t
                      :result (provider-set-audio-volume p (getf args :node-id) (getf args :volume)
                                                         :runtime-dir (getf args :runtime-dir)))))))
          (:audio-set-mute
           (let ((p (%require-audio-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :audio provider registered"))
               ((not (and (%plist-p args)
                          (%valid-audio-node-id-p (getf args :node-id) :allow-default-alias t)
                          (%hostd-plist-key-present-p args :muted)
                          (%valid-audio-mute-p (getf args :muted))
                          (%valid-runtime-dir-p (getf args :runtime-dir))))
                (%hostd-error-reply id :invalid-args
                                    ":audio-set-mute requires valid :node-id, :muted (T, NIL, or :TOGGLE), and optional safe :runtime-dir"))
               (t
                (list :id id :ok t
                      :result (provider-set-audio-mute p (getf args :node-id) (getf args :muted)
                                                       :runtime-dir (getf args :runtime-dir)))))))
          (:audio-set-default
           (let ((p (%require-audio-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :audio provider registered"))
               ((not (and (%plist-p args)
                          (%valid-audio-node-id-p (getf args :node-id) :allow-default-alias nil)
                          (%valid-runtime-dir-p (getf args :runtime-dir))))
                (%hostd-error-reply id :invalid-args
                                    ":audio-set-default requires positive integer :node-id and optional safe :runtime-dir"))
               (t
                (list :id id :ok t
                      :result (provider-set-default-audio-node p (getf args :node-id)
                                                               :runtime-dir (getf args :runtime-dir)))))))
          (:auth-status
           (let* ((uid (getf actual-peer :uid))
                  (store (hostd-server-ticket-store srv))
                  (active (and (integerp uid) (auth-ticket-valid-p store uid)))
                  (remaining (if active (auth-ticket-remaining store uid) 0)))
             (list :id id :ok t
                   :result (list :uid uid
                                 :user (getf actual-peer :user)
                                 :groups (getf actual-peer :groups)
                                 :ticket-active-p (and active t)
                                 :remaining-seconds remaining))))
          (:auth-verify
           (cond
             ((not (and (%plist-p args)
                        (stringp (getf args :password))))
              (%hostd-error-reply id :invalid-args
                                  ":auth-verify requires plist with string :password"))
             ((and (%hostd-plist-key-present-p args :ttl)
                   (not (or (null (getf args :ttl))
                            (typep (getf args :ttl) '(integer 1 3600)))))
              (%hostd-error-reply id :invalid-args
                                  ":auth-verify :ttl must be an integer between 1 and 3600"))
             (t
              (let* ((uid (getf actual-peer :uid))
                     (user (getf actual-peer :user))
                     (password (getf args :password))
                     (ttl (or (getf args :ttl)
                              (%hostd-default-ticket-ttl srv policy-peer))))
                (if (and (integerp uid) (stringp user) (> (length user) 0)
                         (verify-user-password user password
                                               :auth-helper (hostd-server-auth-helper srv)
                                               :pam-service (hostd-server-pam-service srv)))
                    (let ((store (hostd-server-ticket-store srv)))
                      (grant-auth-ticket store uid :ttl ttl :user user)
                      (audit-policy-event :auth-granted actual-peer :auth-verify
                                          :details (list :ttl ttl)
                                          :logd-socket-path (hostd-server-logd-socket-path srv))
                      (list :id id :ok t
                            :result (list :authenticated t
                                          :uid uid
                                          :user user
                                          :remaining-seconds (auth-ticket-remaining store uid))))
                    (progn
                      (audit-policy-event :auth-failed actual-peer :auth-verify
                                          :details (list :reason (if user :invalid-credentials :unknown-uid))
                                          :logd-socket-path (hostd-server-logd-socket-path srv))
                      (%hostd-error-reply id :auth-failed "Authentication failed")))))))
          (:auth-revoke
           (let* ((uid (getf actual-peer :uid))
                  (store (hostd-server-ticket-store srv)))
             (when (integerp uid)
               (revoke-auth-ticket store uid))
             (audit-policy-event :auth-revoked actual-peer :auth-revoke
                                 :logd-socket-path (hostd-server-logd-socket-path srv))
             (list :id id :ok t
                   :result (list :revoked t :uid uid))))
          (:exec-privileged
           (cond
             ((not (and (%plist-p args)
                        (%hostd-valid-exec-command-p (getf args :command))
                        (%hostd-valid-working-dir-p (getf args :working-dir))
                        (or (null (getf args :env))
                            (and (%string-list-p (getf args :env))
                                 (<= (length (getf args :env)) 64)
                                 (every #'%hostd-valid-exec-env-entry-p (getf args :env))))))
              (%hostd-error-reply id :invalid-args
                                  ":exec-privileged requires non-empty string list :command and optional safe :working-dir / :env"))
             (t
              (list :id id :ok t
                    :result (%hostd-run-privileged-command
                             srv actual-peer
                             (getf args :command)
                             (getf args :working-dir)
                             (getf args :env))))))
          (:session-list
           (let ((p (%require-session-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (mapcar #'%os-session->plist (provider-list-sessions p)))
                 (%hostd-error-reply id :provider-not-found "No :session provider registered"))))
          (:session-profiles
           (let ((p (%require-session-provider srv)))
             (if p
                 (list :id id :ok t
                       :result (provider-list-session-profiles p))
                 (%hostd-error-reply id :provider-not-found "No :session provider registered"))))
          (:session-get
           (let ((p (%require-session-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :session provider registered"))
               ((not (and (%plist-p args) (%valid-session-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args ":session-get requires plist with valid session :id"))
               (t
                (let ((sess (provider-get-session p (getf args :id))))
                  (list :id id :ok t
                        :result (when sess (%os-session->plist sess))))))))
          (:session-login
           (let ((p (%require-session-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :session provider registered"))
               ((not (and (%plist-p args)
                          (%valid-session-username-p (getf args :username))
                          (stringp (getf args :password))
                          (or (null (getf args :seat)) (%valid-session-seat-p (getf args :seat)))
                          (%valid-session-vt-p (getf args :vt))
                          (or (null (getf args :command)) (%valid-session-command-p (getf args :command)))
                          (or (null (getf args :profile)) (%valid-session-profile-id-p (getf args :profile)))))
                (%hostd-error-reply id :invalid-args
                                    ":session-login requires valid :username, string :password, and optional :seat, :vt, :command, :profile"))
               (t
                (let ((sess (provider-login-session p
                                                    (getf args :username)
                                                    (getf args :password)
                                                    :seat (getf args :seat)
                                                    :vt (getf args :vt)
                                                    :command (getf args :command)
                                                    :profile (getf args :profile))))
                  (list :id id :ok t
                        :result (if (typep sess 'os-session)
                                    (%os-session->plist sess)
                                    sess)))))))
          (:session-logout
           (let ((p (%require-session-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :session provider registered"))
               ((not (and (%plist-p args) (%valid-session-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args ":session-logout requires plist with valid session :id"))
               (t
                (let ((sess (provider-get-session p (getf args :id))))
                  (if (null sess)
                      (%hostd-error-reply id :session-not-found
                                          (format nil "Session ~A not found" (getf args :id)))
                      (or (%hostd-authorize-session-target srv id :session-logout actual-peer policy-peer sess)
                          (list :id id :ok t
                                :result (provider-logout-session p (getf args :id))))))))))
          (:session-lock
           (let ((p (%require-session-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :session provider registered"))
               ((not (and (%plist-p args) (%valid-session-id-p (getf args :id))))
                (%hostd-error-reply id :invalid-args ":session-lock requires plist with valid session :id"))
               (t
                (let ((sess (provider-get-session p (getf args :id))))
                  (if (null sess)
                      (%hostd-error-reply id :session-not-found
                                          (format nil "Session ~A not found" (getf args :id)))
                      (or (%hostd-authorize-session-target srv id :session-lock actual-peer policy-peer sess)
                          (let ((locked (provider-lock-session p (getf args :id))))
                            (list :id id :ok t
                                  :result (if (typep locked 'os-session)
                                              (%os-session->plist locked)
                                              locked))))))))))
          (:session-unlock
           (let ((p (%require-session-provider srv)))
             (cond
               ((null p)
                (%hostd-error-reply id :provider-not-found "No :session provider registered"))
               ((not (and (%plist-p args)
                          (%valid-session-id-p (getf args :id))
                          (stringp (getf args :password))))
                (%hostd-error-reply id :invalid-args
                                    ":session-unlock requires plist with valid session :id and string :password"))
               (t
                (let ((unlocked (provider-unlock-session p (getf args :id) (getf args :password))))
                  (list :id id :ok t
                        :result (if (typep unlocked 'os-session)
                                    (%os-session->plist unlocked)
                                    unlocked)))))))
          (:shutdown
           (setf (%hostd-shutdown-requested srv) t)
           (list :id id :ok t :result (list :accepted t :action :shutdown)))
          (otherwise
           (%hostd-error-reply id :unknown-op (format nil "Unsupported hostd op ~S" op))))
        (session-provider-error (c)
          (%hostd-error-reply id (session-error-type c) (session-error-message c)))
        (error (c)
          (%hostd-error-reply id :operation-failed (princ-to-string c)))))))

;;; ---------------------------------------------------------------------------
;;; Non-blocking Client Event Loop
;;; ---------------------------------------------------------------------------

(defun %process-hostd-client-buf (srv conn &optional (scan-start 0))
  (let ((buf (%hostd-client-buffer conn))
        (start scan-start))
    (loop
      (let ((nl (position 10 buf :start start)))
        (unless nl (return))
        (let* ((line-oct (subseq buf 0 nl))
               (rest-len (- (fill-pointer buf) (1+ nl))))
          (when (> rest-len 0)
            (replace buf buf :start1 0 :start2 (1+ nl) :end2 (fill-pointer buf)))
          (setf (fill-pointer buf) rest-len
                start 0)
          (let ((line (handler-case
                          (string-trim '(#\Space #\Tab #\Return)
                                       (sb-ext:octets-to-string line-oct :external-format :utf-8))
                        (error () nil))))
            (cond
              ((null line)
               (%hostd-send-conn conn (%hostd-error-reply nil :parse-error "Invalid UTF-8 in request")))
              ((> (length line) 0)
               (let ((resp
                       (handler-case
                           (let ((req (%hostd-safe-read-request line)))
                             (if (%plist-p req)
                                 (%dispatch-hostd-request srv req conn)
                                 (%hostd-error-reply nil :malformed-request
                                                     "Request must be a plist with unique keyword keys")))
                         (error (c)
                           (%hostd-error-reply nil :parse-error (princ-to-string c))))))
                 (%hostd-send-conn conn resp))))))))))

(defun %poll-hostd-clients (srv)
  ;; Accept pending connections non-blockingly
  (let ((lsock (%hostd-listen-socket srv)))
    (when lsock
      (loop
        (let ((csock (handler-case (sb-bsd-sockets:socket-accept lsock) (error () nil))))
          (unless csock (return))
          (setf (sb-bsd-sockets:non-blocking-mode csock) t)
          (if (>= (length (%hostd-clients srv)) *max-hostd-clients*)
              (progn
                (ignore-errors
                  (sb-bsd-sockets:socket-send
                   csock
                   (%hostd-serialize (%hostd-error-reply nil :too-many-clients
                                                         "hostd client limit reached"))
                   nil :nosignal t))
                (ignore-errors (sb-bsd-sockets:socket-close csock)))
              (multiple-value-bind (pid uid gid)
                  (handler-case (socket-peer-credentials csock)
                    (error () (values nil nil nil)))
                (push (make-instance '%hostd-client
                                     :socket csock
                                     :peer-pid pid
                                     :peer-uid uid
                                     :peer-gid gid)
                      (%hostd-clients srv))))))))
  ;; Drain readable bytes from active clients
  (let ((scratch (%hostd-recv-scratch srv)))
    (dolist (conn (%hostd-clients srv))
      (loop while (not (%hostd-client-closed-p conn)) do
        (handler-case
            (multiple-value-bind (_d len)
                (sb-bsd-sockets:socket-receive (%hostd-client-socket conn) scratch (length scratch))
              (declare (ignore _d))
              (cond
                ((null len) (return))
                ((zerop len)
                 (setf (%hostd-client-closed-p conn) t)
                 (ignore-errors (sb-bsd-sockets:socket-close (%hostd-client-socket conn)))
                 (return))
                (t
                 (let ((buf (%hostd-client-buffer conn)))
                   (when (> (+ (fill-pointer buf) len) *max-hostd-line-bytes*)
                     (%hostd-send-conn conn (%hostd-error-reply nil :line-too-long
                                                                "hostd request exceeded 64 KiB limit"))
                     (setf (%hostd-client-closed-p conn) t)
                     (ignore-errors (sb-bsd-sockets:socket-close (%hostd-client-socket conn)))
                     (return))
                   (let ((prev-len (fill-pointer buf)))
                     (dotimes (i len)
                       (vector-push-extend (aref scratch i) buf))
                     (%process-hostd-client-buf srv conn prev-len))))))
          (error ()
            (setf (%hostd-client-closed-p conn) t)
            (ignore-errors (sb-bsd-sockets:socket-close (%hostd-client-socket conn)))
            (return))))))
  (setf (%hostd-clients srv)
        (remove-if #'%hostd-client-closed-p (%hostd-clients srv))))

;;; ---------------------------------------------------------------------------
;;; Server Lifecycle
;;; ---------------------------------------------------------------------------

(defun start-hostd-server (srv)
  "Bind SRV's Unix socket (chmod 0666), start registered providers, and signal
LILAC_NOTIFY_FD readiness."
  (let ((path (hostd-server-socket-path srv)))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (ensure-directories-exist path)
    (let ((sock (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
      (setf (sb-bsd-sockets:non-blocking-mode sock) t)
      (sb-bsd-sockets:socket-bind sock path)
      (sb-bsd-sockets:socket-listen sock 16)
      (setf (%hostd-listen-socket srv) sock))
    (ignore-errors (sb-posix:chmod path #o666))
    (setf (%hostd-started-at srv) (get-universal-time))
    (dolist (p (list-registered-host-providers srv))
      (handler-case (provider-start p)
        (error () nil)))
    (%hostd-signal-notify-fd-if-present)
    srv))

(defun stop-hostd-server (srv)
  "Stop registered providers, close client and listen sockets, and unlink socket path."
  (when srv
    (setf (hostd-server-running-p srv) nil)
    (%epoch-shutdown srv)
    (dolist (p (list-registered-host-providers srv))
      (ignore-errors (provider-stop p)))
    (dolist (c (%hostd-clients srv))
      (setf (%hostd-client-closed-p c) t)
      (ignore-errors (sb-bsd-sockets:socket-close (%hostd-client-socket c))))
    (setf (%hostd-clients srv) nil)
    (when (%hostd-listen-socket srv)
      (ignore-errors (sb-bsd-sockets:socket-close (%hostd-listen-socket srv)))
      (setf (%hostd-listen-socket srv) nil))
    (let ((path (hostd-server-socket-path srv)))
      (when (and path (probe-file path))
        (ignore-errors (delete-file path))))))

(defun %hostd-poll-fds (srv)
  (let ((fds nil)
        (lsock (%hostd-listen-socket srv)))
    (when lsock
      (let ((fd (ignore-errors (sb-bsd-sockets:socket-file-descriptor lsock))))
        (when (and (integerp fd) (>= fd 0))
          (push fd fds))))
    (dolist (conn (%hostd-clients srv))
      (unless (%hostd-client-closed-p conn)
        (let ((fd (ignore-errors (sb-bsd-sockets:socket-file-descriptor (%hostd-client-socket conn)))))
          (when (and (integerp fd) (>= fd 0))
            (push fd fds)))))
    fds))

(defun hostd-step (srv)
  "Perform one non-blocking accept/read/dispatch pass on SRV and reap exited session children."
  (%poll-hostd-clients srv)
  (when (%epoch-requests srv) (%epoch-tick srv))
  (when (%host-check srv) (%host-health-tick srv))
  (let ((sp (find-host-provider srv :session)))
    (when (typep sp 'session-provider)
      (ignore-errors (provider-reap-sessions sp)))))

(defun run-hostd (srv &key (tick-seconds 0.05))
  "Run SRV's main event loop until shutdown is requested or signal arrives."
  (setf (hostd-server-running-p srv) t
        (%hostd-shutdown-requested srv) nil)
  (let ((timeout-ms (max 1 (round (* (max 0.001 tick-seconds) 1000)))))
    (unwind-protect
         (loop while (and (hostd-server-running-p srv)
                          (null (%hostd-shutdown-requested srv)))
               do (hostd-step srv)
                  (when (and (hostd-server-running-p srv)
                             (null (%hostd-shutdown-requested srv)))
                    (%daemon-poll-fds (%hostd-poll-fds srv) timeout-ms)))
      (stop-hostd-server srv))))

;;; ---------------------------------------------------------------------------
;;; Standalone CLI Entrypoint (build/lilac-hostd)
;;; ---------------------------------------------------------------------------

(defun %hostd-install-signals (srv)
  (flet ((stop-fn (sig info ctx)
           (declare (ignore sig info ctx))
           (setf (%hostd-shutdown-requested srv) t)))
    (sb-sys:enable-interrupt sb-posix:sigterm #'stop-fn)
    (sb-sys:enable-interrupt sb-posix:sigint #'stop-fn)))

(defun %hostd-parse-cli (argv)
  (let ((mode :serve)
        (socket *default-hostd-socket-path*)
        (sys-net-dir "/sys/class/net")
        (resolv-conf "/etc/resolv.conf")
        (network-config "/etc/lilac/network.sexp")
        (os-generations-dir "/var/lib/lilac/os-generations")
        (session-config *default-session-config-path*)
        (policy-path *default-hostd-policy-path*)
        (auth-helper *default-auth-helper-path*)
        (pam-service *default-pam-service*)
        (spawn-helper "/usr/local/libexec/lilac-spawn")
        (logd-socket *default-logd-socket-path*)
        (auto-dhcp t)
        (dhcp-timeout 15)
        (ctl-expr nil)
        (i 0)
        (n (length argv)))
    (loop while (< i n) do
      (let ((a (nth i argv)))
        (cond
          ((string= a "--power-input")        (setf mode :power-input))
          ((string= a "--serve")              (setf mode :serve))
          ((string= a "--socket")             (when (< (1+ i) n) (incf i) (setf socket (nth i argv))))
          ((string= a "--sys-net-dir")        (when (< (1+ i) n) (incf i) (setf sys-net-dir (nth i argv))))
          ((string= a "--resolv-conf")        (when (< (1+ i) n) (incf i) (setf resolv-conf (nth i argv))))
          ((string= a "--network-config")     (when (< (1+ i) n) (incf i) (setf network-config (nth i argv))))
          ((string= a "--os-generations-dir") (when (< (1+ i) n) (incf i) (setf os-generations-dir (nth i argv))))
          ((string= a "--session-config")     (when (< (1+ i) n) (incf i) (setf session-config (nth i argv))))
          ((string= a "--policy")             (when (< (1+ i) n) (incf i) (setf policy-path (nth i argv))))
          ((string= a "--auth-helper")        (when (< (1+ i) n) (incf i) (setf auth-helper (nth i argv))))
          ((string= a "--pam-service")        (when (< (1+ i) n) (incf i) (setf pam-service (nth i argv))))
          ((string= a "--spawn-helper")       (when (< (1+ i) n) (incf i) (setf spawn-helper (nth i argv))))
          ((string= a "--logd-socket")        (when (< (1+ i) n) (incf i) (setf logd-socket (nth i argv))))
          ((string= a "--dhcp-timeout")
           (when (< (1+ i) n)
             (incf i)
             (let ((parsed (ignore-errors (parse-integer (nth i argv)))))
               (when (and parsed (<= 1 parsed 300))
                 (setf dhcp-timeout parsed)))))
          ((string= a "--no-auto-dhcp")       (setf auto-dhcp nil))
          ((string= a "--ctl")
           (setf mode :ctl)
           (when (< (1+ i) n) (incf i) (setf socket (nth i argv)))
           (when (< (1+ i) n) (incf i) (setf ctl-expr (nth i argv))))
          ((or (string= a "-h") (string= a "--help"))
           (setf mode :help))))
      (incf i))
    (list :mode mode :socket socket :sys-net-dir sys-net-dir
          :resolv-conf resolv-conf :network-config network-config
          :os-generations-dir os-generations-dir
          :session-config session-config
          :policy-path policy-path :auth-helper auth-helper
          :pam-service pam-service :spawn-helper spawn-helper
          :logd-socket logd-socket
          :auto-dhcp auto-dhcp
          :dhcp-timeout dhcp-timeout :ctl-expr ctl-expr)))

(defun lilac-hostd-cli-main ()
  (sb-ext:disable-debugger)
  (when (equal (second sb-ext:*posix-argv*) "--epoch-job")
    (sb-ext:exit :code (%replica-run-job (third sb-ext:*posix-argv*))))
  (let* ((opts (%hostd-parse-cli (rest sb-ext:*posix-argv*)))
         (mode (getf opts :mode)))
    (case mode
      (:help
       (format t "Usage: lilac-hostd [--serve | --power-input [--socket PATH] | --ctl SOCKET EXPR | --help]~%")
       (format t "  --serve [--socket PATH] [--no-auto-dhcp] [--resolv-conf PATH] [--network-config PATH] [--os-generations-dir PATH] [--sys-net-dir PATH] [--dhcp-timeout SECS]~%")
       (format t "  --ctl SOCKET (ping|providers|links|routes|dns|status|snapshots|power|audio|sessions|shutdown|'<sexp>')~%")
       (sb-ext:exit :code 0))
      (:power-input
       (%run-power-input (make-hostd-backend :socket-path (getf opts :socket))))
      (:ctl
       (handler-case
           (let* ((backend (make-hostd-backend :socket-path (getf opts :socket)))
                  (expr (or (getf opts :ctl-expr) "ping"))
                  (res (cond
                         ((string-equal expr "ping")           (%hostd-rpc backend :ping nil))
                         ((or (string-equal expr "providers")
                              (string-equal expr "list-providers"))
                          (%hostd-rpc backend :list-providers nil))
                         ((or (string-equal expr "links")
                              (string-equal expr "net-links"))
                          (%hostd-rpc backend :net-links nil))
                         ((or (string-equal expr "routes")
                              (string-equal expr "net-routes"))
                          (%hostd-rpc backend :net-routes nil))
                         ((or (string-equal expr "dns")
                              (string-equal expr "net-dns"))
                          (%hostd-rpc backend :net-dns nil))
                         ((or (string-equal expr "status")
                              (string-equal expr "net-status"))
                          (%hostd-rpc backend :net-status nil))
                         ((or (string-equal expr "snapshots")
                              (string-equal expr "os-list"))
                          (%hostd-rpc backend :os-list nil))
                         ((or (string-equal expr "power")
                              (string-equal expr "power-status"))
                          (%hostd-rpc backend :power-status nil))
                         ((or (string-equal expr "audio")
                              (string-equal expr "audio-status"))
                          (let ((rt (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
                            (%hostd-rpc backend :audio-status
                                        (when (and rt (> (length rt) 0) (%valid-runtime-dir-p rt))
                                          (list :runtime-dir rt)))))
                         ((or (string-equal expr "sessions")
                              (string-equal expr "session-list"))
                          (%hostd-rpc backend :session-list nil))
                         ((string-equal expr "shutdown")       (%hostd-rpc backend :shutdown nil))
                         (t
                          (let ((form (%hostd-safe-read-request expr)))
                            (unless (%plist-p form)
                              (error "Control expression must be a plist (:op ... :args ...)"))
                            (%hostd-rpc backend (getf form :op) (getf form :args)))))))
             (format t "~S~%" res)
             (sb-ext:exit :code 0))
         (error (c)
           (format *error-output* "lilac-hostd --ctl error: ~A~%" c)
           (sb-ext:exit :code 2))))
      (otherwise
       (let ((srv (make-hostd-server :socket-path (getf opts :socket)
                                     :sys-net-dir (getf opts :sys-net-dir)
                                     :resolv-conf-path (getf opts :resolv-conf)
                                     :network-config-path (getf opts :network-config)
                                     :os-generations-dir (getf opts :os-generations-dir)
                                     :session-config-path (getf opts :session-config)
                                     :power-policy-path "/etc/lilac/power.sexp"
                                     :policy-path (getf opts :policy-path)
                                     :auth-helper (getf opts :auth-helper)
                                     :pam-service (getf opts :pam-service)
                                     :spawn-helper (getf opts :spawn-helper)
                                     :logd-socket-path (getf opts :logd-socket)
                                     :auto-dhcp (getf opts :auto-dhcp)
                                     :dhcp-timeout (getf opts :dhcp-timeout))))
         (%hostd-install-signals srv)
         (start-hostd-server srv)
         (run-hostd srv)
         (sb-ext:exit :code 0))))))
