(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Standalone `lilac-build` CLI & Registry Push Orchestrator (ADR-012 / ADR-013)
;;;
;;; Composes `build.lisp` (self-contained generation bundling) with
;;; `registry.lisp` (Ed25519-signed registry publishing) cleanly.
;;; ---------------------------------------------------------------------------

(defun %build-normalize-registry-arch (arch)
  "Normalize build/host arch symbols or strings to canonical registry arch keywords."
  (let ((s (cond
             ((keywordp arch) (string-downcase (symbol-name arch)))
             ((stringp arch) (string-downcase (%reg-trim arch)))
             (t ""))))
    (cond
      ((or (string= s "x86_64") (string= s "x86-64") (string= s "amd64")) :x86_64)
      ((or (string= s "aarch64") (string= s "arm64")) :aarch64)
      ((or (string= s "i686") (string= s "i386") (string= s "x86")) :i686)
      (t (%reg-error :config "Unsupported architecture ~S (expected x86_64, aarch64, or i686)" arch)))))

(defun %build-git-revs-to-registry-git (git-revs)
  "Convert build plan :git-revs plist into registry :git list of plists."
  (let ((rows nil))
    (loop for (repo info) on git-revs by #'cddr
          when (and info (listp info))
            do (push (list :repo (string-downcase (symbol-name repo))
                           :sha (or (getf info :sha) "")
                           :branch (or (getf info :branch) "")
                           :dirty-p (and (getf info :dirty-p) t))
                     rows))
    (nreverse rows)))

(defun %build-compute-abi-requires (&key no-abi-requires abi-glibc abi-wlroots (include-wlroots t))
  (unless no-abi-requires
    (let* ((detected (host-abi-requires))
           (glibc (or abi-glibc (getf detected :glibc-min)))
           (wlr (or abi-wlroots (when include-wlroots (getf detected :wlroots)))))
      (append (when glibc (list :glibc-min glibc))
              (when wlr (list :wlroots wlr))))))

(defun build-and-push-desktop-generation (plan
                                          &key push-target
                                               channel
                                               signing-key
                                               lease-id
                                               registries-config
                                               abi-requires
                                               (set-latest t)
                                               install-p
                                               activate-p
                                               (trial-p t)
                                               set-known-good-p
                                               on-progress)
  "Build a desktop generation from PLAN and (when PUSH-TARGET is non-NIL) sign & publish
the bundle to the resolved generation registry. Returns a pure-data summary plist."
  (let* ((arch (%build-normalize-registry-arch (or (getf plan :arch) (detect-host-arch))))
         (explicit-out (getf plan :output-path))
         (temp-dir (when (and push-target (null explicit-out))
                     (%reg-make-temp-dir "lilac-build-push")))
         (effective-plan (if temp-dir
                             (let ((copy (copy-list plan)))
                               (setf (getf copy :output-path)
                                     (format nil "~A/~A.tar.zst" temp-dir (getf plan :id)))
                               copy)
                             plan)))
    (unwind-protect
         (let* ((build-res (build-desktop-generation
                            effective-plan
                            :on-progress on-progress
                            :install-p install-p
                            :activate-p activate-p
                            :trial-p trial-p
                            :set-known-good-p set-known-good-p))
                (bundle-path (getf build-res :output-path))
                (push-res nil))
           (when push-target
             (let* ((provider (resolve-registry-provider push-target :config-path registries-config))
                    (effective-channel (or channel (default-registry-channel (getf plan :slot) arch)))
                    (effective-key (or signing-key
                                       (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_SIGNING_KEY")))
                                         (when (and env (plusp (length env))) env))))
                    (effective-lease (or lease-id
                                         (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_LEASE_ID")))
                                           (when (and env (plusp (length env))) env)))))
               (setf push-res
                     (publish-generation-to-registry
                      provider
                      :bundle-path bundle-path
                      :channel effective-channel
                      :slot (getf plan :slot)
                      :arch arch
                      :gen-id (getf build-res :id)
                      :description (or (getf plan :description) "")
                      :abi-requires abi-requires
                      :git (%build-git-revs-to-registry-git (getf build-res :git-revs))
                      :signing-key effective-key
                      :lease-id effective-lease
                      :set-latest set-latest
                      :on-progress on-progress))))
           (let ((result (copy-list build-res)))
             (when temp-dir
               (setf (getf result :output-path) nil))
             (when push-res
               (setf result (append result
                                    (list :published (list :registry (getf push-res :registry)
                                                           :channel (getf push-res :channel)
                                                           :id (getf push-res :id)
                                                           :sha256 (getf push-res :sha256)
                                                           :size-bytes (getf push-res :size-bytes)
                                                           :blob (getf push-res :blob)
                                                           :signed-p (getf push-res :signed-p))))))
             result))
      (when temp-dir
        (%reg-remove-tree temp-dir)))))

(defun %build-print-usage (&optional (stream *standard-output*))
  (format stream "Usage: lilac-build <subcommand> [options]~%~%")
  (format stream "Subcommands:~%")
  (format stream "  desktop [options]              Build, install, or push a :desktop generation bundle~%")
  (format stream "  host host-ID OUTPUT.tar.zst [--format 1|2] [--glish-bin P --glish-shim P]~%")
  (format stream "                              [--cl-init-bin P --lilac-spawn-bin P] [--adopt REL=SHA ...]~%")
  (format stream "                                 Pack hardware userspace from a built checkout~%")
  (format stream "  host-baseline ROOT [--format 1|2]~%")
  (format stream "                                 Record stock files in a staged hardware image~%")
  (format stream "  headless-host ID OUTPUT.tar.zst Pack standalone v2 headless host userspace~%")
  (format stream "  headless-host-baseline ROOT    Record v2 stock files in a staged headless image~%")
  (format stream "  publish <bundle.tar.zst> ...   Sign and publish an existing generation bundle archive~%")
  (format stream "  pkg [options]                  Build and optionally publish a Tier 2 live Generix package~%")
  (format stream "  release <mode> --spec FILE ... Coordinated multi-arch fixture, preflight, publish or verify~%~%")
  (format stream "Desktop options:~%")
  (format stream "  --plan                         Validate inputs and print build plan without writing artifacts~%")
  (format stream "  --output PATH                  Write portable .tar.zst generation bundle to PATH~%")
  (format stream "  --install                      Install built generation directly into --generations-root~%")
  (format stream "  --activate                     Activate newly installed generation (with --install)~%")
  (format stream "  --no-trial                     Promote directly without trial probation (with --activate)~%")
  (format stream "  --set-known-good               Mark newly installed generation as active & known-good~%")
  (format stream "  --push REGISTRY|URL            Publish built bundle to configured registry or ssh:///path~%")
  (format stream "  --slot host --desktop-id ID --desktop-sha256 SHA   Recommend this signed desktop~%")
  (format stream "  --channel CHANNEL              Registry channel (default: <slot>/<arch>, e.g. desktop/x86_64)~%")
  (format stream "  --signing-key PATH             Ed25519 private key to sign index.sexp (or $LILAC_REGISTRY_SIGNING_KEY)~%")
  (format stream "  --lease-id ID                  Herbarium publish lease ID (or $LILAC_REGISTRY_LEASE_ID)~%")
  (format stream "  --registries-config PATH       Registry config file (default: ~~/.config/lilac or /etc/lilac/registries.sexp)~%")
  (format stream "  --abi-glibc VER                Override recorded :glibc-min ABI requirement~%")
  (format stream "  --abi-wlroots VER              Override recorded :wlroots ABI requirement~%")
  (format stream "  --no-abi-requires              Omit :abi-requires metadata on push~%")
  (format stream "  --no-latest                    Publish entry without advancing channel :latest~%")
  (format stream "  --id ID                        Explicit generation slug (default: next gen-NNN)~%")
  (format stream "  --generix-dir DIR              Path to Generix checkout~%")
  (format stream "  --lilac-os-dir DIR             Path to lilac-os checkout~%")
  (format stream "  --side2-bin PATH               Path to side2d binary to bundle~%")
  (format stream "  --sameboy-lib PATH             Path to libsameboy.so to bundle~%")
  (format stream "  --cadrlet-bin PATH             Path to cadrlet binary to bundle~%")
  (format stream "  --cadrlet-shim PATH            Path to libcadrlet_tty.so to bundle~%")
  (format stream "  --generations-root D           Target generations directory (default: /var/lib/lilac/generations)~%")
  (format stream "  --rebuild-shims                Recompile Generix C shims before bundling~%")
  (format stream "  --description TEXT             Human description recorded in generation.sexp / index.sexp~%")
  (format stream "  --sexp                         Emit pure-data S-expression progress & result~%")
  (format stream "  -h, --help                     Show this help message~%")
  (format stream "  --version                      Show version information~%~%")
  (format stream "Publish options:~%")
  (format stream "  lilac-build publish <bundle.tar.zst> --push REGISTRY|URL --id ID~%")
  (format stream "              [--slot desktop] [--arch x86_64] [--channel CH] [--signing-key KEY]~%")
  (format stream "              [--description TEXT] [--abi-glibc VER] [--abi-wlroots VER]~%")
  (format stream "              [--no-abi-requires] [--no-latest] [--lease-id ID] [--registries-config PATH] [--sexp]~%~%")
  (format stream "Release options:~%")
  (format stream "  lilac-build release <fixture|preflight|publish|verify> --spec FILE~%")
  (format stream "              [--registry NAME] [--registries-config PATH] [--proof-dir DIR]~%")
  (format stream "              [--signing-key KEY] [--desktop-lease-id ID] [--host-lease-id ID] [--sexp]~%~%")
  (format stream "Package options:~%")
  (format stream "  lilac-build pkg --source DIR --id ID --version VER [--arch any|x86_64|aarch64]~%")
  (format stream "              [--entry-asd FILE] [--system SYS ...] [--reload-mode hot|reopen-windows|next-login]~%")
  (format stream "              [--check-fn PKG:SYM] [--description TEXT] [--tag TAG]~%")
  (format stream "              [--allow-untagged] [--allow-dirty] [--output PATH.tar.zst]~%")
  (format stream "              [--push REGISTRY|URL] [--channel CH] [--signing-key KEY] [--lease-id ID]~%")
  (format stream "              [--registries-config PATH] [--no-latest] [--sexp]~%")
  (finish-output stream))

(defun %build-parse-pkg-args (tail)
  (let ((source-dir nil) (id nil) (version nil) (arch :any)
        (systems nil) (entry-asd nil) (desc "") (generix-api 1)
        (reload-mode :hot) (check-fn nil) (shims nil) (tag nil)
        (allow-untagged nil) (allow-dirty nil) (repo-name nil)
        (output-path nil) (push-target nil) (channel nil)
        (signing-key nil) (lease-id nil) (reg-cfg nil) (set-latest t) (sexp nil))
    (flet ((need-val (flag)
             (unless tail
               (return-from %build-parse-pkg-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from %build-parse-pkg-args (list :mode :help)))
            ((string= tok "--sexp") (setf sexp t))
            ((string= tok "--allow-untagged") (setf allow-untagged t))
            ((string= tok "--allow-dirty") (setf allow-dirty t))
            ((string= tok "--no-latest") (setf set-latest nil))
            ((string= tok "--source") (setf source-dir (need-val tok)))
            ((string= tok "--id") (setf id (need-val tok)))
            ((string= tok "--version") (setf version (need-val tok)))
            ((string= tok "--arch") (setf arch (need-val tok)))
            ((string= tok "--entry-asd") (setf entry-asd (need-val tok)))
            ((string= tok "--system") (push (need-val tok) systems))
            ((string= tok "--systems")
             (dolist (s (%split-char (need-val tok) #\,))
               (when (plusp (length s)) (push s systems))))
            ((string= tok "--reload-mode") (setf reload-mode (need-val tok)))
            ((string= tok "--check-fn") (setf check-fn (need-val tok)))
            ((string= tok "--shim") (push (need-val tok) shims))
            ((string= tok "--description") (setf desc (need-val tok)))
            ((string= tok "--generix-api")
             (let ((n (parse-integer (need-val tok) :junk-allowed t)))
               (unless (and n (>= n 1))
                 (return-from %build-parse-pkg-args
                   (list :mode :error :error "--generix-api must be a positive integer")))
               (setf generix-api n)))
            ((string= tok "--tag") (setf tag (need-val tok)))
            ((string= tok "--repo-name") (setf repo-name (need-val tok)))
            ((or (string= tok "-o") (string= tok "--output")) (setf output-path (need-val tok)))
            ((or (string= tok "--push") (string= tok "--registry")) (setf push-target (need-val tok)))
            ((string= tok "--channel") (setf channel (need-val tok)))
            ((string= tok "--signing-key") (setf signing-key (need-val tok)))
            ((string= tok "--lease-id") (setf lease-id (need-val tok)))
            ((string= tok "--registries-config") (setf reg-cfg (need-val tok)))
            (t
             (return-from %build-parse-pkg-args
               (list :mode :error :error (format nil "Unknown pkg option ~S" tok))))))))
    (unless source-dir
      (return-from %build-parse-pkg-args (list :mode :error :error "pkg requires --source <dir>")))
    (unless id
      (return-from %build-parse-pkg-args (list :mode :error :error "pkg requires --id <pkg-id>")))
    (unless version
      (return-from %build-parse-pkg-args (list :mode :error :error "pkg requires --version <semver>")))
    (unless (or output-path push-target)
      (return-from %build-parse-pkg-args
        (list :mode :error :error "pkg requires --output PATH and/or --push REGISTRY|URL")))
    (list :mode :pkg
          :source-dir source-dir
          :id id
          :version version
          :arch arch
          :systems (nreverse systems)
          :entry-asd entry-asd
          :description desc
          :generix-api generix-api
          :reload-mode reload-mode
          :check-fn check-fn
          :shims (nreverse shims)
          :tag tag
          :allow-untagged allow-untagged
          :allow-dirty allow-dirty
          :repo-name repo-name
          :output-path output-path
          :push-target push-target
          :channel channel
          :signing-key signing-key
          :lease-id lease-id
          :registries-config reg-cfg
          :set-latest set-latest
          :sexp sexp)))

(defun %build-parse-release-args (tail)
  (when (null tail)
    (return-from %build-parse-release-args
      (list :mode :error :error "release requires a phase: fixture, preflight, publish or verify")))
  (let* ((phase-str (pop tail))
         (phase (cond
                  ((string= phase-str "fixture") :fixture)
                  ((string= phase-str "preflight") :preflight)
                  ((string= phase-str "publish") :publish)
                  ((string= phase-str "verify") :verify)
                  ((or (string= phase-str "-h") (string= phase-str "--help"))
                   (return-from %build-parse-release-args (list :mode :help)))
                  (t (return-from %build-parse-release-args
                       (list :mode :error :error
                             (format nil "Unknown release phase ~S (expected fixture, preflight, publish or verify)"
                                     phase-str))))))
         (spec nil) (registry "herbarium") (reg-cfg nil) (proof-dir nil)
         (signing-key nil) (desktop-lease-id nil) (host-lease-id nil) (sexp nil))
    (flet ((need-val (flag)
             (unless tail
               (return-from %build-parse-release-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from %build-parse-release-args (list :mode :help)))
            ((string= tok "--spec") (setf spec (need-val tok)))
            ((string= tok "--registry") (setf registry (need-val tok)))
            ((string= tok "--registries-config") (setf reg-cfg (need-val tok)))
            ((string= tok "--proof-dir") (setf proof-dir (need-val tok)))
            ((string= tok "--signing-key") (setf signing-key (need-val tok)))
            ((string= tok "--desktop-lease-id") (setf desktop-lease-id (need-val tok)))
            ((string= tok "--host-lease-id") (setf host-lease-id (need-val tok)))
            ((string= tok "--sexp") (setf sexp t))
            (t (return-from %build-parse-release-args
                 (list :mode :error :error (format nil "Unknown release option ~S" tok))))))))
    (unless spec
      (return-from %build-parse-release-args
        (list :mode :error :error "release requires --spec <release-spec.sexp>")))
    (list :mode :release :phase phase :spec spec :registry registry
          :registries-config reg-cfg :proof-dir proof-dir
          :signing-key signing-key
          :desktop-lease-id desktop-lease-id
          :host-lease-id host-lease-id
          :sexp sexp)))

(defun %build-parse-publish-args (tail)
  (let ((bundle-path nil)
        (push-target nil)
        (id nil)
        (slot :desktop) (desktop-id nil) (desktop-sha nil)
        (arch nil)
        (channel nil)
        (signing-key nil)
        (lease-id nil)
        (reg-cfg nil)
        (desc "")
        (abi-glibc nil)
        (abi-wlroots nil)
        (no-abi nil)
        (set-latest t)
        (sexp nil))
    (flet ((need-val (flag)
             (unless tail
               (return-from %build-parse-publish-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from %build-parse-publish-args (list :mode :help)))
            ((string= tok "--sexp") (setf sexp t))
            ((string= tok "--no-latest") (setf set-latest nil))
            ((string= tok "--no-abi-requires") (setf no-abi t))
            ((string= tok "--push") (setf push-target (need-val tok)))
            ((string= tok "--registry") (setf push-target (need-val tok)))
            ((string= tok "--id") (setf id (need-val tok)))
            ((string= tok "--desktop-id") (setf desktop-id (need-val tok)))
            ((string= tok "--desktop-sha256") (setf desktop-sha (need-val tok)))
            ((string= tok "--slot")
             (let ((raw (need-val tok)))
               (multiple-value-bind (kw) (%slot-keyword raw)
                 (unless kw
                   (return-from %build-parse-publish-args
                     (list :mode :error :error (format nil "Invalid --slot ~S" raw))))
                 (setf slot kw))))
            ((string= tok "--arch") (setf arch (need-val tok)))
            ((string= tok "--channel") (setf channel (need-val tok)))
            ((string= tok "--signing-key") (setf signing-key (need-val tok)))
            ((string= tok "--lease-id") (setf lease-id (need-val tok)))
            ((string= tok "--registries-config") (setf reg-cfg (need-val tok)))
            ((string= tok "--description") (setf desc (need-val tok)))
            ((string= tok "--abi-glibc") (setf abi-glibc (need-val tok)))
            ((string= tok "--abi-wlroots") (setf abi-wlroots (need-val tok)))
            ((and (plusp (length tok)) (char= (char tok 0) #\-))
             (return-from %build-parse-publish-args
               (list :mode :error :error (format nil "Unknown publish option ~S" tok))))
            ((null bundle-path) (setf bundle-path tok))
            (t
             (return-from %build-parse-publish-args
               (list :mode :error :error (format nil "Unexpected extra positional argument ~S" tok))))))))
    (unless bundle-path
      (return-from %build-parse-publish-args
        (list :mode :error :error "publish requires <bundle.tar.zst>")))
    (unless push-target
      (return-from %build-parse-publish-args
        (list :mode :error :error "publish requires --push <registry|url>")))
    (unless id
      (return-from %build-parse-publish-args
        (list :mode :error :error "publish requires --id <generation-id>")))
    (unless (if (eq slot :host) (and (%slug-p desktop-id) (%reg-hex64-p desktop-sha))
                (not (or desktop-id desktop-sha)))
      (return-from %build-parse-publish-args
        (list :mode :error :error "Only --slot host requires --desktop-id and --desktop-sha256")))
    (list :mode :publish :desktop-id desktop-id :desktop-sha256 desktop-sha
          :bundle-path bundle-path
          :push-target push-target
          :id id
          :slot slot
          :arch arch
          :channel channel
          :signing-key signing-key
          :lease-id lease-id
          :registries-config reg-cfg
          :description desc
          :abi-glibc abi-glibc
          :abi-wlroots abi-wlroots
          :no-abi-requires no-abi
          :set-latest set-latest
          :sexp sexp)))

(defun %build-parse-adopt-spec (spec)
  (let ((eq-pos (position #\= spec)))
    (unless (and eq-pos (plusp eq-pos) (< (1+ eq-pos) (length spec)))
      (return-from %build-parse-adopt-spec (values nil nil)))
    (let ((rel (subseq spec 0 eq-pos))
          (sha (string-downcase (subseq spec (1+ eq-pos)))))
      (if (and (%host-valid-relpath-p rel) (%reg-hex64-p sha))
          (values rel sha)
          (values nil nil)))))

(defun %build-parse-host-args (tail)
  (let ((id nil) (output nil) (fmt 1) (glish-bin nil) (glish-shim nil)
        (cl-init-bin nil) (lilac-spawn-bin nil) (adopt-raw nil))
    (flet ((need-val (flag)
             (unless tail
               (return-from %build-parse-host-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from %build-parse-host-args (list :mode :help)))
            ((string= tok "--format")
             (let ((n (parse-integer (need-val tok) :junk-allowed t)))
               (unless (member n '(1 2))
                 (return-from %build-parse-host-args
                   (list :mode :error :error "--format must be 1 or 2")))
               (setf fmt n)))
            ((string= tok "--glish-bin") (setf glish-bin (need-val tok)))
            ((string= tok "--glish-shim") (setf glish-shim (need-val tok)))
            ((string= tok "--cl-init-bin") (setf cl-init-bin (need-val tok)))
            ((string= tok "--lilac-spawn-bin") (setf lilac-spawn-bin (need-val tok)))
            ((string= tok "--adopt")
             (multiple-value-bind (rel sha) (%build-parse-adopt-spec (need-val tok))
               (unless rel
                 (return-from %build-parse-host-args
                   (list :mode :error :error "--adopt expects RELPATH=SHA256 (64 lowercase hex)")))
               (push (cons rel sha) adopt-raw)))
            ((and (plusp (length tok)) (char= (char tok 0) #\-))
             (return-from %build-parse-host-args
               (list :mode :error :error (format nil "Unknown host option ~S" tok))))
            ((null id) (setf id tok))
            ((null output) (setf output tok))
            (t
             (return-from %build-parse-host-args
               (list :mode :error :error (format nil "Unexpected extra argument ~S" tok))))))))
    (unless (and id output)
      (return-from %build-parse-host-args
        (list :mode :error :error "host requires <host-ID> <OUTPUT.tar.zst>")))
    (when (and (= fmt 1) (or glish-bin glish-shim cl-init-bin lilac-spawn-bin adopt-raw))
      (return-from %build-parse-host-args
        (list :mode :error :error "--glish-*/--cl-init-*/--adopt require --format 2")))
    (when (and (or glish-bin glish-shim) (not (and glish-bin glish-shim)))
      (return-from %build-parse-host-args
        (list :mode :error :error "Pass both --glish-bin and --glish-shim as a matched pair")))
    (when (and (or cl-init-bin lilac-spawn-bin) (not (and cl-init-bin lilac-spawn-bin)))
      (return-from %build-parse-host-args
        (list :mode :error :error "Pass both --cl-init-bin and --lilac-spawn-bin as a matched pair")))
    (let ((adopt nil))
      (dolist (pair (nreverse adopt-raw))
        (let ((cell (assoc (car pair) adopt :test #'equal)))
          (if cell
              (unless (member (cdr pair) (second cell) :test #'equal)
                (setf (second cell) (append (second cell) (list (cdr pair)))))
              (push (list (car pair) (list (cdr pair))) adopt))))
      (list :mode :host :id id :output output :format fmt
            :glish-bin glish-bin :glish-shim glish-shim
            :cl-init-bin cl-init-bin :lilac-spawn-bin lilac-spawn-bin
            :adopt (nreverse adopt)))))

(defun %build-parse-host-baseline-args (tail)
  (let ((root nil) (fmt 1))
    (flet ((need-val (flag)
             (unless tail
               (return-from %build-parse-host-baseline-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from %build-parse-host-baseline-args (list :mode :help)))
            ((string= tok "--format")
             (let ((n (parse-integer (need-val tok) :junk-allowed t)))
               (unless (member n '(1 2))
                 (return-from %build-parse-host-baseline-args
                   (list :mode :error :error "--format must be 1 or 2")))
               (setf fmt n)))
            ((and (plusp (length tok)) (char= (char tok 0) #\-))
             (return-from %build-parse-host-baseline-args
               (list :mode :error :error (format nil "Unknown host-baseline option ~S" tok))))
            ((null root) (setf root tok))
            (t
             (return-from %build-parse-host-baseline-args
               (list :mode :error :error (format nil "Unexpected extra argument ~S" tok))))))))
    (unless root
      (return-from %build-parse-host-baseline-args
        (list :mode :error :error "host-baseline requires <ROOT>")))
    (list :mode :host-baseline :root root :format fmt)))

(defun parse-build-cli-args (argv)
  "Parse argv list for `lilac-build` into a pure-data options plist."
  (when (null argv)
    (return-from parse-build-cli-args (list :mode :help)))
  (let ((first-arg (first argv)))
    (cond
      ((or (string= first-arg "-h") (string= first-arg "--help"))
       (return-from parse-build-cli-args (list :mode :help)))
      ((string= first-arg "--version")
       (return-from parse-build-cli-args (list :mode :version)))
      ((string= first-arg "host")
       (return-from parse-build-cli-args (%build-parse-host-args (rest argv))))
      ((string= first-arg "host-baseline")
       (return-from parse-build-cli-args (%build-parse-host-baseline-args (rest argv))))
      ((and (string= first-arg "headless-host") (= 3 (length argv)))
       (return-from parse-build-cli-args (list :mode :headless-host :id (second argv) :output (third argv))))
      ((and (string= first-arg "headless-host-baseline") (member (length argv) '(2 3)))
       (if (and (= 3 (length argv)) (string/= (third argv) "--allow-live-root"))
           (return-from parse-build-cli-args
             (list :mode :error :error (format nil "Unknown option ~S for headless-host-baseline" (third argv))))
           (return-from parse-build-cli-args
             (list :mode :headless-host-baseline :root (second argv)
                   :allow-live-root (and (= 3 (length argv)) t)))))
      ((string= first-arg "publish")
       (return-from parse-build-cli-args (%build-parse-publish-args (rest argv))))
      ((string= first-arg "pkg")
       (return-from parse-build-cli-args (%build-parse-pkg-args (rest argv))))
      ((string= first-arg "release")
       (return-from parse-build-cli-args (%build-parse-release-args (rest argv))))
      ((string/= first-arg "desktop")
       (return-from parse-build-cli-args
         (list :mode :error :error (format nil "Unknown subcommand ~S (expected desktop, host, host-baseline, headless-host, headless-host-baseline, publish, pkg or release)" first-arg))))))
  (let ((plan-only nil)
        (install-p nil)
        (activate-p nil)
        (trial-p t)
        (set-kg nil)
        (rebuild nil)
        (sexp nil)
        (id nil)
        (output-path nil)
        (push-target nil)
        (channel nil)
        (signing-key nil)
        (lease-id nil)
        (reg-cfg nil)
        (abi-glibc nil)
        (abi-wlroots nil)
        (no-abi nil)
        (set-latest t)
        (gdir nil)
        (ldir nil)
        (s2 nil)
        (sb nil)
        (cbin nil)
        (cshim nil)
        (groot *default-generations-root*)
        (desc nil)
        (tail (rest argv)))
    (flet ((need-val (flag)
             (unless tail
               (return-from parse-build-cli-args
                 (list :mode :error :error (format nil "Missing argument after ~A" flag))))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (return-from parse-build-cli-args (list :mode :help)))
            ((string= tok "--plan") (setf plan-only t))
            ((string= tok "--install") (setf install-p t))
            ((string= tok "--activate") (setf activate-p t))
            ((string= tok "--trial") (setf trial-p t))
            ((string= tok "--no-trial") (setf trial-p nil))
            ((string= tok "--set-known-good") (setf set-kg t))
            ((string= tok "--rebuild-shims") (setf rebuild t))
            ((string= tok "--sexp") (setf sexp t))
            ((string= tok "--no-latest") (setf set-latest nil))
            ((string= tok "--no-abi-requires") (setf no-abi t))
            ((string= tok "--id") (setf id (need-val tok)))
            ((or (string= tok "-o") (string= tok "--output")) (setf output-path (need-val tok)))
            ((string= tok "--push") (setf push-target (need-val tok)))
            ((string= tok "--channel") (setf channel (need-val tok)))
            ((string= tok "--signing-key") (setf signing-key (need-val tok)))
            ((string= tok "--lease-id") (setf lease-id (need-val tok)))
            ((string= tok "--registries-config") (setf reg-cfg (need-val tok)))
            ((string= tok "--abi-glibc") (setf abi-glibc (need-val tok)))
            ((string= tok "--abi-wlroots") (setf abi-wlroots (need-val tok)))
            ((string= tok "--generix-dir") (setf gdir (need-val tok)))
            ((string= tok "--lilac-os-dir") (setf ldir (need-val tok)))
            ((string= tok "--side2-bin") (setf s2 (need-val tok)))
            ((string= tok "--sameboy-lib") (setf sb (need-val tok)))
            ((string= tok "--cadrlet-bin") (setf cbin (need-val tok)))
            ((string= tok "--cadrlet-shim") (setf cshim (need-val tok)))
            ((string= tok "--generations-root") (setf groot (need-val tok)))
            ((string= tok "--description") (setf desc (need-val tok)))
            (t
             (return-from parse-build-cli-args
               (list :mode :error :error (format nil "Unknown option ~S" tok))))))))
    (unless (or plan-only output-path install-p push-target)
      (return-from parse-build-cli-args
        (list :mode :error :error "Specify --plan, --output PATH, --install, and/or --push REGISTRY")))
    (list :mode :desktop
          :plan-only plan-only
          :install-p install-p
          :activate-p activate-p
          :trial-p trial-p
          :set-known-good set-kg
          :rebuild-shims rebuild
          :sexp sexp
          :id id
          :output-path output-path
          :push-target push-target
          :channel channel
          :signing-key signing-key
          :lease-id lease-id
          :registries-config reg-cfg
          :abi-glibc abi-glibc
          :abi-wlroots abi-wlroots
          :no-abi-requires no-abi
          :set-latest set-latest
          :generix-dir gdir
          :lilac-os-dir ldir
          :side2-bin s2
          :sameboy-lib sb
          :cadrlet-bin cbin
          :cadrlet-shim cshim
          :generations-root groot
          :description desc)))

(defun %build-print-sexp (form &optional (stream *standard-output*))
  (with-standard-io-syntax
    (let ((*print-readably* nil)
          (*print-circle* nil)
          (*package* (find-package :cl-lblm)))
      (prin1 form stream)
      (terpri stream)
      (finish-output stream))))

(defun lilac-build-cli-main ()
  "Executable toplevel for build/lilac-build."
  (sb-ext:disable-debugger)
  (let* ((opts (parse-build-cli-args (rest sb-ext:*posix-argv*)))
         (mode (getf opts :mode))
         (sexp (getf opts :sexp)))
    (case mode
      (:help
       (%build-print-usage *standard-output*)
       (sb-ext:exit :code 0))
      (:version
       (format *standard-output* "lilac-build 0.4.0 (SBCL ~A)~%" (lisp-implementation-version))
       (finish-output *standard-output*)
       (sb-ext:exit :code 0))
      (:error
       (if sexp
           (%build-print-sexp (list :ok nil :error (getf opts :error)) *error-output*)
           (format *error-output* "lilac-build: ~A~%Run 'lilac-build --help' for usage.~%"
                   (getf opts :error)))
       (finish-output *error-output*)
       (sb-ext:exit :code 2))
      ((:host :host-baseline :headless-host :headless-host-baseline)
       (handler-case
           (let ((fmt (or (getf opts :format) 1)))
             (ecase mode
               (:host
                (format t "~A~%" (%build-host (getf opts :id) (getf opts :output)
                                              :format fmt
                                              :glish-bin (getf opts :glish-bin)
                                              :glish-shim (getf opts :glish-shim)
                                              :cl-init-bin (getf opts :cl-init-bin)
                                              :lilac-spawn-bin (getf opts :lilac-spawn-bin)
                                              :adopt (getf opts :adopt))))
               (:host-baseline
                (let* ((root (namestring (truename (getf opts :root))))
                       (arch (detect-host-arch)))
                  (when (equal root "/") (error "Refusing to baseline the live root"))
                  (setf root (string-right-trim "/" root))
                  (let ((table (%host-baseline-table root :format fmt :arch arch)))
                    (%host-write-stock root
                                       (%host-manifest "host-image"
                                                       (%host-file-digests root :arch arch :table table)
                                                       arch fmt)))))
               (:headless-host
                (format t "~A~%" (%build-headless-host (getf opts :id) (getf opts :output))))
               (:headless-host-baseline
                (let ((root (namestring (truename (getf opts :root)))))
                  (when (and (equal root "/") (not (getf opts :allow-live-root)))
                    (error "Refusing to baseline the live root without --allow-live-root"))
                  (setf root (string-right-trim "/" root))
                  (%host-write-stock root (%headless-host-manifest "headless-host-image"
                                                                   (%headless-host-file-digests root))))))
             (sb-ext:exit :code 0))
         (error (e) (format *error-output* "Host build failed. ~A~%" e) (sb-ext:exit :code 1))))
      (:pkg
       (handler-case
           (let* ((progress-fn
                    (lambda (ev)
                      (if sexp
                          (%build-print-sexp (list :event :progress :data ev) *error-output*)
                          (format *standard-output* "[~D/~D] ~A~%"
                                  (getf ev :step) (getf ev :total) (getf ev :message)))
                      (finish-output *standard-output*)))
                  (res (build-and-push-package
                        :source-dir (getf opts :source-dir)
                        :id (getf opts :id)
                        :version (getf opts :version)
                        :arch (getf opts :arch)
                        :systems (getf opts :systems)
                        :entry-asd (getf opts :entry-asd)
                        :description (getf opts :description)
                        :generix-api (getf opts :generix-api)
                        :reload-mode (getf opts :reload-mode)
                        :check-fn (getf opts :check-fn)
                        :shims (getf opts :shims)
                        :tag (getf opts :tag)
                        :allow-untagged (getf opts :allow-untagged)
                        :allow-dirty (getf opts :allow-dirty)
                        :repo-name (getf opts :repo-name)
                        :output-path (getf opts :output-path)
                        :push-target (getf opts :push-target)
                        :channel (getf opts :channel)
                        :signing-key (getf opts :signing-key)
                        :lease-id (getf opts :lease-id)
                        :registries-config (getf opts :registries-config)
                        :set-latest (getf opts :set-latest)
                        :on-progress progress-fn))
                  (pub (getf res :published)))
             (if sexp
                 (%build-print-sexp (list* :ok t res) *standard-output*)
                 (progn
                   (format *standard-output*
                           "~%Built package ~A ~A (:arch ~(~A~), ~D files, ~D bytes)~@[ -> ~A~]"
                           (getf res :id) (getf res :version) (getf res :arch)
                           (getf res :file-count) (getf res :size-bytes)
                           (getf res :output-path))
                   (when pub
                     (format *standard-output*
                             " (pushed: ~A/~A~:[ unsigned~; signed~])"
                             (getf pub :registry) (getf pub :channel) (getf pub :signed-p)))
                   (terpri *standard-output*)))
             (finish-output *standard-output*)
             (sb-ext:exit :code 0))
         (error (c)
           (if sexp
               (%build-print-sexp (list :ok nil :error (princ-to-string c)) *error-output*)
               (format *error-output* "lilac-build pkg: ~A~%" c))
           (finish-output *error-output*)
           (sb-ext:exit :code 1))))
      (:release
       (handler-case
           (let* ((signing-key (or (getf opts :signing-key)
                                   (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_SIGNING_KEY")))
                                     (when (and env (plusp (length env))) env))))
                  (desktop-lease-id (or (getf opts :desktop-lease-id)
                                        (let ((env (sb-ext:posix-getenv "LILAC_DESKTOP_LEASE_ID")))
                                          (when (and env (plusp (length env))) env))))
                  (host-lease-id (or (getf opts :host-lease-id)
                                     (let ((env (sb-ext:posix-getenv "LILAC_HOST_LEASE_ID")))
                                       (when (and env (plusp (length env))) env))))
                  (res (run-coordinated-release
                        (getf opts :phase)
                        (getf opts :spec)
                        :registry (getf opts :registry)
                        :registries-config (getf opts :registries-config)
                        :proof-dir (getf opts :proof-dir)
                        :signing-key signing-key
                        :desktop-lease-id desktop-lease-id
                        :host-lease-id host-lease-id
                        :stream *standard-output*
                        :sexp sexp)))
             (when sexp (%build-print-sexp res *standard-output*))
             (finish-output *standard-output*)
             (sb-ext:exit :code 0))
         (error (c)
           (if sexp
               (%build-print-sexp (list :ok nil :error (princ-to-string c)) *error-output*)
               (format *error-output* "lilac-build release: ~A~%" c))
           (finish-output *error-output*)
           (sb-ext:exit :code 1))))
      (:publish
       (handler-case
           (let* ((arch (if (getf opts :arch)
                            (%build-normalize-registry-arch (getf opts :arch))
                            (detect-host-arch)))
                  (slot (getf opts :slot))
                  (channel (or (getf opts :channel) (default-registry-channel slot arch)))
                  (provider (resolve-registry-provider (getf opts :push-target)
                                                       :config-path (getf opts :registries-config)))
                  (signing-key (or (getf opts :signing-key)
                                   (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_SIGNING_KEY")))
                                     (when (and env (plusp (length env))) env))))
                  (lease-id (or (getf opts :lease-id)
                                (let ((env (sb-ext:posix-getenv "LILAC_REGISTRY_LEASE_ID")))
                                  (when (and env (plusp (length env))) env))))
                  (abi-req (%build-compute-abi-requires
                            :no-abi-requires (getf opts :no-abi-requires)
                            :abi-glibc (getf opts :abi-glibc)
                            :abi-wlroots (getf opts :abi-wlroots)
                            :include-wlroots (not (eq slot :headless-host))))
                  (progress-fn
                    (lambda (ev)
                      (if sexp
                          (%build-print-sexp (list :event :progress :data ev) *error-output*)
                          (format *standard-output* "[~D/~D] ~A~%"
                                  (getf ev :step) (getf ev :total) (getf ev :message)))
                      (finish-output *standard-output*)))
                  (res (publish-generation-to-registry
                        provider
                        :bundle-path (getf opts :bundle-path)
                        :channel channel
                        :slot slot
                        :arch arch
                        :gen-id (getf opts :id)
                        :description (getf opts :description)
                        :abi-requires abi-req
                        :git (cond
                               ((eq slot :host) (%host-publish-source provider opts arch channel))
                               ((eq slot :headless-host) (%headless-host-publish-source opts arch channel)))
                        :signing-key signing-key
                        :lease-id lease-id
                        :set-latest (getf opts :set-latest)
                        :on-progress progress-fn))
                  (out (list :ok t
                             :registry (getf res :registry)
                             :channel (getf res :channel)
                             :slot (getf res :slot)
                             :arch (getf res :arch)
                             :id (getf res :id)
                             :blob (getf res :blob)
                             :sha256 (getf res :sha256)
                             :size-bytes (getf res :size-bytes)
                             :signed-p (getf res :signed-p))))
             (if sexp
                 (%build-print-sexp out *standard-output*)
                 (format *standard-output*
                         "~%Published ~A (~D bytes, sha256 ~A~:[ (unsigned)~;, Ed25519-signed~]) -> ~A/~A~%"
                         (getf out :id)
                         (getf out :size-bytes)
                         (subseq (getf out :sha256) 0 12)
                         (getf out :signed-p)
                         (getf out :registry)
                         (getf out :channel)))
             (finish-output *standard-output*)
             (sb-ext:exit :code 0))
         (error (c)
           (if sexp
               (%build-print-sexp (list :ok nil :error (princ-to-string c)) *error-output*)
               (format *error-output* "lilac-build: ~A~%" c))
           (finish-output *error-output*)
           (sb-ext:exit :code 1))))
      (:desktop
       (handler-case
           (let* ((spec (default-desktop-build-spec
                         :id (getf opts :id)
                         :generix-dir (getf opts :generix-dir)
                         :lilac-os-dir (getf opts :lilac-os-dir)
                         :side2-bin (getf opts :side2-bin)
                         :sameboy-lib (getf opts :sameboy-lib)
                         :cadrlet-bin (getf opts :cadrlet-bin)
                         :cadrlet-shim (getf opts :cadrlet-shim)
                         :output-path (getf opts :output-path)
                         :generations-root (getf opts :generations-root)
                         :rebuild-shims (getf opts :rebuild-shims)
                         :description (getf opts :description)))
                  (plan (plan-desktop-build spec)))
             (cond
               ((getf opts :plan-only)
                (if sexp
                    (%build-print-sexp (list :ok t :plan plan) *standard-output*)
                    (render-desktop-build-plan plan *standard-output*))
                (sb-ext:exit :code 0))
               (t
                (let* ((progress-fn
                         (lambda (ev)
                           (if sexp
                               (%build-print-sexp (list :event :progress :data ev) *error-output*)
                               (format *standard-output* "[~D/~D] ~A~%"
                                       (getf ev :step) (getf ev :total) (getf ev :message)))
                           (finish-output *standard-output*)))
                       (abi-req (%build-compute-abi-requires
                                 :no-abi-requires (getf opts :no-abi-requires)
                                 :abi-glibc (getf opts :abi-glibc)
                                 :abi-wlroots (getf opts :abi-wlroots)))
                       (res (build-and-push-desktop-generation
                             plan
                             :push-target (getf opts :push-target)
                             :channel (getf opts :channel)
                             :signing-key (getf opts :signing-key)
                             :lease-id (getf opts :lease-id)
                             :registries-config (getf opts :registries-config)
                             :abi-requires abi-req
                             :set-latest (getf opts :set-latest)
                             :install-p (getf opts :install-p)
                             :activate-p (getf opts :activate-p)
                             :trial-p (getf opts :trial-p)
                             :set-known-good-p (getf opts :set-known-good)
                             :on-progress progress-fn))
                       (pub (getf res :published)))
                  (if sexp
                      (%build-print-sexp res *standard-output*)
                      (progn
                        (format *standard-output*
                                "~%Built desktop generation ~A~@[ -> ~A~]~@[ (installed: ~A)~]"
                                (getf res :id)
                                (getf res :output-path)
                                (getf res :installed-dir))
                        (when pub
                          (format *standard-output*
                                  " (pushed: ~A/~A~:[ unsigned~; signed~])"
                                  (getf pub :registry)
                                  (getf pub :channel)
                                  (getf pub :signed-p)))
                        (terpri *standard-output*)))
                  (finish-output *standard-output*)
                  (sb-ext:exit :code 0)))))
         (error (c)
           (if sexp
               (%build-print-sexp (list :ok nil :error (princ-to-string c)) *error-output*)
               (format *error-output* "lilac-build: ~A~%" c))
           (finish-output *error-output*)
           (sb-ext:exit :code 1)))))))
