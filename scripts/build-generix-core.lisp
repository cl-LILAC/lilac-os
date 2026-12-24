;;;; Build a fast-starting pre-dumped standalone executable containing
;;;; cl-lblm (lilac-os) + Generix (:generix) for LILAC OS desktop boots.
;;;;
;;;; Environment variables:
;;;;   GENERIX_CORE_OUT  Output executable path (default: build/generix-desktop)
;;;;   GENERIX_DIR       Path to Generix checkout (default: ../generix)
;;;;   CL_SIDE2_DIR      Path to cl-side2 (default: sibling of Generix)
;;;;   LILAC_BUILD_WORLD Apply the staged definition journal when set to 1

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

(defun %lilac-system-p (name)
  (member (subseq name 0 (position #\/ name)) '("generix" "cl-side2" "cl-lblm" "glisp")
          :test #'string=))

(defun %lilac-source-roots (root side2 os &optional glisp)
  "Use one explicit set of origins during both compilation and image startup."
  ;; generix.asd also supports standalone checkouts. Require the pinned ASD
  ;; before evaluating it so it cannot fall back to a checkout in $HOME.
  (let ((client (truename (merge-pathnames "cl-side2.asd" side2)))
        (desktop (truename (merge-pathnames "generix.asd" root)))
        (system (truename (merge-pathnames "cl-lblm.asd" os)))
        (glisp-asd (when (and glisp (probe-file (merge-pathnames "glisp.asd" glisp)))
                     (truename (merge-pathnames "glisp.asd" glisp)))))
    (dolist (key '("CL_SOURCE_REGISTRY" "ASDF_OUTPUT_TRANSLATIONS"))
      (sb-posix:unsetenv key))
    (sb-posix:setenv "GENERIX_DIR" (sb-ext:native-namestring root) 1)
    (sb-posix:setenv "CL_SIDE2_DIR" (sb-ext:native-namestring side2) 1)
    (sb-posix:setenv "LILAC_OS_DIR" (sb-ext:native-namestring os) 1)
    (when glisp-asd
      (sb-posix:setenv "GLISP_DIR" (sb-ext:native-namestring glisp) 1))
    (asdf:clear-configuration)
    (setf asdf:*central-registry* nil)
    (asdf:initialize-source-registry
     (append (list :source-registry (list :directory root) (list :directory side2)
                   (list :directory os))
             (when glisp-asd (list (list :directory glisp)))
             (list :ignore-inherited-configuration)))
    (let* ((cache-env (%lilac-env-nonempty "LILAC_BUILD_FASL_CACHE"))
           (cache-root (when cache-env
                         (merge-pathnames
                          (format nil "~A/" (uiop:implementation-identifier))
                          (%lilac-ensure-dir-pathname cache-env)))))
      (if cache-root
          (asdf:initialize-output-translations
           (append (list :output-translations
                         (list (merge-pathnames "**/*.*" side2)
                               (merge-pathnames "cl-side2/**/*.*" cache-root))
                         (list (merge-pathnames "**/*.*" os)
                               (merge-pathnames "lilac-os/**/*.*" cache-root)))
                   (when glisp-asd
                     (list (list (merge-pathnames "**/*.*" glisp)
                                 (merge-pathnames "glisp/**/*.*" cache-root))))
                   (list (list (merge-pathnames "**/*.*" root)
                               (merge-pathnames "generix/**/*.*" cache-root))
                         '(t :user-cache) :ignore-inherited-configuration)))
          (asdf:initialize-output-translations
           '(:output-translations (t :user-cache) :ignore-inherited-configuration))))
    (dolist (name (asdf:registered-systems))
      (when (%lilac-system-p name) (asdf:clear-system name)))
    (mapc #'asdf:load-asd (remove nil (list system client glisp-asd desktop)))))

(let* ((os (%lilac-repo-root))
       (root (truename (%lilac-ensure-dir-pathname
                        (or (%lilac-env-nonempty "GENERIX_DIR")
                            (merge-pathnames "../generix/" os)))))
       (side2 (truename (%lilac-ensure-dir-pathname
                         (or (%lilac-env-nonempty "CL_SIDE2_DIR")
                             (merge-pathnames "../cl-side2/" root)))))
       (glisp-cand (%lilac-ensure-dir-pathname
                    (or (%lilac-env-nonempty "GLISP_DIR")
                        (merge-pathnames "../glisp/" root))))
       (glisp (when (probe-file (merge-pathnames "glisp.asd" glisp-cand))
                (truename glisp-cand))))
  (%lilac-source-roots root side2 os glisp)
  ;; When compiling against a persistent FASL cache, mark already-required SBCL
  ;; contribs immutable so freshly staged contrib .asd timestamps cannot force
  ;; downstream systems (cl-side2/transport, cl-lblm, generix) to recompile.
  (when (%lilac-env-nonempty "LILAC_BUILD_FASL_CACHE")
    (dolist (contrib '("sb-posix" "sb-bsd-sockets"))
      (when (member contrib *modules* :test #'string-equal)
        (asdf:register-immutable-system contrib))))
  (format t "~&[build-generix-core] Loading ~A, ~A and ~A~%" os side2 root)
  (asdf:load-system :cl-lblm)
  (asdf:load-system :generix)
  (let* ((pkg (find-package :generix.world))
         (prepare (and pkg (find-symbol "PREPARE-IMAGE" pkg))))
    (when (and prepare (fboundp prepare)) (funcall prepare)))
  ;; Replay once in a fresh compiler process. Never LOAD writable changes in
  ;; the session launcher or its sandbox workers.
  (let ((journal (merge-pathnames ".lilac/changes.lisp" root)))
    (when (and (equal "1" (%lilac-env-nonempty "LILAC_BUILD_WORLD"))
               (probe-file journal))
      (format t "~&[build-generix-core] Replaying ~A~%" journal)
      (load journal :external-format :utf-8 :verbose nil :print nil))))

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
  (%reset-symbol-value-if-bound :generix.side2  "*GRID-LIBRARY-LOADED*" nil)
  (%reset-symbol-value-if-bound :generix.side2  "*GRID-SERIAL-SAP*" nil)
  (%reset-symbol-value-if-bound :generix.shader-hal "*EGL-LIB-LOADED*" nil)
  (%reset-symbol-value-if-bound :glisp.egl "*EGL-LIB-LOADED*" nil)
  (%reset-symbol-value-if-bound :generix.side2  "*PENDING-SAP*"          nil)
  (%reset-symbol-value-if-bound :generix.gbc-studio "*GBC-LIBRARY-LOADED*" nil)
  (%reset-symbol-value-if-bound :generix.gbc-studio "*GBC-GAMEPAD-LIBRARY-LOADED*" nil))

(defun %ensure-generix-runtime-cwd ()
  "Relocate to the running image only. A broken generation must fail closed."
  (let* ((executable (truename sb-ext:*runtime-pathname*))
         (root (uiop:pathname-directory-pathname executable))
         (dir (string-right-trim "/" (sb-ext:native-namestring root)))
         (toolchain (merge-pathnames "toolchain/lib/sbcl/" root))
         (descriptor (cl-lblm::%read-data-file (format nil "~A/generation.sexp" dir)))
         (manifest (cl-lblm::%read-data-file (format nil "~A/bundle-manifest.sexp" dir)))
         (id (or (getf descriptor :id) (getf manifest :id))))
    (sb-posix:chdir dir)
    (setf *default-pathname-defaults* root
          generix.worker::*generation-executable* executable)
    ;; A shell used to launch the image may itself be a development shell.
    ;; Prefer this generation's shims, even when such a shell has overrides.
    (dolist (key '("GENERIX_SIDE2_GRID_LIBRARY" "GENERIX_TS_LIB" "GENERIX_SHADER_LIB"
                   "GENERIX_GBC_LIBRARY" "GENERIX_GBC_GAMEPAD_LIBRARY"))
      (sb-posix:unsetenv key))
    (sb-posix:setenv "GENERIX_ROOT" dir 1)
    (sb-posix:setenv "LILAC_GENERATION_DIR" dir 1)
    (if id (sb-posix:setenv "LILAC_DESKTOP_GENERATION" id 1)
        (sb-posix:unsetenv "LILAC_DESKTOP_GENERATION"))
    (if (probe-file (merge-pathnames "sbcl.core" toolchain))
        (sb-posix:setenv "SBCL_HOME" (sb-ext:native-namestring toolchain) 1)
        (sb-posix:unsetenv "SBCL_HOME"))
    (%lilac-source-roots root (merge-pathnames "sources/cl-side2/" root)
                         (merge-pathnames "sources/lilac-os/" root)
                         (let ((g (merge-pathnames "sources/glisp/" root)))
                           (when (probe-file (merge-pathnames "glisp.asd" g)) g)))
    ;; Plugin :depends-on edges must use the definitions in the dumped image.
    ;; Explicit development reloads use the working tree, independent of ASDF.
    (dolist (name (asdf:registered-systems))
      (when (%lilac-system-p name) (asdf:register-immutable-system name)))
    ;; Pre-loaded SBCL contrib modules (e.g. sb-bsd-sockets) must stay
    ;; resolvable by ASDF even when a worker launches without pre-set SBCL_HOME.
    (dolist (contrib '("sb-posix" "sb-bsd-sockets" "sb-introspect" "sb-cltl2" "sb-concurrency"))
      (when (member contrib *modules* :test #'string-equal)
        (asdf:register-immutable-system contrib)))
    (dolist (pkg '(:generix.syntax :generix.shader-hal))
      (%reset-symbol-value-if-bound pkg "*SOURCE-DIRECTORY*" (merge-pathnames "lisp/" root)))
    (generix.icons:reload-icons)
    ;; These defaults are otherwise computed in the private build HOME.
    (setf generix.workbench::*notes-dir*
          (merge-pathnames "Documents/SilverBulletAiMemory/" (user-homedir-pathname))
          generix.workbench::*notes-outbox-dir*
          (merge-pathnames ".local/state/generix/notes-outbox/" (user-homedir-pathname)))
    (let ((quota (uiop:ensure-directory-pathname
                  (or (uiop:getenvp "AI_QUOTA_STATE_DIR")
                      (merge-pathnames "ai-quota/"
                                       (uiop:ensure-directory-pathname
                                        (or (uiop:getenvp "XDG_STATE_HOME")
                                            (merge-pathnames ".local/state/" (user-homedir-pathname)))))))))
      (setf generix.ai-quota::*ai-quota-state-dir* quota
            generix.ai-quota::*default-ai-quota-state-dir* quota))))

(defun %print-generix-desktop-usage (&optional (stream *standard-output*))
  (format stream "Usage: generix-desktop [OPTIONS]~%~%")
  (format stream "LILAC OS pre-dumped Generix + cl-lblm standalone desktop compositor.~%~%")
  (format stream "Options:~%")
  (format stream "  -h, --help            Show this usage summary and exit~%")
  (format stream "      --version         Show version information and exit~%")
  (format stream "      --repl-port PORT  TCP port for live REPL server (default: 4005)~%")
  (format stream "      --worker          Serve framed sandbox requests on stdin/stdout~%")
  (format stream "      --minimal         Run thin Wayland WM mode with cadrlet as primary cockpit~%")
  (format stream "      --backend NAME    Display HAL backend: wlroots (default) or kms (zero Wayland)~%")
  (format stream "      --with-wl-bridge  Start out-of-process Wayland/X11 bridge (with --backend kms)~%")
  (format stream "      --no-terminal     Do not auto-spawn an initial terminal/cadrlet window~%")
  (finish-output stream))

(defun %parse-generix-desktop-args (argv)
  (let ((repl-port 4005)
        (spawn-terminal-p t)
        (minimal-p nil)
        (backend nil)
        (wl-bridge-p nil)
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
          ((string= arg "--minimal")
           (setf minimal-p t))
          ((string= arg "--with-wl-bridge")
           (setf wl-bridge-p t))
          ((string= arg "--backend")
           (unless tail
             (format *error-output* "generix-desktop: --backend requires wlroots or kms~%")
             (sb-ext:exit :code 2))
           (let ((raw (pop tail)))
             (cond
               ((string-equal raw "wlroots") (setf backend :wlroots))
               ((string-equal raw "kms")     (setf backend :kms))
               (t
                (format *error-output* "generix-desktop: invalid --backend ~S (expected wlroots or kms)~%" raw)
                (sb-ext:exit :code 2)))))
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
    (values repl-port spawn-terminal-p minimal-p backend wl-bridge-p)))

(defun lilac-generix-desktop-main ()
  "Standalone toplevel entrypoint for the pre-dumped Generix + cl-lblm desktop image."
  ;; Refresh UIOP runtime caches (uiop:*user-cache*, *temporary-directory*,
  ;; stdio streams) from the live user environment before redirecting stdout.
  (uiop:call-image-restore-hook)
  ;; No config, plugins, FFI, display connection, readiness or session for workers.
  ;; Keep every byte of stdout reserved for the framed transport.
  (when (equal (rest sb-ext:*posix-argv*) '("--worker"))
    (handler-case
        (progn
          (sb-posix:unsetenv "LILAC_WORLD_TRIAL")
          (let ((*standard-output* *error-output*)) (%ensure-generix-runtime-cwd))
          (generix.worker::child-main)
          (sb-ext:exit :code 0))
      (error (c)
        (format *error-output* "generix-desktop --worker: ~A~%" c)
        (finish-output *error-output*)
        (sb-ext:exit :code 1))))
  (multiple-value-bind (repl-port spawn-terminal-p minimal-p backend wl-bridge-p)
      (%parse-generix-desktop-args (rest sb-ext:*posix-argv*))
    (handler-case
        (progn
          (%reset-generix-ffi-state)
          (%ensure-generix-runtime-cwd)
          (let ((run-fn (find-symbol "RUN-STANDALONE-SESSION" :generix.session)))
            (unless (and run-fn (fboundp run-fn))
              (error "GENERIX.SESSION:RUN-STANDALONE-SESSION is not defined"))
            (funcall run-fn :repl-port repl-port
                            :spawn-terminal-p spawn-terminal-p
                            :minimal-p minimal-p
                            :backend backend
                            :wl-bridge-p wl-bridge-p))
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
  (when (or generix.session::*active-session* (generix.worker:list-workers)
            (remove sb-thread:*current-thread* (sb-thread:list-all-threads)))
    (error "Refusing to save a running desktop, workers or background threads"))
  (ensure-directories-exist out-path)
  (%reset-generix-ffi-state)
  ;; Clear build-time FASL output translations before dumping so no build cache
  ;; path is retained in the saved desktop executable.
  (asdf:clear-output-translations)
  (uiop:call-image-dump-hook)
  (format t "~&[build-generix-core] Saving executable core to ~A~%" out-path)
  (finish-output)
  (sb-ext:save-lisp-and-die out-path
                            :toplevel #'cl-user::lilac-generix-desktop-main
                            :executable t
                            :save-runtime-options t
                            :compression (if (member :sb-core-compression *features*) t nil)))
