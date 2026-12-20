;;;; make test-world-runtime, or run on the current build/gen-001 with
;;;; GENERIX_DIR=../generix sbcl --no-sysinit --no-userinit --script tests/test-world-runtime.lisp
(require :asdf)
(asdf:load-asd (truename "cl-lblm.asd"))
(asdf:load-system :cl-lblm)
(load (merge-pathnames "tests/test-dumped-worker.lisp"
                       (uiop:ensure-directory-pathname (or (uiop:getenvp "GENERIX_DIR") "../generix/"))))
(in-package #:cl-lblm)

(defun world-test-write (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out)))

(defun world-test-edit (file from to)
  (let* ((source (uiop:read-file-string file :external-format :utf-8))
         (start (search from source)))
    (assert start () "Update the test fixture for ~A. No ~S found." file from)
    (world-test-write file (concatenate 'string (subseq source 0 start) to
                                        (subseq source (+ start (length from)))))))

(defun test-world-runtime ()
  (let* ((tmp (%build-private-directory))
         (home (format nil "~A/private-home" tmp))
         (base (string-right-trim "/" (namestring (truename "build/gen-001/"))))
         (working (format nil "~A/working copy" tmp))
         (archive (format nil "~A/world.tar.zst" tmp))
         (parent (truename (format nil "~A/generix-desktop" base)))
         (original (%build-inputs base))
         (digest (make-string 64 :initial-element #\a)))
    (flet ((edit (rel) (format nil "~A/~A" working rel))
           (saved (rel) (format nil "~A/gen-002/~A" tmp rel))
           (save (&optional callback)
             (build-world-generation working "gen-002" archive :parent "gen-001" :parent-sha256 digest
                                     :os-snapshot "os-004" :abi-requires '(:glibc-min "2.39")
                                     :on-progress callback)))
      (unwind-protect
           (progn
             ;; Neither the compiler nor a restored worker may read these.
             (dolist (file '(".sbclrc" "Repos/lilac/cl-side2/cl-side2.asd" ".config/generix/config.lisp"))
               (world-test-write (format nil "~A/~A" home file) "(error \"used the wrong HOME\")"))
             (sb-posix:setenv "HOME" home 1)
             ;; The child is dumped with a different, short-lived build TMPDIR.
             (sb-posix:setenv "TMPDIR" tmp 1)
             (generix.worker::test-dumped-worker parent "0xFFBE")
             (%build-run "cp" (list "-a" "--reflink=auto" base working))
             (world-test-edit (edit "lisp/protocol.lisp") "(#xFFFF \"Del\")"
                              "(#xFFFF \"Del\") (#xFFBE \"F1\")")
             ;; A clean compiler must not keep the removed definition around.
             (world-test-edit (edit "lisp/motion.lisp") "(defun motion-target "
                              "(defun saved-motion-target ")
             (world-test-write (edit ".lilac/base.sexp") "(:format 1 :base \"not-trusted\")")
             (world-test-write (edit "generation.sexp") "(:id \"not-trusted\")")
             (world-test-write (edit ".lilac/changes.lisp")
                               "(cl:in-package \"GENERIX.PROTOCOL\")
(defun world-marker () \"first\")
(cl:in-package \"CL-USER\")
(defparameter *captured-marker* (generix.protocol::world-marker))
(cl:in-package \"GENERIX.PROTOCOL\")
(defun world-marker () \"second ☀\")")
             (world-test-write (edit "assets/new.txt") "original snapshot")
             (world-test-write (edit "bin/extra-helper") "helper")
             (sb-posix:chmod (edit "bin/extra-helper") #o755)
             (world-test-write (edit "lib/new-library.dat") "native payload")
             (world-test-write (edit "build/bootroms/additional.bin") "rom")
             (world-test-write (edit ".hidden/custom") "hidden")
             (assert
              (equal archive
                     (save (lambda (event)
                             ;; Edits after capture belong to the next save.
                             (when (and (eq (getf event :stage) :snapshot)
                                        (eq (getf event :status) :done))
                               (world-test-write (edit "assets/new.txt") "later edit"))))))
             (%build-run "tar" (list "--zstd" "-xf" archive "-C" tmp))
             (let ((child (truename (saved "generix-desktop")))
                   (meta (%read-data-file (saved "bundle-manifest.sexp"))))
               (assert (and (equal (getf meta :parent) "gen-001")
                            (equal (getf meta :parent-sha256) digest)
                            (equal (getf meta :os-snapshot) "os-004")
                            (equal (getf meta :abi-requires) '(:glibc-min "2.39"))
                            (not (%exists-p (saved "generation.sexp")))
                            (not (%exists-p (saved ".lilac/base.sexp")))))
               (assert (equal "later edit" (uiop:read-file-string (edit "assets/new.txt"))))
               (assert (logtest #o111 (sb-posix:stat-mode (sb-posix:stat (saved "bin/extra-helper")))))
               (dolist (file '("bin/extra-helper" "lib/new-library.dat" "build/bootroms/additional.bin"
                               ".hidden/custom" "build/libgenerix_side2_grid.so" ".lilac/changes.lisp"
                               "toolchain/bin/sbcl" "toolchain/lib/sbcl/sbcl.core" "toolchain/COPYING"
                               "sources/cl-side2/src/package.lisp" "sources/lilac-os/lisp/package.lisp"))
                 (%build-run "cmp" (list (edit file) (saved file))))
               (generix.worker::test-dumped-worker child "F1")
               ;; A runtime must use the saved definitions, not replay the journal on boot.
               (world-test-write (saved ".lilac/changes.lisp") "(error \"journal replayed on startup\")")
               (assert
                (equal "T"
                       (generix.worker::evaluate-in-image
                        child
                        "(and (equal \"gen-002\" (uiop:getenv \"LILAC_DESKTOP_GENERATION\"))
                              (equal \"original snapshot\" (uiop:read-file-string
                                (asdf:system-relative-pathname :generix \"assets/new.txt\")))
                              (uiop:with-temporary-file (:pathname p)
                                (equal (uiop:pathname-directory-pathname p)
                                       (uiop:default-temporary-directory)))
                              (equal *captured-marker* \"first\")
                              (equal (generix.protocol::world-marker) \"second ☀\")
                              (not (fboundp 'generix.motion:motion-target))
                              (fboundp 'generix.motion::saved-motion-target) t)")))
               (assert (equal "T" (generix.worker::evaluate-in-image
                                   parent "(and (equal \"0xFFBE\" (generix.protocol:format-key-chord 0 #xffbe))
                                                (not (fboundp 'generix.protocol::world-marker))
                                                (fboundp 'generix.motion:motion-target) t)"))))
             (let ((before (nth-value 1 (%build-run "sha256sum" (list archive)))))
               (world-test-write (edit "sources/lilac-os/scripts/build-generix-core.lisp")
                                 "(error \"deliberate compiler failure\")")
               (assert (handler-case (progn (save) nil)
                         (build-error (c) (search "deliberate compiler failure" (build-error-message c)))))
               (sb-posix:symlink "/etc" (edit "outside"))
               (assert (handler-case (progn (save) nil)
                         (build-error (c) (eq :snapshot (build-error-stage c)))))
               (assert (equal before (nth-value 1 (%build-run "sha256sum" (list archive))))))
             (assert (equal original (%build-inputs base)))
             (format t "PASS clean Save World, ordered journal, deletion, assets, lineage, failed saves and immutable parent~%"))
        (%delete-tree tmp)))))

(test-world-runtime)
