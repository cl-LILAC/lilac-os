(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Phase 3: lilac-logd — Holistic Supervised Structured Logging Daemon
;;;
;;; Runs as an ordinary supervised service ABOVE PID 1 (lilac-init):
;;;   - Ingests early-boot & live :log / :service / :uevent / :generation streams
;;;     from cl-init via the decoupled cl-init-backend wire client.
;;;   - Ingests Linux kernel /dev/kmsg records into canonical :source :kernel logs.
;;;   - Serves /run/lilac/logd.sock (s-expression RPC: :ping, :append, :query,
;;;     :stats, :shutdown) with *READ-EVAL* strictly NIL and bounded buffers.
;;;   - Signals readiness to lilac-init via LILAC_NOTIFY_FD (s6-style) once bound.
;;; ---------------------------------------------------------------------------

(defparameter +logd-protocol-version+ 0)
(defparameter *max-logd-line-bytes* 65536)
(defparameter *max-logd-clients* 64)

;;; ---------------------------------------------------------------------------
;;; Shared Linux poll(2) Multiplexer (used by lilac-logd & lilac-hostd)
;;; Stack-allocated for <= 128 FDs: thread-safe, zero malloc, save-lisp-and-die safe.
;;; ---------------------------------------------------------------------------

(defconstant +daemon-pollin+ 1)

(sb-alien:define-alien-type %daemon-pollfd
    (sb-alien:struct %daemon-pollfd
      (fd      sb-alien:int)
      (events  sb-alien:short)
      (revents sb-alien:short)))

(sb-alien:define-alien-routine ("poll" %c-daemon-poll) sb-alien:int
  (fds        (* %daemon-pollfd))
  (nfds       sb-alien:unsigned-long)
  (timeout-ms sb-alien:int))

(defun %daemon-poll-fds (fds timeout-ms)
  "Wait up to TIMEOUT-MS milliseconds for POLLIN on integer file descriptors FDS.
Returns number of ready fds, or 0 on timeout/EINTR."
  (let* ((valid-fds (remove-if-not (lambda (fd) (and (integerp fd) (>= fd 0))) fds))
         (n (length valid-fds))
         (ms (max 0 (truncate timeout-ms))))
    (cond
      ((zerop n)
       (when (> ms 0)
         (sleep (/ ms 1000.0d0)))
       0)
      ((<= n 128)
       (sb-alien:with-alien ((arr (sb-alien:array %daemon-pollfd 128)))
         (loop for fd in valid-fds
               for idx from 0
               do (let ((slot (sb-alien:deref arr idx)))
                    (setf (sb-alien:slot slot 'fd) fd
                          (sb-alien:slot slot 'events) +daemon-pollin+
                          (sb-alien:slot slot 'revents) 0)))
         (let ((rc (%c-daemon-poll (sb-alien:cast arr (* %daemon-pollfd)) n ms)))
           (if (< rc 0) 0 rc))))
      (t
       (let ((arr (sb-alien:make-alien %daemon-pollfd n)))
         (unwind-protect
              (progn
                (loop for fd in valid-fds
                      for idx from 0
                      do (let ((slot (sb-alien:deref arr idx)))
                           (setf (sb-alien:slot slot 'fd) fd
                                 (sb-alien:slot slot 'events) +daemon-pollin+
                                 (sb-alien:slot slot 'revents) 0)))
                (let ((rc (%c-daemon-poll arr n ms)))
                  (if (< rc 0) 0 rc)))
           (sb-alien:free-alien arr)))))))

(defclass %logd-client ()
  ((socket   :initarg :socket   :reader   %logd-client-socket)
   (buffer   :initarg :buffer   :accessor %logd-client-buffer
             :initform (make-array 256 :element-type '(unsigned-byte 8)
                                   :adjustable t :fill-pointer 0))
   (closed-p :initarg :closed-p :accessor %logd-client-closed-p :initform nil)))

(defclass logd-server ()
  ((socket-path        :initarg :socket-path        :reader   logd-server-socket-path
                       :initform *default-logd-socket-path*)
   (store              :initarg :store              :reader   logd-server-store)
   (init-socket-path   :initarg :init-socket-path   :reader   logd-server-init-socket-path
                       :initform "/run/cl-init/control.sock")
   (enable-init-p      :initarg :enable-init-p      :reader   logd-server-enable-init-p
                       :initform t)
   (enable-kmsg-p      :initarg :enable-kmsg-p      :reader   logd-server-enable-kmsg-p
                       :initform t)
   (listen-socket      :accessor %logd-listen-socket      :initform nil)
   (clients            :accessor %logd-clients            :initform nil)
   (kmsg-fd            :accessor %logd-kmsg-fd            :initform nil)
   (init-backend       :accessor %logd-init-backend       :initform nil)
   (init-stream        :accessor %logd-init-stream        :initform nil)
   (init-caught-up-p   :accessor %logd-init-caught-up-p   :initform nil)
   (next-init-retry    :accessor %logd-next-init-retry    :initform 0.0d0)
   (running-p          :accessor logd-server-running-p    :initform nil)
   (shutdown-requested :accessor %logd-shutdown-requested :initform nil)
   (recv-scratch       :reader   %logd-recv-scratch
                       :initform (make-array 4096 :element-type '(unsigned-byte 8)))
   (kmsg-scratch       :reader   %logd-kmsg-scratch
                       :initform (make-array 8192 :element-type '(unsigned-byte 8))))
  (:documentation "Single-threaded non-blocking structured logging daemon."))

(defun make-logd-server (&key (socket-path *default-logd-socket-path*)
                           (store-dir *default-log-store-dir*)
                           (max-segment-bytes (* 1024 1024))
                           (max-segments 8)
                           (init-socket-path "/run/cl-init/control.sock")
                           (enable-init t)
                           (enable-kmsg t))
  (let ((store (make-log-store :dir store-dir
                               :max-segment-bytes max-segment-bytes
                               :max-segments max-segments)))
    (make-instance 'logd-server
                   :socket-path socket-path
                   :store store
                   :init-socket-path init-socket-path
                   :enable-init-p enable-init
                   :enable-kmsg-p enable-kmsg)))

;;; ---------------------------------------------------------------------------
;;; Readiness notification (LILAC_NOTIFY_FD)
;;; ---------------------------------------------------------------------------

(defun %signal-notify-fd-if-present ()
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
;;; /dev/kmsg non-blocking ingest
;;; ---------------------------------------------------------------------------

(defun %open-kmsg-nonblocking ()
  (handler-case
      (sb-posix:open "/dev/kmsg" (logior sb-posix:o-rdonly sb-posix:o-nonblock))
    (error () nil)))

(defun %poll-kmsg (srv &key (max-records 32))
  (let ((fd (%logd-kmsg-fd srv)))
    (when fd
      (let ((buf (%logd-kmsg-scratch srv))
            (cap (length (%logd-kmsg-scratch srv)))
            (store (logd-server-store srv)))
        (sb-sys:with-pinned-objects (buf)
          (let ((sap (sb-sys:vector-sap buf)))
            (dotimes (_ max-records)
              (handler-case
                  (let ((n (sb-posix:read fd sap cap)))
                    (if (and (integerp n) (> n 0))
                        (let* ((str (handler-case
                                        (sb-ext:octets-to-string (subseq buf 0 n)
                                                                 :external-format :utf-8)
                                      (error () nil)))
                               (rec (and str (parse-kmsg-line str))))
                          (when rec
                            (append-log-entry store
                                              :source :kernel
                                              :level (getf rec :level)
                                              :subsystem :kernel
                                              :message (getf rec :message)
                                              :data (getf rec :data))))
                        (return)))
                (sb-posix:syscall-error (e)
                  (let ((errno (sb-posix:syscall-errno e)))
                    (cond
                      ;; EPIPE on /dev/kmsg means ring wrapped; next read continues at head
                      ((eql errno sb-posix:epipe) nil)
                      ((or (eql errno sb-posix:eagain)
                           (eql errno sb-posix:ewouldblock)
                           (eql errno sb-posix:eintr))
                       (return))
                      (t
                       (ignore-errors (sb-posix:close fd))
                       (setf (%logd-kmsg-fd srv) nil)
                       (return)))))))))))))

;;; ---------------------------------------------------------------------------
;;; cl-init decoupled catch-up + event-stream ingest
;;; ---------------------------------------------------------------------------

(defun %ingest-init-event (srv ev)
  (let* ((*print-pretty* nil)
         (store (logd-server-store srv))
         (topic (getf ev :topic))
         (ename (getf ev :event))
         (ts (or (getf ev :timestamp) (get-universal-time)))
         (data (getf ev :data)))
    (case topic
      (:log
       (when (and (%plist-p data) (stringp (getf data :message)))
         (append-log-entry store
                           :source :cl-init
                           :level (or (getf data :level) :info)
                           :subsystem (or (getf data :subsystem) :init)
                           :message (getf data :message)
                           :data (getf data :data)
                           :timestamp (or (getf data :timestamp) ts))))
      (:service
       (append-log-entry store
                         :source :service-event
                         :level (if (member ename '(:service-fault :service-fault-pending))
                                    :error
                                    :info)
                         :subsystem (or (and (%plist-p data) (getf data :name)) :service)
                         :message (format nil "~(~A~): ~S" ename data)
                         :data data
                         :timestamp ts))
      (:uevent
       (append-log-entry store
                         :source :uevent
                         :level :debug
                         :subsystem (or (and (%plist-p data) (getf data :subsystem)) :uevent)
                         :message (format nil "uevent ~S ~A"
                                          (and (%plist-p data) (getf data :action))
                                          (or (and (%plist-p data) (getf data :devname))
                                              (and (%plist-p data) (getf data :devpath))
                                              ""))
                         :data data
                         :timestamp ts))
      (:generation
       (append-log-entry store
                         :source :generation
                         :level (if (eq ename :generation-rolled-back) :warn :info)
                         :subsystem (or (and (%plist-p data) (getf data :slot)) :generation)
                         :message (format nil "~(~A~): ~S" ename data)
                         :data data
                         :timestamp ts)))))

(defun %ensure-init-stream (srv)
  (when (and (logd-server-enable-init-p srv)
             (null (%logd-init-stream srv))
             (>= (%logd-monotonic) (%logd-next-init-retry srv)))
    (handler-case
        (let ((backend (or (%logd-init-backend srv)
                           (setf (%logd-init-backend srv)
                                 (make-cl-init-backend :socket-path (logd-server-init-socket-path srv)
                                                       :timeout-seconds 1.5)))))
          ;; Subscribe first so no logs are missed between catch-up and live streaming
          (let ((stream (open-os-event-stream backend
                                              :topics '(:log :service :uevent :generation))))
            (setf (%logd-init-stream srv) stream)
            (unless (%logd-init-caught-up-p srv)
              (setf (%logd-init-caught-up-p srv) t)
              (dolist (rec (list-os-logs backend :limit 256))
                (append-log-entry (logd-server-store srv)
                                  :source :cl-init
                                  :level (os-log-level rec)
                                  :subsystem (os-log-subsystem rec)
                                  :message (os-log-message rec)
                                  :data (os-log-data rec)
                                  :timestamp (os-log-timestamp rec))))))
      (error ()
        (when (%logd-init-stream srv)
          (ignore-errors (close-os-event-stream (%logd-init-stream srv)))
          (setf (%logd-init-stream srv) nil))
        (setf (%logd-next-init-retry srv) (+ (%logd-monotonic) 1.0d0))))))

(defun %poll-init-stream (srv &key (max-events 64))
  (%ensure-init-stream srv)
  (let ((stream (%logd-init-stream srv)))
    (when stream
      (dotimes (_ max-events)
        (handler-case
            (let ((ev (read-os-event stream :timeout-seconds 0)))
              (if ev
                  (%ingest-init-event srv ev)
                  (return)))
          (error ()
            (ignore-errors (close-os-event-stream stream))
            (setf (%logd-init-stream srv) nil
                  (%logd-next-init-retry srv) (+ (%logd-monotonic) 1.0d0))
            (return)))))))

;;; ---------------------------------------------------------------------------
;;; Unix Domain Socket RPC Server (/run/lilac/logd.sock)
;;; ---------------------------------------------------------------------------

(defun %logd-serialize (form)
  (let* ((*print-pretty* nil)
         (*print-circle* nil)
         (*print-readably* nil)
         (*package* (find-package :keyword))
         (text (format nil "~S~%" form)))
    (sb-ext:string-to-octets text :external-format :utf-8)))

(defun %logd-send-conn (conn form)
  (unless (%logd-client-closed-p conn)
    (handler-case
        (let* ((oct (%logd-serialize form))
               (total (length oct))
               (sent 0)
               (sock (%logd-client-socket conn)))
          (loop while (< sent total) do
            (let* ((slice (if (zerop sent) oct (subseq oct sent)))
                   (n (sb-bsd-sockets:socket-send sock slice (length slice) :nosignal t)))
              (unless (and n (> n 0))
                (error "Short write"))
              (incf sent n))))
      (error ()
        (setf (%logd-client-closed-p conn) t)
        (ignore-errors (sb-bsd-sockets:socket-close (%logd-client-socket conn)))))))

(defun %dispatch-logd-request (srv req)
  (let ((id (getf req :id))
        (op (getf req :op))
        (args (getf req :args))
        (store (logd-server-store srv)))
    (handler-case
        (case op
          (:ping
           (list :id id :ok t
                 :result (append (list :pong t
                                       :protocol-version +logd-protocol-version+
                                       :pid (sb-posix:getpid)
                                       :kmsg-p (not (null (%logd-kmsg-fd srv)))
                                       :init-connected-p (not (null (%logd-init-stream srv))))
                                 (log-store-stats store))))
          (:stats
           (list :id id :ok t :result (log-store-stats store)))
          (:append
           (unless (and (%plist-p args) (stringp (getf args :message)))
             (return-from %dispatch-logd-request
               (list :id id :ok nil
                     :error (list :type :invalid-args
                                  :message ":append requires plist with string :message"))))
           (let ((entry (append-log-entry store
                                          :source (or (getf args :source) :app)
                                          :level (or (getf args :level) :info)
                                          :subsystem (or (getf args :subsystem) :app)
                                          :message (getf args :message)
                                          :data (getf args :data)
                                          :timestamp (or (getf args :timestamp) (get-universal-time)))))
             (list :id id :ok t :result entry)))
          (:query
           (let ((rows (query-log-store store
                                        :limit (or (getf args :limit) 100)
                                        :source (getf args :source)
                                        :min-level (getf args :min-level)
                                        :subsystem (getf args :subsystem)
                                        :since (getf args :since)
                                        :until (getf args :until)
                                        :contains (getf args :contains)
                                        :data-key (getf args :data-key)
                                        :data-value (getf args :data-value)
                                        :after-seq (getf args :after-seq))))
             (list :id id :ok t :result rows)))
          (:shutdown
           (setf (%logd-shutdown-requested srv) t)
           (list :id id :ok t :result (list :accepted t :action :shutdown)))
          (otherwise
           (list :id id :ok nil
                 :error (list :type :unknown-op
                              :message (format nil "Unsupported logd op ~S" op)))))
      (error (c)
        (list :id id :ok nil
              :error (list :type :internal-error :message (princ-to-string c)))))))

(defun %process-logd-client-buf (srv conn &optional (scan-start 0))
  (let ((buf (%logd-client-buffer conn))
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
          (let ((line (string-trim '(#\Space #\Tab #\Return)
                                   (sb-ext:octets-to-string line-oct :external-format :utf-8))))
            (when (> (length line) 0)
              (let ((resp
                      (handler-case
                          (let* ((*read-eval* nil)
                                 (*package* (find-package :keyword))
                                 (req (read-from-string line)))
                            (if (%plist-p req)
                                (%dispatch-logd-request srv req)
                                (list :id nil :ok nil
                                      :error (list :type :malformed-request
                                                   :message "Request must be a plist"))))
                        (error (c)
                          (list :id nil :ok nil
                                :error (list :type :parse-error
                                             :message (princ-to-string c)))))))
                (%logd-send-conn conn resp)))))))))

(defun %poll-logd-clients (srv)
  ;; Accept pending
  (let ((lsock (%logd-listen-socket srv)))
    (when lsock
      (loop
        (let ((csock (handler-case (sb-bsd-sockets:socket-accept lsock) (error () nil))))
          (unless csock (return))
          (setf (sb-bsd-sockets:non-blocking-mode csock) t)
          (if (>= (length (%logd-clients srv)) *max-logd-clients*)
              (progn
                (ignore-errors
                  (sb-bsd-sockets:socket-send
                   csock
                   (%logd-serialize '(:id nil :ok nil :error (:type :too-many-clients
                                                              :message "logd client limit reached")))
                   nil :nosignal t))
                (ignore-errors (sb-bsd-sockets:socket-close csock)))
              (push (make-instance '%logd-client :socket csock) (%logd-clients srv)))))))
  ;; Drain each client
  (let ((scratch (%logd-recv-scratch srv)))
    (dolist (conn (%logd-clients srv))
      (loop while (not (%logd-client-closed-p conn)) do
        (handler-case
            (multiple-value-bind (_d len)
                (sb-bsd-sockets:socket-receive (%logd-client-socket conn) scratch (length scratch))
              (declare (ignore _d))
              (cond
                ((null len) (return))
                ((zerop len)
                 (setf (%logd-client-closed-p conn) t)
                 (ignore-errors (sb-bsd-sockets:socket-close (%logd-client-socket conn)))
                 (return))
                (t
                 (let ((buf (%logd-client-buffer conn)))
                   (when (> (+ (fill-pointer buf) len) *max-logd-line-bytes*)
                     (%logd-send-conn conn '(:id nil :ok nil
                                             :error (:type :line-too-long
                                                     :message "logd request exceeded limit")))
                     (setf (%logd-client-closed-p conn) t)
                     (ignore-errors (sb-bsd-sockets:socket-close (%logd-client-socket conn)))
                     (return))
                   (let ((prev-len (fill-pointer buf)))
                     (dotimes (i len)
                       (vector-push-extend (aref scratch i) buf))
                     (%process-logd-client-buf srv conn prev-len))))))
          (error ()
            (setf (%logd-client-closed-p conn) t)
            (ignore-errors (sb-bsd-sockets:socket-close (%logd-client-socket conn)))
            (return))))))
  (setf (%logd-clients srv)
        (remove-if #'%logd-client-closed-p (%logd-clients srv))))

(defun start-logd-server (srv)
  "Bind SRV's Unix socket, open optional /dev/kmsg, and notify LILAC_NOTIFY_FD."
  (let ((path (logd-server-socket-path srv)))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (ensure-directories-exist path)
    (let ((sock (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
      (setf (sb-bsd-sockets:non-blocking-mode sock) t)
      (sb-bsd-sockets:socket-bind sock path)
      (sb-bsd-sockets:socket-listen sock 16)
      (setf (%logd-listen-socket srv) sock))
    (ignore-errors (sb-posix:chmod path #o666))
    (when (logd-server-enable-kmsg-p srv)
      (setf (%logd-kmsg-fd srv) (%open-kmsg-nonblocking)))
    (append-log-entry (logd-server-store srv)
                      :source :app
                      :level :info
                      :subsystem :lilac-logd
                      :message (format nil "lilac-logd listening on ~A (kmsg=~A)"
                                       path (if (%logd-kmsg-fd srv) "yes" "no"))
                      :data (list :socket path :kmsg (not (null (%logd-kmsg-fd srv)))))
    (%signal-notify-fd-if-present)
    srv))

(defun stop-logd-server (srv)
  (when srv
    (setf (logd-server-running-p srv) nil)
    (when (%logd-init-stream srv)
      (ignore-errors (close-os-event-stream (%logd-init-stream srv)))
      (setf (%logd-init-stream srv) nil))
    (when (%logd-kmsg-fd srv)
      (ignore-errors (sb-posix:close (%logd-kmsg-fd srv)))
      (setf (%logd-kmsg-fd srv) nil))
    (dolist (c (%logd-clients srv))
      (setf (%logd-client-closed-p c) t)
      (ignore-errors (sb-bsd-sockets:socket-close (%logd-client-socket c))))
    (setf (%logd-clients srv) nil)
    (when (%logd-listen-socket srv)
      (ignore-errors (sb-bsd-sockets:socket-close (%logd-listen-socket srv)))
      (setf (%logd-listen-socket srv) nil))
    (ignore-errors (close-log-store (logd-server-store srv)))
    (let ((path (logd-server-socket-path srv)))
      (when (and path (probe-file path))
        (ignore-errors (delete-file path))))))

(defun %logd-init-stream-fd (srv)
  (let ((stream (%logd-init-stream srv)))
    (when (typep stream 'cl-init-event-stream)
      (let* ((ch (event-channel stream))
             (sock (and ch (channel-socket ch))))
        (when sock
          (ignore-errors (sb-bsd-sockets:socket-file-descriptor sock)))))))

(defun %logd-init-stream-buffered-p (srv)
  (let ((stream (%logd-init-stream srv)))
    (when (typep stream 'cl-init-event-stream)
      (let ((ch (event-channel stream)))
        (and ch (< (channel-start ch) (channel-end ch)))))))

(defun %logd-poll-fds (srv)
  (let ((fds nil)
        (lsock (%logd-listen-socket srv))
        (kmsg (%logd-kmsg-fd srv))
        (init-fd (%logd-init-stream-fd srv)))
    (when lsock
      (let ((fd (ignore-errors (sb-bsd-sockets:socket-file-descriptor lsock))))
        (when (and (integerp fd) (>= fd 0))
          (push fd fds))))
    (dolist (conn (%logd-clients srv))
      (unless (%logd-client-closed-p conn)
        (let ((fd (ignore-errors (sb-bsd-sockets:socket-file-descriptor (%logd-client-socket conn)))))
          (when (and (integerp fd) (>= fd 0))
            (push fd fds)))))
    (when (and (integerp kmsg) (>= kmsg 0))
      (push kmsg fds))
    (when (and (integerp init-fd) (>= init-fd 0))
      (push init-fd fds))
    fds))

(defun logd-step (srv)
  (%poll-logd-clients srv)
  (%poll-kmsg srv)
  (%poll-init-stream srv))

(defun run-logd (srv &key (tick-seconds 0.15))
  (setf (logd-server-running-p srv) t
        (%logd-shutdown-requested srv) nil)
  (let ((max-timeout-ms (max 1 (round (* (max 0.001 tick-seconds) 1000)))))
    (unwind-protect
         (loop while (and (logd-server-running-p srv)
                          (null (%logd-shutdown-requested srv)))
               do (logd-step srv)
                  (when (and (logd-server-running-p srv)
                             (null (%logd-shutdown-requested srv))
                             (not (%logd-init-stream-buffered-p srv)))
                    (let ((timeout-ms max-timeout-ms))
                      (when (and (logd-server-enable-init-p srv)
                                 (null (%logd-init-stream srv)))
                        (let ((rem (- (%logd-next-init-retry srv) (%logd-monotonic))))
                          (setf timeout-ms
                                (if (<= rem 0.0d0)
                                    0
                                    (min timeout-ms (max 1 (ceiling (* rem 1000.0d0))))))))
                      (when (> timeout-ms 0)
                        (%daemon-poll-fds (%logd-poll-fds srv) timeout-ms)))))
      (stop-logd-server srv))))

;;; ---------------------------------------------------------------------------
;;; Standalone CLI entrypoint (build/lilac-logd)
;;; ---------------------------------------------------------------------------

(defun %logd-install-signals (srv)
  (flet ((stop-fn (sig info ctx)
           (declare (ignore sig info ctx))
           (setf (%logd-shutdown-requested srv) t)))
    (sb-sys:enable-interrupt sb-posix:sigterm #'stop-fn)
    (sb-sys:enable-interrupt sb-posix:sigint #'stop-fn)))

(defun %logd-parse-cli (argv)
  (let ((mode :serve)
        (socket *default-logd-socket-path*)
        (store-dir *default-log-store-dir*)
        (init-socket "/run/cl-init/control.sock")
        (enable-kmsg t)
        (enable-init t)
        (ctl-expr nil)
        (i 0)
        (n (length argv)))
    (loop while (< i n) do
      (let ((a (nth i argv)))
        (cond
          ((string= a "--serve")       (setf mode :serve))
          ((string= a "--socket")      (incf i) (setf socket (nth i argv)))
          ((string= a "--store-dir")   (incf i) (setf store-dir (nth i argv)))
          ((string= a "--init-socket") (incf i) (setf init-socket (nth i argv)))
          ((string= a "--no-kmsg")     (setf enable-kmsg nil))
          ((string= a "--no-init")     (setf enable-init nil))
          ((string= a "--ctl")
           (setf mode :ctl)
           (incf i) (setf socket (nth i argv))
           (incf i) (setf ctl-expr (nth i argv)))
          ((or (string= a "-h") (string= a "--help"))
           (setf mode :help))))
      (incf i))
    (list :mode mode :socket socket :store-dir store-dir :init-socket init-socket
          :enable-kmsg enable-kmsg :enable-init enable-init :ctl-expr ctl-expr)))

(defun lilac-logd-cli-main ()
  (sb-ext:disable-debugger)
  (let* ((opts (%logd-parse-cli (rest sb-ext:*posix-argv*)))
         (mode (getf opts :mode)))
    (case mode
      (:help
       (format t "Usage: lilac-logd [--serve | --ctl SOCKET EXPR]~%")
       (format t "  --serve [--socket PATH] [--store-dir DIR] [--init-socket PATH] [--no-kmsg] [--no-init]~%")
       (format t "  --ctl SOCKET (ping|stats|query|shutdown|'<sexp>')~%")
       (sb-ext:exit :code 0))
      (:ctl
       (handler-case
           (let* ((backend (make-logd-backend :socket-path (getf opts :socket)))
                  (expr (or (getf opts :ctl-expr) "ping"))
                  (res (cond
                         ((string-equal expr "ping")     (%logd-rpc backend :ping nil))
                         ((string-equal expr "stats")    (%logd-rpc backend :stats nil))
                         ((string-equal expr "query")    (%logd-rpc backend :query '(:limit 50)))
                         ((string-equal expr "shutdown") (%logd-rpc backend :shutdown nil))
                         (t
                          (let* ((*read-eval* nil)
                                 (*package* (find-package :keyword))
                                 (form (read-from-string expr)))
                            (%logd-rpc backend (getf form :op) (getf form :args)))))))
             (format t "~S~%" res)
             (sb-ext:exit :code 0))
         (error (c)
           (format *error-output* "lilac-logd --ctl error: ~A~%" c)
           (sb-ext:exit :code 2))))
      (otherwise
       (let ((srv (make-logd-server :socket-path (getf opts :socket)
                                    :store-dir (getf opts :store-dir)
                                    :init-socket-path (getf opts :init-socket)
                                    :enable-kmsg (getf opts :enable-kmsg)
                                    :enable-init (getf opts :enable-init))))
         (%logd-install-signals srv)
         (start-logd-server srv)
         (run-logd srv)
         (sb-ext:exit :code 0))))))
