(asdf:defsystem "cl-lblm"
  :description "Linux-Based Lisp Machine userspace object model, wrappers, and OS adapters"
  :version "0.1.0"
  :depends-on ("sb-bsd-sockets" "sb-posix")
  :serial t
  :components
  ((:module "lisp"
    :serial t
    :components
    ((:file "package")
     (:file "os-protocol")
     (:file "generations")
     (:file "guests")
     (:module "backends"
      :serial t
      :components
      ((:file "linux-host")
       (:file "cl-init-client")))))))
