;;;; Unit & integration tests for ADR-013 Slice 2:
;;;;   - Pure-data *read-eval* NIL parsers & schema validators (registries.sexp, index.sexp)
;;;;   - Real OpenSSH Ed25519 sign/verify (ssh-keygen -Y) & fail-closed guarantees
;;;;   - Host ABI compatibility preflight (version>=, check-generation-abi)
;;;;   - Pluggable CLOS providers (:local-dir, :ssh URL validation, :http read-only)
;;;;   - End-to-end signed publish -> plan-pull -> fetch-verified round-trip + tamper rejection

(defpackage #:cl-lblm-registry-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-registry-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defun check (label condition)
  (if condition
      (progn (incf *pass*) (format t "  [PASS] ~A~%" label))
      (progn (incf *fail*) (format t "  [FAIL] ~A~%" label))))

(defmacro signals-stage (expected-stage form)
  `(handler-case (progn ,form nil)
     (registry-error (e)
       (or (null ,expected-stage)
           (eq (registry-error-stage e) ,expected-stage)))))

(defun %write-text (path content)
  (ensure-directories-exist (sb-ext:parse-native-namestring path))
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string content out))
  path)

(defun %read-text (path)
  (with-open-file (in path :direction :input :external-format :utf-8)
    (let ((s (make-string-output-stream)))
      (loop for line = (read-line in nil nil)
            while line
            do (write-string line s)
               (write-char #\Newline s))
      (get-output-stream-string s))))

(defun %gen-ed25519-keypair (path comment)
  (let ((proc (sb-ext:run-program "/usr/bin/ssh-keygen"
                                  (list "-q" "-t" "ed25519" "-N" "" "-C" comment "-f" path)
                                  :output :stream :error :stream :wait t)))
    (unless (zerop (sb-ext:process-exit-code proc))
      (error "ssh-keygen failed generating ~A" path))
    (values path
            (string-trim '(#\Space #\Tab #\Newline #\Return)
                         (%read-text (format nil "~A.pub" path))))))

(defun run-registry-tests ()
  (format t "~&Running ADR-013 Slice 2 signed generation registry tests...~%")
  (let* ((pid (sb-posix:getpid))
         (tmp (format nil "/tmp/lilac-registry-test-~D" pid))
         (reg-dir (format nil "~A/registry" tmp))
         (bundle1 (format nil "~A/gen-001.tar.zst" tmp))
         (bundle2 (format nil "~A/gen-002.tar.zst" tmp))
         (pull-dest (format nil "~A/pulled/gen-001.tar.zst" tmp))
         (pull-bad (format nil "~A/pulled/tampered.tar.zst" tmp))
         (cfg-path (format nil "~A/registries.sexp" tmp)))
    (unwind-protect
         (progn
           (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" tmp)))
           (multiple-value-bind (trusted-priv trusted-pub)
               (%gen-ed25519-keypair (format nil "~A/trusted_ed25519" tmp) "builder@lilac")
             (multiple-value-bind (other-priv other-pub)
                 (%gen-ed25519-keypair (format nil "~A/other_ed25519" tmp) "attacker@lilac")
               (declare (ignore other-pub))

               ;; 1. Pure-data reader security & registries.sexp validation
               (check "reject #. read-eval in registries.sexp"
                      (signals-stage :config
                                     (read-registries-config-string
                                      "(:version #.(+ 0 1) :registries nil)")))
               (check "reject quote macro in registries.sexp"
                      (signals-stage :config
                                     (read-registries-config-string
                                      "(:version 1 :registries 'nil)")))
               (check "reject package-qualified symbol in registries.sexp"
                      (signals-stage :config
                                     (read-registries-config-string
                                      "(:version 1 :registries cl:nil)")))
               (check "reject bare non-boolean symbol in registries.sexp"
                      (signals-stage :config
                                     (read-registries-config-string
                                      "(:version 1 :registries bogus)")))
               (check "reject trailing extra form in registries.sexp"
                      (signals-stage :config
                                     (read-registries-config-string
                                      "(:version 1 :registries nil) (:extra 1)")))
               (check "accept comments & '#' inside strings"
                      (let ((cfg (read-registries-config-string
                                  (format nil ";; comment with #.(boom)~%(:version 1 :registries ((:name \"lan\" :kind :local-dir :url \"/srv/reg#1\" :trusted-keys (~S) :priority 10 :enabled t)))"
                                          trusted-pub))))
                        (and (= (getf cfg :version) 1)
                             (= (length (getf cfg :registries)) 1)
                             (string= (getf (first (getf cfg :registries)) :name) "lan"))))

               ;; 2. SSH URL validation & HTTP read-only checks
               (let ((parsed (parse-ssh-registry-url "ssh://swatson@chungus2.watson.lan:2222/srv/lilac-registry/")))
                 (check "parse-ssh-registry-url extracts user/host/port/path"
                        (and (string= (getf parsed :user) "swatson")
                             (string= (getf parsed :host) "chungus2.watson.lan")
                             (= (getf parsed :port) 2222)
                             (string= (getf parsed :path) "/srv/lilac-registry"))))
               (check "parse-ssh-registry-url rejects shell metacharacters"
                      (signals-stage :config
                                     (parse-ssh-registry-url "ssh://host/srv/reg;rm")))
               (check "parse-ssh-registry-url rejects path traversal"
                      (signals-stage :config
                                     (parse-ssh-registry-url "ssh://host/srv/../etc")))
               (check "parse-ssh-registry-url rejects invalid port"
                      (signals-stage :config
                                     (parse-ssh-registry-url "ssh://host:99999/srv/reg")))
               (check "http provider rejects publish as read-only"
                      (let ((hp (make-http-registry-provider :name "mirror"
                                                             :url "https://example.invalid/reg"
                                                             :trusted-keys (list trusted-pub))))
                        (signals-stage :publish
                                       (registry-publish-bundle hp
                                                                :blob-path bundle1
                                                                :blob-rel-path "blobs/test.tar.zst"
                                                                :index-text "()"
                                                                :sig-text nil))))

               ;; 3. Index schema validation & security checks
               (let ((sha-ok "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
                 (check "reject blob path traversal in index.sexp"
                        (signals-stage :index
                                       (validate-registry-index
                                        (list :version 1 :registry "lan" :updated-at 1
                                              :channels (list (list :name "desktop/main"
                                                                    :slot :desktop :arch :x86_64
                                                                    :latest "gen-001"
                                                                    :entries (list (list :id "gen-001"
                                                                                         :created-at 1
                                                                                         :blob "blobs/../evil.tar.zst"
                                                                                         :sha256 sha-ok
                                                                                         :size-bytes 10))))))))
                 (check "reject uppercase or short sha256 in index.sexp"
                        (signals-stage :index
                                       (validate-registry-index
                                        (list :version 1 :registry "lan" :updated-at 1
                                              :channels (list (list :name "desktop/main"
                                                                    :slot :desktop :arch :x86_64
                                                                    :latest "gen-001"
                                                                    :entries (list (list :id "gen-001"
                                                                                         :created-at 1
                                                                                         :blob "blobs/a.tar.zst"
                                                                                         :sha256 "DEADBEEF"
                                                                                         :size-bytes 10))))))))
                 (check "reject dangling :latest in index.sexp"
                        (signals-stage :index
                                       (validate-registry-index
                                        (list :version 1 :registry "lan" :updated-at 1
                                              :channels (list (list :name "desktop/main"
                                                                    :slot :desktop :arch :x86_64
                                                                    :latest "gen-999"
                                                                    :entries nil)))))))

               ;; 4. ABI version comparison & preflight checks
               (check "version>= handles multi-digit minor versions (2.10 >= 2.9)"
                      (and (version>= "2.10" "2.9")
                           (not (version>= "2.9" "2.10"))
                           (version>= "2.44" "2.41")
                           (version>= "0.20.1" "0.20")
                           (not (version>= "2.40" "2.41"))
                           (not (version>= "bad" "2.41"))))
               (let ((host-abi '(:arch :x86_64 :glibc "2.44" :wlroots "0.20")))
                 (multiple-value-bind (ok reasons)
                     (check-generation-abi '(:abi-requires (:glibc-min "2.41" :wlroots "0.20"))
                                           :host-abi host-abi :entry-arch :x86_64)
                   (check "check-generation-abi passes compatible bundle"
                          (and ok (null reasons))))
                 (multiple-value-bind (ok reasons)
                     (check-generation-abi '(:abi-requires (:glibc-min "2.45" :wlroots "0.18"))
                                           :host-abi host-abi :entry-arch :aarch64)
                   (check "check-generation-abi reports all 3 incompatibilities"
                          (and (not ok) (= (length reasons) 3)))))
               (let ((live-abi (detect-host-abi)))
                 (check "detect-host-abi detects valid arch & glibc on live host"
                        (and (member (getf live-abi :arch) *registry-allowed-arches*)
                             (stringp (getf live-abi :glibc)))))

               ;; 5. Real Ed25519 sign/verify + fail-closed checks
               (let* ((idx-file (format nil "~A/standalone-index.sexp" tmp))
                      (sig-file (format nil "~A/standalone-index.sexp.sig" tmp))
                      (other-sig (format nil "~A/other.sig" tmp))
                      (idx (empty-registry-index :registry "lan" :updated-at 1797400000)))
                 (write-registry-index idx idx-file)
                 (sign-registry-index-file idx-file trusted-priv :output-sig-path sig-file)
                 (let ((res (verify-registry-index-signature idx-file sig-file (list trusted-pub))))
                   (check "Ed25519 sign/verify round-trip succeeds"
                          (and (getf res :verified)
                               (stringp (getf res :principal)))))
                 (check "fail-closed when trusted-keys is empty"
                        (signals-stage :verify
                                       (verify-registry-index-signature idx-file sig-file nil)))
                 (check "fail-closed when signature file is missing"
                        (signals-stage :verify
                                       (verify-registry-index-signature idx-file
                                                                        (format nil "~A/no-such.sig" tmp)
                                                                        (list trusted-pub))))
                 (check "fail-closed when signed with untrusted Ed25519 key"
                        (progn
                          (sign-registry-index-file idx-file other-priv :output-sig-path other-sig)
                          (signals-stage :verify
                                         (verify-registry-index-signature idx-file other-sig (list trusted-pub)))))
                 (check "fail-closed when verifying under wrong namespace"
                        (signals-stage :verify
                                       (verify-registry-index-signature idx-file sig-file (list trusted-pub)
                                                                        :namespace "wrong-namespace")))
                 (check "fail-closed when index.sexp is tampered after signing"
                        (let ((tampered (format nil "~A/tampered-index.sexp" tmp)))
                          (%write-text tampered (concatenate 'string (%read-text idx-file) " "))
                          (signals-stage :verify
                                         (verify-registry-index-signature tampered sig-file (list trusted-pub))))))

               ;; 6. End-to-end signed publish -> plan-pull -> fetch-verified round-trip
               (%write-text bundle1 "fake-zstd-generation-bundle-payload-001")
               (%write-text bundle2 "fake-zstd-generation-bundle-payload-002-newer")
               (let* ((provider (make-local-dir-registry-provider
                                 :name "lan"
                                 :root-dir reg-dir
                                 :trusted-keys (list trusted-pub)
                                 :priority 10))
                      (events nil)
                      (host-abi '(:arch :x86_64 :glibc "2.44" :wlroots "0.20"))
                      (pub1 (publish-generation-to-registry
                             provider
                             :bundle-path bundle1
                             :channel "desktop/main"
                             :slot :desktop
                             :arch :x86_64
                             :gen-id "gen-001"
                             :description "Initial desktop bundle"
                             :abi-requires '(:glibc-min "2.41" :wlroots "0.20")
                             :git '((:repo "generix" :sha "f9fe64c" :dirty-p nil))
                             :signing-key trusted-priv
                             :on-progress (lambda (ev) (push ev events)))))
                 (check "publish-generation-to-registry creates signed index & blob"
                        (and (getf pub1 :signed-p)
                             (string= (getf pub1 :id) "gen-001")
                             (>= (length events) 5)
                             (probe-file (format nil "~A/index.sexp" reg-dir))
                             (probe-file (format nil "~A/index.sexp.sig" reg-dir))
                             (probe-file (format nil "~A/~A" reg-dir (getf pub1 :blob)))))

                 (let ((plan (plan-generation-pull provider
                                                   :channel "desktop/main"
                                                   :host-abi host-abi)))
                   (check "plan-generation-pull verifies signature & ABI compatibility"
                          (and (string= (getf plan :id) "gen-001")
                               (eq (getf plan :slot) :desktop)
                               (getf plan :abi-compatible-p)
                               (getf (getf plan :signature) :verified)))

                   (fetch-verified-generation-bundle provider plan pull-dest)
                   (check "fetch-verified-generation-bundle downloads & verifies exact content"
                          (and (probe-file pull-dest)
                               (verify-file-sha256 pull-dest (getf plan :sha256))
                               (string= (string-right-trim '(#\Newline) (%read-text pull-dest))
                                        "fake-zstd-generation-bundle-payload-001"))))

                 ;; ABI incompatibility refusal + explicit override
                 (check "plan-generation-pull refuses incompatible host ABI"
                        (signals-stage :abi
                                       (plan-generation-pull provider
                                                             :channel "desktop/main"
                                                             :host-abi '(:arch :x86_64 :glibc "2.44" :wlroots "0.19"))))
                 (let ((plan-override (plan-generation-pull provider
                                                            :channel "desktop/main"
                                                            :host-abi '(:arch :x86_64 :glibc "2.44" :wlroots "0.19")
                                                            :allow-abi-mismatch t)))
                   (check "plan-generation-pull :allow-abi-mismatch returns reasons"
                          (and (not (getf plan-override :abi-compatible-p))
                               (= (length (getf plan-override :abi-reasons)) 1))))

                 ;; Publish gen-002 -> :latest moves to gen-002, gen-001 still addressable
                 (publish-generation-to-registry
                  provider
                  :bundle-path bundle2
                  :channel "desktop/main"
                  :slot :desktop
                  :arch :x86_64
                  :gen-id "gen-002"
                  :description "Updated desktop bundle"
                  :abi-requires '(:glibc-min "2.41" :wlroots "0.20")
                  :signing-key trusted-priv)
                 (let ((plan-latest (plan-generation-pull provider :channel "desktop/main" :host-abi host-abi))
                       (plan-pinned (plan-generation-pull provider :channel "desktop/main" :gen-id "gen-001" :host-abi host-abi)))
                   (check "second publish advances :latest while preserving prior generation"
                          (and (string= (getf plan-latest :id) "gen-002")
                               (string= (getf plan-pinned :id) "gen-001"))))

                 ;; Tampered blob on disk fails SHA-256 verification and leaves no corrupt dest
                 (let* ((plan2 (plan-generation-pull provider :channel "desktop/main" :host-abi host-abi))
                        (blob-file (format nil "~A/~A" reg-dir (getf plan2 :blob))))
                   (%write-text blob-file "CORRUPTED-PAYLOAD-SAME-LENGTH-OR-DIFFERENT!!")
                   (check "fetch-verified-generation-bundle rejects tampered blob & leaves no dest"
                          (and (signals-stage :verify
                                              (fetch-verified-generation-bundle provider plan2 pull-bad))
                               (null (probe-file pull-bad)))))

                 ;; Unsigned registry fails closed by default
                 (sb-posix:unlink (format nil "~A/index.sexp.sig" reg-dir))
                 (check "plan-generation-pull fails closed when index.sexp.sig is missing"
                        (signals-stage :verify
                                       (plan-generation-pull provider :channel "desktop/main" :host-abi host-abi)))
                 (check "plan-generation-pull succeeds when :require-signature nil explicitly set"
                        (let ((plan-unsigned (plan-generation-pull provider
                                                                   :channel "desktop/main"
                                                                   :host-abi host-abi
                                                                   :require-signature nil)))
                          (and (string= (getf plan-unsigned :id) "gen-002")
                               (null (getf plan-unsigned :signature)))))

                 ;; 7. registries.sexp file loader + priority sorting + disabled filtering
                 (%write-text
                  cfg-path
                  (format nil "(:version 1~% :registries~% ((:name \"mirror\" :kind :http :url \"https://mirror.example/reg\" :trusted-keys (~S) :priority 50 :enabled t)~%  (:name \"disabled-reg\" :kind :local-dir :url ~S :trusted-keys (~S) :priority 1 :enabled nil)~%  (:name \"lan\" :kind :local-dir :url ~S :trusted-keys (~S) :priority 10 :enabled t)))~%"
                          trusted-pub reg-dir trusted-pub reg-dir trusted-pub))
                 (let ((providers (load-registry-providers :path cfg-path)))
                   (check "load-registry-providers filters disabled and sorts by ascending priority"
                          (and (= (length providers) 2)
                               (string= (registry-name (first providers)) "lan")
                               (eq (registry-kind (first providers)) :local-dir)
                               (string= (registry-name (second providers)) "mirror")
                               (eq (registry-kind (second providers)) :http))))
                 (let ((all-providers (load-registry-providers :path cfg-path :include-disabled t)))
                   (check "load-registry-providers :include-disabled t includes disabled entries"
                          (and (= (length all-providers) 3)
                               (string= (registry-name (first all-providers)) "disabled-reg"))))

                 ;; 8. Herbarium provider config, :token-file, :token-env, and :ca-cert
                 (let ((tok-file (format nil "~A/herb.token" tmp))
                       (ca-file (format nil "~A/ca.crt" tmp)))
                   (%write-text tok-file (format nil "secret-herbarium-token-xyz~%"))
                   (%write-text ca-file "-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----\n")
                   (let* ((hspec (list :name "herb"
                                       :kind :herbarium
                                       :url "https://herb.watson.lan/"
                                       :trusted-keys (list trusted-pub)
                                       :token-file tok-file
                                       :ca-cert ca-file
                                       :priority 5
                                       :enabled t))
                          (hp (make-registry-provider-from-spec hspec)))
                     (check "make-registry-provider-from-spec builds herbarium-registry-provider with :ca-cert"
                            (and (typep hp 'herbarium-registry-provider)
                                 (eq (registry-kind hp) :herbarium)
                                 (string= (registry-base-url hp) "https://herb.watson.lan")
                                 (string= (registry-token-file hp) tok-file)
                                 (string= (registry-ca-cert hp) ca-file)))
                     (check "herbarium provider resolves token from :token-file"
                            (string= (cl-lblm::%reg-resolve-auth-token hp)
                                     "secret-herbarium-token-xyz")))
                   (check "reject :token-file or :ca-cert with path traversal"
                          (and (signals-stage :config
                                              (make-registry-provider-from-spec
                                               (list :name "bad" :kind :herbarium
                                                     :url "https://herb.watson.lan"
                                                     :trusted-keys (list trusted-pub)
                                                     :token-file "../secret")))
                               (signals-stage :config
                                              (make-registry-provider-from-spec
                                               (list :name "bad2" :kind :herbarium
                                                     :url "https://herb.watson.lan"
                                                     :trusted-keys (list trusted-pub)
                                                     :ca-cert "../ca.crt")))))
                   (check "herbarium publish payload includes :lease-id when provided and omits when nil"
                          (let ((without (cl-lblm::%herbarium-publish-payload
                                          :channel "desktop/x86_64" :slot :desktop :arch :x86_64
                                          :id "gen-018" :sha256 (make-string 64 :initial-element #\a)
                                          :description "test" :set-latest nil))
                                (with (cl-lblm::%herbarium-publish-payload
                                       :channel "desktop/x86_64" :slot :desktop :arch :x86_64
                                       :id "gen-018" :sha256 (make-string 64 :initial-element #\a)
                                       :description "test" :set-latest nil :lease-id "lease-abc-123")))
                            (and (null (member :lease-id without))
                                 (string= (getf with :lease-id) "lease-abc-123"))))
                   (check "herbarium publish payload rejects unsafe :lease-id"
                          (signals-stage :publish
                                         (cl-lblm::%herbarium-publish-payload
                                          :channel "desktop/x86_64" :slot :desktop :arch :x86_64
                                          :id "gen-018" :sha256 (make-string 64 :initial-element #\a)
                                          :lease-id "../bad lease"))))))))
      (ignore-errors
        (sb-ext:run-program "/usr/bin/rm" (list "-rf" tmp) :wait t))))
  (format t "~&Registry tests complete: ~D passed, ~D failed.~%" *pass* *fail*)
  (unless (zerop *fail*)
    (sb-ext:exit :code 1)))

(run-registry-tests)
