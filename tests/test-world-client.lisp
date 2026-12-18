;;;; CLI contract, protected provenance and signatures. No network or mounted
;;;; images are needed. Hostd process and lifecycle cases live in test-world-storage.
(in-package #:cl-lblm)

(defvar *world-client-checks* 0)
(defun world-client-check (name pass)
  (unless pass (error "FAIL: ~A" name))
  (incf *world-client-checks*)
  (format t "  [PASS] ~A~%" name))

(defmacro world-rejects (form)
  `(handler-case (progn ,form nil) (registry-error () t)))

(let ((parsed (parse-ctl-args '("world" "save" "--base" "gen-009" "--id" "my-child"
                               "--description" "format keys" "--sexp"))))
  (world-client-check "Save parses a base and a distinct child"
                      (and (eq :world (getf parsed :command)) (eq :save (getf parsed :subcommand))
                           (getf parsed :sexp) (equal "gen-009" (getf parsed :base))
                           (equal "my-child" (getf parsed :id)))))
(dolist (args '(("fork" "--id" "../a") ("save" "--id" "state.sexp") ("rollback" "a" "b")
                ("save" "--base" "--id" "a") ("fork" "--id" "a" "--id" "b")
                ("discard") ("confirm" "other") ("publish" "foo") ("pull" "--sha256" "a")
                ("trial") ("list" "--root" "/tmp/a")))
  (world-client-check (format nil "Reject malformed arguments ~S" args)
                      (eq :error (getf (parse-ctl-args (cons "world" args)) :command))))
(world-client-check "Next ID accounts for public and personal generations"
                    (equal "gen-101" (%next-world-id '(:ids ("gen-001" "my.id" "gen-100")))))
(world-client-check "A running desktop takes precedence over a pending trial"
                    (equal "old" (%world-base '(:running "old" :active "new"))))

(let* ((metadata (list :os-snapshot "os-001" :os-restore-id (%world-token)))
       (snapshot (make-instance 'os-snapshot :id "os-001" :subvol "@root"
                                :metadata (list :restore-id (%world-token)
                                                :restore-subvol "@snapshots/os-001"))))
  (world-client-check "Never pair a foreign OS with the same numeric ID"
                      (eq :different (%world-restore-point metadata (list snapshot))))
  (setf (getf metadata :os-restore-id) (getf (os-snapshot-metadata snapshot) :restore-id))
  (world-client-check "A matching epoch exposes the read-only restore source"
                      (equal '(:matched "@snapshots/os-001")
                             (multiple-value-list (%world-restore-point metadata (list snapshot)))))
  (world-client-check "Missing and legacy anchors are reported separately"
                      (and (eq :missing (%world-restore-point metadata nil))
                           (eq :untracked (%world-restore-point '(:os-snapshot "os-001") nil)))))

(let* ((sandbox (%reg-make-temp-dir "lilac-world-client"))
       (tree (format nil "~A/tree" sandbox))
       (file (format nil "~A/one" tree))
       (archive (format nil "~A/gen-002.tar.zst" sandbox))
       (key (format nil "~A/key" sandbox))
       (other (format nil "~A/other" sandbox))
       (registry (format nil "~A/store" sandbox))
       (*default-registries-config-path* (format nil "~A/registries.sexp" sandbox)))
  (unwind-protect
       (progn
         (sb-posix:mkdir tree #o755)
         (%reg-write-file-atomic file "A")
         (let* ((sha (make-string 64 :initial-element #\a))
                (absent (%world-transfer-info nil))
                (private (%world-transfer-info (list :metadata (list :bundle-sha256 sha :replica-id "r1"))))
                (alias (format nil "~A/link" sandbox)))
           (sb-posix:symlink file alias)
           (world-client-check "Only retained regular files qualify for transfer"
                               (and (%world-retained-p file) (not (%world-retained-p alias))
                                    (not (%world-retained-p archive))))
           (world-client-check "No implicit publication from a sealed private archive"
                               (and (getf private :replica-archive-p) (not (getf private :publish-archive-p))
                                    (not (getf absent :replica-archive-p))
                                    (not (getf absent :publish-archive-p)))))
         (let ((first (world-tree-sha256 tree)))
           (%write-data-file (format nil "~A/generation.sexp" tree) '(:metadata nil))
           (world-client-check "Host descriptor is excluded from its own digest"
                               (equal first (world-tree-sha256 tree)))
           (sb-posix:chmod file #o755)
           (world-client-check "Mode drift is visible" (not (equal first (world-tree-sha256 tree))))
           (%reg-write-file-atomic file "B")
           (world-client-check "Same-size file edits are visible" (not (equal first (world-tree-sha256 tree)))))
         (let ((mounts (format nil "~A/mountinfo" sandbox))
               (provider (make-btrfs-snapshot-provider :generations-dir sandbox)))
           (%write-data-file (format nil "~A/os-001/generation.sexp" sandbox)
                             '(:id "os-001" :subvol "@root"))
           (%write-data-file (format nil "~A/state.sexp" sandbox)
                             '(:active "os-002" :trial "os-002" :known-good "os-001"))
           (%reg-write-file-atomic mounts "45 4 0:1 /@root / rw - btrfs /dev/vda2 rw")
           (world-client-check "Epoch records mounted OS even while another is staged"
                               (equal "os-001" (%btrfs-running-id provider mounts)))
           (%reg-write-file-atomic mounts "45 4 0:1 / / rw - ext4 /dev/vda2 rw")
           (world-client-check "ext4 reports no Btrfs OS restore point"
                               (null (%btrfs-running-id provider mounts))))
         (%reg-write-file-atomic archive "a saved executable, Lisp source and assets")
         (world-client-check "No receipt means unsigned"
                             (eq :unsigned (getf (verify-world-bundle archive nil) :origin)))
         (dolist (dest (list key other))
           (%reg-run "ssh-keygen" (list "-q" "-t" "ed25519" "-N" "" "-f" dest) :stage :verify))
         (let* ((public (%reg-trim (%reg-read-text-file (concatenate 'string key ".pub") :verify)))
                (wrong (%reg-trim (%reg-read-text-file (concatenate 'string other ".pub") :verify)))
                (provider (make-local-dir-registry-provider :root-dir registry :name "test"
                                                           :trusted-keys (list wrong public)))
                (digest (make-string 64 :initial-element #\a))
                (manifest (list :id "gen-002" :slot :desktop :arch :x86_64 :parent "gen-001"
                                :parent-sha256 digest :os-snapshot "os-001" :os-restore-id (%world-token)
                                :sbcl-version "2.6.11"))
                (local (append (list :type :local :sha256 (compute-file-sha256 archive)) manifest))
                (git (%world-git manifest)))
           (labels ((config (pub)
                      (%write-data-file *default-registries-config-path*
                                        (list :version 1 :registries
                                              (list (list :name "test" :kind :local-dir :url registry
                                                          :enabled t :trusted-keys (list pub))))))
                    (publish (data)
                      (publish-generation-to-registry
                       provider :bundle-path archive :channel "local/lab" :slot :desktop
                       :arch :x86_64 :gen-id "gen-002" :git data :signing-key key)))
             (world-client-check "Local builds keep their own provenance"
                                 (eq :local (getf (world-manifest-metadata manifest
                                                      (verify-world-bundle archive local)) :origin)))
             (world-client-check "Duplicate fields cannot hide a second parent"
                                 (world-rejects (world-manifest-metadata
                                                 (append manifest '(:parent "other"))
                                                 (verify-world-bundle archive local))))
             (publish git)
             (let* ((plan (plan-generation-pull provider :channel "local/lab" :include-receipt t
                                                :host-abi '(:arch :x86_64)))
                    (proof (%write-world-receipt archive plan)))
               (world-client-check "Receipt records the signing key even when it was second"
                                   (equal public (getf proof :key)))
               (world-client-check "Unconfigured key is verified as personal"
                                   (eq :user-verified (getf (verify-world-bundle archive proof) :origin)))
               (config wrong)
               (world-client-check "A personal key cannot override a system registry"
                                   (world-rejects (verify-world-bundle archive proof)))
               (config public)
               (let* ((verified (verify-world-bundle archive proof))
                      (metadata (world-manifest-metadata manifest verified)))
                 (world-client-check "Authenticated index binds digest, parent, runtime and OS"
                                     (and (eq :verified (getf metadata :origin))
                                          (equal digest (getf metadata :parent-sha256))
                                          (equal (getf plan :sha256) (getf metadata :bundle-sha256))))
                 (dolist (key '(:id :parent :parent-sha256 :os-snapshot :os-restore-id :sbcl-version :arch))
                   (let ((changed (copy-list manifest)))
                     (setf (getf changed key) "different")
                     (world-client-check (format nil "Reject mismatched manifest ~S" key)
                                         (world-rejects (world-manifest-metadata changed verified))))))
               (let ((other-proof (copy-list proof)))
                 (setf (getf other-proof :channel) "other")
                 (world-client-check "Receipt binds channel"
                                     (world-rejects (verify-world-bundle archive other-proof))))
               (%reg-write-file-atomic (concatenate 'string archive ".index.sexp") "forged")
               (world-client-check "Receipt binds exact index bytes"
                                   (world-rejects (verify-world-bundle archive proof)))
               (%write-world-receipt archive plan)
               (%reg-write-file-atomic archive "changed")
               (world-client-check "Verify archive again after the download"
                                   (world-rejects (verify-world-bundle archive proof)))
               (world-client-check "Signed world ID cannot be reused for changed bytes"
                                   (world-rejects (publish git)))))))
    (%reg-remove-tree sandbox)))
(format t "World client: ~D checks passed.~%" *world-client-checks*)
