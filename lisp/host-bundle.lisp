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

(defun %host-safe-relpath-p (path)
  "Return T iff PATH is a strict, safe relative path (no leading /, .., ., wildcards, or control chars)."
  (and (stringp path)
       (<= 1 (length path) 256)
       (char/= (char path 0) #\/)
       (char/= (char path (1- (length path))) #\/)
       (not (search "//" path))
       (every (lambda (ch)
                (let ((code (char-code ch)))
                  (and (<= 33 code 126)
                       (not (find ch "*?[\\")))))
              path)
       (let ((parts (%split-char path #\/)))
         (and (plusp (length parts))
              (every (lambda (seg)
                       (and (plusp (length seg))
                            (string/= seg ".")
                            (string/= seg "..")))
                     parts)))))

;;; ---------------------------------------------------------------------------
;;; Version 2 standalone headless host releases (relative paths preserved)
;;; ---------------------------------------------------------------------------

(defparameter *headless-host-files-x86-64*
  '(("usr/local/bin/cl-init" :binary)
    ("usr/local/libexec/lilac-spawn" :binary)
    ("usr/local/bin/lilac-hostd" :binary)
    ("usr/local/bin/lilac-ctl" :binary)
    ("usr/local/bin/lilac-logd" :binary)
    ("usr/local/bin/lilac-build" :binary)
    ("usr/local/bin/lilac-install" :binary)
    ("usr/local/libexec/lilac-auth" :binary)
    ("usr/local/bin/glish" :binary)
    ("usr/local/lib/libglish_spawn.so" :binary)
    ("usr/local/bin/lilac-sync-kernel" :script)
    ("usr/local/bin/lilac-pre-upgrade-snapshot" :script)
    ("usr/local/bin/lilac-user-runtime-prep" :script)
    ("etc/pacman.d/hooks/05-lilac-pre-upgrade-snapshot.hook" :config)
    ("etc/pacman.d/hooks/90-lilac-kernel-sync.hook" :config)
    ("etc/lilac/services.lisp" :config)
    ("etc/lilac/policy.sexp" :config)))

(defun %headless-host-files-for-arch (&optional (arch (detect-host-arch)))
  (ecase arch
    (:x86_64 *headless-host-files-x86-64*)))

(dolist (table (list *headless-host-files-x86-64*))
  (let ((paths (cons "bundle-manifest.sexp" (mapcar #'first table))))
    (unless (and (every #'%host-safe-relpath-p paths)
                 (= (length paths) (length (remove-duplicates paths :test #'equal))))
      (%generation-error "Invalid or duplicate relative path in the v2 headless host layout"))))

(defun %headless-host-id (id)
  (unless (and (%slug-p id) (< 14 (length id) 49) (uiop:string-prefix-p "headless-host-" id))
    (%generation-error "Expected headless-host- followed by a short release identifier"))
  id)

(defun %host-id (id)
  (unless (and (%slug-p id) (< 5 (length id) 49) (uiop:string-prefix-p "host-" id))
    (%generation-error "Expected host- followed by a short release identifier"))
  id)

(defun %host-stock (root)
  (format nil "~A/usr/local/share/lilac/stock" root))

(defun %host-manifest (id files &optional (arch (detect-host-arch)))
  (list :format 1 :profile :hardware :slot :host :arch arch
        :id (%host-id id) :files files))

(defun %headless-host-manifest (id files &optional (arch (detect-host-arch)))
  (list :format 2 :profile :headless :slot :headless-host :arch arch
        :id (%headless-host-id id) :files files))

(defun %host-read-manifest (directory)
  (let ((path (format nil "~A/bundle-manifest.sexp" directory)))
    (unless (and (%build-file-p path) (<= 1 (%build-file-size path) 65536))
      (%generation-error "Missing host baseline or manifest. Bootstrap this installation first."))
    (%reg-read-pure-data-string (%reg-read-text-file path :verify) :verify)))

(defun %host-write-stock (root manifest)
  ;; Only text files are retained for three-way review. Binaries need a digest.
  (let* ((stock (%host-stock root))
         (fmt (getf manifest :format))
         (arch (or (getf manifest :arch) (detect-host-arch)))
         (v2-p (eql fmt 2))
         (table (if v2-p (%headless-host-files-for-arch arch) (%host-files-for-arch arch))))
    (%world-safe-directory stock)
    (loop for (file kind) in table
          unless (eq kind :binary)
          do (let ((to (format nil "~A/~A" stock (if v2-p file (%host-leaf file)))))
               (when v2-p
                 (ensure-directories-exist (sb-ext:parse-native-namestring to)))
               (when (%exists-p to) (sb-posix:unlink to))
               (%build-copy-file (format nil "~A/~A" root file) to #o644)))
    (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" stock) manifest)))

(defun %host-file-digests (base &key flat (arch (detect-host-arch)))
  (loop for (file) in (%host-files-for-arch arch)
        for path = (format nil "~A/~A" base (if flat (%host-leaf file) file))
        collect (list file (compute-file-sha256 path))))

(defun %headless-host-file-digests (base &key (arch (detect-host-arch)))
  (loop for (file) in (%headless-host-files-for-arch arch)
        for path = (format nil "~A/~A" base file)
        collect (list file (compute-file-sha256 path))))

(defun %host-source-path (file kind &optional (arch (detect-host-arch)))
  (let ((leaf (%host-leaf file)))
    (ecase kind
      (:binary (format nil "build/~A" leaf))
      (:script (format nil "scripts/~A" leaf))
      (:config (if (and (eq arch :aarch64) (equal file "etc/lilac/services.lisp"))
                   "image/reform/etc/lilac/services.lisp"
                   (format nil "image/hardware/mkosi.extra/~A" file))))))

(defun %headless-host-source-path (file kind &optional (arch (detect-host-arch)))
  (declare (ignore arch))
  (let* ((leaf (%host-leaf file))
         (init-dir (string-right-trim "/" (or (sb-ext:posix-getenv "LILAC_INIT_DIR") "../lilac-init")))
         (glish-dir (string-right-trim "/" (or (sb-ext:posix-getenv "GLISH_DIR") "../glish"))))
    (cond
      ((member file '("usr/local/bin/cl-init" "usr/local/libexec/lilac-spawn") :test #'equal)
       (format nil "~A/build/~A" init-dir leaf))
      ((member file '("usr/local/bin/glish" "usr/local/lib/libglish_spawn.so") :test #'equal)
       (format nil "~A/build/~A" glish-dir leaf))
      ((equal file "usr/local/bin/lilac-user-runtime-prep")
       (format nil "image/headless/mkosi.extra/~A" file))
      (t
       (ecase kind
         (:binary (format nil "build/~A" leaf))
         (:script (format nil "scripts/~A" leaf))
         (:config (format nil "image/headless/mkosi.extra/~A" file)))))))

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

(defun %build-headless-host (id output &key (arch (detect-host-arch)))
  (%headless-host-id id)
  (let* ((table (%headless-host-files-for-arch arch))
         (dir (%reg-make-temp-dir "lilac-headless-host"))
         (tree (format nil "~A/~A" dir id)))
    (unwind-protect
         (progn
           (loop for (file kind) in table
                 for source = (%headless-host-source-path file kind arch)
                 for dest = (format nil "~A/~A" tree file)
                 do (ensure-directories-exist (sb-ext:parse-native-namestring dest))
                    (%build-copy-file source dest (%host-mode kind)))
           (%btrfs-write-sexp-atomic
            (format nil "~A/bundle-manifest.sexp" tree)
            (%headless-host-manifest id (%headless-host-file-digests tree :arch arch) arch))
           (%build-pack-tar-zst dir id output))
      (%reg-remove-tree dir))))

(defun %walk-regular-relpaths (root)
  "Recursively walk ROOT with lstat, rejecting symlinks/special files and returning sorted relative paths."
  (let ((found nil))
    (labels ((walk (dir prefix)
               (dolist (name (sort (copy-list (%directory-entries dir)) #'string<))
                 (let* ((full (format nil "~A/~A" dir name))
                        (rel (if prefix (format nil "~A/~A" prefix name) name))
                        (st (sb-posix:lstat full))
                        (mode (sb-posix:stat-mode st)))
                   (cond
                     ((sb-posix:s-isdir mode) (walk full rel))
                     ((and (sb-posix:s-isreg mode) (= 1 (sb-posix:stat-nlink st)))
                      (push rel found))
                     (t (%generation-error "Disallowed non-regular file or symlink in v2 host archive: ~A" rel)))))))
      (walk root nil))
    (sort found #'string<)))

(defun %unpack-headless-host (path tree id &optional (arch (detect-host-arch)))
  (sb-posix:mkdir tree #o700)
  (let* ((top (%world-extract-archive path tree))
         (table (%headless-host-files-for-arch arch))
         (expected (sort (cons "bundle-manifest.sexp" (mapcar #'first table)) #'string<))
         (actual (%walk-regular-relpaths tree)))
    (unless (and (equal top (%headless-host-id id))
                 (every #'%host-safe-relpath-p actual)
                 (equal expected actual))
      (%generation-error "Unexpected v2 headless host payload layout or release ID"))
    (let ((manifest (%host-read-manifest tree)))
      (unless (equal manifest (%headless-host-manifest id (%headless-host-file-digests tree :arch arch) arch))
        (%generation-error "Wrong headless host profile, architecture, format or file digest"))
      manifest)))

(defun %headless-host-publish-source (opts arch channel)
  "Validate a standalone v2 headless-host archive before registry publication (no desktop pairing)."
  (let ((id (%headless-host-id (getf opts :id)))
        (dir (%reg-make-temp-dir "headless-host-check")))
    (unwind-protect
         (progn
           (unless (equal channel (default-registry-channel :headless-host arch))
             (%generation-error "Publish on the matching headless-host channel (~A)"
                                (default-registry-channel :headless-host arch)))
           (%unpack-headless-host (getf opts :bundle-path) (format nil "~A/tree" dir) id arch))
      (%reg-remove-tree dir)))
  nil)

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
