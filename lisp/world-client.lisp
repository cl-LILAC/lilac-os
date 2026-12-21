(in-package #:cl-lblm)

;;; The operator CLI and desktop share one model. The builder runs as the
;;; requesting user. hostd owns the stable roots and the selection ledger.
(defun %world-rpc (backend operation &optional arguments)
  (let ((host (etypecase backend
                (hostd-backend backend)
                (lilac-system-backend (%sys-require-host backend operation)))))
    (%hostd-rpc host operation arguments)))

(defun %world-id (id)
  (%world-check-id id))

(defun %world-data-path (leaf)
  (let ((xdg (sb-ext:posix-getenv "XDG_DATA_HOME"))
        (home (sb-ext:posix-getenv "HOME")))
    (flet ((absolute-p (s) (and (plusp (length s)) (char= #\/ (char s 0)))))
      (format nil "~A/lilac/~A"
              (string-right-trim "/"
               (cond ((absolute-p xdg) xdg)
                     ((absolute-p home) (concatenate 'string home "/.local/share"))
                     (t (%generation-error "No absolute user data directory"))))
              leaf))))

(defun %world-pointer (id)
  (%world-data-path (format nil "worlds/~A" (%world-id id))))

(defun %world-link (id path)
  ;; A second fork resumes the same workspace. Never replace existing user
  ;; files or point a different generation at a previous working directory.
  (let ((link (%world-pointer id)))
    (ensure-directories-exist (sb-ext:parse-native-namestring link))
    (cond ((not (%exists-p link)) (sb-posix:symlink path link))
          ((not (and (sb-posix:s-islnk (sb-posix:stat-mode (sb-posix:lstat link)))
                     (equal (sb-posix:readlink link) path)))
           (%generation-error "Existing path ~A does not point to ~A" link path)))
    link))

(defun %world-live-state-path ()
  (let ((runtime (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
    (when (and (stringp runtime) (plusp (length runtime)) (char= #\/ (char runtime 0)))
      (format nil "~A/lilac/world-live.sexp" (string-right-trim "/" runtime)))))

(defun %world-read-live-state ()
  "Read optional live Workbench/REPL taint marker written by the active Generix session."
  (let ((path (%world-live-state-path)))
    (when (and path (%build-file-p path) (<= 1 (%build-file-size path) 16384))
      (let ((data (ignore-errors
                    (%reg-read-pure-data-string (%reg-read-text-file path :verify) :verify))))
        (when (and (listp data) (keywordp (first data)))
          (let ((defs (getf data :definitions))
                (journal (getf data :journal-p)))
            (when (or (and (integerp defs) (plusp defs)) journal)
              data)))))))

(defun %world-row-taint (status id running-p active-p unhealthy-p fork-p &optional live-state)
  "Classify a desktop world as :CLEAN, :OVERLAID (signed pkgs/forks), or :TAINTED (live/faults)."
  (let* ((applies-pkg-p (or running-p (and (null (getf status :running)) active-p)))
         (all-pkgs (when applies-pkg-p (getf status :active-packages)))
         (overlay-pkgs (loop for p in all-pkgs
                             when (and (stringp (getf p :version)) (plusp (length (getf p :version))))
                               collect p))
         (reasons nil))
    (dolist (p overlay-pkgs)
      (push (list :pkg (format nil "~A@~A" (getf p :id) (getf p :version))) reasons))
    (when fork-p
      (push (list :fork id) reasons))
    (when (and running-p live-state
               (or (null (getf live-state :generation))
                   (equal id (getf live-state :generation))))
      (push (list :live (or (getf live-state :definitions) 1)) reasons))
    (dolist (p all-pkgs)
      (dolist (ver (getf p :unhealthy))
        (push (list :pkg-unhealthy (format nil "~A@~A" (getf p :id) ver)) reasons)))
    (when unhealthy-p
      (push (list :unhealthy-world id) reasons))
    (setf reasons (nreverse reasons))
    (let ((taint-status
            (cond ((some (lambda (r)
                           (member (car r) '(:live :pkg-unhealthy :unhealthy-world :tree-modified)))
                         reasons)
                   :tainted)
                  (reasons :overlaid)
                  (t :clean))))
      (values taint-status reasons overlay-pkgs))))

(defun %world-enrich-status (status &optional (live-state (%world-read-live-state)))
  (let* ((target (or (getf status :running) (getf status :active)))
         (running-p (not (null (getf status :running))))
         (active-p (not (null (getf status :active))))
         (unhealthy-p (and target (not (null (member target (getf status :unhealthy) :test #'equal)))))
         (fork-p (and target (not (null (member target (getf status :fork-ids) :test #'equal))))))
    (multiple-value-bind (taint-status taint-reasons overlay-pkgs)
        (if target
            (%world-row-taint status target running-p active-p unhealthy-p fork-p live-state)
            (values :clean nil nil))
      (append status
              (list :live-state live-state
                    :overlay-packages overlay-pkgs
                    :taint-status taint-status
                    :taint-reasons taint-reasons)))))

(defun desktop-world-status (backend)
  "Return the current user's selection, probation state, overlays and running generation."
  (%world-enrich-status (%world-rpc backend :world-status)))

(defun %world-base (status &optional requested)
  (let ((env (sb-ext:posix-getenv "LILAC_DESKTOP_GENERATION")))
    (%world-id (or requested (getf status :running) (and (plusp (length env)) env)
                   (getf status :active)
                   (%generation-error "No desktop generation selected")))))

(defun %world-info (status id &optional (live-state (getf status :live-state)))
  (%world-id id)
  (let* ((personal (member id (getf status :user-ids) :test #'equal))
         (dir (if personal (getf status :user-generation-dir)
                  (format nil "~A/desktop" (getf status :generations-root))))
         (desc (and (member id (getf status :ids) :test #'equal)
                    (%read-descriptor dir id))))
    (unless desc (%generation-error "No accessible desktop generation ~A" id))
    (let* ((running-p (equal id (getf status :running)))
           (active-p (equal id (getf status :active)))
           (known-good-p (equal id (getf status :known-good)))
           (trial-p (equal id (getf status :trial)))
           (unhealthy-p (not (null (member id (getf status :unhealthy) :test #'equal))))
           (system-default-p (equal id (getf status :system-active)))
           (fork-p (not (null (member id (getf status :fork-ids) :test #'equal)))))
      (multiple-value-bind (taint-status taint-reasons overlay-pkgs)
          (%world-row-taint status id running-p active-p unhealthy-p fork-p live-state)
        (list :id id :slot :desktop :command (getf desc :command) :path (format nil "~A/~A" dir id)
              :scope (if personal :user :system)
              :description (getf desc :description) :created-at (getf desc :created-at)
              :metadata (getf desc :metadata)
              :running-p running-p
              :active-p active-p
              :known-good-p known-good-p
              :trial-p trial-p
              :unhealthy-p unhealthy-p
              :system-default-p system-default-p
              :fork-p fork-p
              :overlay-packages overlay-pkgs
              :taint-status taint-status
              :taint-reasons taint-reasons)))))

(defun list-desktop-worlds (backend)
  "List the public and private desktop generations selectable by this user."
  (let* ((live (%world-read-live-state))
         (status (%world-enrich-status (%world-rpc backend :world-status) live)))
    (loop for id in (sort (copy-list (getf status :ids)) #'string<)
          collect (%world-info status id live))))

(defun %world-archive-path (digest)
  (unless (%reg-hex64-p digest) (%generation-error "Missing bundle digest"))
  (%world-data-path (format nil "bundles/~A.tar.zst" digest)))

(defun %world-retained-p (path)
  (and path (ignore-errors (%replica-file-stamp path (sb-posix:getuid)) t)))

(defun %world-transfer-info (row)
  ;; Availability is a hint only. Recheck the digest and the installed
  ;; generation during the operation, not during each inventory refresh.
  (let* ((meta (getf row :metadata)) (digest (getf meta :bundle-sha256))
         (tracked (%reg-hex64-p digest))
         (local (and tracked (%world-archive-path digest)))
         (private (and tracked (%replica-user-archive (sb-ext:posix-getenv "HOME") digest)))
         (available (%world-retained-p local)))
    (list* :publish-archive-p available
           :replica-archive-p (and tracked
                                   (or (and (getf meta :replica-id) t)
                                       (if (equal local private) available (%world-retained-p private))))
           row)))

(defun desktop-world-inventory (backend)
  "Read desktops, forks, selection, storage and recovery for the calling account."
  (let* ((info (%world-rpc backend :epoch-inventory))
         (live (%world-read-live-state))
         (raw-status (getf info :status)))
    (unless raw-status (%generation-error "Missing Epoch inventory"))
    (let* ((status (%world-enrich-status raw-status live))
           (patched (copy-list info)))
      (setf (getf patched :status) status)
      (list* :desktops (loop for id in (getf status :ids)
                             collect (%world-transfer-info (%world-info status id live)))
             patched))))

(defun %world-restore-point (metadata snapshots)
  ;; Two hosts can each have an os-001. A matching name alone neither
  ;; identifies a recovery point nor authorizes a change to the boot target.
  (let* ((id (getf metadata :os-snapshot))
         (tag (getf metadata :os-restore-id))
         (match (and id (find id snapshots :key #'os-snapshot-id :test #'equal)))
         (meta (when match (os-snapshot-metadata match)))
         (subvol (getf meta :restore-subvol)))
    (cond ((null id) :none)
          ((null tag) :untracked)
          ((null match) :missing)
          ((not (equal tag (getf meta :restore-id))) :different)
          ((not (%valid-snapshot-subvol-p subvol)) :untracked)
          (t (values :matched subvol)))))

(defun desktop-world-epoch (backend &key id)
  "Describe the desktop, signed origin and matching local OS restore point.
Reporting a match never selects another root or changes the user's home."
  (let* ((status (desktop-world-status backend))
         (id (%world-base status id))
         (info (%world-info status id))
         (meta (getf info :metadata))
         (snapshots (when (getf meta :os-restore-id) (list-os-snapshots backend))))
    (multiple-value-bind (match source) (%world-restore-point meta snapshots)
      (multiple-value-bind (ok reasons)
          (check-generation-abi (getf meta :abi-requires) :entry-arch (getf meta :arch))
        (append (list :id id :os-restore-status match :os-restore-subvol source
                      :running-os (getf status :os-snapshot)
                      :abi-compatible-p ok :abi-reasons reasons)
                (loop for key in '(:origin :parent :parent-sha256 :bundle-sha256 :tree-sha256
                                   :sbcl-version :arch :abi-requires :registry :channel
                                   :os-snapshot :os-restore-id)
                      append (list key (getf meta key))))))))

(defun fork-desktop-world (backend &key id)
  "Fork or resume a private editable copy of ID, defaulting to the running generation."
  (let* ((base (%world-base (desktop-world-status backend) id))
         (reply (%world-rpc backend :world-fork (list :id base))))
    (%world-link base (getf reply :path))
    reply))

(defun change-desktop-world (backend operation &key id confirm)
  "Stage a personal trial, confirm, roll back, or explicitly set aside a working copy."
  (when id (%world-id id))
  (ecase operation
    (:trial (%world-rpc backend :world-trial (list :id (%world-id id))))
    (:confirm (%world-rpc backend :world-confirm))
    (:rollback (%world-rpc backend :world-rollback (when id (list :id id))))
    (:discard
     (unless confirm (%generation-error "Discard requires explicit confirmation"))
     (let* ((status (desktop-world-status backend))
            (id (%world-base status id))
            (link (%world-pointer id))
            (reply (%world-rpc backend :world-discard (list :id id :confirm t))))
       ;; A stable discovery symlink resumes working when the next fork is created.
       (when (and (getf reply :discarded) (%exists-p link)
                  (sb-posix:s-islnk (sb-posix:stat-mode (sb-posix:lstat link)))
                  (equal (sb-posix:readlink link) (format nil "~A/~A" (getf status :work-root) id)))
         (sb-posix:unlink link))
       reply))))

(defun verify-desktop-world (backend &key id)
  "Compare the sealed generation contents with the digest recorded at installation."
  (let* ((status (desktop-world-status backend))
         (info (%world-info status (%world-base status id)))
         (expected (getf (getf info :metadata) :tree-sha256))
         (actual (world-tree-sha256 (getf info :path))))
    (list :id (getf info :id) :integrity (cond ((null expected) :untracked)
                                              ((equal actual expected) :intact)
                                              (t :modified))
          :expected expected :actual actual)))

(defun %call-with-world-staging (function)
  (let ((dir (%world-data-path (format nil "bundles/.stage-~A" (%reg-next-nonce)))))
    (ensure-directories-exist (sb-ext:parse-native-namestring dir))
    (sb-posix:mkdir dir #o700)
    (unwind-protect (funcall function dir)
      (when (%exists-p dir) (%delete-tree dir)))))

(defun %install-personal-archive (backend id archive digest proof)
  ;; Keep exactly these bytes for a subsequent publish. Repacking an installed
  ;; tree would leak generation.sexp and invalidate its chain of digests.
  (let ((bundle (%world-archive-path digest)))
    (let ((result (%world-rpc backend :world-install
                              (list :id id :bundle-path archive :proof proof))))
      (unless (equal (getf result :id) id)
        (%generation-error "Unexpected world install response for ~A" id))
      (sb-posix:rename archive bundle)
      (list :id id :sha256 digest :bundle bundle :installed t))))

(defun %next-world-id (status)
  (format nil "gen-~3,'0D"
          (1+ (reduce #'max (getf status :ids) :initial-value 0
                      :key (lambda (id) (or (%parse-gen-number id) 0))))))

(defun save-desktop-world (backend &key base id description on-progress)
  "Build from a frozen copy. Install as a new selectable child without activating it."
  (when (zerop (sb-posix:geteuid))
    (%generation-error "Run Save World from your own login. It compiles personal Lisp code."))
  (let* ((status (desktop-world-status backend))
         (parent (%world-base status base))
         (id (%world-id (or id (%next-world-id status))))
         (meta (getf (%world-info status parent) :metadata))
         (digest (or (getf meta :bundle-sha256) (getf meta :tree-sha256)))
         (os (getf status :os-snapshot))
         (restore-id (getf status :os-restore-id)))
    (when (member id (getf status :ids) :test #'equal)
      (%generation-error "Generation ~A exists. Choose an unused child id." id))
    (%call-with-world-staging
     (lambda (dir)
       (let* ((archive (format nil "~A/~A.tar.zst" dir id))
              (snapshot (%world-rpc backend :world-freeze (list :id parent))))
         (unwind-protect
              (progn
                (unless digest (setf digest (getf snapshot :digest)))
                (unless (and (%reg-hex64-p digest) (equal parent (getf snapshot :id))
                             (equal digest (getf snapshot :digest)))
                  (%generation-error "The working copy no longer matches parent ~A" parent))
                (build-world-generation (getf snapshot :path) id archive
                                        :parent parent :parent-sha256 digest
                                        :os-snapshot os :os-restore-id restore-id
                                        :abi-requires (host-abi-requires)
                                        :description (or description (format nil "Saved from ~A" parent))
                                        :on-progress on-progress))
           (%world-rpc backend :world-thaw (list :id parent :token (getf snapshot :token))))
         (let ((sha (compute-file-sha256 archive)))
           (%install-personal-archive
            backend id archive sha
            (list :type :local :id id :sha256 sha :parent parent
                  :parent-sha256 digest :os-snapshot os :os-restore-id restore-id))))))))

(defun pull-desktop-world (backend provider &key id channel expected-sha256 on-progress)
  "Verify a signed desktop and install it privately, without changing any selection."
  (let* ((plan (plan-generation-pull provider :channel (or channel (default-registry-channel
                                                                    :desktop (detect-host-arch)))
                                     :gen-id id :include-receipt t :on-progress on-progress))
         (id (%world-id (getf plan :id))))
    (when (and expected-sha256 (not (equal expected-sha256 (getf plan :sha256))))
      (%reg-error :verify "Registry entry changed. Review the new digest before downloading."))
    (unless (eq (getf plan :slot) :desktop)
      (%reg-error :verify "Expected a desktop channel"))
    (%call-with-world-staging
     (lambda (dir)
       (let ((dest (format nil "~A/~A.tar.zst" dir id)))
         (fetch-verified-generation-bundle provider plan dest :on-progress on-progress)
         (%install-personal-archive backend id dest (getf plan :sha256)
                                    (%write-world-receipt dest plan)))))))

(defun %world-git (metadata)
  ;; The v1 index already signs open-ended per-repository provenance plists.
  ;; Keep the top-level schema readable by existing Herbarium clients.
  (let* ((rows (%build-git-revs-to-registry-git (getf metadata :git-revs)))
         (repo (find "generix" rows :key (lambda (r) (getf r :repo)) :test #'equal)))
    (when (getf metadata :parent)
      (unless repo (push (setf repo (list :repo "generix")) rows))
      (nconc repo (list :world (loop for key in '(:parent :parent-sha256 :os-snapshot :sbcl-version :os-restore-id)
                                     append (list key (getf metadata key))))))
    rows))

(defun publish-desktop-world (backend provider id channel &key signing-key on-progress (set-latest t))
  "Publish a saved, intact world to an explicit channel and verify its signed receipt."
  (unless (%reg-safe-token-p channel :allow-slash t)
    (%reg-error :publish "Select a destination channel explicitly"))
  (let* ((info (%world-info (desktop-world-status backend) id))
         (meta (getf info :metadata))
         (digest (getf meta :bundle-sha256))
         (archive (%world-archive-path digest)))
    (unless (or signing-key (typep provider 'herbarium-registry-provider))
      (%reg-error :publish "A signed channel requires Herbarium or --signing-key"))
    (unless (and (eq (getf (verify-desktop-world backend :id id) :integrity) :intact)
                 (verify-file-sha256 archive digest))
      (%reg-error :publish "Installed world or retained archive does not match the saved digest"))
    (let* ((result (publish-generation-to-registry
                    provider :bundle-path archive :channel channel :slot :desktop
                    :gen-id id :arch (getf meta :arch) :description (getf info :description)
                    :abi-requires (getf meta :abi-requires) :git (%world-git meta)
                    :signing-key signing-key :on-progress on-progress :set-latest set-latest))
           (receipt (plan-generation-pull provider :channel channel :gen-id id)))
      (unless (equal digest (getf receipt :sha256))
        (%reg-error :verify "Published digest differs from the local generation"))
      result)))

(defun %fetch-host (registry id sha)
  "Cache a signed hardware release as the caller. No authority to select or install."
  (unless (and (%reg-hex64-p sha) (%world-system-keys registry))
    (%reg-error :verify "Select a pinned release from a system registry"))
  (let* ((provider (resolve-registry-provider registry :config-path *default-registries-config-path*))
         (plan (plan-generation-pull provider :channel (default-registry-channel :host)
                                     :gen-id (%host-id id) :include-receipt t)))
    (unless (and (eq (getf plan :slot) :host) (equal sha (getf plan :sha256))
                 (<= 1 (getf plan :size-bytes) (* 256 1024 1024)))
      (%reg-error :verify "Invalid or changed host release"))
    (%call-with-world-staging
     (lambda (dir)
       (let ((dest (format nil "~A/host.tar.zst" dir))
             (cache (%world-data-path (format nil "bundles/host-~A.tar.zst" sha))))
         (fetch-verified-generation-bundle provider plan dest)
         (let ((proof (%write-world-receipt dest plan)))
           (dolist (suffix '(".index.sexp" ".index.sexp.sig" ""))
             (sb-posix:rename (concatenate 'string dest suffix) (concatenate 'string cache suffix)))
           (list :id id :bundle-path cache :proof proof)))))))

(defun %headless-host-cache-path (sha)
  (if (zerop (sb-posix:geteuid))
      (let ((dir "/var/lib/lilac/host-cache"))
        (ensure-directories-exist (format nil "~A/" dir))
        (format nil "~A/headless-host-~A.tar.zst" dir sha))
      (%world-data-path (format nil "bundles/headless-host-~A.tar.zst" sha))))

(defun %fetch-headless-host (registry &key id sha256 channel)
  "Pull and verify a signed standalone headless-host v2 archive from a system-trusted registry."
  (let* ((reg-name (or registry
                       (let ((providers (ignore-errors
                                          (load-registry-providers :path *default-registries-config-path*))))
                         (when providers (registry-name (first providers))))))
         (effective-channel (or channel (default-registry-channel :headless-host))))
    (unless (and reg-name (%world-system-keys reg-name))
      (%reg-error :verify "Headless host updates require a system-trusted registry in /etc/lilac/registries.sexp"))
    (when sha256
      (unless (%reg-hex64-p sha256)
        (%reg-error :verify "Invalid --sha256 digest ~S" sha256)))
    (let* ((provider (resolve-registry-provider reg-name :config-path *default-registries-config-path*))
           (plan (plan-generation-pull provider :channel effective-channel
                                       :gen-id (when id (%headless-host-id id))
                                       :require-signature t
                                       :include-receipt t))
           (resolved-id (%headless-host-id (getf plan :id)))
           (resolved-sha (getf plan :sha256)))
      (unless (and (eq (getf plan :slot) :headless-host)
                   (or (null sha256) (equal sha256 resolved-sha))
                   (<= 1 (getf plan :size-bytes) (* 256 1024 1024)))
        (%reg-error :verify "Invalid or mismatched headless-host release on ~A" effective-channel))
      (let* ((cache (%headless-host-cache-path resolved-sha))
             (staging-parent (subseq cache 0 (position #\/ cache :from-end t)))
             (dir (format nil "~A/.stage-~A" staging-parent (%reg-next-nonce))))
        (ensure-directories-exist (format nil "~A/" staging-parent))
        (sb-posix:mkdir dir #o700)
        (unwind-protect
             (let ((dest (format nil "~A/headless-host.tar.zst" dir)))
               (fetch-verified-generation-bundle provider plan dest)
               (let ((proof (%write-world-receipt dest plan)))
                 (dolist (suffix '(".index.sexp" ".index.sexp.sig" ""))
                   (sb-posix:rename (concatenate 'string dest suffix)
                                    (concatenate 'string cache suffix)))
                 (list :id resolved-id
                       :registry reg-name
                       :channel effective-channel
                       :sha256 resolved-sha
                       :size-bytes (getf plan :size-bytes)
                       :bundle-path cache
                       :proof proof)))
          (%reg-remove-tree dir))))))
