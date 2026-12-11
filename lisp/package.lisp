(defpackage #:cl-lblm
  (:use #:cl)
  (:export
   ;; OS Backend protocol
   #:os-backend
   #:backend-name
   #:backend-capabilities
   #:list-os-services
   #:list-os-mounts
   #:list-os-network-links
   #:list-os-logs
   #:inspect-os-object
   ;; First-class OS domain objects (Presentation-ready)
   #:os-service
   #:os-service-name
   #:os-service-state
   #:os-service-pid
   #:os-service-dependencies
   #:os-service-description
   #:os-mount
   #:os-mount-source
   #:os-mount-target
   #:os-mount-fstype
   #:os-mount-options
   #:os-network-link
   #:os-network-link-name
   #:os-network-link-operstate
   #:os-network-link-mac
   #:os-network-link-mtu
   #:os-log-record
   #:os-log-timestamp
   #:os-log-level
   #:os-log-subsystem
   #:os-log-message
   ;; Foreign guest apps (Pillar 4)
   #:foreign-guest-app
   #:guest-name
   #:guest-runtime
   #:guest-command
   #:guest-wayland-p
   #:guest-network-p
   #:guest-shared-paths
   #:define-foreign-guest
   #:find-foreign-guest
   #:list-foreign-guests
   #:clear-foreign-guests
   ;; Backends
   #:linux-host-backend
   #:make-linux-host-backend
   #:cl-init-backend
   #:cl-init-socket-path
   #:make-cl-init-backend))
