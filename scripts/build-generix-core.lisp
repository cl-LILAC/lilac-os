;;;; Build a fast-starting pre-dumped standalone executable containing
;;;; cl-lblm (lilac-os) + Generix (:generix) for LILAC OS desktop boots.
;;;;
;;;; Environment variables:
;;;;   GENERIX_CORE_OUT  Output executable path (default: build/generix-desktop)
;;;;   GENERIX_DIR       Path to Generix checkout (default: ../generix)

(require :asdf)
(require :sb-posix)
(require :sb-bsd-sockets)

(in-package #:cl-user)

(defun %lilac-env-nonempty (name)
  (let ((val (sb-ext:posix-getenv name)))
    (when (and (stringp val) (plusp (length val)))
      val)))

(defun %lilac-repo-root ()
  (if *load-truename*
      (truename (merge-pathnames "../" (make-pathname :name nil :type nil
                                                      :defaults *load-truename*)))
      (truename *default-pathname-defaults*)))

(defun %lilac-ensure-dir-pathname (path)
  (let ((s (namestring (pathname path))))
    (pathname (if (and (plusp (length s)) (char= (char s (1- (length s))) #\/))
                  s
                  (concatenate 'string s "/")))))

(let* ((lilac-root (%lilac-repo-root))
       (generix-env (%lilac-env-nonempty "GENERIX_DIR"))
       (generix-dir (truename
                     (if generix-env
                         (%lilac-ensure-dir-pathname
                          (merge-pathnames generix-env *default-pathname-defaults*))
                         (merge-pathnames "../generix/" lilac-root))))
       (cl-lblm-asd (merge-pathnames "cl-lblm.asd" lilac-root))
       (generix-asd (merge-pathnames "generix.asd" generix-dir)))
  (format t "~&[build-generix-core] Loading cl-lblm from ~A~%" cl-lblm-asd)
  (asdf:load-asd cl-lblm-asd)
  (asdf:load-system :cl-lblm)
  (format t "~&[build-generix-core] Loading generix from ~A~%" generix-asd)
  (asdf:load-asd generix-asd)
  (asdf:load-system :generix))

(defun %reset-symbol-value-if-bound (package-name symbol-name new-value)
  (let* ((pkg (find-package package-name))
         (sym (and pkg (find-symbol symbol-name pkg))))
    (when (and sym (boundp sym))
      (setf (symbol-value sym) new-value))))

(defun %reset-generix-ffi-state ()
  "Clear cached FFI loaded-state globals so shared libraries reload cleanly at runtime."
  (%reset-symbol-value-if-bound :generix.hal    "*LOADED-HAL-LIBRARY*"   nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-LIB-LOADED*"      nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-CELLS-AVAILABLE*" :unknown)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-REGULAR*"         nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-LARGE*"           nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-MONO-SMALL*"      nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-MONO-BOLD*"       nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-UI-REGULAR*"      nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-UI-BOLD*"         nil)
  (%reset-symbol-value-if-bound :generix.canvas "*FONT-UI-SMALL*"        nil)
  (%reset-symbol-value-if-bound :generix.shell  "*PTY-LIB-LOADED*"       nil)
  (%reset-symbol-value-if-bound :generix.terminal "*TERM-LIB-LOADED*"    nil)
  (%reset-symbol-value-if-bound :generix.syntax "*TS-LIBRARY*"           nil)
  (%reset-symbol-value-if-bound :generix.side2  "*LIBRARY-LOADED*"       nil)
  (%reset-symbol-value-if-bound :generix.side2  "*PENDING-SAP*"          nil)
  (%reset-symbol-value-if-bound :generix.gbc-studio "*GBC-LIBRARY-LOADED*" nil)
  (%reset-symbol-value-if-bound :generix.gbc-studio "*GBC-GAMEPAD-LIBRARY-LOADED*" nil))

(defun %relocate-generix-asdf-systems ()
  "Re-point ASDF :generix system source directory and cached default icon paths
to the live runtime checkout so /opt/generix/assets/... is used instead of the
build host's source tree."
  (let ((asd (ignore-errors (truename (merge-pathnames "generix.asd" *default-pathname-defaults*)))))
    (when asd
      (dolist (name (copy-list (asdf:registered-systems)))
        (when (or (string= name "generix")
                  (and (>= (length name) 8)
                       (string= (subseq name 0 8) "generix/")))
          (ignore-errors (asdf:clear-system name))))
      (ignore-errors (asdf:load-asd asd))
      ;; Mark pre-dumped Generix & cl-lblm systems immutable so external .asd
      ;; plugins declaring :depends-on ("generix") resolve against the already-
      ;; loaded image instead of recompiling generix/base at runtime.
      (dolist (name (copy-list (asdf:registered-systems)))
        (when (or (string= name "generix")
                  (string= name "cl-lblm")
                  (and (>= (length name) 8)
                       (string= (subseq name 0 8) "generix/")))
          (ignore-errors (asdf:register-immutable-system name))))
      ;; Re-register default icon paths against the relocated :generix system root.
      (let* ((pkg (find-package :generix.icons))
             (icons-sym (and pkg (find-symbol "*ICONS*" pkg)))
             (ids-sym (and pkg (find-symbol "*DEFAULT-IDS*" pkg)))
             (reg-fn (and pkg (find-symbol "REGISTER-ICON-FILE" pkg))))
        (when (and icons-sym (boundp icons-sym)
                   ids-sym (boundp ids-sym)
                   reg-fn (fboundp reg-fn))
          (clrhash (symbol-value icons-sym))
          (dolist (id (symbol-value ids-sym))
            (funcall (symbol-function reg-fn)
                     id
                     (asdf:system-relative-pathname
                      :generix (format nil "assets/icons/~(~A~).png" id)))))))))

(defun %generix-core-directory ()
  "Return the directory pathname containing the running generix-desktop binary, or NIL."
  (let ((cand (or (and (boundp 'sb-ext:*core-pathname*) sb-ext:*core-pathname*)
                  (first sb-ext:*posix-argv*))))
    (when cand
      (let ((resolved (ignore-errors (truename cand))))
        (when resolved
          (make-pathname :name nil :type nil :defaults resolved))))))

(defun %ensure-generix-runtime-cwd ()
  "Locate the self-contained Generix runtime directory (preferring the directory
beside the running generix-desktop binary, then getcwd, $GENERIX_DIR, /opt/generix),
chdir there, sync *DEFAULT-PATHNAME-DEFAULTS*, and relocate ASDF/icon paths."
  (setf *default-pathname-defaults* (%lilac-ensure-dir-pathname (sb-posix:getcwd)))
  (let* ((core-dir (%generix-core-directory))
         (env-dir (%lilac-env-nonempty "GENERIX_DIR"))
         (candidates (remove nil
                             (list (when core-dir (namestring core-dir))
                                   (namestring *default-pathname-defaults*)
                                   (when env-dir
                                     (namestring (%lilac-ensure-dir-pathname env-dir)))
                                   "/opt/generix/"))))
    (dolist (dir candidates)
      (let ((so (merge-pathnames "build/libhal_wlroots.so" (pathname dir))))
        (when (probe-file so)
          (let* ((true-dir (truename (pathname dir)))
                 (dir-str (string-right-trim "/" (namestring true-dir))))
            (sb-posix:chdir dir-str)
            (setf *default-pathname-defaults* (%lilac-ensure-dir-pathname true-dir)))
          (return t)))))
  (%relocate-generix-asdf-systems))

(defun %print-generix-desktop-usage (&optional (stream *standard-output*))
  (format stream "Usage: generix-desktop [OPTIONS]~%~%")
  (format stream "LILAC OS pre-dumped Generix + cl-lblm standalone desktop compositor.~%~%")
  (format stream "Options:~%")
  (format stream "  -h, --help            Show this usage summary and exit~%")
  (format stream "      --generix-worker  Run the framed SANDBOX protocol on stdin/stdout alone~%")
  (format stream "      --version         Show version information and exit~%")
  (format stream "      --repl-port PORT  TCP port for live REPL server (default: 4005)~%")
  (format stream "      --no-terminal     Do not auto-spawn an initial terminal window~%")
  (finish-output stream))

(defun %parse-generix-desktop-args (argv)
  (let ((repl-port 4005)
        (spawn-terminal-p t)
        (tail argv))
    (loop while tail do
      (let ((arg (pop tail)))
        (cond
          ((or (string= arg "-h") (string= arg "--help"))
           (%print-generix-desktop-usage *standard-output*)
           (sb-ext:exit :code 0))
          ((string= arg "--version")
           (format *standard-output* "generix-desktop (LILAC OS + Generix 0.1.0 / cl-lblm 0.4.0, SBCL ~A)~%"
                   (lisp-implementation-version))
           (finish-output *standard-output*)
           (sb-ext:exit :code 0))
          ((string= arg "--no-terminal")
           (setf spawn-terminal-p nil))
          ((string= arg "--repl-port")
           (unless tail
             (format *error-output* "generix-desktop: --repl-port requires a port number~%")
             (sb-ext:exit :code 2))
           (let* ((raw (pop tail))
                  (parsed (ignore-errors (parse-integer raw :junk-allowed nil))))
             (unless (and parsed (<= 1 parsed 65535))
               (format *error-output* "generix-desktop: invalid --repl-port ~S~%" raw)
               (sb-ext:exit :code 2))
             (setf repl-port parsed)))
          (t
           (format *error-output* "generix-desktop: unknown option ~S (try --help)~%" arg)
           (sb-ext:exit :code 2)))))
    (values repl-port spawn-terminal-p)))

(defun lilac-generix-desktop-main ()
  "Standalone toplevel entrypoint for the pre-dumped Generix + cl-lblm desktop image."
  (setf generix.worker::*generation-executable* sb-ext:*runtime-pathname*)
  ;; Do not relocate/load ASDs, start a REPL, or initialize the compositor.
  ;; The worker already contains this generation's Generix definitions.
  (when (equal (rest sb-ext:*posix-argv*) '("--generix-worker"))
    (handler-case
        (progn
          (generix.worker::child-main)
          (sb-ext:exit :code 0))
      (error (condition)
        (format *error-output* "Generix worker failed: ~A~%" condition)
        (finish-output *error-output*)
        (sb-ext:exit :code 1))))
  (multiple-value-bind (repl-port spawn-terminal-p)
      (%parse-generix-desktop-args (rest sb-ext:*posix-argv*))
    (handler-case
        (progn
          (%reset-generix-ffi-state)
          (%ensure-generix-runtime-cwd)
          (let ((run-fn (find-symbol "RUN-STANDALONE-SESSION" :generix.session)))
            (unless (and run-fn (fboundp run-fn))
              (error "GENERIX.SESSION:RUN-STANDALONE-SESSION is not defined"))
            (funcall run-fn :repl-port repl-port :spawn-terminal-p spawn-terminal-p))
          (sb-ext:exit :code 0))
      (error (c)
        (format *error-output* "~%generix standalone fatal error: ~A~%" c)
        (ignore-errors (sb-debug:print-backtrace :stream *error-output* :count 25))
        (finish-output *error-output*)
        (ignore-errors
          (let* ((pkg (find-package :generix.session))
                 (sym (and pkg (find-symbol "*ACTIVE-SESSION*" pkg)))
                 (fn  (and pkg (find-symbol "DESTROY-DESKTOP-SESSION" pkg))))
            (when (and sym (boundp sym) (symbol-value sym) fn (fboundp fn))
              (funcall fn (symbol-value sym)))))
        (sb-ext:exit :code 1)))))

(let* ((lilac-root (%lilac-repo-root))
       (out-env (%lilac-env-nonempty "GENERIX_CORE_OUT"))
       (out-path (if out-env
                     (merge-pathnames out-env *default-pathname-defaults*)
                     (merge-pathnames "build/generix-desktop" lilac-root))))
  (ensure-directories-exist out-path)
  (%reset-generix-ffi-state)
  (format t "~&[build-generix-core] Saving executable core to ~A~%" out-path)
  (finish-output)
  (sb-ext:save-lisp-and-die out-path
                            :toplevel #'cl-user::lilac-generix-desktop-main
                            :executable t
                            ;; Preserve desktop defaults but honor worker heap caps.
                            :save-runtime-options :accept-runtime-options
                            :compression (if (member :sb-core-compression *features*) t nil)))
