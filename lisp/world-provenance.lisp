(in-package #:cl-lblm)

;;; A registry receipt authenticates the downloaded bytes. A separate digest
;;; records the normalized installed tree (the descriptor is outside its scope).
;;; Only hostd, operating on a private copy, assigns an origin to an install.

(defun world-tree-sha256 (directory)
  "Hash file names, modes, symlinks and contents of an installed generation.
Ignore numeric ownership, timestamps and the host-generated generation.sexp."
  (let* ((env '("LC_ALL=C" "PATH=/usr/bin:/bin"))
         (tar (%build-find-program "tar"))
         (sha (%build-find-program "sha256sum")))
    (unless (and tar sha) (%reg-error :verify "tar and sha256sum are required"))
    (let ((producer nil) (consumer nil))
      (unwind-protect
           (progn
             (setf producer
                   (sb-ext:run-program
                    tar (list "--format=gnu" "--sort=name" "--mtime=@0"
                              "--numeric-owner" "--owner=0" "--group=0"
                              "--exclude=./generation.sexp" "-cf" "-" "-C" directory ".")
                    :environment env :input nil :output :stream :error *error-output* :wait nil)
                   consumer
                   (sb-ext:run-program sha nil :environment env
                                       :input (sb-ext:process-output producer)
                                       :output :stream :error *error-output* :wait nil))
             (close (sb-ext:process-output producer))
             (let* ((line (read-line (sb-ext:process-output consumer) nil ""))
                    (sum (subseq line 0 (position #\Space line))))
               (sb-ext:process-wait consumer)
               (sb-ext:process-wait producer)
               (unless (and (eql 0 (sb-ext:process-exit-code producer))
                            (eql 0 (sb-ext:process-exit-code consumer))
                            (%reg-hex64-p sum))
                 (%reg-error :verify "Cannot hash generation tree ~A" directory))
               sum))
        (when consumer (sb-ext:process-close consumer))
        (when producer (sb-ext:process-close producer))))))

(defun %write-world-receipt (bundle plan)
  "Attach the exact signed index used to plan the download. Never refetch it."
  (let ((receipt (getf plan :receipt)))
    (when (getf plan :signature)
      (unless receipt (%reg-error :verify "Signed pull plan has no registry receipt"))
      (%reg-write-file-atomic (concatenate 'string bundle ".index.sexp")
                              (getf receipt :index) :mode #o600)
      (%reg-write-file-atomic (concatenate 'string bundle ".index.sexp.sig")
                              (getf receipt :signature) :mode #o600)
      (list :type :registry :registry (getf plan :registry) :id (getf plan :id)
            :slot (getf plan :slot) :channel (getf plan :channel)
            :sha256 (getf plan :sha256) :key (getf receipt :key)))))

(defun %world-system-keys (registry)
  ;; Never let a client-supplied config file, URL or public key override
  ;; /etc/lilac. Personal registries are verified but labeled separately.
  (when (%build-file-p *default-registries-config-path*)
    (let ((spec (find registry (getf (read-registries-config *default-registries-config-path*)
                                     :registries)
                      :key (lambda (s) (getf s :name)) :test #'equal)))
      (when (getf spec :enabled) (getf spec :trusted-keys)))))

(defun %verify-world-receipt (path proof sha)
  (let* ((name (getf proof :registry))
         (channel (getf proof :channel))
         (id (getf proof :id))
         (idx (concatenate 'string path ".index.sexp"))
         (sig (concatenate 'string idx ".sig"))
         (key (getf proof :key))
         (system-keys (%world-system-keys name)))
    (unless (and (%reg-safe-token-p name) (%reg-safe-token-p channel :allow-slash t)
                 (%slug-p id) (%reg-valid-slot-p (getf proof :slot))
                 (%reg-valid-ssh-pubkey-p key)
                 (<= 1 (or (%build-file-size idx) 0) (* 8 1024 1024))
                 (<= 1 (or (%build-file-size sig) 0) 8192))
      (%reg-error :verify "Missing or malformed signed registry receipt"))
    (verify-registry-index-signature idx sig (or system-keys (list key)))
    (let* ((index (read-registry-index-string (%reg-read-text-file idx :verify)))
           (ch (registry-index-find-channel index channel))
           (entry (and ch (registry-index-find-entry ch id))))
      (unless (and entry
                   (eq (getf ch :slot) (getf proof :slot))
                   (equal sha (getf entry :sha256))
                   (eql (%build-file-size path) (getf entry :size-bytes)))
        (%reg-error :verify "Signed channel, slot, id or blob does not match the staged archive"))
      (list :origin (if system-keys :verified :user-verified)
            :registry name :channel channel :id id :slot (getf ch :slot)
            :arch (getf ch :arch) :abi-requires (getf entry :abi-requires)
            :desktop (when (eq (getf ch :slot) :host) (%host-recommendation entry))
            :world (%reg-entry-world entry)))))

(defun verify-world-bundle (path proof)
  "Validate an optional delivery receipt against the privately staged bytes."
  (let ((sha (compute-file-sha256 path)))
    (when proof
      (unless (and (%reg-unique-plist-p proof) (equal sha (getf proof :sha256)))
        (%reg-error :verify "Bundle digest changed before installation")))
    (list* :bundle-sha256 sha
           (cond
             ((null proof) '(:origin :unsigned))
             ((eq (getf proof :type) :registry) (%verify-world-receipt path proof sha))
             ((eq (getf proof :type) :local)
              (unless (and (%slug-p (getf proof :parent)) (%slug-p (getf proof :id))
                           (not (equal (getf proof :parent) (getf proof :id)))
                           (%reg-hex64-p (getf proof :parent-sha256)))
                (%reg-error :verify "A local Save World requires a parent and child id"))
              (list :origin :local :id (getf proof :id) :slot :desktop
                    :parent (getf proof :parent)
                    :parent-sha256 (getf proof :parent-sha256)
                    :os-snapshot (getf proof :os-snapshot)
                    :os-restore-id (getf proof :os-restore-id)))
             (t (%reg-error :verify "Unknown generation delivery receipt"))))))

(defun world-manifest-metadata (manifest verified-proof)
  "Check ancestry and combine the generation manifest with its verified origin."
  (let* ((origin (getf verified-proof :origin :unsigned))
         (parent (getf manifest :parent))
         (digest (getf manifest :parent-sha256))
         (os (getf manifest :os-snapshot))
         (restore-id (getf manifest :os-restore-id))
         (sbcl (getf manifest :sbcl-version))
         (abi (or (getf verified-proof :abi-requires) (getf manifest :abi-requires))))
    (unless (and (%reg-unique-plist-p manifest)
                 (or (and (null parent) (null digest))
                     (and (%slug-p parent) (not (equal parent (getf manifest :id)))
                          (%reg-hex64-p digest)))
                 (or (null os) (%valid-snapshot-id-p os))
                 (or (null restore-id) (and os (%reg-restore-id-p restore-id)))
                 (or (null sbcl) (and (stringp sbcl) (< 0 (length sbcl) 128))))
      (%reg-error :verify "Invalid generation ancestry or runtime information"))
    (when abi (%reg-validate-abi-requires abi))
    (when (getf manifest :abi-requires)
      (%reg-validate-abi-requires (getf manifest :abi-requires))
      (dolist (key '(:arch :glibc-min :wlroots))
        (let ((required (getf (getf manifest :abi-requires) key)))
          (when (and required (not (equal required (getf abi key))))
            (%reg-error :verify "Signed ABI and build manifest disagree on ~A" key)))))
    (when (and (getf abi :arch) (not (eq (getf manifest :arch) (getf abi :arch))))
      (%reg-error :verify "Manifest architecture and ABI disagree"))
    (dolist (field '(:id :slot :arch))
      (when (and (getf verified-proof field)
                 (not (equal (getf manifest field) (getf verified-proof field))))
        (%reg-error :verify "Manifest ~S does not match verified delivery" field)))
    (let ((lineage (if (eq origin :local) verified-proof (getf verified-proof :world))))
      (when lineage
        (dolist (key (if (eq origin :local) '(:parent :parent-sha256 :os-restore-id :os-snapshot)
                         '(:parent :parent-sha256 :os-restore-id :os-snapshot :sbcl-version)))
          (unless (equal (getf lineage key) (getf manifest key))
            (%reg-error :verify "World ~S disagrees with delivery metadata" key)))))
    (append (when (eq origin :replica)
              (list :peer (getf verified-proof :peer) :replica-id (getf verified-proof :replica-id)))
            (list :origin origin :bundle-sha256 (getf verified-proof :bundle-sha256)
          :parent parent :parent-sha256 digest :os-snapshot os :os-restore-id restore-id
          :sbcl-version sbcl :abi-requires abi
          :registry (getf verified-proof :registry) :channel (getf verified-proof :channel)))))
