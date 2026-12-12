(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; OS Backend Protocol (seam between lisp-de Presentations and OS plumbing)
;;; ---------------------------------------------------------------------------

(defclass os-backend ()
  ((name :initarg :name :reader backend-name :initform :abstract))
  (:documentation "Base class for OS inspection/control backends."))

(defgeneric backend-capabilities (backend)
  (:documentation "Return list of capability keywords supported by BACKEND.")
  (:method ((backend os-backend)) nil))

(define-condition os-backend-error (error)
  ((backend :initarg :backend :reader os-error-backend)
   (operation :initarg :operation :reader os-error-operation)
   (type :initarg :type :reader os-error-type :initform :backend-error)
   (message :initarg :message :reader os-error-message)
   (restarts :initarg :restarts :reader os-error-restarts :initform nil))
  (:report (lambda (condition stream)
             (format stream "~S ~S (~S): ~A"
                     (backend-name (os-error-backend condition))
                     (os-error-operation condition)
                     (os-error-type condition)
                     (os-error-message condition)))))

(define-condition os-connection-error (os-backend-error) ()
  (:default-initargs :type :connection-error)
  (:documentation "Transport failure, including timeout or unexpected disconnect."))

(define-condition os-protocol-error (os-backend-error) ()
  (:default-initargs :type :protocol-error)
  (:documentation "A control message was invalid or the peer rejected the request."))

(define-condition os-remote-error (os-protocol-error) ()
  (:documentation "A well-formed error reply. TYPE, MESSAGE and RESTARTS come from the peer."))

(defun %unsupported (backend operation)
  (error 'os-backend-error :backend backend :operation operation
                           :type :unsupported-operation
                           :message "Operation unavailable on this backend"))

(defgeneric ping-os-backend (backend)
  (:documentation "Return a plist describing the backend's liveness and version.")
  (:method ((backend os-backend)) (%unsupported backend :ping)))

(defgeneric list-os-services (backend)
  (:documentation "Return list of OS-SERVICE objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-mounts (backend)
  (:documentation "Return list of OS-MOUNT objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-network-links (backend)
  (:documentation "Return list of OS-NETWORK-LINK objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-logs (backend &key limit subsystem)
  (:documentation "Return list of OS-LOG-RECORD objects.")
  (:method ((backend os-backend) &key limit subsystem)
    (declare (ignore limit subsystem))
    nil))

(defgeneric list-os-faults (backend)
  (:documentation "Return pending OS-FAULT objects, if supported.")
  (:method ((backend os-backend)) nil))

(defgeneric inspect-os-object (backend kind name)
  (:documentation "Return a live domain object or structured plist snapshot.")
  (:method ((backend os-backend) kind name)
    (declare (ignore kind name))
    nil))

(defgeneric start-os-service (backend name)
  (:documentation "Start NAME and its dependencies and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :start-service)))

(defgeneric stop-os-service (backend name)
  (:documentation "Stop NAME and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :stop-service)))

(defgeneric restart-os-service (backend name)
  (:documentation "Restart NAME and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :restart-service)))

(defgeneric invoke-os-restart (backend fault-id restart)
  (:documentation "Resolve FAULT-ID with a named restart and return the resolution plist.")
  (:method ((backend os-backend) fault-id restart)
    (declare (ignore fault-id restart))
    (%unsupported backend :invoke-restart)))

(defgeneric request-os-power (backend action)
  (:documentation "Request an explicit power ACTION and return its acknowledgement plist.")
  (:method ((backend os-backend) action)
    (declare (ignore action))
    (%unsupported backend :system-power)))

(defclass os-event-stream () ()
  (:documentation "A single-reader subscription. Close it with CLOSE-OS-EVENT-STREAM."))

(defgeneric open-os-event-stream (backend &key topics)
  (:documentation "Subscribe to TOPICS, defaulting to (:SERVICE :LOG :UEVENT).")
  (:method ((backend os-backend) &key topics)
    (declare (ignore topics))
    (%unsupported backend :subscribe-events)))

(defgeneric read-os-event (stream &key timeout-seconds)
  (:documentation "Return one event plist or NIL on timeout. Zero (default) polls.
Partial messages survive timeouts. Disconnection signals OS-CONNECTION-ERROR."))

(defgeneric close-os-event-stream (stream)
  (:documentation "Release a subscription. Repeated closes are harmless."))

;;; ---------------------------------------------------------------------------
;;; First-class CLOS OS Objects (designed to map 1:1 to lisp-de Presentations)
;;; ---------------------------------------------------------------------------

(defclass os-service ()
  ((name         :initarg :name         :reader os-service-name)
   (state        :initarg :state        :reader os-service-state        :initform :unknown)
   (pid          :initarg :pid          :reader os-service-pid          :initform nil)
   (dependencies :initarg :dependencies :reader os-service-dependencies :initform nil)
   (description  :initarg :description  :reader os-service-description  :initform "")
   (command      :initarg :command      :reader os-service-command      :initform nil)
   (autostart    :initarg :autostart    :reader os-service-autostart    :initform nil)
   (cgroup       :initarg :cgroup       :reader os-service-cgroup       :initform nil)
   (cgroup-stats :initarg :cgroup-stats :reader os-service-cgroup-stats :initform nil)
   (restart-policy :initarg :restart-policy :reader os-service-restart-policy :initform nil)
   (restart-count  :initarg :restart-count  :reader os-service-restart-count  :initform 0)
   (max-restarts   :initarg :max-restarts   :reader os-service-max-restarts   :initform nil)
   (exit-status    :initarg :exit-status    :reader os-service-exit-status    :initform nil)
   (last-fault     :initarg :last-fault     :reader os-service-last-fault     :initform nil
                   :documentation "Historical fault plist, independent of pending restarts.")))

(defclass os-mount ()
  ((source  :initarg :source  :reader os-mount-source)
   (target  :initarg :target  :reader os-mount-target)
   (fstype  :initarg :fstype  :reader os-mount-fstype)
   (options :initarg :options :reader os-mount-options :initform "")))

(defclass os-network-link ()
  ((name      :initarg :name      :reader os-network-link-name)
   (operstate :initarg :operstate :reader os-network-link-operstate :initform :unknown)
   (mac       :initarg :mac       :reader os-network-link-mac       :initform nil)
   (mtu       :initarg :mtu       :reader os-network-link-mtu       :initform nil)))

(defclass os-log-record ()
  ((timestamp :initarg :timestamp :reader os-log-timestamp)
   (level     :initarg :level     :reader os-log-level)
   (subsystem :initarg :subsystem :reader os-log-subsystem)
   (message   :initarg :message   :reader os-log-message)
   (data      :initarg :data      :reader os-log-data :initform nil)))

(defclass os-fault ()
  ((id        :initarg :id        :reader os-fault-id)
   (service   :initarg :service   :reader os-fault-service)
   (reason    :initarg :reason    :reader os-fault-reason)
   (message   :initarg :message   :reader os-fault-message)
   (exit-code :initarg :exit-code :reader os-fault-exit-code :initform nil)
   (timestamp :initarg :timestamp :reader os-fault-timestamp)
   (restarts  :initarg :restarts  :reader os-fault-restarts :initform nil))
  (:documentation "A pending service fault with an opaque ID and available restart names."))
