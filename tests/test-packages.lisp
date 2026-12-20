;;;; Tier 2 Live Generix Packages test suite (lilac-os Slice 1)

(defpackage #:cl-lblm-pkg-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-pkg-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defun check (label cond)
  (if cond
      (progn (incf *pass*) (format t "  [PASS] ~A~%" label))
      (progn (incf *fail*) (format t "  [FAIL] ~A~%" label))))

(defmacro signals-p (condition-type form)
  `(handler-case (progn ,form nil)
     (,condition-type () t)))

(defun %write-text (path text)
  (ensure-directories-exist (sb-ext:parse-native-namestring path))
  (with-open-file (out (sb-ext:parse-native-namestring path)
                       :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out))
  path)

(defun %read-text (path)
  (with-open-file (in (sb-ext:parse-native-namestring path)
                      :direction :input :external-format :utf-8)
    (let ((s (make-string-output-stream)))
      (loop for line = (read-line in nil nil)
            while line do (write-string line s) (write-char #\Newline s))
      (get-output-stream-string s))))

(defun %run (prog args &optional dir)
  (let* ((exe (or (cl-lblm::%build-find-program prog) prog))
         (proc (sb-ext:run-program exe args
                                   :directory (when dir (sb-ext:parse-native-namestring (format nil "~A/" dir)))
                                   :output nil :error nil :search nil :wait t)))
    (sb-ext:process-exit-code proc)))

(defun %rm-rf (path)
  (ignore-errors
    (sb-ext:run-program "/usr/bin/chmod" (list "-R" "u+w" path) :output nil :error nil :wait t)
    (sb-ext:run-program "/usr/bin/rm" (list "-rf" path) :output nil :error nil :wait t)))

(defun run-pkg-tests ()
  (format t "~&Running Tier 2 live packages test suite...~%")
  (let* ((tmp (format nil "/tmp/lilac-pkg-test-~D" (sb-posix:getpid)))
         (repo (format nil "~A/generix-pilot" tmp))
         (pkg-src (format nil "~A/apps/calendar" repo))
         (out-dir (format nil "~A/out" tmp))
         (reg-dir (format nil "~A/registry" tmp))
         (store-root (format nil "~A/generations" tmp))
         (key-path (format nil "~A/reg_ed25519" tmp))
         (cfg-path (format nil "~A/registries.sexp" tmp)))
    (unwind-protect
         (progn
           (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" out-dir)))
           (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" store-root)))

           ;; 1. Manifest schema validation
           (let ((sha (make-string 64 :initial-element #\a)))
             (check "valid package.sexp manifest parses and normalizes"
                    (let ((m (validate-package-manifest
                              (list :format 1 :slot :pkg :id "calendar" :version "0.1.0"
                                    :arch :any :generix-api 1
                                    :systems '("generix-pkg-calendar")
                                    :entry-asd "generix-pkg-calendar.asd"
                                    :reload-mode :hot
                                    :files (list (list :path "generix-pkg-calendar.asd" :sha256 sha)
                                                 (list :path "calendar.lisp" :sha256 sha))))))
                      (and (string= (getf m :id) "calendar")
                           (eq (getf m :arch) :any)
                           (eq (getf m :reload-mode) :hot))))
             (check "rejects :shims with :arch :any"
                    (signals-p package-error-condition
                      (validate-package-manifest
                       (list :format 1 :slot :pkg :id "native" :version "0.1.0"
                             :arch :any :generix-api 1
                             :systems '("native") :entry-asd "native.asd"
                             :shims '("libfoo.so")
                             :files (list (list :path "native.asd" :sha256 sha)
                                          (list :path "libfoo.so" :sha256 sha))))))
             (check "rejects path traversal in :files"
                    (signals-p package-error-condition
                      (validate-package-manifest
                       (list :format 1 :slot :pkg :id "evil" :version "0.1.0"
                             :arch :any :generix-api 1
                             :systems '("evil") :entry-asd "evil.asd"
                             :files (list (list :path "evil.asd" :sha256 sha)
                                          (list :path "../etc/passwd" :sha256 sha))))))
             (check "rejects #. read-eval in package.sexp string"
                    (signals-p package-error-condition
                      (read-package-manifest-string "(:format #.(+ 1 0))"))))

           ;; 2. Cross-arch :any ABI compatibility
           (check "check-generation-abi treats :arch :any as compatible on x86_64 and aarch64"
                  (and (check-generation-abi '(:id "calendar-0.1.0")
                                             :host-abi '(:arch :x86_64 :glibc "2.39" :wlroots "0.20")
                                             :entry-arch :any)
                       (check-generation-abi '(:id "calendar-0.1.0")
                                             :host-abi '(:arch :aarch64 :glibc "2.39" :wlroots "0.20")
                                             :entry-arch :any)))

           ;; 3. Git-tag release discipline & deterministic bundle packing
           (%write-text (format nil "~A/generix-pkg-calendar.asd" pkg-src)
                        "(asdf:defsystem \"generix-pkg-calendar\" :serial t :components ((:file \"calendar\")))~%")
           (%write-text (format nil "~A/calendar.lisp" pkg-src)
                        "(defpackage #:pilot.cal (:use #:cl) (:export #:version #:self-check))
(in-package #:pilot.cal)
(defun version () \"0.1.0\")
(defun self-check () (list :ok t :version (version)))
")
           (%run "git" (list "init" "-q" repo))
           (%run "git" (list "-C" repo "config" "user.email" "test@lilac.lan"))
           (%run "git" (list "-C" repo "config" "user.name" "Lilac Test"))
           (%run "git" (list "-C" repo "add" "."))
           (%run "git" (list "-C" repo "commit" "-q" "-m" "calendar 0.1.0"))

           (check "build-package-bundle rejects untagged HEAD by default"
                  (signals-p package-error-condition
                    (build-package-bundle :source-dir pkg-src :id "calendar" :version "0.1.0"
                                          :output-path (format nil "~A/fail.tar.zst" out-dir))))

           (%run "git" (list "-C" repo "tag" "-a" "pkg/calendar/v0.1.0" "-m" "Calendar v0.1.0"))

           ;; Dirty tree rejected even at tag
           (%write-text (format nil "~A/calendar.lisp" pkg-src)
                        "(defpackage #:pilot.cal (:use #:cl) (:export #:version #:self-check))
(in-package #:pilot.cal)
(defun version () \"dirty\")
(defun self-check () (list :ok t :version (version)))
")
           (check "build-package-bundle rejects dirty tree at tag"
                  (signals-p package-error-condition
                    (build-package-bundle :source-dir pkg-src :id "calendar" :version "0.1.0"
                                          :output-path (format nil "~A/dirty.tar.zst" out-dir))))
           (%run "git" (list "-C" repo "checkout" "--" "apps/calendar/calendar.lisp"))

           (let* ((b1-path (format nil "~A/calendar-0.1.0.tar.zst" out-dir))
                  (b1 (build-package-bundle :source-dir pkg-src :id "calendar" :version "0.1.0"
                                            :arch :any :description "Calendar baseline"
                                            :check-fn "pilot.cal:self-check"
                                            :output-path b1-path)))
             (check "build-package-bundle succeeds on clean annotated tag pkg/calendar/v0.1.0"
                    (and (string= (getf b1 :id) "calendar")
                         (string= (getf b1 :version) "0.1.0")
                         (eq (getf b1 :arch) :any)
                         (string= (getf b1 :channel) "pkg/calendar")
                         (string= (getf (getf b1 :git) :tag) "pkg/calendar/v0.1.0")
                         (null (getf (getf b1 :git) :dirty-p))
                         (probe-file b1-path)))

             ;; Commit and tag v0.1.1
             (%write-text (format nil "~A/calendar.lisp" pkg-src)
                          "(defpackage #:pilot.cal (:use #:cl) (:export #:version #:self-check #:week-number-p))
(in-package #:pilot.cal)
(defun version () \"0.1.1\")
(defun week-number-p () t)
(defun self-check () (list :ok t :version (version) :feature :iso-week))
")
             (%run "git" (list "-C" repo "add" "."))
             (%run "git" (list "-C" repo "commit" "-q" "-m" "calendar 0.1.1 iso week"))
             (%run "git" (list "-C" repo "tag" "-a" "pkg/calendar/v0.1.1" "-m" "Calendar v0.1.1"))

             (let* ((b2-path (format nil "~A/calendar-0.1.1.tar.zst" out-dir))
                    (b2 (build-package-bundle :source-dir pkg-src :id "calendar" :version "0.1.1"
                                              :arch :any :description "Calendar with ISO week"
                                              :check-fn "pilot.cal:self-check"
                                              :output-path b2-path)))
               (check "build-package-bundle builds v0.1.1 from annotated tag"
                      (and (string= (getf b2 :version) "0.1.1")
                           (string/= (getf b1 :sha256) (getf b2 :sha256))))

               ;; 4. Signed local-dir package registry round trip (Ed25519)
               (%run "ssh-keygen" (list "-q" "-t" "ed25519" "-N" "" "-C" "pkg@test" "-f" key-path))
               (let* ((pub (string-trim '(#\Space #\Tab #\Newline #\Return)
                                        (%read-text (format nil "~A.pub" key-path))))
                      (prov (make-local-dir-registry-provider :name "test-reg"
                                                              :root-dir reg-dir
                                                              :trusted-keys (list pub))))
                 (%write-text cfg-path
                              (format nil "(:version 1 :registries ((:name \"test-reg\" :kind :local-dir :url ~S :trusted-keys (~S) :priority 10 :enabled t)))~%"
                                      reg-dir pub))
                 (let ((p1 (publish-package-to-registry prov :bundle-path b1-path
                                                        :channel "pkg/calendar" :arch :any
                                                        :entry-id "calendar-0.1.0"
                                                        :description "Calendar baseline"
                                                        :git (list (getf b1 :git))
                                                        :signing-key key-path))
                       (p2 (publish-package-to-registry prov :bundle-path b2-path
                                                        :channel "pkg/calendar" :arch :any
                                                        :entry-id "calendar-0.1.1"
                                                        :description "Calendar ISO week"
                                                        :git (list (getf b2 :git))
                                                        :signing-key key-path)))
                   (check "publish-package-to-registry signs packages-index.sexp"
                          (and (getf p1 :signed-p) (getf p2 :signed-p))))

                 (multiple-value-bind (rows sig) (list-remote-packages prov)
                   (check "list-remote-packages verifies Ed25519 signature and lists both versions"
                          (and (getf sig :verified) (= (length rows) 2))))

                 ;; 5. Sealed per-account store lifecycle via pull-package + rollback + fork + verify
                 (let* ((uid (sb-posix:getuid))
                        (gid (sb-posix:getgid))
                        (r1 (pull-package nil prov "calendar" :version "0.1.0"
                                          :activate-p t :packages-root store-root
                                          :registries-config cfg-path)))
                   (check "pull-package verifies signature/receipt, seals v0.1.0 and activates"
                          (and (string= (getf r1 :id) "calendar")
                               (string= (getf r1 :active) "0.1.0")
                               (string= (getf r1 :known-good) "0.1.0")
                               (eq (getf (first (getf r1 :installed)) :origin) :registry)))

                   (let ((v1 (verify-installed-package (getf (first (getf r1 :installed)) :path))))
                     (check "verify-installed-package reports :ok on sealed v0.1.0"
                            (eq (getf v1 :integrity) :ok)))

                   ;; Pull & activate v0.1.1
                   (let ((r2 (pull-package nil prov "calendar" :activate-p t
                                           :packages-root store-root
                                           :registries-config cfg-path)))
                     (check "pull-package pulls latest v0.1.1 and tracks v0.1.0 as :previous"
                            (and (string= (getf r2 :active) "0.1.1")
                                 (string= (getf r2 :previous) "0.1.0")
                                 (= (length (getf r2 :installed)) 2))))

                   ;; Rollback -> 0.1.0, then rollback to :base
                   (let ((rb1 (pkg-store-rollback store-root uid "calendar")))
                     (check "pkg-store-rollback reverts active from 0.1.1 to 0.1.0"
                            (string= (getf rb1 :active) "0.1.0")))
                   (let ((rb2 (pkg-store-rollback store-root uid "calendar" :version :base)))
                     (check "pkg-store-rollback :base reverts active to :base"
                            (eq (getf rb2 :active) :base)))

                   ;; Activate 0.1.1 then mark-unhealthy -> reverts to known-good (0.1.0)
                   (pkg-store-activate store-root uid "calendar" "0.1.1")
                   (let ((unh (pkg-store-mark-unhealthy store-root uid "calendar" "0.1.1")))
                     (check "pkg-store-mark-unhealthy records unhealthy version and falls back to known-good"
                            (and (member "0.1.1" (getf unh :unhealthy) :test #'string=)
                                 (string= (getf unh :active) "0.1.0"))))

                   ;; Fork creates writable copy under worlds/<uid>/pkg-calendar-0.1.0
                   (let ((fk (pkg-store-fork store-root uid gid "calendar")))
                     (check "pkg-store-fork creates writable workspace clone"
                            (and (stringp (getf fk :path))
                                 (probe-file (format nil "~A/calendar.lisp" (getf fk :path))))))

                   ;; Remove refuses active version, succeeds on inactive 0.1.1
                   (check "pkg-store-remove refuses active version without :force-p"
                          (signals-p package-error-condition
                            (pkg-store-remove store-root uid "calendar" "0.1.0")))
                   (let ((rm (pkg-store-remove store-root uid "calendar" "0.1.1")))
                     (check "pkg-store-remove deletes inactive version cleanly"
                            (and (getf rm :removed-p) (= (getf rm :remaining) 1))))

                   ;; Tampered archive rejected during install
                   (let* ((bad-dir (format nil "~A/bad" tmp))
                          (bad-tar (format nil "~A/tampered.tar.zst" out-dir)))
                     (%run "tar" (list "--zstd" "-xf" b1-path "-C" (progn (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" bad-dir))) bad-dir)))
                     (%write-text (format nil "~A/calendar-0.1.0/calendar.lisp" bad-dir) "(evil)")
                     (%run "tar" (list "--zstd" "-cf" bad-tar "-C" bad-dir "calendar-0.1.0"))
                     (check "pkg-store-install rejects tampered file with SHA-256 mismatch"
                            (signals-p package-error-condition
                              (pkg-store-install store-root uid bad-tar))))

                   ;; 5b. Live hostd Unix-socket RPC round trip
                   (let* ((sock (format nil "~A/hostd-pkg.sock" tmp))
                          (hostd-root (format nil "~A/hostd-gens" tmp))
                          (sessions (make-linux-session-provider :generations-root hostd-root))
                          (srv (make-hostd-server :socket-path sock
                                                  :enforce-policy-p t
                                                  :owner-is-admin-p t))
                          (done nil))
                     (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" hostd-root)))
                     (register-host-provider srv sessions)
                     (start-hostd-server srv)
                     (let ((th (sb-thread:make-thread
                                (lambda ()
                                  (loop until done
                                        do (hostd-step srv)
                                           (sleep 0.01)))
                                :name "pkg-hostd-test")))
                       (unwind-protect
                            (let ((client (make-hostd-backend :socket-path sock)))
                              (let ((st0 (cl-lblm::%world-rpc client :pkg-status)))
                                (check "hostd :pkg-status RPC returns empty package list initially"
                                       (and (eql (getf st0 :format) 1) (null (getf st0 :packages)))))
                              (let ((inst (cl-lblm::%world-rpc client :pkg-install
                                                               (list :bundle-path b1-path :activate-p t))))
                                (check "hostd :pkg-install RPC seals and activates v0.1.0"
                                       (and (string= (getf inst :id) "calendar")
                                            (string= (getf inst :active) "0.1.0"))))
                              (let ((inst2 (cl-lblm::%world-rpc client :pkg-install
                                                                (list :bundle-path b2-path :activate-p t))))
                                (check "hostd :pkg-install RPC upgrades active to v0.1.1"
                                       (and (string= (getf inst2 :active) "0.1.1")
                                            (string= (getf inst2 :previous) "0.1.0"))))
                              (let ((rb (cl-lblm::%world-rpc client :pkg-rollback (list :id "calendar"))))
                                (check "hostd :pkg-rollback RPC reverts to v0.1.0"
                                       (string= (getf rb :active) "0.1.0"))))
                         (setf done t)
                         (ignore-errors (sb-thread:join-thread th))
                         (ignore-errors (stop-hostd-server srv)))))))))

           ;; 6. CLI argument parsers
           (let ((p-build (parse-build-cli-args '("pkg" "--source" "/tmp/x" "--id" "calendar" "--version" "0.1.0" "--output" "/tmp/c.tar.zst")))
                 (p-ctl (parse-ctl-args '("pkg" "pull" "calendar" "--activate" "--sexp"))))
             (check "parse-build-cli-args parses lilac-build pkg cleanly"
                    (and (eq (getf p-build :mode) :pkg)
                         (string= (getf p-build :id) "calendar")
                         (string= (getf p-build :version) "0.1.0")))
             (check "parse-ctl-args parses lilac-ctl pkg pull cleanly"
                    (and (eq (getf p-ctl :command) :pkg)
                         (eq (getf p-ctl :subcommand) :pull)
                         (string= (getf p-ctl :id) "calendar")
                         (getf p-ctl :activate)
                         (getf p-ctl :sexp)))))
      (%rm-rf tmp)))

  (format t "~&Tier 2 packages tests complete: ~D passed, ~D failed.~%" *pass* *fail*)
  (sb-ext:exit :code (if (zerop *fail*) 0 1)))

(run-pkg-tests)
