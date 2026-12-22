(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; ADR-011: Pure-Data Authorization Policy, SO_PEERCRED Peer Credentials,
;;; Pure-Lisp Passwd/Group Resolver, Monotonic Auth Ticket Store,
;;; PAM Helper Bridge, and Best-Effort lilac-logd Audit Trail
;;; ---------------------------------------------------------------------------

(defparameter *default-hostd-policy-path* "/etc/lilac/policy.sexp")
(defparameter *default-auth-helper-path* "/usr/local/libexec/lilac-auth")
(defparameter *default-pam-service* "lilac-auth")
(defparameter *max-policy-file-bytes* 262144)

(defparameter *default-hostd-policy*
  '((:match (:uid 0) :ops :all :action :allow)
    (:match :any
     :ops (:ping :list-providers :net-links :net-routes :net-dns :net-status
           :os-list :host-status :power-status :power-policy :power-inhibitors :power-watch :audio-status
           :auth-status :auth-verify :auth-revoke
           :session-list :session-profiles :session-get :session-login :session-unlock
           :session-lock :session-logout)
     :action :allow)
    (:match (:group "seat")
     :ops (:power-inhibit :power-release :power-set-backlight :power-set-profile :audio-set-volume :audio-set-mute :audio-set-default
           :world-status :epoch-inventory :epoch-request :epoch-result :epoch-cancel :world-ready :world-fork :world-freeze :world-thaw
           :world-install :world-trial :world-confirm :world-rollback :world-discard
           :pkg-status :pkg-install :pkg-activate :pkg-rollback :pkg-mark-unhealthy :pkg-remove :pkg-fork)
     :action :allow)
    (:match (:group "wheel")
     :ops (:power-inhibit :power-release :power-set-backlight :power-set-profile :audio-set-volume :audio-set-mute :audio-set-default
           :world-status :epoch-inventory :epoch-request :epoch-result :epoch-cancel :world-ready :world-fork :world-freeze :world-thaw
           :world-install :world-trial :world-confirm :world-rollback :world-discard
           :pkg-status :pkg-install :pkg-activate :pkg-rollback :pkg-mark-unhealthy :pkg-remove :pkg-fork)
     :action :allow)
    (:match (:group "wheel")
     :ops (:net-up :net-down :net-dhcp :net-set-dns
           :host-stage :replica-export :replica-import :replica-prepare :slot-activate :slot-confirm :slot-rollback :os-create :os-delete :os-activate :os-confirm :os-rollback :os-prune
           :gen-install
           :power-suspend :power-set-policy :power-event
           :exec-privileged :service-control :system-power)
     :action :auth-required
     :ticket-ttl 300)
    (:match :any :ops :all :action :deny))
  "Default pure-data authorization policy for lilac-hostd.")

;;; ---------------------------------------------------------------------------
;;; Linux SO_PEERCRED (getsockopt) & CLOCK_MONOTONIC (clock_gettime) FFI
;;; ---------------------------------------------------------------------------

(defconstant +linux-sol-socket+ 1)
(defconstant +linux-so-peercred+ 17)
(defconstant +linux-clock-monotonic+ 1)

(sb-alien:define-alien-type %linux-ucred
    (sb-alien:struct %linux-ucred
      (pid sb-alien:int)
      (uid sb-alien:unsigned-int)
      (gid sb-alien:unsigned-int)))

(sb-alien:define-alien-routine ("getsockopt" %c-getsockopt-ucred) sb-alien:int
  (sockfd  sb-alien:int)
  (level   sb-alien:int)
  (optname sb-alien:int)
  (optval  (* %linux-ucred))
  (optlen  (* sb-alien:unsigned-int)))

(sb-alien:define-alien-type %linux-timespec
    (sb-alien:struct %linux-timespec
      (tv-sec  sb-alien:long)
      (tv-nsec sb-alien:long)))

(sb-alien:define-alien-routine ("clock_gettime" %c-clock-gettime) sb-alien:int
  (clk-id sb-alien:int)
  (tp     (* %linux-timespec)))

(defun socket-peer-credentials (sock)
  "Query kernel-verified peer credentials for Unix domain socket SOCK (socket object or fd)
via getsockopt(SOL_SOCKET, SO_PEERCRED). Returns (values pid uid gid)."
  (let ((fd (if (integerp sock)
                sock
                (sb-bsd-sockets:socket-file-descriptor sock))))
    (unless (and (integerp fd) (>= fd 0))
      (error "Invalid socket descriptor ~S for SO_PEERCRED" sock))
    (sb-alien:with-alien ((cred %linux-ucred)
                          (len sb-alien:unsigned-int (sb-alien:alien-size %linux-ucred :bytes)))
      (let ((rc (%c-getsockopt-ucred fd +linux-sol-socket+ +linux-so-peercred+
                                     (sb-alien:addr cred)
                                     (sb-alien:addr len))))
        (unless (and (zerop rc) (= len (sb-alien:alien-size %linux-ucred :bytes)))
          (error "getsockopt(SO_PEERCRED) failed on fd ~D (rc=~D, len=~D)" fd rc len))
        (values (sb-alien:slot cred 'pid)
                (sb-alien:slot cred 'uid)
                (sb-alien:slot cred 'gid))))))

(defun monotonic-seconds ()
  "Return monotonic seconds as a double-float from Linux CLOCK_MONOTONIC,
immune to wall-clock adjustments."
  (sb-alien:with-alien ((ts %linux-timespec))
    (if (zerop (%c-clock-gettime +linux-clock-monotonic+ (sb-alien:addr ts)))
        (+ (float (sb-alien:slot ts 'tv-sec) 1.0d0)
           (* (float (sb-alien:slot ts 'tv-nsec) 1.0d0) 1.0d-9))
        (/ (float (get-internal-real-time) 1.0d0)
           (float internal-time-units-per-second 1.0d0)))))

;;; ---------------------------------------------------------------------------
;;; Pure-Lisp /etc/passwd and /etc/group Resolver (Zero Shell)
;;; ---------------------------------------------------------------------------

(defun %policy-split-char (str delimiter)
  (let ((parts nil)
        (start 0)
        (len (length str)))
    (loop for i from 0 to len do
      (when (or (= i len) (char= (char str i) delimiter))
        (push (subseq str start i) parts)
        (setf start (1+ i))))
    (nreverse parts)))

(defun %policy-parse-nonneg-int (str)
  (when (and (stringp str) (> (length str) 0))
    (handler-case
        (let ((val (parse-integer str :junk-allowed nil)))
          (when (>= val 0) val))
      (error () nil))))

(defun %policy-read-lines (path)
  (when (and (stringp path) (> (length path) 0) (probe-file path))
    (handler-case
        (with-open-file (in (sb-ext:parse-native-namestring path)
                            :direction :input :external-format :utf-8)
          (loop for line = (read-line in nil nil)
                while line
                collect (string-right-trim '(#\Return #\Newline) line)))
      (error () nil))))

(defun resolve-uid-info (uid &key (passwd-path "/etc/passwd") (group-path "/etc/group"))
  "Resolve numeric UID using pure-Lisp parsers over PASSWD-PATH and GROUP-PATH.
Returns (values username primary-gid group-names)."
  (unless (and (integerp uid) (>= uid 0))
    (return-from resolve-uid-info (values nil nil nil)))
  (let ((username nil)
        (primary-gid nil)
        (groups nil))
    ;; Parse /etc/passwd -> name:pw:uid:gid:gecos:home:shell
    (dolist (line (%policy-read-lines passwd-path))
      (when (and (> (length line) 0) (char/= (char line 0) #\#))
        (let ((fields (%policy-split-char line #\:)))
          (when (>= (length fields) 4)
            (let ((entry-uid (%policy-parse-nonneg-int (third fields)))
                  (entry-gid (%policy-parse-nonneg-int (fourth fields))))
              (when (and entry-uid (= entry-uid uid))
                (setf username (first fields)
                      primary-gid entry-gid)
                (return)))))))
    ;; Parse /etc/group -> gname:pw:gid:member1,member2,...
    (when (or username primary-gid)
      (dolist (line (%policy-read-lines group-path))
        (when (and (> (length line) 0) (char/= (char line 0) #\#))
          (let ((fields (%policy-split-char line #\:)))
            (when (>= (length fields) 3)
              (let* ((gname (first fields))
                     (ggid (%policy-parse-nonneg-int (third fields)))
                     (members-raw (or (fourth fields) ""))
                     (members (when (> (length members-raw) 0)
                                (remove "" (%policy-split-char members-raw #\,)
                                        :test #'string=))))
                (when (and (> (length gname) 0)
                           (or (and primary-gid ggid (= ggid primary-gid))
                               (and username (member username members :test #'string=))))
                  (unless (member gname groups :test #'string=)
                    (push gname groups)))))))))
    (values username primary-gid (nreverse groups))))

;;; ---------------------------------------------------------------------------
;;; Strict Pure-Data Policy Loader & Rule Evaluator
;;; ---------------------------------------------------------------------------

(defun %make-strict-policy-readtable ()
  "Construct a readtable that rejects #, ', `, comma, and | reader syntax."
  (let ((rt (copy-readtable nil)))
    (dolist (ch '(#\# #\' #\` #\, #\|))
      (set-macro-character
       ch
       (lambda (stream char)
         (declare (ignore stream))
         (error "Disallowed reader syntax character ~S in hostd policy" char))
       nil
       rt))
    rt))

(defun %valid-policy-match-p (match)
  (cond
    ((eq match :any) t)
    ((and (consp match) (%proper-list-p match) (= (length match) 2))
     (let ((kind (first match))
           (val (second match)))
       (case kind
         ((:uid :gid) (and (integerp val) (>= val 0)))
         ((:user :group) (and (stringp val) (> (length val) 0)))
         (otherwise nil))))
    (t nil)))

(defun %valid-policy-ops-p (ops)
  (or (eq ops :all)
      (and (%proper-list-p ops)
           (every #'keywordp ops))))

(defun %validate-policy-rule (rule)
  (unless (%plist-p rule)
    (error "Policy rule must be a plist with unique keyword keys: ~S" rule))
  (loop for (k nil) on rule by #'cddr do
    (unless (member k '(:match :ops :action :ticket-ttl) :test #'eq)
      (error "Unknown key ~S in policy rule: ~S" k rule)))
  (let ((match (getf rule :match))
        (ops (getf rule :ops))
        (action (getf rule :action))
        (ttl (getf rule :ticket-ttl)))
    (unless (%valid-policy-match-p match)
      (error "Invalid :match clause ~S in policy rule" match))
    (unless (%valid-policy-ops-p ops)
      (error "Invalid :ops clause ~S in policy rule" ops))
    (unless (member action '(:allow :auth-required :deny) :test #'eq)
      (error "Invalid :action ~S in policy rule (expected :allow, :auth-required, or :deny)" action))
    (when (and ttl (not (typep ttl '(integer 1 86400))))
      (error "Invalid :ticket-ttl ~S in policy rule (expected integer 1..86400)" ttl)))
  rule)

(defun %validate-policy-rules (rules)
  (unless (%proper-list-p rules)
    (error "Policy file must contain a proper list of rule plists"))
  (mapcar #'%validate-policy-rule rules))

(defun load-hostd-policy (&key (path *default-hostd-policy-path*) (if-does-not-exist :error))
  "Load and validate a pure-data hostd policy from PATH using *READ-EVAL* NIL
and a strict readtable rejecting #, ', `, comma, and |."
  (check-type path (or string pathname))
  (let ((native (sb-ext:parse-native-namestring (namestring path))))
    (unless (probe-file native)
      (if (eq if-does-not-exist :default)
          (return-from load-hostd-policy (copy-tree *default-hostd-policy*))
          (error "Policy file does not exist: ~A" path)))
    (with-open-file (in native :direction :input :external-format :utf-8)
      (let ((len (file-length in)))
        (when (and len (> len *max-policy-file-bytes*))
          (error "Policy file ~A exceeds maximum size (~D bytes)" path *max-policy-file-bytes*)))
      (let ((rt (%make-strict-policy-readtable)))
        (with-standard-io-syntax
          (let ((*readtable* rt)
                (*read-eval* nil)
                (*package* (find-package :cl-lblm)))
            (let* ((eof '#:eof)
                   (form (read in nil eof)))
              (when (eq form eof)
                (error "Policy file ~A is empty" path))
              (unless (eq (read in nil eof) eof)
                (error "Policy file ~A contains trailing forms" path))
              (%validate-policy-rules form))))))))

(defun %policy-match-peer-p (match peer-info)
  (cond
    ((eq match :any) t)
    ((consp match)
     (case (first match)
       (:uid (eql (getf peer-info :uid) (second match)))
       (:gid (eql (getf peer-info :gid) (second match)))
       (:user (and (stringp (getf peer-info :user))
                   (string= (getf peer-info :user) (second match))))
       (:group (and (member (second match) (getf peer-info :groups) :test #'string=) t))
       (otherwise nil)))
    (t nil)))

(defun %policy-match-op-p (ops op)
  (cond
    ((eq ops :all) t)
    ((consp ops) (and (member op ops :test #'eq) t))
    (t nil)))

(defun evaluate-policy (rules peer-info op)
  "Evaluate ordered policy RULES for PEER-INFO plist and keyword OP.
First matching rule wins; default fallback is :DENY.
Returns (values action matching-rule)."
  (dolist (rule rules)
    (when (and (%policy-match-peer-p (getf rule :match) peer-info)
               (%policy-match-op-p (getf rule :ops) op))
      (return-from evaluate-policy (values (getf rule :action) rule))))
  (values :deny nil))

;;; ---------------------------------------------------------------------------
;;; Monotonic-Clock Auth Ticket Store
;;; ---------------------------------------------------------------------------

(defstruct (auth-ticket-store (:constructor %make-auth-ticket-store))
  (entries (make-hash-table :test #'eql) :type hash-table)
  (clock   #'monotonic-seconds           :type function))

(defun make-auth-ticket-store (&key (clock #'monotonic-seconds))
  "Create a monotonic-clock auth ticket table keyed by UID."
  (check-type clock function)
  (%make-auth-ticket-store :clock clock))

(defun grant-auth-ticket (store uid &key (ttl 300) user)
  "Grant or refresh an auth ticket for UID lasting TTL monotonic seconds."
  (check-type store auth-ticket-store)
  (check-type uid (integer 0 *))
  (check-type ttl (real (0) 86400))
  (let* ((now (funcall (auth-ticket-store-clock store)))
         (expires (+ (float now 1.0d0) (float ttl 1.0d0)))
         (entry (list :uid uid
                      :user user
                      :ttl ttl
                      :granted-at now
                      :expires-at expires)))
    (setf (gethash uid (auth-ticket-store-entries store)) entry)
    entry))

(defun auth-ticket-valid-p (store uid)
  "Return T iff UID holds an unexpired auth ticket in STORE."
  (check-type store auth-ticket-store)
  (when (and (integerp uid) (>= uid 0))
    (let ((entry (gethash uid (auth-ticket-store-entries store))))
      (when entry
        (let ((now (funcall (auth-ticket-store-clock store))))
          (if (< now (getf entry :expires-at))
              t
              (progn
                (remhash uid (auth-ticket-store-entries store))
                nil)))))))

(defun auth-ticket-remaining (store uid)
  "Return integer seconds remaining on UID's active auth ticket, or 0 if inactive/expired."
  (check-type store auth-ticket-store)
  (if (and (integerp uid) (>= uid 0))
      (let ((entry (gethash uid (auth-ticket-store-entries store))))
        (if entry
            (let* ((now (funcall (auth-ticket-store-clock store)))
                   (diff (- (getf entry :expires-at) now)))
              (if (> diff 0.0d0)
                  (max 1 (ceiling diff))
                  (progn
                    (remhash uid (auth-ticket-store-entries store))
                    0)))
            0))
      0))

(defun revoke-auth-ticket (store uid)
  "Revoke UID's auth ticket from STORE. Returns T if a ticket existed, NIL otherwise."
  (check-type store auth-ticket-store)
  (when (and (integerp uid) (>= uid 0))
    (remhash uid (auth-ticket-store-entries store))))

(defun prune-expired-tickets (store)
  "Remove all expired tickets from STORE and return the count pruned."
  (check-type store auth-ticket-store)
  (let ((now (funcall (auth-ticket-store-clock store)))
        (expired nil)
        (entries (auth-ticket-store-entries store)))
    (maphash (lambda (uid entry)
               (when (>= now (getf entry :expires-at))
                 (push uid expired)))
             entries)
    (dolist (uid expired)
      (remhash uid entries))
    (length expired)))

;;; ---------------------------------------------------------------------------
;;; Direct PAM Helper Invocation (No Shell, Stdin NUL-Delimited)
;;; ---------------------------------------------------------------------------

(defun %valid-auth-username-p (username)
  (and (stringp username)
       (<= 1 (length username) 128)
       (char/= (char username 0) #\-)
       (every (lambda (ch)
                (or (alpha-char-p ch) (digit-char-p ch)
                    (find ch "._-@")))
              username)))

(defun %valid-pam-service-p (service)
  (and (stringp service)
       (<= 1 (length service) 128)
       (string/= service ".")
       (string/= service "..")
       (every (lambda (ch)
                (or (alpha-char-p ch) (digit-char-p ch)
                    (find ch "._-")))
              service)))

(defun %write-all-fd (fd octets)
  (let ((total (length octets))
        (written 0))
    (sb-sys:with-pinned-objects (octets)
      (let ((base-sap (sb-sys:vector-sap octets)))
        (loop while (< written total) do
          (let ((n (handler-case
                       (sb-posix:write fd (sb-sys:sap+ base-sap written) (- total written))
                     (sb-posix:syscall-error (c)
                       (if (= (sb-posix:syscall-errno c) sb-posix:eintr)
                           0
                           (error c))))))
            (incf written n)))))))

(defun verify-user-password (username password
                             &key (auth-helper *default-auth-helper-path*)
                                  (pam-service *default-pam-service*))
  "Verify USERNAME and PASSWORD by invoking AUTH-HELPER directly (no shell),
writing username\\0password\\0 to stdin, and returning T iff exit code is 0."
  (unless (and (%valid-auth-username-p username)
               (stringp password)
               (not (find #\Nul password))
               (stringp auth-helper)
               (> (length auth-helper) 0)
               (probe-file auth-helper)
               (%valid-pam-service-p pam-service))
    (return-from verify-user-password nil))
  (let* ((user-oct (sb-ext:string-to-octets username :external-format :utf-8))
         (pass-oct (sb-ext:string-to-octets password :external-format :utf-8))
         (total (+ (length user-oct) 1 (length pass-oct) 1)))
    (when (> total 4096)
      (fill pass-oct 0)
      (return-from verify-user-password nil))
    (let ((payload (make-array total :element-type '(unsigned-byte 8) :initial-element 0)))
      (replace payload user-oct :start1 0)
      (replace payload pass-oct :start1 (1+ (length user-oct)))
      (fill pass-oct 0)
      (let ((proc nil))
        (unwind-protect
             (handler-case
                 (progn
                   (setf proc (sb-ext:run-program auth-helper
                                                  (list "--service" pam-service)
                                                  :input :stream
                                                  :output nil
                                                  :error nil
                                                  :search nil
                                                  :wait nil))
                   (let ((in-stream (sb-ext:process-input proc)))
                     (when in-stream
                       (unwind-protect
                            (%write-all-fd (sb-sys:fd-stream-fd in-stream) payload)
                         (ignore-errors (close in-stream)))))
                   (sb-ext:process-wait proc)
                   (and (eq (sb-ext:process-status proc) :exited)
                        (eql (sb-ext:process-exit-code proc) 0)))
               (error () nil))
          (fill payload 0)
          (when proc
            (ignore-errors (sb-ext:process-close proc))))))))

;;; ---------------------------------------------------------------------------
;;; Best-Effort Non-Blocking Audit Logging to lilac-logd
;;; ---------------------------------------------------------------------------

(defun audit-policy-event (decision peer-info op
                           &key details (logd-socket-path *default-logd-socket-path*))
  "Send a best-effort non-blocking structured audit record to lilac-logd
(:SUBSYSTEM :AUTH). Never blocks or signals if lilac-logd is absent."
  (when (and (stringp logd-socket-path)
             (> (length logd-socket-path) 0)
             (probe-file logd-socket-path))
    (ignore-errors
      (let* ((level (if (member decision '(:deny :auth-failed) :test #'eq) :warn :info))
             (uid (getf peer-info :uid))
             (gid (getf peer-info :gid))
             (pid (getf peer-info :pid))
             (user (getf peer-info :user))
             (groups (getf peer-info :groups))
             (msg (%strip-wire-newlines
                   (format nil "policy ~(~A~) op=~(~A~) uid=~A user=~A pid=~A"
                           decision op (or uid "?") (or user "?") (or pid "?"))))
             (data (%sanitize-log-value
                    (append (list :decision decision
                                  :op op
                                  :uid uid
                                  :gid gid
                                  :pid pid
                                  :user user
                                  :groups groups)
                            (when details (list :details details)))))
             (req (list :id 1
                        :op :append
                        :args (list :source :hostd
                                    :level level
                                    :subsystem :auth
                                    :message msg
                                    :data data)))
             (text (let ((*print-pretty* nil)
                         (*print-circle* nil)
                         (*print-readably* nil)
                         (*package* (find-package :keyword)))
                     (format nil "~S~%" req)))
             (octets (sb-ext:string-to-octets text :external-format :utf-8))
             (sock (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
        (unwind-protect
             (progn
               (setf (sb-bsd-sockets:non-blocking-mode sock) t)
               (sb-bsd-sockets:socket-connect sock logd-socket-path)
               (let ((sent (sb-bsd-sockets:socket-send sock octets (length octets) :nosignal t)))
                 (and (integerp sent) (> sent 0))))
          (ignore-errors (sb-bsd-sockets:socket-close sock)))))))
