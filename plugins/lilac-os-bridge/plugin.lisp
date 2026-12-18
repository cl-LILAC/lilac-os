;;;; External Generix plugin bridging cl-lblm (LILAC OS) into a live Generix
;;;; session with zero hard coupling in Generix.
;;;;
;;;; Provides:
;;;;   - First-class Presentations & Object Inspector views for 9 cl-lblm CLOS classes
;;;;   - Interactive LILAC OS Desk (Services, Faults, Logs, System, Epoch link)
;;;;   - Front Panel / Top Strip :lilac-os status instrument
;;;;   - Desktop Menu entry (:lilac-os-desk) and OPEN-LILAC-OS-DESK command

(eval-when (:compile-toplevel :load-toplevel :execute)
  (unless (find-package :cl-lblm)
    (let* ((env-asd (sb-ext:posix-getenv "LILAC_OS_ASD"))
           (rel-asd (when *load-truename*
                      (merge-pathnames "../../cl-lblm.asd"
                                       (make-pathname :name nil :type nil
                                                      :defaults *load-truename*))))
           (candidates (remove nil (list (and env-asd (plusp (length env-asd)) env-asd)
                                         "/opt/lilac-os/cl-lblm.asd"
                                         rel-asd)))
           (found (loop for cand in candidates
                        for path = (ignore-errors (probe-file cand))
                        when path return path)))
      (unless found
        (error "lilac-os-bridge: CL-LBLM is not loaded and cl-lblm.asd was not found"))
      (asdf:load-asd found)
      (asdf:load-system :cl-lblm))))

(defpackage #:lilac.generix-bridge
  (:use #:cl #:generix.protocol #:generix.ui)
  (:local-nicknames (#:bw #:generix.bar-widgets)
                    (#:canvas #:generix.canvas)
                    (#:theme #:generix.theme))
  (:export
   ;; Dynamic backend hook
   #:*lilac-os-backend*
   #:current-lilac-os-backend
   #:reset-lilac-os-backend
   ;; Presentation types
   #:os-service-presentation
   #:os-fault-presentation
   #:os-generation-presentation
   #:os-snapshot-presentation
   #:os-log-presentation
   #:os-network-link-presentation
   #:os-power-status-presentation
   #:os-audio-node-presentation
   #:os-session-presentation
   #:foreign-guest-presentation
   ;; LILAC OS Desk application & interactive API
   #:lilac-os-desk
   #:lilac-os-desk-app
   #:open-lilac-os-desk
   #:refresh-lilac-os-desk
   #:apply-pending-desk-refresh
   #:desk-backend
   #:desk-scope
   #:desk-toggle-scope
   #:desk-tabs
   #:desk-services-table
   #:desk-faults-table
   #:desk-fault-restarts-bar
   #:desk-logs-table
   #:desk-generations-table
   #:desk-snapshots-table
   #:desk-system-table
   #:desk-guests-table
   #:desk-status-label
   #:desk-scope-button
   #:desk-log-source-button
   #:desk-log-level-button
   #:desk-log-source-filter
   #:desk-log-level-filter
   #:desk-net-summary-label
   #:desk-power-summary-label
   #:desk-audio-summary-label
   #:desk-session-summary-label
   #:cycle-log-source-filter
   #:cycle-log-level-filter
   #:start-selected-service
   #:stop-selected-service
   #:restart-selected-service
   #:reload-service-manifests
   #:invoke-selected-fault-restart
   #:confirm-selected-generation-or-snapshot
   #:rollback-selected-generation-or-snapshot
   ;; Front Panel status instrument
   #:*lilac-bar-poll-mode*
   #:lilac-os-bar-widget
   #:compute-lilac-os-badge
   #:lilac-bar-badge
   #:lilac-bar-state
   #:lilac-bar-refresh))

(in-package #:lilac.generix-bridge)

;;; ---------------------------------------------------------------------------
;;; 1. Backend Access & Safe Optional Accessors
;;; ---------------------------------------------------------------------------

(defvar *lilac-os-backend* nil
  "Active CL-LBLM:OS-BACKEND used by the LILAC OS bridge.
When NIL, CURRENT-LILAC-OS-BACKEND lazily constructs (CL-LBLM:MAKE-LILAC-SYSTEM-BACKEND).")

(defvar *default-lilac-os-backend* nil)

(defun current-lilac-os-backend ()
  "Return the active CL-LBLM:OS-BACKEND, lazily creating a LILAC-SYSTEM-BACKEND
with automatic user-session cl-init discovery when XDG_RUNTIME_DIR is set."
  (or *lilac-os-backend*
      *default-lilac-os-backend*
      (setf *default-lilac-os-backend*
            (let ((user-sock (let ((sym (find-symbol "DEFAULT-USER-INIT-SOCKET-PATH" :cl-lblm)))
                               (when (and sym (fboundp sym))
                                 (funcall (symbol-function sym))))))
              (if user-sock
                  (cl-lblm:make-lilac-system-backend :user-init-socket-path user-sock)
                  (cl-lblm:make-lilac-system-backend))))))

(defun reset-lilac-os-backend ()
  "Discard any lazily constructed default backend instance."
  (setf *default-lilac-os-backend* nil))

(defun %blocking-backend-p (backend)
  "Return T if BACKEND (or any sub-backend of a LILAC-SYSTEM-BACKEND) performs blocking socket/OS I/O."
  (cond
    ((null backend) nil)
    ((typep backend 'cl-lblm:lilac-system-backend)
     (or (%blocking-backend-p (cl-lblm:system-init-backend backend))
         (%blocking-backend-p (cl-lblm:system-user-init-backend backend))
         (%blocking-backend-p (cl-lblm:system-logd-backend backend))
         (%blocking-backend-p (cl-lblm:system-host-backend backend))
         (%blocking-backend-p (cl-lblm:system-fallback-host-backend backend))))
    ((or (typep backend 'cl-lblm:cl-init-backend)
         (typep backend 'cl-lblm:logd-backend)
         (typep backend 'cl-lblm:hostd-backend)
         (typep backend 'cl-lblm:linux-host-backend))
     t)
    (t nil)))

(defun %live-session-p ()
  "Return T when an active Generix desktop session is running."
  (let* ((pkg (find-package :generix.session))
         (sym (and pkg (find-symbol "*ACTIVE-SESSION*" pkg))))
    (and sym (boundp sym) (not (null (symbol-value sym))))))

(defun %safe-accessor (symbol object &optional default)
  "Call SYMBOL on OBJECT when SYMBOL is fboundp; return DEFAULT on error or absence."
  (if (and symbol (fboundp symbol) object)
      (handler-case (funcall (symbol-function symbol) object)
        (error () default))
      default))

(defun %user-init-backend (backend)
  "Return the user-session cl-init backend from BACKEND when supported and present."
  (let ((sym (find-symbol "SYSTEM-USER-INIT-BACKEND" :cl-lblm)))
    (when sym
      (%safe-accessor sym backend nil))))

(defun %format-error-summary (condition)
  (typecase condition
    (cl-lblm:os-backend-error
     (or (cl-lblm:os-error-message condition) (princ-to-string condition)))
    (t (princ-to-string condition))))

(defun %inspect-if-live (object)
  "Open OBJECT in Generix's Object Inspector only when an active desktop session exists."
  (let* ((pkg (find-package :generix.session))
         (sym (and pkg (find-symbol "*ACTIVE-SESSION*" pkg))))
    (when (and object sym (boundp sym) (symbol-value sym)
               (find-command 'inspect-anything))
      (ignore-errors (invoke-command 'inspect-anything object)))))

(defun %join-strings (items &optional (sep ", "))
  (with-output-to-string (out)
    (loop for (item . more) on items do
      (princ item out)
      (when more (write-string sep out)))))

(defun %format-keyword-name (kw &optional (fallback "-"))
  (if kw (string-downcase (princ-to-string kw)) fallback))

(defun %guest-flags-list (guest)
  (let ((flags nil))
    (when (cl-lblm:guest-wayland-p guest) (push "wayland" flags))
    (when (cl-lblm:guest-network-p guest) (push "net" flags))
    (when (%safe-accessor (find-symbol "GUEST-GPU-P" :cl-lblm) guest nil) (push "gpu" flags))
    (when (%safe-accessor (find-symbol "GUEST-AUDIO-P" :cl-lblm) guest nil) (push "audio" flags))
    (when (%safe-accessor (find-symbol "GUEST-XWAYLAND-P" :cl-lblm) guest nil) (push "xwayland" flags))
    (when (%safe-accessor (find-symbol "GUEST-INPUT-DEVICES-P" :cl-lblm) guest nil) (push "input" flags))
    (when (%safe-accessor (find-symbol "GUEST-RT-AUDIO-P" :cl-lblm) guest nil) (push "rt-audio" flags))
    (nreverse flags)))

(defun %generation-flags-string (active-p known-good-p trial-p unhealthy-p &optional pinned-p)
  (let ((flags nil))
    (when active-p (push "active" flags))
    (when known-good-p (push "known-good" flags))
    (when trial-p (push "trial" flags))
    (when unhealthy-p (push "unhealthy" flags))
    (when pinned-p (push "pinned" flags))
    (if flags (%join-strings (nreverse flags) " ") "-")))

;;; ---------------------------------------------------------------------------
;;; 2. First-Class Generix Presentation Types, PRESENT-OBJECT & INSPECT-OBJECT
;;; ---------------------------------------------------------------------------

(define-presentation-type os-service-presentation (presentation-object)
  "A supervised LILAC OS service (CL-LBLM:OS-SERVICE).")
(define-presentation-type os-fault-presentation (presentation-object)
  "A pending LILAC OS service fault with interactive restarts (CL-LBLM:OS-FAULT).")
(define-presentation-type os-generation-presentation (presentation-object)
  "A Gear-1 core service generation (CL-LBLM:OS-GENERATION).")
(define-presentation-type os-snapshot-presentation (presentation-object)
  "A Gear-2 bootable OS filesystem snapshot (CL-LBLM:OS-SNAPSHOT).")
(define-presentation-type os-log-presentation (presentation-object)
  "A structured lilac-logd log record (CL-LBLM:OS-LOG-RECORD).")
(define-presentation-type os-network-link-presentation (presentation-object)
  "A host network interface (CL-LBLM:OS-NETWORK-LINK).")
(define-presentation-type os-power-status-presentation (presentation-object)
  "A live host power, battery, backlight, and profile snapshot (CL-LBLM:OS-POWER-STATUS).")
(define-presentation-type os-audio-node-presentation (presentation-object)
  "A host audio sink or source node (CL-LBLM:OS-AUDIO-NODE).")
(define-presentation-type os-session-presentation (presentation-object)
  "An active LILAC OS login session (CL-LBLM:OS-SESSION).")
(define-presentation-type foreign-guest-presentation (presentation-object)
  "A Pillar 4 contained foreign Linux application descriptor (CL-LBLM:FOREIGN-GUEST-APP).")

(defmethod present-object ((obj cl-lblm:os-service))
  (values 'os-service-presentation
          (format nil "#<OS-SERVICE ~S ~A~@[ pid=~D~]>"
                  (cl-lblm:os-service-name obj)
                  (cl-lblm:os-service-state obj)
                  (cl-lblm:os-service-pid obj))))

(defmethod present-object ((obj cl-lblm:os-fault))
  (values 'os-fault-presentation
          (format nil "#<OS-FAULT #~D ~S ~A>"
                  (cl-lblm:os-fault-id obj)
                  (cl-lblm:os-fault-service obj)
                  (cl-lblm:os-fault-reason obj))))

(defmethod present-object ((obj cl-lblm:os-generation))
  (values 'os-generation-presentation
          (format nil "#<OS-GENERATION ~S/~A ~A>"
                  (cl-lblm:os-generation-slot obj)
                  (cl-lblm:os-generation-id obj)
                  (cl-lblm:os-generation-status obj))))

(defmethod present-object ((obj cl-lblm:os-snapshot))
  (values 'os-snapshot-presentation
          (format nil "#<OS-SNAPSHOT ~A ~A>"
                  (cl-lblm:os-snapshot-id obj)
                  (cl-lblm:os-snapshot-status obj))))

(defmethod present-object ((obj cl-lblm:os-log-record))
  (values 'os-log-presentation
          (format nil "#<OS-LOG ~@[#~D ~]~A/~A ~A>"
                  (cl-lblm:os-log-seq obj)
                  (or (cl-lblm:os-log-source obj) :sys)
                  (cl-lblm:os-log-level obj)
                  (cl-lblm:os-log-subsystem obj))))

(defmethod present-object ((obj cl-lblm:os-network-link))
  (values 'os-network-link-presentation
          (format nil "#<OS-NET-LINK ~A ~A>"
                  (cl-lblm:os-network-link-name obj)
                  (cl-lblm:os-network-link-operstate obj))))

(defmethod present-object ((obj cl-lblm:os-power-status))
  (values 'os-power-status-presentation
          (format nil "#<OS-POWER ac=~A profile=~A>"
                  (cl-lblm:os-power-ac-online-p obj)
                  (cl-lblm:os-power-profile obj))))

(defmethod present-object ((obj cl-lblm:os-audio-node))
  (values 'os-audio-node-presentation
          (format nil "#<OS-AUDIO ~A #~A ~A>"
                  (cl-lblm:os-audio-node-kind obj)
                  (cl-lblm:os-audio-node-id obj)
                  (cl-lblm:os-audio-node-name obj))))

(defmethod present-object ((obj cl-lblm:os-session))
  (values 'os-session-presentation
          (format nil "#<OS-SESSION ~A ~A@~A ~A>"
                  (cl-lblm:os-session-id obj)
                  (cl-lblm:os-session-user obj)
                  (cl-lblm:os-session-seat obj)
                  (cl-lblm:os-session-state obj))))

(defmethod present-object ((obj cl-lblm:foreign-guest-app))
  (values 'foreign-guest-presentation
          (format nil "#<FOREIGN-GUEST ~S ~A>"
                  (cl-lblm:guest-name obj)
                  (cl-lblm:guest-runtime obj))))

(defun %inspector-label (text &optional color-role)
  (make-instance 'ui-label :text text :color-role color-role))

(defun %inspector-button (label thunk)
  (make-instance 'ui-button :label label
                            :action (lambda (node)
                                      (declare (ignore node))
                                      (funcall thunk))))

(defun %set-inspector-widgets (body widgets)
  (ui-rebuild-children body widgets)
  body)

(defmethod inspect-object ((obj cl-lblm:os-service) (body ui-vstack))
  (let* ((status-line (%inspector-label ""))
         (name (cl-lblm:os-service-name obj))
         (widgets
           (list
            (%inspector-label (format nil "Service   ~S" name) :accent)
            (%inspector-label (format nil "State   ~S   PID   ~A   Autostart   ~A"
                                      (cl-lblm:os-service-state obj)
                                      (or (cl-lblm:os-service-pid obj) "-")
                                      (if (cl-lblm:os-service-autostart obj) "yes" "no")))
            (%inspector-label (format nil "Restarts   ~D~@[/~D~]   Policy   ~A   Exit   ~A"
                                      (cl-lblm:os-service-restart-count obj)
                                      (cl-lblm:os-service-max-restarts obj)
                                      (or (cl-lblm:os-service-restart-policy obj) "-")
                                      (or (cl-lblm:os-service-exit-status obj) "-")))
            (%inspector-label (format nil "Generation   ~A / ~A"
                                      (or (cl-lblm:os-service-generation-slot obj) "-")
                                      (or (cl-lblm:os-service-active-generation obj) "-")))
            (%inspector-label (format nil "Command   ~S" (cl-lblm:os-service-command obj)))
            (%inspector-label (format nil "Dependencies   ~S" (cl-lblm:os-service-dependencies obj)))
            (%inspector-label (format nil "Cgroup   ~A" (or (cl-lblm:os-service-cgroup obj) "-")))
            (%inspector-label (format nil "Description   ~A" (cl-lblm:os-service-description obj)))
            (make-instance 'ui-hstack :gap 6 :padding 2
              :children (list
                         (%inspector-button "Start"
                           (lambda ()
                             (handler-case
                                 (progn
                                   (cl-lblm:start-os-service (current-lilac-os-backend) name)
                                   (setf (ui-label-text status-line) (format nil "Started ~S" name)))
                               (error (c)
                                 (setf (ui-label-text status-line) (%format-error-summary c))))))
                         (%inspector-button "Stop"
                           (lambda ()
                             (handler-case
                                 (progn
                                   (cl-lblm:stop-os-service (current-lilac-os-backend) name)
                                   (setf (ui-label-text status-line) (format nil "Stopped ~S" name)))
                               (error (c)
                                 (setf (ui-label-text status-line) (%format-error-summary c))))))
                         (%inspector-button "Restart"
                           (lambda ()
                             (handler-case
                                 (progn
                                   (cl-lblm:restart-os-service (current-lilac-os-backend) name)
                                   (setf (ui-label-text status-line) (format nil "Restarted ~S" name)))
                               (error (c)
                                 (setf (ui-label-text status-line) (%format-error-summary c))))))))
            status-line)))
    (%set-inspector-widgets body widgets)))

(defmethod inspect-object ((obj cl-lblm:os-fault) (body ui-vstack))
  (let* ((status-line (%inspector-label ""))
         (fid (cl-lblm:os-fault-id obj))
         (restarts (cl-lblm:os-fault-restarts obj))
         (restart-buttons
           (loop for r in restarts
                 collect (let ((rname r))
                           (%inspector-button (format nil "Invoke ~S" rname)
                             (lambda ()
                               (handler-case
                                   (progn
                                     (cl-lblm:invoke-os-restart (current-lilac-os-backend) fid rname)
                                     (setf (ui-label-text status-line)
                                           (format nil "Invoked ~S on fault #~D" rname fid)))
                                 (error (c)
                                   (setf (ui-label-text status-line) (%format-error-summary c))))))))))
    (%set-inspector-widgets
     body
     (append
      (list
       (%inspector-label (format nil "Fault #~D   Service ~S" fid (cl-lblm:os-fault-service obj)) :err)
       (%inspector-label (format nil "Reason   ~S   Exit   ~A"
                                 (cl-lblm:os-fault-reason obj)
                                 (or (cl-lblm:os-fault-exit-code obj) "-")))
       (%inspector-label (format nil "Message   ~A" (cl-lblm:os-fault-message obj)))
       (%inspector-label (format nil "Timestamp   ~A" (cl-lblm:os-fault-timestamp obj)))
       (%inspector-label (format nil "Restarts   ~S" restarts)))
      (when restart-buttons
        (list (make-instance 'ui-hstack :gap 6 :padding 2 :children restart-buttons)))
      (list status-line)))))

(defmethod inspect-object ((obj cl-lblm:os-generation) (body ui-vstack))
  (let* ((status-line (%inspector-label ""))
         (slot (cl-lblm:os-generation-slot obj))
         (id (cl-lblm:os-generation-id obj)))
    (%set-inspector-widgets
     body
     (list
      (%inspector-label (format nil "Generation   ~S / ~A" slot id) :accent)
      (%inspector-label (format nil "Status   ~S   Flags   ~A"
                                (cl-lblm:os-generation-status obj)
                                (%generation-flags-string
                                 (cl-lblm:os-generation-active-p obj)
                                 (cl-lblm:os-generation-known-good-p obj)
                                 (cl-lblm:os-generation-trial-p obj)
                                 (cl-lblm:os-generation-unhealthy-p obj))))
      (%inspector-label (format nil "Command   ~S" (cl-lblm:os-generation-command obj)))
      (%inspector-label (format nil "Description   ~A" (cl-lblm:os-generation-description obj)))
      (%inspector-label (format nil "Created   ~A" (or (cl-lblm:os-generation-created-at obj) "-")))
      (make-instance 'ui-hstack :gap 6 :padding 2
        :children (list
                   (%inspector-button "Confirm Healthy"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:confirm-os-generation-healthy (current-lilac-os-backend) slot)
                             (setf (ui-label-text status-line) (format nil "Confirmed ~S healthy" slot)))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))
                   (%inspector-button "Rollback"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:rollback-os-generation (current-lilac-os-backend) slot)
                             (setf (ui-label-text status-line) (format nil "Rolled back ~S" slot)))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))))
      status-line))))

(defmethod inspect-object ((obj cl-lblm:os-snapshot) (body ui-vstack))
  (let* ((status-line (%inspector-label ""))
         (id (cl-lblm:os-snapshot-id obj)))
    (%set-inspector-widgets
     body
     (list
      (%inspector-label (format nil "OS Snapshot   ~A" id) :accent)
      (%inspector-label (format nil "Subvolume   ~A" (cl-lblm:os-snapshot-subvol obj)))
      (%inspector-label (format nil "Status   ~S   Flags   ~A"
                                (cl-lblm:os-snapshot-status obj)
                                (%generation-flags-string
                                 (cl-lblm:os-snapshot-active-p obj)
                                 (cl-lblm:os-snapshot-known-good-p obj)
                                 (cl-lblm:os-snapshot-trial-p obj)
                                 (cl-lblm:os-snapshot-unhealthy-p obj)
                                 (cl-lblm:os-snapshot-pinned-p obj))))
      (%inspector-label (format nil "Description   ~A" (cl-lblm:os-snapshot-description obj)))
      (%inspector-label (format nil "Created   ~A" (or (cl-lblm:os-snapshot-created-at obj) "-")))
      (make-instance 'ui-hstack :gap 6 :padding 2
        :children (list
                   (%inspector-button "Confirm Healthy"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:confirm-os-snapshot-healthy (current-lilac-os-backend))
                             (setf (ui-label-text status-line) "Confirmed active OS snapshot healthy"))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))
                   (%inspector-button "Rollback"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:rollback-os-snapshot (current-lilac-os-backend) :id id)
                             (setf (ui-label-text status-line) (format nil "Staged rollback to ~A" id)))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))))
      status-line))))

(defmethod inspect-object ((obj cl-lblm:os-log-record) (body ui-vstack))
  (%set-inspector-widgets
   body
   (list
    (%inspector-label (format nil "Log Record   #~A   ~A / ~A"
                              (or (cl-lblm:os-log-seq obj) "-")
                              (or (cl-lblm:os-log-source obj) :sys)
                              (cl-lblm:os-log-level obj))
                      :accent)
    (%inspector-label (format nil "Subsystem   ~S   Timestamp   ~A"
                              (cl-lblm:os-log-subsystem obj)
                              (cl-lblm:os-log-timestamp obj)))
    (%inspector-label (format nil "Message   ~A" (cl-lblm:os-log-message obj)))
    (%inspector-label (format nil "Data   ~S" (cl-lblm:os-log-data obj))))))

(defmethod inspect-object ((obj cl-lblm:os-network-link) (body ui-vstack))
  (%set-inspector-widgets
   body
   (list
    (%inspector-label (format nil "Network Link   ~A (~S)"
                              (cl-lblm:os-network-link-name obj)
                              (cl-lblm:os-network-link-operstate obj))
                      :accent)
    (%inspector-label (format nil "MAC   ~A   MTU   ~A"
                              (or (cl-lblm:os-network-link-mac obj) "-")
                              (or (cl-lblm:os-network-link-mtu obj) "-")))
    (%inspector-label (format nil "IPv4   ~A"
                              (if (cl-lblm:os-network-link-ipv4-addresses obj)
                                  (%join-strings (cl-lblm:os-network-link-ipv4-addresses obj))
                                  "-")))
    (%inspector-label (format nil "IPv6   ~A"
                              (if (cl-lblm:os-network-link-ipv6-addresses obj)
                                  (%join-strings (cl-lblm:os-network-link-ipv6-addresses obj))
                                  "-")))
    (%inspector-label (format nil "Flags   ~S" (cl-lblm:os-network-link-flags obj))))))

(defmethod inspect-object ((obj cl-lblm:os-power-status) (body ui-vstack))
  (%set-inspector-widgets
   body
   (list
    (%inspector-label (format nil "Power Status   Profile ~S   AC ~A"
                              (cl-lblm:os-power-profile obj)
                              (cl-lblm:os-power-ac-online-p obj))
                      :accent)
    (%inspector-label (format nil "CPU Governor   ~A   Sleep   ~A (~S)"
                              (or (cl-lblm:os-power-cpu-governor obj) "-")
                              (or (cl-lblm:os-power-sleep-mode obj) "-")
                              (cl-lblm:os-power-sleep-states obj)))
    (%inspector-label (format nil "Batteries (~D)   ~S"
                              (length (cl-lblm:os-power-batteries obj))
                              (cl-lblm:os-power-batteries obj)))
    (%inspector-label (format nil "Backlights (~D)   ~S"
                              (length (cl-lblm:os-power-backlights obj))
                              (cl-lblm:os-power-backlights obj))))))

(defmethod inspect-object ((obj cl-lblm:os-audio-node) (body ui-vstack))
  (%set-inspector-widgets
   body
   (list
    (%inspector-label (format nil "Audio ~S   #~A   ~A"
                              (cl-lblm:os-audio-node-kind obj)
                              (cl-lblm:os-audio-node-id obj)
                              (cl-lblm:os-audio-node-name obj))
                      :accent)
    (%inspector-label (format nil "State   ~S   Default   ~A   Muted   ~A"
                              (cl-lblm:os-audio-node-state obj)
                              (if (cl-lblm:os-audio-node-default-p obj) "yes" "no")
                              (if (cl-lblm:os-audio-node-muted-p obj) "yes" "no")))
    (%inspector-label (format nil "Volume   ~A"
                              (if (cl-lblm:os-audio-node-volume obj)
                                  (format nil "~D%" (round (* 100 (cl-lblm:os-audio-node-volume obj))))
                                  "-")))
    (%inspector-label (format nil "Metadata   ~S" (cl-lblm:os-audio-node-metadata obj))))))

(defmethod inspect-object ((obj cl-lblm:os-session) (body ui-vstack))
  (let* ((status-line (%inspector-label ""))
         (sid (cl-lblm:os-session-id obj)))
    (%set-inspector-widgets
     body
     (list
      (%inspector-label (format nil "Session   ~A   User ~A"
                                sid (cl-lblm:os-session-user obj))
                        :accent)
      (%inspector-label (format nil "UID/GID   ~D/~D   Seat   ~A   VT   ~A"
                                (cl-lblm:os-session-uid obj)
                                (cl-lblm:os-session-gid obj)
                                (cl-lblm:os-session-seat obj)
                                (or (cl-lblm:os-session-vt obj) "-")))
      (%inspector-label (format nil "State   ~S   Runtime Dir   ~A"
                                (cl-lblm:os-session-state obj)
                                (cl-lblm:os-session-runtime-dir obj)))
      (%inspector-label (format nil "Supervisor PID   ~A   Compositor PID   ~A"
                                (or (cl-lblm:os-session-user-supervisor-pid obj) "-")
                                (or (cl-lblm:os-session-compositor-pid obj) "-")))
      (make-instance 'ui-hstack :gap 6 :padding 2
        :children (list
                   (%inspector-button "Lock"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:lock-os-session (current-lilac-os-backend) sid)
                             (setf (ui-label-text status-line) (format nil "Locked session ~A" sid)))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))
                   (%inspector-button "Logout"
                     (lambda ()
                       (handler-case
                           (progn
                             (cl-lblm:logout-os-session (current-lilac-os-backend) sid)
                             (setf (ui-label-text status-line) (format nil "Logged out session ~A" sid)))
                         (error (c) (setf (ui-label-text status-line) (%format-error-summary c))))))))
      status-line))))

(defmethod inspect-object ((obj cl-lblm:foreign-guest-app) (body ui-vstack))
  (let ((tier (%safe-accessor (find-symbol "GUEST-TIER" :cl-lblm) obj nil))
        (desc (%safe-accessor (find-symbol "GUEST-DESCRIPTION" :cl-lblm) obj "")))
    (%set-inspector-widgets
     body
     (list
      (%inspector-label (format nil "Foreign Guest   ~S" (cl-lblm:guest-name obj)) :accent)
      (%inspector-label (format nil "Runtime   ~S   Tier   ~A"
                                (cl-lblm:guest-runtime obj)
                                (or tier :standard)))
      (%inspector-label (format nil "Flags   ~A"
                                (let ((flags (%guest-flags-list obj)))
                                  (if flags (%join-strings flags " ") "-"))))
      (%inspector-label (format nil "Command   ~S" (cl-lblm:guest-command obj)))
      (%inspector-label (format nil "Shared Paths   ~S" (cl-lblm:guest-shared-paths obj)))
      (%inspector-label (format nil "Description   ~A" (or desc "")))))))

;;; ---------------------------------------------------------------------------
;;; 3. Interactive LILAC OS Desk Application (5 Tabs)
;;; ---------------------------------------------------------------------------

(defparameter *log-source-cycle* '(nil :init :kernel :app))
(defparameter *log-level-cycle* '(:debug :info :warn :error))

(defclass lilac-os-desk-app (ui-window-app)
  ((explicit-backend   :initarg :backend :initform nil :accessor %desk-explicit-backend)
   (scope              :initform :system :accessor desk-scope)
   (log-source-filter  :initform nil :accessor desk-log-source-filter)
   (log-level-filter   :initform :debug :accessor desk-log-level-filter)
   (last-gen-selection :initform nil :accessor %desk-last-gen-selection)
   (tabs               :accessor desk-tabs)
   (services-table     :accessor desk-services-table)
   (faults-table       :accessor desk-faults-table)
   (fault-restarts-bar :accessor desk-fault-restarts-bar)
   (logs-table         :accessor desk-logs-table)
   (generations-table  :accessor desk-generations-table)
   (snapshots-table    :accessor desk-snapshots-table)
   (system-table       :accessor desk-system-table)
   (guests-table       :accessor desk-guests-table)
   (scope-button       :accessor desk-scope-button)
   (log-source-button  :accessor desk-log-source-button)
   (log-level-button   :accessor desk-log-level-button)
   (net-summary-label  :accessor desk-net-summary-label)
   (power-summary-label :accessor desk-power-summary-label)
   (audio-summary-label :accessor desk-audio-summary-label)
   (session-summary-label :accessor desk-session-summary-label)
   (status-label       :initform (make-instance 'ui-label :text "Ready") :reader desk-status-label)
   (refresh-lock       :initform (sb-thread:make-mutex :name "lilac-desk-refresh")
                       :reader   %desk-refresh-lock)
   (refresh-in-flight  :initform nil :accessor %desk-refresh-in-flight)
   (pending-snapshot   :initform nil :accessor %desk-pending-snapshot)
   (pending-preserve-status :initform nil :accessor %desk-pending-preserve-status))
  (:default-initargs :title "LILAC OS Desk"))

(defvar *active-desk-apps-lock* (sb-thread:make-mutex :name "lilac-active-desk-apps"))
(defvar *active-desk-apps* nil)

(defun desk-backend (app)
  "Return the primary CL-LBLM:OS-BACKEND for APP."
  (or (%desk-explicit-backend app) (current-lilac-os-backend)))

(defun %desk-service-backend (app)
  "Return the backend for the currently active scope (:SYSTEM vs :USER)."
  (let ((backend (desk-backend app)))
    (if (eq (desk-scope app) :user)
        (or (%user-init-backend backend) backend)
        backend)))

(defun %set-desk-status (app text &optional color-role)
  (let ((lbl (desk-status-label app)))
    (setf (label-color-role lbl) color-role
          (ui-label-text lbl) text))
  text)

(defun %log-source-label (source)
  (format nil "Source: ~A"
          (case source
            ((nil) "All")
            (:init "Init")
            (:kernel "Kernel")
            (:app "App")
            (otherwise (string-capitalize (princ-to-string source))))))

(defun %log-level-label (level)
  (format nil "Level: ~A"
          (case level
            (:debug "Debug")
            (:info "Info")
            (:warn "Warn")
            (:error "Error")
            (otherwise (string-capitalize (princ-to-string level))))))

(defun %scope-button-label (app)
  (if (eq (desk-scope app) :user)
      "Scope: User Session"
      "Scope: System (PID 1)"))

(defun %sync-scope-button (app)
  (let* ((btn (desk-scope-button app))
         (has-user (not (null (%user-init-backend (desk-backend app))))))
    (when (and (eq (desk-scope app) :user) (not has-user))
      (setf (desk-scope app) :system))
    (setf (ui-label-text btn) (%scope-button-label app)
          (ui-enabled-p btn) has-user)))

(declaim (ftype (function (t &key (:preserve-status t) (:sync t)) t) refresh-lilac-os-desk)
         (ftype (function (t &optional t) t) invoke-selected-fault-restart))

(defun desk-toggle-scope (app)
  "Toggle between System (PID 1) and User Session (cl-init --serve) when available."
  (let ((user-backend (%user-init-backend (desk-backend app))))
    (cond
      ((eq (desk-scope app) :user)
       (setf (desk-scope app) :system)
       (%sync-scope-button app)
       (%set-desk-status app "Switched service scope to System (PID 1)")
       (refresh-lilac-os-desk app :preserve-status t))
      (user-backend
       (setf (desk-scope app) :user)
       (%sync-scope-button app)
       (%set-desk-status app "Switched service scope to User Session")
       (refresh-lilac-os-desk app :preserve-status t))
      (t
       (%sync-scope-button app)
       (%set-desk-status app "User Session backend unavailable; staying on System (PID 1)" :warn))))
  (desk-scope app))

(defun %rebuild-fault-restart-buttons (app)
  (let* ((bar (desk-fault-restarts-bar app))
         (fault (ui-value (desk-faults-table app)))
         (restarts (and (typep fault 'cl-lblm:os-fault) (cl-lblm:os-fault-restarts fault)))
         (children
           (if restarts
               (cons (make-instance 'ui-label :text (format nil "Fault #~D:" (cl-lblm:os-fault-id fault)))
                     (loop for r in restarts
                           collect (let ((rname r))
                                     (make-instance 'ui-button
                                                    :label (format nil "~S" rname)
                                                    :action (lambda (n)
                                                              (declare (ignore n))
                                                              (invoke-selected-fault-restart app rname))))))
               (list (make-instance 'ui-label :text "Select a fault to view restarts" :color-role :muted)))))
    (ui-rebuild-children bar children)))

(defun %restore-table-selection (table key-fn old-key)
  (when old-key
    (let ((match (loop for row in (ui-rows table)
                       for obj = (first row)
                       when (and obj (equal old-key (funcall key-fn obj)))
                         return obj)))
      (setf (ui-value table) match))))

(defun %service-row (svc)
  (list svc
        (string-downcase (symbol-name (cl-lblm:os-service-name svc)))
        (%format-keyword-name (cl-lblm:os-service-state svc))
        (if (cl-lblm:os-service-pid svc) (princ-to-string (cl-lblm:os-service-pid svc)) "-")
        (if (cl-lblm:os-service-max-restarts svc)
            (format nil "~D/~D" (cl-lblm:os-service-restart-count svc) (cl-lblm:os-service-max-restarts svc))
            (princ-to-string (cl-lblm:os-service-restart-count svc)))
        (if (cl-lblm:os-service-generation-slot svc)
            (format nil "~A:~A"
                    (%format-keyword-name (cl-lblm:os-service-generation-slot svc))
                    (or (cl-lblm:os-service-active-generation svc) "-"))
            "-")))

(defun %fault-row (fault)
  (list fault
        (format nil "#~D" (cl-lblm:os-fault-id fault))
        (%format-keyword-name (cl-lblm:os-fault-service fault))
        (%format-keyword-name (cl-lblm:os-fault-reason fault))
        (if (cl-lblm:os-fault-restarts fault)
            (%join-strings (mapcar (lambda (r) (format nil "~S" r)) (cl-lblm:os-fault-restarts fault)) " ")
            "-")))

(defun %log-row (rec)
  (list rec
        (if (cl-lblm:os-log-seq rec) (princ-to-string (cl-lblm:os-log-seq rec)) "-")
        (%format-keyword-name (or (cl-lblm:os-log-source rec) :sys))
        (%format-keyword-name (cl-lblm:os-log-level rec))
        (%format-keyword-name (cl-lblm:os-log-subsystem rec))
        (or (cl-lblm:os-log-message rec) "")))

(defun %generation-row (gen)
  (list gen
        (%format-keyword-name (cl-lblm:os-generation-slot gen))
        (cl-lblm:os-generation-id gen)
        (%format-keyword-name (cl-lblm:os-generation-status gen))
        (%generation-flags-string (cl-lblm:os-generation-active-p gen)
                                  (cl-lblm:os-generation-known-good-p gen)
                                  (cl-lblm:os-generation-trial-p gen)
                                  (cl-lblm:os-generation-unhealthy-p gen))
        (or (cl-lblm:os-generation-description gen) "")))

(defun %snapshot-row (snap)
  (list snap
        (cl-lblm:os-snapshot-id snap)
        (or (cl-lblm:os-snapshot-subvol snap) "-")
        (%format-keyword-name (cl-lblm:os-snapshot-status snap))
        (%generation-flags-string (cl-lblm:os-snapshot-active-p snap)
                                  (cl-lblm:os-snapshot-known-good-p snap)
                                  (cl-lblm:os-snapshot-trial-p snap)
                                  (cl-lblm:os-snapshot-unhealthy-p snap)
                                  (cl-lblm:os-snapshot-pinned-p snap))
        (or (cl-lblm:os-snapshot-description snap) "")))

(defun %guest-row (guest)
  (let ((tier (%safe-accessor (find-symbol "GUEST-TIER" :cl-lblm) guest :standard))
        (flags (%guest-flags-list guest)))
    (list guest
          (%format-keyword-name (cl-lblm:guest-name guest))
          (%format-keyword-name (or tier :standard))
          (%format-keyword-name (cl-lblm:guest-runtime guest))
          (if flags (%join-strings flags " ") "-"))))

(defun %format-power-summary (power)
  (let* ((ac (cl-lblm:os-power-ac-online-p power))
         (ac-str (cond ((eq ac t) "AC online")
                       ((null ac) "Battery")
                       (t "AC unknown")))
         (bat-count (length (cl-lblm:os-power-batteries power)))
         (prof (%format-keyword-name (cl-lblm:os-power-profile power)))
         (gov (or (cl-lblm:os-power-cpu-governor power) "-")))
    (format nil "Power: ~A | Batteries: ~D | Profile: ~A | Governor: ~A"
            ac-str bat-count prof gov)))

(defun %format-audio-summary (audio)
  (let ((kind (%format-keyword-name (cl-lblm:os-audio-backend-kind audio)))
        (sinks (length (cl-lblm:os-audio-sinks audio)))
        (sources (length (cl-lblm:os-audio-sources audio)))
        (def-sink (or (cl-lblm:os-audio-default-sink audio) "-")))
    (format nil "Audio: ~A | Sinks: ~D | Sources: ~D | Default: ~A"
            kind sinks sources def-sink)))

(defun %format-net-summary (links dns)
  (let* ((up (count :up links :key #'cl-lblm:os-network-link-operstate))
         (ns (and dns (cl-lblm:os-dns-nameservers dns))))
    (format nil "Network: ~D/~D links up | DNS: ~A"
            up (length links)
            (if ns (%join-strings ns ", ") "none"))))

(defun %format-session-summary (sessions)
  (if (null sessions)
      "Sessions: none"
      (format nil "Sessions: ~D active (~A)"
              (length sessions)
              (%join-strings
               (mapcar (lambda (s)
                         (format nil "~A ~A@~A [~A]"
                                 (cl-lblm:os-session-id s)
                                 (cl-lblm:os-session-user s)
                                 (cl-lblm:os-session-seat s)
                                 (%format-keyword-name (cl-lblm:os-session-state s))))
                       sessions)
               ", "))))

(defun %desk-epoch-opener ()
  ;; Standalone bridge deployments can still run against generix/core.
  (let* ((package (find-package :generix.epoch))
         (name (and package (find-symbol "OPEN-EPOCH" package))))
    (and name (fboundp name) name)))

(defun %fetch-desk-snapshot (backend svc-backend log-source log-level scope)
  "Fetch all 5 tabs' backend data without touching any UI widgets. Safe on a background thread."
  (let ((services nil) (services-err nil)
        (faults nil) (faults-err nil)
        (logs nil) (logs-err nil)
        (generations nil) (generations-err nil)
        (snapshots nil) (snapshots-err nil)
        (links nil) (dns nil) (net-err nil)
        (power nil) (power-err nil) (power-conn-err nil)
        (audio nil) (audio-err nil) (audio-conn-err nil)
        (sessions nil) (sessions-err nil) (sessions-conn-err nil)
        (guests nil))
    (handler-case
        (setf services (cl-lblm:list-os-services svc-backend))
      (cl-lblm:os-backend-error (c)
        (setf services-err (%format-error-summary c))))
    (handler-case
        (setf faults (cl-lblm:list-os-faults svc-backend))
      (cl-lblm:os-backend-error (c)
        (setf faults-err (%format-error-summary c))))
    (handler-case
        (setf logs (cl-lblm:query-os-logs backend
                                          :limit 100
                                          :source log-source
                                          :min-level log-level))
      (cl-lblm:os-backend-error (c)
        (setf logs-err (%format-error-summary c))))
    (unless (%desk-epoch-opener)
      (handler-case
          (setf generations (cl-lblm:list-os-generations svc-backend))
        (cl-lblm:os-backend-error (c)
          (setf generations-err (%format-error-summary c))))
      (handler-case
          (setf snapshots (cl-lblm:list-os-snapshots backend))
        (cl-lblm:os-backend-error (c)
          (setf snapshots-err (%format-error-summary c)))))
    (handler-case
        (progn
          (setf links (cl-lblm:list-os-network-links backend))
          (setf dns (handler-case (cl-lblm:os-network-dns backend)
                      (cl-lblm:os-backend-error () nil))))
      (cl-lblm:os-backend-error (c)
        (setf net-err (%format-error-summary c))))
    (handler-case
        (setf power (cl-lblm:get-os-power-status backend))
      (cl-lblm:os-backend-error (c)
        (setf power-err (%format-error-summary c)
              power-conn-err (typep c 'cl-lblm:os-connection-error))))
    (handler-case
        (setf audio (cl-lblm:get-os-audio-status backend))
      (cl-lblm:os-backend-error (c)
        (setf audio-err (%format-error-summary c)
              audio-conn-err (typep c 'cl-lblm:os-connection-error))))
    (handler-case
        (setf sessions (cl-lblm:list-os-sessions backend))
      (cl-lblm:os-backend-error (c)
        (setf sessions-err (%format-error-summary c)
              sessions-conn-err (typep c 'cl-lblm:os-connection-error))))
    (setf guests (cl-lblm:list-foreign-guests))
    (list :scope scope
          :log-source log-source
          :log-level log-level
          :services services :services-err services-err
          :faults faults :faults-err faults-err
          :logs logs :logs-err logs-err
          :generations generations :generations-err generations-err
          :snapshots snapshots :snapshots-err snapshots-err
          :links links :dns dns :net-err net-err
          :power power :power-err power-err :power-conn-err power-conn-err
          :audio audio :audio-err audio-err :audio-conn-err audio-conn-err
          :sessions sessions :sessions-err sessions-err :sessions-conn-err sessions-conn-err
          :guests guests)))

(defun %apply-desk-snapshot (app snap &key preserve-status)
  "Apply immutable desk snapshot SNAP onto APP's UI widgets on the UI thread."
  (let ((errors nil)
        (svc-count 0)
        (fault-count 0))
    ;; 1. Services
    (let* ((tbl (desk-services-table app))
           (old-sel (and (typep (ui-value tbl) 'cl-lblm:os-service)
                         (cl-lblm:os-service-name (ui-value tbl))))
           (err (getf snap :services-err)))
      (if err
          (progn
            (setf (ui-rows tbl) nil (ui-value tbl) nil)
            (push (format nil "services (~A)" err) errors))
          (let ((services (getf snap :services)))
            (setf svc-count (length services)
                  (ui-rows tbl) (mapcar #'%service-row services))
            (%restore-table-selection tbl #'cl-lblm:os-service-name old-sel))))

    ;; 2. Faults
    (let* ((tbl (desk-faults-table app))
           (old-sel (and (typep (ui-value tbl) 'cl-lblm:os-fault)
                         (cl-lblm:os-fault-id (ui-value tbl))))
           (err (getf snap :faults-err)))
      (if err
          (progn
            (setf (ui-rows tbl) nil (ui-value tbl) nil)
            (%rebuild-fault-restart-buttons app)
            (push (format nil "faults (~A)" err) errors))
          (let ((faults (getf snap :faults)))
            (setf fault-count (length faults)
                  (ui-rows tbl) (mapcar #'%fault-row faults))
            (%restore-table-selection tbl #'cl-lblm:os-fault-id old-sel)
            (when (and (null (ui-value tbl)) faults)
              (setf (ui-value tbl) (first faults)))
            (%rebuild-fault-restart-buttons app))))

    ;; 3. Logs
    (let ((tbl (desk-logs-table app))
          (err (getf snap :logs-err)))
      (setf (ui-label-text (desk-log-source-button app))
            (%log-source-label (desk-log-source-filter app))
            (ui-label-text (desk-log-level-button app))
            (%log-level-label (desk-log-level-filter app)))
      (if err
          (progn
            (setf (ui-rows tbl) nil)
            (push (format nil "logs (~A)" err) errors))
          (setf (ui-rows tbl) (mapcar #'%log-row (getf snap :logs)))))

    ;; 4. Generations (Gear-1) & Snapshots (Gear-2)
    (let* ((gtbl (desk-generations-table app))
           (stbl (desk-snapshots-table app))
           (old-g (and (typep (ui-value gtbl) 'cl-lblm:os-generation)
                       (list (cl-lblm:os-generation-slot (ui-value gtbl))
                             (cl-lblm:os-generation-id (ui-value gtbl)))))
           (old-s (and (typep (ui-value stbl) 'cl-lblm:os-snapshot)
                       (cl-lblm:os-snapshot-id (ui-value stbl))))
           (gerr (getf snap :generations-err))
           (serr (getf snap :snapshots-err)))
      (if gerr
          (progn
            (setf (ui-rows gtbl) nil (ui-value gtbl) nil)
            (push (format nil "generations (~A)" gerr) errors))
          (progn
            (setf (ui-rows gtbl) (mapcar #'%generation-row (getf snap :generations)))
            (%restore-table-selection gtbl
                                      (lambda (g) (list (cl-lblm:os-generation-slot g)
                                                        (cl-lblm:os-generation-id g)))
                                      old-g)))
      (if serr
          (progn
            (setf (ui-rows stbl) nil (ui-value stbl) nil)
            (push (format nil "snapshots (~A)" serr) errors))
          (progn
            (setf (ui-rows stbl) (mapcar #'%snapshot-row (getf snap :snapshots)))
            (%restore-table-selection stbl #'cl-lblm:os-snapshot-id old-s))))

    ;; 5. System (Sessions, Network, Power, Audio, Foreign Guests)
    (let ((sys-rows nil)
          (sessions-err (getf snap :sessions-err))
          (net-err (getf snap :net-err))
          (power-err (getf snap :power-err))
          (audio-err (getf snap :audio-err)))
      (if sessions-err
          (progn
            (setf (ui-label-text (desk-session-summary-label app))
                  (format nil "Sessions: unavailable (~A)" sessions-err))
            (when (getf snap :sessions-conn-err)
              (push (format nil "sessions (~A)" sessions-err) errors)))
          (let ((sessions (getf snap :sessions)))
            (setf (ui-label-text (desk-session-summary-label app))
                  (%format-session-summary sessions))
            (dolist (sess sessions)
              (push (list sess "Session"
                          (format nil "~A (~A)"
                                  (cl-lblm:os-session-id sess)
                                  (cl-lblm:os-session-user sess))
                          (%format-keyword-name (cl-lblm:os-session-state sess))
                          (format nil "~A~@[ vt~D~] ~A"
                                  (cl-lblm:os-session-seat sess)
                                  (cl-lblm:os-session-vt sess)
                                  (cl-lblm:os-session-runtime-dir sess)))
                    sys-rows))))
      (if net-err
          (progn
            (setf (ui-label-text (desk-net-summary-label app))
                  (format nil "Network: offline (~A)" net-err))
            (push (format nil "network (~A)" net-err) errors))
          (let ((links (getf snap :links))
                (dns (getf snap :dns)))
            (setf (ui-label-text (desk-net-summary-label app)) (%format-net-summary links dns))
            (dolist (lnk links)
              (push (list lnk "Network" (cl-lblm:os-network-link-name lnk)
                          (%format-keyword-name (cl-lblm:os-network-link-operstate lnk))
                          (let ((ips (cl-lblm:os-network-link-ipv4-addresses lnk)))
                            (if ips (%join-strings ips ", ")
                                (or (cl-lblm:os-network-link-mac lnk) "-"))))
                    sys-rows))))

      (if power-err
          (progn
            (setf (ui-label-text (desk-power-summary-label app))
                  (format nil "Power: unavailable (~A)" power-err))
            (when (getf snap :power-conn-err)
              (push (format nil "power (~A)" power-err) errors)))
          (let ((power (getf snap :power)))
            (setf (ui-label-text (desk-power-summary-label app)) (%format-power-summary power))
            (push (list power "Power" (%format-keyword-name (cl-lblm:os-power-profile power))
                        (if (eq (cl-lblm:os-power-ac-online-p power) t) "ac-online" "battery")
                        (format nil "~D bat, gov=~A"
                                (length (cl-lblm:os-power-batteries power))
                                (or (cl-lblm:os-power-cpu-governor power) "-")))
                  sys-rows)))

      (if audio-err
          (progn
            (setf (ui-label-text (desk-audio-summary-label app))
                  (format nil "Audio: unavailable (~A)" audio-err))
            (when (getf snap :audio-conn-err)
              (push (format nil "audio (~A)" audio-err) errors)))
          (let ((audio (getf snap :audio)))
            (setf (ui-label-text (desk-audio-summary-label app)) (%format-audio-summary audio))
            (dolist (node (append (cl-lblm:os-audio-sinks audio) (cl-lblm:os-audio-sources audio)))
              (push (list node "Audio" (cl-lblm:os-audio-node-name node)
                          (%format-keyword-name (cl-lblm:os-audio-node-kind node))
                          (format nil "~A~@[ vol=~D%~]~A"
                                  (%format-keyword-name (cl-lblm:os-audio-node-state node))
                                  (when (cl-lblm:os-audio-node-volume node)
                                    (round (* 100 (cl-lblm:os-audio-node-volume node))))
                                  (if (cl-lblm:os-audio-node-muted-p node) " [muted]" "")))
                    sys-rows))))

      (setf (ui-rows (desk-system-table app)) (nreverse sys-rows))
      (setf (ui-rows (desk-guests-table app))
            (mapcar #'%guest-row (getf snap :guests))))

    (unless preserve-status
      (if errors
          (%set-desk-status app
                            (format nil "Offline / partial data: ~A"
                                    (%join-strings (nreverse errors) "; "))
                            :warn)
          (%set-desk-status app
                            (format nil "Synced ~D service~:P, ~D fault~:P (~A)"
                                    svc-count fault-count
                                    (if (eq (desk-scope app) :user) "user" "system"))
                            (if (plusp fault-count) :err :ok))))
    (ui-invalidate (ui-app-root app) :layout t)
    app))

(defun apply-pending-desk-refresh (app)
  "Apply any pending background refresh snapshot for APP on the UI thread.
Returns T if a snapshot was applied, NIL otherwise."
  (let ((snap nil)
        (preserve nil))
    (sb-thread:with-mutex ((%desk-refresh-lock app))
      (when (%desk-pending-snapshot app)
        (setf snap (%desk-pending-snapshot app)
              preserve (%desk-pending-preserve-status app)
              (%desk-pending-snapshot app) nil
              (%desk-pending-preserve-status app) nil)))
    (when snap
      (%apply-desk-snapshot app snap :preserve-status preserve)
      t)))

(defun %pump-active-desk-apps ()
  "Drain pending background snapshots for any active desk apps on the compositor thread."
  (unless *active-desk-apps*
    (return-from %pump-active-desk-apps nil))
  (let ((apps (sb-thread:with-mutex (*active-desk-apps-lock*)
                (copy-list *active-desk-apps*)))
        (any-applied nil))
    (dolist (app apps)
      (when (apply-pending-desk-refresh app)
        (setf any-applied t)))
    (sb-thread:with-mutex (*active-desk-apps-lock*)
      (setf *active-desk-apps*
            (remove-if (lambda (app)
                         (sb-thread:with-mutex ((%desk-refresh-lock app))
                           (and (null (%desk-refresh-in-flight app))
                                (null (%desk-pending-snapshot app)))))
                       *active-desk-apps*)))
    any-applied))

(defun refresh-lilac-os-desk (app &key preserve-status (sync :auto))
  "Refresh all 5 tabs of LILAC-OS-DESK-APP from the active backend.
Degrades gracefully on OS-CONNECTION-ERROR or unsupported operations.
When SYNC is :AUTO (default), runs asynchronously in a single-flight background
thread for blocking I/O backends in live Generix sessions, and synchronously
for in-memory mocks or headless tests. Pass :SYNC T or :SYNC NIL to override."
  (%sync-scope-button app)
  (let* ((backend (desk-backend app))
         (svc-backend (%desk-service-backend app))
         (log-source (desk-log-source-filter app))
         (log-level (desk-log-level-filter app))
         (scope (desk-scope app))
         (run-sync-p (cond
                       ((eq sync t) t)
                       ((null sync) nil)
                       (t (or (not (%blocking-backend-p backend))
                              (not (%live-session-p)))))))
    (if run-sync-p
        (let ((snap (%fetch-desk-snapshot backend svc-backend log-source log-level scope)))
          (%apply-desk-snapshot app snap :preserve-status preserve-status))
        (let ((should-launch nil))
          (sb-thread:with-mutex ((%desk-refresh-lock app))
            (unless (%desk-refresh-in-flight app)
              (setf (%desk-refresh-in-flight app) t
                    (%desk-pending-preserve-status app) preserve-status
                    should-launch t)))
          (when should-launch
            (unless preserve-status
              (%set-desk-status app "Refreshing..." :muted))
            (sb-thread:with-mutex (*active-desk-apps-lock*)
              (pushnew app *active-desk-apps* :test #'eq))
            (handler-case
                (sb-thread:make-thread
                 (lambda ()
                   (unwind-protect
                        (let ((snap (%fetch-desk-snapshot backend svc-backend
                                                          log-source log-level scope)))
                          (sb-thread:with-mutex ((%desk-refresh-lock app))
                            (setf (%desk-pending-snapshot app) snap)))
                     (sb-thread:with-mutex ((%desk-refresh-lock app))
                       (setf (%desk-refresh-in-flight app) nil))))
                 :name "lilac-desk-refresh")
              (error ()
                (sb-thread:with-mutex ((%desk-refresh-lock app))
                  (setf (%desk-refresh-in-flight app) nil)))))
          app))))

;;; Interactive desk actions

(defun %run-service-action (app verb fn)
  (let ((svc (ui-value (desk-services-table app))))
    (unless (typep svc 'cl-lblm:os-service)
      (%set-desk-status app "Select a service first" :warn)
      (return-from %run-service-action nil))
    (let ((name (cl-lblm:os-service-name svc)))
      (handler-case
          (let ((result (funcall fn (%desk-service-backend app) name)))
            (%set-desk-status app (format nil "~A service ~S" verb name) :ok)
            (refresh-lilac-os-desk app :preserve-status t)
            result)
        (error (c)
          (%set-desk-status app (format nil "Failed to ~A ~S: ~A"
                                        (string-downcase verb) name (%format-error-summary c))
                            :err)
          nil)))))

(defun start-selected-service (app)
  "Start the currently selected OS-SERVICE in APP."
  (%run-service-action app "Started" #'cl-lblm:start-os-service))

(defun stop-selected-service (app)
  "Stop the currently selected OS-SERVICE in APP."
  (%run-service-action app "Stopped" #'cl-lblm:stop-os-service))

(defun restart-selected-service (app)
  "Restart the currently selected OS-SERVICE in APP."
  (%run-service-action app "Restarted" #'cl-lblm:restart-os-service))

(defun reload-service-manifests (app)
  "Reload declarative service manifests on the active service scope."
  (handler-case
      (let ((res (cl-lblm:reload-os-manifests (%desk-service-backend app))))
        (%set-desk-status app
                          (format nil "Reloaded manifests (total ~A)" (or (getf res :total) "?"))
                          :ok)
        (refresh-lilac-os-desk app :preserve-status t)
        res)
    (error (c)
      (%set-desk-status app (format nil "Reload failed: ~A" (%format-error-summary c)) :err)
      nil)))

(defun invoke-selected-fault-restart (app &optional restart-name)
  "Invoke RESTART-NAME (or the first available restart) on the selected OS-FAULT."
  (let ((fault (ui-value (desk-faults-table app))))
    (unless (typep fault 'cl-lblm:os-fault)
      (%set-desk-status app "No pending fault selected" :warn)
      (return-from invoke-selected-fault-restart nil))
    (let* ((available (cl-lblm:os-fault-restarts fault))
           (chosen (or restart-name (first available))))
      (unless chosen
        (%set-desk-status app (format nil "Fault #~D offers no restarts" (cl-lblm:os-fault-id fault)) :warn)
        (return-from invoke-selected-fault-restart nil))
      (handler-case
          (let ((res (cl-lblm:invoke-os-restart (%desk-service-backend app)
                                                (cl-lblm:os-fault-id fault)
                                                chosen)))
            (%set-desk-status app
                              (format nil "Resolved fault #~D (~S) via ~S"
                                      (cl-lblm:os-fault-id fault)
                                      (cl-lblm:os-fault-service fault)
                                      chosen)
                              :ok)
            (refresh-lilac-os-desk app :preserve-status t)
            res)
        (error (c)
          (%set-desk-status app (format nil "Fault restart ~S failed: ~A"
                                        chosen (%format-error-summary c))
                            :err)
          nil)))))

(defun %next-in-cycle (current options)
  (let ((pos (position current options :test #'eq)))
    (nth (mod (1+ (or pos 0)) (length options)) options)))

(defun cycle-log-source-filter (app)
  "Cycle log source filter (All -> Init -> Kernel -> App) and refresh logs."
  (setf (desk-log-source-filter app)
        (%next-in-cycle (desk-log-source-filter app) *log-source-cycle*))
  (refresh-lilac-os-desk app)
  (desk-log-source-filter app))

(defun cycle-log-level-filter (app)
  "Cycle log minimum level filter (Debug -> Info -> Warn -> Error) and refresh logs."
  (setf (desk-log-level-filter app)
        (%next-in-cycle (desk-log-level-filter app) *log-level-cycle*))
  (refresh-lilac-os-desk app)
  (desk-log-level-filter app))

(defun %active-generation-or-snapshot (app)
  (or (%desk-last-gen-selection app)
      (ui-value (desk-generations-table app))
      (ui-value (desk-snapshots-table app))))

(defun confirm-selected-generation-or-snapshot (app)
  "Confirm the selected Gear-1 generation or Gear-2 OS snapshot as known-good."
  (let ((target (%active-generation-or-snapshot app)))
    (cond
      ((typep target 'cl-lblm:os-generation)
       (let ((slot (cl-lblm:os-generation-slot target)))
         (handler-case
             (let ((res (cl-lblm:confirm-os-generation-healthy (%desk-service-backend app) slot)))
               (%set-desk-status app (format nil "Confirmed Gear-1 slot ~S healthy" slot) :ok)
               (refresh-lilac-os-desk app :preserve-status t)
               res)
           (error (c)
             (%set-desk-status app (format nil "Confirm generation failed: ~A" (%format-error-summary c)) :err)
             nil))))
      ((typep target 'cl-lblm:os-snapshot)
       (handler-case
           (let ((res (cl-lblm:confirm-os-snapshot-healthy (desk-backend app))))
             (%set-desk-status app (format nil "Confirmed Gear-2 snapshot ~A healthy"
                                           (cl-lblm:os-snapshot-id target))
                               :ok)
             (refresh-lilac-os-desk app :preserve-status t)
             res)
         (error (c)
           (%set-desk-status app (format nil "Confirm snapshot failed: ~A" (%format-error-summary c)) :err)
           nil)))
      (t
       (%set-desk-status app "Select a Gear-1 generation or Gear-2 snapshot first" :warn)
       nil))))

(defun rollback-selected-generation-or-snapshot (app)
  "Roll back the selected Gear-1 generation slot or Gear-2 OS snapshot."
  (let ((target (%active-generation-or-snapshot app)))
    (cond
      ((typep target 'cl-lblm:os-generation)
       (let ((slot (cl-lblm:os-generation-slot target)))
         (handler-case
             (let ((res (cl-lblm:rollback-os-generation (%desk-service-backend app) slot)))
               (%set-desk-status app (format nil "Rolled back Gear-1 slot ~S" slot) :ok)
               (refresh-lilac-os-desk app :preserve-status t)
               res)
           (error (c)
             (%set-desk-status app (format nil "Rollback generation failed: ~A" (%format-error-summary c)) :err)
             nil))))
      ((typep target 'cl-lblm:os-snapshot)
       (let ((id (cl-lblm:os-snapshot-id target)))
         (handler-case
             (let ((res (cl-lblm:rollback-os-snapshot (desk-backend app) :id id)))
               (%set-desk-status app (format nil "Staged Gear-2 rollback to ~A" id) :ok)
               (refresh-lilac-os-desk app :preserve-status t)
               res)
           (error (c)
             (%set-desk-status app (format nil "Rollback snapshot failed: ~A" (%format-error-summary c)) :err)
             nil))))
      (t
       (%set-desk-status app "Select a Gear-1 generation or Gear-2 snapshot first" :warn)
       nil))))

(defmethod initialize-instance :after ((app lilac-os-desk-app) &key (auto-refresh t))
  (let* ((epoch (%desk-epoch-opener))
         ;; Tab 1: Services
         (services-table
           (make-instance 'ui-table
                          :headers '("Name" "State" "PID" "Restarts" "Slot/Gen")
                          :column-weights '(22 14 10 12 24)
                          :action (lambda (tbl) (%inspect-if-live (ui-value tbl)))))
         (scope-btn
           (make-instance 'ui-button :label "Scope: System (PID 1)"
                                     :action (lambda (n) (declare (ignore n)) (desk-toggle-scope app))))
         (services-bar
           (make-instance 'ui-hstack :gap 6 :padding 2
             :children (list scope-btn
                             (make-instance 'ui-button :label "Start"
                               :action (lambda (n) (declare (ignore n)) (start-selected-service app)))
                             (make-instance 'ui-button :label "Stop"
                               :action (lambda (n) (declare (ignore n)) (stop-selected-service app)))
                             (make-instance 'ui-button :label "Restart"
                               :action (lambda (n) (declare (ignore n)) (restart-selected-service app)))
                             (make-instance 'ui-button :label "Reload"
                               :action (lambda (n) (declare (ignore n)) (reload-service-manifests app)))
                             (make-instance 'ui-button :label "Refresh"
                               :action (lambda (n) (declare (ignore n)) (refresh-lilac-os-desk app))))))
         (services-page
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list services-bar
                             (make-instance 'ui-scroll-view :weight 1 :children (list services-table)))))

         ;; Tab 2: Faults
         (faults-table
           (make-instance 'ui-table
                          :headers '("ID" "Service" "Reason" "Restarts")
                          :column-weights '(10 20 26 34)
                          :action (lambda (tbl)
                                    (%rebuild-fault-restart-buttons app)
                                    (%inspect-if-live (ui-value tbl)))))
         (fault-restarts-bar (make-instance 'ui-hstack :gap 6 :padding 2))
         (faults-toolbar
           (make-instance 'ui-hstack :gap 6 :padding 2
             :children (list
                        (make-instance 'ui-button :label "Invoke Default Restart" :primary t
                          :action (lambda (n) (declare (ignore n)) (invoke-selected-fault-restart app)))
                        (make-instance 'ui-button :label ":restart"
                          :action (lambda (n) (declare (ignore n)) (invoke-selected-fault-restart app :restart)))
                        (make-instance 'ui-button :label ":skip"
                          :action (lambda (n) (declare (ignore n)) (invoke-selected-fault-restart app :skip)))
                        (make-instance 'ui-button :label ":reset-backoff"
                          :action (lambda (n) (declare (ignore n)) (invoke-selected-fault-restart app :reset-backoff)))
                        (make-instance 'ui-button :label "Refresh"
                          :action (lambda (n) (declare (ignore n)) (refresh-lilac-os-desk app))))))
         (faults-page
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list faults-toolbar
                             fault-restarts-bar
                             (make-instance 'ui-scroll-view :weight 1 :children (list faults-table)))))

         ;; Tab 3: Logs
         (logs-table
           (make-instance 'ui-table
                          :headers '("Seq" "Source" "Level" "Subsystem" "Message")
                          :column-weights '(8 10 10 16 56)
                          :action (lambda (tbl) (%inspect-if-live (ui-value tbl)))))
         (log-source-btn
           (make-instance 'ui-button :label "Source: All"
             :action (lambda (n) (declare (ignore n)) (cycle-log-source-filter app))))
         (log-level-btn
           (make-instance 'ui-button :label "Level: Debug"
             :action (lambda (n) (declare (ignore n)) (cycle-log-level-filter app))))
         (logs-toolbar
           (make-instance 'ui-hstack :gap 6 :padding 2
             :children (list log-source-btn
                             log-level-btn
                             (make-instance 'ui-button :label "Refresh"
                               :action (lambda (n) (declare (ignore n)) (refresh-lilac-os-desk app))))))
         (logs-page
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list logs-toolbar
                             (make-instance 'ui-scroll-view :weight 1 :children (list logs-table)))))

         ;; Tab 4: Generations (Gear-1 & Gear-2)
         (generations-table
           (make-instance 'ui-table
                          :headers '("Slot" "ID" "Status" "Flags" "Description")
                          :column-weights '(14 18 14 20 34)
                          :action (lambda (tbl)
                                    (setf (%desk-last-gen-selection app) (ui-value tbl))
                                    (%inspect-if-live (ui-value tbl)))))
         (snapshots-table
           (make-instance 'ui-table
                          :headers '("ID" "Subvol" "Status" "Flags" "Description")
                          :column-weights '(16 20 14 18 32)
                          :action (lambda (tbl)
                                    (setf (%desk-last-gen-selection app) (ui-value tbl))
                                    (%inspect-if-live (ui-value tbl)))))
         (gens-toolbar
           (make-instance 'ui-hstack :gap 6 :padding 2
             :children (list
                        (make-instance 'ui-button :label "Confirm Healthy" :primary t
                          :action (lambda (n) (declare (ignore n))
                                    (confirm-selected-generation-or-snapshot app)))
                        (make-instance 'ui-button :label "Rollback"
                          :action (lambda (n) (declare (ignore n))
                                    (rollback-selected-generation-or-snapshot app)))
                        (make-instance 'ui-button :label "Refresh"
                          :action (lambda (n) (declare (ignore n)) (refresh-lilac-os-desk app))))))
         (generations-page
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list gens-toolbar
                             (make-instance 'ui-label :text "Gear-1 Core Generations" :color-role :accent)
                             (make-instance 'ui-scroll-view :weight 1 :children (list generations-table))
                             (make-instance 'ui-label :text "Gear-2 Btrfs OS Snapshots" :color-role :accent)
                             (make-instance 'ui-scroll-view :weight 1 :children (list snapshots-table)))))

         ;; Tab 5: System
         (session-lbl (make-instance 'ui-label :text "Sessions: -"))
         (net-lbl (make-instance 'ui-label :text "Network: -"))
         (power-lbl (make-instance 'ui-label :text "Power: -"))
         (audio-lbl (make-instance 'ui-label :text "Audio: -"))
         (system-table
           (make-instance 'ui-table
                          :headers '("Category" "Name" "State" "Details")
                          :column-weights '(14 24 16 46)
                          :action (lambda (tbl) (%inspect-if-live (ui-value tbl)))))
         (guests-table
           (make-instance 'ui-table
                          :headers '("Guest" "Tier" "Runtime" "Flags")
                          :column-weights '(24 16 18 42)
                          :action (lambda (tbl) (%inspect-if-live (ui-value tbl)))))
         (system-page
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list (make-instance 'ui-hstack :gap 6 :padding 2
                               :children (append
                                          (list (make-instance 'ui-button :label "Refresh"
                                                  :action (lambda (n) (declare (ignore n))
                                                            (refresh-lilac-os-desk app))))
                                          (when epoch
                                            (list (make-instance 'ui-button :label "Generix Epoch…"
                                                    :id :desk-epoch
                                                    :action (lambda (n) (declare (ignore n))
                                                              (funcall epoch :view :local)))))))
                             session-lbl
                             net-lbl
                             power-lbl
                             audio-lbl
                             (make-instance 'ui-scroll-view :weight 1 :children (list system-table))
                             (make-instance 'ui-label :text "Pillar 4 Foreign Guests" :color-role :accent)
                             (make-instance 'ui-scroll-view :weight 1 :children (list guests-table)))))

         (tabs
           (make-instance 'ui-tab-view
                          :weight 1
                          :titles (if epoch '("Services" "Faults" "Logs" "System")
                                      '("Services" "Faults" "Logs" "Generations" "System"))
                          :children (if epoch (list services-page faults-page logs-page system-page)
                                        (list services-page faults-page logs-page generations-page system-page))))
         (body
           (make-instance 'ui-vstack :gap 4 :padding 6 :weight 1
             :children (list tabs (desk-status-label app)))))
    (setf (desk-tabs app) tabs
          (desk-services-table app) services-table
          (desk-faults-table app) faults-table
          (desk-fault-restarts-bar app) fault-restarts-bar
          (desk-logs-table app) logs-table
          (desk-generations-table app) generations-table
          (desk-snapshots-table app) snapshots-table
          (desk-system-table app) system-table
          (desk-guests-table app) guests-table
          (desk-scope-button app) scope-btn
          (desk-log-source-button app) log-source-btn
          (desk-log-level-button app) log-level-btn
          (desk-net-summary-label app) net-lbl
          (desk-power-summary-label app) power-lbl
          (desk-audio-summary-label app) audio-lbl
          (desk-session-summary-label app) session-lbl)
    (ui-attach (ui-app-root app) body)
    (when auto-refresh
      (refresh-lilac-os-desk app))))

;;; ---------------------------------------------------------------------------
;;; 4. Application & Command Definitions (Top-Level for Zero Style Warnings)
;;; ---------------------------------------------------------------------------

(define-application lilac-os-desk
    (:title "LILAC OS Desk" :default-activity :dev)
  "Interactive LILAC OS service, fault restart, log, generation/snapshot, and system desk."
  (make-instance 'lilac-os-desk-app))

(define-command open-lilac-os-desk ((object presentation-object)) ()
  "Open the LILAC OS Desk window."
  (declare (ignore object))
  (generix.session:open-session-tool 'lilac-os-desk))

(defvar *saved-desk-application* (find-application 'lilac-os-desk))
(defvar *saved-desk-command* (find-command 'open-lilac-os-desk))

;;; ---------------------------------------------------------------------------
;;; 5. Front Panel Status Instrument (:lilac-os)
;;; ---------------------------------------------------------------------------

(defun compute-lilac-os-badge (&optional (backend (current-lilac-os-backend)))
  "Compute (VALUES BADGE-STRING STATE-KEYWORD) from BACKEND.
STATE-KEYWORD is one of :OK, :WARN, :FAULT, or :OFFLINE. Never throws."
  (handler-case
      (let* ((services (cl-lblm:list-os-services backend))
             (faults (cl-lblm:list-os-faults backend))
             (fault-count (length faults)))
        (if (plusp fault-count)
            (values (format nil "LILAC !~D FAULT~:P" fault-count) :fault)
            (let ((total (length services))
                  (running (count :running services :key #'cl-lblm:os-service-state)))
              (values (format nil "LILAC ~D/~D" running total)
                      (if (and (plusp total) (= running total)) :ok :warn)))))
    (error ()
      (values "LILAC offline" :offline))))

(defstruct (lilac-badge-snapshot
             (:constructor make-lilac-badge-snapshot (badge state)))
  (badge "LILAC ..." :type string :read-only t)
  (state :offline    :type keyword :read-only t))

(defvar *lilac-bar-poll-mode* :auto
  "Polling mode for LILAC-OS-BAR-WIDGET: :AUTO (async background thread for blocking
I/O backends, sync fast path for in-memory mocks), :ASYNC, or :SYNC.")

(defclass lilac-os-bar-widget (bw:bar-widget)
  ((badge       :initform "LILAC ..." :accessor lilac-bar-badge)
   (state       :initform :offline    :accessor lilac-bar-state)
   (deadline    :initform -1          :accessor %lilac-bar-deadline)
   (lock        :initform (sb-thread:make-mutex :name "lilac-bar-widget")
                :reader   %lilac-bar-lock)
   (in-flight-p :initform nil         :accessor %lilac-bar-in-flight-p)
   (published   :initform nil         :accessor %lilac-bar-published)
   (applied     :initform nil         :accessor %lilac-bar-applied)))

(defun %lilac-bar-apply-published (widget)
  "Apply any newly published immutable badge snapshot on the compositor thread.
Zero blocking and zero steady-state allocation. Returns T iff display changed."
  (let ((snap (%lilac-bar-published widget)))
    (if (and snap (not (eq snap (%lilac-bar-applied widget))))
        (let* ((new-badge (lilac-badge-snapshot-badge snap))
               (new-state (lilac-badge-snapshot-state snap))
               (changed (or (not (string= new-badge (lilac-bar-badge widget)))
                            (not (eq new-state (lilac-bar-state widget))))))
          (setf (%lilac-bar-applied widget) snap
                (lilac-bar-badge widget) new-badge
                (lilac-bar-state widget) new-state)
          changed)
        nil)))

(defun %lilac-bar-launch-async (widget backend)
  "Launch at most one background refresh thread (single-flight) for WIDGET.
Returns T if a worker thread was started, NIL if one is already in flight."
  (let ((should-launch nil))
    (sb-thread:with-mutex ((%lilac-bar-lock widget))
      (unless (%lilac-bar-in-flight-p widget)
        (setf (%lilac-bar-in-flight-p widget) t
              should-launch t)))
    (when should-launch
      (handler-case
          (sb-thread:make-thread
           (lambda ()
             (unwind-protect
                  (multiple-value-bind (new-badge new-state)
                      (compute-lilac-os-badge backend)
                    (let* ((prev (%lilac-bar-published widget))
                           (snap (if (and prev
                                          (string= new-badge (lilac-badge-snapshot-badge prev))
                                          (eq new-state (lilac-badge-snapshot-state prev)))
                                     prev
                                     (make-lilac-badge-snapshot new-badge new-state))))
                      (sb-thread:with-mutex ((%lilac-bar-lock widget))
                        (setf (%lilac-bar-published widget) snap))))
               (sb-thread:with-mutex ((%lilac-bar-lock widget))
                 (setf (%lilac-bar-in-flight-p widget) nil))))
           :name "lilac-bar-poll")
        (error ()
          (sb-thread:with-mutex ((%lilac-bar-lock widget))
            (setf (%lilac-bar-in-flight-p widget) nil))
          (setf should-launch nil))))
    should-launch))

(defun lilac-bar-refresh (widget &optional (backend (current-lilac-os-backend)) (sync t))
  "Refresh WIDGET's cached badge and state from BACKEND.
When SYNC is true (default), computes and applies synchronously and returns T if display changed.
When SYNC is NIL, triggers a non-blocking single-flight background refresh and returns T iff a
previously published snapshot changed the display."
  (if sync
      (multiple-value-bind (new-badge new-state) (compute-lilac-os-badge backend)
        (let* ((snap (make-lilac-badge-snapshot new-badge new-state))
               (changed (or (not (string= new-badge (lilac-bar-badge widget)))
                            (not (eq new-state (lilac-bar-state widget))))))
          (sb-thread:with-mutex ((%lilac-bar-lock widget))
            (setf (%lilac-bar-published widget) snap))
          (setf (%lilac-bar-applied widget) snap
                (lilac-bar-badge widget) new-badge
                (lilac-bar-state widget) new-state)
          changed))
      (let ((changed (%lilac-bar-apply-published widget)))
        (%lilac-bar-launch-async widget backend)
        changed)))

(defmethod bw:bar-widget-poll ((w lilac-os-bar-widget) now-ms context)
  (declare (ignore context))
  (when *active-desk-apps*
    (%pump-active-desk-apps))
  (let ((changed (%lilac-bar-apply-published w)))
    (when (>= now-ms (%lilac-bar-deadline w))
      (setf (%lilac-bar-deadline w) (+ now-ms 2000))
      (let* ((backend (current-lilac-os-backend))
             (sync-p (ecase *lilac-bar-poll-mode*
                       (:sync t)
                       (:async nil)
                       (:auto (not (%blocking-backend-p backend))))))
        (when (lilac-bar-refresh w backend sync-p)
          (setf changed t))))
    changed))

(defmethod bw:bar-widget-render ((w lilac-os-bar-widget) c x y width height th context)
  (declare (ignore context))
  (let* ((cr (theme:theme-chrome-ramp th))
         (dot-color (case (lilac-bar-state w)
                      (:ok (theme:theme-ok-fg th))
                      (:warn (theme:theme-warn-fg th))
                      (:fault (theme:theme-err-fg th))
                      (otherwise (theme:theme-muted-fg th))))
         (text-color (if (eq (lilac-bar-state w) :fault)
                         (theme:theme-err-fg th)
                         (theme:bevel-ramp-fg cr))))
    (canvas:canvas-fill-bevel-rect c x y width height
                                   (theme:theme-well-base th)
                                   (theme:bevel-ramp-hi cr)
                                   (theme:bevel-ramp-lo cr)
                                   :bevel 1 :sunken-p t)
    (canvas:canvas-fill-rect c (+ x 5) (+ y (max 2 (floor (- height 8) 2))) 8 8 dot-color)
    (canvas:canvas-draw-text c (lilac-bar-badge w)
                             (+ x 17) (+ y (max 1 (floor (- height 14) 2)))
                             text-color :font :mono-small)))

(defmethod bw:bar-widget-handle-click ((w lilac-os-bar-widget) lx ly button context)
  (declare (ignore w lx ly context))
  (when (= button 272)
    (open-lilac-os-desk nil)
    t))

(defmethod bw:bar-widget-mouse-doc ((w lilac-os-bar-widget) context)
  (declare (ignore context))
  (values (lilac-bar-badge w) "Open LILAC OS Desk" "Splice widget" "Super+Right: inspect"))

;;; ---------------------------------------------------------------------------
;;; 6. Plugin Registration & Clean Lifecycle
;;; ---------------------------------------------------------------------------

;;; A managed compositor listens on its own connection. Keep blocking RPCs
;;; off the desktop thread, which must remain free to engage the input grab.

(defvar *power-channel* nil)
(defvar *prior-power-handler* nil)
(defvar *power-handler* nil)

(defun %poll-power (session)
  (dolist (task (generix.async:channel-drain *power-channel*))
    (funcall task session)))

(defun %handle-power-event (channel event)
  (case (getf event :event)
    (:prepare-sleep
     (let ((ready (sb-thread:make-semaphore))
           (deadline (+ (get-internal-real-time) (* 2 internal-time-units-per-second))))
       (labels ((verify-lock (session)
                  (let ((engine (generix.session:session-engine session)))
                    ;; High-rate polling can run twice before a frame. Wait for
                    ;; the primary lock texture as well as the input grab.
                    (when (generix.tier1:engine-locked-p engine)
                      (cond ((plusp (generix.tier1:engine-lock-texture engine))
                             (sb-thread:signal-semaphore ready))
                            ((< (get-internal-real-time) deadline)
                             (generix.async:channel-post channel #'verify-lock)))))))
         (generix.async:channel-post
          channel (lambda (session)
                    (declare (ignore session))
                    (when (< (get-internal-real-time) deadline)
                      (invoke-command 'generix.session:lock-session nil)
                      (generix.async:channel-post channel #'verify-lock))))
         (sb-thread:wait-on-semaphore ready :timeout 2))))
    (:resume
     (generix.async:channel-post
      channel (lambda (session)
                (generix.tier1:engine-mark-dirty (generix.session:session-engine session)))))))

(defun %bridge-power-action (backend channel action)
  (if (member action '(:suspend :hibernate))
      (progn
        (generix.async:submit-async-job
         (lambda ()
           (handler-case
               (cl-lblm:suspend-os backend :state (if (eq action :suspend) :mem :disk))
             (error (err)
               (let ((message (%format-error-summary err)))
                 (generix.async:channel-post
                  channel (lambda (session)
                            (declare (ignore session))
                            (invoke-command 'generix.session:notify-user message)))))))
         :name "LILAC sleep request")
        (values t "Sleep requested from lilac-hostd."))
      (let ((generix.session:*session-power-backend-fn* *prior-power-handler*))
        (generix.session:trigger-session-power action))))

(defun %start-power-bridge ()
  (let ((id (uiop:getenvp "XDG_SESSION_ID"))
        (session generix.session:*active-session*)
        (socket (generix.hostd:resolve-hostd-socket-path)))
    (when (and session id (uiop:string-prefix-p "sess-" id) socket (null *power-channel*))
      (let ((channel (generix.async:make-async-channel))
            (backend (cl-lblm:make-hostd-backend :socket-path socket)))
        (setf *power-channel* channel
              *prior-power-handler* generix.session:*session-power-backend-fn*
              *power-handler* (lambda (action) (%bridge-power-action backend channel action))
              generix.session:*session-power-backend-fn* *power-handler*)
        (generix.session:register-session-poller :lilac-power #'%poll-power)
        (generix.async:submit-async-job
         (lambda ()
           (flet ((stopped () (or (not (eq channel *power-channel*))
                                  (not (generix.session:session-running-p session)))))
             (loop until (stopped) do
               (handler-case
                   (cl-lblm:watch-os-power backend
                     (lambda (event) (%handle-power-event channel event))
                     :session id :stop-p #'stopped)
                 (cl-lblm:os-connection-error () (sleep 2))
                 (error (err)
                   (format *error-output* "~&LILAC sleep notifications unavailable: ~A~%" err)
                   (return))))))
         :name "LILAC power notifications")))))

(defun %stop-power-bridge ()
  (when *power-channel*
    (generix.session:unregister-session-poller :lilac-power)
    (when (eq generix.session:*session-power-backend-fn* *power-handler*)
      (setf generix.session:*session-power-backend-fn* *prior-power-handler*))
    (setf *power-channel* nil *power-handler* nil *prior-power-handler* nil)))

(defun %register-bridge-entries ()
  (%start-power-bridge)
  (setf *saved-desk-application* (or (find-application 'lilac-os-desk) *saved-desk-application*)
        *saved-desk-command* (or (find-command 'open-lilac-os-desk) *saved-desk-command*))
  (when *saved-desk-application*
    (setf (gethash 'lilac-os-desk generix.protocol::*applications*) *saved-desk-application*))
  (when *saved-desk-command*
    (setf (gethash 'open-lilac-os-desk generix.protocol::*commands*) *saved-desk-command*))
  t)

(defun %unregister-bridge-entries ()
  (%stop-power-bridge)
  (remhash 'lilac-os-desk generix.protocol::*applications*)
  (remhash 'open-lilac-os-desk generix.protocol::*commands*)
  (sb-thread:with-mutex (*active-desk-apps-lock*)
    (setf *active-desk-apps* nil))
  (reset-lilac-os-backend)
  t)

(generix.plugins:define-generix-plugin :lilac-os-bridge
  :version "0.1.0"
  :author "LILAC OS"
  :description "Bridges cl-lblm services, interactive fault restarts, logs, generations/snapshots, and hostd into Generix."
  :on-load #'%register-bridge-entries
  :on-unload #'%unregister-bridge-entries
  :bar-widgets (list (list :lilac-os
                           :class 'lilac-os-bar-widget
                           :label "LILAC OS"
                           :zones :both
                           :width 132))
  :menu-items (list (if (generix.desktop-menu:find-desktop-menu-item :applications)
                        (list :lilac-os-desk
                              :label "LILAC OS Desk"
                              :command 'open-lilac-os-desk
                              :parent :applications)
                        (list :lilac-os-desk
                              :label "LILAC OS Desk"
                              :command 'open-lilac-os-desk))))
