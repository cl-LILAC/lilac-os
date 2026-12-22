(asdf:defsystem "cl-lblm"
  :description "Linux-Based Lisp Machine userspace object model, wrappers, and OS adapters"
  :version "0.4.0"
  :depends-on ("sb-bsd-sockets" "sb-posix")
  :serial t
  :components
  ((:module "lisp"
    :serial t
    :components
    ((:file "package")
     (:file "os-protocol")
     (:file "guests")
     (:file "generations")
     (:file "log-store")
     (:file "hostd-providers")
     (:file "hostd-power-audio")
     (:module "backends"
      :serial t
      :components
      ((:file "linux-host")
       (:file "cl-init-client")
       (:file "logd-client")
       (:file "hostd-client")
       (:file "system")))
     (:file "logd")
     (:file "policy")
     (:file "hostd-session")
     (:file "build")
     (:file "registry")
     (:file "world-provenance")
     (:file "world-storage")
     (:file "packages")
     (:file "host-bundle")
     (:file "release")
     (:file "build-cli")
     (:file "power-input")
     (:file "hostd")
     (:file "epoch-inventory")
     (:file "epoch-approval")
     (:file "host-release")
     (:file "replica-envelope")
     (:file "replica-storage")
     (:file "replica")
     (:file "unit-import")
     (:file "world-client")
     (:file "local-swap")
     (:file "status-display")
     (:file "ctl")
     (:file "world-commands")
     (:file "pkg-commands")
     (:file "install-spec")
     (:file "install")))))
