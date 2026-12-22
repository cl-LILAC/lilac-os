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

(defun test-live-logd (init-backend)
  "Verify holistic lilac-logd ingesting live cl-init logs/events + app submissions + structured queries."
  (let* ((dir (format nil "/tmp/cl-lblm-logd-~D" (sb-posix:getpid)))
         (store-dir (format nil "~A/store" dir))
         (logd-sock (format nil "~A/logd.sock" dir))
         (srv (make-logd-server :socket-path logd-sock
                                :store-dir store-dir
                                :max-segment-bytes 4096
                                :max-segments 4
                                :init-socket-path (cl-init-socket-path init-backend)
                                :enable-init t
                                :enable-kmsg nil))
         (thread nil)
         (client (make-logd-backend :socket-path logd-sock :timeout-seconds 3.0)))
    (unwind-protect
         (progn
           (start-logd-server srv)
           (setf thread (sb-thread:make-thread (lambda () (run-logd srv :tick-seconds 0.01))
                                               :name "cl-lblm-test-logd"))
           (let ((ping (ping-os-backend client)))
             (check "logd-backend :ping reports live lilac-logd server"
                    (and (getf ping :pong)
                         (integerp (getf ping :total-entries)))))
           (check "lilac-logd connects to cl-init and ingests early-boot logs"
                  (wait-until
                   (lambda ()
                     (let ((rows (query-os-logs client :source :cl-init :limit 50)))
                       (> (length rows) 0)))
                   3.0))
           (let ((submitted (submit-os-log client :warn :generix
                                           (format nil "frame-budget-warning~%multiline-detail")
                                           :source :app
                                           :data '(:frame 42 :ms 18))))
             (check "submit-os-log stores structured app record with assigned :seq"
                    (and (typep submitted 'os-log-record)
                         (integerp (os-log-seq submitted))
                         (eq (os-log-source submitted) :app)
                         (eq (os-log-level submitted) :warn)
                         (eq (os-log-subsystem submitted) :generix))))
           (let ((filtered (query-os-logs client
                                          :source :app
                                          :min-level :warn
                                          :subsystem :generix
                                          :contains "budget"
                                          :data-key :frame
                                          :data-value 42)))
             (check "query-os-logs filters by source, min-level, subsystem, substring, and structured :data"
                    (and (= (length filtered) 1)
                         (string= (os-log-message (first filtered))
                                  "frame-budget-warning multiline-detail"))))
           (let ((stats (inspect-os-object client :stats nil)))
             (check "logd-backend :stats reports persisted segment count and disk bytes"
                    (and (integerp (getf stats :segments))
                         (>= (getf stats :segments) 1)
                         (plusp (getf stats :disk-bytes))))))
      (setf (logd-server-running-p srv) nil)
      (when (and thread (sb-thread:thread-alive-p thread))
        (ignore-errors (sb-thread:join-thread thread)))
      (ignore-errors (stop-logd-server srv))
      (ignore-errors (sb-ext:run-program "/bin/rm" (list "-rf" dir) :wait t)))))

;;; ===========================================================================
;;; Phase 3 Unit Tests: Persistent Rotating Log Store & /dev/kmsg Parser
;;; ===========================================================================

(let ((k1 (parse-kmsg-line (format nil "3,12,450100,-;ext4: mount error on vda2~%")))
      (k2 (parse-kmsg-line (format nil "6,13,450200,-;virtio_blk: ready~%")))
      (k3 (parse-kmsg-line (format nil "4,14,450300,-;thermal: high temp~%"))))
  (check "parse-kmsg-line maps kernel syslog severities to :error/:info/:warn"
         (and (eq (getf k1 :level) :error)
              (string= (getf k1 :message) "ext4: mount error on vda2")
              (eql (getf (getf k1 :data) :kmsg-seq) 12)
              (eq (getf k2 :level) :info)
              (eq (getf k3 :level) :warn))))

(let* ((dir (format nil "/tmp/cl-lblm-logstore-~D" (sb-posix:getpid)))
       (store (make-log-store :dir dir :max-segment-bytes 320 :max-segments 2 :memory-capacity 4)))
  (unwind-protect
       (progn
         (dotimes (i 12)
           (append-log-entry store
                             :source (if (evenp i) :cl-init :kernel)
                             :level (if (= i 10) :error :info)
                             :subsystem (if (evenp i) :service :kernel)
                             :message (format nil "structured-msg-~2,'0D" i)
                             :data (list :idx i)))
         (let ((stats (log-store-stats store)))
           (check "log-store rotates segments and prunes to max-segments bound"
                  (and (<= (getf stats :segments) 2)
                       (= (getf stats :total-entries) 12))))
         ;; Inject a corrupt trailing line into the latest segment and reload store from disk
         (let* ((segs (directory (pathname (format nil "~A/*.sexp" dir))))
                (last-seg (car (last (sort segs #'string< :key #'namestring)))))
           (with-open-file (out last-seg :direction :output :if-exists :append)
             (write-string "(:seq 999 :message \"truncated" out))
           (let* ((reloaded (make-log-store :dir dir :max-segment-bytes 320 :max-segments 2))
                  (errs (query-log-store reloaded :min-level :error :data-key :idx :data-value 10)))
             (check "log-store reloads cleanly after corrupt trailing line and preserves structured queries"
                    (and (> (log-store-total-entries reloaded) 0)
                         (= (length errs) 1)
                         (string= (getf (first errs) :message) "structured-msg-10"))))))
    (ignore-errors (sb-ext:run-program "/bin/rm" (list "-rf" dir) :wait t))))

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
                 (sb-ext:run-program
                  (or (let ((env (sb-ext:posix-getenv "LILAC_INIT")))
                        (and env (> (length env) 0)
                             (probe-file (format nil "~A/build/cl-init" (string-right-trim "/" env)))))
                      (probe-file "../lilac-init/build/cl-init")
                      (probe-file "../../lilac-init/build/cl-init")
                      (truename "../lilac-init/build/cl-init"))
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
           (test-live-logd backend)
           (check "system-power :stop is acknowledged and exits cleanly"
                  (and (getf (request-os-power backend :stop) :accepted)
                       (wait-until (lambda () (not (sb-ext:process-alive-p process))))
                       (eql 0 (sb-ext:process-exit-code process)))))
      (when process (stop-test-process process))
      (when (probe-file manifest) (delete-file manifest)))))

;; 5. A local peer can split frames and send invalid data deliberately.
(defvar *request* nil "The last request line a local peer received.")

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
             (setf *request* (read-line io))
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

;; 6. Generation operations against a local peer, which also shows what was sent.

(defun request-form ()
  (with-standard-io-syntax
    (let ((*read-eval* nil) (*package* (find-package :cl-lblm-tests)))
      (read-from-string *request*))))

(defun reply (result)
  (with-standard-io-syntax
    (let ((*print-readably* nil))
      (format nil "(:id 1 :ok t :result ~S)~%" result))))

(defun override (plist &rest overrides)
  (let ((plist (copy-list plist)))
    (loop for (key value) on overrides by #'cddr do (setf (getf plist key) value))
    plist))

(defun generation-plist (&rest overrides)
  "The trial generation gen-2 of slot :CORE as cl-init reports it, with OVERRIDES."
  (apply #'override
         '(:slot :core :id "gen-2" :command ("/usr/bin/sbcl" "--core" "2.core")
           :description "Second" :status :trial :active-p t :known-good-p nil :trial-p t
           :unhealthy-p nil :created-at 200 :metadata (:kind :candidate))
         overrides))

(defun known-good-plist (&rest overrides)
  (apply #'generation-plist :status :known-good :known-good-p t :trial-p nil overrides))

(defun service-plist (&rest overrides)
  (apply #'override
         '(:name :desk :state :running :pid 7 :dependencies nil :description "Desktop"
           :command ("/bin/true") :autostart t :cgroup nil :restart-policy :always
           :restart-count 0 :max-restarts 3 :exit-status nil)
         overrides))

(defun test-generation-requests (listener client)
  (let ((generations (call-with-reply listener
                         (reply (list (known-good-plist :id "gen-1" :active-p nil :description nil
                                                        :created-at nil :metadata nil)
                                      (generation-plist)))
                       (lambda () (list-os-generations client :slot "core")))))
    (check "list-os-generations asks for one slot and decodes OS-GENERATION objects"
           (and (equal '(:id 1 :op :list-generations :args (:slot :core)) (request-form))
                (= 2 (length generations))
                (every (lambda (generation) (typep generation 'os-generation)) generations)
                (destructuring-bind (first second) generations
                  (and (equal "gen-1" (os-generation-id first))
                       (eq :known-good (os-generation-status first))
                       (os-generation-known-good-p first)
                       (not (os-generation-active-p first))
                       (equal "" (os-generation-description first))
                       (null (os-generation-created-at first))
                       (null (os-generation-metadata first))
                       (eq :core (os-generation-slot second))
                       (equal "gen-2" (os-generation-id second))
                       (equal '("/usr/bin/sbcl" "--core" "2.core") (os-generation-command second))
                       (equal "Second" (os-generation-description second))
                       (eq :trial (os-generation-status second))
                       (os-generation-active-p second) (os-generation-trial-p second)
                       (not (os-generation-known-good-p second))
                       (not (os-generation-unhealthy-p second))
                       (eql 200 (os-generation-created-at second))
                       (equal '(:kind :candidate) (os-generation-metadata second)))))))
  (let ((generations (call-with-reply listener
                         (reply (list (generation-plist)
                                      (generation-plist :slot :desk :status :unhealthy
                                                        :active-p nil :trial-p nil
                                                        :unhealthy-p t)))
                       (lambda () (list-os-generations client)))))
    (check "list-os-generations without a slot lists every slot"
           (and (equal '(:id 1 :op :list-generations :args (:slot nil)) (request-form))
                (equal '(:core :desk) (mapcar #'os-generation-slot generations))
                (os-generation-unhealthy-p (second generations)))))
  (let ((generation (call-with-reply listener (reply (generation-plist))
                      (lambda () (activate-os-generation client 'core "gen-2" :grace-seconds 20
                                                         :max-trial-failures 3)))))
    (check "activate-os-generation sends its trial policy and returns the trial generation"
           (and (equal '(:id 1 :op :activate-generation
                         :args (:slot :core :id "gen-2" :trial t :grace-seconds 20
                                :max-trial-failures 3))
                       (request-form))
                (equal "gen-2" (os-generation-id generation))
                (eq :trial (os-generation-status generation))
                (os-generation-active-p generation))))
  (let ((generation (call-with-reply listener (reply (known-good-plist))
                      (lambda () (activate-os-generation client :core "gen-2" :trial nil)))))
    (check "activate-os-generation can skip the trial"
           (and (equal '(:slot :core :id "gen-2" :trial nil :grace-seconds nil
                         :max-trial-failures nil)
                       (getf (request-form) :args))
                (not (os-generation-trial-p generation))
                (os-generation-known-good-p generation))))
  (let ((transition '(:slot :core :from "gen-2" :to "gen-1" :rolled-back t)))
    (check "rollback-os-generation returns to known-good and reports the transition"
           (and (equal transition
                       (call-with-reply listener (reply transition)
                         (lambda () (rollback-os-generation client :core))))
                (equal '(:id 1 :op :rollback-generation :args (:slot :core :id nil))
                       (request-form))))
    (check "rollback-os-generation can name its target"
           (and (equal "gen-1"
                       (getf (call-with-reply listener (reply transition)
                               (lambda () (rollback-os-generation client :core :id "gen-1")))
                             :to))
                (equal '(:slot :core :id "gen-1") (getf (request-form) :args)))))
  (let ((generation (call-with-reply listener (reply (known-good-plist))
                      (lambda () (confirm-os-generation-healthy client :core)))))
    (check "confirm-os-generation-healthy returns the promoted generation"
           (and (equal '(:id 1 :op :confirm-generation-healthy :args (:slot :core))
                       (request-form))
                (eq :known-good (os-generation-status generation))
                (os-generation-known-good-p generation)
                (os-generation-active-p generation))))
  (let ((failure (call-with-reply listener
                     (format nil "(:id 1 :ok nil :error (:type :generation-not-found ~
                                  :message \"No generation gen-9 in slot :CORE\" :restarts nil))~%")
                   (lambda () (signals os-remote-error
                                       (activate-os-generation client :core "gen-9"))))))
    (check "generation errors from the supervisor keep their type and operation"
           (and failure (eq :generation-not-found (os-error-type failure))
                (eq :activate-generation (os-error-operation failure))
                (search "gen-9" (os-error-message failure))))))

(defun test-generation-rejections (listener client path)
  (flet ((rejected (description result request)
           (check (format nil "reject generation reply: ~A" description)
                  (call-with-reply listener (reply result)
                    (lambda () (signals os-protocol-error (funcall request))))))
         (list-core () (list-os-generations client :slot :core))
         (activate (&rest options)
           (lambda () (apply #'activate-os-generation client :core "gen-2" options)))
         (rollback (&rest options)
           (lambda () (apply #'rollback-os-generation client :core options))))
    (loop for (description plist)
            in `(("missing :id" ,(let ((plist (generation-plist))) (remf plist :id) plist))
                 ("id that climbs out of the slot" ,(generation-plist :id "../gen-2"))
                 ("id with a path separator" ,(generation-plist :id "core/gen-2"))
                 ("slot that is not a keyword" ,(generation-plist :slot "core"))
                 ("slot that is not a safe slug" ,(generation-plist :slot :|../CORE|))
                 ("command with a non-string" ,(generation-plist :command '("/bin/sh" 1)))
                 ("empty command" ,(generation-plist :command nil))
                 ("unknown status" ,(generation-plist :status :bogus))
                 ("status contradicting its flag" ,(generation-plist :status :known-good))
                 ("flag that is not a boolean" ,(generation-plist :active-p 1))
                 ("created-at that is not an integer" ,(generation-plist :created-at "now"))
                 ("metadata that is not a plist" ,(generation-plist :metadata '(:kind)))
                 ("duplicate keys" ,(append (generation-plist) '(:id "gen-3")))
                 ("record that is not a plist" (1 2 3))
                 ("generation of another slot" ,(generation-plist :slot :desk)))
          do (rejected description (list plist) #'list-core))
    (rejected "result that is not a list" 42 #'list-core)
    (rejected "activation of another id" (generation-plist :id "gen-3") (activate))
    (rejected "activation that left it inactive" (generation-plist :active-p nil) (activate))
    (rejected "trial when none was requested" (generation-plist) (activate :trial nil))
    (rejected "promotion still on trial" (generation-plist)
              (lambda () (confirm-os-generation-healthy client :core)))
    (rejected "rollback that did not happen"
              '(:slot :core :from "gen-2" :to "gen-1" :rolled-back nil) (rollback))
    (rejected "rollback of another slot"
              '(:slot :desk :from "gen-2" :to "gen-1" :rolled-back t) (rollback))
    (rejected "rollback to an unsafe id"
              '(:slot :core :from "gen-2" :to "../gen-1" :rolled-back t) (rollback))
    (rejected "rollback to another id than requested"
              '(:slot :core :from "gen-2" :to "gen-1" :rolled-back t) (rollback :id "gen-0")))
  ;; Nothing listens here: reaching the socket would be a :SOCKET-ERROR instead.
  (let ((offline (make-cl-init-backend :socket-path (format nil "~A.absent" path))))
    (check "unsafe slots and ids are refused before anything is sent"
           (every (lambda (request)
                    (let ((failure (signals os-backend-error (funcall request))))
                      (and failure (eq :invalid-generation-slug (os-error-type failure)))))
                  (list (lambda () (list-os-generations offline :slot "../core"))
                        (lambda () (activate-os-generation offline :core "../gen-2"))
                        (lambda () (activate-os-generation offline "a/b" "gen-2"))
                        (lambda () (activate-os-generation offline :core ""))
                        (lambda () (rollback-os-generation offline :core :id ".."))
                        (lambda () (rollback-os-generation offline nil))
                        (lambda () (confirm-os-generation-healthy offline "")))))))

(defun test-generation-events (listener client)
  (call-with-reply listener
      (format nil "(:id 1 :ok t :result (:subscribed (:service :generation)))~%~
                   (:event :generation-activated :topic :generation :timestamp 10 ~
                    :data (:slot :core :id \"gen-2\" :trial-p t))~%~
                   (:event :generation-rolled-back :topic :generation :timestamp 11 ~
                    :data (:slot :core :from \"gen-2\" :to \"gen-1\" :reason :exit-nonzero))~%~
                   (:event :generation-promoted :topic :generation :timestamp 12 ~
                    :data (:slot :core :id \"gen-1\" :reason :explicit-confirm))~%")
    (lambda () (open-os-event-stream client :topics '(:service :generation)))
    (lambda (stream io)
      (declare (ignore io))
      (unwind-protect
           (let ((events (loop repeat 3 collect (read-os-event stream :timeout-seconds 1))))
             (check "open-os-event-stream subscribes to the :generation topic"
                    (equal '(:id 1 :op :subscribe-events :args (:topics (:service :generation)))
                           (request-form)))
             (check "generation events arrive in order with their data"
                    (and (equal '(:generation-activated :generation-rolled-back
                                  :generation-promoted)
                                (mapcar (lambda (event) (getf event :event)) events))
                         (every (lambda (event) (eq :generation (getf event :topic))) events)
                         (equal '(:slot :core :id "gen-2" :trial-p t)
                                (getf (first events) :data))
                         (equal '(:slot :core :from "gen-2" :to "gen-1" :reason :exit-nonzero)
                                (getf (second events) :data))
                         (eq :explicit-confirm (getf (getf (third events) :data) :reason))
                         (null (read-os-event stream)))))
        (close-os-event-stream stream))))
  (call-with-reply listener
      (format nil "(:id 1 :ok t :result (:subscribed (:service :log :uevent)))~%~
                   (:event :generation-activated :topic :generation :timestamp 1 ~
                    :data (:slot :core :id \"gen-2\" :trial-p t))~%")
    (lambda () (open-os-event-stream client))
    (lambda (stream io)
      (declare (ignore io))
      (unwind-protect
           (check "the default subscription does not include generation events"
                  (signals os-protocol-error (read-os-event stream :timeout-seconds 1)))
        (close-os-event-stream stream))))
  (check "unknown topics are still refused next to :generation"
         (let ((failure (signals os-backend-error
                                 (open-os-event-stream client :topics '(:generation :bogus)))))
           (and failure (eq :invalid-topics (os-error-type failure))))))

(defun test-generation-service-fields (listener client)
  (let ((services (call-with-reply listener
                      (reply (list (service-plist :generation-slot :core
                                                  :active-generation "gen-2")
                                   (service-plist :name :plain)))
                    (lambda () (list-os-services client)))))
    (check "service snapshots expose their generation slot and active generation"
           (destructuring-bind (managed plain) services
             (and (eq :core (os-service-generation-slot managed))
                  (equal "gen-2" (os-service-active-generation managed))
                  (null (os-service-generation-slot plain))
                  (null (os-service-active-generation plain))))))
  (loop for (description plist)
          in `(("active generation that is not a string" ,(service-plist :active-generation 42))
               ("generation slot that is not a symbol" ,(service-plist :generation-slot "core")))
        do (check (format nil "reject service reply: ~A" description)
                  (call-with-reply listener (reply (list plist))
                    (lambda () (signals os-protocol-error (list-os-services client)))))))

(defun test-generation-wire (path)
  (let ((backend (make-linux-host-backend)))
    (check "backends without generations list none and reject generation control"
           (and (null (list-os-generations backend))
                (null (list-os-generations backend :slot :core))
                (every (lambda (request)
                         (let ((failure (signals os-backend-error (funcall request))))
                           (and failure (eq :unsupported-operation (os-error-type failure)))))
                       (list (lambda () (activate-os-generation backend :core "gen-1"))
                             (lambda () (rollback-os-generation backend :core))
                             (lambda () (confirm-os-generation-healthy backend :core)))))))
  (let ((listener (make-instance 'sb-bsd-sockets:local-socket :type :stream))
        (client (make-cl-init-backend :socket-path path :timeout-seconds 2)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-bind listener path)
           (sb-bsd-sockets:socket-listen listener 4)
           (test-generation-requests listener client)
           (test-generation-rejections listener client path)
           (test-generation-events listener client)
           (test-generation-service-fields listener client))
      (sb-bsd-sockets:socket-close listener))))

;; 7. Generation authoring works on plain files, with no supervisor involved.

(defvar *evaluated* nil "Set by #. forms planted in files that must only be read as data.")

(defun file-form (path)
  (with-open-file (in path :external-format :utf-8)
    (with-standard-io-syntax
      (let ((*read-eval* nil)) (read in)))))

(defun write-text (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out)))

(defun entries (directory)
  "Sorted names of everything directly inside DIRECTORY."
  (sort (mapcar (lambda (pathname)
                  (let ((name (string-right-trim "/" (namestring pathname))))
                    (subseq name (1+ (position #\/ name :from-end t)))))
                (directory (format nil "~A/*.*" directory) :resolve-symlinks nil))
        #'string<))

(defun all-signal-generation-error (function values)
  (every (lambda (value) (signals os-generation-error (funcall function value))) values))

(defun test-generation-staging (root)
  (let* ((slot (format nil "~A/core" root))
         (state (format nil "~A/state.sexp" slot))
         (command '("/usr/bin/sbcl" "--core" "/var/lib/lilac/cores/1.core"))
         (first (stage-os-generation :core "gen-1" command :root root :created-at 100
                                     :description "First λ core"
                                     :metadata '(:kind :baseline :size 42 :tags ("a" "b")))))
    (check "stage-os-generation writes a pure-data descriptor"
           (equal `(:id "gen-1" :command ,command :description "First λ core" :created-at 100
                    :metadata (:kind :baseline :size 42 :tags ("a" "b")))
                  (file-form (format nil "~A/gen-1/generation.sexp" slot))))
    (check "the first generation staged in a slot initialises its state"
           (and (equal '(:slot :core :active "gen-1" :known-good "gen-1" :trial nil
                         :trial-failures 0 :max-trial-failures 2 :grace-seconds 15.0
                         :unhealthy nil)
                       (file-form state))
                (typep first 'os-generation) (eq :core (os-generation-slot first))
                (equal "gen-1" (os-generation-id first))
                (eq :known-good (os-generation-status first))
                (os-generation-active-p first) (os-generation-known-good-p first)))
    (check "staging leaves no temporary files behind"
           (and (equal '("gen-1" "state.sexp") (entries slot))
                (equal '("generation.sexp") (entries (format nil "~A/gen-1" slot)))))
    (let ((second (stage-os-generation "CORE" "gen-2" '("/bin/true") :root root :created-at 200)))
      (check "later generations are only made available, and state is left alone"
             (and (eq :available (os-generation-status second))
                  (not (os-generation-active-p second))
                  (equal "gen-1" (getf (file-form state) :active))
                  (equal "gen-1" (getf (file-form state) :known-good)))))
    (let ((third (stage-os-generation 'core "gen-3" '("/bin/true") :root root :created-at 300
                                      :set-known-good t)))
      (check ":set-known-good makes the new generation active and known-good"
             (and (equal '(:slot :core :active "gen-3" :known-good "gen-3" :trial nil
                           :trial-failures 0 :max-trial-failures 2 :grace-seconds 15.0
                           :unhealthy nil)
                         (file-form state))
                  (eq :known-good (os-generation-status third))
                  (os-generation-active-p third))))
    (check "a staged generation is never overwritten"
           (and (signals os-generation-error
                         (stage-os-generation :core "gen-1" '("/bin/false") :root root))
                (equal command
                       (getf (file-form (format nil "~A/gen-1/generation.sexp" slot)) :command))))
    (check "ids that could leave the slot directory are rejected"
           (and (all-signal-generation-error
                 (lambda (id) (stage-os-generation :core id '("/bin/true") :root root))
                 (list "../evil" ".." "." "" "a/b" "a..b" "sp ace" "é" "gen~1"
                       (make-string 129 :initial-element #\a) nil :gen-9 42))
                (equal '("gen-1" "gen-2" "gen-3" "state.sexp") (entries slot))
                (equal '("core") (entries root))))
    (check "slots that could leave the root are rejected by every operation"
           (and (every
                 (lambda (slot)
                   (and (signals os-generation-error
                                 (stage-os-generation slot "gen-9" '("/bin/true") :root root))
                        (signals os-generation-error (read-staged-generations slot :root root))
                        (signals os-generation-error (prune-os-generations slot :root root))))
                 (list "../core" ".." "" "a/b" "core/" :|a/b| :|..| nil 42))
                (equal '("core") (entries root))))
    (check "commands and metadata must be plain data"
           (and (all-signal-generation-error
                 (lambda (command) (stage-os-generation :core "gen-9" command :root root))
                 (list nil '("") '("/bin/sh" 1) "/bin/sh" '("/bin/sh" . "-c")))
                (all-signal-generation-error
                 (lambda (metadata)
                   (stage-os-generation :core "gen-9" '("/bin/true") :root root
                                                                     :metadata metadata))
                 (list '(:symbol private-to-this-package) '(:path #p"/x") '(not-a-keyword 1)
                       '(:odd) (let ((loop (list :self nil))) (setf (second loop) loop))))
                (equal '("gen-1" "gen-2" "gen-3" "state.sexp") (entries slot))))))

(defun test-generation-reading (root)
  (let* ((slot (format nil "~A/core" root))
         (state (format nil "~A/state.sexp" slot)))
    ;; As cl-init leaves it part-way through a trial, double-float included.
    (write-text state (format nil "(:slot :core :active \"gen-2\" :known-good \"gen-1\" ~
                                   :trial \"gen-2\" :trial-failures 1 :max-trial-failures 2 ~
                                   :grace-seconds 20.0d0 :unhealthy (\"gen-3\"))~%"))
    (multiple-value-bind (generations slot-state) (read-staged-generations :core :root root)
      (check "read-staged-generations reports each generation as cl-init would"
             (and (every (lambda (generation) (typep generation 'os-generation)) generations)
                  (equal '("gen-1" "gen-2" "gen-3") (mapcar #'os-generation-id generations))
                  (equal '(:known-good :trial :unhealthy)
                         (mapcar #'os-generation-status generations))
                  (equal '(nil t nil) (mapcar #'os-generation-active-p generations))
                  (equal '(t nil nil) (mapcar #'os-generation-known-good-p generations))
                  (equal '(nil t nil) (mapcar #'os-generation-trial-p generations))
                  (equal '(nil nil t) (mapcar #'os-generation-unhealthy-p generations))
                  (let ((first (first generations)))
                    (and (eq :core (os-generation-slot first))
                         (equal "/usr/bin/sbcl" (first (os-generation-command first)))
                         (equal "First λ core" (os-generation-description first))
                         (eql 100 (os-generation-created-at first))
                         (equal '("a" "b") (getf (os-generation-metadata first) :tags))))))
      (check "read-staged-generations also returns the slot state"
             (and (eq :core (getf slot-state :slot))
                  (equal "gen-2" (getf slot-state :active))
                  (equal "gen-1" (getf slot-state :known-good))
                  (equal "gen-2" (getf slot-state :trial))
                  (eql 1 (getf slot-state :trial-failures))
                  (= 20 (getf slot-state :grace-seconds))
                  (equal '("gen-3") (getf slot-state :unhealthy)))))
    (check "the default root is a special variable callers can rebind"
           (and (equal "/var/lib/lilac/generations" *default-generations-root*)
                (let ((*default-generations-root* root))
                  (= 3 (length (read-staged-generations :core))))))
    (check "a slot with nothing staged reads as empty, without state"
           (equal '(nil nil) (multiple-value-list (read-staged-generations :empty :root root))))
    ;; None of these is a generation cl-init would run.
    (loop for (id text)
            in '(("evil-1" "(:id \"evil-1\" :command (\"/bin/true\") :metadata #.(setf cl-lblm-tests::*evaluated* t))")
                 ("evil-2" "(:id \"evil-2\" :command #1=(\"/bin/true\" . #1#))")
                 ("evil-3" "(:id \"evil-3\" :command (\"/bin/sh\" 1))")
                 ("evil-4" "(:id \"evil-4\" :command (\"/bin/true\")")
                 ("evil-5" "(:id \"evil-5\" :command (\"/bin/true\") :created-at soon)")
                 ("evil-6" ""))
          do (write-text (format nil "~A/~A/generation.sexp" slot id) text))
    (ensure-directories-exist (format nil "~A/half-staged/" slot))
    (check "descriptors are read as data, and invalid ones are skipped"
           (and (equal '("gen-1" "gen-2" "gen-3")
                       (mapcar #'os-generation-id (read-staged-generations :core :root root)))
                (not *evaluated*)))
    (check "a state file that cannot be trusted is an error and is never evaluated"
           (and (all-signal-generation-error
                 (lambda (text)
                   (write-text state text)
                   (read-staged-generations :core :root root))
                 '("(:active #.(setf cl-lblm-tests::*evaluated* t))"
                   "(:active \"gen-1\" :active \"gen-2\")"
                   "(:active gen-1)"
                   "(:active \"gen-1\" :unhealthy \"gen-2\")"
                   "(:active \"gen-1\" :trial-failures -1)"
                   "(:active \"gen-1\""
                   "(:active . \"gen-1\")"
                   "42"
                   ""))
                (not *evaluated*)))))

(defun test-generation-pruning (root)
  (let* ((slot (format nil "~A/desk" root))
         (state (format nil "~A/state.sexp" slot))
         (outside (format nil "~A/outside/keep.txt" root))
         (pinned (format nil "(:slot :desk :active \"gen-3\" :known-good \"gen-1\" ~
                              :trial \"gen-2\" :trial-failures 0 :max-trial-failures 2 ~
                              :grace-seconds 15.0 :unhealthy nil)~%")))
    (loop for n from 1 to 6
          do (stage-os-generation :desk (format nil "gen-~D" n) '("/bin/true")
                                  :root root :created-at (* 10 n)))
    ;; gen-5 holds a nested file and a link out of the tree; neither target may go.
    (write-text outside "precious")
    (write-text (format nil "~A/gen-5/payload/desk.core" slot) "core image")
    (sb-posix:symlink (namestring (truename (format nil "~A/outside/" root)))
                      (format nil "~A/gen-5/link" slot))
    (ensure-directories-exist (format nil "~A/half-staged/" slot))
    (write-text (format nil "~A/gen-0~~pruning/generation.sexp" slot) "interrupted earlier")
    (write-text state pinned)
    (check "prune keeps the newest generations and returns the ids it removed"
           (and (equal '("gen-4") (prune-os-generations :desk :root root :keep 2))
                (equal '("gen-1" "gen-2" "gen-3" "gen-5" "gen-6" "half-staged" "state.sexp")
                       (entries slot))))
    (check "prune refuses a slot whose state is malformed or missing"
           (and (progn (write-text state "(:active \"gen-3\" :active \"gen-1\")")
                       (signals os-generation-error
                                (prune-os-generations :desk :root root :keep 0)))
                (progn (delete-file state)
                       (signals os-generation-error
                                (prune-os-generations :desk :root root :keep 0)))
                (equal '("gen-1" "gen-2" "gen-3" "gen-5" "gen-6" "half-staged")
                       (entries slot))))
    (write-text state pinned)
    (check "active, known-good and trial generations survive even :keep 0"
           (and (equal '("gen-5" "gen-6") (prune-os-generations :desk :root root :keep 0))
                (equal '("gen-1" "gen-2" "gen-3" "half-staged" "state.sexp") (entries slot))
                (equal '(:known-good :trial :available)
                       (mapcar #'os-generation-status
                               (read-staged-generations :desk :root root)))
                (null (prune-os-generations :desk :root root :keep 0))))
    (check "prune removes links without following them and leaves state untouched"
           (and (equal "precious" (with-open-file (in outside) (read-line in)))
                (equal (file-form state) (with-standard-io-syntax (read-from-string pinned)))))
    ;; Age is creation time, not id order. The slot's first generation is pinned.
    (loop for (id created-at) in '(("zeta" 1) ("alpha" 2) ("mid" 3) ("beta" 4) ("omega" 5))
          do (stage-os-generation :web id '("/bin/true") :root root :created-at created-at))
    (check "prune defaults to keeping three and orders by creation time"
           (and (equal '("alpha") (prune-os-generations :web :root root))
                (equal '("beta" "mid" "omega" "state.sexp" "zeta")
                       (entries (format nil "~A/web" root)))))
    (check "prune of a slot with nothing staged removes nothing"
           (null (prune-os-generations :empty :root root)))))

(defun test-generation-files (root)
  (test-generation-staging root)
  (test-generation-reading root)
  (test-generation-pruning root))

;; 8. Consolidated lilac-hostd, pluggable network provider, composite system backend & lilac-ctl.

(defclass mock-network-provider (network-provider)
  ((links   :initform (list (make-instance 'os-network-link
                                           :name "lo" :operstate :unknown
                                           :mac "00:00:00:00:00:00" :mtu 65536
                                           :ipv4-addresses '("127.0.0.1/8"))
                            (make-instance 'os-network-link
                                           :name "eth0" :operstate :down
                                           :mac "52:54:00:12:34:56" :mtu 1500))
            :accessor mock-links)
   (routes  :initform nil :accessor mock-routes)
   (dns     :initform (make-instance 'os-dns-config :nameservers '("10.0.2.3") :source :mock)
            :accessor mock-dns))
  (:default-initargs :name :mock-net :domain :network))

(defmethod provider-capabilities ((p mock-network-provider))
  '(:network-links :network-routes :network-dns :network-control :network-dhcp))

(defmethod provider-list-links ((p mock-network-provider))
  (mock-links p))

(defmethod provider-list-routes ((p mock-network-provider))
  (mock-routes p))

(defmethod provider-get-dns ((p mock-network-provider))
  (mock-dns p))

(defmethod provider-link-up ((p mock-network-provider) name)
  (let ((eth (find name (mock-links p) :key #'os-network-link-name :test #'string=)))
    (unless eth (error "Unknown link ~A" name))
    (setf (mock-links p)
          (mapcar (lambda (l)
                    (if (string= (os-network-link-name l) name)
                        (make-instance 'os-network-link
                                       :name name :operstate :up
                                       :mac (os-network-link-mac l) :mtu (os-network-link-mtu l)
                                       :ipv4-addresses (os-network-link-ipv4-addresses l))
                        l))
                  (mock-links p)))
    (find name (mock-links p) :key #'os-network-link-name :test #'string=)))

(defmethod provider-link-down ((p mock-network-provider) name)
  (setf (mock-links p)
        (mapcar (lambda (l)
                  (if (string= (os-network-link-name l) name)
                      (make-instance 'os-network-link
                                     :name name :operstate :down
                                     :mac (os-network-link-mac l) :mtu (os-network-link-mtu l))
                      l))
                (mock-links p)))
  (find name (mock-links p) :key #'os-network-link-name :test #'string=))

(defmethod provider-run-dhcp ((p mock-network-provider) name)
  (provider-link-up p name)
  (setf (mock-links p)
        (mapcar (lambda (l)
                  (if (string= (os-network-link-name l) name)
                      (make-instance 'os-network-link
                                     :name name :operstate :up
                                     :mac (os-network-link-mac l) :mtu (os-network-link-mtu l)
                                     :ipv4-addresses '("10.0.2.15/24"))
                      l))
                (mock-links p))
        (mock-routes p)
        (list (make-instance 'os-network-route
                             :destination "default" :gateway "10.0.2.2"
                             :device name :protocol "dhcp" :metric 100)))
  (list :ok t :interface name :ipv4 '("10.0.2.15/24") :gateway "10.0.2.2"))

(defmethod provider-set-dns ((p mock-network-provider) nameservers &key search-domains)
  (setf (mock-dns p)
        (make-instance 'os-dns-config :nameservers nameservers
                                      :search-domains search-domains
                                      :source :mock)))

;; Mock Gear-2 OS snapshot provider for live hostd <-> hostd-backend <-> system <-> lilac-ctl tests
(defclass mock-snapshot-provider (snapshot-provider)
  ((entries      :initform (list (list :id "os-001"
                                       :subvol "@root"
                                       :description "Initial LILAC OS installation"
                                       :created-at 1000
                                       :pinned nil
                                       :metadata '(:profile :minimal)))
                 :accessor mock-snap-entries)
   (active-id    :initform "os-001" :accessor mock-snap-active)
   (known-good   :initform "os-001" :accessor mock-snap-known-good)
   (trial-id     :initform nil      :accessor mock-snap-trial)
   (unhealthy    :initform nil      :accessor mock-snap-unhealthy)
   (next-ts      :initform 2000     :accessor mock-snap-next-ts))
  (:default-initargs :name :mock-snapshot :domain :snapshot))

(defmethod provider-capabilities ((p mock-snapshot-provider))
  '(:os-snapshots :os-snapshot-create :os-snapshot-delete
    :os-snapshot-activate :os-snapshot-rollback :os-snapshot-prune))

(defun %mock-snap->obj (p entry)
  (let* ((id (getf entry :id))
         (active-p (and (mock-snap-active p) (string= id (mock-snap-active p))))
         (known-good-p (and (mock-snap-known-good p) (string= id (mock-snap-known-good p))))
         (trial-p (and (mock-snap-trial p) (string= id (mock-snap-trial p))))
         (unhealthy-p (and (member id (mock-snap-unhealthy p) :test #'string=) t))
         (pinned-p (and (getf entry :pinned) t))
         (status (cond
                   (trial-p :trial)
                   (unhealthy-p :unhealthy)
                   (known-good-p :known-good)
                   (t :available))))
    (make-instance 'os-snapshot
                   :id id
                   :subvol (getf entry :subvol)
                   :status status
                   :active-p active-p
                   :known-good-p known-good-p
                   :trial-p trial-p
                   :unhealthy-p unhealthy-p
                   :pinned-p pinned-p
                   :description (or (getf entry :description) "")
                   :created-at (getf entry :created-at)
                   :metadata (getf entry :metadata))))

(defmethod provider-list-snapshots ((p mock-snapshot-provider))
  (sort (mapcar (lambda (e) (%mock-snap->obj p e)) (mock-snap-entries p))
        (lambda (a b)
          (let ((ta (or (os-snapshot-created-at a) 0))
                (tb (or (os-snapshot-created-at b) 0)))
            (or (< ta tb)
                (and (= ta tb) (string< (os-snapshot-id a) (os-snapshot-id b))))))))

(defmethod provider-create-snapshot ((p mock-snapshot-provider) id
                                     &key description source-subvol pinned)
  (declare (ignore source-subvol))
  (when (find id (mock-snap-entries p) :key (lambda (e) (getf e :id)) :test #'string=)
    (error "OS snapshot ~A already exists" id))
  (let ((entry (list :id id
                     :subvol (format nil "@snapshots/~A" id)
                     :description (or description "")
                     :created-at (incf (mock-snap-next-ts p) 10)
                     :pinned (not (null pinned))
                     :metadata nil)))
    (setf (mock-snap-entries p) (append (mock-snap-entries p) (list entry)))
    (%mock-snap->obj p entry)))

(defmethod provider-activate-snapshot ((p mock-snapshot-provider) id
                                       &key (trial t) (max-trial-boots 2))
  (declare (ignore max-trial-boots))
  (let ((entry (find id (mock-snap-entries p) :key (lambda (e) (getf e :id)) :test #'string=)))
    (unless entry
      (error "OS snapshot ~A not found" id))
    (setf (mock-snap-active p) id
          (mock-snap-trial p) (if trial id nil)
          (mock-snap-unhealthy p) (remove id (mock-snap-unhealthy p) :test #'string=))
    (unless trial
      (setf (mock-snap-known-good p) id))
    (%mock-snap->obj p entry)))

(defmethod provider-confirm-snapshot ((p mock-snapshot-provider))
  (let* ((id (mock-snap-active p))
         (entry (and id (find id (mock-snap-entries p)
                              :key (lambda (e) (getf e :id)) :test #'string=))))
    (unless entry
      (error "No active OS snapshot to confirm"))
    (setf (mock-snap-known-good p) id
          (mock-snap-trial p) nil
          (mock-snap-unhealthy p) (remove id (mock-snap-unhealthy p) :test #'string=))
    (%mock-snap->obj p entry)))

(defmethod provider-rollback-snapshot ((p mock-snapshot-provider) &key id)
  (let ((old (mock-snap-active p))
        (target (or id (mock-snap-known-good p))))
    (unless (and target
                 (find target (mock-snap-entries p)
                       :key (lambda (e) (getf e :id)) :test #'string=))
      (error "Rollback target ~A not found" target))
    (setf (mock-snap-active p) target
          (mock-snap-trial p) nil)
    (list :slot :os :from old :to target :rolled-back t)))

(defmethod provider-delete-snapshot ((p mock-snapshot-provider) id)
  (let ((entry (find id (mock-snap-entries p) :key (lambda (e) (getf e :id)) :test #'string=)))
    (unless entry
      (error "OS snapshot ~A not found" id))
    (when (or (and (mock-snap-active p) (string= id (mock-snap-active p)))
              (and (mock-snap-known-good p) (string= id (mock-snap-known-good p)))
              (and (mock-snap-trial p) (string= id (mock-snap-trial p)))
              (getf entry :pinned)
              (string= (getf entry :subvol) "@root"))
      (error "Refusing to delete protected OS snapshot ~A" id))
    (setf (mock-snap-entries p)
          (remove id (mock-snap-entries p) :key (lambda (e) (getf e :id)) :test #'string=)
          (mock-snap-unhealthy p)
          (remove id (mock-snap-unhealthy p) :test #'string=))
    (list :deleted t :id id)))

(defmethod provider-prune-snapshots ((p mock-snapshot-provider) &key (keep 5))
  (let* ((all (provider-list-snapshots p))
         (candidates (remove-if (lambda (s)
                                  (or (os-snapshot-active-p s)
                                      (os-snapshot-known-good-p s)
                                      (os-snapshot-trial-p s)
                                      (os-snapshot-pinned-p s)
                                      (string= (os-snapshot-subvol s) "@root")))
                                all))
         (newest-first (sort candidates
                             (lambda (a b)
                               (let ((ta (or (os-snapshot-created-at a) 0))
                                     (tb (or (os-snapshot-created-at b) 0)))
                                 (or (> ta tb)
                                     (and (= ta tb) (string> (os-snapshot-id a) (os-snapshot-id b))))))))
         (to-del (reverse (nthcdr keep newest-first)))
         (deleted nil))
    (dolist (s to-del)
      (provider-delete-snapshot p (os-snapshot-id s))
      (push (os-snapshot-id s) deleted))
    (nreverse deleted)))

(defun test-hostd-system-and-ctl (directory)
  ;; Pure network parser & validator checks
  (check "valid-interface-name-p accepts real interface names and rejects traversal/shell chars"
         (and (valid-interface-name-p "eth0")
              (valid-interface-name-p "enp0s3")
              (valid-interface-name-p "eth0.100")
              (not (valid-interface-name-p ""))
              (not (valid-interface-name-p ".."))
              (not (valid-interface-name-p "../eth0"))
              (not (valid-interface-name-p "-bad"))
              (not (valid-interface-name-p "eth0;id"))))
  (let ((addrs (parse-ip-addr-output
                (format nil "1: lo    inet 127.0.0.1/8 scope host lo~%~
                             2: enp0s3    inet 10.0.2.15/24 brd 10.0.2.255 scope global dynamic enp0s3~%~
                             2: enp0s3    inet6 fe80::1/64 scope link~%"))))
    (check "parse-ip-addr-output extracts IPv4 and IPv6 CIDRs per interface"
           (and (equal '("127.0.0.1/8") (getf (gethash "lo" addrs) :ipv4))
                (equal '("10.0.2.15/24") (getf (gethash "enp0s3" addrs) :ipv4))
                (equal '("fe80::1/64") (getf (gethash "enp0s3" addrs) :ipv6)))))
  (let ((routes (parse-ip-route-output
                 (format nil "default via 10.0.2.2 dev enp0s3 proto dhcp src 10.0.2.15 metric 100~%~
                              10.0.2.0/24 dev enp0s3 proto kernel scope link src 10.0.2.15~%"))))
    (check "parse-ip-route-output parses default gateway and link-scope subnet routes"
           (and (= 2 (length routes))
                (string= "default" (os-network-route-destination (first routes)))
                (string= "10.0.2.2" (os-network-route-gateway (first routes)))
                (string= "enp0s3" (os-network-route-device (first routes)))
                (eql 100 (os-network-route-metric (first routes)))
                (string= "10.0.2.0/24" (os-network-route-destination (second routes))))))
  (let* ((resolv-path (format nil "~A/resolv.conf" directory))
         (net-cfg-path (format nil "~A/network.sexp" directory))
         (evil-cfg-path (format nil "~A/evil-network.sexp" directory))
         (lp (make-linux-network-provider :resolv-conf-path resolv-path
                                          :config-path net-cfg-path
                                          :auto-dhcp nil)))
    (unwind-protect
         (progn
           (provider-set-dns lp '("1.1.1.1" "9.9.9.9") :search-domains '("watson.lan"))
           (let ((dns (provider-get-dns lp)))
             (check "linux-network-provider atomically writes and re-reads resolv.conf"
                    (and (equal '("1.1.1.1" "9.9.9.9") (os-dns-nameservers dns))
                         (equal '("watson.lan") (os-dns-search-domains dns)))))
           (write-text net-cfg-path
                       (format nil "; Static network config~%~
                                    (:mode :static :interface \"eth0\" :address \"10.42.0.10/24\" ~
                                     :gateway \"10.42.0.1\" :dns (\"1.1.1.1\") :search-domains (\"lilac.lan\"))~%"))
           (let ((cfg (cl-lblm::%read-network-config net-cfg-path))
                 (health (provider-health lp)))
             (check "linux-network-provider parses persistent static network.sexp cleanly"
                    (and (eq :static (getf cfg :mode))
                         (string= "eth0" (getf cfg :interface))
                         (string= "10.42.0.10/24" (getf cfg :address))
                         (string= "10.42.0.1" (getf cfg :gateway))
                         (equal '("1.1.1.1") (getf cfg :dns))
                         (equal '("lilac.lan") (getf cfg :search-domains))
                         (string= net-cfg-path (getf (getf health :details) :config-path)))))
           (setf *evaluated* nil)
           (write-text evil-cfg-path
                       "(:mode :static :interface #.(setf cl-lblm-tests::*evaluated* t))")
           (check "network.sexp reader rejects #.(...) read-eval and missing files safely"
                  (and (null (cl-lblm::%read-network-config evil-cfg-path))
                       (not *evaluated*)
                       (null (cl-lblm::%read-network-config (format nil "~A/absent.sexp" directory))))))
      (when (probe-file net-cfg-path) (delete-file net-cfg-path))
      (when (probe-file evil-cfg-path) (delete-file evil-cfg-path))))

  ;; btrfs-snapshot-provider pure ledger & default hostd-server registration checks
  (let* ((os-gens-dir (format nil "~A/os-generations" directory))
         (bp (make-btrfs-snapshot-provider :generations-dir os-gens-dir :root-device nil))
         (default-srv (make-hostd-server :socket-path (format nil "~A/default-unused.sock" directory)
                                         :auto-dhcp nil)))
    (unwind-protect
         (progn
           (check "default hostd-server registers both linux-network and btrfs-snapshot providers"
                  (let ((names (mapcar #'provider-name (list-registered-host-providers default-srv))))
                    (and (member :linux-network names)
                         (member :btrfs-snapshot names))))
           (check "btrfs-snapshot-provider health is always safe even without btrfs root"
                  (let ((h (provider-health bp)))
                    (and (getf h :healthy-p)
                         (listp (getf h :details)))))
           ;; Seed os-001 + os-002 descriptors & state.sexp on disk and verify pure ledger ops
           (write-text (format nil "~A/os-001/generation.sexp" os-gens-dir)
                       "(:id \"os-001\" :subvol \"@root\" :description \"Baseline\" :created-at 100 :pinned nil :metadata (:profile :minimal))")
           (write-text (format nil "~A/os-002/generation.sexp" os-gens-dir)
                       "(:id \"os-002\" :subvol \"@snapshots/os-002\" :description \"Upgrade\" :created-at 200 :pinned t :metadata nil)")
           (write-text (format nil "~A/state.sexp" os-gens-dir)
                       "(:slot :os :active \"os-001\" :known-good \"os-001\" :trial nil :trial-boot-attempts 0 :max-trial-boots 2 :unhealthy nil :last-rollback nil)")
           (let ((snaps (provider-list-snapshots bp)))
             (check "btrfs-snapshot-provider lists and hydrates os-generations from disk"
                    (and (= 2 (length snaps))
                         (equal '("os-001" "os-002") (mapcar #'os-snapshot-id snaps))
                         (os-snapshot-active-p (first snaps))
                         (os-snapshot-known-good-p (first snaps))
                         (os-snapshot-pinned-p (second snaps)))))
           (let ((act (provider-activate-snapshot bp "os-002" :trial t :max-trial-boots 3)))
             (check "btrfs-snapshot-provider activate writes trial state atomically"
                    (and (eq :trial (os-snapshot-status act))
                         (os-snapshot-active-p act)
                         (os-snapshot-trial-p act))))
           (let ((rb (provider-rollback-snapshot bp)))
             (check "btrfs-snapshot-provider rollback stages return to known-good"
                    (and (eq :os (getf rb :slot))
                         (string= "os-002" (getf rb :from))
                         (string= "os-001" (getf rb :to))
                         (getf rb :rolled-back))))
           (check "btrfs-snapshot-provider refuses deletion of active, pinned, or @root snapshots"
                  (and (signals error (provider-delete-snapshot bp "os-001"))
                       (signals error (provider-delete-snapshot bp "os-002")))))
      (when (probe-file os-gens-dir)
        (sb-ext:delete-directory (format nil "~A/" os-gens-dir) :recursive t))))

  ;; Live hostd-server <-> hostd-backend + lilac-system-backend + lilac-ctl (network + snapshots)
  (let* ((hostd-sock (format nil "~A/hostd.sock" directory))
         (missing-sock (format nil "~A/missing.sock" directory))
         (mock-net (make-instance 'mock-network-provider))
         (mock-snap (make-instance 'mock-snapshot-provider))
         (srv (make-hostd-server :socket-path hostd-sock :providers (list mock-net mock-snap)))
         (srv-thread nil))
    (unwind-protect
         (progn
           (start-hostd-server srv)
           (setf srv-thread (sb-thread:make-thread (lambda () (run-hostd srv))
                                                   :name "test-hostd"))
           (let ((hc (make-hostd-backend :socket-path hostd-sock :timeout-seconds 5.0)))
             (check "hostd-backend :ping reports live lilac-hostd with network and snapshot providers"
                    (let ((p (ping-os-backend hc)))
                      (and (getf p :pong) (equal '(:mock-net :mock-snapshot) (getf p :providers)))))
             (check "hostd-backend :list-providers reports registered mock network and snapshot providers"
                    (let ((provs (list-os-host-providers hc)))
                      (and (= 2 (length provs))
                           (find :network provs :key #'os-host-provider-domain)
                           (find :snapshot provs :key #'os-host-provider-domain)
                           (every #'os-host-provider-healthy-p provs))))
             (check "hostd-backend :net-dhcp configures link and route via pluggable provider"
                    (let ((res (request-os-network-dhcp hc "eth0"))
                          (links (list-os-network-links hc))
                          (routes (list-os-network-routes hc)))
                      (and (getf res :ok)
                           (equal '("10.0.2.15/24")
                                  (os-network-link-ipv4-addresses
                                   (find "eth0" links :key #'os-network-link-name :test #'string=)))
                           (= 1 (length routes))
                           (string= "10.0.2.2" (os-network-route-gateway (first routes))))))
             (check "hostd-backend :net-set-dns updates resolver config cleanly"
                    (let ((dns (set-os-dns hc '("8.8.8.8") :search-domains '("lilac.local"))))
                      (and (equal '("8.8.8.8") (os-dns-nameservers dns))
                           (equal '("lilac.local") (os-dns-search-domains dns)))))
             ;; Composite lilac-system-backend: offline init/logd + live hostd + linux-host fallback
             (let* ((sys (make-lilac-system-backend :init-socket-path missing-sock
                                                    :logd-socket-path missing-sock
                                                    :host-backend hc))
                    (p (ping-os-backend sys)))
               (check "lilac-system-backend composite ping degrades gracefully when init/logd offline"
                      (and (getf p :ok)
                           (null (getf (getf p :init) :ok))
                           (null (getf (getf p :logd) :ok))
                           (getf (getf p :host) :ok)))
               (check "lilac-system-backend routes mounts to fallback and network/providers to hostd"
                      (and (listp (list-os-mounts sys))
                           (= 2 (length (list-os-host-providers sys)))
                           (= 1 (length (list-os-network-routes sys)))))
               ;; Test offline hostd fallback to linux-host-backend for links
               (let ((sys-fb (make-lilac-system-backend :init-backend nil
                                                        :logd-backend nil
                                                        :host-backend (make-hostd-backend :socket-path missing-sock))))
                 (check "lilac-system-backend falls back to linux-host for links when hostd offline"
                        (not (null (find "lo" (list-os-network-links sys-fb)
                                         :key #'os-network-link-name :test #'string=)))))
               ;; Gear-2 OS Snapshot full lifecycle via lilac-system-backend & lilac-ctl os
               (check "unsafe OS snapshot IDs are refused client-side before hitting hostd"
                      (and (signals os-backend-error (create-os-snapshot sys "../evil"))
                           (signals os-backend-error (activate-os-snapshot sys "a/b"))
                           (signals os-backend-error (delete-os-snapshot sys ""))))
               (let ((init-snaps (list-os-snapshots sys)))
                 (check "list-os-snapshots returns initial os-001 through hostd -> system backend"
                        (and (= 1 (length init-snaps))
                             (typep (first init-snaps) 'os-snapshot)
                             (string= "os-001" (os-snapshot-id (first init-snaps)))
                             (os-snapshot-active-p (first init-snaps))
                             (os-snapshot-known-good-p (first init-snaps)))))
               ;; lilac-ctl os create (normal + pinned)
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys
                                          (parse-ctl-args '("--sexp" "os" "create" "os-002"
                                                            "--description" "Pre-upgrade"))
                                          :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os create creates snapshot and emits readable plist"
                            (and (zerop rc)
                                 (string= "os-002" (getf form :id))
                                 (string= "@snapshots/os-002" (getf form :subvol))
                                 (string= "Pre-upgrade" (getf form :description))
                                 (eq :available (getf form :status)))))))
               (create-os-snapshot sys "os-003" :description "Pinned release" :pinned t)
               (create-os-snapshot sys "os-004" :description "Scratch old")
               (create-os-snapshot sys "os-005" :description "Scratch newer")
               ;; lilac-ctl os activate (trial) -> rollback -> activate -> confirm
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys
                                          (parse-ctl-args '("--sexp" "os" "activate" "os-002" "--max-boots" "3"))
                                          :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os activate stages trial OS snapshot"
                            (and (zerop rc)
                                 (string= "os-002" (getf form :id))
                                 (getf form :active-p)
                                 (getf form :trial-p)
                                 (eq :trial (getf form :status)))))))
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("--sexp" "os" "rollback")) :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os rollback returns to known-good os-001"
                            (and (zerop rc)
                                 (eq :os (getf form :slot))
                                 (string= "os-002" (getf form :from))
                                 (string= "os-001" (getf form :to))
                                 (getf form :rolled-back))))))
               (activate-os-snapshot sys "os-002" :trial t)
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("--sexp" "os" "confirm")) :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os confirm promotes active trial snapshot to known-good"
                            (and (zerop rc)
                                 (string= "os-002" (getf form :id))
                                 (getf form :known-good-p)
                                 (not (getf form :trial-p))
                                 (eq :known-good (getf form :status)))))))
               ;; Refusal to delete active/known-good or pinned snapshot
               (check "delete-os-snapshot refuses active/known-good and pinned snapshots over RPC"
                      (and (signals os-remote-error (delete-os-snapshot sys "os-002"))
                           (signals os-remote-error (delete-os-snapshot sys "os-003"))
                           (signals os-remote-error (delete-os-snapshot sys "os-001"))))
               ;; Prune --keep 1 deletes os-004, retains os-001 (@root), os-002 (active/good), os-003 (pinned), os-005 (newest 1)
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("--sexp" "os" "prune" "--keep" "1")) :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os prune keeps active/known-good/pinned/@root + newest keep"
                            (and (zerop rc)
                                 (equal '("os-004") form)
                                 (equal '("os-001" "os-002" "os-003" "os-005")
                                        (mapcar #'os-snapshot-id (list-os-snapshots sys))))))))
               ;; Explicit delete of unpinned inactive os-005 via lilac-ctl
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("--sexp" "os" "delete" "os-005")) :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp os delete removes unpinned inactive snapshot"
                            (and (zerop rc)
                                 (getf form :deleted)
                                 (string= "os-005" (getf form :id)))))))
               ;; Human-readable lilac-ctl os list table
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("os" "list")) :stream out)
                   (declare (ignore res))
                   (let ((txt (get-output-stream-string out)))
                     (check "lilac-ctl os list renders human table with SUBVOL, STATUS, PINNED"
                            (and (zerop rc)
                                 (search "SUBVOL" txt)
                                 (search "os-002" txt)
                                 (search "@snapshots/os-003" txt))))))
               ;; lilac-ctl CLI parser & execution (human + --sexp)
               (let ((parsed (parse-ctl-args '("--sexp" "net" "links"))))
                 (check "parse-ctl-args parses global --sexp and net subcommand"
                        (and (getf parsed :sexp) (eq :net (getf parsed :command)))))
               (let* ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("--sexp" "net" "dns")) :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out))))
                     (check "lilac-ctl --sexp net dns emits valid readable s-expression plist"
                            (and (zerop rc)
                                 (equal '("8.8.8.8") (getf form :nameservers)))))))
               (let* ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("providers")) :stream out)
                   (declare (ignore res))
                   (check "lilac-ctl providers renders clean human table"
                          (and (zerop rc)
                               (search "NETWORK" (string-upcase (get-output-stream-string out)))))))
               (let* ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command sys (parse-ctl-args '("bogus-cmd")) :stream out)
                   (declare (ignore res))
                   (check "lilac-ctl returns exit code 2 on unknown command"
                          (= 2 rc)))))))
      (when (hostd-server-running-p srv)
        (setf (hostd-server-running-p srv) nil))
      (when (and srv-thread (sb-thread:thread-alive-p srv-thread))
        (ignore-errors (sb-thread:join-thread srv-thread)))
      (ignore-errors (stop-hostd-server srv))
      (when (probe-file hostd-sock) (ignore-errors (delete-file hostd-sock))))))

;; 9. Declarative install-spec.sexp validator, planner, and dry-run checks.
(defun test-install-spec-and-planner ()
  (let* ((spec (default-install-spec :disk "/dev/vdb" :hostname "lilac-box" :profile :desktop))
         (text (with-standard-io-syntax
                 (let ((*print-pretty* t) (*package* (find-package :cl-lblm)))
                   (format nil "; Comment allowed~%~S~%" spec))))
         (parsed (read-install-spec-string text)))
    (check "read-install-spec-string roundtrips default v1 spec with comments"
           (and (eql 1 (getf parsed :version))
                (string= "/dev/vdb" (getf (getf parsed :target) :disk))
                (eq :btrfs (getf (getf parsed :storage) :filesystem))))
    (check "read-install-spec-string rejects #.(...) read-eval injection and #1= cycles"
           (and (signals install-spec-error (read-install-spec-string "(:version #.(+ 1 0))"))
                (signals install-spec-error (read-install-spec-string "#1=(:version 1 . #1#)"))))
    (check "validate-install-spec rejects plaintext :password in :users"
           (let ((bad (copy-tree spec)))
             (setf (getf bad :users)
                   '((:name "alice" :uid 1000 :groups ("wheel") :shell "/bin/sh"
                      :password "secret" :auth (:method :dev-autologin))))
             (signals install-spec-error (validate-install-spec bad))))
    (check "validate-install-spec requires 4-way btrfs subvolume split"
           (let ((bad (copy-tree spec)))
             (setf (getf (getf bad :storage) :subvolumes)
                   '((:name "@root" :mount "/" :snapshot-with :os)))
             (signals install-spec-error (validate-install-spec bad))))
    (check "plan-install refuses to target a disk with mounted partitions"
           (signals install-error
                    (plan-install spec :mounted-sources '("/dev/vdb2" "/dev/vda1"))))
    (let ((plan (plan-install (default-install-spec :disk "/dev/nvme0n1" :hostname "reform-box")
                              :esp-partuuid "11111111-2222-4333-8444-555555555555"
                              :root-partuuid "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
                              :kernel-version "7.3.8-arch1-1"
                              :mounted-sources '("/dev/nvme0n10p1" "/dev/vda2"))))
      (check "plan-install computes nvme partitions, sfdisk GPT, fstab, and systemd-boot entry"
             (and (string= "/dev/nvme0n1p1" (getf plan :esp-dev))
                  (string= "/dev/nvme0n1p2" (getf plan :root-dev))
                  (search "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709" (getf plan :sfdisk-script))
                  (search "subvol=@lilac-generations" (getf plan :fstab-text))
                  (search "root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" (getf plan :boot-entry-text))
                  (search "rootfstype=btrfs" (getf plan :boot-entry-text))))
      (let* ((out (make-string-output-stream))
             (res (apply-install-plan plan :dry-run t :stream out)))
        (check "apply-install-plan :dry-run renders plan without touching disks"
               (and (getf res :ok)
                    (getf res :dry-run)
                    (search "/dev/nvme0n1" (get-output-stream-string out))))))
    ;; 9b. Bare-metal :hardware profile, microcode ordering, and target /etc config writer
    (let* ((hw-spec (default-install-spec :disk "/dev/nvme0n1" :hostname "z13-lilac" :profile :hardware))
           (hw-plan (plan-install hw-spec
                                  :esp-partuuid "22222222-3333-4444-8555-666666666666"
                                  :root-partuuid "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
                                  :kernel-version "7.3.8-arch1-1"
                                  :ucode-initrds '("amd-ucode.img")
                                  :mounted-sources '("/dev/sda1" "/dev/sda2")))
           (entry (getf hw-plan :boot-entry-text))
           (uc-pos (search "initrd /lilac/amd-ucode.img" entry))
           (ir-pos (search "initrd /lilac/lilac-initrd.cpio.zst" entry)))
      (check "hardware install-spec uses console=tty0, en_US.UTF-8, render group, and omits ttyS1"
             (and (eq :hardware (getf (getf hw-spec :system) :profile))
                  (string= "en_US.UTF-8" (getf (getf hw-spec :system) :locale))
                  (member "render" (getf (first (getf hw-spec :users)) :groups) :test #'string=)
                  (string= "/usr/local/bin/glish" (getf (first (getf hw-spec :users)) :shell))
                  (search "console=tty0" entry)
                  (search " rw " entry)
                  (null (search "lilac.control_dev=/dev/ttyS1" entry))))
      (check "plan-install places CPU microcode initrd before lilac-initrd.cpio.zst"
             (and uc-pos ir-pos (< uc-pos ir-pos))))
    ;; 9c. Bare-metal :headless profile (Podman @containers/@srv split, /bin/bash, mmcblk0, subuid/subgid)
    (let* ((hl-spec (default-install-spec :disk "/dev/mmcblk0" :hostname "higole-01" :profile :headless))
           (hl-plan (plan-install hl-spec
                                  :esp-partuuid "33333333-4444-4555-8666-777777777777"
                                  :root-partuuid "cccccccc-dddd-4eee-8fff-000000000000"
                                  :kernel-version "7.3.9-arch1-1"
                                  :ucode-initrds '("intel-ucode.img")
                                  :mounted-sources '("/dev/sda1" "/dev/sda2")))
           (hl-entry (getf hl-plan :boot-entry-text))
           (hl-fstab (getf hl-plan :fstab-text))
           (hl-user (first (getf hl-spec :users))))
      (check "headless install-spec uses :headless, /bin/bash, @containers + @srv, mmcblk0p1/p2, and omits ttyS1"
             (and (eq :headless (getf (getf hl-spec :system) :profile))
                  (string= "en_US.UTF-8" (getf (getf hl-spec :system) :locale))
                  (equal '("wheel") (getf hl-user :groups))
                  (string= "/bin/bash" (getf hl-user :shell))
                  (null (getf hl-user :autologin-seat))
                  (string= "/dev/mmcblk0p1" (getf hl-plan :esp-dev))
                  (string= "/dev/mmcblk0p2" (getf hl-plan :root-dev))
                  (search "subvol=@containers" hl-fstab)
                  (search "/var/lib/containers" hl-fstab)
                  (search "subvol=@srv" hl-fstab)
                  (search "initrd /lilac/intel-ucode.img" hl-entry)
                  (search "console=tty0" hl-entry)
                  (null (search "lilac.control_dev=/dev/ttyS1" hl-entry))))
      (check "lilac-install CLI parser accepts --profile headless"
             (eq :headless (getf (cl-lblm::%inst-parse-cli-args
                                  '("--print-default-spec" "--profile" "headless"))
                                 :profile))))
    ;; Target system config writer against an isolated temp directory
    (let* ((tmp-root (format nil "/tmp/lilac-inst-cfg-test-~D" (sb-posix:getpid))))
      (unwind-protect
           (progn
             (ensure-directories-exist
              (sb-ext:parse-native-namestring
               (format nil "~A/usr/share/zoneinfo/America/" tmp-root)))
             (ensure-directories-exist
              (sb-ext:parse-native-namestring
               (format nil "~A/var/lib/dbus/" tmp-root)))
             (ensure-directories-exist
              (sb-ext:parse-native-namestring
               (format nil "~A/etc/" tmp-root)))
             (with-open-file (s (format nil "~A/usr/share/zoneinfo/America/New_York" tmp-root)
                                :direction :output :if-exists :supersede)
               (write-string "TZif2" s))
             (with-open-file (s (format nil "~A/etc/locale.gen" tmp-root)
                                :direction :output :if-exists :supersede)
               (format s "#en_US.UTF-8 UTF-8~%#de_DE.UTF-8 UTF-8~%"))
             (flet ((read-all (p)
                      (with-open-file (in p :direction :input)
                        (let ((out (make-string-output-stream)))
                          (loop for line = (read-line in nil nil)
                                while line do (write-line line out))
                          (get-output-stream-string out)))))
               (let* ((cfg (cl-lblm::%inst-configure-target-system
                            tmp-root
                            (list :hostname "z13-lilac"
                                  :timezone "America/New_York"
                                  :locale "en_US.UTF-8"
                                  :keymap "us")
                            nil
                            :run-chroot-tools nil))
                      (mid (getf cfg :machine-id))
                      (hosts (read-all (format nil "~A/etc/hosts" tmp-root)))
                      (loc (cl-lblm::%read-trimmed-file (format nil "~A/etc/locale.conf" tmp-root)))
                      (lgen (read-all (format nil "~A/etc/locale.gen" tmp-root)))
                      (vcon (cl-lblm::%read-trimmed-file (format nil "~A/etc/vconsole.conf" tmp-root)))
                      (dbus-mid (cl-lblm::%read-trimmed-file (format nil "~A/var/lib/dbus/machine-id" tmp-root)))
                      (lt-link (sb-posix:readlink (format nil "~A/etc/localtime" tmp-root))))
                 (check "%inst-configure-target-system writes hosts, machine-id, localtime, locale.conf, locale.gen, vconsole.conf"
                        (and (= 32 (length mid))
                             (string= mid dbus-mid)
                             (search "127.0.1.1" hosts)
                             (search "z13-lilac" hosts)
                             (string= lt-link "../usr/share/zoneinfo/America/New_York")
                             (string= loc "LANG=en_US.UTF-8")
                             (search "en_US.UTF-8 UTF-8" lgen)
                             (null (search "#en_US.UTF-8" lgen))
                             (string= vcon "KEYMAP=us")))))
             ;; Verify %inst-init-pacman-keyring kills chroot gpg-agent via gpgconf on both success & failure
             (ensure-directories-exist
              (sb-ext:parse-native-namestring
               (format nil "~A/usr/bin/" tmp-root)))
             (with-open-file (s (format nil "~A/usr/bin/pacman-key" tmp-root)
                                :direction :output :if-exists :supersede)
               (write-string "#!/bin/sh" s))
             (with-open-file (s (format nil "~A/usr/bin/gpgconf" tmp-root)
                                :direction :output :if-exists :supersede)
               (write-string "#!/bin/sh" s))
             (let ((calls nil))
               (cl-lblm::%inst-init-pacman-keyring
                tmp-root nil
                :runner (lambda (prog args &key check allow-missing input-string)
                          (declare (ignore check allow-missing input-string))
                          (push (cons prog args) calls)
                          (values 0 "" "")))
               (setf calls (nreverse calls))
               (check "%inst-init-pacman-keyring runs --init, --populate, and gpgconf --kill all"
                      (and (= 3 (length calls))
                           (equal (first calls) (list "chroot" tmp-root "/usr/bin/pacman-key" "--init"))
                           (equal (second calls) (list "chroot" tmp-root "/usr/bin/pacman-key" "--populate" "archlinux"))
                           (equal (third calls) (list "chroot" tmp-root "/usr/bin/gpgconf"
                                                      "--homedir" "/etc/pacman.d/gnupg" "--kill" "all")))))
             (let ((calls nil))
               (cl-lblm::%inst-init-pacman-keyring
                tmp-root nil
                :runner (lambda (prog args &key check allow-missing input-string)
                          (declare (ignore check allow-missing input-string))
                          (push (cons prog args) calls)
                          (values 1 "" "boom")))
               (setf calls (nreverse calls))
               (check "%inst-init-pacman-keyring still runs gpgconf --kill all when --init fails"
                      (and (= 2 (length calls))
                           (equal (second calls) (list "chroot" tmp-root "/usr/bin/gpgconf"
                                                       "--homedir" "/etc/pacman.d/gnupg" "--kill" "all")))))
             ;; Verify %inst-ensure-subids writes non-overlapping ranges and is idempotent
             (cl-lblm::%inst-ensure-subids tmp-root "lilac")
             (cl-lblm::%inst-ensure-subids tmp-root "lilac")
             (cl-lblm::%inst-ensure-subids tmp-root "ops")
             (flet ((read-lines (p)
                      (with-open-file (in p :direction :input)
                        (loop for l = (read-line in nil nil) while l collect l))))
               (let ((su (read-lines (format nil "~A/etc/subuid" tmp-root)))
                     (sg (read-lines (format nil "~A/etc/subgid" tmp-root))))
                 (check "%inst-ensure-subids populates non-overlapping /etc/subuid and /etc/subgid idempotently"
                        (and (equal su '("lilac:100000:65536" "ops:165536:65536"))
                             (equal sg '("lilac:100000:65536" "ops:165536:65536")))))))
        (ignore-errors (cl-lblm::%delete-tree tmp-root))))))

;; 10. Path C: systemd .service parser/translator, drop-in writer, and reload-os-manifests.
(defun test-unit-import-and-reload (directory)
  (let* ((sshd-unit "[Unit]
After=network.target sshdgenkeys.service
Before=ssh-access.target
Description=OpenSSH Daemon
Documentation=man:sshd(8) man:sshd_config(5)
Wants=sshdgenkeys.service ssh-access.target

[Service]
Type=notify-reload
ExecStart=/usr/bin/sshd -D
KillMode=process
Restart=always

[Install]
WantedBy=multi-user.target
")
         (seatd-unit "[Unit]
Description=Seat management daemon
Documentation=man:seatd(1)

[Service]
Type=simple
# Specify the group you'd like to grant access to seatd
ExecStart=seatd -g seat
Restart=always
RestartSec=1

ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectControlGroups=true
PrivateTmp=true
ProtectProc=invisible
ProcSubset=pid
UMask=0077
NoNewPrivileges=true
RestrictSUIDSGID=true
PrivateNetwork=true
IPAddressDeny=any
SystemCallFilter=@system-service
SystemCallFilter=~@resources
SystemCallErrorNumber=EPERM
SystemCallArchitectures=native
ProtectKernelLogs=true
ProtectKernelModules=true
LockPersonality=true
RestrictNamespaces=true
CapabilityBoundingSet=CAP_SYS_ADMIN CAP_CHOWN
RestrictAddressFamilies=AF_UNIX
RestrictRealtime=true
MemoryDenyWriteExecute=true
ProtectClock=true
ProtectHostname=true
DevicePolicy=strict
DeviceAllow=char-/dev/console rw
DeviceAllow=char-drm rw

[Install]
WantedBy=multi-user.target
")
         (iwd-unit "[Unit]
Description=Wireless service
Documentation=man:iwd(8)
After=network-pre.target
Before=network.target
Wants=network.target

[Service]
Type=dbus
BusName=net.connman.iwd
ExecStart=/usr/lib/iwd/iwd
NotifyAccess=main
LimitNPROC=1
Restart=on-failure
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
PrivateTmp=true
NoNewPrivileges=true
DevicePolicy=closed
DeviceAllow=/dev/rfkill rw
ProtectHome=yes
ProtectSystem=strict
ProtectControlGroups=yes
ProtectKernelModules=yes
ConfigurationDirectory=iwd
StateDirectory=iwd
StateDirectoryMode=0700

[Install]
WantedBy=multi-user.target
")
         (tailscaled-unit "[Unit]
Description=Tailscale node agent
Documentation=https://tailscale.com/docs/
Wants=network-pre.target
After=network-pre.target NetworkManager.service systemd-resolved.service

[Service]
EnvironmentFile=/etc/default/tailscaled-test-fixture
ExecStart=/usr/sbin/tailscaled --state=/var/lib/tailscale/tailscaled.state \\
  # comment inside continuation
  --socket=/run/tailscale/tailscaled.sock --port=${PORT} $FLAGS
ExecStopPost=/usr/sbin/tailscaled --cleanup
Restart=on-failure
RuntimeDirectory=tailscale
RuntimeDirectoryMode=0755
StateDirectory=tailscale
StateDirectoryMode=0700
CacheDirectory=tailscale
CacheDirectoryMode=0750
Type=notify

[Install]
WantedBy=multi-user.target
")
         (syncthing-unit "[Unit]
Description=Syncthing - Open Source Continuous File Synchronization for %I
Documentation=man:syncthing(1)
After=network.target local-fs.target basic.target

[Service]
User=%i
Environment=\"STLOGFORMATTIMESTAMP=\"
Environment=\"STLOGFORMATLEVELSTRING=false\"
Environment=\"STLOGFORMATLEVELSYSLOG=true\"
ExecStart=/usr/bin/old-ignored
ExecStart=
ExecStart=/usr/bin/syncthing serve --no-browser --no-restart
Restart=on-failure
RestartSec=1
ProtectSystem=full
PrivateTmp=disconnected
NoNewPrivileges=true
UMask=7027

[Install]
WantedBy=multi-user.target
"))
    ;; 10a. Parser: continuations, comments, repeated keys, empty-value reset
    (let* ((parsed (parse-systemd-unit syncthing-unit))
           (svc-entries (cdr (assoc :service parsed)))
           (execs (remove-if-not (lambda (kv) (string= (car kv) "ExecStart")) svc-entries))
           (envs  (remove-if-not (lambda (kv) (string= (car kv) "Environment")) svc-entries)))
      (check "parse-systemd-unit preserves repeated keys and handles empty-value ExecStart= reset"
             (and (= 1 (length execs))
                  (string= "/usr/bin/syncthing serve --no-browser --no-restart" (cdar execs))
                  (= 3 (length envs)))))

    ;; 10b. sshd.service translation
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit (parse-systemd-unit sshd-unit) :name "sshd.service")
      (declare (ignore notes))
      (check "translate-systemd-unit maps sshd.service command, restart, deps, and Type=notify-reload warning"
             (and (eq :sshd (getf svc :name))
                  (equal '("/usr/bin/sshd" "-D") (getf svc :command))
                  (eq :always (getf svc :restart-policy))
                  (eq :immediate (getf svc :readiness))
                  (equal '(:lilac-hostd :sshdgenkeys) (getf svc :after))
                  (equal '(:sshdgenkeys) (getf svc :wants))
                  (= 1 (length warnings))
                  (search "notify-reload" (first warnings)))))

    ;; 10c. seatd.service translation: hardening aggregated into 1 summary warning, RestartSec=1
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit (parse-systemd-unit seatd-unit) :name "seatd.service")
      (declare (ignore notes))
      (let ((expected-bin (if (probe-file "/usr/bin/seatd") "/usr/bin/seatd" "seatd")))
        (check "translate-systemd-unit maps seatd.service and aggregates 25+ hardening keys into 1 warning"
               (and (eq :seatd (getf svc :name))
                    (equal (list expected-bin "-g" "seat") (getf svc :command))
                    (eq :always (getf svc :restart-policy))
                    (eql 1 (getf svc :backoff-seconds))
                    (= 1 (length warnings))
                    (search "hardening" (first warnings))))))

    ;; Bare command resolution check using a guaranteed host binary ('sh')
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit
         (parse-systemd-unit (format nil "[Service]~%ExecStart=sh -c \"echo hi\"~%RestartSec=500ms~%"))
         :name "demo.service")
      (declare (ignore warnings notes))
      (check "translate-systemd-unit resolves bare host binary and parses millisecond RestartSec"
             (and (member (first (getf svc :command)) '("/usr/bin/sh" "/bin/sh") :test #'string=)
                  (equal '("-c" "echo hi") (rest (getf svc :command)))
                  (= 0.5 (getf svc :backoff-seconds)))))

    ;; 10d. iwd.service translation: Type=dbus + BusName + StateDirectory + ConfigurationDirectory
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit (parse-systemd-unit iwd-unit) :name "iwd.service")
      (declare (ignore notes))
      (check "translate-systemd-unit maps iwd.service with actionable dbus/state/config + 1 hardening warning"
             (and (eq :iwd (getf svc :name))
                  (equal '("/usr/lib/iwd/iwd") (getf svc :command))
                  (eq :on-failure (getf svc :restart-policy))
                  (equal '(:lilac-hostd) (getf svc :after))
                  (equal '(:lilac-hostd) (getf svc :wants))
                  (= 4 (length warnings))
                  (some (lambda (w) (and (search "dbus" w) (search "net.connman.iwd" w))) warnings)
                  (some (lambda (w) (search "StateDirectory" w)) warnings)
                  (some (lambda (w) (search "ConfigurationDirectory" w)) warnings)
                  (= 1 (count-if (lambda (w) (search "hardening" w)) warnings)))))

    ;; 10e. tailscaled.service: continuation, EnvironmentFile, $FLAGS/${PORT}, Runtime/State/CacheDirectory
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit (parse-systemd-unit tailscaled-unit) :name "tailscaled.service")
      (check "translate-systemd-unit maps tailscaled.service with line continuation and actionable warnings"
             (and (eq :tailscaled (getf svc :name))
                  (equal '("/usr/sbin/tailscaled"
                           "--state=/var/lib/tailscale/tailscaled.state"
                           "--socket=/run/tailscale/tailscaled.sock"
                           "--port=${PORT}"
                           "$FLAGS")
                         (getf svc :command))
                  (equal '(:lilac-hostd) (getf svc :after))
                  (some (lambda (n) (search "NetworkManager.service" n)) notes)
                  (some (lambda (n) (search "systemd-resolved.service" n)) notes)
                  (some (lambda (w) (search "EnvironmentFile" w)) warnings)
                  (some (lambda (w) (and (search "${PORT}" w) (search "$FLAGS" w))) warnings)
                  (some (lambda (w) (search "RuntimeDirectory" w)) warnings)
                  (some (lambda (w) (search "StateDirectory" w)) warnings)
                  (some (lambda (w) (search "CacheDirectory" w)) warnings)
                  (some (lambda (w) (search "ExecStopPost" w)) warnings)
                  (some (lambda (w) (search "Type=notify" w)) warnings))))

    ;; 10f. syncthing@.service template instantiation with :instance "alice"
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit (parse-systemd-unit syncthing-unit)
                                :name "syncthing@.service" :instance "alice")
      (declare (ignore notes))
      (let* ((rendered (render-imported-service-lisp svc
                                                     :source-path "/usr/lib/systemd/system/syncthing@.service"
                                                     :warnings warnings))
             (reread (with-standard-io-syntax
                       (let ((*read-eval* nil)
                             (*package* (find-package :cl-lblm)))
                         (read-from-string rendered)))))
        (check "translate-systemd-unit expands syncthing@.service %i/%I and rendered .lisp re-reads cleanly"
               (and (eq :syncthing-alice (getf svc :name))
                    (string= "alice" (getf svc :user))
                    (search "for alice" (getf svc :description))
                    (equal '("STLOGFORMATTIMESTAMP="
                             "STLOGFORMATLEVELSTRING=false"
                             "STLOGFORMATLEVELSYSLOG=true")
                           (getf svc :env))
                    (equal '("/usr/bin/syncthing" "serve" "--no-browser" "--no-restart")
                           (getf svc :command))
                    (eql 1 (getf svc :backoff-seconds))
                    (equal '(:lilac-hostd) (getf svc :after))
                    (= 1 (length warnings))
                    (equal svc reread)))))

    ;; 10g. Type=forking, Type=oneshot + RemainAfterExit=yes, ExecStart= prefixes, RestartSec=1min
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit
         (parse-systemd-unit
          (format nil "[Service]~%Type=oneshot~%RemainAfterExit=yes~%ExecStart=+/usr/bin/setup 'arg one'\\ two~%RestartSec=1min~%"))
         :name "oneshot-init.service")
      (declare (ignore notes))
      (check "translate-systemd-unit handles Type=oneshot, RemainAfterExit, '+' prefix, quoting, and 1min"
             (and (eq :never (getf svc :restart-policy))
                  (eql 60 (getf svc :backoff-seconds))
                  (equal '("/usr/bin/setup" "arg one two") (getf svc :command))
                  (some (lambda (w) (search "RemainAfterExit" w)) warnings)
                  (some (lambda (w) (search "+" w)) warnings))))

    ;; 10g2. Real Arch chronyd.service pattern: Environment="OPTIONS=" expands $OPTIONS out of :command
    (multiple-value-bind (svc warnings notes)
        (translate-systemd-unit
         (parse-systemd-unit
          (format nil "[Unit]~%Description=NTP client/server~%~
                       [Service]~%Type=notify~%Environment=\"OPTIONS=\"~%~
                       EnvironmentFile=-/etc/sysconfig/chronyd~%~
                       ExecStart=/usr/bin/chronyd -n $OPTIONS~%Restart=on-failure~%"))
         :name "chronyd.service" :autostart t)
      (check "translate-systemd-unit expands empty $OPTIONS from Environment= out of :command"
             (and (equal '("/usr/bin/chronyd" "-n") (getf svc :command))
                  (some (lambda (n) (search "$OPTIONS" n)) notes)
                  (not (some (lambda (w) (search "unresolved" w)) warnings)))))

    ;; 10h. lilac-ctl import-unit --write atomic drop-in & reload-os-manifests via mock socket
    (let* ((unit-dir (format nil "~A/units" directory))
           (dropin-dir (format nil "~A/services.d" directory))
           (unit-file (format nil "~A/sshd.service" unit-dir))
           (reload-sock (format nil "~A/reload.sock" directory))
           (listener (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
      (ensure-directories-exist (pathname (format nil "~A/" unit-dir)))
      (with-open-file (out unit-file :direction :output :if-exists :supersede :external-format :utf-8)
        (write-string sshd-unit out))
      (unwind-protect
           (progn
             (sb-bsd-sockets:socket-bind listener reload-sock)
             (sb-bsd-sockets:socket-listen listener 4)
             (let* ((init-client (make-cl-init-backend :socket-path reload-sock :timeout-seconds 2))
                    (sys (make-lilac-system-backend :init-backend init-client
                                                    :logd-backend nil
                                                    :host-backend nil)))
               ;; Default os-backend rejects reload-os-manifests
               (check "read-only linux-host backend rejects reload-os-manifests"
                      (signals os-backend-error (reload-os-manifests (make-linux-host-backend))))
               ;; Atomic --write via lilac-ctl import-unit
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res rc)
                     (execute-ctl-command
                      sys
                      (parse-ctl-args (list "--sexp" "import-unit" unit-file
                                            "--write" "--enable" "--dropin-dir" dropin-dir))
                      :stream out)
                   (declare (ignore res))
                   (let* ((*read-eval* nil)
                          (form (read-from-string (get-output-stream-string out)))
                          (written (getf form :written))
                          (disk-form (when (and written (probe-file written))
                                       (with-open-file (in written :external-format :utf-8)
                                         (read in)))))
                     (check "lilac-ctl import-unit --write atomically writes readable .lisp drop-in"
                            (and (zerop rc)
                                 (getf form :ok)
                                 (string= (format nil "~A/sshd.lisp" dropin-dir) written)
                                 (eq :sshd (getf disk-form :name))
                                 (eq t (getf disk-form :autostart))
                                 (equal '("/usr/bin/sshd" "-D") (getf disk-form :command)))))))
               ;; Unsafe --name rejected before writing
               (check "import-systemd-unit rejects unsafe traversal :name"
                      (signals unit-import-error
                               (import-systemd-unit unit-file :name "../evil" :write t :dropin-dir dropin-dir)))
               ;; lilac-ctl --sexp reload via mock socket
               (let ((reply-line (format nil "(:id 1 :ok t :result (:reloaded t :added (:sshd) :updated nil :total 3))~%")))
                 (call-with-reply listener reply-line
                   (lambda ()
                     (let ((out (make-string-output-stream)))
                       (multiple-value-bind (res rc)
                           (execute-ctl-command sys (parse-ctl-args '("--sexp" "reload")) :stream out)
                         (declare (ignore res))
                         (let* ((*read-eval* nil)
                                (form (read-from-string (get-output-stream-string out))))
                           (check "lilac-ctl --sexp reload sends :reload-manifests and parses added/updated/total"
                                  (and (zerop rc)
                                       (eq t (getf form :reloaded))
                                       (equal '(:sshd) (getf form :added))
                                       (null (getf form :updated))
                                       (eql 3 (getf form :total))))))))))
               ;; lilac-ctl import-unit --write --reload calls reload-os-manifests
               (let ((reply-line (format nil "(:id 1 :ok t :result (:reloaded t :added nil :updated (:sshd) :total 3))~%")))
                 (call-with-reply listener reply-line
                   (lambda ()
                     (let ((out (make-string-output-stream)))
                       (multiple-value-bind (res rc)
                           (execute-ctl-command
                            sys
                            (parse-ctl-args (list "import-unit" unit-file "--write"
                                                  "--dropin-dir" dropin-dir "--reload"))
                            :stream out)
                         (let ((txt (get-output-stream-string out)))
                           (check "lilac-ctl import-unit --write --reload writes drop-in and reloads supervisor"
                                  (and (zerop rc)
                                       (equal '(:sshd) (getf (getf res :reload) :updated))
                                       (search "Wrote " txt)
                                       (search "Reloaded manifests: 3 total" txt)
                                       (search "Warnings (1):" txt)))))))))
               ;; Wire guard rejects malformed reload-manifests reply
               (call-with-reply listener (format nil "(:id 1 :ok t :result (:reloaded t :added (\"bad\") :updated nil :total 1))~%")
                 (lambda ()
                   (check "reload-os-manifests rejects non-keyword :added list on the wire"
                          (signals os-protocol-error (reload-os-manifests init-client)))))))
        (ignore-errors (sb-bsd-sockets:socket-close listener))
        (when (probe-file reload-sock) (ignore-errors (delete-file reload-sock)))
        (when (probe-file unit-dir)
          (ignore-errors (sb-ext:delete-directory (format nil "~A/" unit-dir) :recursive t)))
        (when (probe-file dropin-dir)
          (ignore-errors (sb-ext:delete-directory (format nil "~A/" dropin-dir) :recursive t)))))))

(defun test-ctl-power-audio-guest-and-user (directory)
  (let ((p-user (parse-ctl-args '("--user" "status")))
        (p-user-explicit (parse-ctl-args '("--user" "--init-sock" "/tmp/custom.sock" "services")))
        (p-pwr-status (parse-ctl-args '("power")))
        (p-pwr-bl (parse-ctl-args '("power" "backlight" "65" "--device" "intel_backlight")))
        (p-pwr-prof (parse-ctl-args '("power" "profile" "performance")))
        (p-pwr-susp (parse-ctl-args '("power" "suspend" "--state" "freeze")))
        (p-pwr-off (parse-ctl-args '("power" "poweroff")))
        (p-aud-status (parse-ctl-args '("audio")))
        (p-aud-vol (parse-ctl-args '("audio" "volume" "42" "75")))
        (p-aud-mute (parse-ctl-args '("audio" "mute" "@DEFAULT_AUDIO_SINK@" "toggle")))
        (p-aud-def (parse-ctl-args '("audio" "default" "42")))
        (p-gst-tiers (parse-ctl-args '("guest" "tiers")))
        (p-gst-plan (parse-ctl-args '("guest" "plan" "demo" "--" "-c" "echo hi")))
        (p-gst-run (parse-ctl-args '("guest" "run" "demo" "--" "-c" "echo hi"))))
    (check "parse-ctl-args --user selects per-user cl-init socket unless --init-sock overrides"
           (and (getf p-user :user-scope)
                (search "cl-init.sock" (getf p-user :init-sock))
                (string= "/tmp/custom.sock" (getf p-user-explicit :init-sock))))
    (check "parse-ctl-args handles power status/backlight/profile/suspend/poweroff"
           (and (eq :power (getf p-pwr-status :command))
                (eq :status (getf p-pwr-status :subcommand))
                (eq :backlight (getf p-pwr-bl :subcommand))
                (eql 65 (getf p-pwr-bl :percent))
                (string= "intel_backlight" (getf p-pwr-bl :device))
                (eq :profile (getf p-pwr-prof :subcommand))
                (eq :performance (getf p-pwr-prof :profile))
                (eq :suspend (getf p-pwr-susp :subcommand))
                (eq :freeze (getf p-pwr-susp :state))
                (eq :poweroff (getf p-pwr-off :action))))
    (check "parse-ctl-args handles audio status/volume/mute/default"
           (and (eq :audio (getf p-aud-status :command))
                (eq :status (getf p-aud-status :subcommand))
                (eq :volume (getf p-aud-vol :subcommand))
                (eql 42 (getf p-aud-vol :node-id))
                (eql 75 (getf p-aud-vol :volume))
                (eq :mute (getf p-aud-mute :subcommand))
                (string= "@DEFAULT_AUDIO_SINK@" (getf p-aud-mute :node-id))
                (eq :toggle (getf p-aud-mute :muted))
                (eq :default (getf p-aud-def :subcommand))
                (eql 42 (getf p-aud-def :node-id))))
    (check "parse-ctl-args handles guest tiers/plan/run with trailing -- args"
           (and (eq :guest (getf p-gst-tiers :command))
                (eq :tiers (getf p-gst-tiers :subcommand))
                (eq :plan (getf p-gst-plan :subcommand))
                (string= "demo" (getf p-gst-plan :name))
                (equal '("-c" "echo hi") (getf p-gst-plan :extra-args))
                (eq :run (getf p-gst-run :subcommand))
                (equal '("-c" "echo hi") (getf p-gst-run :extra-args)))))
  (let* ((gdir (format nil "~A/ctl-guests" directory))
         (gfile (format nil "~A/demo.sexp" gdir))
         (backend (make-linux-host-backend)))
    (ensure-directories-exist (format nil "~A/" gdir))
    (unwind-protect
         (progn
           (with-open-file (out gfile :direction :output :if-exists :supersede)
             (write-string "(:name :demo-pass :tier :passthrough :runtime :native :command (\"/bin/sh\") :description \"ctl test\")" out))
           (let ((s1 (make-string-output-stream))
                 (s2 (make-string-output-stream))
                 (s3 (make-string-output-stream)))
             (multiple-value-bind (res1 code1)
                 (execute-ctl-command backend (parse-ctl-args '("guest" "tiers")) :stream s1)
               (check "lilac-ctl guest tiers prints all 3 ADR-008 tiers"
                      (and (= 0 code1) (= 3 (length res1))
                           (search "strict" (get-output-stream-string s1)))))
             (multiple-value-bind (res2 code2)
                 (execute-ctl-command backend (parse-ctl-args (list "guest" "plan" "--dir" gdir "demo-pass" "--" "-c" "echo ok")) :stream s2)
               (check "lilac-ctl guest plan renders passthrough plan"
                      (and (= 0 code2)
                           (eq :passthrough (getf res2 :tier))
                           (search "passthrough" (get-output-stream-string s2)))))
             (multiple-value-bind (_res3 code3)
                 (execute-ctl-command backend (parse-ctl-args (list "guest" "run" "--dir" gdir "demo-pass" "--" "-c" "echo CTL_GUEST_OK")) :stream s3)
               (declare (ignore _res3))
               (check "lilac-ctl guest run executes passthrough guest cleanly"
                      (and (= 0 code3)
                           (search "CTL_GUEST_OK" (get-output-stream-string s3)))))))
      (clear-foreign-guests)
      (when (probe-file gfile) (delete-file gfile))
      (ignore-errors (sb-posix:rmdir gdir)))))

(defun test-perf-regressions (directory)
  ;; 1. log-store: hot ring serves tail queries without touching disk + streaming disk fallback + rotation-only pruning
  (let* ((store-dir (format nil "~A/perf-logstore" directory))
         (store (make-log-store :dir store-dir :max-segment-bytes 512 :max-segments 16 :memory-capacity 16)))
    (unwind-protect
         (progn
           (dotimes (i 48)
             (append-log-entry store
                               :source (if (evenp i) :cl-init :app)
                               :level (if (= i 3) :error :info)
                               :subsystem :perf
                               :message (format nil "perf-entry-~2,'0D" i)
                               :data (list :idx i)
                               :timestamp (+ 1000 i)))
           (check "append-log-entry keeps active segment stream open and prunes only on rotation"
                  (let ((stream (cl-lblm::%log-store-current-seg-stream store)))
                    (and stream
                         (open-stream-p stream)
                         (< (cl-lblm::%log-store-prune-count store) 48)
                         (= (log-store-total-entries store) 48))))
           ;; Hot-ring tail queries must NOT touch disk even though total-entries (48) > memory-capacity (16)
           (let ((r-tail (query-log-store store :limit 10))
                 (r-full (query-log-store store :limit 16))
                 (r-aseq (query-log-store store :after-seq 40 :limit 100))
                 (r-since (query-log-store store :since 1040 :limit 100)))
             (check "query-log-store serves tail/after-seq/since queries from hot ring with zero disk reads"
                    (and (zerop (cl-lblm::%log-store-disk-query-reads store))
                         (= (length r-tail) 10)
                         (= (getf (first r-tail) :seq) 39)
                         (= (getf (car (last r-tail)) :seq) 48)
                         (= (length r-full) 16)
                         (= (getf (first r-full) :seq) 33)
                         (= (getf (car (last r-full)) :seq) 48)
                         (= (length r-aseq) 8)
                         (= (getf (first r-aseq) :seq) 41)
                         (= (length r-since) 8)
                         (= (getf (first r-since) :timestamp) 1040))))
           (let* ((visited 0)
                  (matches (cl-lblm::%recent-matches
                            store (lambda (entry)
                                    (incf visited)
                                    (eq :cl-init (getf entry :source)))
                            2)))
             (check "a short filtered tail stops at its second match and returns oldest first"
                    (and (= visited 4)
                         (equal '(45 47) (mapcar (lambda (e) (getf e :seq)) matches))
                         (equal matches (query-log-store store :source :cl-init :limit 2)))))
           (check "empty and zero-length tails avoid disk even when older entries exist"
                  (and (null (query-log-store store :after-seq 48))
                       (null (query-log-store store :limit 0))
                       (zerop (cl-lblm::%log-store-disk-query-reads store))))
           (check "a filtered tail crossing the ring boundary neither drops nor duplicates matches"
                  (equal (loop for seq from 30 to 48 by 2 collect seq)
                         (mapcar (lambda (e) (getf e :seq))
                                 (query-log-store store :source :app :limit 10))))
           (check "unbounded queries retain every match across disk and the wrapped ring"
                  (equal (loop for seq from 1 to 47 by 2 collect seq)
                         (mapcar (lambda (e) (getf e :seq))
                                 (query-log-store store :source :cl-init :limit nil))))
           ;; Disk fallback when genuinely needed (larger than hot ring or older match on disk)
           (let ((r-wide (query-log-store store :limit 25))
                 (r-err  (query-log-store store :min-level :error :limit 5))
                 (r-old-aseq (query-log-store store :after-seq 10 :limit 50)))
             (check "query-log-store streams older disk segments accurately in chronological order without duplicates"
                    (and (> (cl-lblm::%log-store-disk-query-reads store) 0)
                         (= (length r-wide) 25)
                         (equal (loop for s from 24 to 48 collect s)
                                (mapcar (lambda (e) (getf e :seq)) r-wide))
                         (= (length r-err) 1)
                         (= (getf (first r-err) :seq) 4)
                         (string= "perf-entry-03" (getf (first r-err) :message))
                         (= (length r-old-aseq) 38)
                         (equal (loop for s from 11 to 48 collect s)
                                (mapcar (lambda (e) (getf e :seq)) r-old-aseq)))))
           ;; close-log-store closes persistent stream and subsequent append reopens cleanly
           (close-log-store store)
           (let ((closed-ok (null (cl-lblm::%log-store-current-seg-stream store)))
                 (next-entry (append-log-entry store :message "after-close" :timestamp 1048)))
             (check "close-log-store releases stream and subsequent append transparently reopens"
                    (and closed-ok
                         (= (getf next-entry :seq) 49)
                         (let ((s (cl-lblm::%log-store-current-seg-stream store)))
                           (and s (open-stream-p s)))))))
      (ignore-errors (close-log-store store))
      (when (probe-file store-dir)
        (ignore-errors (sb-ext:delete-directory (format nil "~A/" store-dir) :recursive t)))))

  ;; 2. Chunked multi-KB responses through %logd-read-line and %hostd-read-line
  (let* ((chunk-sock (format nil "~A/chunk-peer.sock" directory))
         (listener (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-bind listener chunk-sock)
           (sb-bsd-sockets:socket-listen listener 4)
           (flet ((serve-chunked (payload-str)
                    (sb-thread:make-thread
                     (lambda ()
                       (handler-case
                           (when (sb-sys:wait-until-fd-usable
                                  (sb-bsd-sockets:socket-file-descriptor listener) :input 3 nil)
                             (let ((peer (sb-bsd-sockets:socket-accept listener)))
                               (unwind-protect
                                    (let ((io (sb-bsd-sockets:socket-make-stream
                                               peer :input t :output t :element-type '(unsigned-byte 8))))
                                      ;; Consume request line
                                      (loop for b = (read-byte io nil nil)
                                            while (and b (/= b 10)))
                                      ;; Send reply in 512-byte chunks
                                      (let* ((octets (sb-ext:string-to-octets payload-str :external-format :utf-8))
                                             (len (length octets)))
                                        (loop for pos from 0 below len by 512 do
                                          (write-sequence octets io :start pos :end (min len (+ pos 512)))
                                          (finish-output io))))
                                 (ignore-errors (sb-bsd-sockets:socket-close peer)))))
                         (error () nil)))
                     :name "test-chunked-responder")))
             (let* ((pad-x (make-string 24000 :initial-element #\x))
                    (logd-reply (format nil "(:id 1 :ok t :result (:pong t :pad ~S))~%" pad-x))
                    (th1 (serve-chunked logd-reply))
                    (lb (make-logd-backend :socket-path chunk-sock :timeout-seconds 3.0))
                    (res1 (ping-os-backend lb)))
               (ignore-errors (sb-thread:join-thread th1))
               (check "logd-client %logd-read-line handles chunked 24 KiB replies cleanly"
                      (and (getf res1 :pong)
                           (stringp (getf res1 :pad))
                           (= 24000 (length (getf res1 :pad)))
                           (string= pad-x (getf res1 :pad)))))
             (let* ((pad-y (make-string 24000 :initial-element #\y))
                    (hostd-reply (format nil "(:id 1 :ok t :result (:pong t :protocol-version 0 :pid 77 :uptime-seconds 3 :providers nil :pad ~S))~%" pad-y))
                    (th2 (serve-chunked hostd-reply))
                    (hb (make-hostd-backend :socket-path chunk-sock :timeout-seconds 3.0))
                    (res2 (ping-os-backend hb)))
               (ignore-errors (sb-thread:join-thread th2))
               (check "hostd-client %hostd-read-line handles chunked 24 KiB replies cleanly"
                      (and (getf res2 :pong)
                           (stringp (getf res2 :pad))
                           (= 24000 (length (getf res2 :pad)))
                           (string= pad-y (getf res2 :pad)))))))
      (ignore-errors (sb-bsd-sockets:socket-close listener))
      (when (probe-file chunk-sock) (ignore-errors (delete-file chunk-sock)))))

  ;; 3. hostd poll(2) loop stays responsive with an idle connected client + async provider-start + btrfs mount reuse
  (let* ((poll-sock (format nil "~A/hostd-poll.sock" directory))
         (empty-net-dir (format nil "~A/empty-sys-net" directory))
         (net-prov (make-linux-network-provider :sys-net-dir empty-net-dir
                                                :resolv-conf-path (format nil "~A/empty-resolv" directory)
                                                :config-path (format nil "~A/missing-net.sexp" directory)
                                                :auto-dhcp t))
         (srv (make-hostd-server :socket-path poll-sock :providers (list net-prov)))
         (srv-thread nil)
         (idle-sock nil))
    (ensure-directories-exist (format nil "~A/" empty-net-dir))
    (unwind-protect
         (progn
           (let ((t0 (get-internal-real-time)))
             (start-hostd-server srv)
             (let ((elapsed (/ (- (get-internal-real-time) t0)
                               (float internal-time-units-per-second 1.0d0))))
               (check "start-hostd-server with auto-dhcp returns immediately without blocking readiness"
                      (< elapsed 1.0d0))))
           (setf srv-thread (sb-thread:make-thread (lambda () (run-hostd srv :tick-seconds 0.05))
                                                   :name "test-hostd-poll"))
           ;; Keep one idle client connected while a second client sends an RPC, then send on the idle client
           (setf idle-sock (make-instance 'sb-bsd-sockets:local-socket :type :stream))
           (sb-bsd-sockets:socket-connect idle-sock poll-sock)
           (let* ((hc (make-hostd-backend :socket-path poll-sock :timeout-seconds 3.0))
                  (p1 (ping-os-backend hc))
                  (io (sb-bsd-sockets:socket-make-stream
                       idle-sock :input t :output t :element-type 'character :external-format :utf-8)))
             (format io "(:id 9 :op :ping :args nil)~%")
             (finish-output io)
             (let* ((line (read-line io nil nil))
                    (form (and line (let ((*read-eval* nil) (*package* (find-package :cl-lblm)))
                                      (read-from-string line)))))
               (check "run-hostd poll(2) serves both new and previously idle connected clients cleanly"
                      (and (getf p1 :pong)
                           (eql 9 (getf form :id))
                           (eq t (getf form :ok))
                           (getf (getf form :result) :pong))))))
      (when idle-sock (ignore-errors (sb-bsd-sockets:socket-close idle-sock)))
      (when (hostd-server-running-p srv)
        (setf (hostd-server-running-p srv) nil))
      (when (and srv-thread (sb-thread:thread-alive-p srv-thread))
        (ignore-errors (sb-thread:join-thread srv-thread)))
      (ignore-errors (stop-hostd-server srv))
      (when (probe-file poll-sock) (ignore-errors (delete-file poll-sock)))
      (when (probe-file empty-net-dir)
        (ignore-errors (sb-ext:delete-directory (format nil "~A/" empty-net-dir) :recursive t)))))

  ;; 4. btrfs-snapshot-provider %with-btrfs-top reuses an active mount during batch pruning
  (let* ((bp (make-btrfs-snapshot-provider :generations-dir (format nil "~A/unused-gens" directory)
                                           :root-device nil))
         (cl-lblm::*btrfs-active-top-mount* (cons bp "/fake/btrfs-top")))
    (check "btrfs %with-btrfs-top reuses active batch mount without remounting"
           (string= "/fake/btrfs-top"
                    (cl-lblm::%with-btrfs-top bp (lambda (top) top))))))

;; Unwind through all cleanup forms even under SBCL --non-interactive.
(handler-case
    (let* ((directory (sb-posix:mkdtemp "cl-lblm-test-XXXXXX"))
           (path (format nil "~A/control.sock" directory))
           (peer (format nil "~A/peer.sock" directory))
           (wire (format nil "~A/generations.sock" directory))
           (generations (format nil "~A/generations" directory)))
      (unwind-protect
           (progn
             (check "missing socket signals a connection error"
                    (signals os-connection-error
                             (ping-os-backend (make-cl-init-backend :socket-path path))))
             (test-live-backend directory path)
             (test-wire-guards peer)
             (test-generation-wire wire)
             (test-generation-files generations)
             (test-hostd-system-and-ctl directory)
             (test-install-spec-and-planner)
             (test-unit-import-and-reload directory)
             (test-ctl-power-audio-guest-and-user directory)
             (test-perf-regressions directory))
        (when (probe-file path) (delete-file path))
        (when (probe-file peer) (delete-file peer))
        (when (probe-file wire) (delete-file wire))
        (let ((rf (format nil "~A/resolv.conf" directory)))
          (when (probe-file rf) (delete-file rf)))
        (when (probe-file generations)
          (sb-ext:delete-directory (format nil "~A/" generations) :recursive t))
        (sb-posix:rmdir directory)))
  (error (c)
    (incf *fail*)
    (format *error-output* "~&  [FAIL] integration error: ~A~%" c)))

(format t "~&Results: ~D passed, ~D failed.~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
