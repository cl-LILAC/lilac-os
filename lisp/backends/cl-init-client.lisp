(in-package #:cl-lblm)

;;; cl-init v0. Each request has its own connection, so ID 1 is unique on
;;; that connection. Only successful subscriptions keep the connection open.

(defclass cl-init-backend (os-backend)
  ((socket-path :initarg :socket-path :reader cl-init-socket-path)
   (timeout-seconds :initarg :timeout-seconds :reader cl-init-timeout-seconds)
   (max-response-bytes :initarg :max-response-bytes :reader cl-init-max-response-bytes))
  (:default-initargs :name :cl-init :socket-path "/run/cl-init/control.sock"
                     :timeout-seconds 5 :max-response-bytes 1048576))

(defmethod initialize-instance :after ((backend cl-init-backend) &key)
  (with-slots (socket-path timeout-seconds max-response-bytes) backend
    (check-type socket-path (or string pathname))
    (setf socket-path (namestring socket-path))
    (check-type timeout-seconds (real (0)))
    (check-type max-response-bytes (integer 1 *))))

(defun make-cl-init-backend (&rest options &key socket-path timeout-seconds max-response-bytes)
  "Connect on demand to SOCKET-PATH (default /run/cl-init/control.sock).
TIMEOUT-SECONDS covers a complete request (default 5). MAX-RESPONSE-BYTES
bounds each UTF-8 frame (default 1 MiB)."
  (declare (ignore socket-path timeout-seconds max-response-bytes))
  (apply #'make-instance 'cl-init-backend options))

(defmethod backend-capabilities ((backend cl-init-backend))
  '(:services :logs :faults :restarts :events :power :control-socket
    :mounts :network-links :generations))

(defmethod list-os-mounts ((backend cl-init-backend))
  (list-os-mounts (make-linux-host-backend)))

(defmethod list-os-network-links ((backend cl-init-backend))
  (list-os-network-links (make-linux-host-backend)))

;;; Framing and transport

(defstruct (channel (:constructor %make-channel (backend operation)))
  backend operation socket
  (input (make-array 4096 :element-type '(unsigned-byte 8)))
  (start 0) (end 0)
  (line (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))

(defun %fail (channel condition type message &rest args)
  (error condition :backend (channel-backend channel) :operation (channel-operation channel)
                   :type type :message (apply #'format nil message args)))

(defun %connection-error (channel type message &rest args)
  (apply #'%fail channel 'os-connection-error type message args))

(defun %protocol-error (channel message &rest args)
  (apply #'%fail channel 'os-protocol-error :protocol-error message args))

(defmacro with-socket-errors ((channel) &body body)
  `(handler-case (progn ,@body)
     ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (cause)
       (%connection-error ,channel :socket-error "~A: ~A"
                          (cl-init-socket-path (channel-backend ,channel)) cause))))

(defun %close-channel (channel)
  (let ((socket (channel-socket channel)))
    (when socket
      (setf (channel-socket channel) nil)
      (sb-bsd-sockets:socket-close socket))))

(defun %deadline (seconds)
  (+ (get-internal-real-time) (ceiling (* seconds internal-time-units-per-second))))

(defun %wait-ready (socket direction deadline)
  (let ((remaining (- deadline (get-internal-real-time))))
    (and (plusp remaining)
         (sb-sys:wait-until-fd-usable
          (sb-bsd-sockets:socket-file-descriptor socket)
          direction (/ remaining internal-time-units-per-second) nil))))

(defun %send-request (channel args deadline)
  (let* ((text (with-standard-io-syntax
                 (let ((*package* (find-package :cl-lblm))
                       (*read-eval* nil)
                       (*print-gensym* nil)
                       (*print-readably* nil))
                   (format nil "~S" (list :id 1 :op (channel-operation channel) :args args)))))
         (bytes (sb-ext:string-to-octets (concatenate 'string text (string #\Newline))
                                        :external-format :utf-8))
         (socket (channel-socket channel)))
    (when (or (find #\Newline text) (> (length bytes) 65536))
      (%protocol-error channel "Request must fit in one 65536-byte line"))
    (loop with offset = 0
          while (< offset (length bytes))
          unless (%wait-ready socket :output deadline)
            do (%connection-error channel :timeout "Timed out sending request")
          do (let ((sent (sb-bsd-sockets:socket-send
                          socket (if (zerop offset) bytes (subseq bytes offset))
                          nil :nosignal t)))
               (when (eql sent 0)
                 (%connection-error channel :closed "Socket closed during write"))
               (incf offset (or sent 0))))))

(defun %read-frame (channel deadline)
  "Keep both a partial line and any bytes following a newline across calls.
A NIL deadline means poll the nonblocking socket without waiting."
  (let ((socket (channel-socket channel))
        (input (channel-input channel))
        (line (channel-line channel))
        (limit (cl-init-max-response-bytes (channel-backend channel))))
    (unless socket
      (%connection-error channel :closed "Subscription is closed"))
    (loop
      (loop while (< (channel-start channel) (channel-end channel))
            for byte = (aref input (channel-start channel))
            do (incf (channel-start channel))
               (when (= byte 10)
                 (return-from %read-frame
                   (prog1 (copy-seq line) (setf (fill-pointer line) 0))))
               (when (>= (length line) limit)
                 (%protocol-error channel "Response exceeds ~D bytes" limit))
               (vector-push-extend byte line))
      (when (and deadline (not (%wait-ready socket :input deadline)))
        (return nil))
      (multiple-value-bind (data count)
          (sb-bsd-sockets:socket-receive socket input nil)
        (declare (ignore data))
        (cond ((null count) (unless deadline (return nil)))
              ((zerop count)
               (%connection-error channel :closed "Peer closed before a complete line"))
              (t (setf (channel-start channel) 0 (channel-end channel) count)))))))

;;; Only the data subset of the reader is needed. In particular, *READ-EVAL*
;;; alone would still allow #S constructors, shared/circular data and #n(...)
;;; allocations. Quoted strings (including log messages) may contain any of these.

(defun %check-syntax (channel text)
  (let ((depth 0) (quote nil) (escaped nil) (token-length 0))
    (loop for ch across text do
      (cond (escaped (setf escaped nil))
            ((char= ch #\\) (setf escaped t))
            (quote (when (char= ch quote) (setf quote nil)))
            ((find ch "\"|") (setf quote ch))
            ((char= ch #\()
             (setf token-length 0)
             (when (> (incf depth) 64)
               (%protocol-error channel "Excessive nesting")))
            ((char= ch #\)) (decf depth) (setf token-length 0))
            ((member ch '(#\Space #\Tab #\Return #\Page)) (setf token-length 0))
            ((or (find ch "#';,`")
                 (and (char= ch #\:) (plusp token-length))
                 (> (incf token-length) 1024))
             (%protocol-error channel "Invalid data token"))))))

(defun %parse-frame (channel bytes)
  (handler-case
      (with-standard-io-syntax
        (let* ((*read-eval* nil)
               (*package* (find-package :cl-lblm))
               (text (sb-ext:octets-to-string bytes :external-format :utf-8)))
          (%check-syntax channel text)
          (multiple-value-bind (form end) (read-from-string text)
            (unless (every (lambda (ch) (member ch '(#\Space #\Tab #\Return #\Page)))
                           (subseq text end))
              (%protocol-error channel "Trailing data after response"))
            form)))
    (os-protocol-error (c) (error c))
    (error (c) (%protocol-error channel "Invalid UTF-8 s-expression: ~A" c))))

;;; Validate plists before GETF. Dotted pairs are legitimate inside uevent
;;; properties, but never in an envelope or a list of records.

(defun %present-p (plist key)
  (loop for (field) on plist by #'cddr thereis (eq field key)))

(defun %symbol-list-p (value)
  (and (%proper-list-p value) (every #'symbolp value)))

(defun %keyword-list-p (value)
  (and (%proper-list-p value) (every #'keywordp value)))

(defun %fields (channel data &rest fields)
  "Validate the field types. Optional fields accept NIL."
  (unless (%plist-p data)
    (%protocol-error channel "Expected a property list with unique keyword keys"))
  (loop for (key type) on fields by #'cddr
        unless (typep (getf data key) type)
          do (%protocol-error channel "Invalid or missing ~S" key))
  data)

(defun %response (channel bytes)
  (let* ((reply (%fields channel (%parse-frame channel bytes) :id '(eql 1) :ok 'boolean))
         (ok (getf reply :ok)))
    (unless (and (%present-p reply :ok)
                 (%present-p reply (if ok :result :error))
                 (not (%present-p reply (if ok :error :result))))
      (%protocol-error channel "Invalid response envelope"))
    (if ok
        (getf reply :result)
        (let ((detail (%fields channel (getf reply :error)
                               :type 'keyword :message 'string
                               :restarts '(satisfies %proper-list-p))))
          (error 'os-remote-error :backend (channel-backend channel)
                                  :operation (channel-operation channel)
                                  :type (getf detail :type) :message (getf detail :message)
                                  :restarts (getf detail :restarts))))))

(defun %request (backend operation args decode)
  "Run DECODE on the result while we still own the socket. A subscription
takes ownership only after validating its acknowledgement."
  (let ((channel (%make-channel backend operation))
        (deadline (%deadline (cl-init-timeout-seconds backend)))
        (keep-open nil))
    (with-socket-errors (channel)
      (unwind-protect
           (let ((socket (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
             (setf (channel-socket channel) socket
                   (sb-bsd-sockets:non-blocking-mode socket) t)
             (sb-bsd-sockets:socket-connect socket (cl-init-socket-path backend))
             (%send-request channel args deadline)
             (let ((bytes (or (%read-frame channel deadline)
                              (%connection-error channel :timeout "Timed out awaiting reply"))))
               (prog1 (funcall decode channel (%response channel bytes))
                 (setf keep-open (eq operation :subscribe-events)))))
        (unless keep-open (%close-channel channel))))))

;;; Domain snapshots. Select known initargs explicitly so wire extensions
;;; cannot affect instance construction.

(defun %service (channel data)
  (%fields channel data :name '(and symbol (not null)) :state 'keyword
           :pid '(or null (integer 1 *)) :dependencies '(satisfies %symbol-list-p)
           :description '(or null string) :command '(satisfies %proper-list-p)
           :autostart 'boolean :cgroup '(or null string)
           :restart-policy '(or null keyword)
           :restart-count '(or null (integer 0 *)) :max-restarts '(or null (integer 0 *))
           :exit-status '(satisfies %plist-p)
           :generation-slot 'symbol :active-generation '(or null string))
  (unless (every #'stringp (getf data :command))
    (%protocol-error channel "Invalid service command"))
  (when (getf data :cgroup-stats)
    (%fields channel (getf data :cgroup-stats)
             :memory-bytes '(or null (integer 0 *)) :pids '(or null (integer 0 *))))
  (when (getf data :last-fault)
    (%fields channel (getf data :last-fault)
             :reason 'keyword :message 'string :timestamp 'integer :exit-code '(or null integer)))
  (make-instance 'os-service
                 :name (getf data :name) :state (getf data :state) :pid (getf data :pid)
                 :dependencies (getf data :dependencies) :description (or (getf data :description) "")
                 :command (getf data :command) :autostart (getf data :autostart)
                 :cgroup (getf data :cgroup) :cgroup-stats (getf data :cgroup-stats)
                 :restart-policy (getf data :restart-policy)
                 :restart-count (or (getf data :restart-count) 0)
                 :max-restarts (getf data :max-restarts)
                 :exit-status (getf data :exit-status) :last-fault (getf data :last-fault)
                 :generation-slot (getf data :generation-slot)
                 :active-generation (getf data :active-generation)))

(defun %log-record (channel data)
  (%fields channel data :timestamp 'integer :level 'keyword
           :subsystem '(and symbol (not null)) :message 'string)
  (make-instance 'os-log-record
                 :timestamp (getf data :timestamp) :level (getf data :level)
                 :subsystem (getf data :subsystem) :message (getf data :message)
                 :data (getf data :data)))

(defun %fault (channel data)
  (%fields channel data :id '(integer 1 *) :service '(and symbol (not null))
           :reason 'keyword :message 'string :exit-code '(or null integer)
           :timestamp 'integer :restarts '(satisfies %symbol-list-p))
  (make-instance 'os-fault
                 :id (getf data :id) :service (getf data :service)
                 :reason (getf data :reason) :message (getf data :message)
                 :exit-code (getf data :exit-code) :timestamp (getf data :timestamp)
                 :restarts (getf data :restarts)))

(defun %wire-slot-p (value)
  (and (keywordp value) (eq value (%slot-keyword value))))

(defun %generation (channel data)
  ;; Callers build paths from slots and ids, so a peer may only name safe slugs.
  (%fields channel data :slot '(satisfies %wire-slot-p) :id '(satisfies %slug-p)
           :command '(and cons (satisfies %string-list-p)) :description '(or null string)
           :status '(member :known-good :trial :unhealthy :available)
           :active-p 'boolean :known-good-p 'boolean :trial-p 'boolean :unhealthy-p 'boolean
           :created-at '(or null (integer 0 *)) :metadata '(satisfies %plist-p))
  (let ((flag (getf '(:known-good :known-good-p :trial :trial-p :unhealthy :unhealthy-p)
                    (getf data :status))))
    (when (and flag (not (getf data flag)))
      (%protocol-error channel "Generation status contradicts ~S" flag)))
  (make-instance 'os-generation
                 :slot (getf data :slot) :id (getf data :id) :command (getf data :command)
                 :description (or (getf data :description) "") :status (getf data :status)
                 :active-p (getf data :active-p) :known-good-p (getf data :known-good-p)
                 :trial-p (getf data :trial-p) :unhealthy-p (getf data :unhealthy-p)
                 :created-at (getf data :created-at) :metadata (getf data :metadata)))

(defun %generation-of (slot &optional id)
  "Decode one generation, which must belong to SLOT and be ID when given."
  (lambda (channel data)
    (let ((generation (%generation channel data)))
      (unless (and (eq slot (os-generation-slot generation))
                   (or (null id) (string= id (os-generation-id generation))))
        (%protocol-error channel "Reply describes a different generation"))
      generation)))

(defun %records (decode)
  (lambda (channel records)
    (unless (%proper-list-p records)
      (%protocol-error channel "Expected a list of records"))
    (mapcar (lambda (record) (funcall decode channel record)) records)))

;;; Public operations

(defun %wire-name (name)
  ;; Unqualified manifest names belong to the peer's package. Print only the
  ;; symbol name, even when called from a package unknown to the supervisor.
  (check-type name (and symbol (not null)))
  (if (keywordp name) name (make-symbol (symbol-name name))))

(defmethod ping-os-backend ((backend cl-init-backend))
  (%request backend :ping nil
            (lambda (channel result)
              (%fields channel result :pong '(eql t) :protocol-version '(eql 0)
                       :pid '(integer 1 *) :uptime-seconds '(integer 0 *)))))

(defmethod list-os-services ((backend cl-init-backend))
  (%request backend :list-services nil (%records #'%service)))

(defmethod list-os-logs ((backend cl-init-backend) &key (limit 50) subsystem)
  (check-type limit (or null (integer 0 *)))
  (%request backend :recent-logs (list :limit limit :subsystem (and subsystem (%wire-name subsystem)))
            (%records #'%log-record)))

(defmethod list-os-faults ((backend cl-init-backend))
  (%request backend :list-faults nil (%records #'%fault)))

(defmethod inspect-os-object ((backend cl-init-backend) kind name)
  (case kind
    ((:mount :network-link)
     (inspect-os-object (make-linux-host-backend) kind name))
    (:service
     (%request backend :inspect-object (list :kind kind :name (%wire-name name)) #'%service))
    (:fault
     (check-type name (integer 1 *))
     (%request backend :inspect-object (list :kind kind :name name) #'%fault))
    (otherwise (%unsupported backend :inspect-object))))

(defun %control-service (backend operation name)
  (%request backend operation (list :name (%wire-name name)) #'%service))

(defun %await-service-settled (backend name svc)
  "When cl-init initiates an asynchronous stop/restart (:STOPPING) without blocking
PID 1, wait briefly on the client side until the service transitions out of :STOPPING."
  (if (not (eq :stopping (os-service-state svc)))
      svc
      (let* ((timeout (min (or (cl-init-timeout-seconds backend) 3.0) 5.0))
             (deadline (+ (get-internal-real-time)
                          (round (* timeout internal-time-units-per-second))))
             (current svc))
        (loop while (and (eq :stopping (os-service-state current))
                         (< (get-internal-real-time) deadline))
              do (sleep 0.015)
                 (setf current (inspect-os-object backend :service name)))
        current)))

(defmethod start-os-service ((backend cl-init-backend) name)
  (%control-service backend :start-service name))

(defmethod stop-os-service ((backend cl-init-backend) name)
  (%await-service-settled backend name (%control-service backend :stop-service name)))

(defmethod restart-os-service ((backend cl-init-backend) name)
  (%await-service-settled backend name (%control-service backend :restart-service name)))

(defmethod reload-os-manifests ((backend cl-init-backend) &key path dir)
  (check-type path (or null string pathname))
  (check-type dir (or null string pathname))
  (let ((args nil))
    (when dir
      (setf args (list* :dir (namestring dir) args)))
    (when path
      (setf args (list* :path (namestring path) args)))
    (%request backend :reload-manifests args
              (lambda (channel result)
                (%fields channel result
                         :reloaded 'boolean
                         :added '(satisfies %keyword-list-p)
                         :updated '(satisfies %keyword-list-p)
                         :total '(integer 0 *))
                (unless (%present-p result :reloaded)
                  (%protocol-error channel "Missing :RELOADED in reload-manifests reply"))
                (unless (%present-p result :total)
                  (%protocol-error channel "Missing :TOTAL in reload-manifests reply"))
                result))))

(defmethod invoke-os-restart ((backend cl-init-backend) fault-id restart)
  (check-type fault-id (integer 1 *))
  (check-type restart keyword)
  (%request backend :invoke-restart (list :fault-id fault-id :restart restart)
            (lambda (channel result)
              (%fields channel result :fault-id (list 'eql fault-id)
                       :action (list 'eql restart) :service '(and symbol (not null))
                       :state 'keyword))))

(defmethod request-os-power ((backend cl-init-backend) action)
  ;; In v0 a NIL action silently defaults to :STOP on the server.
  ;; PID 1 accepts :suspend as a shutdown action and falls through to power-off.
  (when (member action '(:suspend :hibernate :freeze :hybrid-sleep))
    (%unsupported backend :power-suspend))
  (check-type action (member :stop :reboot :poweroff :halt))
  (%request backend :system-power (list :action action)
            (lambda (channel result)
              (%fields channel result :accepted '(eql t) :action (list 'eql action)))))

;;; Generations. A slot or id that is not a safe slug is refused here, with the
;;; error type cl-init itself would report, before anything is sent.

(defun %invalid-slug (backend operation kind value)
  (error 'os-backend-error :backend backend :operation operation
                           :type :invalid-generation-slug
                           :message (format nil "Invalid generation ~A: ~S" kind value)))

(defun %wire-slot (backend operation slot)
  (or (%slot-keyword slot) (%invalid-slug backend operation "slot" slot)))

(defun %wire-id (backend operation id)
  (if (%slug-p id) id (%invalid-slug backend operation "id" id)))

(defmethod list-os-generations ((backend cl-init-backend) &key slot)
  (let ((slot (and slot (%wire-slot backend :list-generations slot))))
    (%request backend :list-generations (list :slot slot)
              (%records (if slot (%generation-of slot) #'%generation)))))

(defmethod activate-os-generation ((backend cl-init-backend) slot id
                                   &key (trial t) grace-seconds max-trial-failures)
  (check-type grace-seconds (or null (real (0))))
  (check-type max-trial-failures (or null (integer 1 *)))
  (let ((slot (%wire-slot backend :activate-generation slot))
        (id (%wire-id backend :activate-generation id)))
    (%request backend :activate-generation
              (list :slot slot :id id :trial (and trial t) :grace-seconds grace-seconds
                    :max-trial-failures max-trial-failures)
              (lambda (channel data)
                (let ((generation (funcall (%generation-of slot id) channel data)))
                  ;; A trial of the known-good generation is not a trial.
                  (unless (and (os-generation-active-p generation)
                               (or trial (not (os-generation-trial-p generation))))
                    (%protocol-error channel "Generation was not activated as requested"))
                  generation)))))

(defmethod rollback-os-generation ((backend cl-init-backend) slot &key id)
  (let ((slot (%wire-slot backend :rollback-generation slot))
        (id (and id (%wire-id backend :rollback-generation id))))
    (%request backend :rollback-generation (list :slot slot :id id)
              (lambda (channel result)
                (%fields channel result :slot (list 'eql slot) :from '(or null string)
                         :to '(satisfies %slug-p) :rolled-back '(eql t))
                (when (and id (string/= id (getf result :to)))
                  (%protocol-error channel "Rolled back to a different generation"))
                result))))

(defmethod confirm-os-generation-healthy ((backend cl-init-backend) slot)
  (let ((slot (%wire-slot backend :confirm-generation-healthy slot)))
    (%request backend :confirm-generation-healthy (list :slot slot)
              (lambda (channel data)
                (let ((generation (funcall (%generation-of slot) channel data)))
                  (unless (and (os-generation-active-p generation)
                               (os-generation-known-good-p generation)
                               (not (os-generation-trial-p generation)))
                    (%protocol-error channel "Generation was not promoted"))
                  generation)))))

(defclass cl-init-event-stream (os-event-stream)
  ((channel :initarg :channel :reader event-channel)
   (topics :initarg :topics :reader event-topics)))

(defmethod open-os-event-stream ((backend cl-init-backend)
                                 &key (topics '(:service :log :uevent)))
  (unless (and (consp topics) (%proper-list-p topics)
               (subsetp topics '(:service :log :uevent :generation)))
    (error 'os-backend-error :backend backend :operation :subscribe-events
                             :type :invalid-topics
                             :message "Expected service, log, uevent or generation topics"))
  (%request backend :subscribe-events (list :topics topics)
            (lambda (channel result)
              (%fields channel result :subscribed '(satisfies %symbol-list-p))
              (unless (equal topics (getf result :subscribed))
                (%protocol-error channel "Subscription acknowledgement does not match topics"))
              (setf (channel-operation channel) :read-event)
              (make-instance 'cl-init-event-stream :channel channel
                             :topics (getf result :subscribed)))))

(defmethod read-os-event ((stream cl-init-event-stream) &key (timeout-seconds 0))
  (check-type timeout-seconds (real 0 *))
  (let ((channel (event-channel stream))
        (deadline (when (plusp timeout-seconds) (%deadline timeout-seconds))))
    ;; After a framing error the next byte may still be part of the bad line.
    (handler-case
        (with-socket-errors (channel)
          (let ((bytes (%read-frame channel deadline)))
            (when bytes
              (let ((event (%parse-frame channel bytes)))
                (%fields channel event :event 'keyword :timestamp 'integer
                         :topic (cons 'member (event-topics stream)) :data '(satisfies %plist-p))
                (unless (%present-p event :data)
                  (%protocol-error channel "Missing event data"))
                event))))
      (os-backend-error (failure)
        (%close-channel channel)
        (error failure)))))

(defmethod close-os-event-stream ((stream cl-init-event-stream))
  (let ((channel (event-channel stream)))
    (with-socket-errors (channel) (%close-channel channel))))
