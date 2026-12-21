(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Tier 2 Live Generix Packages:
;;;   - Pure-data `package.sexp` schema validation & serialization
;;;   - Git-tag verified package builder (`build-package-bundle`, `build-and-push-package`)
;;;   - Sealed per-account Btrfs (or read-only dir) package store & `state.sexp` ledger
;;;   - `hostd` per-account RPC handler (`%hostd-pkg-request`)
;;;   - Client helpers & `lilac-ctl pkg` CLI parser / executor / formatter
;;; ---------------------------------------------------------------------------

(defparameter *pkg-allowed-reload-modes* '(:hot :reopen-windows :next-login)
  "Supported live reload modes for Tier 2 Generix packages.")

(defconstant +pkg-max-expanded+ (* 256 1024 1024))
(defconstant +pkg-max-entries+ 10000)

(define-condition package-error-condition (simple-error)
  ((stage   :initarg :stage   :reader package-error-stage   :initform nil)
   (message :initarg :message :reader package-error-message :initform ""))
  (:report (lambda (c stream)
             (format stream "LILAC package error~@[ [~(~A~)]~]: ~A"
                     (package-error-stage c)
                     (package-error-message c))))
  (:documentation "Signaled when package manifest, build, store, or CLI operations fail."))

(defun %pkg-error (stage control &rest args)
  (error 'package-error-condition
         :stage stage
         :message (apply #'format nil control args)))

;;; ---------------------------------------------------------------------------
;;; Validation helpers
;;; ---------------------------------------------------------------------------

(defun %pkg-valid-id-p (id)
  (and (stringp id)
       (<= 1 (length id) 64)
       (let ((c0 (char id 0)))
         (or (and (char>= c0 #\a) (char<= c0 #\z))
             (and (char>= c0 #\0) (char<= c0 #\9))))
       (every (lambda (ch)
                (or (and (char>= ch #\a) (char<= ch #\z))
                    (and (char>= ch #\0) (char<= ch #\9))
                    (find ch "_-")))
              id)))

(defun %pkg-valid-version-p (ver)
  (and (stringp ver)
       (<= 1 (length ver) 64)
       (alphanumericp (char ver 0))
       (not (search ".." ver))
       (every (lambda (ch)
                (or (alphanumericp ch)
                    (find ch "._-")))
              ver)))

(defun %pkg-safe-relpath-p (path)
  (and (stringp path)
       (<= 1 (length path) 1024)
       (not (char= (char path 0) #\/))
       (not (char= (char path (1- (length path))) #\/))
       (not (some (lambda (ch) (< (char-code ch) 32)) path))
       (let ((parts (%split-char path #\/)))
         (and (plusp (length parts))
              (<= (length parts) 32)
              (notany (lambda (p) (member p '("" "." "..") :test #'equal)) parts)))))

(defun %pkg-normalize-arch (arch)
  (let ((s (cond
             ((keywordp arch) (string-downcase (symbol-name arch)))
             ((stringp arch) (string-downcase (%reg-trim arch)))
             (t ""))))
    (cond
      ((string= s "any") :any)
      ((or (string= s "x86_64") (string= s "x86-64") (string= s "amd64")) :x86_64)
      ((or (string= s "aarch64") (string= s "arm64")) :aarch64)
      ((or (string= s "i686") (string= s "i386") (string= s "x86")) :i686)
      (t (%pkg-error :manifest "Unsupported package arch ~S (expected any, x86_64, aarch64, or i686)" arch)))))

(defun %pkg-normalize-reload-mode (mode)
  (let ((kw (cond
              ((keywordp mode) mode)
              ((stringp mode)
               (let ((s (string-downcase (%reg-trim mode))))
                 (cond
                   ((string= s "hot") :hot)
                   ((string= s "reopen-windows") :reopen-windows)
                   ((string= s "next-login") :next-login)
                   (t nil))))
              (t nil))))
    (unless (member kw *pkg-allowed-reload-modes* :test #'eq)
      (%pkg-error :manifest "Unsupported :reload-mode ~S (expected :hot, :reopen-windows, or :next-login)" mode))
    kw))

(defun %pkg-channel-for (id arch)
  (if (eq arch :any)
      (format nil "pkg/~A" id)
      (format nil "pkg/~A/~(~A~)" id arch)))

(defun %pkg-entry-id (id version)
  (format nil "~A-~A" id version))

(defun %pkg-version-from-entry-id (pkg-id entry-id)
  (let ((prefix (format nil "~A-" pkg-id)))
    (if (and (stringp entry-id)
             (> (length entry-id) (length prefix))
             (string= entry-id prefix :end1 (length prefix)))
        (subseq entry-id (length prefix))
        entry-id)))

(defun %pkg-id-from-channel (channel)
  (when (and (stringp channel)
             (> (length channel) 4)
             (string= channel "pkg/" :end1 4))
    (let* ((rest (subseq channel 4))
           (slash (position #\/ rest)))
      (if slash (subseq rest 0 slash) rest))))

;;; ---------------------------------------------------------------------------
;;; Pure-data `package.sexp` Manifest Schema
;;; ---------------------------------------------------------------------------

(defun validate-package-manifest (manifest)
  "Validate and normalize a pure-data `package.sexp` manifest plist."
  (handler-case
      (%reg-check-known-keys manifest
                             '(:format :slot :id :version :arch :description :git
                               :generix-api :systems :entry-asd :reload-mode
                               :check-fn :files :shims)
                             :manifest "package.sexp")
    (registry-error (e)
      (%pkg-error :manifest "~A" (registry-error-message e))))
  (let ((fmt (getf manifest :format))
        (slot (getf manifest :slot))
        (id (getf manifest :id))
        (version (getf manifest :version))
        (arch (getf manifest :arch))
        (description (getf manifest :description))
        (git (getf manifest :git))
        (api (getf manifest :generix-api))
        (systems (getf manifest :systems))
        (entry-asd (getf manifest :entry-asd))
        (reload-mode (or (getf manifest :reload-mode) :hot))
        (check-fn (getf manifest :check-fn))
        (files (getf manifest :files))
        (shims (getf manifest :shims)))
    (unless (eql fmt 1)
      (%pkg-error :manifest "Unsupported package.sexp :format ~S (expected 1)" fmt))
    (unless (eq slot :pkg)
      (%pkg-error :manifest "package.sexp :slot must be :pkg (got ~S)" slot))
    (unless (%pkg-valid-id-p id)
      (%pkg-error :manifest "Invalid package :id ~S" id))
    (unless (%pkg-valid-version-p version)
      (%pkg-error :manifest "Invalid package :version ~S" version))
    (unless (member arch *package-allowed-arches* :test #'eq)
      (%pkg-error :manifest "Unsupported package :arch ~S" arch))
    (when (and description (not (stringp description)))
      (%pkg-error :manifest ":description must be a string or NIL"))
    (when git
      (unless (%reg-unique-plist-p git)
        (%pkg-error :manifest ":git must be a plist"))
      (loop for (k nil) on git by #'cddr
            unless (member k '(:repo :tag :sha :branch :dirty-p) :test #'eq)
              do (%pkg-error :manifest "Unknown key ~S in :git" k)))
    (unless (and (integerp api) (>= api 1))
      (%pkg-error :manifest ":generix-api must be a positive integer (got ~S)" api))
    (unless (and (consp systems) (every (lambda (s) (and (stringp s) (plusp (length s)))) systems))
      (%pkg-error :manifest ":systems must be a non-empty list of system name strings"))
    (unless (and (%pkg-safe-relpath-p entry-asd)
                 (> (length entry-asd) 4)
                 (string= entry-asd ".asd" :start1 (- (length entry-asd) 4)))
      (%pkg-error :manifest ":entry-asd must be a safe relative .asd path (got ~S)" entry-asd))
    (unless (member reload-mode *pkg-allowed-reload-modes* :test #'eq)
      (%pkg-error :manifest "Unsupported :reload-mode ~S" reload-mode))
    (when (and check-fn (not (and (stringp check-fn) (plusp (length check-fn)))))
      (%pkg-error :manifest ":check-fn must be a non-empty string or NIL"))
    (unless (and (consp files) (listp files))
      (%pkg-error :manifest ":files must be a non-empty list of (:path ... :sha256 ...) plists"))
    (when (and shims (eq arch :any))
      (%pkg-error :manifest "Packages with native :shims cannot declare :arch :any"))
    (when (and shims (not (and (listp shims) (every #'%pkg-safe-relpath-p shims))))
      (%pkg-error :manifest ":shims must be a list of safe relative paths"))
    (let ((seen (make-hash-table :test #'equal))
          (norm-files nil))
      (dolist (f files)
        (unless (%reg-unique-plist-p f)
          (%pkg-error :manifest "Each :files entry must be a plist, got ~S" f))
        (let ((path (getf f :path))
              (sha (getf f :sha256)))
          (unless (%pkg-safe-relpath-p path)
            (%pkg-error :manifest "Unsafe file path ~S in :files" path))
          (when (string= path "package.sexp")
            (%pkg-error :manifest "package.sexp must not list itself in :files"))
          (unless (%reg-hex64-p sha)
            (%pkg-error :manifest "Invalid SHA-256 digest for ~A: ~S" path sha))
          (when (gethash path seen)
            (%pkg-error :manifest "Duplicate file path ~S in :files" path))
          (setf (gethash path seen) sha)
          (push (list :path path :sha256 sha) norm-files)))
      (unless (gethash entry-asd seen)
        (%pkg-error :manifest ":entry-asd ~S is not listed in :files" entry-asd))
      (dolist (s shims)
        (unless (gethash s seen)
          (%pkg-error :manifest "Declared shim ~S is not listed in :files" s)))
      (setf norm-files (sort (nreverse norm-files) #'string< :key (lambda (e) (getf e :path))))
      (append (list :format 1
                    :slot :pkg
                    :id id
                    :version version
                    :arch arch
                    :description (or description "")
                    :generix-api api
                    :systems systems
                    :entry-asd entry-asd
                    :reload-mode reload-mode
                    :files norm-files)
              (when git (list :git git))
              (when check-fn (list :check-fn check-fn))
              (when shims (list :shims shims))))))

(defun read-package-manifest-string (text)
  "Parse and validate a pure-data `package.sexp` string with *READ-EVAL* NIL."
  (handler-case
      (validate-package-manifest (%reg-read-pure-data-string text :manifest))
    (registry-error (e)
      (%pkg-error :manifest "~A" (registry-error-message e)))))

(defun read-package-manifest (path)
  "Read and validate `package.sexp` from PATH."
  (unless (%build-file-p path)
    (%pkg-error :manifest "package.sexp not found: ~A" path))
  (read-package-manifest-string (%reg-read-text-file path :manifest)))

(defun render-package-manifest-string (manifest)
  "Serialize a validated `package.sexp` manifest plist to canonical pure-data text."
  (let ((norm (validate-package-manifest manifest)))
    (with-standard-io-syntax
      (let ((*print-case* :downcase)
            (*print-pretty* t)
            (*print-right-margin* 100)
            (*print-readably* nil))
        (format nil "~S~%" norm)))))

;;; ---------------------------------------------------------------------------
;;; Git Tag Verification & Package Bundler (`lilac-build pkg`)
;;; ---------------------------------------------------------------------------

(defun %pkg-git (dir args &key (check nil))
  (%build-run "git" (append (list "-C" dir) args) :check check :stage :git))

(defun %pkg-resolve-git-info (source-dir id version &key tag allow-untagged allow-dirty repo-name)
  "Inspect Git state for SOURCE-DIR and enforce clean annotated Git-tag release discipline
unless ALLOW-UNTAGGED is non-NIL."
  (multiple-value-bind (rc-top out-top) (%pkg-git source-dir '("rev-parse" "--show-toplevel"))
    (let ((git-root (when (zerop rc-top) (%reg-trim out-top))))
      (when (null git-root)
        (unless allow-untagged
          (%pkg-error :git "Source directory ~A is not in a Git repository (pass --allow-untagged for dev builds)"
                      source-dir))
        (return-from %pkg-resolve-git-info nil))
      (let* ((sha (multiple-value-bind (rc out) (%pkg-git git-root '("rev-parse" "HEAD"))
                    (if (zerop rc) (%reg-trim out) "")))
             (branch (multiple-value-bind (rc out) (%pkg-git git-root '("rev-parse" "--abbrev-ref" "HEAD"))
                       (if (zerop rc) (%reg-trim out) "")))
             (dirty-p (multiple-value-bind (rc out) (%pkg-git git-root '("status" "--porcelain"))
                        (and (zerop rc) (plusp (length (%reg-trim out))))))
             (detected-repo (or repo-name
                                (let ((clean (string-right-trim "/" git-root)))
                                  (let ((slash (position #\/ clean :from-end t)))
                                    (if slash (subseq clean (1+ slash)) clean)))))
             (candidate-tags (if tag
                                 (list tag)
                                 (list (format nil "pkg/~A/v~A" id version)
                                       (format nil "v~A" version))))
             (matched-tag nil))
        (when (and dirty-p (not allow-dirty))
          (%pkg-error :git "Git repository ~A has uncommitted changes (commit and tag, or pass --allow-dirty for dev builds)"
                      git-root))
        (dolist (cand candidate-tags)
          (multiple-value-bind (rc-type out-type) (%pkg-git git-root (list "cat-file" "-t" cand))
            (when (and (zerop rc-type) (string= (%reg-trim out-type) "tag"))
              (multiple-value-bind (rc-deref out-deref)
                  (%pkg-git git-root (list "rev-parse" (format nil "~A^{commit}" cand)))
                (when (and (zerop rc-deref) (string= (%reg-trim out-deref) sha))
                  (setf matched-tag cand)
                  (return))))))
        (unless (or matched-tag allow-untagged)
          (%pkg-error :git
                      "HEAD (~A) is not at an annotated Git tag matching ~{~A~^ or ~} (create with `git tag -a ~A -m ...`, or pass --allow-untagged for dev builds)"
                      (if (>= (length sha) 12) (subseq sha 0 12) sha)
                      candidate-tags (first candidate-tags)))
        (append (list :repo detected-repo
                      :sha sha
                      :dirty-p (and dirty-p t))
                (when matched-tag (list :tag matched-tag))
                (when (and (plusp (length branch)) (string/= branch "HEAD"))
                  (list :branch branch)))))))

(defun %pkg-ignored-entry-p (name)
  (or (string= name ".")
      (string= name "..")
      (string= name ".git")
      (string= name "package.sexp")
      (and (plusp (length name)) (char= (char name (1- (length name))) #\~))
      (and (>= (length name) 5) (string= name ".fasl" :start1 (- (length name) 5)))
      (and (>= (length name) 4) (string= name ".bak" :start1 (- (length name) 4)))))

(defun %pkg-collect-source-files (source-dir)
  "Collect sorted relative paths of regular files under SOURCE-DIR."
  (let ((clean-root (string-right-trim "/" (namestring (truename source-dir))))
        (files nil))
    (labels ((walk (abs rel depth)
               (when (> depth 32)
                 (%pkg-error :build "Source directory nesting exceeds limit at ~A" rel))
               (dolist (name (sort (%directory-entries abs) #'string<))
                 (unless (%pkg-ignored-entry-p name)
                   (let* ((child-abs (format nil "~A/~A" abs name))
                          (child-rel (if (zerop (length rel)) name (format nil "~A/~A" rel name)))
                          (st (sb-posix:lstat child-abs))
                          (mode (sb-posix:stat-mode st)))
                     (cond
                       ((sb-posix:s-isdir mode)
                        (walk child-abs child-rel (1+ depth)))
                       ((sb-posix:s-isreg mode)
                        (push (cons child-rel child-abs) files))
                       (t
                        (%pkg-error :build "Unsupported non-regular file in package source: ~A" child-rel))))))))
      (walk clean-root "" 0))
    (sort files #'string< :key #'car)))

(defun %pkg-detect-entry-asd (files id)
  (let ((asds (remove-if-not (lambda (pair)
                               (let ((p (car pair)))
                                 (and (> (length p) 4)
                                      (string= p ".asd" :start1 (- (length p) 4)))))
                             files)))
    (or (car (find (format nil "generix-pkg-~A.asd" id) asds :key #'car :test #'string=))
        (car (find (format nil "~A.asd" id) asds :key #'car :test #'string=))
        (and (= (length asds) 1) (caar asds)))))

(defun build-package-bundle (&key source-dir id version (arch :any) systems entry-asd
                                  (description "") (generix-api 1) (reload-mode :hot)
                                  check-fn shims tag allow-untagged allow-dirty
                                  repo-name output-path on-progress)
  "Validate Git-tag provenance, hash every file in SOURCE-DIR, emit `package.sexp`,
and pack a deterministic `.tar.zst` Tier 2 package bundle. Returns a pure-data plist."
  (unless (and (stringp source-dir) (%exists-p source-dir))
    (%pkg-error :build "Source directory not found: ~S" source-dir))
  (unless (%pkg-valid-id-p id)
    (%pkg-error :build "Invalid package :id ~S" id))
  (unless (%pkg-valid-version-p version)
    (%pkg-error :build "Invalid package :version ~S" version))
  (let* ((norm-arch (%pkg-normalize-arch arch))
         (norm-reload (%pkg-normalize-reload-mode reload-mode))
         (git-info (%pkg-resolve-git-info source-dir id version
                                          :tag tag
                                          :allow-untagged allow-untagged
                                          :allow-dirty allow-dirty
                                          :repo-name repo-name))
         (collected (%pkg-collect-source-files source-dir))
         (eff-asd (or entry-asd (%pkg-detect-entry-asd collected id)))
         (eff-systems (or systems
                          (list (format nil "generix-pkg-~A" id))))
         (top-name (%pkg-entry-id id version))
         (out-path (or output-path (format nil "~A.tar.zst" top-name))))
    (unless eff-asd
      (%pkg-error :build "Could not infer :entry-asd in ~A (pass --entry-asd)" source-dir))
    (unless (find eff-asd collected :key #'car :test #'string=)
      (%pkg-error :build "Specified :entry-asd ~S not found in ~A" eff-asd source-dir))
    (%reg-emit-progress on-progress :hash-files 1 3 :running
                        (format nil "Hashing ~D files for ~A" (length collected) top-name))
    (let* ((file-entries (loop for (rel . abs) in collected
                               collect (list :path rel :sha256 (compute-file-sha256 abs))))
           (manifest (validate-package-manifest
                      (append (list :format 1
                                    :slot :pkg
                                    :id id
                                    :version version
                                    :arch norm-arch
                                    :description (or description "")
                                    :generix-api generix-api
                                    :systems eff-systems
                                    :entry-asd eff-asd
                                    :reload-mode norm-reload
                                    :files file-entries)
                              (when git-info (list :git git-info))
                              (when check-fn (list :check-fn check-fn))
                              (when shims (list :shims shims)))))
           (manifest-text (render-package-manifest-string manifest))
           (tmp-dir (%reg-make-temp-dir "lilac-pkg-build"))
           (stage-root (format nil "~A/~A" tmp-dir top-name))
           (abs-out (if (and (plusp (length out-path)) (char= (char out-path 0) #\/))
                        out-path
                        (format nil "~A/~A" (string-right-trim "/" (namestring (truename "."))) out-path)))
           (tmp-archive (format nil "~A.tmp.~A" abs-out (%reg-next-nonce))))
      (unwind-protect
           (progn
             (%reg-emit-progress on-progress :stage 2 3 :running
                                 (format nil "Staging ~A" top-name))
             (%build-ensure-dir stage-root #o755)
             (dolist (pair collected)
               (let* ((rel (car pair))
                      (src (cdr pair))
                      (dest (format nil "~A/~A" stage-root rel))
                      (st (sb-posix:lstat src))
                      (mode (%world-regular-mode (sb-posix:stat-mode st))))
                 (ensure-directories-exist (sb-ext:parse-native-namestring dest))
                 (%build-copy-file src dest mode)))
             (%reg-write-file-atomic (format nil "~A/package.sexp" stage-root) manifest-text :mode #o644)
             (%reg-emit-progress on-progress :pack 3 3 :running
                                 (format nil "Packing ~A" abs-out))
             (ensure-directories-exist (sb-ext:parse-native-namestring abs-out))
             (%build-run "tar"
                         (list "--zstd"
                               "--sort=name"
                               "--owner=0" "--group=0" "--numeric-owner"
                               "--mtime=@0"
                               "-cf" tmp-archive
                               "-C" tmp-dir
                               top-name)
                         :check t :stage :pack)
             (sb-posix:rename tmp-archive abs-out)
             (setf tmp-archive nil)
             (let ((sha (compute-file-sha256 abs-out))
                   (size (or (%build-file-size abs-out) 0)))
               (%reg-emit-progress on-progress :pack 3 3 :done
                                   (format nil "Built ~A (~D bytes)" top-name size))
               (list :id id
                     :version version
                     :entry-id top-name
                     :arch norm-arch
                     :channel (%pkg-channel-for id norm-arch)
                     :output-path abs-out
                     :sha256 sha
                     :size-bytes size
                     :file-count (length file-entries)
                     :manifest manifest
                     :git git-info)))
        (when (and tmp-archive (%exists-p tmp-archive))
          (ignore-errors (sb-posix:unlink tmp-archive)))
        (%reg-remove-tree tmp-dir)))))

(defun build-and-push-package (&key source-dir id version (arch :any) systems entry-asd
                                    (description "") (generix-api 1) (reload-mode :hot)
                                    check-fn shims tag allow-untagged allow-dirty
                                    repo-name output-path push-target channel
                                    signing-key registries-config abi-requires lease-id
                                    (set-latest t) on-progress)
  "Build a Tier 2 package bundle and optionally publish it to Herbarium or a local-dir registry."
  (let* ((temp-dir (when (and push-target (null output-path))
                     (%reg-make-temp-dir "lilac-pkg-push")))
         (eff-out (or output-path
                      (when temp-dir (format nil "~A/~A.tar.zst" temp-dir (%pkg-entry-id id version))))))
    (unwind-protect
         (let* ((build-res (build-package-bundle
                            :source-dir source-dir :id id :version version
                            :arch arch :systems systems :entry-asd entry-asd
                            :description description :generix-api generix-api
                            :reload-mode reload-mode :check-fn check-fn
                            :shims shims :tag tag
                            :allow-untagged allow-untagged :allow-dirty allow-dirty
                            :repo-name repo-name :output-path eff-out
                            :on-progress on-progress))
                (push-res nil))
           (when push-target
             (let* ((provider (resolve-registry-provider push-target :config-path registries-config))
                    (eff-ch (or channel (getf build-res :channel)))
                    (eff-key (or signing-key
                                 (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_SIGNING_KEY")))
                                   (when (and env (plusp (length env))) env))))
                    (eff-lease (or lease-id
                                   (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_LEASE_ID")))
                                     (when (and env (plusp (length env))) env))))
                    (git-info (getf build-res :git)))
               (setf push-res
                     (publish-package-to-registry
                      provider
                      :bundle-path (getf build-res :output-path)
                      :channel eff-ch
                      :arch (getf build-res :arch)
                      :entry-id (getf build-res :entry-id)
                      :description (or description "")
                      :abi-requires abi-requires
                      :git (when git-info (list git-info))
                      :signing-key eff-key
                      :lease-id eff-lease
                      :set-latest set-latest
                      :on-progress on-progress))))
           (let ((res (copy-list build-res)))
             (when temp-dir (setf (getf res :output-path) nil))
             (when push-res
               (setf res (append res (list :published
                                           (list :registry (getf push-res :registry)
                                                 :channel (getf push-res :channel)
                                                 :id (getf push-res :id)
                                                 :arch (getf push-res :arch)
                                                 :sha256 (getf push-res :sha256)
                                                 :size-bytes (getf push-res :size-bytes)
                                                 :blob (getf push-res :blob)
                                                 :signed-p (getf push-res :signed-p))))))
             res))
      (when temp-dir
        (%reg-remove-tree temp-dir)))))

;;; ---------------------------------------------------------------------------
;;; Per-Account Sealed Btrfs Package Store & `state.sexp` Ledger
;;; ---------------------------------------------------------------------------

(defun %pkg-user-root (generations-root uid)
  (format nil "~A/pkg/~~users/~D" (string-right-trim "/" generations-root) uid))

(defun %pkg-state-path (user-root)
  (format nil "~A/state.sexp" (string-right-trim "/" user-root)))

(defun %pkg-storage-kind (dir)
  (if (ignore-errors (%world-btrfs-p dir)) :btrfs :directory))

(defun %pkg-empty-state ()
  (list :format 1 :packages nil))

(defun %pkg-read-state (user-root)
  (let ((path (%pkg-state-path user-root)))
    (if (not (%build-file-p path))
        (%pkg-empty-state)
        (let ((data (handler-case (%reg-read-pure-data-string (%reg-read-text-file path :store) :store)
                      (registry-error (e)
                        (%pkg-error :store "Corrupt package ledger ~A: ~A" path (registry-error-message e))))))
          (unless (and (%reg-unique-plist-p data)
                       (eql (getf data :format) 1)
                       (listp (getf data :packages)))
            (%pkg-error :store "Invalid package ledger schema in ~A" path))
          data))))

(defun %pkg-write-state (user-root state)
  (let ((path (%pkg-state-path user-root))
        (text (with-standard-io-syntax
                (let ((*print-case* :downcase)
                      (*print-pretty* t)
                      (*print-right-margin* 100)
                      (*print-readably* nil))
                  (format nil "~S~%" state)))))
    (%reg-write-file-atomic path text :mode #o644)
    path))

(defun %pkg-state-find (state id)
  (find id (getf state :packages) :key (lambda (p) (getf p :id)) :test #'string=))

(defun %pkg-state-upsert (state pkg-record)
  (let* ((id (getf pkg-record :id))
         (others (remove id (getf state :packages)
                         :key (lambda (p) (getf p :id)) :test #'string=)))
    (list :format 1
          :packages (sort (cons pkg-record others) #'string<
                          :key (lambda (p) (getf p :id))))))

(defun %pkg-compute-tree-sha256 (manifest)
  "Deterministic SHA-256 over the sorted relative file paths and SHA-256 digests in MANIFEST."
  (let* ((tmp-dir (%reg-make-temp-dir "lilac-pkg-treehash"))
         (hash-input (format nil "~A/tree.txt" tmp-dir)))
    (unwind-protect
         (progn
           (with-open-file (out (sb-ext:parse-native-namestring hash-input)
                                :direction :output :if-exists :supersede
                                :external-format :utf-8)
             (format out "pkg ~A ~A ~(~A~)~%"
                     (getf manifest :id) (getf manifest :version) (getf manifest :arch))
             (dolist (f (getf manifest :files))
               (format out "~A  ~A~%" (getf f :sha256) (getf f :path))))
           (compute-file-sha256 hash-input))
      (%reg-remove-tree tmp-dir))))

(defun %pkg-extract-archive (archive-path dest-tree)
  "Extract a Tier 2 package `.tar.zst` via libarchive with strict safety checks:
regular files and directories only (zero symlinks/hardlinks), bounded size & entry count."
  (sb-alien:load-shared-object "libarchive.so.13")
  (let ((ar (%ar-new)) (top nil) (total 0)
        (seen (make-hash-table :test #'equal))
        (extracted-files nil))
    (when (zerop (sb-sys:sap-int ar))
      (%pkg-error :extract "Cannot allocate libarchive reader"))
    (unwind-protect
         (progn
           (%world-archive-check ar (%ar-zstd ar))
           (%world-archive-check ar (%ar-tar ar))
           (%world-archive-check ar (%ar-open ar archive-path 131072))
           (sb-alien:with-alien ((entry sb-alien:system-area-pointer))
             (loop for status = (%ar-next ar (sb-alien:addr entry))
                   until (= 1 status)
                   do (%world-archive-check ar status)
                      (multiple-value-bind (head relative) (%world-archive-name (%ar-name entry))
                        (unless top (setf top head))
                        (let* ((mode (%ar-mode entry))
                               (size (%ar-size entry))
                               (target (and relative (format nil "~A/~A" dest-tree relative))))
                          (unless (and (string= top head)
                                       (not (gethash relative seen))
                                       (< (hash-table-count seen) +pkg-max-entries+)
                                       (not (%ar-hardlink entry))
                                       (not (%ar-symlink entry))
                                       (<= 0 size +pkg-max-expanded+)
                                       (<= (incf total size) +pkg-max-expanded+))
                            (%pkg-error :extract "Invalid, linked, or duplicate archive entry ~S"
                                        (%ar-name entry)))
                          (setf (gethash relative seen) t)
                          (cond
                            ((and (sb-posix:s-isdir mode) (zerop size))
                             (when target (%build-ensure-dir target #o755)))
                            ((and target (sb-posix:s-isreg mode))
                             (ensure-directories-exist (sb-ext:parse-native-namestring target))
                             (let ((fd (sb-posix:open target
                                                      (logior sb-posix:o-wronly sb-posix:o-excl
                                                              sb-posix:o-creat sb-posix:o-nofollow)
                                                      #o600)))
                               (unwind-protect
                                    (progn
                                      (%world-archive-check ar (%ar-copy ar fd))
                                      (unless (= size (sb-posix:stat-size (sb-posix:fstat fd)))
                                        (%pkg-error :extract "Size mismatch extracting ~A" relative)))
                                 (sb-posix:close fd)))
                             (sb-posix:chmod target (%world-regular-mode mode))
                             (push relative extracted-files))
                            (t
                             (%pkg-error :extract "Unsupported entry in package archive: ~S"
                                         (%ar-name entry)))))))))
      (%ar-free ar))
    (unless top
      (%pkg-error :extract "Empty package archive"))
    (values top (sort extracted-files #'string<))))

(defun %pkg-verify-extracted-tree (tree extracted-files)
  "Validate `package.sexp`, check that every declared file matches its SHA-256,
and reject any undeclared extra files."
  (let* ((manifest-path (format nil "~A/package.sexp" tree))
         (manifest (read-package-manifest manifest-path))
         (expected (make-hash-table :test #'equal)))
    (dolist (f (getf manifest :files))
      (setf (gethash (getf f :path) expected) (getf f :sha256)))
    ;; Reject any unexpected file in the archive
    (dolist (rel extracted-files)
      (unless (or (string= rel "package.sexp")
                  (gethash rel expected))
        (%pkg-error :verify "Undeclared file in package archive: ~A" rel)))
    ;; Verify every declared file exists and matches its SHA-256
    (dolist (f (getf manifest :files))
      (let* ((rel (getf f :path))
             (want (getf f :sha256))
             (abs (format nil "~A/~A" tree rel)))
        (unless (%build-file-p abs)
          (%pkg-error :verify "Declared package file missing: ~A" rel))
        (multiple-value-bind (ok actual) (verify-file-sha256 abs want)
          (unless ok
            (%pkg-error :verify "SHA-256 mismatch for ~A: expected ~A, got ~A"
                        rel want actual)))))
    manifest))

(defun %pkg-chmod-tree-readonly (root)
  "Make a non-Btrfs sealed directory tree read-only (0555 dirs, 0444/0555 files)."
  (labels ((walk (path)
             (let* ((st (sb-posix:lstat path))
                    (mode (sb-posix:stat-mode st)))
               (cond
                 ((sb-posix:s-isdir mode)
                  (dolist (entry (%directory-entries path))
                    (walk (format nil "~A/~A" path entry)))
                  (sb-posix:chmod path #o555))
                 ((sb-posix:s-isreg mode)
                  (sb-posix:chmod path (if (logtest mode #o111) #o555 #o444)))))))
    (walk root)))

(defun %pkg-chmod-tree-writable (root)
  "Restore write permission on a non-Btrfs sealed directory tree prior to deletion."
  (labels ((walk (path)
             (let* ((st (sb-posix:lstat path))
                    (mode (sb-posix:stat-mode st)))
               (when (sb-posix:s-isdir mode)
                 (ignore-errors (sb-posix:chmod path #o755))
                 (dolist (entry (%directory-entries path))
                   (walk (format nil "~A/~A" path entry)))))))
    (when (%exists-p root) (walk root))))

(defun %pkg-verify-proof (bundle-path bundle-sha proof manifest &key registries-config)
  "When PROOF is (:type :registry ...), verify the signed packages-index.sexp + .sig
receipt against configured trusted keys and confirm BUNDLE-SHA matches the signed entry."
  (when (and proof (eq (getf proof :type) :registry))
    (let* ((reg-name (getf proof :registry))
           (channel (getf proof :channel))
           (entry-id (getf proof :id))
           (idx-path (concatenate 'string bundle-path ".index.sexp"))
           (sig-path (concatenate 'string bundle-path ".index.sexp.sig"))
           (provider (resolve-registry-provider reg-name :config-path registries-config)))
      (unless (and (%build-file-p idx-path) (%build-file-p sig-path))
        (%pkg-error :verify "Missing signed registry receipt sidecars for ~A" entry-id))
      (verify-registry-index-signature idx-path sig-path (registry-trusted-keys provider))
      (let* ((index (read-registry-index idx-path :allowed-arches *package-allowed-arches*))
             (ch (registry-index-find-channel index channel))
             (entry (and ch (registry-index-find-entry ch entry-id))))
        (unless (and ch (eq (getf ch :slot) :pkg) entry)
          (%pkg-error :verify "Signed package index does not contain ~A/~A" channel entry-id))
        (unless (string= (getf entry :sha256) bundle-sha)
          (%pkg-error :verify "Bundle SHA-256 does not match signed package index (~A vs ~A)"
                      bundle-sha (getf entry :sha256)))
        (unless (eq (getf ch :arch) (getf manifest :arch))
          (%pkg-error :verify "Package manifest :arch ~S disagrees with signed channel :arch ~S"
                      (getf manifest :arch) (getf ch :arch)))
        (list :origin :registry
              :registry reg-name
              :channel channel
              :entry-id entry-id)))))

(defun verify-installed-package (pkg-dir)
  "Re-verify every file in an installed sealed package directory against its `package.sexp`.
Returns a pure-data verification plist (:integrity :ok|:tampered ...)."
  (unless (%exists-p pkg-dir)
    (%pkg-error :verify "Installed package directory not found: ~A" pkg-dir))
  (let* ((manifest-path (format nil "~A/package.sexp" (string-right-trim "/" pkg-dir)))
         (manifest (read-package-manifest manifest-path))
         (actual-files nil)
         (expected (make-hash-table :test #'equal))
         (mismatches nil))
    (dolist (f (getf manifest :files))
      (setf (gethash (getf f :path) expected) (getf f :sha256)))
    (labels ((walk (abs rel)
               (dolist (name (%directory-entries abs))
                 (let* ((child-abs (format nil "~A/~A" abs name))
                        (child-rel (if (zerop (length rel)) name (format nil "~A/~A" rel name)))
                        (st (sb-posix:lstat child-abs))
                        (mode (sb-posix:stat-mode st)))
                   (cond
                     ((sb-posix:s-isdir mode) (walk child-abs child-rel))
                     ((sb-posix:s-isreg mode) (push child-rel actual-files))
                     (t (push (format nil "unexpected non-regular entry: ~A" child-rel) mismatches)))))))
      (walk (string-right-trim "/" pkg-dir) ""))
    (dolist (rel actual-files)
      (unless (or (string= rel "package.sexp") (gethash rel expected))
        (push (format nil "unexpected extra file: ~A" rel) mismatches)))
    (dolist (f (getf manifest :files))
      (let* ((rel (getf f :path))
             (want (getf f :sha256))
             (abs (format nil "~A/~A" (string-right-trim "/" pkg-dir) rel)))
        (if (not (%build-file-p abs))
            (push (format nil "missing file: ~A" rel) mismatches)
            (multiple-value-bind (ok actual) (verify-file-sha256 abs want)
              (unless ok
                (push (format nil "digest mismatch ~A (expected ~A, got ~A)" rel want actual)
                      mismatches))))))
    (list :id (getf manifest :id)
          :version (getf manifest :version)
          :path pkg-dir
          :tree-sha256 (%pkg-compute-tree-sha256 manifest)
          :integrity (if (null mismatches) :ok :tampered)
          :issues (nreverse mismatches))))

(defun pkg-store-status (generations-root uid)
  "Read the per-account package ledger for UID under GENERATIONS-ROOT."
  (let* ((user-root (%pkg-user-root generations-root uid))
         (exists (%exists-p user-root))
         (state (if exists (%pkg-read-state user-root) (%pkg-empty-state)))
         (storage (if exists (%pkg-storage-kind user-root)
                      (if (%exists-p generations-root) (%pkg-storage-kind generations-root) :directory))))
    (list :format 1
          :uid uid
          :packages-root user-root
          :storage storage
          :packages (getf state :packages))))

(defun %pkg-copy-tree-for-fork (src dst uid gid)
  "Recursively copy a sealed package tree to DST (fallback when not on Btrfs)."
  (%build-ensure-dir dst #o755)
  (labels ((walk (s d)
             (dolist (name (%directory-entries s))
               (let* ((cs (format nil "~A/~A" s name))
                      (cd (format nil "~A/~A" d name))
                      (st (sb-posix:lstat cs))
                      (mode (sb-posix:stat-mode st)))
                 (cond
                   ((sb-posix:s-isdir mode)
                    (%build-ensure-dir cd #o755)
                    (walk cs cd)
                    (when (zerop (sb-posix:geteuid))
                      (ignore-errors (sb-posix:chown cd uid gid))))
                   ((sb-posix:s-isreg mode)
                    (%build-copy-file cs cd (%world-regular-mode mode))
                    (when (zerop (sb-posix:geteuid))
                      (ignore-errors (sb-posix:chown cd uid gid)))))))))
    (walk src dst)
    (when (zerop (sb-posix:geteuid))
      (ignore-errors (sb-posix:chown dst uid gid)))))

(defun pkg-store-install (generations-root uid bundle-path &key peer-uid proof activate-p
                                                                set-known-good-p registries-config)
  "Verify, unpack, and seal BUNDLE-PATH into UID's per-account package store.
Updates `state.sexp` and returns the updated package record plist."
  (let* ((pkg-slot (format nil "~A/pkg" (string-right-trim "/" generations-root)))
         (user-root (%pkg-user-root generations-root uid)))
    (%world-safe-directory pkg-slot)
    (%world-private-directory user-root uid)
    (let ((storage (%pkg-storage-kind user-root)))
      (%call-with-generation-lock user-root
        (lambda ()
          (%with-world-staging (stage-dir stage-tree user-root)
            (let* ((staged-bundle (if peer-uid
                                      (%world-stage-delivery bundle-path stage-dir proof peer-uid +pkg-max-expanded+)
                                      (let ((p (format nil "~A/bundle.tar.zst" stage-dir)))
                                        (%build-copy-file bundle-path p #o600)
                                        (when (eq (getf proof :type) :registry)
                                          (dolist (suf '(".index.sexp" ".index.sexp.sig"))
                                            (let ((src (concatenate 'string bundle-path suf)))
                                              (when (%build-file-p src)
                                                (%build-copy-file src (concatenate 'string p suf) #o600)))))
                                        p)))
                   (bundle-sha (compute-file-sha256 staged-bundle)))
              (%world-create-tree stage-tree storage)
              (multiple-value-bind (top extracted-files)
                  (%pkg-extract-archive staged-bundle stage-tree)
                (let* ((manifest (%pkg-verify-extracted-tree stage-tree extracted-files))
                       (id (getf manifest :id))
                       (ver (getf manifest :version))
                       (expected-top (%pkg-entry-id id ver)))
                  (unless (string= top expected-top)
                    (%pkg-error :verify "Archive root ~S does not match manifest ~A-~A"
                                top id ver))
                  (let* ((proof-meta (%pkg-verify-proof staged-bundle bundle-sha proof manifest
                                                        :registries-config registries-config))
                         (tree-sha (%pkg-compute-tree-sha256 manifest))
                         (manifest-sha (compute-file-sha256 (format nil "~A/package.sexp" stage-tree)))
                         (pkg-dir (format nil "~A/~A" user-root id))
                         (dest (format nil "~A/~A" pkg-dir ver))
                         (state (%pkg-read-state user-root))
                         (existing (%pkg-state-find state id))
                         (installed (copy-list (getf existing :installed))))
                    (%world-safe-directory pkg-dir)
                    (cond
                      ((%exists-p dest)
                       ;; Idempotent re-install if exact same sealed tree; reject conflicting bytes!
                       (let ((verif (verify-installed-package dest)))
                         (unless (and (eq (getf verif :integrity) :ok)
                                      (string= (getf verif :tree-sha256) tree-sha))
                           (%pkg-error :store "Package ~A ~A already installed with different contents"
                                       id ver))))
                      (t
                       (%world-publish-sealed stage-tree dest storage)
                       (when (eq storage :directory)
                         (%pkg-chmod-tree-readonly dest))))
                    (let* ((ver-entry (append
                                       (list :version ver
                                             :path dest
                                             :arch (getf manifest :arch)
                                             :bundle-sha256 bundle-sha
                                             :tree-sha256 tree-sha
                                             :manifest-sha256 manifest-sha
                                             :generix-api (getf manifest :generix-api)
                                             :systems (getf manifest :systems)
                                             :entry-asd (getf manifest :entry-asd)
                                             :reload-mode (getf manifest :reload-mode)
                                             :description (or (getf manifest :description) "")
                                             :origin (or (getf proof-meta :origin) :local)
                                             :installed-at (get-universal-time))
                                       (when (getf manifest :check-fn)
                                         (list :check-fn (getf manifest :check-fn)))
                                       (when (getf manifest :git)
                                         (list :git (getf manifest :git)))
                                       (when (getf proof-meta :registry)
                                         (list :registry (getf proof-meta :registry)
                                               :channel (getf proof-meta :channel)))))
                           (new-installed (cons ver-entry
                                                (remove ver installed
                                                        :key (lambda (v) (getf v :version))
                                                        :test #'string=)))
                           (prev-active (getf existing :active))
                           (new-active (if activate-p ver prev-active))
                           (new-previous (if (and activate-p prev-active (not (equal prev-active ver)))
                                             prev-active
                                             (getf existing :previous)))
                           (new-kg (if (or set-known-good-p (and activate-p (null (getf existing :known-good))))
                                       ver
                                       (getf existing :known-good)))
                           (new-unhealthy (remove ver (getf existing :unhealthy) :test #'equal))
                           (rec (list :id id
                                      :active new-active
                                      :known-good new-kg
                                      :previous new-previous
                                      :unhealthy new-unhealthy
                                      :installed new-installed)))
                      (%pkg-write-state user-root (%pkg-state-upsert state rec))
                      rec)))))))))))

(defun pkg-store-activate (generations-root uid id version &key set-known-good-p)
  "Activate installed VERSION (or :base / \"base\" to revert to base generation) for package ID."
  (unless (%pkg-valid-id-p id)
    (%pkg-error :store "Invalid package id ~S" id))
  (let* ((user-root (%pkg-user-root generations-root uid))
         (to-base (or (eq version :base)
                      (and (stringp version) (string-equal version "base")))))
    (%world-private-directory user-root uid)
    (%call-with-generation-lock user-root
      (lambda ()
        (let* ((state (%pkg-read-state user-root))
               (existing (%pkg-state-find state id)))
          (unless existing
            (%pkg-error :store "Package ~A is not installed for uid ~D" id uid))
          (unless to-base
            (unless (find version (getf existing :installed)
                          :key (lambda (v) (getf v :version)) :test #'string=)
              (%pkg-error :store "Package ~A version ~A is not installed" id version)))
          (let* ((target (if to-base :base version))
                 (prev-active (getf existing :active))
                 (new-prev (if (and prev-active (not (equal prev-active target)))
                               prev-active
                               (getf existing :previous)))
                 (new-kg (cond
                           (to-base (getf existing :known-good))
                           (set-known-good-p version)
                           (t (or (getf existing :known-good) version))))
                 (new-unhealthy (if to-base
                                    (getf existing :unhealthy)
                                    (remove version (getf existing :unhealthy) :test #'equal)))
                 (rec (list :id id
                            :active target
                            :known-good new-kg
                            :previous new-prev
                            :unhealthy new-unhealthy
                            :installed (getf existing :installed))))
            (%pkg-write-state user-root (%pkg-state-upsert state rec))
            rec))))))

(defun pkg-store-rollback (generations-root uid id &key version)
  "Roll back package ID to explicit VERSION (or :base), or automatically to :previous -> :known-good -> :base."
  (unless (%pkg-valid-id-p id)
    (%pkg-error :store "Invalid package id ~S" id))
  (let ((user-root (%pkg-user-root generations-root uid)))
    (%world-private-directory user-root uid)
    (%call-with-generation-lock user-root
      (lambda ()
        (let* ((state (%pkg-read-state user-root))
               (existing (%pkg-state-find state id)))
          (unless existing
            (%pkg-error :store "Package ~A is not installed for uid ~D" id uid))
          (let* ((active (getf existing :active))
                 (installed (getf existing :installed))
                 (installed-p (lambda (v)
                                (and (stringp v)
                                     (find v installed :key (lambda (e) (getf e :version)) :test #'string=))))
                 (target
                   (cond
                     ((or (eq version :base)
                          (and (stringp version) (string-equal version "base")))
                      :base)
                     (version
                      (unless (funcall installed-p version)
                        (%pkg-error :store "Cannot roll back ~A to uninstalled version ~A" id version))
                      version)
                     ((and (getf existing :previous)
                           (not (equal (getf existing :previous) active))
                           (or (eq (getf existing :previous) :base)
                               (funcall installed-p (getf existing :previous))))
                      (getf existing :previous))
                     ((and (getf existing :known-good)
                           (not (equal (getf existing :known-good) active))
                           (funcall installed-p (getf existing :known-good)))
                      (getf existing :known-good))
                     (t :base)))
                 (rec (list :id id
                            :active target
                            :known-good (getf existing :known-good)
                            :previous active
                            :unhealthy (getf existing :unhealthy)
                            :installed installed)))
            (%pkg-write-state user-root (%pkg-state-upsert state rec))
            rec))))))

(defun pkg-store-mark-unhealthy (generations-root uid id version)
  "Record VERSION as unhealthy for package ID and revert :active to :known-good or :base."
  (unless (and (%pkg-valid-id-p id) (%pkg-valid-version-p version))
    (%pkg-error :store "Invalid package id or version"))
  (let ((user-root (%pkg-user-root generations-root uid)))
    (%world-private-directory user-root uid)
    (%call-with-generation-lock user-root
      (lambda ()
        (let* ((state (%pkg-read-state user-root))
               (existing (%pkg-state-find state id)))
          (unless existing
            (%pkg-error :store "Package ~A is not installed for uid ~D" id uid))
          (let* ((unhealthy (adjoin version (getf existing :unhealthy) :test #'equal))
                 (kg (let ((k (getf existing :known-good)))
                       (when (and k (not (equal k version))) k)))
                 (active (getf existing :active))
                 (new-active (if (equal active version)
                                 (or kg :base)
                                 active))
                 (rec (list :id id
                            :active new-active
                            :known-good kg
                            :previous (getf existing :previous)
                            :unhealthy unhealthy
                            :installed (getf existing :installed))))
            (%pkg-write-state user-root (%pkg-state-upsert state rec))
            rec))))))

(defun pkg-store-remove (generations-root uid id version &key force-p)
  "Delete sealed package VERSION from UID's package store. Refuses to delete the active version unless FORCE-P."
  (unless (and (%pkg-valid-id-p id) (%pkg-valid-version-p version))
    (%pkg-error :store "Invalid package id or version"))
  (let ((user-root (%pkg-user-root generations-root uid)))
    (%world-private-directory user-root uid)
    (%call-with-generation-lock user-root
      (lambda ()
        (let* ((state (%pkg-read-state user-root))
               (existing (%pkg-state-find state id)))
          (unless existing
            (%pkg-error :store "Package ~A is not installed for uid ~D" id uid))
          (when (and (equal (getf existing :active) version) (not force-p))
            (%pkg-error :store "Cannot remove active version ~A of ~A (roll back or activate :base first)"
                        version id))
          (let ((entry (find version (getf existing :installed)
                             :key (lambda (v) (getf v :version)) :test #'string=)))
            (unless entry
              (%pkg-error :store "Package ~A version ~A is not installed" id version))
            (let ((path (getf entry :path)))
              (when (%exists-p path)
                (unless (%world-subvolume-p path)
                  (%pkg-chmod-tree-writable path))
                (%world-delete-tree path)))
            (let* ((remaining (remove version (getf existing :installed)
                                      :key (lambda (v) (getf v :version)) :test #'string=))
                   (new-state
                     (if (null remaining)
                         (list :format 1
                               :packages (remove id (getf state :packages)
                                                 :key (lambda (p) (getf p :id)) :test #'string=))
                         (%pkg-state-upsert
                          state
                          (list :id id
                                :active (if (equal (getf existing :active) version)
                                            :base (getf existing :active))
                                :known-good (if (equal (getf existing :known-good) version)
                                                nil (getf existing :known-good))
                                :previous (if (equal (getf existing :previous) version)
                                              nil (getf existing :previous))
                                :unhealthy (remove version (getf existing :unhealthy) :test #'equal)
                                :installed remaining)))))
              (%pkg-write-state user-root new-state)
              (list :removed-p t :id id :version version :remaining (length remaining)))))))))

(defun pkg-store-fork (generations-root uid gid id &key version)
  "Create a writable workspace clone of sealed package ID (default: active version)
under `<worlds>/<uid>/pkg-<id>-<version>` via Btrfs snapshot or copy fallback."
  (unless (%pkg-valid-id-p id)
    (%pkg-error :store "Invalid package id ~S" id))
  (let* ((user-root (%pkg-user-root generations-root uid))
         (state (%pkg-read-state user-root))
         (existing (%pkg-state-find state id)))
    (unless existing
      (%pkg-error :store "Package ~A is not installed for uid ~D" id uid))
    (let* ((eff-ver (or version
                        (and (stringp (getf existing :active)) (getf existing :active))
                        (getf (first (getf existing :installed)) :version)))
           (entry (and eff-ver (find eff-ver (getf existing :installed)
                                     :key (lambda (v) (getf v :version)) :test #'string=))))
      (unless entry
        (%pkg-error :store "No installed version ~A for package ~A" (or eff-ver "<active>") id))
      (let* ((src (getf entry :path))
             (work-root (%world-work-root generations-root uid))
             (dest (format nil "~A/pkg-~A-~A" work-root id eff-ver)))
        (%world-safe-directory work-root)
        (when (zerop (sb-posix:geteuid))
          (ignore-errors (sb-posix:chown work-root uid gid)))
        (unless (%exists-p dest)
          (if (and (%world-subvolume-p src) (%world-btrfs-p work-root))
              (progn
                (%world-btrfs "subvolume" "snapshot" src dest)
                (when (zerop (sb-posix:geteuid))
                  (%build-run "chown" (list "-R" (format nil "~D:~D" uid gid) "--" dest)
                              :check nil :stage :pkg-fork)))
              (%pkg-copy-tree-for-fork src dest uid gid)))
        (list :id id :version eff-ver :source src :path dest)))))

;;; ---------------------------------------------------------------------------
;;; `hostd` Per-Account Package RPC Dispatcher
;;; ---------------------------------------------------------------------------

(defun %hostd-pkg-request (srv op args peer)
  (when (and args (not (%plist-p args)))
    (%session-error :invalid-args "~S arguments must be NIL or a plist" op))
  (let* ((uid (getf peer :uid))
         (gid (getf peer :gid))
         (sessions (find-host-provider srv :session))
         (provider (and (typep sessions 'linux-session-provider) sessions))
         (root (if provider (%session-world-root provider) *default-generations-root*)))
    (unless (typep uid '(integer 0 *))
      (%session-error :permission-denied "Invalid peer UID for package operation"))
    (handler-case
        (ecase op
          (:pkg-status
           (pkg-store-status root uid))
          (:pkg-install
           (let ((bpath (getf args :bundle-path)))
             (unless (and (stringp bpath) (plusp (length bpath)))
               (%session-error :invalid-args ":pkg-install requires :bundle-path"))
             (pkg-store-install root uid bpath
                                :peer-uid uid
                                :proof (getf args :proof)
                                :activate-p (getf args :activate-p)
                                :set-known-good-p (getf args :set-known-good-p))))
          (:pkg-activate
           (pkg-store-activate root uid (getf args :id) (getf args :version)
                               :set-known-good-p (getf args :set-known-good-p)))
          (:pkg-rollback
           (pkg-store-rollback root uid (getf args :id) :version (getf args :version)))
          (:pkg-mark-unhealthy
           (pkg-store-mark-unhealthy root uid (getf args :id) (getf args :version)))
          (:pkg-remove
           (pkg-store-remove root uid (getf args :id) (getf args :version)
                             :force-p (getf args :force-p)))
          (:pkg-fork
           (pkg-store-fork root uid (or gid uid) (getf args :id) :version (getf args :version))))
      (package-error-condition (c)
        (%session-error :package-error (princ-to-string c)))
      (registry-error (c)
        (%session-error :registry-error (princ-to-string c))))))
