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

(defgeneric list-os-services (backend)
  (:documentation "Return list of OS-SERVICE objects."))

(defgeneric list-os-mounts (backend)
  (:documentation "Return list of OS-MOUNT objects."))

(defgeneric list-os-network-links (backend)
  (:documentation "Return list of OS-NETWORK-LINK objects."))

(defgeneric list-os-logs (backend &key limit subsystem)
  (:documentation "Return list of OS-LOG-RECORD objects."))

(defgeneric inspect-os-object (backend kind name)
  (:documentation "Return a live domain object or structured plist snapshot."))

;;; ---------------------------------------------------------------------------
;;; First-class CLOS OS Objects (designed to map 1:1 to lisp-de Presentations)
;;; ---------------------------------------------------------------------------

(defclass os-service ()
  ((name         :initarg :name         :reader os-service-name)
   (state        :initarg :state        :reader os-service-state        :initform :unknown)
   (pid          :initarg :pid          :reader os-service-pid          :initform nil)
   (dependencies :initarg :dependencies :reader os-service-dependencies :initform nil)
   (description  :initarg :description  :reader os-service-description  :initform "")))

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
   (message   :initarg :message   :reader os-log-message)))
