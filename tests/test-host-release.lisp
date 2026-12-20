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
(format t "~D host release checks passed~%" *host-test-count*)
