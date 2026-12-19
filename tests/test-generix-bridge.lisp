;;;; Headless unit tests for plugins/lilac-os-bridge/plugin.lisp
;;;; No display/DRM required: loads generix/core + cl-lblm + plugin.lisp.

(require :asdf)
(require :sb-posix)
(require :sb-bsd-sockets)

(let* ((this-dir (if *load-truename*
                     (make-pathname :name nil :type nil :defaults *load-truename*)
                     *default-pathname-defaults*))
       (lilac-root (truename (merge-pathnames "../" this-dir)))
       (gen-env (sb-ext:posix-getenv "GENERIX_DIR"))
       (generix-dir (truename
                     (if (and gen-env (plusp (length gen-env)))
                         (let ((s (namestring (merge-pathnames gen-env *default-pathname-defaults*))))
                           (pathname (if (char= (char s (1- (length s))) #\/)
                                         s
                                         (concatenate 'string s "/"))))
                         (or (probe-file (merge-pathnames "../generix/" lilac-root))
                             (probe-file (merge-pathnames "../../generix/" lilac-root))
                             (merge-pathnames "../generix/" lilac-root))))))
  (asdf:load-asd (merge-pathnames "cl-lblm.asd" lilac-root))
  (asdf:load-system :cl-lblm)
  (asdf:load-asd (merge-pathnames "generix.asd" generix-dir))
  (asdf:load-system "generix/core"))

(defpackage #:lilac-generix-bridge-tests
  (:use #:cl #:cl-lblm #:generix.protocol #:generix.ui)
  (:local-nicknames (#:gp #:generix.plugins)
                    (#:bw #:generix.bar-widgets)))

(in-package #:lilac-generix-bridge-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defmacro check (desc form)
  `(if ,form
       (progn (incf *pass*) (format t "  [PASS] ~A~%" ,desc))
       (progn (incf *fail*) (format t "  [FAIL] ~A~%" ,desc))))

(defun plugin-file-path ()
  (let* ((this-dir (if *load-truename*
                       (make-pathname :name nil :type nil :defaults *load-truename*)
                       *default-pathname-defaults*))
         (lilac-root (truename (merge-pathnames "../" this-dir))))
    (truename (merge-pathnames "plugins/lilac-os-bridge/plugin.lisp" lilac-root))))

(defparameter *plugin-path* (plugin-file-path))

;;; ---------------------------------------------------------------------------
;;; 1. Load plugin with warning capture & verify lifecycle
;;; ---------------------------------------------------------------------------

(format t "~&Running Generix <-> cl-lblm bridge test suite...~%")

(let ((warnings nil)
      (tmp-fasl (merge-pathnames "lilac-bridge-check.fasl" (uiop:temporary-directory))))
  (unwind-protect
       (multiple-value-bind (output warnings-p failure-p)
           (handler-bind ((warning (lambda (w)
                                     (push (princ-to-string w) warnings)
                                     (muffle-warning w))))
             (compile-file *plugin-path* :output-file tmp-fasl :verbose nil :print nil))
         (declare (ignore output))
         (check "plugin compiles with zero compiler warnings or failures"
                (and (null warnings) (not warnings-p) (not failure-p)))
         (when warnings
           (format t "    Compile warnings: ~S~%" (nreverse warnings))))
    (when (probe-file tmp-fasl) (delete-file tmp-fasl))))

(let ((warnings nil))
  (handler-bind ((warning (lambda (w)
                            (push (princ-to-string w) warnings)
                            (muffle-warning w))))
    (gp:load-generix-plugin-file *plugin-path*))
  (check "plugin loads via load-generix-plugin-file with zero warnings"
         (null warnings))
  (when warnings
    (format t "    Warnings captured: ~S~%" (nreverse warnings))))

(let ((plugin (gp:find-generix-plugin :lilac-os-bridge)))
  (check "plugin registers with status :LOADED"
         (and plugin (eq :loaded (gp:plugin-status plugin))))
  (check "plugin registers bar widget :LILAC-OS"
         (not (null (bw:find-bar-widget :lilac-os)))))

;; Verify clean unload leaves zero leaked registrations
(gp:unload-generix-plugin :lilac-os-bridge)
(check "unload removes plugin descriptor"
       (null (gp:find-generix-plugin :lilac-os-bridge)))
(check "unload removes bar widget :LILAC-OS"
       (null (bw:find-bar-widget :lilac-os)))

;; Reload via load-generix-plugin-file and then reload-generix-plugins
(let ((reloaded (gp:load-generix-plugin-file *plugin-path*)))
  (check "reload via load-generix-plugin-file restores :LOADED plugin and bar widget"
         (and reloaded
              (eq :loaded (gp:plugin-status reloaded))
              (bw:find-bar-widget :lilac-os))))

(gp:reload-generix-plugins :paths nil)
(let ((reloaded2 (gp:find-generix-plugin :lilac-os-bridge)))
  (check "reload-generix-plugins keeps plugin :LOADED with no duplicate registrations"
         (and reloaded2
              (eq :loaded (gp:plugin-status reloaded2))
              (= 1 (count :lilac-os (bw:list-bar-widgets) :key #'bw:bar-widget-id)))))

;;; ---------------------------------------------------------------------------
;;; 2. Mock OS Backend for Headless Bridge Tests
;;; ---------------------------------------------------------------------------

(defclass mock-lilac-backend (os-backend)
  ((offline-p   :initarg :offline-p :initform nil :accessor mock-offline-p)
   (services    :initarg :services  :initform nil :accessor mock-services)
   (faults      :initarg :faults    :initform nil :accessor mock-faults)
   (logs        :initarg :logs      :initform nil :accessor mock-logs)
   (generations :initarg :generations :initform nil :accessor mock-generations)
   (snapshots   :initarg :snapshots :initform nil :accessor mock-snapshots)
   (links       :initarg :links     :initform nil :accessor mock-links)
   (power       :initarg :power     :initform nil :accessor mock-power)
   (audio       :initarg :audio     :initform nil :accessor mock-audio)
   (sessions    :initarg :sessions  :initform nil :accessor mock-sessions)
   (calls       :initform nil       :accessor mock-calls))
  (:default-initargs :name :mock-lilac))

(defun %maybe-offline (backend op)
  (when (mock-offline-p backend)
    (error 'os-connection-error
           :backend backend
           :operation op
           :message "Mock socket disconnected")))

(defun %record-call (backend op &rest args)
  (push (cons op args) (mock-calls backend)))

(defmethod list-os-services ((b mock-lilac-backend))
  (%maybe-offline b :list-services)
  (mock-services b))

(defmethod start-os-service ((b mock-lilac-backend) name)
  (%maybe-offline b :start-service)
  (%record-call b :start-service name)
  (let ((svc (find name (mock-services b) :key #'os-service-name)))
    (when svc
      (setf (slot-value svc 'cl-lblm::state) :running
            (slot-value svc 'cl-lblm::pid) 777))
    svc))

(defmethod stop-os-service ((b mock-lilac-backend) name)
  (%maybe-offline b :stop-service)
  (%record-call b :stop-service name)
  (let ((svc (find name (mock-services b) :key #'os-service-name)))
    (when svc
      (setf (slot-value svc 'cl-lblm::state) :stopped
            (slot-value svc 'cl-lblm::pid) nil))
    svc))

(defmethod restart-os-service ((b mock-lilac-backend) name)
  (%maybe-offline b :restart-service)
  (%record-call b :restart-service name)
  (let ((svc (find name (mock-services b) :key #'os-service-name)))
    (when svc
      (setf (slot-value svc 'cl-lblm::state) :running
            (slot-value svc 'cl-lblm::pid) 888))
    svc))

(defmethod list-os-faults ((b mock-lilac-backend))
  (%maybe-offline b :list-faults)
  (mock-faults b))

(defmethod invoke-os-restart ((b mock-lilac-backend) fault-id restart)
  (%maybe-offline b :invoke-restart)
  (%record-call b :invoke-restart fault-id restart)
  (let ((fault (find fault-id (mock-faults b) :key #'os-fault-id)))
    (unless fault
      (error 'os-remote-error :backend b :operation :invoke-restart
                              :type :fault-not-found :message "Fault not found"))
    (setf (mock-faults b) (remove fault (mock-faults b)))
    (let ((svc (find (os-fault-service fault) (mock-services b) :key #'os-service-name)))
      (when (and svc (eq restart :restart))
        (setf (slot-value svc 'cl-lblm::state) :running
              (slot-value svc 'cl-lblm::pid) 999)))
    (list :resolved t :fault-id fault-id :restart restart)))

(defmethod confirm-os-generation-healthy ((b mock-lilac-backend) slot)
  (%maybe-offline b :confirm-generation-healthy)
  (%record-call b :confirm-generation-healthy slot)
  (find slot (mock-generations b) :key #'os-generation-slot))

(defmethod rollback-os-generation ((b mock-lilac-backend) slot &key id)
  (%maybe-offline b :rollback-generation)
  (%record-call b :rollback-generation slot :id id)
  (list :slot slot :from "gen-002" :to (or id "gen-001") :rolled-back t))

(defmethod confirm-os-snapshot-healthy ((b mock-lilac-backend))
  (%maybe-offline b :os-confirm)
  (%record-call b :os-confirm)
  (first (mock-snapshots b)))

(defmethod rollback-os-snapshot ((b mock-lilac-backend) &key id)
  (%maybe-offline b :os-rollback)
  (%record-call b :os-rollback :id id)
  (list :rolled-back t :id (or id "os-001")))

(defclass slow-mock-lilac-backend (mock-lilac-backend)
  ((delay-seconds      :initarg :delay-seconds :initform 0.25 :accessor slow-delay-seconds)
   (service-poll-count :initform 0 :accessor slow-service-poll-count)
   (count-lock         :initform (sb-thread:make-mutex :name "slow-mock-count")
                       :reader slow-count-lock)))

(defmethod list-os-services :before ((b slow-mock-lilac-backend))
  (sb-thread:with-mutex ((slow-count-lock b))
    (incf (slow-service-poll-count b)))
  (sleep (slow-delay-seconds b)))

(defun make-sample-mock-backend ()
  (let* ((svc-logd (make-instance 'os-service
                                  :name :lilac-logd :state :running :pid 101
                                  :autostart t :restart-policy :always
                                  :description "Structured log daemon"))
         (svc-hostd (make-instance 'os-service
                                   :name :lilac-hostd :state :running :pid 102
                                   :autostart t :restart-policy :always
                                   :description "Host provider daemon"))
         (svc-generix (make-instance 'os-service
                                     :name :generix :state :running :pid 200
                                     :autostart t :generation-slot :desktop
                                     :active-generation "gen-002"
                                     :description "Generix desktop compositor"))
         (svc-crash (make-instance 'os-service
                                   :name :crash-svc :state :failed :pid nil
                                   :restart-count 3 :max-restarts 3
                                   :exit-status 42 :restart-policy :on-failure
                                   :description "Simulated crashing service"))
         (fault-42 (make-instance 'os-fault
                                  :id 42 :service :crash-svc
                                  :reason :max-restarts-exceeded
                                  :message "Exited with status 42"
                                  :exit-code 42 :timestamp 1700000042
                                  :restarts '(:restart :skip :reset-backoff)))
         (logs (list
                (make-instance 'os-log-record :seq 1 :source :kernel :timestamp 100
                               :level :debug :subsystem :drm :message "DRM probe")))
         (gens (list
                (make-instance 'os-generation :slot :desktop :id "gen-001"
                               :command '("/opt/generix/generix-desktop")
                               :status :known-good :known-good-p t
                               :description "Baseline Generix core")
                (make-instance 'os-generation :slot :desktop :id "gen-002"
                               :command '("/opt/generix/generix-desktop")
                               :status :trial :active-p t :trial-p t
                               :description "Trial Generix core")))
         (snaps (list
                 (make-instance 'os-snapshot :id "os-001" :subvol "@snapshots/os-001"
                                :status :known-good :known-good-p t :pinned-p t
                                :description "Known good root")
                 (make-instance 'os-snapshot :id "os-002" :subvol "@snapshots/os-002"
                                :status :trial :active-p t :trial-p t
                                :description "Trial root upgrade")))
         (links (list
                 (make-instance 'os-network-link :name "eth0" :operstate :up
                                :mac "52:54:00:12:34:56" :mtu 1500
                                :ipv4-addresses '("10.0.2.15/24")
                                :flags '(:up :broadcast :running))
                 (make-instance 'os-network-link :name "lo" :operstate :up
                                :mtu 65536 :ipv4-addresses '("127.0.0.1/8"))))
         (power (make-instance 'os-power-status
                               :ac-online-p t
                               :batteries '((:name "BAT0" :capacity 88 :status "Charging"))
                               :sleep-states '(:freeze :mem) :sleep-mode :mem
                               :backlights '((:name "intel_backlight" :percent 75))
                               :cpu-governor "schedutil" :profile :balanced))
         (sink (make-instance 'os-audio-node :id 48 :name "Built-in Audio"
                              :kind :sink :volume 0.65 :muted-p nil :default-p t :state :running))
         (source (make-instance 'os-audio-node :id 49 :name "Built-in Mic"
                                :kind :source :volume 0.80 :muted-p nil :default-p t :state :idle))
         (audio (make-instance 'os-audio-status
                               :backend-kind :pipewire
                               :sinks (list sink) :sources (list source)
                               :default-sink 48 :default-source 49))
         (sess (make-instance 'os-session
                              :id "sess-1" :user "lilac" :uid 1000 :gid 1000
                              :seat "seat0" :vt 1 :state :active
                              :runtime-dir "/run/user/1000"
                              :user-supervisor-pid 150 :started-at 1700000000)))
    (make-instance 'mock-lilac-backend
                   :services (list svc-logd svc-hostd svc-generix svc-crash)
                   :faults (list fault-42)
                   :logs logs
                   :generations gens
                   :snapshots snaps
                   :links links
                   :power power
                   :audio audio
                   :sessions (list sess))))

;;; ---------------------------------------------------------------------------
;;; 3. Exercise Bridge: Presentations, Inspector & Front Panel Badge
;;; ---------------------------------------------------------------------------

(defun collect-labels (node)
  (let ((acc nil))
    (labels ((walk (n)
               (when (typep n 'ui-label)
                 (push n acc))
               (when (typep n 'ui-container)
                 (dolist (c (ui-children n)) (walk c)))))
      (walk node))
    (nreverse acc)))

(defun check-inspector-action (mock object label expected-call)
  (let ((body (make-instance 'ui-vstack)))
    (inspect-object object body)
    (let ((button (find label (collect-labels body) :key #'ui-label-text :test #'string=)))
      (setf (mock-calls mock) nil)
      (when (typep button 'ui-button)
        (funcall (ui-action button) button))
      (check (format nil "~A inspector action ~A calls ~S" (type-of object) label expected-call)
             (equal (mock-calls mock) (list expected-call))))))

(let ((mock (make-sample-mock-backend))
      (prev-guests (list-foreign-guests)))
  (unwind-protect
       (let ((lilac.generix-bridge:*lilac-os-backend* mock))
         ;; Register a sample Pillar 4 foreign guest
         (clear-foreign-guests)
         (define-foreign-guest :firefox
           :runtime :flatpak
           :tier :sandboxed
           :command '("flatpak" "run" "org.mozilla.firefox")
           :wayland-p t :network-p t :gpu-p t :audio-p t
           :shared-paths '("~/Downloads"))

         ;; PRESENT-OBJECT and INSPECT-OBJECT on all bridged classes
         (let* ((sample-objects
                  (list
                   (cons 'lilac.generix-bridge:os-service-presentation (first (mock-services mock)))
                   (cons 'lilac.generix-bridge:os-fault-presentation (first (mock-faults mock)))
                   (cons 'lilac.generix-bridge:os-generation-presentation (first (mock-generations mock)))
                   (cons 'lilac.generix-bridge:os-snapshot-presentation (first (mock-snapshots mock)))
                   (cons 'lilac.generix-bridge:os-log-presentation (first (mock-logs mock)))
                   (cons 'lilac.generix-bridge:os-network-link-presentation (first (mock-links mock)))
                   (cons 'lilac.generix-bridge:os-power-status-presentation (mock-power mock))
                   (cons 'lilac.generix-bridge:os-audio-node-presentation (first (os-audio-sinks (mock-audio mock))))
                   (cons 'lilac.generix-bridge:os-session-presentation (first (mock-sessions mock)))
                   (cons 'lilac.generix-bridge:foreign-guest-presentation (find-foreign-guest :firefox)))))
           (dolist (pair sample-objects)
             (let ((expected-ptype (car pair))
                   (obj (cdr pair)))
               (multiple-value-bind (ptype label) (present-object obj)
                 (check (format nil "present-object works for ~A" (type-of obj))
                        (and (eq ptype expected-ptype)
                             (stringp label) (plusp (length label)))))
               (let ((body (make-instance 'ui-vstack)))
                 (inspect-object obj body)
                 (let ((labels (collect-labels body)))
                   (check (format nil "inspect-object populates UI widgets for ~A" (type-of obj))
                          (and (plusp (length (ui-children body)))
                               (>= (length labels) 3))))))))

         ;; Exercise the actions exposed by the object inspectors.
         (let ((service (find :lilac-hostd (mock-services mock) :key #'os-service-name))
               (generation (second (mock-generations mock)))
               (snapshot (second (mock-snapshots mock))))
           (check-inspector-action mock service "Stop" '(:stop-service :lilac-hostd))
           (check-inspector-action mock service "Start" '(:start-service :lilac-hostd))
           (check-inspector-action mock service "Restart" '(:restart-service :lilac-hostd))
           (check-inspector-action mock generation "Confirm Healthy" '(:confirm-generation-healthy :desktop))
           (check-inspector-action mock generation "Rollback" '(:rollback-generation :desktop :id nil))
           (check-inspector-action mock snapshot "Confirm Healthy" '(:os-confirm))
           (check-inspector-action mock snapshot "Rollback" '(:os-rollback :id "os-002")))

         ;; The badge follows the service and fault state across inspector actions.
         (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
           (check "front-panel badge reports pending fault"
                  (and (string= badge "LILAC !1 FAULT")
                       (eq state :fault))))

         (check-inspector-action mock (first (mock-faults mock)) "Invoke :RESTART"
                                 '(:invoke-restart 42 :restart))
         (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
           (check "front-panel badge reports 4/4 :OK after fault resolved"
                  (and (string= badge "LILAC 4/4")
                       (eq state :ok))))

         (stop-os-service mock :lilac-logd)
         (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
           (check "front-panel badge reports 3/4 :WARN when a service is stopped"
                  (and (string= badge "LILAC 3/4")
                       (eq state :warn))))
         (start-os-service mock :lilac-logd)

         ;; Exercise bar-widget polling & rendering headlessly
         (let ((widget (bw:find-bar-widget :lilac-os))
               (canvas (generix.canvas:make-rgba-canvas 200 40)))
           (unwind-protect
                (progn
                  (bw:bar-widget-poll widget 5000 nil)
                  (bw:bar-widget-render widget canvas 0 0 132 32 (generix.theme:active-theme) nil)
                  (check "status widget has no left-click action or hint"
                         (and (null (bw:bar-widget-handle-click widget 0 0 272 nil))
                              (string= "" (nth-value 1 (bw:bar-widget-mouse-doc widget nil)))))
                  (check "bar-widget-poll updates widget badge to LILAC 4/4 and renders"
                         (and (string= "LILAC 4/4" (lilac.generix-bridge:lilac-bar-badge widget))
                              (eq :ok (lilac.generix-bridge:lilac-bar-state widget)))))
             (generix.canvas:destroy-rgba-canvas canvas)))

         (setf (mock-offline-p mock) t)
         (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
           (check "front-panel badge degrades gracefully to LILAC offline on os-connection-error"
                  (and (string= badge "LILAC offline")
                       (eq state :offline))))

         ;; Non-blocking async bar widget polling (single-flight)
         (let* ((s1 (make-instance 'os-service :name :lilac-logd :state :running :pid 101))
                (s2 (make-instance 'os-service :name :lilac-hostd :state :running :pid 102))
                (slow (make-instance 'slow-mock-lilac-backend
                                     :delay-seconds 0.25
                                     :services (list s1 s2)))
                (widget (make-instance 'lilac.generix-bridge:lilac-os-bar-widget
                                       :id :lilac-os-test-async :label "LILAC Test")))
           (let ((lilac.generix-bridge:*lilac-os-backend* slow)
                 (lilac.generix-bridge:*lilac-bar-poll-mode* :async))
             (let ((t0 (get-internal-real-time)))
               (bw:bar-widget-poll widget 1000 nil)
               ;; Second poll past deadline while first worker is still in flight must NOT spawn a 2nd thread
               (bw:bar-widget-poll widget 5000 nil)
               (let ((elapsed (/ (- (get-internal-real-time) t0)
                                 (float internal-time-units-per-second 1.0d0))))
                 (check "bar-widget-poll returns immediately without blocking on slow backend"
                        (< elapsed 0.12d0))))
             ;; Wait for single background worker to publish immutable snapshot
             (let ((applied nil)
                   (deadline (+ (get-internal-real-time)
                                (* 3 internal-time-units-per-second))))
               (loop until (or applied (>= (get-internal-real-time) deadline))
                     do (if (bw:bar-widget-poll widget 5100 nil)
                            (setf applied t)
                            (sleep 0.02)))
               (check "bar-widget-poll applies published immutable snapshot with single-flight guarantee"
                      (and applied
                           (string= "LILAC 2/2" (lilac.generix-bridge:lilac-bar-badge widget))
                           (eq :ok (lilac.generix-bridge:lilac-bar-state widget))
                           (= 1 (slow-service-poll-count slow))))
               (check "steady-state bar-widget-poll returns NIL when snapshot unchanged"
                      (null (bw:bar-widget-poll widget 5200 nil)))))

           ;; Default :auto mode detects real I/O backend as blocking and runs async
           (let* ((io-backend (make-cl-init-backend :socket-path "/tmp/lilac-nonexistent-bar-test.sock"
                                                    :timeout-seconds 5.0))
                  (w2 (make-instance 'lilac.generix-bridge:lilac-os-bar-widget
                                     :id :lilac-os-test-auto :label "LILAC Auto"))
                  (lilac.generix-bridge:*lilac-os-backend* io-backend)
                  (lilac.generix-bridge:*lilac-bar-poll-mode* :auto))
             (let ((t0 (get-internal-real-time)))
               (bw:bar-widget-poll w2 1000 nil)
               (let ((elapsed (/ (- (get-internal-real-time) t0)
                                 (float internal-time-units-per-second 1.0d0))))
                 (check "bar-widget-poll :auto mode runs real cl-init-backend asynchronously without blocking"
                        (and (lilac.generix-bridge::%blocking-backend-p io-backend)
                             (not (lilac.generix-bridge::%blocking-backend-p mock))
                             (< elapsed 0.12d0)))))
             (let ((deadline (+ (get-internal-real-time)
                                (* 3 internal-time-units-per-second))))
               (loop until (or (string= "LILAC offline" (lilac.generix-bridge:lilac-bar-badge w2))
                               (>= (get-internal-real-time) deadline))
                     do (bw:bar-widget-poll w2 1100 nil)
                        (sleep 0.02))
               (check "async bar-widget-poll against offline cl-init-backend publishes LILAC offline"
                      (and (string= "LILAC offline" (lilac.generix-bridge:lilac-bar-badge w2))
                           (eq :offline (lilac.generix-bridge:lilac-bar-state w2))))))))
    ;; Restore foreign guest registry
    (clear-foreign-guests)
    (dolist (g prev-guests)
      (setf (gethash (guest-name g) cl-lblm::*foreign-guests*) g))))

;;; Optional end-to-end mock HAL smoke. The session hook, lock overlay and
;;; wire protocol are real. Neither PID 1 nor a host power file is involved.
(defclass test-sleep-session (session-provider) ()
  (:default-initargs :name :sleep-session))

(defmethod provider-list-sessions ((provider test-sleep-session))
  (list (make-instance 'os-session :id "sess-test" :state :active
                       :uid (sb-posix:geteuid) :compositor-pid (sb-posix:getpid))))

(defmethod provider-get-session ((provider test-sleep-session) id)
  (find id (provider-list-sessions provider) :key #'os-session-id :test #'equal))

(defun test-bridge-sleep (library)
  (let* ((dir (sb-posix:mkdtemp "/tmp/lilac-lock-XXXXXX"))
         (socket (format nil "~A/hostd.sock" dir))
         (state (format nil "~A/state" dir))
         (generix.hostd:*hostd-socket-path* socket)
         (old-id (uiop:getenv "XDG_SESSION_ID"))
         (session nil) (locked nil) (worker nil)
         (provider (make-linux-power-provider
                    :sys-power-dir dir :power-supply-dir dir :cpufreq-dir dir
                    :platform-profile-path state :backlight-dir dir
                    :sleep-sync
                    (lambda ()
                      (let ((engine (generix.session:session-engine session)))
                        (setf locked (and (generix.tier1:engine-locked-p engine)
                                          (/= 0 (generix.tier1:engine-lock-texture engine))))))))
         (srv (make-hostd-server :providers (list provider (make-instance 'test-sleep-session))
                                 :socket-path socket :policy-path nil
                                 :logd-socket-path (format nil "~A/missing.sock" dir))))
    (unwind-protect
         (progn
           (with-open-file (out state :direction :output) (write-line "freeze mem" out))
           (start-hostd-server srv)
           (setf worker (sb-thread:make-thread (lambda () (run-hostd srv :tick-seconds 0.01))))
           (sb-posix:setenv "XDG_SESSION_ID" "sess-test" 1)
           (setf session (generix.session:make-workspace-session
                          :library library :nested-p nil :headless-p t :width 800 :height 600
                          :launch-listener-p nil :launch-inspector-p nil))
           (lilac.generix-bridge::%start-power-bridge)
           (loop repeat 200 until (some #'cl-lblm::%power-watch (cl-lblm::%hostd-clients srv))
                 do (sleep 0.01) finally (assert (some #'cl-lblm::%power-watch (cl-lblm::%hostd-clients srv))))
           ;; Call ONLY the installed bridge hook, never Generix's system fallback.
           (assert (and lilac.generix-bridge::*power-handler*
                        (eq generix.session:*session-power-backend-fn*
                            lilac.generix-bridge::*power-handler*)))
           (funcall lilac.generix-bridge::*power-handler* :suspend)
           (loop repeat 150 until (cl-lblm::%power-last-wake provider)
                 do (generix.session:session-step session :timeout-ms 10) (sleep 0.01))
           (check "managed desktop renders the lock before sync and remains locked after mock wake"
                  (and locked (cl-lblm::%power-last-wake provider)
                       (equal "mem" (with-open-file (in state) (read-line in)))
                       (generix.tier1:engine-locked-p (generix.session:session-engine session)))))
      (lilac.generix-bridge::%stop-power-bridge)
      (when session (generix.session:destroy-desktop-session session))
      (if old-id (sb-posix:setenv "XDG_SESSION_ID" old-id 1) (sb-posix:unsetenv "XDG_SESSION_ID"))
      (setf (hostd-server-running-p srv) nil)
      (when worker (sb-thread:join-thread worker :timeout 2 :default nil))
      (stop-hostd-server srv)
      (sb-ext:delete-directory (format nil "~A/" dir) :recursive t))))

(let ((library (probe-file (merge-pathnames "build/libhal_mock.so"
                                            (asdf:system-source-directory "generix/core")))))
  (if library (test-bridge-sleep library)
      (format t "~&SKIP compositor lock test (Generix mock HAL unavailable)~%")))

(format t "~&~%Summary: ~D passed, ~D failed~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
