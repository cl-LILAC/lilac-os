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
