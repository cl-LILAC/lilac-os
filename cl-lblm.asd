(asdf:defsystem "cl-lblm"
  :description "Linux-Based Lisp Machine userspace object model, wrappers, and OS adapters"
  :version "0.1.0"
  :serial t
  :components
  ((:module "lisp"
    :serial t
    :components
    ((:file "package")
     (:file "os-protocol")
     (:file "guests")
     (:module "backends"
      :serial t
      :components
      ((:file "linux-host")
       (:file "cl-init-client")))))))
