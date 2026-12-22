;;;; Unit tests for coordinated multi-arch release validation and fixture round trip.
(in-package #:cl-lblm)

(defvar *release-test-count* 0)

(defmacro check-release (label &body body)
  `(progn
     (assert (progn ,@body) () "Failed release test: ~A" ,label)
     (incf *release-test-count*)
     (format t "PASS ~A~%" ,label)))

(defmacro release-rejected (&body body)
  `(handler-case (progn ,@body nil)
     (error (e) (princ-to-string e))))

;; 1. CLI argument parsing
(check-release "parse-build-cli-args parses release phases and options"
  (let ((opts (parse-build-cli-args
               '("release" "fixture" "--spec" "/tmp/r.sexp" "--proof-dir" "/tmp/p"
                 "--desktop-lease-id" "d-lease-1" "--host-lease-id" "h-lease-2" "--sexp"))))
    (and (eq :release (getf opts :mode))
         (eq :fixture (getf opts :phase))
         (equal "/tmp/r.sexp" (getf opts :spec))
         (equal "/tmp/p" (getf opts :proof-dir))
         (equal "d-lease-1" (getf opts :desktop-lease-id))
         (equal "h-lease-2" (getf opts :host-lease-id))
         (eq t (getf opts :sexp)))))

(check-release "parse-build-cli-args parses --lease-id on publish, desktop and pkg"
  (and (equal "l1" (getf (parse-build-cli-args '("publish" "/tmp/a.tar.zst" "--push" "herbarium" "--id" "gen-018" "--lease-id" "l1")) :lease-id))
       (equal "l2" (getf (parse-build-cli-args '("desktop" "--push" "herbarium" "--lease-id" "l2")) :lease-id))
       (equal "l3" (getf (parse-build-cli-args '("pkg" "--source" "/tmp/s" "--id" "cal" "--version" "1.0.0" "--push" "herbarium" "--lease-id" "l3")) :lease-id))))

(check-release "parse-build-cli-args rejects missing spec and unknown phase"
  (and (eq :error (getf (parse-build-cli-args '("release")) :mode))
       (eq :error (getf (parse-build-cli-args '("release" "bogus" "--spec" "a")) :mode))
       (eq :error (getf (parse-build-cli-args '("release" "preflight")) :mode))))

;; 2. End-to-end synthetic multi-arch (x86_64 desktop + aarch64 desktop + x86_64 host) fixture round trip
(let* ((tmp (%reg-make-temp-dir "lilac-rel-test"))
       (out-x86 (format nil "~A/out/x86_64" tmp))
       (out-arm (format nil "~A/out/aarch64" tmp))
       (host-arch (detect-host-arch))
       (other-arch (if (eq host-arch :x86_64) :aarch64 :x86_64))
       (host-dir (if (eq host-arch :x86_64) out-x86 out-arm))
       (other-dir (if (eq host-arch :x86_64) out-arm out-x86)))
  (unwind-protect
       (flet ((make-desktop-bundle (dir arch id &key (dirty nil) (sha "1111111"))
                (let* ((stage (%reg-make-temp-dir "desk-stage"))
                       (tree (format nil "~A/~A" stage id))
                       (bundle (format nil "~A/~A.tar.zst" dir id)))
                  (unwind-protect
                       (progn
                         (%build-ensure-dir tree #o755)
                         (%reg-write-file-atomic (format nil "~A/generix-desktop" tree) "stub" :mode #o755)
                         (%btrfs-write-sexp-atomic
                          (format nil "~A/bundle-manifest.sexp" tree)
                          (list :format 1 :slot :desktop :id id :executable "generix-desktop"
                                :arch arch :description "Synthetic desktop"
                                :git-revs (list :generix (list :sha sha :branch "HEAD" :dirty-p dirty)
                                                :cl-side2 (list :sha "2222222" :branch "HEAD" :dirty-p nil)
                                                :lilac-os (list :sha "3333333" :branch "HEAD" :dirty-p nil))))
                         (%build-ensure-dir dir #o755)
                         (%build-pack-tar-zst stage id bundle)
                         (let ((sum (compute-file-sha256 bundle)))
                           (values bundle sum)))
                    (%reg-remove-tree stage))))
              (make-host-bundle (dir id)
                (let* ((stage (%reg-make-temp-dir "host-stage"))
                       (tree (format nil "~A/~A" stage id))
                       (bundle (format nil "~A/~A.tar.zst" dir id)))
                  (unwind-protect
                       (progn
                         (%build-ensure-dir tree #o755)
                         (loop for (file kind) in *host-files*
                               do (%reg-write-file-atomic
                                   (format nil "~A/~A" tree (%host-leaf file))
                                   (format nil "payload-~A" (%host-leaf file))
                                   :mode (%host-mode kind)))
                         (%btrfs-write-sexp-atomic
                          (format nil "~A/bundle-manifest.sexp" tree)
                          (%host-manifest id (%host-file-digests tree :flat t)))
                         (%build-ensure-dir dir #o755)
                         (%build-pack-tar-zst stage id bundle)
                         (values bundle (compute-file-sha256 bundle)))
                    (%reg-remove-tree stage)))))
         (multiple-value-bind (d1-path d1-sum) (make-desktop-bundle host-dir host-arch "gen-099")
           (declare (ignore d1-path))
           (multiple-value-bind (d2-path d2-sum) (make-desktop-bundle other-dir other-arch "gen-099")
             (declare (ignore d2-path))
             (multiple-value-bind (h1-path h1-sum) (make-host-bundle host-dir "host-099")
               (declare (ignore h1-path))
               (%reg-write-file-atomic
                (format nil "~A/SHA256SUMS" host-dir)
                (format nil "~A  gen-099.tar.zst~%~A  host-099.tar.zst~%" d1-sum h1-sum))
               (%reg-write-file-atomic
                (format nil "~A/SHA256SUMS" other-dir)
                (format nil "~A  gen-099.tar.zst~%" d2-sum))
               (let ((spec-path (format nil "~A/release-spec.sexp" tmp)))
                 (%btrfs-write-sexp-atomic
                  spec-path
                  (list :format 1
                        :desktop-id "gen-099"
                        :host-id "host-099"
                        :description "Synthetic coordinated release"
                        :host-description "Synthetic hardware host"
                        :expected-git '(("generix" "1111111") ("cl-side2" "2222222") ("lilac-os" "3333333"))
                        :preserve-defaults (list (list host-arch :desktop "gen-004")
                                                 (list other-arch :desktop "gen-001"))
                        :targets
                        (list (list :arch host-arch :slot :desktop
                                    :bundle (format nil "out/~(~A~)/gen-099.tar.zst" host-arch)
                                    :sums (format nil "out/~(~A~)/SHA256SUMS" host-arch)
                                    :abi '(:glibc-min "2.40" :wlroots "0.20"))
                              (list :arch other-arch :slot :desktop
                                    :bundle (format nil "out/~(~A~)/gen-099.tar.zst" other-arch)
                                    :sums (format nil "out/~(~A~)/SHA256SUMS" other-arch)
                                    :abi '(:glibc-min "2.43" :wlroots "0.20"))
                              (list :arch host-arch :slot :host
                                    :bundle (format nil "out/~(~A~)/host-099.tar.zst" host-arch)
                                    :sums (format nil "out/~(~A~)/SHA256SUMS" host-arch)
                                    :abi '(:glibc-min "2.40" :wlroots "0.20")))))
                 (let ((res (run-coordinated-release :fixture spec-path
                                                     :proof-dir (format nil "~A/proof" tmp)
                                                     :stream (make-broadcast-stream))))
                   (check-release "Fixture round trip publishes, verifies pairing and preserves defaults"
                     (and (eq t (getf res :ok))
                          (= 3 (length (getf res :targets)))
                          (%build-file-p (format nil "~A/proof/~(~A~)/gen-099/gen-099.tar.zst" tmp host-arch))
                          (%build-file-p (format nil "~A/proof/~(~A~)/host-099/index.sexp.sig" tmp host-arch))
                          (%build-file-p (format nil "~A/proof/~(~A~)/gen-099/gen-099.tar.zst" tmp other-arch)))))
                 ;; Reject wrong expected-git pin
                 (let ((bad-pin (format nil "~A/bad-pin.sexp" tmp)))
                   (%btrfs-write-sexp-atomic
                    bad-pin
                    (list :format 1 :desktop-id "gen-099"
                          :expected-git '(("generix" "deadbee"))
                          :targets (list (list :arch host-arch :slot :desktop
                                               :bundle (format nil "out/~(~A~)/gen-099.tar.zst" host-arch)
                                               :abi '(:glibc-min "2.40" :wlroots "0.20")))))
                   (check-release "Rejects candidate with mismatched pinned git SHA"
                     (search "expected" (release-rejected (run-coordinated-release :fixture bad-pin)))))
                 ;; Reject dirty desktop source
                 (multiple-value-bind (dirty-path dirty-sum)
                     (make-desktop-bundle (format nil "~A/dirty" tmp) host-arch "gen-098" :dirty t)
                   (declare (ignore dirty-path dirty-sum))
                   (let ((dirty-spec (format nil "~A/dirty-spec.sexp" tmp)))
                     (%btrfs-write-sexp-atomic
                      dirty-spec
                      (list :format 1 :desktop-id "gen-098"
                            :targets (list (list :arch host-arch :slot :desktop
                                                 :bundle "dirty/gen-098.tar.zst"
                                                 :abi '(:glibc-min "2.40" :wlroots "0.20")))))
                     (check-release "Rejects desktop built from dirty sources"
                       (search "dirty" (release-rejected (run-coordinated-release :fixture dirty-spec))))))
                 ;; Format 2 host bundle with matched glish pair passes coordinated release fixture
                 (let* ((v2-stage (%reg-make-temp-dir "host-v2-stage"))
                        (v2-tree (format nil "~A/host-098" v2-stage))
                        (v2-bundle (format nil "~A/host-098.tar.zst" host-dir))
                        (v2-table (append (%host-files-for-arch host-arch) *host-v2-glish-files*)))
                   (unwind-protect
                        (progn
                          (loop for (file kind) in v2-table
                                for p = (%host-payload-path v2-tree file 2)
                                do (ensure-directories-exist p)
                                   (%reg-write-file-atomic p (format nil "v2-~A" file) :mode (%host-mode kind)))
                          (%btrfs-write-sexp-atomic
                           (format nil "~A/bundle-manifest.sexp" v2-tree)
                           (%host-manifest "host-098"
                                           (%host-file-digests (format nil "~A/files" v2-tree)
                                                               :arch host-arch :table v2-table)
                                           host-arch 2))
                          (%build-pack-tar-zst v2-stage "host-098" v2-bundle)
                          (let* ((v2-sum (compute-file-sha256 v2-bundle))
                                 (v2-spec (format nil "~A/v2-spec.sexp" tmp)))
                            (%reg-write-file-atomic
                             (format nil "~A/SHA256SUMS" host-dir)
                             (format nil "~A  gen-099.tar.zst~%~A  host-098.tar.zst~%" d1-sum v2-sum))
                            (%btrfs-write-sexp-atomic
                             v2-spec
                             (list :format 1
                                   :desktop-id "gen-099"
                                   :host-id "host-098"
                                   :targets
                                   (list (list :arch host-arch :slot :desktop
                                               :bundle (format nil "out/~(~A~)/gen-099.tar.zst" host-arch)
                                               :sums (format nil "out/~(~A~)/SHA256SUMS" host-arch)
                                               :abi '(:glibc-min "2.40" :wlroots "0.20"))
                                         (list :arch host-arch :slot :host
                                               :bundle (format nil "out/~(~A~)/host-098.tar.zst" host-arch)
                                               :sums (format nil "out/~(~A~)/SHA256SUMS" host-arch)
                                               :abi '(:glibc-min "2.40" :wlroots "0.20")))))
                            (let ((res (run-coordinated-release :fixture v2-spec
                                                                :stream (make-broadcast-stream))))
                              (check-release "Fixture round trip accepts and pairs format 2 host bundle with glish"
                                (and (eq t (getf res :ok)) (= 2 (length (getf res :targets))))))))
                     (%reg-remove-tree v2-stage))))))))
    (%reg-remove-tree tmp)))

;; 3. Standalone v2 headless-host release fixture round trip (no :desktop-id, no :wlroots)
(let* ((tmp (%reg-make-temp-dir "lilac-headless-rel-test"))
       (out-x86 (format nil "~A/out/x86_64" tmp))
       (stage (%reg-make-temp-dir "headless-stage"))
       (id "headless-host-099")
       (tree (format nil "~A/~A" stage id))
       (bundle (format nil "~A/~A.tar.zst" out-x86 id)))
  (unwind-protect
       (progn
         (loop for (file kind) in *headless-host-files-x86-64*
               for dst = (format nil "~A/~A" tree file)
               do (ensure-directories-exist (sb-ext:parse-native-namestring dst))
                  (%reg-write-file-atomic dst (format nil "v2-~A" file) :mode (%host-mode kind)))
         (%btrfs-write-sexp-atomic
          (format nil "~A/bundle-manifest.sexp" tree)
          (%headless-host-manifest id (%headless-host-file-digests tree :arch :x86_64) :x86_64))
         (%build-ensure-dir out-x86 #o755)
         (%build-pack-tar-zst stage id bundle)
         (let ((sum (compute-file-sha256 bundle))
               (spec-path (format nil "~A/headless-release-spec.sexp" tmp)))
           (%reg-write-file-atomic (format nil "~A/SHA256SUMS" out-x86)
                                   (format nil "~A  ~A.tar.zst~%" sum id))
           (%btrfs-write-sexp-atomic
            spec-path
            (list :format 1
                  :headless-host-id id
                  :headless-host-description "Synthetic standalone headless host"
                  :targets
                  (list (list :arch :x86_64 :slot :headless-host
                              :bundle (format nil "out/x86_64/~A.tar.zst" id)
                              :sums "out/x86_64/SHA256SUMS"
                              :abi '(:glibc-min "2.40")))))
           (let ((res (run-coordinated-release :fixture spec-path
                                               :proof-dir (format nil "~A/proof" tmp)
                                               :stream (make-broadcast-stream))))
             (check-release "Standalone headless-host v2 fixture publishes and verifies without :desktop-id or :wlroots"
               (and (eq t (getf res :ok))
                    (= 1 (length (getf res :targets)))
                    (eq :headless-host (getf (first (getf res :targets)) :slot))
                    (%build-file-p (format nil "~A/proof/x86_64/~A/~A.tar.zst" tmp id id))
                    (%build-file-p (format nil "~A/proof/x86_64/~A/index.sexp.sig" tmp id)))))))
    (%reg-remove-tree stage)
    (%reg-remove-tree tmp)))

(format t "~D coordinated release checks passed~%" *release-test-count*)
