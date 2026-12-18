;;;; Unit & integration tests for ADR-012:
;;;;   - Pure dry-run desktop build planner (plan-desktop-build)
;;;;   - Structured :on-progress callbacks & self-contained bundle assembly (build-desktop-generation)
;;;;   - Safe archive validation & atomic installation (install-generation-bundle-archive)
;;;;   - Live lilac-hostd :gen-install RPC + hostd-backend + lilac-ctl gen install
;;;;   - Self-contained :desktop generation resolution in linux-session-provider

(defpackage #:cl-lblm-build-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-build-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defun check (label condition)
  (if condition
      (progn (incf *pass*) (format t "  [PASS] ~A~%" label))
      (progn (incf *fail*) (format t "  [FAIL] ~A~%" label))))

(defmacro signals (condition-type form)
  `(handler-case (progn ,form nil)
     (,condition-type () t)))

(defun %write-dummy-file (path content &optional mode)
  (ensure-directories-exist (sb-ext:parse-native-namestring path))
  (with-open-file (out path :direction :output :if-exists :supersede)
    (write-string content out))
  (when mode
    (sb-posix:chmod path mode))
  path)

(defun run-build-tests ()
  (format t "~&Running ADR-012 lilac-build & self-contained generation tests...~%")
  (let* ((pid (sb-posix:getpid))
         (tmp (format nil "/tmp/lilac-build-test-~D" pid))
         (mock-generix (format nil "~A/generix" tmp))
         (mock-lilac (format nil "~A/lilac-os" tmp))
         (mock-core (format nil "~A/fake-generix-desktop" tmp))
         (mock-side2 (format nil "~A/fake-side2d" tmp))
         (mock-sameboy (format nil "~A/fake-libsameboy.so" tmp))
         (groot (format nil "~A/generations" tmp))
         (out-tar (format nil "~A/out/gen-001.tar.zst" tmp))
         (out-tar2 (format nil "~A/out/gen-002.tar.zst" tmp)))
    (unwind-protect
         (progn
           ;; Populate minimal mock generix + lilac-os source trees
           (%write-dummy-file (format nil "~A/generix.asd" mock-generix) "(asdf:defsystem \"generix\")")
           (%write-dummy-file (format nil "~A/lisp/package.lisp" mock-generix) "(defpackage #:generix)")
           (%write-dummy-file (format nil "~A/apps/demo.lisp" mock-generix) "; app")
           (%write-dummy-file (format nil "~A/assets/icons/lambda.png" mock-generix) "PNG")
           (%write-dummy-file (format nil "~A/scripts/run-standalone.lisp" mock-generix) "; run")
           (%write-dummy-file (format nil "~A/build/libhal_wlroots.so" mock-generix) "ELF-WLROOTS" #o755)
           (%write-dummy-file (format nil "~A/build/libgenerix_shader.so" mock-generix) "ELF-SHADER" #o755)
           (%write-dummy-file (format nil "~A/build/libgenerix_font.so" mock-generix) "ELF-FONT" #o755)
           (%write-dummy-file (format nil "~A/build/libgenerix_side2_grid.so" mock-generix) "ELF-SIDE2" #o755)
           (%write-dummy-file (format nil "~A/build/libgenerix_gbc.so" mock-generix) "ELF-GBC" #o755)
           (%write-dummy-file (format nil "~A/build/bootroms/cgb_boot.bin" mock-generix) "ROM")
           (%write-dummy-file (format nil "~A/scripts/build-generix-core.lisp" mock-lilac) "; core")
           (%write-dummy-file mock-core "#!/bin/sh\necho generix\n" #o755)
           (%write-dummy-file mock-side2 "#!/bin/sh\necho side2d\n" #o755)
           (%write-dummy-file mock-sameboy "ELF-SAMEBOY" #o755)

           ;; Exercise only the shared Make staging recipe on fixture files.
           ;; The sibling tree has both a CMake output and a published binary.
           (let ((dist (format nil "~A/side2d/dist/side2d" tmp))
                 (built (format nil "~A/side2d/build/side2d" tmp)))
             (%write-dummy-file built "CMAKE" #o755)
             (%write-dummy-file dist "PUBLISHED" #o755)
             (%write-dummy-file (format nil "~A/Makefile" mock-lilac)
                                (format nil "include ~A~%fixture:~%~C$(call stage-generix-build,stage)~%~Ccp $(SIDE2_BIN) stage/side2d~%"
                                        (truename "Makefile") #\Tab #\Tab))
             (flet ((stage (expected)
                      (cl-lblm::%build-run "make" '("fixture") :directory mock-lilac
                                           :env '("PATH=/usr/bin:/bin"))
                      (check "Image recipe selects the expected sibling daemon"
                             (equal expected (uiop:read-file-string (format nil "~A/stage/side2d" mock-lilac)))))
                    (detected ()
                      (getf (default-desktop-build-spec :lilac-os-dir mock-lilac) :side2-bin)))
               (stage "PUBLISHED")
               (check "Image recipe includes shader and native grid even without optional shims"
                      (and (probe-file (format nil "~A/stage/libgenerix_shader.so" mock-lilac))
                           (probe-file (format nil "~A/stage/libgenerix_side2_grid.so" mock-lilac))))
               (unless (sb-ext:posix-getenv "SIDE2_BIN")
                 (check "Planner prefers the published sibling daemon" (equal dist (detected))))
               (delete-file dist)
               (stage "CMAKE")
               (unless (sb-ext:posix-getenv "SIDE2_BIN")
                 (check "Planner accepts a CMake-only build" (equal built (detected))))))

           ;; 1. Pure spec validation & dry-run planner
           (let* ((spec (default-desktop-build-spec
                         :generix-dir mock-generix
                         :lilac-os-dir mock-lilac
                         :side2-bin mock-side2
                         :sameboy-lib mock-sameboy
                         :output-path out-tar
                         :generations-root groot))
                  (plan (plan-desktop-build spec)))
             (check "next-generation-id starts at gen-001 on empty root"
                    (string= "gen-001" (next-generation-id :desktop :root groot)))
             (check "plan-desktop-build enumerates shims, bootroms, side2d, sameboy, and steps"
                    (and (string= "gen-001" (getf plan :id))
                         (member "libhal_wlroots.so" (getf plan :shims) :test #'string=)
                         (member "libgenerix_shader.so" (getf plan :shims) :test #'string=)
                         (member "libgenerix_side2_grid.so" (getf plan :shims) :test #'string=)
                         (getf plan :has-bootroms-p)
                         (string= mock-side2 (getf plan :side2-bin))
                         (string= mock-sameboy (getf plan :sameboy-lib))
                         (>= (length (getf plan :steps)) 3)))
             (let ((rendered (with-output-to-string (s) (render-desktop-build-plan plan s))))
               (check "render-desktop-build-plan prints id, shims, and archive target"
                      (and (search "gen-001" rendered)
                           (search "libhal_wlroots.so" rendered)
                           (search out-tar rendered))))

             ;; 2. Build + structured :on-progress callbacks + install gen-001
             (let ((events nil))
               (let ((res (build-desktop-generation
                           plan
                           :prebuilt-core-path mock-core
                           :install-p t
                           :on-progress (lambda (ev) (push ev events)))))
                 (setf events (nreverse events))
                 (check "build-desktop-generation writes .tar.zst archive and installs gen-001"
                        (and (getf res :ok)
                             (probe-file out-tar)
                             (> (or (getf res :archive-bytes) 0) 0)
                             (probe-file (format nil "~A/desktop/gen-001/generix-desktop" groot))
                             (probe-file (format nil "~A/desktop/gen-001/build/libhal_wlroots.so" groot))
                             (probe-file (format nil "~A/desktop/gen-001/build/bootroms/cgb_boot.bin" groot))
                             (probe-file (format nil "~A/desktop/gen-001/lib/libsameboy.so" groot))
                             (probe-file (format nil "~A/desktop/gen-001/bin/side2d" groot))
                             (probe-file (format nil "~A/desktop/gen-001/generation.sexp" groot))))
                 (check "build-desktop-generation emits structured :on-progress events for GUIs"
                        (and (>= (length events) 6)
                             (every (lambda (ev)
                                      (and (keywordp (getf ev :stage))
                                           (integerp (getf ev :step))
                                           (integerp (getf ev :total))
                                           (member (getf ev :status) '(:running :done :failed) :test #'eq)
                                           (stringp (getf ev :message))))
                                    events)))
                 (check "next-generation-id advances to gen-002 after gen-001 installed"
                        (string= "gen-002" (next-generation-id :desktop :root groot))))))

           ;; 3. Archive traversal & invalid entry security checks
           (check "%validate-archive-entries rejects absolute paths, .. traversal, and multi-root archives"
                  (and (signals build-error (cl-lblm::%validate-archive-entries '("/etc/passwd")))
                       (signals build-error (cl-lblm::%validate-archive-entries '("gen-002/../evil")))
                       (signals build-error (cl-lblm::%validate-archive-entries '("gen-002/a" "gen-003/b")))
                       (string= "gen-002"
                                (cl-lblm::%validate-archive-entries '("gen-002/" "gen-002/generix-desktop")))))

           ;; 4. Build gen-002 bundle archive only, then install via live lilac-hostd :gen-install RPC
           (let* ((spec2 (default-desktop-build-spec
                          :id "gen-002"
                          :generix-dir mock-generix
                          :lilac-os-dir mock-lilac
                          :side2-bin mock-side2
                          :sameboy-lib mock-sameboy
                          :output-path out-tar2
                          :generations-root groot
                          :description "Second desktop generation"))
                  (res2 (build-desktop-generation spec2 :prebuilt-core-path mock-core)))
             (check "build-desktop-generation produces standalone portable gen-002.tar.zst"
                    (and (getf res2 :ok) (probe-file out-tar2)
                         (null (probe-file (format nil "~A/desktop/gen-002/generix-desktop" groot)))))
             ;; Start real hostd server & install gen-002 in trial mode via hostd-backend + lilac-ctl
             (let* ((sock (format nil "~A/hostd.sock" tmp))
                    (srv (make-hostd-server :socket-path sock :auto-dhcp nil :enforce-policy-p nil))
                    (worker nil))
               (start-hostd-server srv)
               (setf worker
                     (sb-thread:make-thread
                      (lambda ()
                        (let ((cl-lblm:*default-generations-root* groot))
                          (run-hostd srv :tick-seconds 0.01)))
                      :name "test-build-hostd"))
               (unwind-protect
                    (let* ((hbe (make-hostd-backend :socket-path sock))
                           (sys (make-lilac-system-backend :host-backend hbe))
                           (parsed (parse-ctl-args (list "gen" "install" "desktop" out-tar2 "--activate" "--sexp")))
                           (out-s (make-string-output-stream)))
                      (check "parse-ctl-args parses gen install desktop <bundle> --activate --sexp"
                             (and (eq :gen (getf parsed :command))
                                  (eq :install (getf parsed :subcommand))
                                  (eq :desktop (getf parsed :slot))
                                  (string= out-tar2 (getf parsed :bundle-path))
                                  (getf parsed :activate-p)
                                  (getf parsed :trial-p)))
                      (let* ((res (execute-ctl-command sys parsed :stream out-s))
                             (sexp-out (read-from-string (get-output-stream-string out-s))))
                        (check "lilac-ctl gen install routes via hostd :gen-install and activates trial gen-002"
                               (and (listp res)
                                    (string= "gen-002" (getf sexp-out :id))
                                    (getf sexp-out :active-p)
                                    (getf sexp-out :trial-p)
                                    (not (getf sexp-out :known-good-p))))
                        (multiple-value-bind (gens state) (read-staged-generations :desktop :root groot)
                          (check "state.sexp keeps gen-001 known-good while gen-002 is active trial"
                                 (and (= 2 (length gens))
                                      (string= "gen-001" (getf state :known-good))
                                      (string= "gen-002" (getf state :active))
                                      (string= "gen-002" (getf state :trial)))))))
                 (stop-hostd-server srv)
                 (ignore-errors (sb-thread:join-thread worker)))))

           ;; 5. linux-session-provider resolves self-contained gen-002 working-dir, LD_LIBRARY_PATH, PATH
           (let* ((prov (make-linux-session-provider
                         :generations-root groot
                         :chown-p nil))
                  (cfg (list :generation-slot :desktop :generations-root groot :working-dir "/opt/generix")))
             (multiple-value-bind (cmd wd gen-env gid)
                 (cl-lblm::%session-resolve-compositor-spec prov cfg)
               (check "%session-resolve-compositor-spec binds self-contained gen-002 working-dir, lib, bin, and env"
                      (and (string= "gen-002" gid)
                           (string= (format nil "~A/desktop/gen-002/generix-desktop" groot) (first cmd))
                           (string= (format nil "~A/desktop/gen-002" groot) wd)
                           (some (lambda (kv) (search "desktop/gen-002/lib" kv)) gen-env)
                           (some (lambda (kv) (search "desktop/gen-002/bin" kv)) gen-env)
                           (member "LILAC_DESKTOP_GENERATION=gen-002" gen-env :test #'string=))))))
      (ignore-errors (cl-lblm::%delete-tree tmp))))
  (format t "~&Build tests: ~D passed, ~D failed.~%" *pass* *fail*)
  (sb-ext:exit :code (if (zerop *fail*) 0 1)))

(run-build-tests)
