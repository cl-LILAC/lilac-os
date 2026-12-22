;;;; Coordinated multi-architecture release verification and publication.
;;;; Pure-data specs (*read-eval* NIL), fail-closed signature/digest checks,
;;;; offline fixture round trips, and exact host-to-desktop pairing proof.
(in-package #:cl-lblm)

(defun %release-resolve-path (base path)
  (unless (and (stringp path) (plusp (length path)))
    (%reg-error :validate "Expected non-empty path string, got ~S" path))
  (if (char= (char path 0) #\/)
      path
      (format nil "~A/~A" (string-right-trim "/" base) path)))

(defun %release-read-manifest (bundle id manifest-path)
  (cond
    ((and manifest-path (%build-file-p manifest-path))
     (%reg-read-pure-data-string (%reg-read-text-file manifest-path :verify) :verify))
    (t
     (multiple-value-bind (code output)
         (%reg-run "tar" (list "--zstd" "-xOf" bundle (format nil "~A/bundle-manifest.sexp" id))
                   :check nil)
       (unless (and (zerop code) (plusp (length output)))
         (%reg-error :verify "Cannot read ~A/bundle-manifest.sexp from ~A" id bundle))
       (%reg-read-pure-data-string output :verify)))))

(defun %release-target-id (spec slot)
  (ecase slot
    (:desktop (or (getf spec :desktop-id)
                  (%reg-error :validate "Release spec includes a :desktop target without :desktop-id")))
    (:host (or (getf spec :host-id)
               (%reg-error :validate "Release spec includes a :host target without :host-id")))
    (:headless-host (or (getf spec :headless-host-id)
                        (%reg-error :validate "Release spec includes a :headless-host target without :headless-host-id")))))

(defun %release-normalize-abi (arch abi-plist &optional (slot :desktop))
  (let* ((headless-p (eq slot :headless-host))
         (raw (or abi-plist
                  (when (eq arch (detect-host-arch))
                    (let ((h (detect-host-abi)))
                      (if headless-p
                          (list :glibc-min (getf h :glibc))
                          (list :glibc-min (getf h :glibc) :wlroots (getf h :wlroots)))))))
         (glibc (getf raw :glibc-min))
         (wlroots (getf raw :wlroots)))
    (if headless-p
        (progn
          (unless (and (%reg-unique-plist-p raw)
                       (stringp glibc) (plusp (length glibc))
                       (or (null wlroots) (and (stringp wlroots) (plusp (length wlroots)))))
            (%reg-error :validate "Headless target ~A requires (:glibc-min ...) ABI metadata" arch))
          (if wlroots
              (list :glibc-min glibc :wlroots wlroots)
              (list :glibc-min glibc)))
        (progn
          (unless (and (%reg-unique-plist-p raw)
                       (stringp glibc) (plusp (length glibc))
                       (stringp wlroots) (plusp (length wlroots)))
            (%reg-error :validate "Target ~A requires explicit (:glibc-min ... :wlroots ...) ABI metadata" arch))
          (list :glibc-min glibc :wlroots wlroots)))))

(defun %release-host-abi-for-check (arch abi-requires)
  (append (list :arch arch
                :glibc (getf abi-requires :glibc-min))
          (when (getf abi-requires :wlroots)
            (list :wlroots (getf abi-requires :wlroots)))))

(defun %release-validate-spec (spec-path)
  (unless (%build-file-p spec-path)
    (%reg-error :validate "Release spec not found: ~A" spec-path))
  (let* ((true-spec (namestring (truename spec-path)))
         (slash (position #\/ true-spec :from-end t))
         (base-dir (if slash (subseq true-spec 0 slash) "."))
         (raw (%reg-read-pure-data-string (%reg-read-text-file true-spec :validate) :validate)))
    (unless (%reg-unique-plist-p raw)
      (%reg-error :validate "Release spec must be a unique-key plist"))
    (%reg-check-known-keys
     raw '(:format :desktop-id :host-id :headless-host-id :description :host-description
           :headless-host-description :expected-git :preserve-defaults :targets)
     :validate "release spec")
    (unless (eql 1 (getf raw :format))
      (%reg-error :validate "Unsupported release spec :format ~S (expected 1)" (getf raw :format)))
    (let ((desktop-id (getf raw :desktop-id))
          (host-id (getf raw :host-id))
          (headless-host-id (getf raw :headless-host-id))
          (targets (getf raw :targets))
          (seen nil))
      (when desktop-id
        (unless (%slug-p desktop-id)
          (%reg-error :validate "Invalid :desktop-id ~S" desktop-id)))
      (when host-id (%host-id host-id))
      (when headless-host-id (%headless-host-id headless-host-id))
      (unless (and (listp targets) (plusp (length targets)))
        (%reg-error :validate "Release spec requires a non-empty :targets list"))
      (when (and (null desktop-id)
                 (some (lambda (tgt) (member (getf tgt :slot) '(:desktop :host) :test #'eq)) targets))
        (%reg-error :validate "Invalid :desktop-id ~S" desktop-id))
      (dolist (tgt targets)
        (unless (%reg-unique-plist-p tgt)
          (%reg-error :validate "Each target must be a plist"))
        (%reg-check-known-keys tgt '(:arch :slot :bundle :manifest :sums :abi :description)
                               :validate "release target")
        (let ((arch (getf tgt :arch)) (slot (getf tgt :slot)))
          (unless (member arch *registry-allowed-arches* :test #'eq)
            (%reg-error :validate "Unsupported target :arch ~S" arch))
          (unless (member slot '(:desktop :host :headless-host) :test #'eq)
            (%reg-error :validate "Unsupported target :slot ~S (expected :desktop, :host, or :headless-host)" slot))
          (let ((key (cons arch slot)))
            (when (member key seen :test #'equal)
              (%reg-error :validate "Duplicate target (~S ~S)" arch slot))
            (push key seen))))
      ;; Order desktops before hosts so host pairing checks always find the desktop first.
      (let ((ordered (append (remove-if-not (lambda (x) (eq :desktop (getf x :slot))) targets)
                             (remove-if-not (lambda (x) (eq :host (getf x :slot))) targets)
                             (remove-if-not (lambda (x) (eq :headless-host (getf x :slot))) targets))))
        (values (list :base-dir base-dir
                      :desktop-id desktop-id
                      :host-id host-id
                      :headless-host-id headless-host-id
                      :description (getf raw :description)
                      :host-description (getf raw :host-description)
                      :headless-host-description (getf raw :headless-host-description)
                      :expected-git (getf raw :expected-git)
                      :preserve-defaults (getf raw :preserve-defaults)
                      :targets ordered)
                base-dir)))))

(defun %release-verify-sums (sums-path bundle-path digest)
  (unless (%build-file-p sums-path)
    (%reg-error :verify "Missing SHA256SUMS file ~A" sums-path))
  (let* ((leaf (subseq bundle-path (1+ (or (position #\/ bundle-path :from-end t) -1))))
         (want (format nil "~A  ~A" digest leaf))
         (lines (uiop:read-file-lines sums-path)))
    (unless (member want lines :test #'equal)
      (%reg-error :verify "Digest ~A for ~A not found in ~A" digest leaf sums-path))))

(defun %release-check-expected-git (git expected)
  (dolist (pair expected)
    (destructuring-bind (repo sha-prefix) pair
      (let* ((entry (find repo git :key (lambda (r) (getf r :repo)) :test #'equal))
             (actual (and entry (getf entry :sha))))
        (unless (and actual (stringp sha-prefix)
                     (>= (length actual) (length sha-prefix))
                     (string= actual sha-prefix :end1 (length sha-prefix)))
          (%reg-error :verify "Pinned repo ~A expected ~S, manifest recorded ~S"
                      repo sha-prefix actual))))))

(defun %release-load-candidate (spec target)
  (let* ((base (getf spec :base-dir))
         (arch (getf target :arch))
         (slot (getf target :slot))
         (id (%release-target-id spec slot))
         (channel (default-registry-channel slot arch))
         (bundle (%release-resolve-path base (getf target :bundle)))
         (manifest-path (when (getf target :manifest)
                          (%release-resolve-path base (getf target :manifest))))
         (sums-path (when (getf target :sums)
                      (%release-resolve-path base (getf target :sums)))))
    (unless (%build-file-p bundle)
      (%reg-error :verify "Missing candidate archive ~A" bundle))
    (let* ((digest (compute-file-sha256 bundle))
           (manifest (%release-read-manifest bundle id manifest-path))
           (abi (%release-normalize-abi arch (getf target :abi) slot)))
      (when sums-path (%release-verify-sums sums-path bundle digest))
      (let ((git nil) (desc nil))
        (cond
          ((eq slot :host)
           (handler-case (%host-validate-manifest manifest :expected-id id :arch arch)
             (error (e)
               (%reg-error :verify "Host manifest validation failed in ~A: ~A" bundle e)))
           (setf desc (or (getf target :description)
                          (getf spec :host-description)
                          "LILAC hardware host generation")))
          ((eq slot :headless-host)
           (unless (and (eql 2 (getf manifest :format))
                        (equal id (getf manifest :id))
                        (eq arch (getf manifest :arch))
                        (eq slot (getf manifest :slot))
                        (eq :headless (getf manifest :profile))
                        (equal (mapcar #'first (getf manifest :files))
                               (mapcar #'first (%headless-host-files-for-arch arch))))
             (%reg-error :verify "Headless host manifest validation failed in ~A" bundle))
           (setf desc (or (getf target :description)
                          (getf spec :headless-host-description)
                          (getf spec :host-description)
                          "LILAC headless host generation")))
          (t
           (unless (and (eql 1 (getf manifest :format))
                        (equal id (getf manifest :id))
                        (eq arch (getf manifest :arch))
                        (eq slot (getf manifest :slot)))
             (%reg-error :verify "Manifest mismatch for ~A (~S ~S)" bundle arch slot))
           (setf git (%build-git-revs-to-registry-git (getf manifest :git-revs)))
           (when (some (lambda (item) (getf item :dirty-p)) git)
             (%reg-error :verify "Desktop archive ~A was built from dirty sources" bundle))
           (when (getf spec :expected-git)
             (%release-check-expected-git git (getf spec :expected-git)))
           (setf desc (or (getf target :description)
                          (getf spec :description)
                          (getf manifest :description)
                          "Self-contained LILAC Generix desktop generation"))))
        (list :arch arch :slot slot :id id :channel channel
              :bundle bundle :digest digest :abi abi :git git :description desc)))))

(defun %release-fetch-verified-index (provider)
  (multiple-value-bind (entries sig index)
      (list-remote-generations provider :require-signature t)
    (declare (ignore entries))
    (unless (and sig (getf sig :verified) index)
      (%reg-error :verify "Registry index signature verification failed"))
    index))

(defun %release-snapshot-channel-entries (index channels)
  (loop for ch-name in channels
        for ch = (registry-index-find-channel index ch-name)
        when ch
          collect (cons ch-name
                        (loop for e in (getf ch :entries)
                              collect (cons (getf e :id) (getf e :sha256))))))

(defun %release-check-index-invariants (index spec candidates &key allow-existing prior-snapshot)
  (dolist (def (getf spec :preserve-defaults))
    (destructuring-bind (arch slot expected-id) def
      (let* ((ch-name (default-registry-channel slot arch))
             (ch (registry-index-find-channel index ch-name))
             (actual (and ch (getf ch :latest))))
        (unless (equal expected-id actual)
          (%reg-error :verify "Channel ~A default changed: expected ~S, got ~S"
                      ch-name expected-id actual)))))
  (dolist (pair prior-snapshot)
    (let* ((ch-name (car pair))
           (ch (registry-index-find-channel index ch-name)))
      (unless ch (%reg-error :verify "Channel ~A disappeared from index" ch-name))
      (dolist (entry-pair (cdr pair))
        (let ((found (registry-index-find-entry ch (car entry-pair))))
          (unless (and found (equal (cdr entry-pair) (getf found :sha256)))
            (%reg-error :verify "Existing entry ~A/~A digest changed!" ch-name (car entry-pair)))))))
  (unless allow-existing
    (dolist (c candidates)
      (let* ((ch (registry-index-find-channel index (getf c :channel)))
             (existing (and ch (registry-index-find-entry ch (getf c :id)))))
        (when existing
          (%reg-error :verify "Release ID ~A already exists on ~A" (getf c :id) (getf c :channel)))))))

(defun %release-verify-candidate (provider spec candidate desktop-hashes proof-dir)
  (let* ((arch (getf candidate :arch))
         (slot (getf candidate :slot))
         (id (getf candidate :id))
         (ch (getf candidate :channel))
         (plan (plan-generation-pull provider :channel ch :gen-id id
                                     :host-abi (%release-host-abi-for-check arch (getf candidate :abi))
                                     :include-receipt t))
         (receipt (getf plan :receipt))
         (entry (getf plan :entry)))
    (unless (and (getf plan :signature)
                 (getf plan :abi-compatible-p)
                 (eq slot (getf plan :slot))
                 (eq arch (getf plan :arch))
                 (equal (getf candidate :abi) (getf plan :abi-requires))
                 (equal (getf candidate :digest) (getf plan :sha256)))
      (%reg-error :verify "Signed pull plan mismatch for ~A/~A" ch id))
    (cond
      ((eq slot :host)
       (let ((want (list :id (getf spec :desktop-id)
                         :channel (default-registry-channel :desktop arch)
                         :sha256 (gethash arch desktop-hashes))))
         (unless (equal (%host-recommendation entry) want)
           (%reg-error :verify "Host ~A recommendation mismatch: got ~S, expected ~S"
                       id (%host-recommendation entry) want))))
      ((eq slot :headless-host)
       ;; Standalone v2 headless host has no desktop recommendation pin.
       (when (%host-recommendation entry)
         (%reg-error :verify "Headless host ~A unexpectedly carries a desktop recommendation" id)))
      (t
       (unless (equal (getf candidate :git) (getf entry :git))
         (%reg-error :verify "Desktop ~A :git metadata mismatch" id))))
    (when proof-dir
      (let ((dir (format nil "~A/~(~A~)/~A" (string-right-trim "/" proof-dir) arch id)))
        (ensure-directories-exist (format nil "~A/" dir))
        (%reg-write-file-atomic (format nil "~A/index.sexp" dir) (getf receipt :index) :mode #o600)
        (%reg-write-file-atomic (format nil "~A/index.sexp.sig" dir) (getf receipt :signature) :mode #o600)
        (let ((dest (format nil "~A/~A.tar.zst" dir id)))
          (fetch-verified-generation-bundle provider plan dest)
          (unless (equal (getf candidate :digest) (compute-file-sha256 dest))
            (%reg-error :verify "Re-downloaded archive digest mismatch for ~A/~A" ch id)))))
    (list :channel ch :id id :arch arch :slot slot :sha256 (getf candidate :digest) :verified t)))

(defun %release-verify-pairing (index candidates)
  (let ((rows (loop for c in candidates when (eq :desktop (getf c :slot))
                    collect (list :id (getf c :id) :slot :desktop :arch (getf c :arch)
                                  :channel (getf c :channel) :sha256 (getf c :digest))))
        (host-by-arch (make-hash-table :test #'eq)))
    (dolist (c candidates)
      (when (eq :host (getf c :slot))
        (setf (gethash (getf c :arch) host-by-arch) c)))
    (%attach-host-releases rows index)
    (dolist (row rows)
      (let* ((arch (getf row :arch))
             (expected-host (gethash arch host-by-arch))
             (attached (first (getf row :hosts))))
        (if expected-host
            (unless (and attached
                         (equal (getf expected-host :id) (getf attached :id))
                         (equal (getf expected-host :digest) (getf attached :sha256)))
              (%reg-error :verify "Expected host ~A paired with ~A/~A, got ~S"
                          (getf expected-host :id) (getf row :channel) (getf row :id) attached))
            (when attached
              (%reg-error :verify "Unexpected host ~S attached to ~A/~A"
                          attached (getf row :channel) (getf row :id))))))))

(defun %release-run-on-provider (provider mode spec candidates
                                 &key signing-key desktop-lease-id host-lease-id
                                      proof-dir (stream *standard-output*) sexp)
  (let* ((desktop-hashes (make-hash-table :test #'eq))
         (channels (remove-duplicates (mapcar (lambda (c) (getf c :channel)) candidates) :test #'equal))
         (initial-index (%release-fetch-verified-index provider))
         (prior-snapshot (%release-snapshot-channel-entries initial-index channels)))
    (dolist (c candidates)
      (when (eq :desktop (getf c :slot))
        (setf (gethash (getf c :arch) desktop-hashes) (getf c :digest))))
    (dolist (c candidates)
      (when (and (eq :host (getf c :slot)) (null (gethash (getf c :arch) desktop-hashes)))
        (%reg-error :validate "Host target ~A on ~A has no matching desktop target in spec"
                    (getf c :id) (getf c :arch))))
    (%release-check-index-invariants
     initial-index spec candidates :allow-existing (eq mode :verify))
    (unless sexp
      (format stream "PASS preflight: ~D candidate(s), source pins, checksums, defaults and ID availability.~%"
              (length candidates))
      (finish-output stream))
    (when (eq mode :preflight)
      (return-from %release-run-on-provider
        (list :ok t :mode :preflight :targets
              (mapcar (lambda (c) (list :channel (getf c :channel) :id (getf c :id)
                                        :arch (getf c :arch) :slot (getf c :slot)
                                        :sha256 (getf c :digest)))
                      candidates))))
    (when (member mode '(:publish :fixture) :test #'eq)
      (dolist (c candidates)
        (let* ((arch (getf c :arch)) (slot (getf c :slot))
               (ch (getf c :channel)) (id (getf c :id))
               (git (cond
                      ((eq slot :host)
                       (%host-publish-source
                        provider
                        (list :id id :bundle-path (getf c :bundle)
                              :desktop-id (getf spec :desktop-id)
                              :desktop-sha256 (gethash arch desktop-hashes))
                        arch ch))
                      ((eq slot :headless-host)
                       (%headless-host-publish-source
                        (list :id id :bundle-path (getf c :bundle))
                        arch ch))
                      (t (getf c :git))))
               (res (publish-generation-to-registry
                     provider :channel ch :slot slot :arch arch :gen-id id
                     :bundle-path (getf c :bundle) :description (getf c :description)
                     :abi-requires (getf c :abi) :git git
                     :signing-key signing-key
                     :lease-id (if (eq slot :host) host-lease-id desktop-lease-id)
                     :set-latest nil)))
          (unless (and (getf res :signed-p) (equal (getf res :sha256) (getf c :digest)))
            (%reg-error :publish "Registry response mismatch for ~A/~A" ch id))
          (unless sexp
            (format stream "Published ~A ~A (~A)~%" ch id (subseq (getf c :digest) 0 12))
            (finish-output stream)))))
    (let ((verified (loop for c in candidates
                          collect (let ((v (%release-verify-candidate
                                            provider spec c desktop-hashes proof-dir)))
                                    (unless sexp
                                      (format stream "PASS ~A ~A verified signature, ABI, metadata~:[~; and proof bytes~] (~A)~%"
                                              (getf v :channel) (getf v :id) (not (null proof-dir))
                                              (subseq (getf v :sha256) 0 12))
                                      (finish-output stream))
                                    v)))
          (final-index (%release-fetch-verified-index provider)))
      (%release-check-index-invariants
       final-index spec candidates :allow-existing t :prior-snapshot prior-snapshot)
      (%release-verify-pairing final-index candidates)
      (unless sexp
        (format stream "PASS exact host pairing and preserved defaults verified.~%")
        (finish-output stream))
      (list :ok t :mode mode :targets verified))))

(defun run-coordinated-release (mode spec-path &key (registry "herbarium") registries-config
                                                    proof-dir signing-key desktop-lease-id host-lease-id
                                                    (stream *standard-output*) sexp)
  "Validate, fixture-test, publish, or verify a coordinated multi-arch release defined by SPEC-PATH."
  (multiple-value-bind (spec base-dir) (%release-validate-spec spec-path)
    (let ((candidates (mapcar (lambda (tgt) (%release-load-candidate spec tgt))
                              (getf spec :targets))))
      (ecase mode
        (:fixture
         (let* ((tmp (%reg-make-temp-dir "lilac-release-fixture"))
                (key (format nil "~A/key" tmp))
                (dummy (format nil "~A/baseline" tmp)))
           (unwind-protect
                (progn
                  (%reg-run "ssh-keygen" (list "-q" "-t" "ed25519" "-N" "" "-f" key))
                  (%reg-write-file-atomic dummy "synthetic baseline")
                  (let* ((pub (%reg-trim (%reg-read-text-file (concatenate 'string key ".pub") :verify)))
                         (provider (make-local-dir-registry-provider
                                    :root-dir tmp :name "fixture" :trusted-keys (list pub)))
                         (seeded-defaults (or (getf spec :preserve-defaults)
                                              (loop for c in candidates
                                                    when (member (getf c :slot) '(:desktop :headless-host) :test #'eq)
                                                    collect (list (getf c :arch) (getf c :slot)
                                                                  (if (eq (getf c :slot) :headless-host)
                                                                      "headless-host-000"
                                                                      "gen-000"))))))
                    (dolist (def seeded-defaults)
                      (destructuring-bind (arch slot id) def
                        (publish-generation-to-registry
                         provider :bundle-path dummy :signing-key key
                         :channel (default-registry-channel slot arch)
                         :slot slot :arch arch :gen-id id :set-latest t)))
                    (%release-run-on-provider
                     provider :fixture spec candidates
                     :signing-key key
                     :proof-dir (or proof-dir (format nil "~A/test-proof" base-dir))
                     :stream stream :sexp sexp)))
             (%reg-remove-tree tmp))))
        ((:preflight :publish :verify)
         (let ((provider (resolve-registry-provider registry :config-path registries-config)))
           (%release-run-on-provider
            provider mode spec candidates
            :signing-key signing-key
            :desktop-lease-id desktop-lease-id
            :host-lease-id host-lease-id
            :proof-dir (when (member mode '(:publish :verify) :test #'eq)
                         (or proof-dir (format nil "~A/proof" base-dir)))
            :stream stream :sexp sexp)))))))
