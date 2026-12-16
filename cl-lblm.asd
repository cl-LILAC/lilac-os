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
     (:file "build-cli")
     (:file "hostd")
     (:file "unit-import")
     (:file "ctl")
     (:file "install-spec")
     (:file "install")))))
