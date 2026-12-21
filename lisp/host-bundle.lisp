;;;; Hardware host releases (v1 flat layout and v2 relative-path layout).
;;;; Only these receiver tables determine destinations and permissions.
;;;; No install scripts, service execution, wildcards or package actions.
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

;;; Format 2 optional managed groups. Every group is all-or-nothing (never a
;;; partial pair) and every destination must be explicitly listed here.
(defparameter *host-v2-glish-files*
  '(("usr/local/bin/glish" :binary)
    ("usr/local/lib/libglish_spawn.so" :binary)))

(defparameter *host-v2-optional-groups*
  (list (cons :glish *host-v2-glish-files*)))

(defun %host-files-for-arch (&optional (arch (detect-host-arch)))
  (if (eq arch :aarch64) *host-files-aarch64* *host-files-x86-64*))

(defun %host-v2-allowed-files (&optional (arch (detect-host-arch)))
  (append (%host-files-for-arch arch)
          (loop for (nil . entries) in *host-v2-optional-groups*
                append entries)))

(defparameter *host-files* (%host-files-for-arch (detect-host-arch)))

(defun %host-leaf (file)
  (subseq file (1+ (position #\/ file :from-end t))))

(defun %host-valid-relpath-p (path)
  (and (stringp path)
       (plusp (length path))
       (char/= (char path 0) #\/)
       (char/= (char path (1- (length path))) #\/)
       (not (find #\Nul path))
       (not (find #\\ path))
       (string/= path "bundle-manifest.sexp")
       (string/= path "files")
       (not (uiop:string-prefix-p "files/" path))
       (let ((parts (%split-char path #\/)))
         (and (plusp (length parts))
              (every (lambda (seg)
                       (and (plusp (length seg))
                            (string/= seg ".")
                            (string/= seg "..")))
                     parts)))))

;; Validate both v1 flat tables and v2 relative-path tables at load time.
(dolist (table (list *host-files-x86-64* *host-files-aarch64*))
  (let ((leaves (cons "bundle-manifest.sexp" (mapcar (lambda (entry) (%host-leaf (first entry))) table))))
    (unless (= (length leaves) (length (remove-duplicates leaves :test #'equal)))
      (%generation-error "Duplicate or reserved basename in the v1 host layout"))))

(dolist (arch '(:x86_64 :aarch64))
  (let* ((table (%host-v2-allowed-files arch))
         (paths (mapcar #'first table)))
    (unless (and (every #'%host-valid-relpath-p paths)
                 (= (length paths) (length (remove-duplicates paths :test #'equal))))
      (%generation-error "Invalid or duplicate relative path in the v2 host layout"))))

(defun %host-mode (kind) (if (eq kind :config) #o644 #o755))

(defun %host-id (id)
  (unless (and (%slug-p id) (< 5 (length id) 49) (uiop:string-prefix-p "host-" id))
    (%generation-error "Expected host- followed by a short release identifier"))
  id)

(defun %host-stock (root)
  (format nil "~A/usr/local/share/lilac/stock" root))

(defun %host-payload-path (tree file &optional (format 1))
  (ecase format
    (1 (format nil "~A/~A" tree (%host-leaf file)))
    (2 (format nil "~A/files/~A" tree file))))

(defun %host-stock-ref-relpath (file &optional (format 1))
  (ecase format
    (1 (format nil "usr/local/share/lilac/stock/~A" (%host-leaf file)))
    (2 (format nil "usr/local/share/lilac/stock/files/~A" file))))

(defun %host-manifest (id files &optional (arch (detect-host-arch)) (format 1))
  (unless (member format '(1 2))
    (%generation-error "Unsupported host manifest format ~S (expected 1 or 2)" format))
  (list :format format :profile :hardware :slot :host :arch arch
        :id (%host-id id) :files files))

(defun %host-validate-v2-files (files &optional (arch (detect-host-arch)))
  (unless (and (listp files) (plusp (length files)))
    (%generation-error "Host v2 manifest requires a non-empty :files list"))
  (let ((paths nil)
        (seen (make-hash-table :test #'equal))
        (allowed (%host-v2-allowed-files arch))
        (core (%host-files-for-arch arch)))
    (dolist (item files)
      (unless (and (listp item) (= 2 (length item))
                   (%host-valid-relpath-p (first item))
                   (%reg-hex64-p (second item)))
        (%generation-error "Invalid host v2 file entry ~S" item))
      (let ((rel (first item)))
        (when (gethash rel seen)
          (%generation-error "Duplicate host v2 file path ~S" rel))
        (unless (assoc rel allowed :test #'equal)
          (%generation-error "Unauthorized host v2 destination ~S" rel))
        (setf (gethash rel seen) t)
        (push rel paths)))
    (setf paths (nreverse paths))
    (dolist (entry core)
      (unless (gethash (first entry) seen)
        (%generation-error "Missing required core host v2 destination ~S" (first entry))))
    (dolist (group *host-v2-optional-groups*)
      (let* ((entries (cdr group))
             (present (count-if (lambda (e) (gethash (first e) seen)) entries)))
        (unless (or (zerop present) (= present (length entries)))
          (%generation-error "Incomplete host v2 ~(~A~) file group (must be all-or-nothing)" (car group)))))
    (let ((canonical (loop for entry in allowed
                           when (gethash (first entry) seen)
                             collect entry)))
      (unless (equal paths (mapcar #'first canonical))
        (%generation-error "Host v2 manifest :files must appear in canonical order"))
      canonical)))

(defun %host-validate-manifest (manifest &key expected-id (arch (detect-host-arch)))
  (unless (%reg-unique-plist-p manifest)
    (%generation-error "Invalid host manifest structure"))
  (let* ((fmt (getf manifest :format))
         (id (getf manifest :id))
         (m-arch (getf manifest :arch))
         (files (getf manifest :files)))
    (unless (and (member fmt '(1 2))
                 (eq m-arch arch)
                 (stringp id)
                 (ignore-errors (%host-id id))
                 (or (null expected-id) (equal id expected-id)))
      (%generation-error "Wrong host profile, architecture, format or release ID"))
    (let ((table (ecase fmt
                   (1 (let ((core (%host-files-for-arch arch)))
                        (unless (and (listp files)
                                     (equal (mapcar #'first files) (mapcar #'first core))
                                     (every (lambda (item)
                                              (and (listp item) (= 2 (length item))
                                                   (%reg-hex64-p (second item))))
                                            files))
                          (%generation-error "Invalid v1 host manifest file table"))
                        core))
                   (2 (%host-validate-v2-files files arch)))))
      (unless (equal manifest (%host-manifest id files arch fmt))
        (%generation-error "Wrong host profile, architecture, format or file digest"))
      (values manifest table fmt))))

(defun %host-read-manifest (directory)
  (let ((path (format nil "~A/bundle-manifest.sexp" directory)))
    (unless (and (%build-file-p path) (<= 1 (%build-file-size path) 65536))
      (%generation-error "Missing host baseline or manifest. Bootstrap this installation first."))
    (%reg-read-pure-data-string (%reg-read-text-file path :verify) :verify)))

(defun %host-write-stock (root manifest)
  ;; Only text files are retained for three-way review. Binaries need a digest.
  (let ((arch (or (getf manifest :arch) (detect-host-arch))))
    (multiple-value-bind (valid table fmt)
        (%host-validate-manifest manifest :arch arch)
      (let ((stock (%host-stock root)))
        (%world-safe-directory stock)
        (ecase fmt
          (1
           (let ((v2-dir (format nil "~A/files" stock)))
             (when (%exists-p v2-dir) (%reg-remove-tree v2-dir)))
           (loop for (file kind) in table
                 unless (eq kind :binary)
                 do (let ((to (format nil "~A/~A" stock (%host-leaf file))))
                      (when (%exists-p to) (sb-posix:unlink to))
                      (%build-copy-file (format nil "~A/~A" root file) to #o644))))
          (2
           ;; Replace any legacy flat v1 stock copies and rebuild stock/files cleanly.
           (dolist (name (%directory-entries stock))
             (unless (string= name "bundle-manifest.sexp")
               (let* ((p (format nil "~A/~A" stock name))
                      (st (sb-posix:lstat p)))
                 (if (sb-posix:s-isdir (sb-posix:stat-mode st))
                     (%reg-remove-tree p)
                     (sb-posix:unlink p)))))
           (let ((files-root (format nil "~A/files" stock)))
             (%world-safe-directory files-root)
             (loop for (file kind) in table
                   unless (eq kind :binary)
                   do (let* ((to (format nil "~A/~A" files-root file))
                             (slash (position #\/ to :from-end t)))
                        (when slash (%world-safe-directory (subseq to 0 slash)))
                        (%build-copy-file (format nil "~A/~A" root file) to #o644))))))
        (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" stock) valid)))))

(defun %host-file-digests (base &key flat (arch (detect-host-arch)) table)
  (loop for (file) in (or table (%host-files-for-arch arch))
        for path = (format nil "~A/~A" base (if flat (%host-leaf file) file))
        collect (list file (compute-file-sha256 path))))

(defun %host-source-path (file kind &optional (arch (detect-host-arch)) glish-bin glish-shim)
  (cond
    ((string= file "usr/local/bin/glish")
     (or glish-bin (%generation-error "Missing --glish-bin for ~A" file)))
    ((string= file "usr/local/lib/libglish_spawn.so")
     (or glish-shim (%generation-error "Missing --glish-shim for ~A" file)))
    (t
     (let ((leaf (%host-leaf file)))
       (ecase kind
         (:binary (format nil "build/~A" leaf))
         (:script (format nil "scripts/~A" leaf))
         (:config (if (and (eq arch :aarch64) (equal file "etc/lilac/services.lisp"))
                      "image/reform/etc/lilac/services.lisp"
                      (format nil "image/hardware/mkosi.extra/~A" file))))))))

(defun %host-baseline-table (root &key (format 1) (arch (detect-host-arch)))
  (ecase format
    (1 (%host-files-for-arch arch))
    (2
     (append (%host-files-for-arch arch)
             (loop for (group . entries) in *host-v2-optional-groups*
                   for present = (count-if (lambda (e)
                                             (handler-case
                                                 (progn (sb-posix:lstat (format nil "~A/~A" root (first e))) t)
                                               (sb-posix:syscall-error () nil)))
                                           entries)
                   do (unless (or (zerop present) (= present (length entries)))
                        (%generation-error "Incomplete ~(~A~) pair on ~A (must be all-or-nothing)" group root))
                   when (= present (length entries))
                     append entries)))))

(defun %build-host (id output &key (format 1) glish-bin glish-shim (arch (detect-host-arch)))
  (%host-id id)
  (unless (member format '(1 2))
    (%generation-error "Unsupported host bundle format ~S (expected 1 or 2)" format))
  (when (and (= format 1) (or glish-bin glish-shim))
    (%generation-error "Format 1 host bundles cannot include glish; pass --format 2"))
  (when (or glish-bin glish-shim)
    (unless (and glish-bin glish-shim (%build-file-p glish-bin) (%build-file-p glish-shim))
      (%generation-error "glish requires both --glish-bin and --glish-shim as existing regular files")))
  (let* ((table (append (%host-files-for-arch arch)
                        (when glish-bin *host-v2-glish-files*)))
         (dir (%reg-make-temp-dir "lilac-host"))
         (tree (format nil "~A/~A" dir id)))
    (unwind-protect
         (progn
           (loop for (file kind) in table
                 for source = (%host-source-path file kind arch glish-bin glish-shim)
                 for dest = (%host-payload-path tree file format)
                 do (%build-copy-file source dest (%host-mode kind)))
           (let ((digests (ecase format
                            (1 (%host-file-digests tree :flat t :arch arch :table table))
                            (2 (%host-file-digests (format nil "~A/files" tree) :arch arch :table table)))))
             (%btrfs-write-sexp-atomic (format nil "~A/bundle-manifest.sexp" tree)
                                       (%host-manifest id digests arch format)))
           (%build-pack-tar-zst dir id output))
      (%reg-remove-tree dir))))

(defun %host-v2-tree-dirs (files)
  (let ((seen (make-hash-table :test #'equal))
        (dirs nil))
    (dolist (file files dirs)
      (let ((acc nil))
        (dolist (seg (butlast (%split-char file #\/)))
          (setf acc (if acc (format nil "~A/~A" acc seg) seg))
          (unless (gethash acc seen)
            (setf (gethash acc seen) t)
            (push acc dirs)))))))

(defun %host-walk-v2-payload (files-root)
  (let ((st (sb-posix:lstat files-root)))
    (unless (sb-posix:s-isdir (sb-posix:stat-mode st))
      (%generation-error "Host v2 payload files/ entry is not a directory")))
  (let ((files nil) (dirs nil))
    (labels ((walk (dir prefix)
               (dolist (name (%directory-entries dir))
                 (let* ((rel (if prefix (format nil "~A/~A" prefix name) name))
                        (full (format nil "~A/~A" dir name))
                        (st (sb-posix:lstat full))
                        (mode (sb-posix:stat-mode st)))
                   (cond
                     ((sb-posix:s-isdir mode)
                      (push rel dirs)
                      (walk full rel))
                     ((and (sb-posix:s-isreg mode)
                           (= 1 (sb-posix:stat-nlink st))
                           (zerop (logand mode #o6000)))
                      (push rel files))
                     (t
                      (%generation-error "Disallowed entry type or mode in host v2 payload at ~A" rel)))))))
      (walk files-root nil))
    (values files dirs)))

(defun %unpack-host (path tree id &optional (arch (detect-host-arch)))
  (sb-posix:mkdir tree #o700)
  (let* ((top (%world-extract-archive path tree))
         (manifest-path (format nil "~A/bundle-manifest.sexp" tree)))
    (unless (and (equal top (%host-id id))
                 (%exists-p manifest-path)
                 (let* ((st (sb-posix:lstat manifest-path))
                        (mode (sb-posix:stat-mode st)))
                   (and (sb-posix:s-isreg mode)
                        (= 1 (sb-posix:stat-nlink st))
                        (zerop (logand mode #o6000)))))
      (%generation-error "Unexpected host payload layout or release ID"))
    (multiple-value-bind (manifest table fmt)
        (%host-validate-manifest (%host-read-manifest tree) :expected-id id :arch arch)
      (ecase fmt
        (1
         (let ((expected (cons "bundle-manifest.sexp"
                               (loop for (file) in table collect (%host-leaf file)))))
           (unless (and (null (set-exclusive-or expected (%directory-entries tree) :test #'equal))
                        (loop for leaf in expected
                              for st = (sb-posix:lstat (format nil "~A/~A" tree leaf))
                              for mode = (sb-posix:stat-mode st)
                              always (and (sb-posix:s-isreg mode)
                                          (= 1 (sb-posix:stat-nlink st))
                                          (zerop (logand mode #o6000)))))
             (%generation-error "Unexpected host payload layout or release ID"))
           (unless (equal manifest (%host-manifest id (%host-file-digests tree :flat t :arch arch :table table) arch 1))
             (%generation-error "Wrong host profile, architecture, format or file digest"))))
        (2
         (unless (null (set-exclusive-or '("bundle-manifest.sexp" "files")
                                         (%directory-entries tree) :test #'equal))
           (%generation-error "Unexpected top-level entries in host v2 payload"))
         (let ((files-root (format nil "~A/files" tree))
               (want-files (mapcar #'first table)))
           (multiple-value-bind (got-files got-dirs) (%host-walk-v2-payload files-root)
             (unless (and (null (set-exclusive-or want-files got-files :test #'equal))
                          (null (set-exclusive-or (%host-v2-tree-dirs want-files) got-dirs :test #'equal)))
               (%generation-error "Unexpected host v2 payload layout")))
           (unless (equal manifest (%host-manifest id (%host-file-digests files-root :arch arch :table table) arch 2))
             (%generation-error "Wrong host profile, architecture, format or file digest")))))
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
