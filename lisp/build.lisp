(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Declarative Artifact Builder & Self-Contained Generation Bundler (ADR-012)
;;;
;;; GUI-ready CLOS library + standalone `lilac-build` CLI:
;;;   - Pure dry-run planners (`plan-desktop-build`) returning plain-data plists
;;;   - Structured `:on-progress` callbacks (`(:stage :step :total :status :message :detail)`)
;;;   - Self-contained `:desktop` generation bundles (`gen-NNN.tar.zst`) holding
;;;     the dumped `generix-desktop` core, ABI-matched C `.so` shims, `bootroms/`,
;;;     `assets/`, `generix.asd`/sources, optional `lib/libsameboy.so`, and
;;;     optional version-matched `bin/side2d`
;;;   - Safe, atomic bundle extractor (`install-generation-bundle-archive`) used
;;;     by both `lilac-build --install` and `lilac-hostd`'s `:gen-install` RPC
;;; ---------------------------------------------------------------------------

(define-condition build-error (simple-error)
  ((stage   :initarg :stage   :reader build-error-stage   :initform nil)
   (message :initarg :message :reader build-error-message :initform ""))
  (:report (lambda (c stream)
             (format stream "LILAC build error~@[ [~(~A~)]~]: ~A"
                     (build-error-stage c)
                     (build-error-message c))))
  (:documentation "Signaled when build planning, bundling, or archive installation fails."))

(defun %build-error (stage control &rest args)
  (error 'build-error
         :stage stage
         :message (apply #'format nil control args)))

(defun %emit-build-progress (on-progress stage step total status message &key detail)
  "Invoke ON-PROGRESS (when non-NIL) with a pure-data structured progress plist."
  (when on-progress
    (funcall on-progress
             (append (list :stage stage
                           :step step
                           :total total
                           :status status
                           :message message)
                     (when detail (list :detail detail))))))

;;; ---------------------------------------------------------------------------
;;; Low-level explicit-argv subprocess & filesystem helpers (zero /bin/sh)
;;; ---------------------------------------------------------------------------

(defparameter *build-search-paths* '("/usr/local/bin" "/usr/bin" "/bin" "/usr/sbin" "/sbin"))

(defun %build-find-program (name)
  (if (and (stringp name) (plusp (length name)) (char= (char name 0) #\/))
      (when (%exists-p name) name)
      (loop for dir in *build-search-paths*
            for cand = (format nil "~A/~A" dir name)
            when (%exists-p cand)
              do (return cand))))

(defun %build-run (program args &key env directory (check t) stage)
  "Run PROGRAM with explicit ARGS via SB-EXT:RUN-PROGRAM (never /bin/sh).
Returns (values exit-code stdout stderr)."
  (let ((exe (%build-find-program program)))
    (unless exe
      (%build-error (or stage :exec) "Required build tool not found: ~A" program))
    (let ((stdout-str "")
          (stderr-str "")
          (code 1))
      (with-output-to-string (out-s)
        (with-output-to-string (err-s)
          (let ((proc (sb-ext:run-program
                       exe args
                       :input nil
                       :output out-s
                       :error err-s
                       :environment env
                       :directory (when directory
                                    (sb-ext:parse-native-namestring
                                     directory nil *default-pathname-defaults*
                                     :as-directory t))
                       :search nil
                       :wait t)))
            (setf code (sb-ext:process-exit-code proc)))
          (setf stderr-str (get-output-stream-string err-s)))
        (setf stdout-str (get-output-stream-string out-s)))
      (when (and check (not (zerop code)))
        (%build-error (or stage :exec)
                      "Command failed (exit ~D): ~A~{ ~A~}~@[~%stdout: ~A~]~@[~%stderr: ~A~]"
                      code exe args
                      (when (plusp (length stdout-str))
                        (string-right-trim '(#\Newline #\Return) stdout-str))
                      (when (plusp (length stderr-str))
                        (string-right-trim '(#\Newline #\Return) stderr-str))))
      (values code stdout-str stderr-str))))

(defun %build-dir-p (path)
  (and (stringp path)
       (ignore-errors
         (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:stat path))))))

(defun %build-file-p (path)
  (and (stringp path)
       (ignore-errors
         (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:stat path))))))

(defun %build-file-size (path)
  (ignore-errors (sb-posix:stat-size (sb-posix:stat path))))

(defun %build-ensure-dir (path &optional mode)
  (let* ((clean (string-right-trim "/" path))
         (dir-str (if (zerop (length clean)) "/" (format nil "~A/" clean))))
    (ensure-directories-exist (sb-ext:parse-native-namestring dir-str))
    (when mode
      (sb-posix:chmod clean mode))
    clean))

(defun %build-copy-file (src dst &optional mode)
  (let ((buf (make-array 65536 :element-type '(unsigned-byte 8))))
    (ensure-directories-exist (sb-ext:parse-native-namestring dst))
    (with-open-file (in (sb-ext:parse-native-namestring src)
                        :direction :input :element-type '(unsigned-byte 8))
      (with-open-file (out (sb-ext:parse-native-namestring dst)
                           :direction :output :if-exists :supersede
                           :element-type '(unsigned-byte 8))
        (loop for n = (read-sequence buf in)
              while (plusp n)
              do (write-sequence buf out :end n))))
    (when mode
      (sb-posix:chmod dst mode))
    dst))

(defun %build-git-info (repo-dir)
  "Return a pure-data plist (:sha ... :branch ... :dirty-p ...) for REPO-DIR, or NIL."
  (when (and (%build-dir-p repo-dir) (%build-find-program "git"))
    (multiple-value-bind (rc sha)
        (%build-run "git" (list "-C" repo-dir "rev-parse" "--short" "HEAD") :check nil)
      (when (zerop rc)
        (let ((clean-sha (string-trim '(#\Space #\Tab #\Newline #\Return) sha)))
          (multiple-value-bind (rc-br br)
              (%build-run "git" (list "-C" repo-dir "rev-parse" "--abbrev-ref" "HEAD") :check nil)
            (multiple-value-bind (rc-st st)
                (%build-run "git" (list "-C" repo-dir "status" "--porcelain") :check nil)
              (list :sha clean-sha
                    :branch (if (zerop rc-br)
                                (string-trim '(#\Space #\Tab #\Newline #\Return) br)
                                "unknown")
                    :dirty-p (and (zerop rc-st)
                                  (plusp (length (string-trim '(#\Space #\Tab #\Newline #\Return) st))))))))))))

;;; ---------------------------------------------------------------------------
;;; Generation ID allocation & pure-data desktop build spec / planner
;;; ---------------------------------------------------------------------------

(defparameter *generix-bundled-shims*
  '("libhal_wlroots.so"
    "libhal_kms.so"
    "generix-wl-bridge"
    "libgenerix_quic.so"
    "libgenerix_gxbr_client.so"
    "generix-stream"
    "libgenerix_shader.so"
    "libglisp_egl.so"
    "libgenerix_font.so"
    "libgenerix_pty.so"
    "libgenerix_term.so"
    "libgenerix_ts.so"
    "libgenerix_side2.so"
    "libgenerix_side2_grid.so"
    "libgenerix_gamepad.so"
    "libgenerix_gbc.so"
    "libgenerix_microbench.so"
    "libgenerix_relay.so"
    "voyager-wpe"
    "generix-mpv"
    "generix-pw-comp")
  "Ordered list of Generix native shared libraries bundled into self-contained desktop generations.")

(defun %parse-gen-number (id)
  "If ID matches gen-NNN, return integer NNN, else NIL."
  (when (and (stringp id) (> (length id) 4)
             (string-equal id "gen-" :end1 4))
    (let ((tail (subseq id 4)))
      (when (and (plusp (length tail))
                 (every #'digit-char-p tail))
        (parse-integer tail)))))

(defun next-generation-id (slot &key (root *default-generations-root*))
  "Inspect staged generations in SLOT under ROOT and return the next sequential gen-NNN id."
  (let ((existing (ignore-errors (read-staged-generations slot :root root)))
        (max-n 0))
    (dolist (g existing)
      (let ((n (%parse-gen-number (os-generation-id g))))
        (when (and n (> n max-n))
          (setf max-n n))))
    (format nil "gen-~3,'0D" (1+ max-n))))

(defun %build-default-home ()
  (or (sb-ext:posix-getenv "HOME") "/root"))

(defun %build-detect-dir (env-var candidates)
  (let ((env-val (and env-var (sb-ext:posix-getenv env-var))))
    (when (and env-val (plusp (length env-val)) (%build-dir-p env-val))
      (return-from %build-detect-dir (string-right-trim "/" (namestring (truename env-val))))))
  (dolist (cand candidates)
    (when (and cand (%build-dir-p cand))
      (return-from %build-detect-dir (string-right-trim "/" (namestring (truename cand))))))
  (first candidates))

(defun %build-detect-file (env-var candidates)
  (let ((env-val (and env-var (sb-ext:posix-getenv env-var))))
    (when (and env-val (plusp (length env-val)) (%build-file-p env-val))
      (return-from %build-detect-file (namestring (truename env-val)))))
  (dolist (cand candidates nil)
    (when (and cand (%build-file-p cand))
      (return-from %build-detect-file (namestring (truename cand))))))

(defun %build-client-dir (gdir)
  ;; A source build may select a checkout. Saved worlds never call detection.
  (or (uiop:getenvp "CL_SIDE2_DIR") (format nil "~A/../cl-side2" gdir)))

(defun %build-glisp-dir (gdir)
  "Locate optional cl-LILAC/glisp checkout via GLISP_DIR or sibling ../glisp."
  (let ((cand (or (uiop:getenvp "GLISP_DIR") (format nil "~A/../glisp" gdir))))
    (when (and cand (%build-file-p (format nil "~A/glisp.asd" cand)))
      (string-right-trim "/" cand))))

(defun default-desktop-build-spec (&key id generix-dir lilac-os-dir cl-side2-dir side2-bin sameboy-lib
                                        cadrlet-bin cadrlet-shim
                                        output-path (generations-root *default-generations-root*)
                                        (rebuild-shims nil) description)
  "Return a default pure-data desktop generation build spec plist."
  (let* ((home (%build-default-home))
         (gdir (or generix-dir
                   (%build-detect-dir "GENERIX_DIR"
                                      (list (format nil "~A/Repos/lilac/generix" home)
                                            "/opt/generix"))))
         (ldir (or lilac-os-dir
                   (%build-detect-dir "LILAC_OS_DIR"
                                      (list (format nil "~A/Repos/lilac/lilac-os" home)
                                            (string-right-trim "/" (sb-posix:getcwd))))))
         (s2 (or side2-bin
                 (%build-detect-file "SIDE2_BIN"
                                     (list (format nil "~A/Repos/lilac/side2d/dist/side2d" home)
                                           (format nil "~A/Repos/side2/dist/side2d" home)
                                           "/usr/local/bin/side2d"))))
         (sb (or sameboy-lib
                 (%build-detect-file "SAMEBOY_LIB"
                                     (list (format nil "~A/Repos/SameBoy/build/lib/libsameboy.so" home)
                                           "/usr/local/lib/libsameboy.so")))))
    (list :version 1
          :kind :desktop-generation
          :slot :desktop
          :id id
          :generix-dir gdir
          :lilac-os-dir ldir
          :cl-side2-dir (or cl-side2-dir (%build-client-dir gdir))
          :side2-bin s2
          :sameboy-lib sb
          :cadrlet-bin cadrlet-bin
          :cadrlet-shim cadrlet-shim
          :output-path output-path
          :generations-root generations-root
          :rebuild-shims (and rebuild-shims t)
          :description (or description "Self-contained LILAC Generix desktop generation"))))

(defun validate-desktop-build-spec (spec)
  "Validate a pure-data desktop build spec plist and return a normalized copy."
  (unless (and (listp spec) (%proper-list-p spec) (%plist-p spec))
    (%build-error :validate "Build spec must be a proper plist"))
  (unless (eql (getf spec :version 1) 1)
    (%build-error :validate "Unsupported build spec :version ~S (expected 1)" (getf spec :version)))
  (let ((slot (or (getf spec :slot) :desktop))
        (id (getf spec :id))
        (gdir (getf spec :generix-dir))
        (ldir (getf spec :lilac-os-dir))
        (s2 (getf spec :side2-bin))
        (sb (getf spec :sameboy-lib))
        (cbin (getf spec :cadrlet-bin))
        (cshim (getf spec :cadrlet-shim))
        (out (getf spec :output-path))
        (groot (or (getf spec :generations-root) *default-generations-root*))
        (rebuild (and (getf spec :rebuild-shims) t))
        (desc (or (getf spec :description) "Self-contained LILAC Generix desktop generation")))
    (multiple-value-bind (slot-kw _slot-name) (%slot-keyword slot)
      (declare (ignore _slot-name))
      (unless slot-kw
        (%build-error :validate "Invalid :slot ~S" slot))
      (when id
        (unless (%slug-p id)
          (%build-error :validate "Invalid generation :id ~S" id)))
      (unless (and (stringp gdir) (plusp (length gdir)))
        (%build-error :validate ":generix-dir must be a non-empty path string"))
      (unless (and (stringp ldir) (plusp (length ldir)))
        (%build-error :validate ":lilac-os-dir must be a non-empty path string"))
      (when (and (getf spec :cl-side2-dir)
                 (not (and (stringp (getf spec :cl-side2-dir))
                           (plusp (length (getf spec :cl-side2-dir))))))
        (%build-error :validate ":cl-side2-dir must be a non-empty path string"))
      (unless (stringp desc)
        (%build-error :validate ":description must be a string"))
      (list :version 1
            :kind :desktop-generation
            :slot slot-kw
            :id id
            :generix-dir (string-right-trim "/" gdir)
            :lilac-os-dir (string-right-trim "/" ldir)
            :cl-side2-dir (or (getf spec :cl-side2-dir) (%build-client-dir gdir))
            :side2-bin s2
            :sameboy-lib sb
            :cadrlet-bin cbin
            :cadrlet-shim cshim
            :output-path out
            :generations-root (string-right-trim "/" groot)
            :rebuild-shims rebuild
            :description desc))))

(defun plan-desktop-build (spec)
  "Pure, side-effect-free planner for a self-contained :desktop generation bundle.
Verifies source trees and enumerates shims, optional side2d/SameBoy, git revisions,
and build steps. Returns a pure-data plan plist suitable for CLI or GUI preview."
  (let* ((norm (validate-desktop-build-spec spec))
         (slot (getf norm :slot))
         (gdir (getf norm :generix-dir))
         (ldir (getf norm :lilac-os-dir))
         (client (getf norm :cl-side2-dir))
         (groot (getf norm :generations-root))
         (id (or (getf norm :id) (next-generation-id slot :root groot)))
         (s2 (getf norm :side2-bin))
         (sb (getf norm :sameboy-lib))
         (cbin (getf norm :cadrlet-bin))
         (cshim (getf norm :cadrlet-shim))
         (rebuild (getf norm :rebuild-shims)))
    (unless (%build-dir-p gdir)
      (%build-error :plan "Generix directory not found: ~A" gdir))
    (unless (%build-file-p (format nil "~A/generix.asd" gdir))
      (%build-error :plan "generix.asd not found under ~A" gdir))
    (unless (%build-dir-p ldir)
      (%build-error :plan "lilac-os directory not found: ~A" ldir))
    (unless (%build-file-p (format nil "~A/scripts/build-generix-core.lisp" ldir))
      (%build-error :plan "build-generix-core.lisp not found under ~A" ldir))
    (let* ((found-shims
             (loop for so in *generix-bundled-shims*
                   for full = (format nil "~A/build/~A" gdir so)
                   when (%build-file-p full)
                     collect so))
           (has-wlroots (member "libhal_wlroots.so" found-shims :test #'string=))
           (has-bootroms (%build-dir-p (format nil "~A/build/bootroms" gdir)))
           (has-side2 (and s2 (%build-file-p s2)))
           (has-sameboy (and sb (%build-file-p sb)))
           (has-cadrlet (and cbin (%build-file-p cbin) cshim (%build-file-p cshim)))
           (git-revs (list :generix (%build-git-info gdir)
                           :cl-side2 (%build-git-info client)
                           :lilac-os (%build-git-info ldir)))
           (steps (remove nil
                          (list (when rebuild
                                  (format nil "Compile Generix C shims in ~A" gdir))
                                (format nil "Assemble self-contained generation tree (~D shims~:[~;, bootroms~]~:[~;, libsameboy~]~:[~;, side2d~])"
                                        (length found-shims) has-bootroms has-sameboy has-side2)
                                (format nil "Dump generix-desktop from staged sources for ~A" id)
                                (when (getf norm :output-path)
                                  (format nil "Pack deterministic zstd bundle to ~A" (getf norm :output-path)))))))
      (unless (or has-wlroots rebuild)
        (%build-error :plan "Missing ~A/build/libhal_wlroots.so (pass :rebuild-shims t or run make in generix)"
                      gdir))
      (list :spec norm
            :slot slot
            :id id
            :arch #+arm64 :aarch64 #-arm64 :x86_64
            :generix-dir gdir
            :lilac-os-dir ldir
            :cl-side2-dir client
            :shims found-shims
            :has-bootroms-p (and has-bootroms t)
            :side2-bin (when has-side2 s2)
            :sameboy-lib (when has-sameboy sb)
            :cadrlet-bin (when has-cadrlet cbin)
            :cadrlet-shim (when has-cadrlet cshim)
            :output-path (getf norm :output-path)
            :generations-root groot
            :rebuild-shims rebuild
            :description (getf norm :description)
            :git-revs git-revs
            :steps steps))))

(defun render-desktop-build-plan (plan &optional (stream *standard-output*))
  "Render a human-readable summary of a desktop generation build PLAN."
  (format stream "=== LILAC Desktop Generation Build Plan ===~%")
  (format stream "  Slot / ID:      ~(~A~) / ~A~%" (getf plan :slot) (getf plan :id))
  (format stream "  Architecture:   ~(~A~)~%" (getf plan :arch))
  (format stream "  Generix dir:    ~A~%" (getf plan :generix-dir))
  (format stream "  lilac-os dir:   ~A~%" (getf plan :lilac-os-dir))
  (format stream "  cl-side2 dir:   ~A~%" (getf plan :cl-side2-dir))
  (let* ((revs (getf plan :git-revs))
         (grev (getf revs :generix))
         (lrev (getf revs :lilac-os)))
    (when grev
      (format stream "  Generix git:    ~A (~A~:[~;, dirty~])~%"
              (getf grev :sha) (getf grev :branch) (getf grev :dirty-p)))
    (when lrev
      (format stream "  lilac-os git:   ~A (~A~:[~;, dirty~])~%"
              (getf lrev :sha) (getf lrev :branch) (getf lrev :dirty-p))))
  (format stream "  Bundled shims:  ~{~A~^, ~}~%" (getf plan :shims))
  (format stream "  Bootroms:       ~A~%" (if (getf plan :has-bootroms-p) "included" "absent"))
  (format stream "  SameBoy lib:    ~A~%" (or (getf plan :sameboy-lib) "absent"))
  (format stream "  SIDE2 binary:   ~A~%" (or (getf plan :side2-bin) "absent"))
  (format stream "  cadrlet binary: ~A~%" (or (getf plan :cadrlet-bin) "absent"))
  (when (getf plan :output-path)
    (format stream "  Output archive: ~A~%" (getf plan :output-path)))
  (format stream "  Steps:~%")
  (loop for s in (getf plan :steps)
        for i from 1
        do (format stream "    ~D. ~A~%" i s))
  (finish-output stream)
  plan)

;;; ---------------------------------------------------------------------------
;;; Safe archive verification & atomic generation bundle installation
;;; ---------------------------------------------------------------------------

(defun %validate-archive-entries (entries)
  "Verify tar entry list has zero absolute paths, zero '..' traversals, and lives
under a single valid slug top-level directory. Returns that top-level directory name."
  (unless (consp entries)
    (%build-error :verify-archive "Generation bundle archive is empty"))
  (let ((top-dir nil))
    (dolist (raw entries)
      (let ((entry (string-right-trim '(#\Return #\Newline) raw)))
        (when (plusp (length entry))
          (when (char= (char entry 0) #\/)
            (%build-error :verify-archive "Refusing archive with absolute path: ~S" entry))
          (let* ((trimmed (if (and (>= (length entry) 2) (string= entry "./" :end1 2))
                              (subseq entry 2)
                              entry))
                 (parts (remove-if (lambda (p) (zerop (length p)))
                                   (%split-char trimmed #\/))))
            (when (some (lambda (p) (or (string= p "..") (string= p "."))) parts)
              (%build-error :verify-archive "Refusing archive with path traversal: ~S" entry))
            (when parts
              (let ((head (first parts)))
                (unless (%slug-p head)
                  (%build-error :verify-archive "Invalid top-level directory slug ~S in archive" head))
                (cond
                  ((null top-dir) (setf top-dir head))
                  ((string/= top-dir head)
                   (%build-error :verify-archive
                                 "Archive must contain a single top-level directory (found ~S and ~S)"
                                 top-dir head)))))))))
    (unless top-dir
      (%build-error :verify-archive "Archive contained no valid generation directory"))
    top-dir))

(defun install-generation-bundle-archive (slot bundle-path
                                          &key id (root *default-generations-root*)
                                               activate-p (trial-p t)
                                               set-known-good-p on-progress
                                               proof owner-uid peer-uid)
  "Stage and verify a private copy before publishing a sealed generation.
ROOT, OWNER-UID and PEER-UID are supplied by trusted local code. Personal
desktop installs have a distinct namespace and cannot activate on install."
  (multiple-value-bind (directory slot-key) (%slot-directory root slot)
    (when id (%world-check-id id))
    (when (and owner-uid
               (not (and (typep owner-uid '(integer 1 *)) (eq slot-key :desktop)
                         (eql owner-uid peer-uid) (not activate-p) (not set-known-good-p)
                         (member (getf proof :type) '(:registry :local)))))
      (%build-error :install-bundle "Invalid personal desktop install"))
    (%world-safe-directory directory)
    (%call-with-generation-lock directory
      (lambda ()
        (%world-install-locked directory slot-key bundle-path id owner-uid peer-uid proof
                               activate-p trial-p set-known-good-p on-progress)))))

;;; ---------------------------------------------------------------------------
;;; Desktop generation bundle builder (core + shims + assets + optional side2d)
;;; ---------------------------------------------------------------------------

(defparameter *desktop-source-roots*
  '(:generix "./" :cl-side2 "sources/cl-side2/" :cl-lblm "sources/lilac-os/"))

(defun %build-private-directory ()
  ;; Exclusive creation, also when several saves run in the same second.
  (let ((parent (or (uiop:getenvp "TMPDIR") "/tmp")))
    (sb-posix:mkdtemp (format nil "~A/lilac-build-XXXXXX"
                              (string-right-trim "/" (sb-ext:native-namestring
                                                       (truename (sb-ext:parse-native-namestring parent))))))))

(defun %build-copy-source (from to names)
  (%build-ensure-dir to #o755)
  (dolist (name names)
    (let ((src (format nil "~A/~A" from name)))
      (unless (%exists-p src)
        (%build-error :assemble "Missing generation source ~A~A" src
                      (if (equal name "cl-side2.asd") ". Set CL_SIDE2_DIR to the matching client checkout." "")))
      (%build-run "cp" (list "-a" "--" src (format nil "~A/" to)) :stage :assemble))))

(defun %build-stage-toolchain (dir)
  "Pin a clean, matching SBCL compiler, including its shipped contributed systems."
  (let* ((home (format nil "~A/toolchain/lib/sbcl" dir))
         (license (find-if #'%build-file-p '("/usr/share/doc/sbcl/COPYING"
                                             "/usr/share/doc/sbcl/copyright"
                                             "/usr/share/licenses/sbcl/license.txt"))))
    (unless (and license (%build-file-p "/usr/bin/sbcl")
                 (%build-file-p "/usr/lib/sbcl/sbcl.core")
                 (%build-dir-p "/usr/lib/sbcl/contrib"))
      (%build-error :toolchain "Install SBCL with its core, contrib and license under /usr"))
    (%build-copy-file "/usr/bin/sbcl" (format nil "~A/toolchain/bin/sbcl" dir) #o755)
    (%build-copy-file "/usr/lib/sbcl/sbcl.core" (format nil "~A/sbcl.core" home) #o644)
    (%build-run "cp" (list "-RLp" "--" "/usr/lib/sbcl/contrib" home) :stage :toolchain)
    (%build-copy-file license (format nil "~A/toolchain/COPYING" dir) #o644)
    (when (%build-file-p "/usr/share/doc/sbcl/CREDITS")
      (%build-copy-file "/usr/share/doc/sbcl/CREDITS" (format nil "~A/toolchain/CREDITS" dir) #o644))))

(defun %build-assemble-desktop-tree (plan dir prebuilt-core)
  "Capture the source and native inputs before compiling from this exact tree."
  (let ((gdir (getf plan :generix-dir))
        (os (getf plan :lilac-os-dir))
        (client (getf plan :cl-side2-dir))
        (s2 (getf plan :side2-bin))
        (sb (getf plan :sameboy-lib))
        (cbin (getf plan :cadrlet-bin))
        (cshim (getf plan :cadrlet-shim)))
    (%build-ensure-dir dir #o755)
    (%build-copy-source gdir dir '("generix.asd" "lisp" "apps" "assets" "scripts"))
    (dolist (name '("docs" "handbook"))
      (when (%build-dir-p (format nil "~A/~A" gdir name))
        (%build-copy-source gdir dir (list name))))
    (if prebuilt-core
        ;; Compatibility for callers packaging an opaque prebuilt executable.
        ;; Without compiling the staged tree we cannot attest its source paths.
        (%build-copy-file prebuilt-core (format nil "~A/generix-desktop" dir) #o755)
        (progn
          (%build-copy-source os (format nil "~A/sources/lilac-os" dir)
                              '("cl-lblm.asd" "lisp" "scripts" "plugins"))
          (%build-copy-source client (format nil "~A/sources/cl-side2" dir)
                              '("cl-side2.asd" "src"))
          (let ((glisp (%build-glisp-dir gdir)))
            (when glisp
              (%build-copy-source glisp (format nil "~A/sources/glisp" dir)
                                  '("glisp.asd" "lisp" "c"))))
          (%build-stage-toolchain dir)))
    (dolist (so *generix-bundled-shims*)
      (let ((src (format nil "~A/build/~A" gdir so)))
        (when (%build-file-p src)
          (%build-copy-file src (format nil "~A/build/~A" dir so) #o755))))
    ;; Expose generix-stream in <gen>/bin/ so it is directly on the desktop session's
    ;; PATH (regular file rather than symlink for compatibility with older lilac-hostd
    ;; symlink allowlists; its $ORIGIN/../build:$ORIGIN RPATH resolves libgenerix_quic.so).
    (let ((stream-src (format nil "~A/build/generix-stream" gdir)))
      (when (%build-file-p stream-src)
        (%build-copy-file stream-src (format nil "~A/bin/generix-stream" dir) #o755)))
    ;; Expose optional out-of-process Voyager WPE daemon in <gen>/bin/ when built.
    (let ((voyager-src (format nil "~A/build/voyager-wpe" gdir)))
      (when (%build-file-p voyager-src)
        (%build-copy-file voyager-src (format nil "~A/bin/voyager-wpe" dir) #o755)))
    ;; Expose optional out-of-process libmpv -> GXBR v2 video daemon in <gen>/bin/ when built.
    (let ((mpv-src (format nil "~A/build/generix-mpv" gdir)))
      (when (%build-file-p mpv-src)
        (%build-copy-file mpv-src (format nil "~A/bin/generix-mpv" dir) #o755)))
    ;; Expose optional out-of-process PipeWire two-stage dynamics compressor in <gen>/bin/ when built.
    (let ((comp-src (format nil "~A/build/generix-pw-comp" gdir)))
      (when (%build-file-p comp-src)
        (%build-copy-file comp-src (format nil "~A/bin/generix-pw-comp" dir) #o755)))
    (let ((roms (format nil "~A/build/bootroms" gdir)))
      (when (%build-dir-p roms)
        (%build-run "cp" (list "-a" "--" roms (format nil "~A/build/" dir)) :stage :assemble)))
    (when (and sb (%build-file-p sb))
      (%build-copy-file sb (format nil "~A/lib/libsameboy.so" dir) #o755))
    (when (and s2 (%build-file-p s2))
      (%build-copy-file s2 (format nil "~A/bin/side2d" dir) #o755)
      (dolist (name '("side2" "side2ctl"))
        (sb-posix:symlink "side2d" (format nil "~A/bin/~A" dir name))))
    (when (and cbin (%build-file-p cbin) cshim (%build-file-p cshim))
      (%build-copy-file cbin (format nil "~A/bin/cadrlet" dir) #o755)
      (%build-copy-file cshim (format nil "~A/lib/cadrlet/libcadrlet_tty.so" dir) #o755))))

(defun %build-inputs (dir)
  "Fingerprint all input bytes, modes, directory names and allowed helper links.
Reject special files and escaping symlinks before invoking any staged code."
  (let ((entries nil) (files nil))
    (labels ((walk (prefix)
               (dolist (name (sort (%directory-entries (concatenate 'string dir "/" prefix)) #'string<))
                 (let* ((rel (concatenate 'string prefix name))
                        (path (concatenate 'string dir "/" rel))
                        (mode (sb-posix:stat-mode (sb-posix:lstat path))))
                   (push (cons rel mode) entries)
                   (cond ((sb-posix:s-isdir mode) (walk (concatenate 'string rel "/")))
                         ((sb-posix:s-isreg mode) (push rel files))
                         ((and (sb-posix:s-islnk mode)
                               (member rel '("bin/side2" "bin/side2ctl") :test #'equal)
                               (equal "side2d" (sb-posix:readlink path))))
                         (t (%build-error :snapshot "Unsupported generation entry ~A" rel)))))))
      (walk ""))
    (list entries
          (loop while files
                for batch = (loop repeat 128 while files collect (pop files))
                collect (nth-value 1 (%build-run "sha256sum" (list* "--zero" "--" batch)
                                                  :directory dir :stage :snapshot))))))

(defun %build-generation-manifest (dir plan &key sbcl-version parent parent-sha256
                                                 os-snapshot os-restore-id abi-requires)
  (flet ((present (file) (%build-file-p (format nil "~A/~A" dir file))))
    (let ((shims (loop for so in *generix-bundled-shims*
                       when (present (format nil "build/~A" so)) collect so)))
      (dolist (required (if sbcl-version '("libhal_wlroots.so" "libgenerix_side2_grid.so")
                            '("libhal_wlroots.so")))
        (unless (member required shims :test #'string=)
          (%build-error :assemble "Missing required ~A in ~A/build" required dir)))
      (append (list :format 1 :slot (getf plan :slot) :id (getf plan :id)
                    :executable "generix-desktop" :arch (getf plan :arch)
                    :description (getf plan :description) :created-at (get-universal-time)
                    :git-revs (getf plan :git-revs) :shims shims
                    :has-bootroms-p (%build-dir-p (format nil "~A/build/bootroms" dir))
                    :has-sameboy-p (present "lib/libsameboy.so")
                    :has-side2-p (present "bin/side2d")
                    :has-cadrlet-p (present "bin/cadrlet"))
              (when sbcl-version
                (list :sbcl-version sbcl-version :source-roots *desktop-source-roots*
                      :build-roots (list :generix (format nil "~A/" dir)
                                         :cl-side2 (format nil "~A/sources/cl-side2/" dir)
                                         :cl-lblm (format nil "~A/sources/lilac-os/" dir))))
              (when parent (list :parent parent :parent-sha256 parent-sha256))
              (when os-snapshot (list :os-snapshot os-snapshot))
              (when os-restore-id (list :os-restore-id os-restore-id))
              (when abi-requires (list :abi-requires abi-requires))))))

(defun %build-dump-generation (dir work plan &key expected-version parent parent-sha256
                                              os-snapshot os-restore-id abi-requires)
  "Build in an isolated SBCL process, then verify the packaged worker entry point.
Return the completed manifest. No live session state crosses this boundary."
  (dolist (file '("generix.asd" "sources/cl-side2/cl-side2.asd" "sources/lilac-os/cl-lblm.asd"
                  "sources/lilac-os/scripts/build-generix-core.lisp"))
    (unless (%build-file-p (format nil "~A/~A" dir file))
      (%build-error :snapshot "No development source ~A. Start from a development generation." file)))
  (unless (%exists-p (format nil "~A/toolchain" dir))
    ;; Compatibility with a source-complete generation predating toolchain
    ;; bundling. Never silently rebuild it using a different compiler version.
    (%build-stage-toolchain dir))
  (let* ((sbcl (format nil "~A/toolchain/bin/sbcl" dir))
         (home (sb-posix:mkdtemp (format nil "~A/home-XXXXXX" work)))
         (exe (format nil "~A/generix-desktop" dir))
         (fasl-cache (and (not parent) (uiop:getenvp "LILAC_BUILD_FASL_CACHE")))
         (env (append (list "PATH=/usr/bin:/bin" "LANG=C.UTF-8" "LC_ALL=C.UTF-8"
                            (format nil "HOME=~A" home)
                            (format nil "TMPDIR=~A" work)
                            (format nil "SBCL_HOME=~A/toolchain/lib/sbcl" dir)
                            (format nil "GENERIX_DIR=~A" dir)
                            (format nil "CL_SIDE2_DIR=~A/sources/cl-side2" dir)
                            (format nil "GLISP_DIR=~A/sources/glisp" dir)
                            (format nil "GENERIX_CORE_OUT=~A" exe)
                            (if parent "LILAC_BUILD_WORLD=1" "LILAC_BUILD_WORLD=0"))
                      (when (and fasl-cache (plusp (length fasl-cache)))
                        (list (format nil "LILAC_BUILD_FASL_CACHE=~A" fasl-cache)))))
         (flags '("--noinform" "--no-sysinit" "--no-userinit" "--non-interactive"))
         (version (nth-value 1 (%build-run sbcl
                                (append flags '("--eval" "(write-string (lisp-implementation-version))"))
                                :directory dir :env env :stage :toolchain)))
         (manifest (%build-generation-manifest dir plan :sbcl-version version
                                                :parent parent :parent-sha256 parent-sha256
                                                :os-snapshot os-snapshot :os-restore-id os-restore-id
                                                :abi-requires abi-requires)))
    (when (and parent (not (equal version expected-version)))
      (%build-error :toolchain "Parent requires SBCL ~A. Found ~A. Restore its matching toolchain."
                    (or expected-version "(unknown)") version))
    (%write-data-file (format nil "~A/bundle-manifest.sexp" dir) manifest)
    (let ((inputs (%build-inputs dir)))
      (%build-run sbcl
                  (append (list "--dynamic-space-size"
                                (or (and (not parent) (uiop:getenvp "LILAC_BUILD_HEAP_MB")) "512"))
                          flags '("--eval" "(setf *compile-verbose* nil *load-verbose* nil)"
                                  "--load" "sources/lilac-os/scripts/build-generix-core.lisp"))
                  :directory dir :env env :stage :dump-core)
      (unless (%build-file-p exe)
        (%build-error :dump-core "Compiler did not produce a fresh generix-desktop"))
      (sb-posix:chmod exe #o755)
      (let ((greeting (nth-value 1 (%build-run exe '("--worker") :directory work
                                                :env env :stage :check-core))))
        (unless (string= greeting "000008(:READY)")
          (%build-error :check-core "Invalid desktop worker greeting ~S" greeting)))
      ;; The compiler or journal must not change its own inputs. Compare the
      ;; complete tree with only the newly produced executable held aside.
      (let ((saved (format nil "~A/checked-core" home)))
        (sb-posix:rename exe saved)
        (unless (equal inputs (%build-inputs dir))
          (%build-error :check-core "Generation files changed during compilation"))
        (sb-posix:rename saved exe)))
    manifest))

(defun %build-pack-tar-zst (parent-dir entry-name output-path)
  "Pack one generation and replace the output atomically after tar succeeds."
  (ensure-directories-exist (sb-ext:parse-native-namestring output-path))
  (multiple-value-bind (fd tmp) (sb-posix:mkstemp (format nil "~A.tmp.XXXXXX" output-path))
    (sb-posix:close fd)
    (unwind-protect
         (progn
           (%build-run "tar"
                       (list "--sort=name" "--owner=0" "--group=0" "--numeric-owner"
                             "--hard-dereference" "--force-local" "--zstd"
                             "-C" parent-dir "-cf" tmp "--" entry-name)
                       :stage :pack)
           (sb-posix:rename tmp output-path)
           output-path)
      (when (%exists-p tmp)
        (ignore-errors (sb-posix:unlink tmp))))))

(defun build-world-generation (working-dir id output-path
                               &key parent parent-sha256 os-snapshot os-restore-id abi-requires description on-progress)
  "Save WORKING-DIR as a new local desktop ID and return the archive path.
The caller supplies lineage from hostd. This unprivileged operation builds
only, leaving installation, policy and rollback decisions to the host."
  (when (zerop (sb-posix:geteuid))
    (%build-error :snapshot "Save World must run as the desktop user, never root"))
  (unless (and (%slug-p id) (%slug-p parent) (string/= id parent)
               (stringp parent-sha256) (= (length parent-sha256) 64)
               (every (lambda (c) (digit-char-p c 16)) parent-sha256))
    (%build-error :snapshot "Expected a new generation ID and parent ID with SHA-256"))
  (let* ((source (sb-ext:native-namestring (truename (uiop:ensure-directory-pathname working-dir))))
         (output (sb-ext:native-namestring (merge-pathnames (uiop:parse-native-namestring output-path))))
         (parent-dir (uiop:pathname-directory-pathname (sb-ext:parse-native-namestring output))))
    (ensure-directories-exist parent-dir)
    (when (uiop:string-prefix-p source (sb-ext:native-namestring (truename parent-dir)))
      (%build-error :snapshot "Write the archive outside the working tree"))
    (let* ((work (%build-private-directory))
           (dir (format nil "~A/~A" work id)))
      (unwind-protect
           (progn
             (%emit-build-progress on-progress :snapshot 1 3 :running "Capturing the working tree")
             (%build-ensure-dir dir #o755)
             (%build-run "cp" (list "-a" "--reflink=auto" "--no-preserve=links" "--"
                                    (concatenate 'string source ".") (format nil "~A/" dir))
                         :stage :snapshot)
             ;; Validate links on the private copy before writing through any
             ;; staged path. Hostd owns the descriptor and base reference.
             (unless (equal (%build-inputs dir) (%build-inputs source))
               (%build-error :snapshot "The working tree changed during capture. Save again."))
             (let* ((manifest (%read-data-file (format nil "~A/bundle-manifest.sexp" dir)))
                    (revs (copy-tree (getf manifest :git-revs)))
                    (arch #+arm64 :aarch64 #-arm64 :x86_64)
                    (plan (list :slot :desktop :id id :arch arch :git-revs revs
                                :description (or description (format nil "Local world based on ~A" parent)))))
               ;; These revisions describe the base. Never claim that a saved
               ;; user's source still exactly matches those checkouts.
               (loop for (repo info) on revs by #'cddr
                     when info do (setf (getf (getf revs repo) :dirty-p) t))
               (unless (and (eq (getf manifest :arch) arch)
                            (stringp (getf manifest :sbcl-version)))
                 (%build-error :snapshot "Missing generation compiler metadata or incompatible architecture"))
               (dolist (name '("generation.sexp" ".lilac/base.sexp" "generix-desktop"
                               "bundle-manifest.sexp"))
                 (let ((path (format nil "~A/~A" dir name)))
                   (when (%exists-p path) (sb-posix:unlink path))))
               (%emit-build-progress on-progress :snapshot 1 3 :done "Captured the working tree")
               (%emit-build-progress on-progress :dump-core 2 3 :running "Compiling the saved world")
               (%build-dump-generation dir work plan :expected-version (getf manifest :sbcl-version)
                                       :parent parent :parent-sha256 parent-sha256
                                       :os-snapshot os-snapshot :os-restore-id os-restore-id
                                       :abi-requires abi-requires))
             (%emit-build-progress on-progress :dump-core 2 3 :done "Verified the saved desktop worker")
             (%emit-build-progress on-progress :pack 3 3 :running "Packing the saved world")
             (%build-pack-tar-zst work id output)
             (%emit-build-progress on-progress :pack 3 3 :done "Saved the world archive")
             output)
        (ignore-errors (%delete-tree work))))))

(defun build-desktop-generation (plan-or-spec
                                 &key on-progress install-p activate-p (trial-p t)
                                      set-known-good-p prebuilt-core-path)
  "Build a self-contained :desktop generation bundle (.tar.zst) and optionally install it.
PLAN-OR-SPEC may be a build spec plist or a plan returned by PLAN-DESKTOP-BUILD.
PREBUILT-CORE-PATH (optional) skips SBCL core dumping (useful for tests or reusing a core).
Returns a pure-data result plist suitable for CLI --sexp or Generix GUI callers."
  (let* ((plan (if (and (listp plan-or-spec) (getf plan-or-spec :spec))
                   plan-or-spec
                   (plan-desktop-build plan-or-spec)))
         (id (getf plan :id))
         (slot (getf plan :slot))
         (gdir (getf plan :generix-dir))
         (client (getf plan :cl-side2-dir))
         (out-path (getf plan :output-path))
         (groot (getf plan :generations-root))
         (rebuild (getf plan :rebuild-shims))
         (total-steps (+ (if rebuild 1 0) 2 (if out-path 1 0) (if install-p 1 0)))
         (step 0)
         (work-dir (%build-private-directory))
         (gen-stage (format nil "~A/~A" work-dir id)))
    (unwind-protect
         (progn
           (%build-ensure-dir gen-stage #o755)
           ;; Step A: optional C shim rebuild
           (when rebuild
             (incf step)
             (%emit-build-progress on-progress :compile-shims step total-steps :running
                                   (format nil "Compiling Generix C shims in ~A" gdir))
             (%build-run "make" (list "-C" gdir "-j1"
                                      (format nil "CL_SIDE2_DIR=~A" (truename client))
                                      "SIDE2_REQUIRE_NATIVE=1" "wlroots" "kms" "wl-bridge" "quic" "gxbr-client" "stream" "shader" "font"
                                      "pty" "term" "ts" "side2" "gamepad" "gbc" "microbench" "relay")
                         :env (sb-ext:posix-environ) :stage :compile-shims)
             (%emit-build-progress on-progress :compile-shims step total-steps :done
                                   "Compiled Generix C shims"))
           (incf step)
           (%emit-build-progress on-progress :assemble step total-steps :running
                                 (format nil "Staging sources and native files for ~A" id))
           (%build-assemble-desktop-tree plan gen-stage prebuilt-core-path)
           (%build-inputs gen-stage)
           (%emit-build-progress on-progress :assemble step total-steps :done "Staged generation files")
           (incf step)
           (%emit-build-progress on-progress :dump-core step total-steps :running
                                 (if prebuilt-core-path "Using prebuilt desktop core"
                                     "Compiling staged generation sources"))
           (let* ((manifest (if prebuilt-core-path
                                (let ((fields (%build-generation-manifest gen-stage plan)))
                                  (%write-data-file (format nil "~A/bundle-manifest.sexp" gen-stage) fields)
                                  fields)
                                (%build-dump-generation gen-stage work-dir plan)))
                  (archive-path (or out-path (format nil "~A/~A.tar.zst" work-dir id)))
                  (installed-gen nil))
             (%emit-build-progress on-progress :dump-core step total-steps :done "Desktop core ready")
             ;; Step D: pack archive (either to requested output-path or temp archive for install)
             (when (or out-path install-p)
               (when out-path
                 (incf step)
                 (%emit-build-progress on-progress :pack step total-steps :running
                                       (format nil "Packing bundle archive ~A" out-path)))
               (%build-pack-tar-zst work-dir id archive-path)
               (when out-path
                 (%emit-build-progress on-progress :pack step total-steps :done
                                       (format nil "Wrote ~A (~D bytes)"
                                               out-path (or (%build-file-size out-path) 0)))))
             ;; Step E: optional install into generations root
             (when install-p
               (incf step)
               (%emit-build-progress on-progress :install step total-steps :running
                                     (format nil "Installing ~A into ~A/~(~A~)" id groot slot))
               (setf installed-gen
                     (install-generation-bundle-archive slot archive-path
                                                        :id id
                                                        :root groot
                                                        :activate-p activate-p
                                                        :trial-p trial-p
                                                        :set-known-good-p set-known-good-p))
               (%emit-build-progress on-progress :install step total-steps :done
                                     (format nil "Installed ~(~A~)/~A" slot id)))
             (list :ok t
                   :slot slot
                   :id id
                   :arch (getf plan :arch)
                   :output-path out-path
                   :archive-bytes (when out-path (%build-file-size out-path))
                   :installed-dir (when install-p
                                    (format nil "~A/~(~A~)/~A" groot slot id))
                   :active-p (and installed-gen (os-generation-active-p installed-gen))
                   :trial-p (and installed-gen (os-generation-trial-p installed-gen))
                   :git-revs (getf plan :git-revs)
                   :shims (getf manifest :shims)
                   :has-side2-p (getf manifest :has-side2-p)
                   :has-sameboy-p (getf manifest :has-sameboy-p))))
      (when (%exists-p work-dir)
        (ignore-errors (%delete-tree work-dir))))))

