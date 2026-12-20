;;;; Version 1 hardware host releases. Only this table determines destinations
;;;; and permissions. No install scripts, service execution or package actions.
(in-package #:cl-lblm)

(defparameter *host-files-x86-64*
  '(("usr/local/bin/lilac-hostd" :binary)
    ("usr/local/bin/lilac-ctl" :binary)
    ("usr/local/bin/lilac-build" :binary)
    ("usr/local/bin/lilac-logd" :binary)
    ("usr/local/bin/lilac-install" :binary)
    ("usr/local/bin/lilac-splash" :binary)
    ("usr/local/libexec/lilac-auth" :binary)
    ("usr/local/libexec/lilac-approve" :binary)
    ("usr/local/bin/lilac-sync-kernel" :script)
    ("usr/local/bin/lilac-pre-upgrade-snapshot" :script)
    ("etc/pacman.d/hooks/05-lilac-pre-upgrade-snapshot.hook" :config)
    ("etc/pacman.d/hooks/90-lilac-kernel-sync.hook" :config)
    ("etc/lilac/services.lisp" :config)
    ("etc/lilac/policy.sexp" :config)))

(defparameter *host-files-aarch64*
  '(("usr/local/bin/lilac-hostd" :binary)
    ("usr/local/bin/lilac-ctl" :binary)
    ("usr/local/bin/lilac-build" :binary)
    ("usr/local/bin/lilac-logd" :binary)
    ("usr/local/bin/lilac-install" :binary)
    ("usr/local/bin/lilac-splash" :binary)
    ("usr/local/libexec/lilac-auth" :binary)
    ("usr/local/libexec/lilac-approve" :binary)
    ("etc/lilac/services.lisp" :config)
    ("etc/lilac/policy.sexp" :config)))

(defun %host-files-for-arch (&optional (arch (detect-host-arch)))
  (if (eq arch :aarch64) *host-files-aarch64* *host-files-x86-64*))

(defparameter *host-files* (%host-files-for-arch (detect-host-arch)))

(defun %host-leaf (file)
  (subseq file (1+ (position #\/ file :from-end t))))

;; The v1 archive and the stock directory both flatten paths. Reject any
;; collision at load time, before either a builder or a receiver copies files.
(dolist (table (list *host-files-x86-64* *host-files-aarch64*))
  (let ((leaves (cons "bundle-manifest.sexp" (mapcar (lambda (entry) (%host-leaf (first entry))) table))))
    (unless (= (length leaves) (length (remove-duplicates leaves :test #'equal)))
      (%generation-error "Duplicate or reserved basename in the v1 host layout"))))

(defun %host-mode (kind) (if (eq kind :config) #o644 #o755))

(defun %host-id (id)
  (unless (and (%slug-p id) (< 5 (length id) 49) (uiop:string-prefix-p "host-" id))
    (%generation-error "Expected host- followed by a short release identifier"))
  id)

(defun %host-stock (root)
  (format nil "~A/usr/local/share/lilac/stock" root))

(defun %host-manifest (id files &optional (arch (detect-host-arch)))
  (list :format 1 :profile :hardware :slot :host :arch arch
        :id (%host-id id) :files files))

(defun %host-read-manifest (directory)
  (let ((path (format nil "~A/bundle-manifest.sexp" directory)))
    (unless (and (%build-file-p path) (<= 1 (%build-file-size path) 65536))
      (%generation-error "Missing host baseline or manifest. Bootstrap this installation first."))
    (%reg-read-pure-data-string (%reg-read-text-file path :verify) :verify)))

(defun %host-write-stock (root manifest)
  ;; Only text files are retained for three-way review. Binaries need a digest.
  (let ((stock (%host-stock root)))
    (%world-safe-directory stock)
    (loop for (file kind) in (%host-files-for-arch (or (getf manifest :arch) (detect-host-arch)))
          unless (eq kind :binary)
          do (let ((to (format nil "~A/~A" stock (%host-leaf file))))
               (when (%exists-p to) (sb-posix:unlink to))
               (%build-copy-file (format nil "~A/~A" root file) to #o644)))
    (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" stock) manifest)))

(defun %host-file-digests (base &key flat (arch (detect-host-arch)))
  (loop for (file) in (%host-files-for-arch arch)
        for path = (format nil "~A/~A" base (if flat (%host-leaf file) file))
        collect (list file (compute-file-sha256 path))))

(defun %host-source-path (file kind &optional (arch (detect-host-arch)))
  (let ((leaf (%host-leaf file)))
    (ecase kind
      (:binary (format nil "build/~A" leaf))
      (:script (format nil "scripts/~A" leaf))
      (:config (if (and (eq arch :aarch64) (equal file "etc/lilac/services.lisp"))
                   "image/reform/etc/lilac/services.lisp"
                   (format nil "image/hardware/mkosi.extra/~A" file))))))

(defun %build-host (id output)
  (%host-id id)
  (let* ((arch (detect-host-arch))
         (table (%host-files-for-arch arch))
         (dir (%reg-make-temp-dir "lilac-host"))
         (tree (format nil "~A/~A" dir id)))
    (unwind-protect
         (progn
           (loop for (file kind) in table for leaf = (%host-leaf file)
                 for source = (%host-source-path file kind arch)
                 do (%build-copy-file source (format nil "~A/~A" tree leaf) (%host-mode kind)))
           (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" tree)
                                     (%host-manifest id (%host-file-digests tree :flat t :arch arch) arch))
           (%build-pack-tar-zst dir id output))
      (%reg-remove-tree dir))))

(defun %unpack-host (path tree id &optional (arch (detect-host-arch)))
  (sb-posix:mkdir tree #o700)
  (let* ((top (%world-extract-archive path tree))
         (table (%host-files-for-arch arch))
         (expected (cons "bundle-manifest.sexp"
                         (loop for (file) in table collect (%host-leaf file)))))
    (unless (and (equal top (%host-id id))
                 (null (set-exclusive-or expected (%directory-entries tree) :test #'equal))
                 (loop for leaf in expected
                       always (sb-posix:s-isreg (sb-posix:stat-mode
                                                (sb-posix:lstat (format nil "~A/~A" tree leaf))))))
      (%generation-error "Unexpected host payload layout or release ID"))
    (let ((manifest (%host-read-manifest tree)))
      (unless (equal manifest (%host-manifest id (%host-file-digests tree :flat t :arch arch) arch))
        (%generation-error "Wrong host profile, architecture, format or file digest"))
      manifest)))

;;; As with World ancestry, v1 registries sign the source record alongside
;;; the blob. Both the release card and hostd use this exact desktop pin.
(defun %host-recommendation (entry)
  (let* ((source (find "lilac-os" (getf entry :git) :key (lambda (r) (getf r :repo)) :test #'equal))
         (pair (getf source :desktop)))
    (when (and (%reg-unique-plist-p pair) (%slug-p (getf pair :id))
               (%reg-safe-token-p (getf pair :channel) :allow-slash t)
               (%reg-hex64-p (getf pair :sha256)))
      (list :id (getf pair :id) :channel (getf pair :channel) :sha256 (getf pair :sha256)))))

(defun %host-publish-source (provider opts arch channel)
  (let ((id (%host-id (getf opts :id))) (dir (%reg-make-temp-dir "host-check")))
    (unwind-protect
         (progn
           (unless (equal channel (default-registry-channel :host arch))
             (%generation-error "Publish on the matching hardware host channel"))
           (%unpack-host (getf opts :bundle-path) (format nil "~A/tree" dir) id arch))
      (%reg-remove-tree dir)))
  (let* ((ch (default-registry-channel :desktop arch))
         (plan (plan-generation-pull provider :channel ch :gen-id (getf opts :desktop-id)
                                     :allow-abi-mismatch t)))
    (unless (and (eq :desktop (getf plan :slot)) (eq arch (getf plan :arch))
                 (equal (getf opts :desktop-sha256) (getf plan :sha256)))
      (%reg-error :verify "Recommended desktop differs from the signed registry entry"))
    (list (list :repo "lilac-os" :desktop
                (list :id (getf plan :id) :channel ch :sha256 (getf plan :sha256))))))

(defun %attach-host-releases (rows index)
  ;; One signed index read. Keep unpaired desktop entries and older registries.
  (dolist (row rows rows)
    (when (eq :desktop (getf row :slot))
      (let* ((arch (getf row :arch)) (ch (default-registry-channel :host arch))
             (hosts (registry-index-find-channel index ch))
             (pin (list :id (getf row :id) :channel (getf row :channel) :sha256 (getf row :sha256))))
        (when (and (eq :host (getf hosts :slot)) (eq arch (getf hosts :arch)))
          (let ((matches
                  (loop for e in (getf hosts :entries)
                        when (and (ignore-errors (%host-id (getf e :id)))
                                  (equal pin (%host-recommendation e)))
                          collect (list :id (getf e :id) :channel ch :sha256 (getf e :sha256)
                                        :size-bytes (getf e :size-bytes) :created-at (getf e :created-at)
                                        :compatible (check-generation-abi e :entry-arch arch)))))
            (when matches
              (nconc row (list :hosts (stable-sort matches #'> :key (lambda (h) (getf h :created-at))))))))))))
