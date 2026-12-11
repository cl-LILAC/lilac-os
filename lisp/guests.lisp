(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Pillar 4: Explicit Foreign Guest App Containment Model
;;; ---------------------------------------------------------------------------

(defclass foreign-guest-app ()
  ((name         :initarg :name         :reader guest-name)
   (runtime      :initarg :runtime      :reader guest-runtime      :initform :flatpak)
   (command      :initarg :command      :reader guest-command      :initform nil)
   (wayland-p    :initarg :wayland-p    :reader guest-wayland-p    :initform t)
   (network-p    :initarg :network-p    :reader guest-network-p    :initform t)
   (shared-paths :initarg :shared-paths :reader guest-shared-paths :initform nil))
  (:documentation "Descriptor for a non-Lisp Linux application (browser, game, etc.)
hosted as an explicitly contained Wayland guest."))

(defvar *foreign-guests* (make-hash-table :test #'eq)
  "Registry of defined FOREIGN-GUEST-APP descriptors.")

(defun clear-foreign-guests ()
  (clrhash *foreign-guests*))

(defun find-foreign-guest (name)
  (gethash name *foreign-guests*))

(defun list-foreign-guests ()
  (let ((acc '()))
    (maphash (lambda (_k v) (declare (ignore _k)) (push v acc)) *foreign-guests*)
    (sort acc #'string< :key (lambda (g) (symbol-name (guest-name g))))))

(defmacro define-foreign-guest (name &key (runtime :flatpak) command
                                       (wayland-p t) (network-p t) shared-paths)
  "Register a contained foreign Linux application."
  `(setf (gethash ',name *foreign-guests*)
         (make-instance 'foreign-guest-app
                        :name ',name
                        :runtime ,runtime
                        :command ,command
                        :wayland-p ,wayland-p
                        :network-p ,network-p
                        :shared-paths ,shared-paths)))
