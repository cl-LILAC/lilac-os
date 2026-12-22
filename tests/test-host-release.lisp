;;;; Unit tests use synthetic roots. See the VM smoke test for actual activation.
(in-package #:cl-lblm)
(defvar *host-test-count* 0)
(defmacro check-host (label &body test)
  `(progn (assert (progn ,@test) () "Failed host release test ~A" ,label)
          (incf *host-test-count*) (format t "PASS ~A~%" ,label)))
(defmacro host-rejected (&body form)
  `(handler-case (progn ,@form nil) (error (e) (princ-to-string e))))

(let ((leaves (loop for (file) in *host-files* collect (%host-leaf file))))
  (check-host "The v1 flat payload and stock copies have 14 distinct leaves"
    (= 14 (length leaves) (length (remove-duplicates leaves :test #'equal))))
  (check-host "No managed file can replace the v1 manifest"
    (not (member "bundle-manifest.sexp" leaves :test #'equal))))

(let* ((srv (make-instance 'hostd-server))
       (peer '(:uid 1001 :user "owner"))
       (status '(:running "old" :active "new" :trial "new")))
  (flet ((message (&key (account peer) (selection status) (session "login") (token "token") os)
           (%host-update-for srv account selection os session token)))
    (setf (%host-notice srv) (make-host-notice :uid 1001 :user "owner" :reboot "os-new" :text "Reboot"))
    (check-host "Reboot prompts follow the approving account and pending OS"
      (and (equal "Reboot" (message :os '(:trial "os-new")))
           (null (message :account '(:uid 1002 :user "other") :os '(:trial "os-new")))
           (null (message :os '(:trial "os-other"))) (null (message))))
    (setf (%host-notice srv) (make-host-notice :uid 1001 :user "owner" :session "login"
                                              :desktop "new" :token "token" :text "Sign out"))
    (check-host "Only the approving account and login see the pending trial"
      (and (equal "Sign out" (message))
           (null (message :account '(:uid 1002 :user "other")))
           (null (message :account '(:uid 1001 :user "renamed")))
           (null (message :session "next-login")) (null (message :session nil))))
    (check-host "No prompt after cancellation, confirmation, switch or a new trial with the same ID"
      (and (null (message :selection '(:running "old" :active "old")))
           (null (message :selection '(:running "new" :active "new")))
           (null (message :selection (list* :active "other" status)))
           (null (message :selection (list* :running "new" status)))
           (null (message :token "replacement")) (null (message :token nil))))
    (setf (%host-notice srv) (make-host-notice :uid 1001 :user "owner" :session "login" :text "Skipped"))
    (check-host "Desktop failure details stay in the original login"
      (and (equal "Skipped" (message :selection nil))
           (null (message :account '(:uid 1002 :user "other")))
           (null (message :session "next-login"))))))

(let ((trial '(:id "os-host-test" :previous "os-001" :identity "unique"))
      (state '(:active "os-host-test" :trial "os-host-test" :trial-boot-attempts 1
               :max-trial-boots 1 :known-good "os-001")))
  (check-host "Only the approved running first boot can be promoted"
    (and (%host-trial-matches trial state "os-host-test" "unique")
         (not (%host-trial-matches trial state "os-host-test" "other"))
         (not (%host-trial-matches trial state "os-001" "unique"))
         (not (%host-trial-matches nil state "os-host-test" "unique"))
         (loop for field in '(:active :trial :trial-boot-attempts :max-trial-boots :known-good)
               always (not (%host-trial-matches trial (list* field nil state) "os-host-test" "unique"))))))
(check-host "No host installation through a user-signed, unsigned or desktop receipt"
  (let ((*default-registries-config-path* "/nonexistent/lilac.sexp"))
    (every (lambda (proof) (host-rejected (%host-receipt "/nonexistent" proof)))
           '(nil (:type :local) (:type :registry :slot :desktop)
             (:type :registry :slot :host :registry "personal" :channel "host/x86_64")))))
(check-host "Require an explicit publisher pin"
  (and (eq :error (getf (parse-build-cli-args '("publish" "a" "--push" "h" "--slot" "host" "--id" "host-a")) :mode))
       (eq :error (getf (parse-ctl-args '("world" "fetch-host" "host-a" "--registries-config" "/tmp/keys")) :command))))
(let* ((sha (make-string 64 :initial-element #\a))
       (desktop (list :slot :desktop :arch :x86_64 :id "a" :channel "desktop/x86_64" :sha256 sha))
       (entry (list :id "host-test" :git (list (list :repo "lilac-os" :desktop
                                                       (list :id "a" :channel "desktop/x86_64" :sha256 sha)))))
       (index (list :channels (list (list :slot :host :arch :x86_64 :name "host/x86_64" :entries (list entry))))))
  (check-host "Only the exact recommended desktop matches"
    (let ((other (copy-list desktop)))
      (setf (getf other :sha256) (make-string 64 :initial-element #\b))
      (%attach-host-releases (list desktop other) index)
      (and (equal "host-test" (getf (car (getf desktop :hosts)) :id)) (null (getf other :hosts))))))
(let* ((tmp (%reg-make-temp-dir "host-test"))
       (root (format nil "~A/root" tmp))
       (tree (format nil "~A/tree" tmp))
       (override (format nil "~A/etc/lilac/services.d/local.lisp" root))
       (services (format nil "~A/etc/lilac/services.lisp" root)))
  (unwind-protect
       (progn
         (loop for (file kind) in *host-files*
               do (loop for path in (list (format nil "~A/~A" root file)
                                          (format nil "~A/~A" tree (%host-leaf file)))
                        for content in '("original" "new")
                        do (ensure-directories-exist path)
                           (%reg-write-file-atomic path content :mode (%host-mode kind))))
         (ensure-directories-exist override)
         (%reg-write-file-atomic override "custom service")
         (let ((before (%host-manifest "host-original" (%host-file-digests root)))
               (after (%host-manifest "host-new" (%host-file-digests tree :flat t))))
           (%host-write-stock root before)
           (check-host "Baseline matches" (equal before (%host-check-stock root)))
           (%reg-write-file-atomic services "local change")
           (check-host "A local edit stops all writes with a diff"
             (and (search "+local change" (host-rejected (%host-populate root tree after before)))
                  (equal "original" (uiop:read-file-string (format nil "~A/usr/local/bin/lilac-ctl" root)))))
           (let ((ref (format nil "~A/services.lisp" (%host-stock root)))
                 (policy (format nil "~A/etc/lilac/policy.sexp" root)))
             (check-host "Fallback shows removals before additions and trims unchanged lines"
               (%reg-write-file-atomic services (format nil "equal~%new~%end~%"))
               (%reg-write-file-atomic policy (format nil "equal~%old~%end~%"))
               (equal (format nil "@@ line 2 @@~%-old~%+new~%") (%host-fallback-diff policy services)))
             (%reg-write-file-atomic services (format nil "original~%"))
             (check-host "Fallback identifies added and removed final newlines on the right side"
               (and (equal (format nil "@@ line 1 @@~%-original~%\\ No newline at end of file~%+original~%")
                           (%host-fallback-diff ref services))
                    (equal (format nil "@@ line 1 @@~%-original~%+original~%\\ No newline at end of file~%")
                           (%host-fallback-diff services ref))
                    (null (%host-fallback-diff services services))))
             (%reg-write-file-atomic services (make-string 8000 :initial-element #\x))
             (%reg-write-file-atomic policy "policy change")
             (check-host "All paths precede a bounded preview with room for each change"
               (let* ((error (host-rejected (%host-populate root tree after before)))
                      (first (search "/etc/lilac/services.lisp" error))
                      (second (search "/etc/lilac/policy.sexp" error))
                      (preview (search "-original" error)))
                 (and first second preview (< first second preview)
                      (search "..." error) (search "+policy change" error)
                      (< (length error) 3400) (equal before (%host-read-manifest (%host-stock root))))))
             (%reg-write-file-atomic policy "original")
             (sb-posix:unlink ref)
             (sb-posix:symlink override ref)
             (check-host "An unsafe text reference falls back to stock and local hashes"
               (let ((error (host-rejected (%host-check-stock root))))
                 (and (search (second (assoc "etc/lilac/services.lisp" (getf before :files) :test #'equal))
                              error)
                      (search (compute-file-sha256 services) error)
                      (not (search "custom service" error)))))
             (sb-posix:unlink ref)
             (%reg-write-file-atomic ref "original"))
           (sb-posix:unlink services)
           (sb-posix:symlink override services)
           (check-host "Refuse symlinked targets without diffing the referent"
             (let ((error (host-rejected (%host-populate root tree after before))))
               (and (search "file type" error) (not (search "custom service" error)))))
           (sb-posix:unlink services)
           (%reg-write-file-atomic services "original")
           (check-host "All 14 paths precede previews even when every managed file differs"
             (let* ((error (host-rejected (%host-check-stock root after)))
                    (header (subseq error 0 (search "Review against" error))))
               (and (search "Review against" error)
                    (loop for (file) in *host-files* always (search file header))
                    (search (second (first (getf after :files))) error)
                    (search (second (first (getf before :files))) error))))
           (%host-populate root tree after before)
           (check-host "New baseline recorded, local overrides preserved"
             (and (equal after (%host-check-stock root)) (equal "custom service" (uiop:read-file-string override))))))
    (%reg-remove-tree tmp)))
(let* ((tmp (%reg-make-temp-dir "host-receipt"))
       (key (format nil "~A/key" tmp)) (bundle (format nil "~A/payload" tmp))
       (channel (default-registry-channel :host))
       (*default-registries-config-path* (format nil "~A/config" tmp)))
  (unwind-protect
       (progn
         (%reg-run "ssh-keygen" (list "-q" "-t" "ed25519" "-N" "" "-f" key))
         (%reg-write-file-atomic bundle "test data")
         (let* ((pub (%reg-trim (%reg-read-text-file (concatenate 'string key ".pub") :test)))
                (provider (make-local-dir-registry-provider :root-dir tmp :name "fixture" :trusted-keys (list pub)))
                (pin (list :id "desktop-a" :channel (default-registry-channel :desktop)
                           :sha256 (make-string 64 :initial-element #\a))))
           (publish-generation-to-registry provider :bundle-path bundle :signing-key key
             :channel channel :slot :host :gen-id "host-demo"
             :git (list (list :repo "lilac-os" :desktop pin)))
           (let* ((plan (plan-generation-pull provider :channel channel :include-receipt t))
                  (proof (%write-world-receipt bundle plan)))
             (check-host "A genuine personal signature cannot authorize a host"
               (and (eq :user-verified (getf (verify-world-bundle bundle proof) :origin))
                    (host-rejected (%host-receipt bundle proof))))
             (%btrfs-write-sexp-atomic *default-registries-config-path*
               (list :version 1 :registries (list (list :name "fixture" :kind :local-dir
                                                        :url tmp :trusted-keys (list pub) :enabled t))))
             (check-host "System receipt binds the exact desktop pin"
               (equal pin (getf (%host-receipt bundle proof) :desktop)))
             (%reg-write-file-atomic bundle "other data")
             (check-host "Changed payload invalidates the approved receipt"
               (host-rejected (%host-receipt bundle proof))))))
    (%reg-remove-tree tmp)))

;;; ---------------------------------------------------------------------------
;;; Host v1 -> v2 bridge & format 2 tests
;;; ---------------------------------------------------------------------------

(check-host "CLI parses v1/v2 host and host-baseline flags and rejects partial glish"
  (let ((v1 (parse-build-cli-args '("host" "host-016" "/tmp/h.tar.zst")))
        (v2 (parse-build-cli-args '("host" "host-017" "/tmp/h2.tar.zst" "--format" "2"
                                    "--glish-bin" "/a/glish" "--glish-shim" "/a/libglish_spawn.so")))
        (b1 (parse-build-cli-args '("host-baseline" "/tmp/r")))
        (b2 (parse-build-cli-args '("host-baseline" "/tmp/r" "--format" "2"))))
    (and (eq :host (getf v1 :mode)) (eql 1 (getf v1 :format))
         (eq :host (getf v2 :mode)) (eql 2 (getf v2 :format))
         (equal "/a/glish" (getf v2 :glish-bin))
         (equal "/a/libglish_spawn.so" (getf v2 :glish-shim))
         (eq :host-baseline (getf b1 :mode)) (eql 1 (getf b1 :format))
         (eq :host-baseline (getf b2 :mode)) (eql 2 (getf b2 :format))
         (eq :error (getf (parse-build-cli-args '("host" "host-017" "/tmp/h.tar.zst" "--format" "2" "--glish-bin" "/a")) :mode))
         (eq :error (getf (parse-build-cli-args '("host" "host-017" "/tmp/h.tar.zst" "--glish-bin" "/a" "--glish-shim" "/b")) :mode))
         (eq :error (getf (parse-build-cli-args '("host" "host-017" "/tmp/h.tar.zst" "--format" "3")) :mode)))))

(check-host "Relative path validator rejects traversal, leading slash and reserved names"
  (and (%host-valid-relpath-p "usr/local/bin/glish")
       (%host-valid-relpath-p "etc/lilac/services.lisp")
       (not (%host-valid-relpath-p "/usr/local/bin/glish"))
       (not (%host-valid-relpath-p "usr/local/bin/"))
       (not (%host-valid-relpath-p "usr/../bin/glish"))
       (not (%host-valid-relpath-p "usr/./bin/glish"))
       (not (%host-valid-relpath-p "usr//bin/glish"))
       (not (%host-valid-relpath-p "bundle-manifest.sexp"))
       (not (%host-valid-relpath-p "files"))
       (not (%host-valid-relpath-p "files/usr/local/bin/glish"))))

(let* ((arch (detect-host-arch))
       (sha (make-string 64 :initial-element #\c))
       (core-files (loop for (f) in (%host-files-for-arch arch) collect (list f sha)))
       (v2-glish (append core-files (loop for (f) in *host-v2-glish-files* collect (list f sha))))
       (v2-partial (append core-files (list (list "usr/local/bin/glish" sha))))
       (v2-unauth (append core-files (list (list "etc/lilac/registries.sexp" sha)))))
  (check-host "v2 manifest validator accepts core and core+glish, rejects partial/unauthorized/reordered"
    (and (%host-validate-manifest (%host-manifest "host-v2core" core-files arch 2) :arch arch)
         (%host-validate-manifest (%host-manifest "host-v2glish" v2-glish arch 2) :arch arch)
         (host-rejected (%host-validate-manifest (%host-manifest "host-bad1" v2-partial arch 2) :arch arch))
         (host-rejected (%host-validate-manifest (%host-manifest "host-bad2" v2-unauth arch 2) :arch arch))
         (host-rejected (%host-validate-manifest (%host-manifest "host-bad3" (reverse core-files) arch 2) :arch arch))
         (host-rejected (%host-validate-manifest (%host-manifest "host-bad4" (cdr core-files) arch 2) :arch arch)))))

;; End-to-end v1 -> v2 migration, new-destination review guards, v2 stock diffs, retirement & unpacker
(let* ((tmp (%reg-make-temp-dir "host-v2-test"))
       (arch (detect-host-arch))
       (root (format nil "~A/root" tmp))
       (v2-payload-glish (format nil "~A/payload-v2-glish" tmp))
       (v2-payload-core (format nil "~A/payload-v2-core" tmp))
       (override (format nil "~A/etc/lilac/services.d/local.lisp" root))
       (glish-dst (format nil "~A/usr/local/bin/glish" root))
       (shim-dst (format nil "~A/usr/local/lib/libglish_spawn.so" root))
       (glish-table (append (%host-files-for-arch arch) *host-v2-glish-files*))
       (core-table (%host-files-for-arch arch)))
  (unwind-protect
       (progn
         ;; Populate initial v1 root
         (loop for (file kind) in core-table
               for p = (format nil "~A/~A" root file)
               do (ensure-directories-exist p)
                  (%reg-write-file-atomic p "v1-original" :mode (%host-mode kind)))
         (ensure-directories-exist override)
         (%reg-write-file-atomic override "custom service")
         (let ((v1-base (%host-manifest "host-v1base" (%host-file-digests root :arch arch :table core-table) arch 1)))
           (%host-write-stock root v1-base)
           ;; Populate v2 payload trees (with glish pair and without glish pair)
           (loop for (file kind) in glish-table
                 for p = (%host-payload-path v2-payload-glish file 2)
                 do (ensure-directories-exist p)
                    (%reg-write-file-atomic p "v2-with-glish" :mode (%host-mode kind)))
           (loop for (file kind) in core-table
                 for p = (%host-payload-path v2-payload-core file 2)
                 do (ensure-directories-exist p)
                    (%reg-write-file-atomic p "v2-core-only" :mode (%host-mode kind)))
           (let ((m-v2-glish (%host-manifest "host-v2a"
                                             (%host-file-digests (format nil "~A/files" v2-payload-glish)
                                                                 :arch arch :table glish-table)
                                             arch 2))
                 (m-v2-core (%host-manifest "host-v2b"
                                            (%host-file-digests (format nil "~A/files" v2-payload-core)
                                                                :arch arch :table core-table)
                                            arch 2)))
             ;; Pack & unpack v2 archive round trip
             (let* ((stage (format nil "~A/stage-pack" tmp))
                    (tree (format nil "~A/host-v2a" stage))
                    (tarball (format nil "~A/host-v2a.tar.zst" tmp))
                    (unpack-dir (format nil "~A/unpacked" tmp)))
               (loop for (file kind) in glish-table
                     for p = (%host-payload-path tree file 2)
                     do (ensure-directories-exist p)
                        (%reg-write-file-atomic p "v2-with-glish" :mode (%host-mode kind)))
               (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" tree) m-v2-glish)
               (%build-pack-tar-zst stage "host-v2a" tarball)
               (check-host "v2 archive unpacks and verifies exact relative paths and digests"
                 (equal m-v2-glish (%unpack-host tarball unpack-dir "host-v2a" arch)))
               ;; Reject v2 archive with extra file inside files/
               (let* ((bad-tar (format nil "~A/host-v2a-extra.tar.zst" tmp))
                      (extra (format nil "~A/files/usr/local/bin/extra" tree)))
                 (%reg-write-file-atomic extra "sneaky" :mode #o755)
                 (%build-pack-tar-zst stage "host-v2a" bad-tar)
                 (sb-posix:unlink extra)
                 (check-host "v2 unpacker rejects unexpected extra files under files/"
                   (host-rejected (%unpack-host bad-tar (format nil "~A/bad1" tmp) "host-v2a" arch))))
               ;; Reject v2 archive with symlink inside files/
               (let* ((bad-sym-tar (format nil "~A/host-v2a-sym.tar.zst" tmp))
                      (g-in (format nil "~A/files/usr/local/bin/glish" tree)))
                 (sb-posix:unlink g-in)
                 (sb-posix:symlink "lilac-ctl" g-in)
                 (%build-pack-tar-zst stage "host-v2a" bad-sym-tar)
                 (%reg-write-file-atomic g-in "v2-with-glish" :mode #o755)
                 (check-host "v2 unpacker rejects symlinks inside files/"
                   (host-rejected (%unpack-host bad-sym-tar (format nil "~A/bad2" tmp) "host-v2a" arch)))))

             ;; Guard: unmanaged local glish stops v1 -> v2 migration for review
             (%reg-write-file-atomic glish-dst "local-glish-build" :mode #o755)
             (check-host "v1->v2 stops for review on unmanaged local glish without writing"
               (let ((err (host-rejected (%host-populate root v2-payload-glish m-v2-glish v1-base))))
                 (and (search "/usr/local/bin/glish" err)
                      (search "Unmanaged local file" err)
                      (equal "v1-original" (uiop:read-file-string (format nil "~A/usr/local/bin/lilac-ctl" root)))
                      (equal v1-base (%host-read-manifest (%host-stock root))))))
             ;; Guard: both local glish and shim listed together
             (ensure-directories-exist shim-dst)
             (%reg-write-file-atomic shim-dst "local-shim-build" :mode #o755)
             (check-host "v1->v2 lists both unmanaged local glish pair paths"
               (let ((err (host-rejected (%host-populate root v2-payload-glish m-v2-glish v1-base))))
                 (and (search "/usr/local/bin/glish" err)
                      (search "/usr/local/lib/libglish_spawn.so" err))))
             ;; Guard: symlink at new destination stops migration
             (sb-posix:unlink glish-dst)
             (sb-posix:unlink shim-dst)
             (sb-posix:symlink override glish-dst)
             (check-host "v1->v2 rejects symlink at new destination"
               (let ((err (host-rejected (%host-populate root v2-payload-glish m-v2-glish v1-base))))
                 (and (search "/usr/local/bin/glish" err)
                      (search "file type" err))))
             (sb-posix:unlink glish-dst)

             ;; Clean v1 -> v2 migration succeeds
             (%host-populate root v2-payload-glish m-v2-glish v1-base)
             (check-host "v1->v2 migrates cleanly, writes relative stock, cleans flat stock, keeps overrides"
               (and (equal m-v2-glish (%host-check-stock root))
                    (equal "v2-with-glish" (uiop:read-file-string glish-dst))
                    (equal "v2-with-glish" (uiop:read-file-string shim-dst))
                    (%build-file-p (format nil "~A/files/etc/lilac/services.lisp" (%host-stock root)))
                    (not (%exists-p (format nil "~A/services.lisp" (%host-stock root))))
                    (equal "custom service" (uiop:read-file-string override))))

             ;; v2 text diff uses relative stock/files/<relpath>
             (let ((services (format nil "~A/etc/lilac/services.lisp" root)))
               (%reg-write-file-atomic services "v2-local-edit")
               (check-host "v2 stock check diffs against stock/files/<relpath>"
                 (let ((err (host-rejected (%host-check-stock root))))
                   (and (search "-v2-with-glish" err)
                        (search "+v2-local-edit" err))))
               (%reg-write-file-atomic services "v2-with-glish"))

             ;; Safe retirement: modified glish blocks retirement; unmodified glish retires cleanly
             (%reg-write-file-atomic glish-dst "edited-glish" :mode #o755)
             (check-host "v2 refuses to retire a locally edited managed file"
               (and (search "/usr/local/bin/glish"
                            (host-rejected (%host-populate root v2-payload-core m-v2-core m-v2-glish)))
                    (%exists-p glish-dst)))
             (%reg-write-file-atomic glish-dst "v2-with-glish" :mode #o755)
             (%host-populate root v2-payload-core m-v2-core m-v2-glish)
             (check-host "v2 retires unmodified managed files cleanly and re-verifies baseline"
               (and (equal m-v2-core (%host-check-stock root))
                    (not (%exists-p glish-dst))
                    (not (%exists-p shim-dst))
                    (equal "v2-core-only" (uiop:read-file-string (format nil "~A/usr/local/bin/lilac-ctl" root)))))

             ;; Format 2 :init group (cl-init + lilac-spawn) + :adopt trusted-previous + PID-1 no-retire guard
             (let* ((init-cli (parse-build-cli-args
                               (list "host" "host-019" "/tmp/h3.tar.zst" "--format" "2"
                                     "--cl-init-bin" "/a/cl-init" "--lilac-spawn-bin" "/a/lilac-spawn"
                                     "--adopt" (format nil "usr/local/bin/cl-init=~A" (make-string 64 :initial-element #\a)))))
                    (init-table (append core-table *host-v2-init-files*))
                    (v2-payload-init (format nil "~A/payload-v2-init" tmp))
                    (init-dst (format nil "~A/usr/local/bin/cl-init" root))
                    (spawn-dst (format nil "~A/usr/local/libexec/lilac-spawn" root)))
               (check-host "CLI parses --cl-init-bin, --lilac-spawn-bin and --adopt, rejects partial/format-1"
                 (and (eq :host (getf init-cli :mode))
                      (equal "/a/cl-init" (getf init-cli :cl-init-bin))
                      (equal "/a/lilac-spawn" (getf init-cli :lilac-spawn-bin))
                      (equal (list (list "usr/local/bin/cl-init" (list (make-string 64 :initial-element #\a))))
                             (getf init-cli :adopt))
                      (eq :error (getf (parse-build-cli-args '("host" "host-019" "/tmp/h3.tar.zst" "--format" "2" "--cl-init-bin" "/a/cl-init")) :mode))
                      (eq :error (getf (parse-build-cli-args '("host" "host-019" "/tmp/h3.tar.zst" "--cl-init-bin" "/a/cl-init" "--lilac-spawn-bin" "/a/lilac-spawn")) :mode))
                      (eq :error (getf (parse-build-cli-args '("host" "host-019" "/tmp/h3.tar.zst" "--format" "2" "--adopt" "bad")) :mode))))
               (loop for (file kind) in init-table
                     for p = (%host-payload-path v2-payload-init file 2)
                     do (ensure-directories-exist p)
                        (%reg-write-file-atomic p "v2-with-init" :mode (%host-mode kind)))
               ;; Simulate existing stock PID 1 binaries already on live root
               (ensure-directories-exist init-dst)
               (ensure-directories-exist spawn-dst)
               (%reg-write-file-atomic init-dst "stock-cl-init-old" :mode #o755)
               (%reg-write-file-atomic spawn-dst "stock-lilac-spawn-old" :mode #o755)
               (let* ((old-init-sha (compute-file-sha256 init-dst))
                      (old-spawn-sha (compute-file-sha256 spawn-dst))
                      (init-digests (%host-file-digests (format nil "~A/files" v2-payload-init)
                                                        :arch arch :table init-table))
                      (m-no-adopt (%host-manifest "host-v2init1" init-digests arch 2))
                      (m-bad-adopt (%host-manifest "host-v2init2" init-digests arch 2
                                                   (list (list "usr/local/bin/cl-init"
                                                               (list (make-string 64 :initial-element #\f)))
                                                         (list "usr/local/libexec/lilac-spawn"
                                                               (list old-spawn-sha)))))
                      (m-good-adopt (%host-manifest "host-v2init3" init-digests arch 2
                                                    (list (list "usr/local/bin/cl-init" (list old-init-sha))
                                                          (list "usr/local/libexec/lilac-spawn" (list old-spawn-sha)))))
                      (m-stock-expected (%host-manifest "host-v2init3" init-digests arch 2)))
                 (check-host "Existing PID 1 without :adopt stops migration for review"
                   (let ((err (host-rejected (%host-populate root v2-payload-init m-no-adopt m-v2-core))))
                     (and (search "/usr/local/bin/cl-init" err)
                          (search "/usr/local/libexec/lilac-spawn" err)
                          (equal "stock-cl-init-old" (uiop:read-file-string init-dst)))))
                 (check-host "Mismatched :adopt digest stops PID 1 migration for review"
                   (let ((err (host-rejected (%host-populate root v2-payload-init m-bad-adopt m-v2-core))))
                     (and (search "/usr/local/bin/cl-init" err)
                          (equal "stock-cl-init-old" (uiop:read-file-string init-dst)))))
                 (check-host "Invalid :adopt path not in :files is rejected by manifest validator"
                   (host-rejected (%host-validate-manifest
                                   (%host-manifest "host-v2bad" init-digests arch 2
                                                   (list (list "usr/local/bin/glish" (list old-init-sha))))
                                   :arch arch)))
                 ;; Pack & unpack v2 archive with :init + :adopt round trip
                 (let* ((istage (format nil "~A/stage-init-pack" tmp))
                        (itree (format nil "~A/host-v2init3" istage))
                        (itar (format nil "~A/host-v2init3.tar.zst" tmp)))
                   (loop for (file kind) in init-table
                         for p = (%host-payload-path itree file 2)
                         do (ensure-directories-exist p)
                            (%reg-write-file-atomic p "v2-with-init" :mode (%host-mode kind)))
                   (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" itree) m-good-adopt)
                   (%build-pack-tar-zst istage "host-v2init3" itar)
                   (check-host "v2 archive with :init + :adopt unpacks and validates cleanly"
                     (equal m-good-adopt (%unpack-host itar (format nil "~A/unpacked-init" tmp) "host-v2init3" arch))))
                 ;; Matching :adopt digests adopt existing PID 1 binaries cleanly and strip :adopt from stock baseline
                 (%host-populate root v2-payload-init m-good-adopt m-v2-core)
                 (check-host "Verified :adopt migrates PID 1 cleanly and records clean v2 stock baseline"
                   (and (equal m-stock-expected (%host-check-stock root))
                        (null (getf (%host-read-manifest (%host-stock root)) :adopt))
                        (equal "v2-with-init" (uiop:read-file-string init-dst))
                        (equal "v2-with-init" (uiop:read-file-string spawn-dst))))
                 ;; Hard safety guard: never retire PID 1 binaries once managed!
                 (check-host "Refuses to retire cl-init/lilac-spawn from a managed root"
                   (and (search "Refusing to retire PID 1"
                                (host-rejected (%host-populate root v2-payload-core m-v2-core m-stock-expected)))
                        (%exists-p init-dst)
                        (%exists-p spawn-dst))))))))
      (%reg-remove-tree tmp)))

;;; ---------------------------------------------------------------------------
;;; Version 2 standalone headless-host checks (Milestone 2)
;;; ---------------------------------------------------------------------------

(check-host "v2 headless layout has 17 distinct safe relative paths"
  (let ((paths (mapcar #'first *headless-host-files-x86-64*)))
    (and (= 17 (length paths) (length (remove-duplicates paths :test #'equal)))
         (every #'%host-safe-relpath-p paths)
         (not (member "bundle-manifest.sexp" paths :test #'equal)))))

(check-host "%host-safe-relpath-p rejects traversal, absolute paths, and wildcards"
  (and (%host-safe-relpath-p "usr/local/bin/cl-init")
       (not (%host-safe-relpath-p ""))
       (not (%host-safe-relpath-p "/etc/lilac/policy.sexp"))
       (not (%host-safe-relpath-p "../etc/passwd"))
       (not (%host-safe-relpath-p "etc/../passwd"))
       (not (%host-safe-relpath-p "etc/./policy.sexp"))
       (not (%host-safe-relpath-p "etc/lilac/*.lisp"))
       (not (%host-safe-relpath-p "etc//lilac/policy.sexp"))
       (not (%host-safe-relpath-p "etc/lilac/"))))

(check-host "%headless-host-id validates headless-host- prefix and slug bounds"
  (and (equal "headless-host-001" (%headless-host-id "headless-host-001"))
       (host-rejected (%headless-host-id "host-001"))
       (host-rejected (%headless-host-id "headless-host-"))
       (host-rejected (%headless-host-id "headless-host-../bad"))))

(check-host "CLI accepts standalone headless-host publish without --desktop-id and rejects pairing"
  (and (eq :publish (getf (parse-build-cli-args
                           '("publish" "a.tar.zst" "--push" "h" "--slot" "headless-host" "--id" "headless-host-001"))
                          :mode))
       (eq :error (getf (parse-build-cli-args
                         '("publish" "a.tar.zst" "--push" "h" "--slot" "headless-host" "--id" "headless-host-001"
                           "--desktop-id" "gen-001" "--desktop-sha256"
                           "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
                        :mode))
       (eq :headless-host (getf (parse-build-cli-args '("headless-host" "headless-host-001" "out.tar.zst")) :mode))
       (eq :headless-host-baseline (getf (parse-build-cli-args '("headless-host-baseline" "/tmp/r")) :mode))
       (eq :host (getf (parse-ctl-args '("host" "status")) :command))
       (eq :stage (getf (parse-ctl-args '("host" "stage" "--dry-run" "--id" "headless-host-001")) :subcommand))
       (eq :error (getf (parse-ctl-args '("host" "stage" "--registries-config" "/tmp/evil.sexp")) :command))))

(check-host "Headless IP check accepts LAN/Tailscale/global IPs and rejects loopback/link-local"
  (and (%headless-ip-usable-p "192.168.1.242/24")
       (%headless-ip-usable-p "100.64.0.5/32")
       (%headless-ip-usable-p "10.0.2.15/24")
       (%headless-ip-usable-p "2001:db8::42/64")
       (not (%headless-ip-usable-p "127.0.0.1/8"))
       (not (%headless-ip-usable-p "169.254.10.2/16"))
       (not (%headless-ip-usable-p "0.0.0.0"))
       (not (%headless-ip-usable-p "::1/128"))
       (not (%headless-ip-usable-p "fe80::1/64"))))

(check-host "Headless health gate requires all 6 core services + non-loopback IP"
  (flet ((mk-svc (name state pid)
           (make-instance 'os-service :name name :state state :pid pid))
         (mk-link (name state v4 &optional v6)
           (make-instance 'os-network-link :name name :operstate state
                          :ipv4-addresses v4 :ipv6-addresses v6)))
    (let* ((all-six (list (mk-svc :lilac-logd :running 101)
                          (mk-svc :udevd :running 102)
                          (mk-svc :dbus :running 103)
                          (mk-svc :iwd :running 104)
                          (mk-svc :lilac-hostd :running 105)
                          (mk-svc :sshd :running 106)))
           (missing-sshd (remove :sshd all-six :key #'os-service-name))
           (stopped-iwd (cons (mk-svc :iwd :stopped nil)
                              (remove :iwd all-six :key #'os-service-name)))
           (lo-only (list (mk-link "lo" :unknown '("127.0.0.1/8") '("::1/128"))
                          (mk-link "wlan0" :down '("192.168.1.242/24"))))
           (lan-up (list (mk-link "lo" :unknown '("127.0.0.1/8"))
                         (mk-link "wlan0" :up '("192.168.1.242/24") '("fe80::1/64"))))
           (srv (make-instance 'hostd-server)))
      (and (equal '(101 102 103 104 105 106) (%headless-host-core-pids all-six))
           (null (%headless-host-core-pids missing-sshd))
           (null (%headless-host-core-pids stopped-iwd))
           (null (%headless-non-loopback-ip lo-only))
           (equal "192.168.1.242/24" (%headless-non-loopback-ip lan-up))
           (equal '(:headless (101 102 103 104 105 106) "192.168.1.242/24")
                  (%headless-host-health-sample srv :services all-six :links lan-up))
           (null (%headless-host-health-sample srv :services all-six :links lo-only))
           (null (%headless-host-health-sample srv :services missing-sshd :links lan-up))))))

(let* ((tmp (%reg-make-temp-dir "headless-host-v2"))
       (root (format nil "~A/root" tmp))
       (stage (format nil "~A/stage" tmp))
       (tree (format nil "~A/headless-host-002" stage))
       (archive (format nil "~A/headless-host-002.tar.zst" tmp))
       (unpacked (format nil "~A/unpacked" tmp))
       (override (format nil "~A/etc/lilac/services.d/workload.lisp" root))
       (iwd-psk (format nil "~A/var/lib/iwd/wifi.psk" root))
       (services (format nil "~A/etc/lilac/services.lisp" root)))
  (unwind-protect
       (progn
         (loop for (file kind) in *headless-host-files-x86-64*
               do (loop for path in (list (format nil "~A/~A" root file)
                                          (format nil "~A/~A" tree file))
                        for content in '("v1-original" "v2-updated")
                        do (ensure-directories-exist (sb-ext:parse-native-namestring path))
                           (%reg-write-file-atomic path content :mode (%host-mode kind))))
         (ensure-directories-exist (sb-ext:parse-native-namestring override))
         (%reg-write-file-atomic override "podman workload")
         (ensure-directories-exist (sb-ext:parse-native-namestring iwd-psk))
         (%reg-write-file-atomic iwd-psk "wifi-secret" :mode #o600)
         (let ((before (%headless-host-manifest "headless-host-001" (%headless-host-file-digests root :arch :x86_64) :x86_64))
               (after (%headless-host-manifest "headless-host-002" (%headless-host-file-digests tree :arch :x86_64) :x86_64)))
           (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" tree) after)
           (%build-pack-tar-zst stage "headless-host-002" archive)
           (check-host "v2 archive unpacks and verifies exact relative layout and digests"
             (equal after (%unpack-headless-host archive unpacked "headless-host-002" :x86_64)))
           (%host-write-stock root before)
           (check-host "v2 baseline matches"
             (equal before (%host-check-stock-v2 root nil :x86_64)))
           (%reg-write-file-atomic services "edited-locally")
           (check-host "v2 local edit stops all writes with unified diff"
             (and (search "+edited-locally"
                          (host-rejected (%host-populate-v2 root unpacked after before :x86_64)))
                  (equal "v1-original" (uiop:read-file-string (format nil "~A/usr/local/bin/cl-init" root)))))
           (%reg-write-file-atomic services "v1-original")
           (%host-populate-v2 root unpacked after before :x86_64)
           (check-host "v2 populate updates all 17 managed files while preserving services.d and iwd"
             (and (equal after (%host-check-stock-v2 root nil :x86_64))
                  (equal "v2-updated" (uiop:read-file-string (format nil "~A/usr/local/bin/cl-init" root)))
                  (equal "podman workload" (uiop:read-file-string override))
                  (equal "wifi-secret" (uiop:read-file-string iwd-psk))))))
    (%reg-remove-tree tmp)))

(let* ((tmp (%reg-make-temp-dir "headless-receipt"))
       (key (format nil "~A/key" tmp))
       (bundle (format nil "~A/payload" tmp))
       (channel (default-registry-channel :headless-host))
       (*default-registries-config-path* (format nil "~A/config" tmp)))
  (unwind-protect
       (progn
         (%reg-run "ssh-keygen" (list "-q" "-t" "ed25519" "-N" "" "-f" key))
         (%reg-write-file-atomic bundle "headless v2 bytes")
         (let* ((pub (%reg-trim (%reg-read-text-file (concatenate 'string key ".pub") :test)))
                (provider (make-local-dir-registry-provider :root-dir tmp :name "fixture" :trusted-keys (list pub))))
           (publish-generation-to-registry provider :bundle-path bundle :signing-key key
             :channel channel :slot :headless-host :gen-id "headless-host-001"
             :abi-requires '(:glibc-min "2.35"))
           (let* ((plan (plan-generation-pull provider :channel channel :include-receipt t))
                  (proof (%write-world-receipt bundle plan)))
             (check-host "Personal signature cannot authorize headless-host receipt"
               (host-rejected (%headless-host-receipt bundle proof)))
             (%btrfs-write-sexp-atomic *default-registries-config-path*
               (list :version 1 :registries (list (list :name "fixture" :kind :local-dir
                                                        :url tmp :trusted-keys (list pub) :enabled t))))
             (check-host "System-trusted headless-host receipt verifies without :desktop or :wlroots"
               (let ((v (%headless-host-receipt bundle proof)))
                 (and (eq :verified (getf v :origin))
                      (eq :headless-host (getf v :slot))
                      (null (getf v :desktop)))))
             (%reg-write-file-atomic bundle "tampered")
             (check-host "Tampered headless-host payload invalidates receipt"
               (host-rejected (%headless-host-receipt bundle proof))))))
    (%reg-remove-tree tmp)))

(format t "~D host release checks passed~%" *host-test-count*)
