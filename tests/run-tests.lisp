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
              (string= (os-network-link-name lo) "lo"))))

;; 2. cl-init client backend shape
(let ((client (make-cl-init-backend)))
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

(format t "~&Results: ~D passed, ~D failed.~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
