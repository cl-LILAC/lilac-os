;;;; External Generix plugin bridging cl-lblm (LILAC OS) into a live Generix
;;;; session with zero hard coupling in Generix.
;;;;
;;;; Provides:
;;;;   - First-class Presentations & Object Inspector views for cl-lblm objects
;;;;   - Front Panel / Top Strip :lilac-os status instrument
;;;;   - Managed session power requests and sleep notifications via lilac-hostd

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

(defun %safe-accessor (symbol object &optional default)
  "Call SYMBOL on OBJECT when SYMBOL is fboundp; return DEFAULT on error or absence."
  (if (and symbol (fboundp symbol) object)
      (handler-case (funcall (symbol-function symbol) object)
        (error () default))
      default))

(defun %format-error-summary (condition)
  (typecase condition
    (cl-lblm:os-backend-error
     (or (cl-lblm:os-error-message condition) (princ-to-string condition)))
    (t (princ-to-string condition))))

(defun %join-strings (items &optional (sep ", "))
  (with-output-to-string (out)
    (loop for (item . more) on items do
      (princ item out)
      (when more (write-string sep out)))))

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
;;; 3. Front Panel Status Instrument (:lilac-os)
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

(defmethod bw:bar-widget-mouse-doc ((w lilac-os-bar-widget) context)
  (declare (ignore context))
  (values (lilac-bar-badge w) "" "Splice widget" "Super+Right: inspect"))

;;; ---------------------------------------------------------------------------
;;; 4. Plugin Registration & Clean Lifecycle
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

(defun %unregister-bridge-entries ()
  (%stop-power-bridge)
  (reset-lilac-os-backend)
  t)

(generix.plugins:define-generix-plugin :lilac-os-bridge
  :version "0.1.0"
  :author "LILAC OS"
  :description "Bridges cl-lblm services, interactive fault restarts, logs, generations/snapshots, and hostd into Generix."
  :on-load #'%start-power-bridge
  :on-unload #'%unregister-bridge-entries
  :bar-widgets (list (list :lilac-os
                           :class 'lilac-os-bar-widget
                           :label "LILAC OS"
                           :zones :both
                           :width 132)))
