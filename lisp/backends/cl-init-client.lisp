(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; cl-init Control Socket Client Backend (Stub — wires up in Milestone 1)
;;; ---------------------------------------------------------------------------

(defclass cl-init-backend (os-backend)
  ((socket-path :initarg :socket-path
                :reader cl-init-socket-path
                :initform "/run/cl-init/control.sock"))
  (:default-initargs :name :cl-init)
  (:documentation "Client backend speaking cl-init's s-expression control protocol."))

(defun make-cl-init-backend (&key (socket-path "/run/cl-init/control.sock"))
  (make-instance 'cl-init-backend :socket-path socket-path))

(defmethod backend-capabilities ((backend cl-init-backend))
  '(:services :logs :restarts :generations :power :control-socket))

(defmethod list-os-services ((backend cl-init-backend))
  ;; Milestone 1: send (:id N :op :list-services :args nil) over Unix socket
  ;; and hydrate OS-SERVICE CLOS instances.
  nil)

(defmethod list-os-mounts ((backend cl-init-backend))
  (list-os-mounts (make-linux-host-backend)))

(defmethod list-os-network-links ((backend cl-init-backend))
  (list-os-network-links (make-linux-host-backend)))

(defmethod list-os-logs ((backend cl-init-backend) &key (limit 50) subsystem)
  (declare (ignore limit subsystem))
  nil)

(defmethod inspect-os-object ((backend cl-init-backend) kind name)
  (declare (ignore kind name))
  nil)
