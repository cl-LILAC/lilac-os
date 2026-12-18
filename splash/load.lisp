;;;; Keep the UI out of the daemons and their dumped cores.
(require :asdf)
(asdf:load-asd (truename "cl-lblm.asd"))
(asdf:load-system "cl-lblm")
(defpackage #:lilac-splash (:use #:cl #:cl-lblm) (:export #:main))
(in-package #:lilac-splash)

(dolist (file '("model" "screen" "art" "greetd" "console"))
  (load (merge-pathnames (format nil "~A.lisp" file) *load-truename*)))
