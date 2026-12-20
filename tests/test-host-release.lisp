;;;; Unit tests use synthetic roots. See the VM smoke test for actual activation.
(in-package #:cl-lblm)
(defvar *host-test-count* 0)
(defmacro check-host (label &body test)
  `(progn (assert (progn ,@test) () "Failed host release test ~A" ,label)
          (incf *host-test-count*) (format t "PASS ~A~%" ,label)))
(defmacro host-rejected (&body form)
  `(handler-case (progn ,@form nil) (error (e) (princ-to-string e))))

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
           (sb-posix:unlink services)
           (sb-posix:symlink override services)
           (check-host "Refuse symlinked targets" (host-rejected (%host-populate root tree after before)))
           (sb-posix:unlink services)
           (%reg-write-file-atomic services "original")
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
