(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Client Helpers & `lilac-ctl pkg` CLI
;;; ---------------------------------------------------------------------------

(defun %pkg-client-rpc (backend op &optional args packages-root)
  "Dispatch a package store operation either directly against PACKAGES-ROOT (dev/offline mode)
or via hostd RPC."
  (if packages-root
      (let ((uid (sb-posix:getuid))
            (gid (sb-posix:getgid)))
        (ecase op
          (:pkg-status (pkg-store-status packages-root uid))
          (:pkg-install (pkg-store-install packages-root uid (getf args :bundle-path)
                                           :proof (getf args :proof)
                                           :activate-p (getf args :activate-p)
                                           :set-known-good-p (getf args :set-known-good-p)
                                           :registries-config (getf args :registries-config)))
          (:pkg-activate (pkg-store-activate packages-root uid (getf args :id) (getf args :version)
                                             :set-known-good-p (getf args :set-known-good-p)))
          (:pkg-rollback (pkg-store-rollback packages-root uid (getf args :id) :version (getf args :version)))
          (:pkg-mark-unhealthy (pkg-store-mark-unhealthy packages-root uid (getf args :id) (getf args :version)))
          (:pkg-remove (pkg-store-remove packages-root uid (getf args :id) (getf args :version)
                                         :force-p (getf args :force-p)))
          (:pkg-fork (pkg-store-fork packages-root uid gid (getf args :id) :version (getf args :version)))))
      (%world-rpc backend op args)))

(defun %pkg-write-receipt (dest plan)
  (let ((receipt (getf plan :receipt)))
    (when receipt
      (%reg-write-file-atomic (concatenate 'string dest ".index.sexp")
                              (getf receipt :index) :mode #o600)
      (%reg-write-file-atomic (concatenate 'string dest ".index.sexp.sig")
                              (getf receipt :signature) :mode #o600)
      (list :type :registry
            :registry (getf plan :registry)
            :channel (getf plan :channel)
            :id (getf plan :id)))))

(defun pull-package (backend provider pkg-id &key version channel activate-p set-known-good-p
                                                  packages-root registries-config
                                                  (require-signature t))
  "Fetch, verify, and seal a signed Tier 2 package from PROVIDER into the user's package store."
  (unless (%pkg-valid-id-p pkg-id)
    (%pkg-error :pull "Invalid package id ~S" pkg-id))
  (let* ((eff-channel (or channel (format nil "pkg/~A" pkg-id)))
         (eff-entry-id (when version (%pkg-entry-id pkg-id version)))
         (plan (plan-package-pull provider
                                  :channel eff-channel
                                  :entry-id eff-entry-id
                                  :require-signature require-signature
                                  :include-receipt t))
         (tmp-dir (%reg-make-temp-dir "lilac-pkg-pull"))
         (dest (format nil "~A/~A.tar.zst" tmp-dir (getf plan :id))))
    (unwind-protect
         (progn
           (fetch-verified-package-bundle provider plan dest)
           (let ((proof (%pkg-write-receipt dest plan)))
             (%pkg-client-rpc backend :pkg-install
                              (list :bundle-path dest
                                    :proof proof
                                    :activate-p activate-p
                                    :set-known-good-p set-known-good-p
                                    :registries-config registries-config)
                              packages-root)))
      (%reg-remove-tree tmp-dir))))

(defparameter *pkg-commands*
  '((:status 0 0 :packages-root)
    (:list 0 0 :packages-root)
    (:remote-list 0 0 :registry :registries-config :channel :no-verify)
    (:pull 1 1 :version :channel :registry :registries-config :activate :known-good :no-verify :packages-root)
    (:install 1 1 :activate :known-good :packages-root)
    (:activate 2 2 :known-good :packages-root)
    (:rollback 1 2 :packages-root)
    (:mark-unhealthy 2 2 :packages-root)
    (:remove 2 2 :force :packages-root)
    (:verify 1 2 :packages-root)
    (:fork 1 2 :packages-root)))

(defun %ctl-parse-pkg (rest base)
  (multiple-value-bind (args opts) (%ctl-extract-trailing-sexp rest base)
    (let* ((cmd (pop args))
           (spec (and cmd (find cmd *pkg-commands* :test #'string-equal :key #'car)))
           (sub (first spec))
           (values nil)
           (positional nil))
      (flet ((fail (message &rest params)
               (return-from %ctl-parse-pkg (apply #'%ctl-parse-error opts message params))))
        (unless spec
          (fail "Expected pkg ~{~(~A~)~^|~}" (mapcar #'car *pkg-commands*)))
        (loop while args for s = (pop args) do
          (if (and (plusp (length s)) (char= (char s 0) #\-))
              (let ((key (and (> (length s) 2) (string= s "--" :end1 2)
                              (find (subseq s 2) (cdddr spec) :test #'string-equal))))
                (unless key (fail "Unknown pkg ~A option ~A" cmd s))
                (when (getf values key) (fail "Repeated option ~A" s))
                (setf (getf values key)
                      (cond
                        ((member key '(:activate :known-good :force :no-verify)) t)
                        ((or (null args) (zerop (length (first args)))
                             (eql (search "--" (first args)) 0))
                         (fail "Expected a value after ~A" s))
                        (t (pop args)))))
              (push s positional)))
        (setf positional (nreverse positional))
        (unless (<= (second spec) (length positional) (third spec))
          (fail "Invalid argument count for pkg ~A" cmd))
        (case sub
          (:install (setf (getf values :bundle-path) (first positional)))
          (:pull (setf (getf values :id) (first positional)))
          ((:activate :mark-unhealthy :remove)
           (setf (getf values :id) (first positional)
                 (getf values :version) (second positional)))
          ((:rollback :verify :fork)
           (setf (getf values :id) (first positional))
           (when (second positional)
             (setf (getf values :version) (second positional)))))
        (append opts (list :command :pkg :subcommand sub) values)))))

(defun %ctl-execute-pkg (backend options)
  (let ((sub (getf options :subcommand))
        (id (getf options :id))
        (ver (getf options :version))
        (proot (getf options :packages-root)))
    (flet ((provider ()
             (resolve-registry-provider (getf options :registry)
                                        :config-path (getf options :registries-config))))
      (ecase sub
        (:status
         (%pkg-client-rpc backend :pkg-status nil proot))
        (:list
         (getf (%pkg-client-rpc backend :pkg-status nil proot) :packages))
        (:remote-list
         (multiple-value-bind (rows sig)
             (list-remote-packages (provider)
                                   :channel (getf options :channel)
                                   :require-signature (not (getf options :no-verify)))
           (list :verified (and sig (getf sig :verified) t)
                 :count (length rows)
                 :packages rows)))
        (:pull
         (pull-package backend (provider) id
                       :version ver
                       :channel (getf options :channel)
                       :activate-p (getf options :activate)
                       :set-known-good-p (getf options :known-good)
                       :packages-root proot
                       :registries-config (getf options :registries-config)
                       :require-signature (not (getf options :no-verify))))
        (:install
         (%pkg-client-rpc backend :pkg-install
                          (list :bundle-path (getf options :bundle-path)
                                :activate-p (getf options :activate)
                                :set-known-good-p (getf options :known-good))
                          proot))
        (:activate
         (%pkg-client-rpc backend :pkg-activate
                          (list :id id
                                :version (if (string-equal ver "base") :base ver)
                                :set-known-good-p (getf options :known-good))
                          proot))
        (:rollback
         (%pkg-client-rpc backend :pkg-rollback
                          (list :id id
                                :version (when ver
                                           (if (string-equal ver "base") :base ver)))
                          proot))
        (:mark-unhealthy
         (%pkg-client-rpc backend :pkg-mark-unhealthy
                          (list :id id :version ver)
                          proot))
        (:remove
         (%pkg-client-rpc backend :pkg-remove
                          (list :id id :version ver :force-p (getf options :force))
                          proot))
        (:verify
         (let* ((st (%pkg-client-rpc backend :pkg-status nil proot))
                (pkg (find id (getf st :packages) :key (lambda (p) (getf p :id)) :test #'string=)))
           (unless pkg (%pkg-error :verify "Package ~A is not installed" id))
           (let* ((eff-ver (or ver
                               (and (stringp (getf pkg :active)) (getf pkg :active))
                               (getf (first (getf pkg :installed)) :version)))
                  (entry (and eff-ver (find eff-ver (getf pkg :installed)
                                            :key (lambda (v) (getf v :version)) :test #'string=))))
             (unless entry (%pkg-error :verify "Version ~A of ~A is not installed" (or eff-ver "<active>") id))
             (verify-installed-package (getf entry :path)))))
        (:fork
         (%pkg-client-rpc backend :pkg-fork
                          (list :id id :version ver)
                          proot))))))

(defun %ctl-print-pkg (sub result stream)
  (ecase sub
    (:status
     (format stream "Packages root: ~A (~(~A~))~%"
             (getf result :packages-root) (getf result :storage))
     (%ctl-print-pkg :list (getf result :packages) stream))
    (:list
     (if (null result)
         (format stream "No live packages installed.~%")
         (%ctl-print-table stream '("PACKAGE" "ACTIVE" "KNOWN-GOOD" "PREVIOUS" "INSTALLED")
                           (loop for p in result
                                 collect (list (getf p :id)
                                               (%ctl-str (getf p :active) "base")
                                               (%ctl-str (getf p :known-good))
                                               (%ctl-str (getf p :previous))
                                               (format nil "~{~A~^, ~}"
                                                       (mapcar (lambda (v) (getf v :version))
                                                               (getf p :installed))))))))
    (:remote-list
     (let ((rows (getf result :packages)))
       (if (null rows)
           (format stream "No remote packages available.~%")
           (%ctl-print-table stream '("CHANNEL" "ID" "ARCH" "LATEST" "SIZE" "DESCRIPTION")
                             (loop for r in rows
                                   collect (list (getf r :channel)
                                                 (getf r :id)
                                                 (string-downcase (symbol-name (getf r :arch)))
                                                 (if (getf r :latest-p) "yes" "")
                                                 (format nil "~D B" (getf r :size-bytes))
                                                 (or (getf r :description) "")))))))
    ((:pull :install :activate :rollback :mark-unhealthy)
     (format stream "~A  active=~A  known-good=~A~%"
             (getf result :id)
             (%ctl-str (getf result :active) "base")
             (%ctl-str (getf result :known-good))))
    (:remove
     (format stream "Removed ~A ~A (~D versions remaining)~%"
             (getf result :id) (getf result :version) (getf result :remaining)))
    (:verify
     (format stream "~A ~A  ~(~A~)  ~A~%"
             (getf result :id) (getf result :version)
             (getf result :integrity) (getf result :tree-sha256)))
    (:fork
     (format stream "~A~%" (getf result :path)))))
