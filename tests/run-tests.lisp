(require :asdf)

(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))
(asdf:load-system "cl-lblm")

(defpackage #:cl-lblm-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defmacro check (desc form)
  `(if ,form
       (progn (incf *pass*) (format t "  [PASS] ~A~%" ,desc))
       (progn (incf *fail*) (format t "  [FAIL] ~A~%" ,desc))))

(defmacro signals (type form)
  `(handler-case (progn ,form nil)
     (,type (condition) condition)))

(defun wait-until (predicate &optional (seconds 4))
  (let ((deadline (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (loop for value = (funcall predicate)
          when value return value
          until (>= (get-internal-real-time) deadline)
          do (sleep 0.02))))

(format t "~&Running cl-lblm test suite...~%")

;; 1. Live linux-host backend reads real /proc/mounts and /sys/class/net
(let* ((backend (make-linux-host-backend))
       (mounts (list-os-mounts backend))
       (links  (list-os-network-links backend))
       (root-m (inspect-os-object backend :mount "/"))
       (lo     (inspect-os-object backend :network-link "lo")))
  (check "linux-host backend reports expected capabilities"
         (and (member :mounts (backend-capabilities backend))
              (member :network-links (backend-capabilities backend))))
  (check "linux-host reads live /proc/mounts"
         (and (> (length mounts) 0)
              (typep (first mounts) 'os-mount)))
  (check "linux-host inspects root mount /"
         (and root-m (string= (os-mount-target root-m) "/")))
  (check "linux-host reads live /sys/class/net and finds loopback"
         (and (> (length links) 0)
              lo
              (string= (os-network-link-name lo) "lo")))
  (check "read-only backend exposes no pending faults and rejects control"
         (and (null (list-os-faults backend))
              (signals os-backend-error (start-os-service backend :probe))
              (signals os-backend-error (request-os-power backend :stop))
              (signals os-backend-error (open-os-event-stream backend)))))

;; 2. cl-init client backend shape
(let ((client (make-cl-init-backend)))
  (check "cl-lblm loads independently of the cl-init package" (null (find-package :cl-init)))
  (check "cl-init backend defaults to /run/cl-init/control.sock"
         (string= (cl-init-socket-path client) "/run/cl-init/control.sock"))
  (check "cl-init backend advertises generation rollback & restarts"
         (and (member :generations (backend-capabilities client))
              (member :restarts (backend-capabilities client)))))

;; 3. Foreign guest app containment descriptors (Pillar 4)
(clear-foreign-guests)
(define-foreign-guest :firefox
  :runtime :flatpak
  :command '("flatpak" "run" "org.mozilla.firefox")
  :wayland-p t
  :network-p t
  :shared-paths '("~/Downloads"))

(let ((ff (find-foreign-guest :firefox)))
  (check "define-foreign-guest registers browser guest"
         (and ff
              (eq (guest-runtime ff) :flatpak)
              (guest-wayland-p ff)
              (= (length (list-foreign-guests)) 1))))

;; 4. The sibling executable runs in unprivileged --serve mode. No supervisor
;; code is loaded in the test image. Keep all fixtures in a private directory.

(defun write-manifest (path directory)
  (with-open-file (out path :direction :output :if-exists :error :external-format :utf-8)
    (let ((*print-pretty* nil))
      (print `(:name :probe :autostart nil :restart-policy :never :cgroup ,directory
               :description "UTF-8 λ #.(data)"
               :command ("/bin/sh" "-c" "echo hello-from-probe; exec /bin/sleep 15")) out)
      (print `(:name :crasher :autostart nil :restart-policy :on-failure :cgroup ,directory
               :command ("/bin/sh" "-c" "exit 42")
               :max-restarts 1 :backoff-seconds 0.02) out))))

(defun test-live-services (backend)
  (let* ((services (list-os-services backend))
         (probe (find :probe services :key #'os-service-name)))
    (check "list-services returns stopped service snapshots with metadata"
           (and (= 2 (length services)) (typep probe 'os-service)
                (eq :stopped (os-service-state probe))
                (eq :never (os-service-restart-policy probe))
                (string= "UTF-8 λ #.(data)" (os-service-description probe))
                (stringp (os-service-cgroup probe))
                (listp (os-service-cgroup-stats probe)))))
  (let ((failure (signals os-remote-error (inspect-os-object backend :service 'absent))))
    (check "remote errors retain their type, message, operation and restarts"
           (and failure (eq backend (os-error-backend failure))
                (eq :inspect-object (os-error-operation failure))
                (eq :service-not-found (os-error-type failure))
                (search "ABSENT" (os-error-message failure))
                (null (os-error-restarts failure)))))
  (let ((stream (open-os-event-stream backend :topics '(:service)))
        (log-stream (open-os-event-stream backend :topics '(:log))))
    (unwind-protect
         (progn
           (check "idle subscriptions support polling and bounded waits"
                  (and (null (read-os-event stream))
                       (null (read-os-event stream :timeout-seconds 0.02))))
           (let ((started (start-os-service backend :probe)))
             (check "start-service returns a live PID"
                    (and (eq :running (os-service-state started))
                         (plusp (os-service-pid started))))
             (let ((first (read-os-event stream :timeout-seconds 2))
                   (second (read-os-event stream :timeout-seconds 2))
                   (log-ev (read-os-event log-stream :timeout-seconds 2)))
               (check "ordered async service transitions arrive on the subscription"
                      (and (eq :service (getf first :topic))
                           (eq :service-state-changed (getf first :event))
                           (eq :probe (getf (getf first :data) :name))
                           (eq :starting (getf (getf first :data) :to))
                           (eq :running (getf (getf second :data) :to))
                           (eql (os-service-pid started) (getf (getf second :data) :pid))))
               (check "live :log subscription streams :log-entry envelopes"
                      (and (eq :log (getf log-ev :topic))
                           (eq :log-entry (getf log-ev :event))
                           (stringp (getf (getf log-ev :data) :message)))))
             (check "recent-logs filters stdout and retains structured data"
                    (wait-until
                     (lambda ()
                       (let* ((logs (list-os-logs backend :limit 1 :subsystem :probe))
                              (record (first logs)))
                         (and (= 1 (length logs)) (typep record 'os-log-record)
                              (eq :probe (os-log-subsystem record))
                              (string= "hello-from-probe" (os-log-message record))
                              (eq :stdout (getf (os-log-data record) :stream)))))))
             (let ((restarted (restart-os-service backend :probe)))
               (check "restart-service replaces the running process"
                      (and (eq :running (os-service-state restarted))
                           (/= (os-service-pid started) (os-service-pid restarted)))))
             (check "stop-service clears the PID"
                    (let ((stopped (stop-os-service backend :probe)))
                      (and (eq :stopped (os-service-state stopped))
                           (null (os-service-pid stopped)))))))
      (close-os-event-stream log-stream)
      (close-os-event-stream stream))
    (close-os-event-stream stream)
    (check "closed subscriptions report disconnection"
           (signals os-connection-error (read-os-event stream)))))

(defun test-live-faults (backend)
  (start-os-service backend :crasher)
  (let ((fault (wait-until (lambda () (find :crasher (list-os-faults backend)
                                            :key #'os-fault-service)))))
    (check "crash loop produces a pending fault and interactive restarts"
           (and (typep fault 'os-fault) (eql 42 (os-fault-exit-code fault))
                (eq :exit-nonzero (os-fault-reason fault))
                (member :disable-service (os-fault-restarts fault))))
    (when fault
      (let* ((id (os-fault-id fault))
             (inspected (inspect-os-object backend :fault id))
             (service (inspect-os-object backend :service :crasher)))
        (check "inspection distinguishes a pending fault from the last failure"
               (and (= id (os-fault-id inspected))
                    (eq :failed (os-service-state service))
                    (= 1 (os-service-restart-count service))
                    (eql 42 (getf (os-service-last-fault service) :exit-code))))
        (check "invoke-restart disables the service and removes the fault"
               (and (eq :disabled (getf (invoke-os-restart backend id :disable-service) :state))
                    (null (list-os-faults backend))
                    (eq :disabled (os-service-state
                                   (inspect-os-object backend :service :crasher)))))))))

(defun stop-test-process (process)
  (when (sb-ext:process-alive-p process)
    (sb-ext:process-kill process sb-posix:sigterm)
    (unless (wait-until (lambda () (not (sb-ext:process-alive-p process))))
      (sb-ext:process-kill process sb-posix:sigkill)))
  (sb-ext:process-wait process)
  (sb-ext:process-close process))

(defun test-live-backend (directory path)
  (let ((manifest (format nil "~A/services.lisp" directory))
        (backend (make-cl-init-backend :socket-path path))
        (process nil))
    (unwind-protect
         (progn
           (write-manifest manifest directory)
           (setf process
                 (sb-ext:run-program (truename "../lilac-init/build/cl-init")
                                     (list "--serve" "--socket" path "--manifest" manifest)
                                     :wait nil :input nil :output t :error :output))
           (let ((ping (wait-until
                        (lambda ()
                          (unless (sb-ext:process-alive-p process)
                            (error "cl-init exited before readiness"))
                          (handler-case (ping-os-backend backend)
                            (os-connection-error () nil))))))
             (check "ping identifies the spawned supervisor and v0 manifest"
                    (and (getf ping :pong) (eql 0 (getf ping :protocol-version))
                         (eql (sb-ext:process-pid process) (getf ping :pid))
                         (eql 2 (getf ping :service-count)))))
           (check "oversized replies fail at the configured byte limit"
                  (signals os-protocol-error
                           (ping-os-backend (make-cl-init-backend :socket-path path
                                                                  :max-response-bytes 16))))
           (test-live-services backend)
           (test-live-faults backend)
           (check "system-power :stop is acknowledged and exits cleanly"
                  (and (getf (request-os-power backend :stop) :accepted)
                       (wait-until (lambda () (not (sb-ext:process-alive-p process))))
                       (eql 0 (sb-ext:process-exit-code process)))))
      (when process (stop-test-process process))
      (when (probe-file manifest) (delete-file manifest)))))

;; 5. A local peer can split frames and send invalid data deliberately.
(defun call-with-reply (listener text request &optional after-reply)
  (let ((thread (sb-thread:make-thread
                 (lambda () (handler-case (funcall request) (error (c) (values nil c))))))
        (peer nil))
    (unwind-protect
         (progn
           (unless (sb-sys:wait-until-fd-usable
                    (sb-bsd-sockets:socket-file-descriptor listener) :input 2)
             (error "Test client did not connect"))
           (setf peer (sb-bsd-sockets:socket-accept listener))
           (let ((io (sb-bsd-sockets:socket-make-stream
                      peer :input t :output t :external-format :utf-8 :timeout 2)))
             (read-line io)
             (write-string text io)
             (finish-output io)
             (multiple-value-bind (result failure) (sb-thread:join-thread thread)
               (when failure (error failure))
               (if after-reply (funcall after-reply result io) result))))
      (when peer (sb-bsd-sockets:socket-close peer))
      (when (sb-thread:thread-alive-p thread)
        (sb-thread:join-thread thread :default nil)))))

(defun test-event-frames (stream io)
  (unwind-protect
       (progn
         (check "partial event survives poll and timeout"
                (and (null (read-os-event stream))
                     (null (read-os-event stream :timeout-seconds 0.02))))
         (format io " :timestamp 1 :data (:message \"λ\"))~%")
         (format io "(:event :kernel-uevent :topic :uevent :timestamp 2 ~
                     :data (:properties ((\"ACTION\" . \"add\"))))~%")
         (finish-output io)
         (let ((log (read-os-event stream :timeout-seconds 1))
               (device (read-os-event stream :timeout-seconds 1)))
           (check "fragmented log and queued uevent retain UTF-8 and dotted pairs"
                  (and (eq :log (getf log :topic))
                       (equal "λ" (getf (getf log :data) :message))
                       (eq :uevent (getf device :topic))
                       (equal '(("ACTION" . "add"))
                              (getf (getf device :data) :properties)))))
         (format io "(:event :wrong :topic :service :timestamp 3 :data nil)~%")
         (finish-output io)
         (check "events outside the subscription invalidate the stream"
                (and (signals os-protocol-error (read-os-event stream :timeout-seconds 1))
                     (signals os-connection-error (read-os-event stream)))))
    (close-os-event-stream stream)))

(defun test-wire-guards (path)
  (let ((listener (make-instance 'sb-bsd-sockets:local-socket :type :stream))
        (client (make-cl-init-backend :socket-path path :timeout-seconds 2)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-bind listener path)
           (sb-bsd-sockets:socket-listen listener 4)
           (dolist (line '("(:id 1 :ok t :result #.(list))"
                           "(:id 1 :ok t :result #1=(#1#))"
                           "(:id 2 :ok t :result nil)"
                           "(:id 1 :ok t)"
                           "(:id 1 :ok nil :error (:type :bad :message 42))"
                           "(:id 1 :ok t :ok nil :result nil)"
                           "(:id 1 :ok t :result nil) nil"
                           "(:id 1 :ok t :result ((:name :bad :state :running :pid -1)))"))
             (check (format nil "reject ~A" line)
                    (call-with-reply listener (format nil "~A~%" line)
                      (lambda () (signals os-protocol-error (list-os-services client))))))
           (check "subscription must acknowledge the requested topics"
                  (call-with-reply listener
                      (format nil "(:id 1 :ok t :result (:subscribed (:log)))~%")
                    (lambda () (signals os-protocol-error (open-os-event-stream client)))))
           (call-with-reply listener
               (format nil "(:id 1 :ok t :result (:subscribed (:log :uevent)))~%~
                            (:event :record :topic :log")
             (lambda () (open-os-event-stream client :topics '(:log :uevent)))
             #'test-event-frames)
           ;; Leave a connection queued without a responder.
           (let* ((short (make-cl-init-backend :socket-path path :timeout-seconds 0.05))
                  (failure (signals os-connection-error (ping-os-backend short))))
             (check "silent peer hits the request deadline"
                    (and failure (eq :timeout (os-error-type failure))))))
      (sb-bsd-sockets:socket-close listener))))

;; Unwind through all cleanup forms even under SBCL --non-interactive.
(handler-case
    (let* ((directory (sb-posix:mkdtemp "cl-lblm-test-XXXXXX"))
           (path (format nil "~A/control.sock" directory))
           (peer (format nil "~A/peer.sock" directory)))
      (unwind-protect
           (progn
             (check "missing socket signals a connection error"
                    (signals os-connection-error
                             (ping-os-backend (make-cl-init-backend :socket-path path))))
             (test-live-backend directory path)
             (test-wire-guards peer))
        (when (probe-file path) (delete-file path))
        (when (probe-file peer) (delete-file peer))
        (sb-posix:rmdir directory)))
  (error (c)
    (incf *fail*)
    (format *error-output* "~&  [FAIL] integration error: ~A~%" c)))

(format t "~&Results: ~D passed, ~D failed.~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
