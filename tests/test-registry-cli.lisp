;;;; End-to-end CLI & live hostd integration tests for ADR-013 Slice 3:
;;;;   - parse-build-cli-args (desktop --push, publish)
;;;;   - parse-ctl-args (gen remote-list, gen pull)
;;;;   - resolve-registry-provider (config name, default priority, direct URL/path)
;;;;   - Full loop: build-and-push-desktop-generation (Ed25519 signed)
;;;;       -> lilac-ctl gen remote-list
;;;;       -> lilac-ctl gen pull --plan
;;;;       -> lilac-ctl gen pull --activate -> live lilac-hostd :gen-install -> staged & active

(defpackage #:cl-lblm-registry-cli-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-registry-cli-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defun check (label condition)
  (if condition
      (progn (incf *pass*) (format t "  [PASS] ~A~%" label))
      (progn (incf *fail*) (format t "  [FAIL] ~A~%" label))))

(defmacro signals-reg (stage form)
  `(handler-case (progn ,form nil)
     (registry-error (e)
       (or (null ,stage) (eq (registry-error-stage e) ,stage)))))

(defun %write-file (path content &optional mode)
  (ensure-directories-exist (sb-ext:parse-native-namestring path))
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string content out))
  (when mode
    (sb-posix:chmod path mode))
  path)

(defun %read-file (path)
  (with-open-file (in path :direction :input :external-format :utf-8)
    (let ((s (make-string-output-stream)))
      (loop for line = (read-line in nil nil)
            while line
            do (write-string line s)
               (write-char #\Newline s))
      (get-output-stream-string s))))

(defun %gen-ed25519 (path comment)
  (let ((proc (sb-ext:run-program "/usr/bin/ssh-keygen"
                                  (list "-q" "-t" "ed25519" "-N" "" "-C" comment "-f" path)
                                  :output :stream :error :stream :wait t)))
    (unless (zerop (sb-ext:process-exit-code proc))
      (error "ssh-keygen failed"))
    (values path
            (string-trim '(#\Space #\Tab #\Newline #\Return)
                         (%read-file (format nil "~A.pub" path))))))

(defun run-registry-cli-tests ()
  (format t "~&Running ADR-013 Slice 3 CLI & live hostd pull/push tests...~%")
  (let* ((pid (sb-posix:getpid))
         (tmp (format nil "/tmp/lilac-reg-cli-test-~D" pid))
         (mock-generix (format nil "~A/generix" tmp))
         (mock-lilac (format nil "~A/lilac-os" tmp))
         (mock-client (format nil "~A/cl-side2" tmp))
         (reg-dir (format nil "~A/registry" tmp))
         (cfg-path (format nil "~A/registries.sexp" tmp))
         (groot (format nil "~A/generations" tmp))
         (sock (format nil "~A/hostd.sock" tmp)))
    (unwind-protect
         (progn
           ;; 1. CLI arg parsers
           (let ((opts (parse-build-cli-args
                        '("desktop" "--push" "lan" "--signing-key" "/tmp/k"
                          "--channel" "desktop/x86_64" "--no-latest" "--sexp"))))
             (check "parse-build-cli-args parses desktop --push without --output"
                    (and (eq (getf opts :mode) :desktop)
                         (string= (getf opts :push-target) "lan")
                         (string= (getf opts :signing-key) "/tmp/k")
                         (string= (getf opts :channel) "desktop/x86_64")
                         (null (getf opts :set-latest))
                         (getf opts :sexp))))
           (let ((opts (parse-build-cli-args
                        '("publish" "/tmp/gen-009.tar.zst" "--push" "lan" "--id" "gen-009"
                          "--slot" "desktop" "--arch" "aarch64" "--description" "Reform build"))))
             (check "parse-build-cli-args parses publish subcommand"
                    (and (eq (getf opts :mode) :publish)
                         (string= (getf opts :bundle-path) "/tmp/gen-009.tar.zst")
                         (string= (getf opts :push-target) "lan")
                         (string= (getf opts :id) "gen-009")
                         (eq (getf opts :slot) :desktop)
                         (string= (getf opts :arch) "aarch64"))))
           (check "parse-build-cli-args rejects publish without --id"
                  (eq (getf (parse-build-cli-args '("publish" "/tmp/x.tar.zst" "--push" "lan")) :mode) :error))

           (let ((p1 (parse-ctl-args '("gen" "remote-list" "desktop" "--registry" "lan" "--arch" "x86-64" "--sexp"))))
             (check "parse-ctl-args parses gen remote-list"
                    (and (eq (getf p1 :command) :gen)
                         (eq (getf p1 :subcommand) :remote-list)
                         (eq (getf p1 :slot) :desktop)
                         (string= (getf p1 :registry) "lan")
                         (eq (getf p1 :arch) :x86_64)
                         (getf p1 :sexp))))
           (let ((p2 (parse-ctl-args '("gen" "pull" "desktop" "--id" "gen-002" "--activate" "--no-trial" "--plan"))))
             (check "parse-ctl-args parses gen pull"
                    (and (eq (getf p2 :command) :gen)
                         (eq (getf p2 :subcommand) :pull)
                         (eq (getf p2 :slot) :desktop)
                         (string= (getf p2 :id) "gen-002")
                         (getf p2 :activate-p)
                         (null (getf p2 :trial-p))
                         (getf p2 :plan-only))))
           (check "parse-ctl-args rejects gen pull without slot"
                  (eq (getf (parse-ctl-args '("gen" "pull")) :command) :error))
           (check "parse-ctl-args rejects invalid --arch"
                  (eq (getf (parse-ctl-args '("gen" "pull" "desktop" "--arch" "mips64")) :command) :error))
           (check "default-registry-channel formats slot/arch"
                  (string= (default-registry-channel :desktop :aarch64) "desktop/aarch64"))
           (let ((p3 (parse-ctl-args '("gen" "promote" "desktop/x86_64/staging" "desktop/x86_64" "--id" "gen-003" "--no-latest" "--sexp")))
                 (p4 (parse-ctl-args '("gen" "gc" "--registry" "herbarium" "--keep" "5" "--grace" "0" "--apply"))))
             (check "parse-ctl-args parses gen promote"
                    (and (eq (getf p3 :command) :gen)
                         (eq (getf p3 :subcommand) :promote)
                         (string= (getf p3 :from-channel) "desktop/x86_64/staging")
                         (string= (getf p3 :to-channel) "desktop/x86_64")
                         (string= (getf p3 :id) "gen-003")
                         (null (getf p3 :set-latest))
                         (getf p3 :sexp)))
             (check "parse-ctl-args parses gen gc (dry-run default vs --apply)"
                    (and (eq (getf p4 :command) :gen)
                         (eq (getf p4 :subcommand) :gc)
                         (= (getf p4 :keep) 5)
                         (= (getf p4 :grace) 0)
                         (null (getf p4 :dry-run))
                         (getf (parse-ctl-args '("gen" "gc")) :dry-run))))

           ;; 2. Setup mock Generix repo + real Ed25519 key + registries.sexp
           (%write-file (format nil "~A/generix.asd" mock-generix) "(defsystem \"generix\")\n")
           (%write-file (format nil "~A/lisp/core.lisp" mock-generix) "(in-package :cl-user)\n")
           (%write-file (format nil "~A/apps/demo.lisp" mock-generix) "(in-package :cl-user)\n")
           (%write-file (format nil "~A/assets/icon.txt" mock-generix) "icon\n")
           (%write-file (format nil "~A/scripts/run-standalone.lisp" mock-generix) "(format t \"hi\")\n")
           (%write-file (format nil "~A/build/libhal_wlroots.so" mock-generix) "ELF-FAKE-WLROOTS" #o755)
           (%write-file (format nil "~A/build/libgenerix_side2_grid.so" mock-generix) "GRID" #o755)
           (%write-file (format nil "~A/cl-side2.asd" mock-client) "; client")
           (%write-file (format nil "~A/src/client.lisp" mock-client) "; client")
           (%write-file (format nil "~A/cl-lblm.asd" mock-lilac) "; os")
           (%write-file (format nil "~A/lisp/package.lisp" mock-lilac) "; os")
           (%write-file (format nil "~A/plugins/bridge.lisp" mock-lilac) "; bridge")
           (%write-file (format nil "~A/scripts/build-generix-core.lisp" mock-lilac)
                        "(with-open-file (s (sb-ext:posix-getenv \"GENERIX_CORE_OUT\") :direction :output)
                           (format s \"#!/bin/sh~%printf '000008(:READY)'~%\"))")

           (multiple-value-bind (priv-key pub-key)
               (%gen-ed25519 (format nil "~A/builder_ed25519" tmp) "builder@steam-machine1")
             (%write-file
              cfg-path
              (format nil "(:version 1~% :registries~% ((:name \"lan\" :kind :local-dir :url ~S :trusted-keys (~S) :priority 10 :enabled t)))~%"
                      reg-dir pub-key))

             ;; resolve-registry-provider checks
             (check "resolve-registry-provider resolves default highest-priority registry"
                    (string= (registry-name (resolve-registry-provider nil :config-path cfg-path)) "lan"))
             (check "resolve-registry-provider resolves direct local path"
                    (eq (registry-kind (resolve-registry-provider reg-dir)) :local-dir))
             (check "resolve-registry-provider resolves direct ssh:// URL"
                    (eq (registry-kind (resolve-registry-provider "ssh://swatson@chungus2/srv/reg")) :ssh))
             (check "resolve-registry-provider rejects unknown configured name"
                    (signals-reg :config (resolve-registry-provider "nope" :config-path cfg-path)))

             ;; 3. Build + Ed25519-signed push via build-and-push-desktop-generation
             (let* ((spec (default-desktop-build-spec
                           :id "gen-001"
                           :generix-dir mock-generix
                           :lilac-os-dir mock-lilac
                           :cl-side2-dir mock-client
                           :generations-root groot
                           :description "Slice 3 signed desktop build"))
                    (plan (plan-desktop-build spec))
                    (events nil)
                    (res (build-and-push-desktop-generation
                          plan
                          :push-target "lan"
                          :signing-key priv-key
                          :registries-config cfg-path
                          :abi-requires (host-abi-requires)
                          :on-progress (lambda (ev) (push ev events))))
                    (pub (getf res :published)))
               (check "build-and-push-desktop-generation builds, signs, and pushes to lan"
                      (and (getf res :ok)
                           (null (getf res :output-path)) ; temp bundle cleaned up
                           (not (null pub))
                           (getf pub :signed-p)
                           (string= (getf pub :registry) "lan")
                           (string= (getf pub :channel) (default-registry-channel :desktop (detect-host-arch)))
                           (string= (getf pub :id) "gen-001")
                           (>= (length events) 6)
                           (probe-file (format nil "~A/index.sexp" reg-dir))
                           (probe-file (format nil "~A/index.sexp.sig" reg-dir))))

               ;; 4. Start live lilac-hostd and test lilac-ctl gen remote-list + gen pull!
               (let* ((server (make-hostd-server :socket-path sock :auto-dhcp nil :enforce-policy-p nil))
                      (worker nil))
                 (start-hostd-server server)
                 (setf worker
                       (sb-thread:make-thread
                        (lambda ()
                          (let ((cl-lblm:*default-generations-root* groot))
                            (run-hostd server :tick-seconds 0.01)))
                        :name "slice3-test-hostd"))
                 (unwind-protect
                      (let ((backend (make-lilac-system-backend
                                      :host-backend (make-hostd-backend :socket-path sock))))
                        ;; 4a. lilac-ctl gen remote-list (human + sexp)
                        (let ((out (with-output-to-string (s)
                                     (execute-ctl-command
                                      backend
                                      (parse-ctl-args
                                       (list "gen" "remote-list" "desktop"
                                             "--registries-config" cfg-path))
                                      :stream s))))
                          (check "lilac-ctl gen remote-list renders verified remote generation table"
                                 (and (search "lan" out)
                                      (search "gen-001" out)
                                      (search "ok" out)
                                      (search "Slice 3 signed desktop build" out))))

                        ;; 4b. lilac-ctl gen pull --plan (dry-run, nothing installed)
                        (let ((out (with-output-to-string (s)
                                     (execute-ctl-command
                                      backend
                                      (parse-ctl-args
                                       (list "gen" "pull" "desktop" "--plan"
                                             "--registries-config" cfg-path))
                                      :stream s))))
                          (check "lilac-ctl gen pull --plan verifies signature without installing"
                                 (and (search "Pull plan:" out)
                                      (search "verified" out)
                                      (search "compatible" out)
                                      (null (probe-file (format nil "~A/desktop/gen-001/generix-desktop" groot))))))

                        ;; 4c. lilac-ctl gen pull desktop --activate -> live hostd :gen-install
                        (let ((out (with-output-to-string (s)
                                     (execute-ctl-command
                                      backend
                                      (parse-ctl-args
                                       (list "gen" "pull" "desktop" "--activate"
                                             "--registries-config" cfg-path))
                                      :stream s))))
                          (check "lilac-ctl gen pull --activate downloads, verifies, and installs via live hostd"
                                 (and (search "Pulled lan/" out)
                                      (search "installed desktop/gen-001" out)
                                      (search "active: yes" out)
                                      (probe-file (format nil "~A/desktop/gen-001/generix-desktop" groot))
                                      (probe-file (format nil "~A/desktop/gen-001/build/libhal_wlroots.so" groot))
                                      (probe-file (format nil "~A/desktop/state.sexp" groot)))))

                        ;; 4d. Tampered index.sexp rejected fail-closed by lilac-ctl gen pull
                        (%write-file (format nil "~A/index.sexp" reg-dir)
                                     (concatenate 'string (%read-file (format nil "~A/index.sexp" reg-dir)) " "))
                        (check "lilac-ctl gen pull rejects tampered index.sexp fail-closed"
                               (signals-reg
                                :verify
                                (execute-ctl-command
                                 backend
                                 (parse-ctl-args
                                  (list "gen" "pull" "desktop" "--plan"
                                        "--registries-config" cfg-path))
                                 :stream (make-broadcast-stream)))))
                   (stop-hostd-server server)
                   (ignore-errors (sb-thread:join-thread worker)))))))
      (ignore-errors
        (sb-ext:run-program "/usr/bin/rm" (list "-rf" tmp) :wait t))))
  (format t "~&Registry CLI tests complete: ~D passed, ~D failed.~%" *pass* *fail*)
  (unless (zerop *fail*)
    (sb-ext:exit :code 1)))

(run-registry-cli-tests)
