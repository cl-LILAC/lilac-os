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
                    (#:bw #:generix.bar-widgets)
                    (#:dm #:generix.desktop-menu)))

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
  (check "plugin registers desktop menu item :LILAC-OS-DESK"
         (not (null (dm:find-desktop-menu-item :lilac-os-desk))))
  (check "plugin registers bar widget :LILAC-OS"
         (not (null (bw:find-bar-widget :lilac-os))))
  (check "plugin registers application LILAC-OS-DESK and command OPEN-LILAC-OS-DESK"
         (let ((app-sym (find-symbol "LILAC-OS-DESK" :lilac.generix-bridge))
               (cmd-sym (find-symbol "OPEN-LILAC-OS-DESK" :lilac.generix-bridge)))
           (and app-sym (find-application app-sym)
                cmd-sym (find-command cmd-sym)))))

;; Verify clean unload leaves zero leaked registrations
(gp:unload-generix-plugin :lilac-os-bridge)
(check "unload removes plugin descriptor"
       (null (gp:find-generix-plugin :lilac-os-bridge)))
(check "unload removes desktop menu item :LILAC-OS-DESK"
       (null (dm:find-desktop-menu-item :lilac-os-desk)))
(check "unload removes bar widget :LILAC-OS"
       (null (bw:find-bar-widget :lilac-os)))
(check "unload removes application and command registrations"
       (let ((app-sym (find-symbol "LILAC-OS-DESK" :lilac.generix-bridge))
             (cmd-sym (find-symbol "OPEN-LILAC-OS-DESK" :lilac.generix-bridge)))
         (and (null (find-application app-sym))
              (null (find-command cmd-sym)))))

;; Reload via load-generix-plugin-file and then reload-generix-plugins
(let ((reloaded (gp:load-generix-plugin-file *plugin-path*)))
  (check "reload via load-generix-plugin-file restores :LOADED plugin, menu, and bar widget"
         (and reloaded
              (eq :loaded (gp:plugin-status reloaded))
              (dm:find-desktop-menu-item :lilac-os-desk)
              (bw:find-bar-widget :lilac-os))))

(gp:reload-generix-plugins :paths nil)
(let ((reloaded2 (gp:find-generix-plugin :lilac-os-bridge)))
  (check "reload-generix-plugins keeps plugin :LOADED with no duplicate registrations"
         (and reloaded2
              (eq :loaded (gp:plugin-status reloaded2))
              (= 1 (count :lilac-os (bw:list-bar-widgets) :key #'bw:bar-widget-id))
              (dm:find-desktop-menu-item :lilac-os-desk))))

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
   (dns         :initarg :dns       :initform nil :accessor mock-dns)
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

(defmethod reload-os-manifests ((b mock-lilac-backend) &key path dir)
  (%maybe-offline b :reload-manifests)
  (%record-call b :reload-manifests :path path :dir dir)
  (list :reloaded t :added nil :updated nil :total (length (mock-services b))))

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

(defun %level-rank (level)
  (or (position level '(:debug :info :warn :error)) 0))

(defmethod query-os-logs ((b mock-lilac-backend)
                          &key (limit 50) source min-level subsystem
                               since until contains data-key data-value after-seq)
  (declare (ignore subsystem since until contains data-key data-value after-seq))
  (%maybe-offline b :query-logs)
  (%record-call b :query-logs :limit limit :source source :min-level min-level)
  (let* ((min-rank (if min-level (%level-rank min-level) 0))
         (filtered (remove-if-not
                    (lambda (rec)
                      (and (or (null source) (eq source (os-log-source rec)))
                           (>= (%level-rank (os-log-level rec)) min-rank)))
                    (mock-logs b))))
    (subseq filtered 0 (min limit (length filtered)))))

(defmethod list-os-generations ((b mock-lilac-backend) &key slot)
  (%maybe-offline b :list-generations)
  (if slot
      (remove-if-not (lambda (g) (eq slot (os-generation-slot g))) (mock-generations b))
      (mock-generations b)))

(defmethod confirm-os-generation-healthy ((b mock-lilac-backend) slot)
  (%maybe-offline b :confirm-generation-healthy)
  (%record-call b :confirm-generation-healthy slot)
  (find slot (mock-generations b) :key #'os-generation-slot))

(defmethod rollback-os-generation ((b mock-lilac-backend) slot &key id)
  (%maybe-offline b :rollback-generation)
  (%record-call b :rollback-generation slot :id id)
  (list :slot slot :from "gen-002" :to (or id "gen-001") :rolled-back t))

(defmethod list-os-snapshots ((b mock-lilac-backend))
  (%maybe-offline b :list-snapshots)
  (mock-snapshots b))

(defmethod confirm-os-snapshot-healthy ((b mock-lilac-backend))
  (%maybe-offline b :os-confirm)
  (%record-call b :os-confirm)
  (first (mock-snapshots b)))

(defmethod rollback-os-snapshot ((b mock-lilac-backend) &key id)
  (%maybe-offline b :os-rollback)
  (%record-call b :os-rollback :id id)
  (list :rolled-back t :id (or id "os-001")))

(defmethod list-os-network-links ((b mock-lilac-backend))
  (%maybe-offline b :list-network-links)
  (mock-links b))

(defmethod os-network-dns ((b mock-lilac-backend))
  (%maybe-offline b :network-dns)
  (mock-dns b))

(defmethod get-os-power-status ((b mock-lilac-backend))
  (%maybe-offline b :power-status)
  (mock-power b))

(defmethod get-os-audio-status ((b mock-lilac-backend) &key runtime-dir)
  (declare (ignore runtime-dir))
  (%maybe-offline b :audio-status)
  (mock-audio b))

(defmethod list-os-sessions ((b mock-lilac-backend))
  (%maybe-offline b :list-sessions)
  (mock-sessions b))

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
         (svc-desk (make-instance 'os-service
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
                               :level :debug :subsystem :drm :message "DRM probe")
                (make-instance 'os-log-record :seq 2 :source :init :timestamp 101
                               :level :info :subsystem :cl-init :message "Started lilac-logd")
                (make-instance 'os-log-record :seq 3 :source :init :timestamp 102
                               :level :warn :subsystem :cl-init :message "crash-svc restarting")
                (make-instance 'os-log-record :seq 4 :source :app :timestamp 103
                               :level :error :subsystem :generix :message "Plugin warning test")))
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
         (dns (make-instance 'os-dns-config :nameservers '("10.0.2.3") :source :dhcp))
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
                   :services (list svc-logd svc-hostd svc-desk svc-crash)
                   :faults (list fault-42)
                   :logs logs
                   :generations gens
                   :snapshots snaps
                   :links links
                   :dns dns
                   :power power
                   :audio audio
                   :sessions (list sess))))

;;; ---------------------------------------------------------------------------
;;; 3. Exercise Bridge: Presentations, Inspector, Desk App & Front Panel Badge
;;; ---------------------------------------------------------------------------

(defun collect-label-texts (node)
  (let ((acc nil))
    (labels ((walk (n)
               (when (typep n 'ui-label)
                 (push (ui-label-text n) acc))
               (when (typep n 'ui-container)
                 (dolist (c (ui-children n)) (walk c)))))
      (walk node))
    (nreverse acc)))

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

         ;; 3a. PRESENT-OBJECT and INSPECT-OBJECT on all 9 bridged classes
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
                 (let ((texts (collect-label-texts body)))
                   (check (format nil "inspect-object populates UI widgets for ~A" (type-of obj))
                          (and (plusp (length (ui-children body)))
                               (>= (length texts) 3))))))))

         ;; 3b. Instantiate LILAC-OS-DESK-APP against mock backend & verify all 5 tabs
         (let ((app (make-instance 'lilac.generix-bridge:lilac-os-desk-app :backend mock)))
           (check "desk app initializes with 5 tabs"
                  (= 5 (length (ui-children (lilac.generix-bridge:desk-tabs app)))))
           (check "Services tab populated with all 4 mock services"
                  (= 4 (length (ui-rows (lilac.generix-bridge:desk-services-table app)))))
           (check "Faults tab populated with pending fault #42 and restart buttons"
                  (and (= 1 (length (ui-rows (lilac.generix-bridge:desk-faults-table app))))
                       (> (length (ui-children (lilac.generix-bridge:desk-fault-restarts-bar app))) 1)))
           (check "Logs tab populated with all 4 mock log records"
                  (= 4 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))
           (check "Generations tab populated with Gear-1 generations and Gear-2 snapshots"
                  (and (= 2 (length (ui-rows (lilac.generix-bridge:desk-generations-table app))))
                       (= 2 (length (ui-rows (lilac.generix-bridge:desk-snapshots-table app))))))
           (check "System tab populated with network, power, audio, and Pillar 4 guests"
                  (let ((guest-row (first (ui-rows (lilac.generix-bridge:desk-guests-table app)))))
                    (and (>= (length (ui-rows (lilac.generix-bridge:desk-system-table app))) 5)
                         (= 1 (length (ui-rows (lilac.generix-bridge:desk-guests-table app))))
                         (string= "sandboxed" (third guest-row))
                         (search "gpu" (fifth guest-row))
                         (search "audio" (fifth guest-row))
                         (search "10.0.2.3" (ui-label-text (lilac.generix-bridge:desk-net-summary-label app)))
                         (search "AC online" (ui-label-text (lilac.generix-bridge:desk-power-summary-label app)))
                         (search "pipewire" (ui-label-text (lilac.generix-bridge:desk-audio-summary-label app)))
                         (search "sess-1" (ui-label-text (lilac.generix-bridge:desk-session-summary-label app))))))

           ;; Headless layout & paint across all 5 tabs
           (let ((canvas (generix.canvas:make-rgba-canvas 960 640))
                 (root (ui-app-root app))
                 (tabs (lilac.generix-bridge:desk-tabs app)))
             (unwind-protect
                  (progn
                    (dotimes (idx 5)
                      (setf (ui-selected-index tabs) idx)
                      (ui-layout root 0 0 960 640)
                      (ui-render root canvas (generix.theme:active-theme) root))
                    (setf (ui-selected-index tabs) 0)
                    (check "all 5 tabs lay out and render headlessly without error" t))
               (generix.canvas:destroy-rgba-canvas canvas)))

           ;; 3c. Interactive service start / stop / restart / reload
           (setf (mock-calls mock) nil
                 (ui-value (lilac.generix-bridge:desk-services-table app))
                 (find :lilac-hostd (mock-services mock) :key #'os-service-name))
           (lilac.generix-bridge:stop-selected-service app)
           (check "stop-selected-service reaches backend and updates service state"
                  (and (find '(:stop-service :lilac-hostd) (mock-calls mock) :test #'equal)
                       (eq :stopped (os-service-state (find :lilac-hostd (mock-services mock) :key #'os-service-name)))
                       (search "Stopped" (ui-label-text (lilac.generix-bridge:desk-status-label app)))))
           (lilac.generix-bridge:start-selected-service app)
           (check "start-selected-service reaches backend and updates service state"
                  (and (find '(:start-service :lilac-hostd) (mock-calls mock) :test #'equal)
                       (eq :running (os-service-state (find :lilac-hostd (mock-services mock) :key #'os-service-name)))
                       (search "Started" (ui-label-text (lilac.generix-bridge:desk-status-label app)))))
           (lilac.generix-bridge:restart-selected-service app)
           (check "restart-selected-service reaches backend"
                  (and (find '(:restart-service :lilac-hostd) (mock-calls mock) :test #'equal)
                       (search "Restarted" (ui-label-text (lilac.generix-bridge:desk-status-label app)))))
           (lilac.generix-bridge:reload-service-manifests app)
           (check "reload-service-manifests reaches backend"
                  (and (find :reload-manifests (mock-calls mock) :key #'car)
                       (search "Reloaded" (ui-label-text (lilac.generix-bridge:desk-status-label app)))))

           ;; Scope toggle degrades cleanly when user-init backend is absent
           (check "desk-toggle-scope stays :SYSTEM gracefully when user-init backend absent"
                  (and (eq :system (lilac.generix-bridge:desk-toggle-scope app))
                       (not (ui-enabled-p (lilac.generix-bridge:desk-scope-button app)))))

           ;; 3d. Front panel badge with 1 pending fault
           (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
             (check "front-panel badge reports pending fault"
                    (and (string= badge "LILAC !1 FAULT")
                         (eq state :fault))))

           ;; 3e. Interactive fault restart invocation resolves fault & updates UI status
           (setf (ui-value (lilac.generix-bridge:desk-faults-table app)) (first (mock-faults mock)))
           (let ((res (lilac.generix-bridge:invoke-selected-fault-restart app :restart)))
             (check "invoke-selected-fault-restart resolves fault on mock backend"
                    (and (getf res :resolved)
                         (null (mock-faults mock))
                         (null (ui-rows (lilac.generix-bridge:desk-faults-table app)))))
             (check "invoke-selected-fault-restart updates desk status label"
                    (and (search "#42" (ui-label-text (lilac.generix-bridge:desk-status-label app)))
                         (search "RESTART" (ui-label-text (lilac.generix-bridge:desk-status-label app))))))

           ;; 3f. Front panel badge with 0 faults (all 4 running vs partial running)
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
                    (check "bar-widget-poll updates widget badge to LILAC 4/4 and renders"
                           (and (string= "LILAC 4/4" (lilac.generix-bridge:lilac-bar-badge widget))
                                (eq :ok (lilac.generix-bridge:lilac-bar-state widget)))))
               (generix.canvas:destroy-rgba-canvas canvas)))

           ;; 3g. Log source & level filter cycling
           (setf (mock-calls mock) nil)
           (lilac.generix-bridge:cycle-log-source-filter app)
           (let ((last-q (find :query-logs (mock-calls mock) :key #'car)))
             (check "log source filter cycles All -> Init and queries backend with :SOURCE :INIT"
                    (and (eq :init (lilac.generix-bridge:desk-log-source-filter app))
                         (string= "Source: Init" (ui-label-text (lilac.generix-bridge:desk-log-source-button app)))
                         (eq :init (getf (rest last-q) :source))
                         (= 2 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))))
           (lilac.generix-bridge:cycle-log-source-filter app) ; :kernel
           (check "log source filter cycles Init -> Kernel"
                  (and (eq :kernel (lilac.generix-bridge:desk-log-source-filter app))
                       (= 1 (length (ui-rows (lilac.generix-bridge:desk-logs-table app))))))
           (lilac.generix-bridge:cycle-log-source-filter app) ; :app
           (check "log source filter cycles Kernel -> App"
                  (and (eq :app (lilac.generix-bridge:desk-log-source-filter app))
                       (= 1 (length (ui-rows (lilac.generix-bridge:desk-logs-table app))))))
           (lilac.generix-bridge:cycle-log-source-filter app) ; nil (All)
           (check "log source filter wraps App -> All"
                  (and (null (lilac.generix-bridge:desk-log-source-filter app))
                       (= 4 (length (ui-rows (lilac.generix-bridge:desk-logs-table app))))))

           (setf (mock-calls mock) nil)
           (lilac.generix-bridge:cycle-log-level-filter app) ; :info
           (let ((last-q (find :query-logs (mock-calls mock) :key #'car)))
             (check "log level filter cycles Debug -> Info and queries :MIN-LEVEL :INFO"
                    (and (eq :info (lilac.generix-bridge:desk-log-level-filter app))
                         (string= "Level: Info" (ui-label-text (lilac.generix-bridge:desk-log-level-button app)))
                         (eq :info (getf (rest last-q) :min-level))
                         (= 3 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))))
           (lilac.generix-bridge:cycle-log-level-filter app) ; :warn
           (check "log level filter cycles Info -> Warn (2 records)"
                  (= 2 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))
           (lilac.generix-bridge:cycle-log-level-filter app) ; :error
           (check "log level filter cycles Warn -> Error (1 record)"
                  (= 1 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))
           (lilac.generix-bridge:cycle-log-level-filter app) ; :debug
           (check "log level filter wraps Error -> Debug (4 records)"
                  (= 4 (length (ui-rows (lilac.generix-bridge:desk-logs-table app)))))

           ;; 3h. Generations & Snapshots Confirm Healthy + Rollback
           (setf (ui-value (lilac.generix-bridge:desk-generations-table app))
                 (second (mock-generations mock))
                 (lilac.generix-bridge::%desk-last-gen-selection app)
                 (second (mock-generations mock)))
           (lilac.generix-bridge:confirm-selected-generation-or-snapshot app)
           (check "Confirm Healthy reaches confirm-os-generation-healthy for Gear-1"
                  (find '(:confirm-generation-healthy :desktop) (mock-calls mock) :test #'equal))
           (lilac.generix-bridge:rollback-selected-generation-or-snapshot app)
           (check "Rollback reaches rollback-os-generation for Gear-1"
                  (find :rollback-generation (mock-calls mock) :key #'car))

           (setf (ui-value (lilac.generix-bridge:desk-snapshots-table app))
                 (second (mock-snapshots mock))
                 (lilac.generix-bridge::%desk-last-gen-selection app)
                 (second (mock-snapshots mock)))
           (lilac.generix-bridge:confirm-selected-generation-or-snapshot app)
           (check "Confirm Healthy reaches confirm-os-snapshot-healthy for Gear-2"
                  (find :os-confirm (mock-calls mock) :key #'car))
           (lilac.generix-bridge:rollback-selected-generation-or-snapshot app)
           (check "Rollback reaches rollback-os-snapshot for Gear-2"
                  (find :os-rollback (mock-calls mock) :key #'car))

           ;; 3i. Graceful degradation on OS-CONNECTION-ERROR (offline)
           (setf (mock-offline-p mock) t)
           (lilac.generix-bridge:refresh-lilac-os-desk app)
           (check "refresh degrades gracefully on os-connection-error with offline status"
                  (and (null (ui-rows (lilac.generix-bridge:desk-services-table app)))
                       (search "Offline" (ui-label-text (lilac.generix-bridge:desk-status-label app)))))
           (multiple-value-bind (badge state) (lilac.generix-bridge:compute-lilac-os-badge mock)
             (check "front-panel badge degrades gracefully to LILAC offline on os-connection-error"
                    (and (string= badge "LILAC offline")
                         (eq state :offline)))))

         ;; Full Generix installations have a single generation manager. This
         ;; plugin also supports older standalone generix/core installations.
         (let* ((hook 'lilac.generix-bridge::%desk-epoch-opener)
                (saved (symbol-function hook)) (opened nil))
           (unwind-protect
                (progn
                  (setf (symbol-function hook) (lambda ()
                                                 (lambda (&key view) (setf opened view))))
                  (let* ((app (make-instance 'lilac.generix-bridge:lilac-os-desk-app :backend mock))
                         (tabs (lilac.generix-bridge:desk-tabs app))
                         (button (ui-find-node tabs :desk-epoch)))
                    (check "With Epoch installed the desk drops its duplicate generation controls"
                           (and (= 4 (length (ui-children tabs))) button
                                (null (ui-rows (lilac.generix-bridge:desk-generations-table app)))))
                    (when button (generix.ui::activate button))
                    (check "OS Desk hands generation management to Epoch" (eq opened :local))))
             (setf (symbol-function hook) saved)))

         ;; 3j. Scope toggle between System PID 1 and User Session when system-user-init-backend present
         (let* ((sys-mock (make-sample-mock-backend))
                (user-svc (make-instance 'os-service :name :pipewire :state :running :pid 501))
                (user-mock (make-instance 'mock-lilac-backend :services (list user-svc)))
                (composite (make-lilac-system-backend
                            :init-backend sys-mock
                            :user-init-backend user-mock
                            :logd-backend sys-mock
                            :host-backend sys-mock
                            :fallback-host-backend nil))
                (scoped-app (make-instance 'lilac.generix-bridge:lilac-os-desk-app :backend composite)))
           (check "scope button enabled when system-user-init-backend is present"
                  (and (ui-enabled-p (lilac.generix-bridge:desk-scope-button scoped-app))
                       (eq :system (lilac.generix-bridge:desk-scope scoped-app))
                       (= 4 (length (ui-rows (lilac.generix-bridge:desk-services-table scoped-app))))))
           (lilac.generix-bridge:desk-toggle-scope scoped-app)
           (check "desk-toggle-scope switches to :USER and lists user-session services"
                  (and (eq :user (lilac.generix-bridge:desk-scope scoped-app))
                       (= 1 (length (ui-rows (lilac.generix-bridge:desk-services-table scoped-app))))
                       (eq :pipewire (os-service-name (caar (ui-rows (lilac.generix-bridge:desk-services-table scoped-app)))))))
           (lilac.generix-bridge:desk-toggle-scope scoped-app)
           (check "desk-toggle-scope switches back to :SYSTEM"
                  (and (eq :system (lilac.generix-bridge:desk-scope scoped-app))
                       (= 4 (length (ui-rows (lilac.generix-bridge:desk-services-table scoped-app)))))))

         ;; 3k. Non-blocking async bar widget polling (single-flight) & async desk refresh
         (let* ((s1 (make-instance 'os-service :name :lilac-logd :state :running :pid 101))
                (s2 (make-instance 'os-service :name :lilac-hostd :state :running :pid 102))
                (slow (make-instance 'slow-mock-lilac-backend
                                     :delay-seconds 0.25
                                     :services (list s1 s2)
                                     :faults nil
                                     :logs nil
                                     :generations nil
                                     :snapshots nil
                                     :links nil
                                     :dns (make-instance 'os-dns-config :nameservers nil :source :mock)
                                     :power (make-instance 'os-power-status :ac-online-p t :profile :balanced)
                                     :audio (make-instance 'os-audio-status :backend-kind :none)))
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
                           (eq :offline (lilac.generix-bridge:lilac-bar-state w2))))))

           ;; Non-blocking async desk refresh (:sync nil)
           (let ((desk (make-instance 'lilac.generix-bridge:lilac-os-desk-app
                                      :backend slow :auto-refresh nil)))
             (let ((t0 (get-internal-real-time)))
               (lilac.generix-bridge:refresh-lilac-os-desk desk :sync nil)
               (let ((elapsed (/ (- (get-internal-real-time) t0)
                                 (float internal-time-units-per-second 1.0d0))))
                 (check "refresh-lilac-os-desk :sync nil returns immediately without blocking"
                        (and (< elapsed 0.12d0)
                             (string= "Refreshing..."
                                      (ui-label-text (lilac.generix-bridge:desk-status-label desk)))))))
             (let ((applied nil)
                   (deadline (+ (get-internal-real-time)
                                (* 3 internal-time-units-per-second))))
               (loop until (or applied (>= (get-internal-real-time) deadline))
                     do (if (lilac.generix-bridge:apply-pending-desk-refresh desk)
                            (setf applied t)
                            (sleep 0.02)))
               (check "apply-pending-desk-refresh populates desk tables after async worker finishes"
                      (and applied
                           (= 2 (length (ui-rows (lilac.generix-bridge:desk-services-table desk))))
                           (search "Synced 2 services"
                                   (ui-label-text (lilac.generix-bridge:desk-status-label desk)))))))))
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
