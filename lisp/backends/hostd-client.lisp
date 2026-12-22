(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Decoupled lilac-hostd Client Backend (os-protocol adapter)
;;;
;;; Speaks lilac-hostd's newline-delimited s-expression protocol over Unix
;;; domain sockets (/run/lilac/hostd.sock) with *READ-EVAL* strictly NIL,
;;; reader-macro rejection (including cyclic #1=), bounded frames, and
;;; explicit deadlines.
;;; ---------------------------------------------------------------------------

(defvar *default-hostd-socket-path* "/run/lilac/hostd.sock")
(defparameter *default-hostd-max-response-bytes* 1048576)
(defparameter *max-hostd-request-bytes* 65536)

(defclass hostd-backend (os-backend)
  ((socket-path        :initarg :socket-path        :reader hostd-socket-path
                       :initform *default-hostd-socket-path*)
   (timeout-seconds    :initarg :timeout-seconds    :reader hostd-timeout-seconds
                       :initform 15.0)
   (max-response-bytes :initarg :max-response-bytes :reader hostd-max-response-bytes
                       :initform *default-hostd-max-response-bytes*)
   (next-id            :accessor %hostd-next-id :initform 1))
  (:default-initargs :name :lilac-hostd)
  (:documentation "OS backend adapter communicating with lilac-hostd over a Unix socket."))

(defmethod initialize-instance :after ((backend hostd-backend) &key)
  (with-slots (socket-path timeout-seconds max-response-bytes) backend
    (check-type socket-path (or string pathname))
    (setf socket-path (namestring socket-path))
    (check-type timeout-seconds (real (0)))
    (check-type max-response-bytes (integer 256 *))))

(defun make-hostd-backend (&key (socket-path *default-hostd-socket-path*)
                             (timeout-seconds 15.0)
                             (max-response-bytes *default-hostd-max-response-bytes*))
  "Connect on demand to lilac-hostd at SOCKET-PATH (default /run/lilac/hostd.sock)."
  (make-instance 'hostd-backend
                 :socket-path socket-path
                 :timeout-seconds timeout-seconds
                 :max-response-bytes max-response-bytes))

(defmethod backend-capabilities ((backend hostd-backend))
  '(:host-providers :network-links :network-routes :network-dns
    :network-control :network-dhcp :os-snapshots :power :audio
    :auth :exec-privileged :sessions))

;;; ---------------------------------------------------------------------------
;;; Transport, framing, and strict safe s-expression decoding
;;; ---------------------------------------------------------------------------

(defun %hostd-deadline (seconds)
  (+ (get-internal-real-time)
     (ceiling (* seconds internal-time-units-per-second))))

(defun %hostd-wait-ready (socket direction deadline)
  (let ((remaining (- deadline (get-internal-real-time))))
    (and (plusp remaining)
         (sb-sys:wait-until-fd-usable
          (sb-bsd-sockets:socket-file-descriptor socket)
          direction
          (/ remaining internal-time-units-per-second)
          nil))))

(defun %hostd-check-wire-syntax (backend op text)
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
           (error 'os-protocol-error :backend backend :operation op
                                     :message "Excessive nesting in lilac-hostd reply")))
        ((char= ch #\))
         (setf token-length 0)
         (when (< (decf depth) 0)
           (error 'os-protocol-error :backend backend :operation op
                                     :message "Unbalanced closing parenthesis in lilac-hostd reply")))
        ((member ch '(#\Space #\Tab #\Return #\Page))
         (setf token-length 0))
        ((or (find ch "#';,`|\\")
             (and (char= ch #\:) (plusp token-length))
             (> (incf token-length) 1024))
         (error 'os-protocol-error :backend backend :operation op
                                   :message "Unsafe or invalid data token in lilac-hostd reply"))))
    (when (or quote escaped (not (zerop depth)))
      (error 'os-protocol-error :backend backend :operation op
                                :message "Unterminated string or list in lilac-hostd reply"))))

(defun %hostd-send-all (backend op sock octets deadline)
  (let ((total (length octets))
        (sent 0))
    (loop while (< sent total) do
      (unless (%hostd-wait-ready sock :output deadline)
        (error 'os-connection-error :backend backend :operation op
                                    :type :timeout
                                    :message "Timed out sending request to lilac-hostd"))
      (let* ((slice (if (zerop sent) octets (subseq octets sent)))
             (n (handler-case
                    (sb-bsd-sockets:socket-send sock slice (length slice) :nosignal t)
                  ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
                    (error 'os-connection-error :backend backend :operation op
                                                :message (princ-to-string c))))))
        (cond
          ((null n) nil)
          ((> n 0) (incf sent n))
          (t (error 'os-connection-error :backend backend :operation op
                                         :message "Socket closed during write to lilac-hostd")))))))

(defun %hostd-line-buffer ()
  (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))

(defun %hostd-read-line (backend op sock deadline max-bytes &optional pending)
  (let ((buf (or pending (%hostd-line-buffer)))
        (chunk (make-array 4096 :element-type '(unsigned-byte 8)))
        (prev-len 0))
    (loop
      (let ((nl (position 10 buf :start prev-len)))
        (when (> (if nl (1+ nl) (length buf)) max-bytes)
          (error 'os-protocol-error :backend backend :operation op
                                    :message "lilac-hostd reply exceeded max-response-bytes"))
        (when nl
          ;; A watch can receive multiple frames in one socket read.
          (return (prog1 (subseq buf 0 nl)
                    (when pending
                      (replace buf buf :start2 (1+ nl))
                      (decf (fill-pointer buf) (1+ nl)))))))
      (setf prev-len (fill-pointer buf))
      (unless (%hostd-wait-ready sock :input deadline)
        (error 'os-connection-error :backend backend :operation op
                                    :type :timeout
                                    :message "Timed out awaiting reply from lilac-hostd"))
      (multiple-value-bind (_data len)
          (handler-case
              (sb-bsd-sockets:socket-receive sock chunk (length chunk))
            ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
              (error 'os-connection-error :backend backend :operation op
                                          :message (princ-to-string c))))
        (declare (ignore _data))
        (cond
          ((null len) nil)
          ((zerop len)
           (error 'os-connection-error :backend backend :operation op
                                       :message "lilac-hostd closed socket before newline"))
          (t
           (dotimes (i len)
             (vector-push-extend (aref chunk i) buf))))))))

(defun %hostd-present-p (plist key)
  (loop for (field) on plist by #'cddr thereis (eq field key)))

(defun %hostd-keyword-list-p (value)
  (and (%proper-list-p value) (every #'keywordp value)))

(defun %hostd-validate-fields (backend op data &rest fields)
  (unless (%plist-p data)
    (error 'os-protocol-error :backend backend :operation op
                              :message "Expected property list with unique keyword keys"))
  (loop for (key type) on fields by #'cddr
        unless (typep (getf data key) type)
          do (error 'os-protocol-error :backend backend :operation op
                                       :message (format nil "Invalid or missing field ~S" key)))
  data)

(defun %hostd-parse-reply (backend op expected-id octets)
  (let ((form (handler-case
                  (with-standard-io-syntax
                    (let* ((*read-eval* nil)
                           (*package* (find-package :cl-lblm))
                           (str (sb-ext:octets-to-string octets :external-format :utf-8)))
                      (%hostd-check-wire-syntax backend op str)
                      (multiple-value-bind (val pos) (read-from-string str)
                        (let ((tail (string-trim '(#\Space #\Tab #\Return #\Page)
                                                 (subseq str pos))))
                          (when (> (length tail) 0)
                            (error 'os-protocol-error :backend backend :operation op
                                                      :message "Trailing data after lilac-hostd reply")))
                        val)))
                (os-protocol-error (c) (error c))
                (error (c)
                  (error 'os-protocol-error :backend backend :operation op
                                            :message (format nil "Malformed lilac-hostd reply: ~A" c))))))
    (%hostd-validate-fields backend op form :id (list 'eql expected-id) :ok 'boolean)
    (let ((ok (getf form :ok)))
      (unless (and (%hostd-present-p form :ok)
                   (%hostd-present-p form (if ok :result :error))
                   (not (%hostd-present-p form (if ok :error :result))))
        (error 'os-protocol-error :backend backend :operation op
                                  :message "Invalid lilac-hostd reply envelope"))
      (if ok
          (getf form :result)
          (let ((err (%hostd-validate-fields backend op (getf form :error)
                                             :type 'keyword :message 'string)))
            (error 'os-remote-error
                   :backend backend
                   :operation op
                   :type (getf err :type)
                   :message (getf err :message)
                   :restarts nil))))))

(defun %hostd-rpc (backend op &optional args stream-fn)
  (let* ((id (%hostd-next-id backend))
         (deadline (%hostd-deadline (hostd-timeout-seconds backend)))
         (req (list :id id :op op :args args))
         (text (with-standard-io-syntax
                 (let ((*print-pretty* nil)
                       (*print-circle* nil)
                       (*print-gensym* nil)
                       (*print-readably* nil)
                       (*package* (find-package :cl-lblm)))
                   (format nil "~S" req))))
         (octets (sb-ext:string-to-octets (concatenate 'string text (string #\Newline))
                                          :external-format :utf-8))
         (sock (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
    (incf (%hostd-next-id backend))
    (when (or (find #\Newline text) (find #\Return text)
              (> (length octets) *max-hostd-request-bytes*))
      (error 'os-protocol-error :backend backend :operation op
                                :message "Request must fit in one 65536-byte line"))
    (unwind-protect
         (progn
           (handler-case
               (progn
                 (setf (sb-bsd-sockets:non-blocking-mode sock) t)
                 (sb-bsd-sockets:socket-connect sock (hostd-socket-path backend)))
             ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
               (error 'os-connection-error :backend backend :operation op
                                           :message (princ-to-string c))))
           (%hostd-send-all backend op sock octets deadline)
           (let* ((pending (when stream-fn (%hostd-line-buffer)))
                  (line (%hostd-read-line backend op sock deadline
                                          (hostd-max-response-bytes backend) pending))
                  (result (%hostd-parse-reply backend op id line)))
             (if stream-fn (funcall stream-fn sock pending result) result)))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

;;; ---------------------------------------------------------------------------
;;; Domain Hydration
;;; ---------------------------------------------------------------------------

(defun %hydrate-host-provider-info (backend op plist)
  (%hostd-validate-fields backend op plist
                          :name 'keyword
                          :domain 'keyword
                          :capabilities '(satisfies %hostd-keyword-list-p)
                          :healthy-p 'boolean)
  (make-instance 'os-host-provider-info
                 :name (getf plist :name)
                 :domain (getf plist :domain)
                 :capabilities (getf plist :capabilities)
                 :healthy-p (getf plist :healthy-p)
                 :details (getf plist :details)))

(defun %hydrate-network-link (backend op plist)
  (%hostd-validate-fields backend op plist
                          :name 'string
                          :operstate 'keyword
                          :mac '(or null string)
                          :mtu '(or null (integer 0 *))
                          :ipv4-addresses '(satisfies %string-list-p)
                          :ipv6-addresses '(satisfies %string-list-p)
                          :flags '(satisfies %hostd-keyword-list-p))
  (make-instance 'os-network-link
                 :name (getf plist :name)
                 :operstate (getf plist :operstate)
                 :mac (getf plist :mac)
                 :mtu (getf plist :mtu)
                 :ipv4-addresses (getf plist :ipv4-addresses)
                 :ipv6-addresses (getf plist :ipv6-addresses)
                 :flags (getf plist :flags)))

(defun %hydrate-network-route (backend op plist)
  (%hostd-validate-fields backend op plist
                          :destination 'string
                          :gateway '(or null string)
                          :device '(or null string)
                          :protocol '(or null string)
                          :metric '(or null (integer 0 *))
                          :scope '(or null string))
  (make-instance 'os-network-route
                 :destination (getf plist :destination)
                 :gateway (getf plist :gateway)
                 :device (getf plist :device)
                 :protocol (getf plist :protocol)
                 :metric (getf plist :metric)
                 :scope (getf plist :scope)))

(defun %hydrate-dns-config (backend op plist)
  (%hostd-validate-fields backend op plist
                          :nameservers '(satisfies %string-list-p)
                          :search-domains '(satisfies %string-list-p)
                          :source '(or null string keyword))
  (make-instance 'os-dns-config
                 :nameservers (getf plist :nameservers)
                 :search-domains (getf plist :search-domains)
                 :source (getf plist :source)))

(defun %hydrate-os-snapshot (backend op plist)
  (%hostd-validate-fields backend op plist
                          :id 'string
                          :subvol 'string
                          :status '(member :trial :unhealthy :known-good :available)
                          :active-p 'boolean
                          :known-good-p 'boolean
                          :trial-p 'boolean
                          :unhealthy-p 'boolean
                          :pinned-p 'boolean
                          :description '(or null string)
                          :created-at '(or null (integer 0 *))
                          :metadata '(satisfies %plist-p))
  (let* ((id (getf plist :id))
         (subvol (getf plist :subvol))
         (status (getf plist :status))
         (known-good-p (getf plist :known-good-p))
         (trial-p (getf plist :trial-p))
         (unhealthy-p (getf plist :unhealthy-p))
         (expected-status (cond
                            (trial-p :trial)
                            (unhealthy-p :unhealthy)
                            (known-good-p :known-good)
                            (t :available))))
    (unless (%valid-snapshot-id-p id)
      (error 'os-protocol-error :backend backend :operation op
                                :message (format nil "Unsafe OS snapshot id ~S" id)))
    (unless (%valid-snapshot-subvol-p subvol)
      (error 'os-protocol-error :backend backend :operation op
                                :message (format nil "Unsafe OS snapshot subvol ~S" subvol)))
    (unless (eq status expected-status)
      (error 'os-protocol-error :backend backend :operation op
                                :message (format nil "Snapshot ~A status ~S contradicts flags" id status)))
    (make-instance 'os-snapshot
                   :id id
                   :subvol subvol
                   :status status
                   :active-p (getf plist :active-p)
                   :known-good-p known-good-p
                   :trial-p trial-p
                   :unhealthy-p unhealthy-p
                   :pinned-p (getf plist :pinned-p)
                   :description (or (getf plist :description) "")
                   :created-at (getf plist :created-at)
                   :metadata (getf plist :metadata))))

(defun %validate-battery-plist (backend op plist)
  (%hostd-validate-fields backend op plist
                          :name 'string
                          :status 'keyword
                          :capacity '(or null integer)
                          :voltage-uv '(or null integer)
                          :power-uw '(or null integer)
                          :energy-now-uwh '(or null integer)
                          :energy-full-uwh '(or null integer)))

(defun %validate-backlight-plist (backend op plist)
  (%hostd-validate-fields backend op plist
                          :name 'string
                          :brightness '(integer 0 *)
                          :max-brightness '(integer 1 *)
                          :percent '(integer 0 100)))

(defun %hydrate-power-status (backend op plist)
  (%hostd-validate-fields backend op plist
                          :ac-online-p '(member t nil :unknown)
                          :batteries '(satisfies %proper-list-p)
                          :sleep-states '(satisfies %hostd-keyword-list-p)
                          :sleep-mode '(or null keyword)
                          :sleep-capabilities '(satisfies %plist-p)
                          :last-wake '(or null (integer 0 *))
                          :backlights '(satisfies %proper-list-p)
                          :cpu-governor '(or null string)
                          :profile 'keyword)
  (when (getf plist :sleep-capabilities)
    (%hostd-validate-fields backend op (getf plist :sleep-capabilities)
                            :backend 'keyword :states '(satisfies %hostd-keyword-list-p)
                            :targets '(satisfies %hostd-keyword-list-p)
                            :mem-modes '(satisfies %hostd-keyword-list-p) :mem-mode '(or null keyword)
                            :disk-modes '(satisfies %hostd-keyword-list-p) :disk-mode '(or null keyword)
                            :resume-device '(or null string)
                            :resume-offset '(or null integer) :resume-storage '(or null keyword)))
  (let ((batteries (mapcar (lambda (b) (%validate-battery-plist backend op b))
                           (getf plist :batteries)))
        (backlights (mapcar (lambda (bl) (%validate-backlight-plist backend op bl))
                            (getf plist :backlights))))
    (make-instance 'os-power-status
                   :ac-online-p (getf plist :ac-online-p)
                   :batteries batteries
                   :sleep-states (getf plist :sleep-states)
                   :sleep-mode (getf plist :sleep-mode)
                   :sleep-capabilities (getf plist :sleep-capabilities)
                   :last-wake (getf plist :last-wake)
                   :backlights backlights
                   :cpu-governor (getf plist :cpu-governor)
                   :profile (getf plist :profile))))

(defun %validate-alsa-card-plist (backend op plist)
  (%hostd-validate-fields backend op plist
                          :index '(integer 0 *)
                          :id 'string
                          :name 'string
                          :description '(or null string)))

(defun %hydrate-audio-node (backend op plist)
  (%hostd-validate-fields backend op plist
                          :id '(integer 1 *)
                          :name 'string
                          :kind '(member :sink :source)
                          :volume '(or null real)
                          :muted-p 'boolean
                          :default-p 'boolean
                          :state 'keyword
                          :metadata '(satisfies %plist-p))
  (make-instance 'os-audio-node
                 :id (getf plist :id)
                 :name (getf plist :name)
                 :kind (getf plist :kind)
                 :volume (getf plist :volume)
                 :muted-p (getf plist :muted-p)
                 :default-p (getf plist :default-p)
                 :state (getf plist :state)
                 :metadata (getf plist :metadata)))

(defun %hydrate-audio-status (backend op plist)
  (%hostd-validate-fields backend op plist
                          :backend-kind '(member :pipewire :alsa-readonly :none)
                          :sinks '(satisfies %proper-list-p)
                          :sources '(satisfies %proper-list-p)
                          :cards '(satisfies %proper-list-p)
                          :default-sink '(or null (integer 1 *))
                          :default-source '(or null (integer 1 *)))
  (let ((sinks (mapcar (lambda (n) (%hydrate-audio-node backend op n))
                       (getf plist :sinks)))
        (sources (mapcar (lambda (n) (%hydrate-audio-node backend op n))
                         (getf plist :sources)))
        (cards (mapcar (lambda (c) (%validate-alsa-card-plist backend op c))
                       (getf plist :cards))))
    (make-instance 'os-audio-status
                   :backend-kind (getf plist :backend-kind)
                   :sinks sinks
                   :sources sources
                   :cards cards
                   :default-sink (getf plist :default-sink)
                   :default-source (getf plist :default-source))))

(defun %hydrate-os-session (backend op plist)
  (%hostd-validate-fields backend op plist
                          :id 'string
                          :user 'string
                          :uid '(integer 0 *)
                          :gid '(integer 0 *)
                          :seat 'string
                          :vt '(or null (integer 1 63))
                          :state '(member :opening :active :locked :closing :closed)
                          :runtime-dir 'string
                          :user-supervisor-pid '(or null (integer 1 *))
                          :compositor-pid '(or null (integer 1 *))
                          :started-at '(integer 0 *)
                          :metadata '(satisfies %plist-p))
  (let ((id (getf plist :id))
        (user (getf plist :user)))
    (unless (and (> (length id) 0) (> (length user) 0))
      (error 'os-protocol-error :backend backend :operation op
                                :message "Session :id and :user must be non-empty strings"))
    (make-instance 'os-session
                   :id id
                   :user user
                   :uid (getf plist :uid)
                   :gid (getf plist :gid)
                   :seat (getf plist :seat)
                   :vt (getf plist :vt)
                   :state (getf plist :state)
                   :runtime-dir (getf plist :runtime-dir)
                   :user-supervisor-pid (getf plist :user-supervisor-pid)
                   :compositor-pid (getf plist :compositor-pid)
                   :started-at (getf plist :started-at)
                   :metadata (getf plist :metadata))))

(defun %hostd-resolve-client-runtime-dir (backend op runtime-dir)
  (when runtime-dir
    (unless (%valid-runtime-dir-p runtime-dir)
      (error 'os-backend-error :backend backend :operation op
                               :type :invalid-args
                               :message (format nil "Invalid runtime-dir ~S" runtime-dir)))
    (return-from %hostd-resolve-client-runtime-dir runtime-dir))
  (let ((env (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
    (when (and env (> (length env) 0) (%valid-runtime-dir-p env))
      env)))

;;; ---------------------------------------------------------------------------
;;; OS Backend Protocol Methods
;;; ---------------------------------------------------------------------------

(defmethod ping-os-backend ((backend hostd-backend))
  (let ((res (%hostd-rpc backend :ping nil)))
    (%hostd-validate-fields backend :ping res
                            :pong '(eql t)
                            :protocol-version 'integer
                            :pid '(integer 1 *)
                            :uptime-seconds '(integer 0 *)
                            :providers '(satisfies %hostd-keyword-list-p))
    res))

(defmethod list-os-host-providers ((backend hostd-backend))
  (let ((rows (%hostd-rpc backend :list-providers nil)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :list-providers
                                :message "Expected list of providers from lilac-hostd"))
    (mapcar (lambda (row) (%hydrate-host-provider-info backend :list-providers row)) rows)))

(defmethod list-os-network-links ((backend hostd-backend))
  (let ((rows (%hostd-rpc backend :net-links nil)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :net-links
                                :message "Expected list of network links from lilac-hostd"))
    (mapcar (lambda (row) (%hydrate-network-link backend :net-links row)) rows)))

(defmethod list-os-network-routes ((backend hostd-backend))
  (let ((rows (%hostd-rpc backend :net-routes nil)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :net-routes
                                :message "Expected list of network routes from lilac-hostd"))
    (mapcar (lambda (row) (%hydrate-network-route backend :net-routes row)) rows)))

(defmethod os-network-dns ((backend hostd-backend))
  (%hydrate-dns-config backend :net-dns (%hostd-rpc backend :net-dns nil)))

(defmethod configure-os-network-link ((backend hostd-backend) name &key state)
  (unless (stringp name)
    (error 'os-backend-error :backend backend :operation :configure-network-link
                             :type :invalid-args
                             :message "Interface NAME must be a string"))
  (let ((op (case state
              (:up :net-up)
              (:down :net-down)
              (otherwise
               (error 'os-backend-error :backend backend :operation :configure-network-link
                                        :type :invalid-args
                                        :message "Link STATE must be :UP or :DOWN")))))
    (%hydrate-network-link backend op (%hostd-rpc backend op (list :name name)))))

(defmethod request-os-network-dhcp ((backend hostd-backend) name)
  (unless (stringp name)
    (error 'os-backend-error :backend backend :operation :net-dhcp
                             :type :invalid-args
                             :message "Interface NAME must be a string"))
  (let ((res (%hostd-rpc backend :net-dhcp (list :name name))))
    (%hostd-validate-fields backend :net-dhcp res
                            :interface 'string
                            :ok 'boolean
                            :ipv4-addresses '(satisfies %string-list-p)
                            :nameservers '(satisfies %string-list-p))
    res))

(defmethod set-os-dns ((backend hostd-backend) nameservers &key search-domains)
  (unless (%string-list-p nameservers)
    (error 'os-backend-error :backend backend :operation :net-set-dns
                             :type :invalid-args
                             :message "NAMESERVERS must be a list of IP address strings"))
  (unless (%string-list-p search-domains)
    (error 'os-backend-error :backend backend :operation :net-set-dns
                             :type :invalid-args
                             :message "SEARCH-DOMAINS must be a list of strings"))
  (%hydrate-dns-config backend :net-set-dns
                       (%hostd-rpc backend :net-set-dns
                                   (list :nameservers nameservers
                                         :search-domains search-domains))))

(defmethod list-os-snapshots ((backend hostd-backend))
  (let ((rows (%hostd-rpc backend :os-list nil)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :os-list
                                :message "Expected list of OS snapshots from lilac-hostd"))
    (mapcar (lambda (row) (%hydrate-os-snapshot backend :os-list row)) rows)))

(defmethod create-os-snapshot ((backend hostd-backend) id &key description source-subvol pinned)
  (unless (%valid-snapshot-id-p id)
    (error 'os-backend-error :backend backend :operation :os-create
                             :type :invalid-args
                             :message (format nil "Invalid OS snapshot id ~S" id)))
  (unless (typep description '(or null string))
    (error 'os-backend-error :backend backend :operation :os-create
                             :type :invalid-args
                             :message "Snapshot DESCRIPTION must be a string or NIL"))
  (when (and source-subvol (not (%valid-snapshot-subvol-p source-subvol)))
    (error 'os-backend-error :backend backend :operation :os-create
                             :type :invalid-args
                             :message (format nil "Invalid OS snapshot source-subvol ~S" source-subvol)))
  (let ((snap (%hydrate-os-snapshot
               backend :os-create
               (%hostd-rpc backend :os-create
                           (list :id id
                                 :description description
                                 :source-subvol source-subvol
                                 :pinned (and pinned t))))))
    (unless (string= (os-snapshot-id snap) id)
      (error 'os-protocol-error :backend backend :operation :os-create
                                :message (format nil "Created snapshot id ~S does not match requested ~S"
                                                 (os-snapshot-id snap) id)))
    snap))

(defmethod delete-os-snapshot ((backend hostd-backend) id)
  (unless (%valid-snapshot-id-p id)
    (error 'os-backend-error :backend backend :operation :os-delete
                             :type :invalid-args
                             :message (format nil "Invalid OS snapshot id ~S" id)))
  (let ((res (%hostd-rpc backend :os-delete (list :id id))))
    (%hostd-validate-fields backend :os-delete res
                            :deleted '(eql t)
                            :id 'string)
    (unless (string= (getf res :id) id)
      (error 'os-protocol-error :backend backend :operation :os-delete
                                :message (format nil "Deleted snapshot id ~S does not match requested ~S"
                                                 (getf res :id) id)))
    res))

(defmethod install-os-generation-bundle ((backend hostd-backend) slot bundle-path
                                         &key id activate-p (trial-p t) proof)
  (unless (and (stringp bundle-path) (plusp (length bundle-path)))
    (error 'os-backend-error :backend backend :operation :gen-install
                             :type :invalid-args
                             :message "Bundle path must be a non-empty string"))
  (let ((res (%hostd-rpc backend :gen-install
                         (list :slot slot
                               :bundle-path (sb-ext:native-namestring
                                             (merge-pathnames (sb-ext:parse-native-namestring bundle-path)))
                               :proof proof
                               :id id
                               :activate-p (and activate-p t)
                               :trial-p (and trial-p t)))))
    (%hostd-validate-fields backend :gen-install res
                            :slot 'keyword
                            :id 'string)
    (make-instance 'os-generation
                   :slot (getf res :slot)
                   :id (getf res :id)
                   :command (getf res :command)
                   :description (or (getf res :description) "")
                   :status (or (getf res :status) :available)
                   :active-p (and (getf res :active-p) t)
                   :known-good-p (and (getf res :known-good-p) t)
                   :trial-p (and (getf res :trial-p) t)
                   :unhealthy-p (and (getf res :unhealthy-p) t)
                   :created-at (getf res :created-at)
                   :metadata (getf res :metadata))))

(defmethod activate-os-snapshot ((backend hostd-backend) id &key (trial t) (max-trial-boots 2))
  (unless (%valid-snapshot-id-p id)
    (error 'os-backend-error :backend backend :operation :os-activate
                             :type :invalid-args
                             :message (format nil "Invalid OS snapshot id ~S" id)))
  (unless (typep trial 'boolean)
    (error 'os-backend-error :backend backend :operation :os-activate
                             :type :invalid-args
                             :message "TRIAL must be a boolean"))
  (unless (or (null max-trial-boots) (typep max-trial-boots '(integer 1 *)))
    (error 'os-backend-error :backend backend :operation :os-activate
                             :type :invalid-args
                             :message "MAX-TRIAL-BOOTS must be a positive integer"))
  (let ((snap (%hydrate-os-snapshot
               backend :os-activate
               (%hostd-rpc backend :os-activate
                           (list :id id
                                 :trial (and trial t)
                                 :max-trial-boots (or max-trial-boots 2))))))
    (unless (and (string= (os-snapshot-id snap) id)
                 (os-snapshot-active-p snap))
      (error 'os-protocol-error :backend backend :operation :os-activate
                                :message (format nil "Activation reply did not activate ~A" id)))
    snap))

(defmethod confirm-os-snapshot-healthy ((backend hostd-backend))
  (let ((snap (%hydrate-os-snapshot backend :os-confirm (%hostd-rpc backend :os-confirm nil))))
    (unless (and (os-snapshot-known-good-p snap)
                 (not (os-snapshot-trial-p snap)))
      (error 'os-protocol-error :backend backend :operation :os-confirm
                                :message "Confirmation reply did not promote snapshot to known-good"))
    snap))

(defmethod rollback-os-snapshot ((backend hostd-backend) &key id)
  (when (and id (not (%valid-snapshot-id-p id)))
    (error 'os-backend-error :backend backend :operation :os-rollback
                             :type :invalid-args
                             :message (format nil "Invalid OS snapshot id ~S" id)))
  (let ((res (%hostd-rpc backend :os-rollback (list :id id))))
    (%hostd-validate-fields backend :os-rollback res
                            :slot '(eql :os)
                            :from '(or null string)
                            :to 'string
                            :rolled-back '(eql t))
    (unless (%valid-snapshot-id-p (getf res :to))
      (error 'os-protocol-error :backend backend :operation :os-rollback
                                :message (format nil "Unsafe rollback target id ~S" (getf res :to))))
    (when (and id (string/= (getf res :to) id))
      (error 'os-protocol-error :backend backend :operation :os-rollback
                                :message (format nil "Rollback target ~S does not match requested ~S"
                                                 (getf res :to) id)))
    res))

(defmethod prune-os-snapshots ((backend hostd-backend) &key (keep 5))
  (unless (typep keep '(integer 0 *))
    (error 'os-backend-error :backend backend :operation :os-prune
                             :type :invalid-args
                             :message "KEEP must be a non-negative integer"))
  (let ((res (%hostd-rpc backend :os-prune (list :keep keep))))
    (unless (and (%string-list-p res)
                 (every #'%valid-snapshot-id-p res))
      (error 'os-protocol-error :backend backend :operation :os-prune
                                :message "Expected list of valid deleted snapshot IDs from lilac-hostd"))
    res))

(defmethod get-os-power-status ((backend hostd-backend))
  (%hydrate-power-status backend :power-status (%hostd-rpc backend :power-status nil)))

(defmethod set-os-backlight ((backend hostd-backend) brightness-percent &key device)
  (unless (%valid-backlight-percent-p brightness-percent)
    (error 'os-backend-error :backend backend :operation :power-set-backlight
                             :type :invalid-args
                             :message (format nil "Invalid backlight brightness ~S (expected integer 0..100)"
                                              brightness-percent)))
  (when (and device (not (%valid-sysfs-name-p device)))
    (error 'os-backend-error :backend backend :operation :power-set-backlight
                             :type :invalid-args
                             :message (format nil "Invalid backlight device name ~S" device)))
  (let ((res (%hostd-rpc backend :power-set-backlight
                         (list :percent brightness-percent :device device))))
    (%hostd-validate-fields backend :power-set-backlight res
                            :device 'string
                            :brightness '(integer 0 *)
                            :max-brightness '(integer 1 *)
                            :percent '(integer 0 100))))

(defmethod set-os-power-profile ((backend hostd-backend) profile)
  (unless (%valid-power-profile-p profile)
    (error 'os-backend-error :backend backend :operation :power-set-profile
                             :type :invalid-args
                             :message (format nil "Invalid power profile ~S" profile)))
  (let ((res (%hostd-rpc backend :power-set-profile (list :profile profile))))
    (%hostd-validate-fields backend :power-set-profile res
                            :profile '(member :power-saver :balanced :performance)
                            :mechanism '(member :platform-profile :cpufreq)
                            :governor '(or null string))))

(defun %invalid-power-args (backend op)
  (error 'os-backend-error :backend backend :operation op :type :invalid-args
                           :message (format nil "Invalid arguments for ~S" op)))

(defmethod suspend-os ((backend hostd-backend) &key (state :mem) force)
  (let ((op (if force :power-suspend-force :power-suspend)))
    (unless (and (%valid-suspend-state-p state) (typep force 'boolean))
      (%invalid-power-args backend op))
    (%hostd-validate-fields backend op (%hostd-rpc backend op (list :state state))
                            :accepted '(eql t) :state (list 'eql state)
                            :wake-time '(or null (integer 0 *)))))

(defun %validate-inhibitor (backend op item)
  (%hostd-validate-fields backend op item :reason 'string :hard 'boolean)
  (unless (getf item :hard)
    (%hostd-validate-fields backend op item :id 'string :uid '(integer 0 *) :seconds '(integer 1 86400)))
  item)

(defmethod list-os-sleep-inhibitors ((backend hostd-backend))
  (let ((items (%hostd-rpc backend :power-inhibitors)))
    (unless (%proper-list-p items)
      (error 'os-protocol-error :backend backend :operation :power-inhibitors
                                :message "Expected list of inhibitors"))
    (mapcar (lambda (item) (%validate-inhibitor backend :power-inhibitors item)) items)))

(defmethod acquire-os-sleep-inhibitor ((backend hostd-backend) reason &key (seconds 300))
  (unless (%valid-inhibitor-p reason seconds) (%invalid-power-args backend :power-inhibit))
  (%validate-inhibitor backend :power-inhibit
                       (%hostd-rpc backend :power-inhibit (list :reason reason :seconds seconds))))

(defmethod release-os-sleep-inhibitor ((backend hostd-backend) id)
  (unless (stringp id) (%invalid-power-args backend :power-release))
  (%hostd-validate-fields backend :power-release (%hostd-rpc backend :power-release (list :id id))
                          :released '(eql t) :id 'string))

(defun %power-policy-rpc (backend op changes)
  (let ((policy (%hostd-rpc backend op changes)))
    (unless (and (%valid-power-changes-p policy) (= (length policy) (length *default-power-policy*)))
      (error 'os-protocol-error :backend backend :operation op :message "Malformed power policy"))
    policy))

(defmethod get-os-power-policy ((backend hostd-backend))
  (%power-policy-rpc backend :power-policy nil))

(defmethod set-os-power-policy ((backend hostd-backend) changes)
  (unless (%valid-power-changes-p changes) (%invalid-power-args backend :power-set-policy))
  (%power-policy-rpc backend :power-set-policy changes))

(defmethod handle-os-power-event ((backend hostd-backend) event &key idle-seconds)
  (unless (%valid-power-event-p event idle-seconds) (%invalid-power-args backend :power-event))
  (let ((result (%hostd-rpc backend :power-event (list :event event :idle-seconds idle-seconds))))
    (if (and (%plist-p result) (eq (getf result :ignored) t))
        result
        (%hostd-validate-fields backend :power-event result
                                :accepted '(eql t) :state '(satisfies %valid-suspend-state-p)
                                :wake-time '(integer 0 *)))))

(defun %read-power-stream (backend socket pending callback stop-p)
  (loop until (and stop-p (funcall stop-p))
        when (or (plusp (length pending))
                 (%hostd-wait-ready socket :input (%hostd-deadline 1)))
          do (let* ((bytes (%hostd-read-line backend :power-watch socket
                                              (%hostd-deadline (hostd-timeout-seconds backend))
                                              (hostd-max-response-bytes backend) pending))
                    (event (%hostd-parse-reply backend :power-watch 0 bytes))
                    (token (getf (%hostd-validate-fields
                                  backend :power-watch event
                                  :event '(member :prepare-sleep :resume :sleep-failed)
                                  :state '(satisfies %valid-suspend-state-p)
                                  :time '(integer 0 *) :lock-token '(or null string))
                                 :lock-token))
                    (ok (funcall callback event)))
               (when (and token (eq (getf event :event) :prepare-sleep))
                 (%hostd-send-all backend :power-watch socket
                                  (sb-ext:string-to-octets
                                   (format nil "(:locked ~S)~%" (and ok token)))
                                  (%hostd-deadline 1))))))

(defmethod watch-os-power ((backend hostd-backend) callback &key session stop-p)
  (%hostd-rpc backend :power-watch (when session (list :session session))
              (lambda (socket pending result)
                (%hostd-validate-fields backend :power-watch result :watching '(eql t))
                (%read-power-stream backend socket pending callback stop-p))))

(defmethod get-os-audio-status ((backend hostd-backend) &key runtime-dir)
  (let* ((eff (%hostd-resolve-client-runtime-dir backend :audio-status runtime-dir))
         (args (when eff (list :runtime-dir eff))))
    (%hydrate-audio-status backend :audio-status (%hostd-rpc backend :audio-status args))))

(defmethod set-os-audio-volume ((backend hostd-backend) node-id volume &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias t)
    (error 'os-backend-error :backend backend :operation :audio-set-volume
                             :type :invalid-args
                             :message (format nil "Invalid audio node-id ~S" node-id)))
  (unless (%normalize-audio-volume volume)
    (error 'os-backend-error :backend backend :operation :audio-set-volume
                             :type :invalid-args
                             :message (format nil "Invalid audio volume ~S" volume)))
  (let* ((eff (%hostd-resolve-client-runtime-dir backend :audio-set-volume runtime-dir))
         (res (%hostd-rpc backend :audio-set-volume
                          (list :node-id node-id :volume volume :runtime-dir eff))))
    (%hostd-validate-fields backend :audio-set-volume res
                            :ok '(eql t)
                            :node-id '(or (integer 1 *) string)
                            :volume 'real)))

(defmethod set-os-audio-mute ((backend hostd-backend) node-id muted &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias t)
    (error 'os-backend-error :backend backend :operation :audio-set-mute
                             :type :invalid-args
                             :message (format nil "Invalid audio node-id ~S" node-id)))
  (unless (%valid-audio-mute-p muted)
    (error 'os-backend-error :backend backend :operation :audio-set-mute
                             :type :invalid-args
                             :message (format nil "Invalid audio mute value ~S" muted)))
  (let* ((eff (%hostd-resolve-client-runtime-dir backend :audio-set-mute runtime-dir))
         (res (%hostd-rpc backend :audio-set-mute
                          (list :node-id node-id :muted muted :runtime-dir eff))))
    (%hostd-validate-fields backend :audio-set-mute res
                            :ok '(eql t)
                            :node-id '(or (integer 1 *) string)
                            :muted '(member t nil :toggle))))

(defmethod set-os-default-audio-node ((backend hostd-backend) node-id &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias nil)
    (error 'os-backend-error :backend backend :operation :audio-set-default
                             :type :invalid-args
                             :message (format nil "Invalid audio node-id ~S (expected positive integer)" node-id)))
  (let* ((eff (%hostd-resolve-client-runtime-dir backend :audio-set-default runtime-dir))
         (res (%hostd-rpc backend :audio-set-default
                          (list :node-id node-id :runtime-dir eff))))
    (%hostd-validate-fields backend :audio-set-default res
                            :ok '(eql t)
                            :node-id '(integer 1 *))))

(defun %hostd-join-lines (lines)
  (with-output-to-string (out)
    (loop for (line . more) on lines do
      (write-string line out)
      (when more (write-char #\Newline out)))))

(defmethod get-os-auth-status ((backend hostd-backend))
  (let ((res (%hostd-rpc backend :auth-status nil)))
    (%hostd-validate-fields backend :auth-status res
                            :uid '(or null (integer 0 *))
                            :user '(or null string)
                            :groups '(satisfies %string-list-p)
                            :ticket-active-p 'boolean
                            :remaining-seconds '(integer 0 *))))

(defmethod authenticate-os-user ((backend hostd-backend) password &key ttl)
  (unless (stringp password)
    (error 'os-backend-error :backend backend :operation :auth-verify
                             :type :invalid-args
                             :message "PASSWORD must be a string"))
  (when (and ttl (not (typep ttl '(integer 1 3600))))
    (error 'os-backend-error :backend backend :operation :auth-verify
                             :type :invalid-args
                             :message "TTL must be an integer between 1 and 3600"))
  (let ((res (%hostd-rpc backend :auth-verify
                         (if ttl
                             (list :password password :ttl ttl)
                             (list :password password)))))
    (%hostd-validate-fields backend :auth-verify res
                            :authenticated '(eql t)
                            :uid '(integer 0 *)
                            :user 'string
                            :remaining-seconds '(integer 0 *))))

(defmethod revoke-os-auth ((backend hostd-backend))
  (let ((res (%hostd-rpc backend :auth-revoke nil)))
    (%hostd-validate-fields backend :auth-revoke res
                            :revoked 'boolean
                            :uid '(or null (integer 0 *)))))

(defmethod exec-os-privileged ((backend hostd-backend) command &key working-dir env)
  (unless (and (consp command) (%string-list-p command) (> (length (first command)) 0))
    (error 'os-backend-error :backend backend :operation :exec-privileged
                             :type :invalid-args
                             :message "COMMAND must be a non-empty list of strings"))
  (unless (typep working-dir '(or null string))
    (error 'os-backend-error :backend backend :operation :exec-privileged
                             :type :invalid-args
                             :message "WORKING-DIR must be a string or NIL"))
  (unless (or (null env) (%string-list-p env))
    (error 'os-backend-error :backend backend :operation :exec-privileged
                             :type :invalid-args
                             :message "ENV must be a list of KEY=VALUE strings or NIL"))
  (let ((res (%hostd-rpc backend :exec-privileged
                         (list :command command
                               :working-dir working-dir
                               :env env))))
    (%hostd-validate-fields backend :exec-privileged res
                            :exit-code 'integer
                            :stdout 'string
                            :stderr 'string)
    (let* ((out-lines (getf res :stdout-lines))
           (err-lines (getf res :stderr-lines))
           (stdout (if out-lines
                       (progn
                         (unless (%string-list-p out-lines)
                           (error 'os-protocol-error :backend backend :operation :exec-privileged
                                                     :message "Invalid :stdout-lines from lilac-hostd"))
                         (%hostd-join-lines out-lines))
                       (getf res :stdout)))
           (stderr (if err-lines
                       (progn
                         (unless (%string-list-p err-lines)
                           (error 'os-protocol-error :backend backend :operation :exec-privileged
                                                     :message "Invalid :stderr-lines from lilac-hostd"))
                         (%hostd-join-lines err-lines))
                       (getf res :stderr))))
      (list :exit-code (getf res :exit-code)
            :stdout stdout
            :stderr stderr))))

(defmethod list-os-sessions ((backend hostd-backend))
  (let ((rows (%hostd-rpc backend :session-list nil)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :session-list
                                :message "Expected list of sessions from lilac-hostd"))
    (mapcar (lambda (row) (%hydrate-os-session backend :session-list row)) rows)))

(defmethod list-os-session-profiles ((backend hostd-backend))
  (let ((res (%hostd-rpc backend :session-profiles nil)))
    (unless (%plist-p res)
      (error 'os-protocol-error :backend backend :operation :session-profiles
                                :message "Expected session profiles plist from lilac-hostd"))
    (let ((default-id (getf res :default))
          (profiles (getf res :profiles)))
      (unless (and (or (null default-id) (keywordp default-id))
                   (%proper-list-p profiles))
        (error 'os-protocol-error :backend backend :operation :session-profiles
                                  :message "Invalid session profiles payload from lilac-hostd"))
      res)))

(defmethod get-os-session ((backend hostd-backend) id)
  (unless (and (stringp id) (> (length id) 0))
    (error 'os-backend-error :backend backend :operation :session-get
                             :type :invalid-args
                             :message "Session ID must be a non-empty string"))
  (let ((res (%hostd-rpc backend :session-get (list :id id))))
    (when res
      (%hydrate-os-session backend :session-get res))))

(defmethod login-os-session ((backend hostd-backend) username password &key seat vt command profile)
  (unless (and (stringp username) (> (length username) 0))
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "USERNAME must be a non-empty string"))
  (unless (stringp password)
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "PASSWORD must be a string"))
  (unless (typep seat '(or null string))
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "SEAT must be a string or NIL"))
  (unless (typep vt '(or null (integer 1 63)))
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "VT must be an integer 1..63 or NIL"))
  (unless (or (null command) (and (consp command) (%string-list-p command)))
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "COMMAND must be a non-empty list of strings or NIL"))
  (unless (or (null profile) (keywordp profile))
    (error 'os-backend-error :backend backend :operation :session-login
                             :type :invalid-args
                             :message "PROFILE must be a keyword or NIL"))
  (%hydrate-os-session
   backend :session-login
   (%hostd-rpc backend :session-login
               (append (list :username username
                             :password password
                             :seat seat
                             :vt vt
                             :command command)
                       (when profile
                         (list :profile profile))))))

(defmethod logout-os-session ((backend hostd-backend) id)
  (unless (and (stringp id) (> (length id) 0))
    (error 'os-backend-error :backend backend :operation :session-logout
                             :type :invalid-args
                             :message "Session ID must be a non-empty string"))
  (let ((res (%hostd-rpc backend :session-logout (list :id id))))
    (%hostd-validate-fields backend :session-logout res
                            :stopped '(eql t)
                            :id 'string
                            :user 'string)))

(defmethod lock-os-session ((backend hostd-backend) id)
  (unless (and (stringp id) (> (length id) 0))
    (error 'os-backend-error :backend backend :operation :session-lock
                             :type :invalid-args
                             :message "Session ID must be a non-empty string"))
  (%hydrate-os-session backend :session-lock (%hostd-rpc backend :session-lock (list :id id))))

(defmethod unlock-os-session ((backend hostd-backend) id password)
  (unless (and (stringp id) (> (length id) 0))
    (error 'os-backend-error :backend backend :operation :session-unlock
                             :type :invalid-args
                             :message "Session ID must be a non-empty string"))
  (unless (stringp password)
    (error 'os-backend-error :backend backend :operation :session-unlock
                             :type :invalid-args
                             :message "PASSWORD must be a string"))
  (%hydrate-os-session backend :session-unlock
                       (%hostd-rpc backend :session-unlock
                                   (list :id id :password password))))

(defmethod inspect-os-object ((backend hostd-backend) kind name)
  (case kind
    (:network-link
     (when (stringp name)
       (find name (list-os-network-links backend)
             :key #'os-network-link-name :test #'string=)))
    ((:host-provider :provider)
     (find name (list-os-host-providers backend)
           :key #'os-host-provider-name :test #'eq))
    (:dns
     (os-network-dns backend))
    ((:snapshot :os-snapshot)
     (when (stringp name)
       (find name (list-os-snapshots backend)
             :key #'os-snapshot-id :test #'string=)))
    (:power
     (get-os-power-status backend))
    (:audio
     (get-os-audio-status backend))
    (:session
     (when (stringp name)
       (get-os-session backend name)))
    (otherwise nil)))
