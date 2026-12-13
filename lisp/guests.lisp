(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Pillar 4: Tiered Foreign Guest App Containment & Launcher Model (ADR-008)
;;;
;;; Keeps cgroup2 lifecycle/resource tracking orthogonal to bubblewrap (bwrap)
;;; namespace sandboxing across three explicit trust tiers:
;;;   :STRICT      — tight bwrap sandbox (browsers, chat, untrusted GUI apps)
;;;   :WORKSPACE   — bwrap with explicit project/media/GPU/audio grants
;;;   :PASSTHROUGH — zero bwrap cage; direct exec with cgroup2 tracking,
;;;                  structured log capture, and optional RT-audio hints
;;;                  (Steam/Proton, DAWs, trusted heavy native tools)
;;; ---------------------------------------------------------------------------

(defparameter *default-system-guests-dir* "/etc/lilac/guests.d"
  "System-wide directory of pure-data foreign guest specs (*.lisp / *.sexp).")

(defparameter *default-user-guests-dir* "~/.config/lilac/guests.d"
  "Per-user directory of pure-data foreign guest specs (expanded relative to HOME).")

(defparameter *guest-allowed-runtimes* '(:native :flatpak :appimage))
(defparameter *guest-allowed-tiers* '(:strict :workspace :passthrough))
(defparameter *guest-allowed-cgroup-keys*
  '((:memory-max . "memory.max")
    (:memory-high . "memory.high")
    (:cpu-max . "cpu.max")
    (:cpu-weight . "cpu.weight")
    (:pids-max . "pids.max")
    (:io-max . "io.max")))

;;; ---------------------------------------------------------------------------
;;; Condition
;;; ---------------------------------------------------------------------------

(define-condition guest-launch-error (error)
  ((guest   :initarg :guest   :reader guest-launch-error-guest   :initform nil)
   (message :initarg :message :reader guest-launch-error-message :initform ""))
  (:report (lambda (condition stream)
             (if (guest-launch-error-guest condition)
                 (format stream "Foreign guest ~S error: ~A"
                         (guest-launch-error-guest condition)
                         (guest-launch-error-message condition))
                 (format stream "Foreign guest error: ~A"
                         (guest-launch-error-message condition)))))
  (:documentation "Signaled when a foreign guest specification, launch plan, or launch fails validation or safety checks."))

(defun %guest-error (guest control &rest args)
  (error 'guest-launch-error
         :guest guest
         :message (apply #'format nil control args)))

;;; ---------------------------------------------------------------------------
;;; Foreign Guest Descriptor & Registry
;;; ---------------------------------------------------------------------------

(defclass foreign-guest-app ()
  ((name            :initarg :name            :reader guest-name)
   (runtime         :initarg :runtime         :reader guest-runtime         :initform :native)
   (tier            :initarg :tier            :reader guest-tier            :initform :strict)
   (command         :initarg :command         :reader guest-command         :initform nil)
   (wayland-p       :initarg :wayland-p       :reader guest-wayland-p       :initform t)
   (network-p       :initarg :network-p       :reader guest-network-p       :initform t)
   (gpu-p           :initarg :gpu-p           :reader guest-gpu-p           :initform nil)
   (audio-p         :initarg :audio-p         :reader guest-audio-p         :initform nil)
   (xwayland-p      :initarg :xwayland-p      :reader guest-xwayland-p      :initform nil)
   (input-devices-p :initarg :input-devices-p :reader guest-input-devices-p :initform nil)
   (rt-audio-p      :initarg :rt-audio-p      :reader guest-rt-audio-p      :initform nil)
   (shared-paths    :initarg :shared-paths    :reader guest-shared-paths    :initform nil)
   (ro-paths        :initarg :ro-paths        :reader guest-ro-paths        :initform nil)
   (rw-paths        :initarg :rw-paths        :reader guest-rw-paths        :initform nil)
   (env             :initarg :env             :reader guest-env             :initform nil)
   (working-dir     :initarg :working-dir     :reader guest-working-dir     :initform nil)
   (description     :initarg :description     :reader guest-description     :initform "")
   (cgroup-limits   :initarg :cgroup-limits   :reader guest-cgroup-limits   :initform nil))
  (:documentation "Descriptor for a non-Lisp Linux application (browser, game, DAW, etc.)
hosted under LILAC's tiered Pillar 4 containment model (ADR-008)."))

(defvar *foreign-guests* (make-hash-table :test #'eq)
  "Registry of defined FOREIGN-GUEST-APP descriptors.")

(defun %guest-normalize-name (name)
  "Normalize a guest name (keyword, symbol, or non-empty string) to a symbol."
  (cond
    ((keywordp name) name)
    ((and (symbolp name) name) name)
    ((stringp name)
     (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) name))
            (clean (if (and (plusp (length trimmed)) (char= (char trimmed 0) #\:))
                       (subseq trimmed 1)
                       trimmed)))
       (when (plusp (length clean))
         (intern (string-upcase clean) :keyword))))
    (t nil)))

(defun %register-foreign-guest (guest)
  (let ((key (guest-name guest)))
    (setf (gethash key *foreign-guests*) guest)
    guest))

(defun clear-foreign-guests ()
  (clrhash *foreign-guests*))

(defun find-foreign-guest (name)
  "Look up a registered FOREIGN-GUEST-APP by keyword, symbol, or string name."
  (or (when (symbolp name)
        (gethash name *foreign-guests*))
      (let ((norm (%guest-normalize-name name)))
        (when norm
          (or (gethash norm *foreign-guests*)
              (let ((target (symbol-name norm)))
                (maphash (lambda (k v)
                           (when (string-equal (symbol-name k) target)
                             (return-from find-foreign-guest v)))
                         *foreign-guests*)
                nil))))))

(defun list-foreign-guests ()
  (let ((acc '()))
    (maphash (lambda (_k v) (declare (ignore _k)) (push v acc)) *foreign-guests*)
    (sort acc #'string< :key (lambda (g) (symbol-name (guest-name g))))))

(defmacro define-foreign-guest (name &key (runtime :native)
                                          (tier :strict)
                                          command
                                          (wayland-p t)
                                          (network-p t)
                                          gpu-p
                                          audio-p
                                          xwayland-p
                                          input-devices-p
                                          rt-audio-p
                                          shared-paths
                                          ro-paths
                                          rw-paths
                                          env
                                          working-dir
                                          (description "")
                                          cgroup-limits)
  "Register a contained foreign Linux application descriptor."
  (let ((sym-name (if (stringp name)
                      (or (%guest-normalize-name name)
                          (error "Invalid guest name ~S" name))
                      name)))
    `(%register-foreign-guest
      (make-instance 'foreign-guest-app
                     :name ',sym-name
                     :runtime ,runtime
                     :tier ,tier
                     :command ,command
                     :wayland-p ,wayland-p
                     :network-p ,network-p
                     :gpu-p ,gpu-p
                     :audio-p ,audio-p
                     :xwayland-p ,xwayland-p
                     :input-devices-p ,input-devices-p
                     :rt-audio-p ,rt-audio-p
                     :shared-paths ,shared-paths
                     :ro-paths ,ro-paths
                     :rw-paths ,rw-paths
                     :env ,env
                     :working-dir ,working-dir
                     :description ,description
                     :cgroup-limits ,cgroup-limits))))

;;; ---------------------------------------------------------------------------
;;; Path, Environment, Slug & Binary Validation Helpers
;;; ---------------------------------------------------------------------------

(defun %guest-default-home ()
  (let* ((env-home (sb-ext:posix-getenv "HOME"))
         (trimmed-env (when (and (stringp env-home) (plusp (length env-home))
                                 (char= (char env-home 0) #\/))
                        (if (> (length env-home) 1)
                            (string-right-trim "/" env-home)
                            env-home))))
    (cond
      ((and trimmed-env (not (string= trimmed-env "/")))
       trimmed-env)
      (t
       (let* ((dir (namestring (user-homedir-pathname)))
              (trimmed (when (and (plusp (length dir)) (char= (char dir 0) #\/))
                         (if (> (length dir) 1) (string-right-trim "/" dir) dir))))
         (if (and trimmed (not (string= trimmed "/")))
             trimmed
             "/home/guest"))))))

(defun %guest-contains-bad-chars-p (str &key allow-newline)
  (or (not (stringp str))
      (some (lambda (ch)
              (or (char= ch #\Nul)
                  (and (not allow-newline)
                       (or (char= ch #\Newline) (char= ch #\Return)))))
            str)))

(defun %guest-has-dotdot-component-p (path)
  (loop with len = (length path)
        with start = 0
        for slash = (position #\/ path :start start)
        for end = (or slash len)
        for comp = (subseq path start end)
        when (string= comp "..")
          do (return t)
        do (if slash
               (setf start (1+ slash))
               (return nil))))

(defun %guest-normalize-trailing-slash (path)
  (if (and (> (length path) 1)
           (char= (char path (1- (length path))) #\/))
      (let ((trimmed (string-right-trim "/" path)))
        (if (zerop (length trimmed)) "/" trimmed))
      path))

(defun %guest-expand-tilde (path home)
  "Expand leading '~' or '~/' against HOME."
  (cond
    ((string= path "~") home)
    ((and (>= (length path) 2)
          (char= (char path 0) #\~)
          (char= (char path 1) #\/))
     (format nil "~A~A"
             (string-right-trim "/" home)
             (subseq path 1)))
    (t path)))

(defun %guest-validate-path (guest path label &key home allow-tilde)
  "Validate PATH as a safe absolute path with no '..' components or NUL/CR/LF.
When ALLOW-TILDE is true, expands leading '~/' against HOME before checking."
  (unless (and (stringp path) (plusp (length path)))
    (%guest-error guest "~A must be a non-empty path string, got ~S" label path))
  (when (%guest-contains-bad-chars-p path)
    (%guest-error guest "~A contains forbidden NUL/newline characters: ~S" label path))
  (when (%guest-has-dotdot-component-p path)
    (%guest-error guest "~A must not contain '..' path traversal components: ~S" label path))
  (let* ((expanded (if (and allow-tilde home)
                       (%guest-expand-tilde path home)
                       path)))
    (unless (and (plusp (length expanded)) (char= (char expanded 0) #\/))
      (%guest-error guest "~A must be an absolute path: ~S" label path))
    (when (%guest-has-dotdot-component-p expanded)
      (%guest-error guest "~A contains '..' path traversal components after expansion: ~S" label expanded))
    (%guest-normalize-trailing-slash expanded)))

(defun %guest-parse-bind-entry (guest entry label home)
  "Parse one bind-path entry: string, (src . dst), or (src dst). Returns (src . dst)."
  (cond
    ((stringp entry)
     (let ((p (%guest-validate-path guest entry label :home home :allow-tilde t)))
       (cons p p)))
    ((and (consp entry) (stringp (car entry)) (stringp (cdr entry)))
     (cons (%guest-validate-path guest (car entry) (format nil "~A source" label) :home home :allow-tilde t)
           (%guest-validate-path guest (cdr entry) (format nil "~A target" label) :home home :allow-tilde t)))
    ((and (consp entry) (%proper-list-p entry) (= (length entry) 2)
          (stringp (first entry)) (stringp (second entry)))
     (cons (%guest-validate-path guest (first entry) (format nil "~A source" label) :home home :allow-tilde t)
           (%guest-validate-path guest (second entry) (format nil "~A target" label) :home home :allow-tilde t)))
    (t
     (%guest-error guest "Invalid ~A entry ~S (expected path string or (src . dst) pair)" label entry))))

(defun %guest-parse-bind-list (guest entries label home)
  (unless (%proper-list-p entries)
    (%guest-error guest "~A must be a proper list, got ~S" label entries))
  (mapcar (lambda (entry) (%guest-parse-bind-entry guest entry label home)) entries))

(defun %guest-dedup-pairs (pairs)
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (p pairs (nreverse out))
      (unless (gethash p seen)
        (setf (gethash p seen) t)
        (push p out)))))

(defun %guest-validate-env-name (guest key)
  (unless (and (stringp key)
               (plusp (length key))
               (not (%guest-contains-bad-chars-p key))
               (not (find #\= key)))
    (%guest-error guest "Invalid environment variable name ~S" key))
  key)

(defun %guest-parse-env-list (guest entries label)
  "Normalize an env alist of (K . V) or (K V) entries into validated (K . V) pairs."
  (unless (%proper-list-p entries)
    (%guest-error guest "~A must be a proper list of (KEY . VALUE) pairs, got ~S" label entries))
  (mapcar (lambda (entry)
            (cond
              ((and (consp entry) (stringp (car entry)) (stringp (cdr entry)))
               (%guest-validate-env-name guest (car entry))
               (when (%guest-contains-bad-chars-p (cdr entry) :allow-newline t)
                 (%guest-error guest "Environment value for ~A contains NUL character" (car entry)))
               (cons (car entry) (cdr entry)))
              ((and (consp entry) (%proper-list-p entry) (= (length entry) 2)
                    (stringp (first entry)) (stringp (second entry)))
               (%guest-validate-env-name guest (first entry))
               (when (%guest-contains-bad-chars-p (second entry) :allow-newline t)
                 (%guest-error guest "Environment value for ~A contains NUL character" (first entry)))
               (cons (first entry) (second entry)))
              (t
               (%guest-error guest "Invalid ~A entry ~S (expected (\"KEY\" . \"VALUE\"))" label entry))))
          entries))

(defun %guest-merge-env (&rest alists)
  "Merge env alists left-to-right, preserving first-seen key order and replacing values."
  (let ((order nil)
        (table (make-hash-table :test #'equal)))
    (dolist (alist alists)
      (dolist (pair alist)
        (let ((k (car pair))
              (v (cdr pair)))
          (unless (nth-value 1 (gethash k table))
            (push k order))
          (setf (gethash k table) v))))
    (loop for k in (nreverse order)
          collect (cons k (gethash k table)))))

(defun %guest-host-env-alist ()
  "Parse SB-EXT:POSIX-ENVIRON into a list of (KEY . VALUE) cons pairs."
  (let ((acc nil))
    (dolist (entry (sb-ext:posix-environ) (nreverse acc))
      (let ((eq-pos (position #\= entry)))
        (when (and eq-pos (plusp eq-pos))
          (push (cons (subseq entry 0 eq-pos)
                      (subseq entry (1+ eq-pos)))
                acc))))))

(defun %guest-validate-command (guest command label &key allow-empty)
  (unless (and (%proper-list-p command) (every #'stringp command))
    (%guest-error guest "~A must be a proper list of strings, got ~S" label command))
  (when (and (not allow-empty) (null command))
    (%guest-error guest "~A must not be empty" label))
  (dolist (arg command)
    (when (and (not allow-empty) (eq arg (first command)) (zerop (length arg)))
      (%guest-error guest "~A executable must not be empty" label))
    (when (%guest-contains-bad-chars-p arg :allow-newline t)
      (%guest-error guest "~A argument contains NUL character: ~S" label arg)))
  (copy-list command))

(defun %guest-validate-cgroup-limits (guest limits)
  (when limits
    (unless (and (%proper-list-p limits) (%plist-p limits))
      (%guest-error guest ":cgroup-limits must be a property list with unique keyword keys, got ~S" limits))
    (loop for (k v) on limits by #'cddr
          do (unless (assoc k *guest-allowed-cgroup-keys* :test #'eq)
               (%guest-error guest "Unsupported cgroup limit key ~S (allowed: ~{~S~^, ~})"
                             k (mapcar #'car *guest-allowed-cgroup-keys*)))
             (unless (or (and (stringp v)
                              (plusp (length v))
                              (not (%guest-contains-bad-chars-p v)))
                         (and (integerp v) (>= v 0)))
               (%guest-error guest "Invalid value ~S for cgroup limit ~S" v k)))
    (copy-list limits)))

(defun %guest-slug (name)
  "Produce a safe lowercase ASCII cgroup slug from guest NAME."
  (let* ((raw (string-downcase (symbol-name name)))
         (out (make-string-output-stream)))
    (loop for ch across raw
          do (write-char (if (or (char<= #\a ch #\z)
                                 (char<= #\0 ch #\9)
                                 (char= ch #\-)
                                 (char= ch #\_))
                             ch
                             #\-)
                         out))
    (let ((slug (string-trim "-" (get-output-stream-string out))))
      (if (plusp (length slug)) slug "app"))))

(defun %guest-path-exists-p (path)
  (and (stringp path)
       (plusp (length path))
       (handler-case (progn (sb-posix:stat path) t)
         (error () nil))))

(defun %guest-executable-p (path)
  (and (stringp path)
       (plusp (length path))
       (handler-case
           (let ((st (sb-posix:stat path)))
             (and (sb-posix:s-isreg (sb-posix:stat-mode st))
                  (zerop (sb-posix:access path sb-posix:x-ok))))
         (error () nil))))

(defun %guest-flatpak-app-command (guest command flatpak-path)
  "Extract the app-id + args tail when COMMAND already begins with \"flatpak\" \"run\"."
  (let ((head (first command)))
    (if (and (>= (length command) 2)
             (string= (second command) "run")
             (or (string= head "flatpak")
                 (string= head flatpak-path)
                 (and (>= (length head) 8)
                      (string= head "/flatpak" :start1 (- (length head) 8)))))
        (let ((tail (cddr command)))
          (unless tail
            (%guest-error guest "Flatpak command ~S is missing an application ID after \"run\"" command))
          tail)
        command)))

;;; ---------------------------------------------------------------------------
;;; Pure, Deterministic Launch Planner (ADR-008)
;;; ---------------------------------------------------------------------------

(defclass guest-launch-plan ()
  ((guest       :initarg :guest       :reader guest-plan-guest)
   (tier        :initarg :tier        :reader guest-plan-tier)
   (argv        :initarg :argv        :reader guest-plan-argv)
   (env         :initarg :env         :reader guest-plan-env         :initform nil)
   (working-dir :initarg :working-dir :reader guest-plan-working-dir :initform nil)
   (isolation   :initarg :isolation   :reader guest-plan-isolation   :initform nil)
   (warnings    :initarg :warnings    :reader guest-plan-warnings    :initform nil)
   (cgroup      :initarg :cgroup      :reader guest-plan-cgroup      :initform nil))
  (:documentation "Pure, deterministic, auditable launch plan for a FOREIGN-GUEST-APP."))

(defun %guest-resolve (guest)
  (cond
    ((typep guest 'foreign-guest-app) guest)
    ((or (symbolp guest) (stringp guest))
     (or (find-foreign-guest guest)
         (%guest-error guest "Unknown foreign guest ~S" guest)))
    (t (%guest-error guest "Expected a FOREIGN-GUEST-APP or registered name, got ~S" guest))))

(defun %guest-plan-flatpak (guest gname tier command extra-args flatpak-path
                            ro-pairs rw-pairs merged-custom-env
                            effective-home effective-runtime-dir
                            effective-display effective-wayland-display
                            effective-wd cgroup-path cgroup-limits
                            check-binaries warnings)
  (when check-binaries
    (unless (%guest-executable-p flatpak-path)
      (%guest-error gname "Flatpak binary ~A is missing or not executable (refusing to downgrade tier ~S)"
                    flatpak-path tier)))
  (let* ((app-cmd (%guest-flatpak-app-command gname command flatpak-path))
         (argv (list flatpak-path "run"))
         (sandboxed-p (not (eq tier :passthrough)))
         (sandbox (if sandboxed-p :flatpak :none))
         (base-env (%guest-host-env-alist))
         (override-env nil))
    (when (and effective-home (not (assoc "HOME" base-env :test #'string=)))
      (push (cons "HOME" effective-home) override-env))
    (when (and (guest-wayland-p guest)
               (or (null effective-wayland-display) (zerop (length effective-wayland-display))))
      (push "Wayland is enabled on guest, but WAYLAND_DISPLAY is unset." warnings))
    (when (and (guest-xwayland-p guest)
               (or (null effective-display) (zerop (length effective-display))))
      (push "XWayland is enabled on guest, but DISPLAY is unset." warnings))
    (when (and (guest-rt-audio-p guest) (not (eq tier :passthrough)))
      (push "Real-time audio (:rt-audio-p t) typically requires :passthrough tier." warnings))
    (cond
      ((eq tier :strict)
       (setf argv
             (append argv
                     (list (if (guest-network-p guest) "--share=network" "--unshare=network")
                           (if (guest-wayland-p guest) "--socket=wayland" "--nosocket=wayland")
                           (if (guest-xwayland-p guest) "--socket=x11" "--nosocket=x11")
                           (if (guest-gpu-p guest) "--device=dri" "--nodevice=dri"))
                     (when (guest-audio-p guest) (list "--socket=pulseaudio"))
                     (when (guest-input-devices-p guest) (list "--device=input"))
                     (mapcar (lambda (p) (format nil "--filesystem=~A:ro" (car p))) ro-pairs)
                     (mapcar (lambda (p) (format nil "--filesystem=~A" (car p))) rw-pairs)
                     (mapcar (lambda (kv) (format nil "--env=~A=~A" (car kv) (cdr kv))) merged-custom-env)
                     app-cmd
                     extra-args)))
      ((eq tier :workspace)
       (setf argv
             (append argv
                     (list (if (guest-network-p guest) "--share=network" "--unshare=network")
                           (if (guest-wayland-p guest) "--socket=wayland" "--nosocket=wayland"))
                     (when (guest-xwayland-p guest) (list "--socket=x11"))
                     (when (guest-gpu-p guest) (list "--device=dri"))
                     (when (guest-audio-p guest) (list "--socket=pulseaudio"))
                     (when (guest-input-devices-p guest) (list "--device=input"))
                     (mapcar (lambda (p) (format nil "--filesystem=~A:ro" (car p))) ro-pairs)
                     (mapcar (lambda (p) (format nil "--filesystem=~A" (car p))) rw-pairs)
                     (mapcar (lambda (kv) (format nil "--env=~A=~A" (car kv) (cdr kv))) merged-custom-env)
                     app-cmd
                     extra-args)))
      (t ;; :passthrough
       (setf argv
             (append argv
                     (mapcar (lambda (kv) (format nil "--env=~A=~A" (car kv) (cdr kv))) merged-custom-env)
                     app-cmd
                     extra-args))))
    (when (and effective-runtime-dir (plusp (length effective-runtime-dir)))
      (push (cons "XDG_RUNTIME_DIR" effective-runtime-dir) override-env))
    (when (and (guest-wayland-p guest) effective-wayland-display (plusp (length effective-wayland-display)))
      (push (cons "WAYLAND_DISPLAY" effective-wayland-display) override-env))
    (when (and (guest-xwayland-p guest) effective-display (plusp (length effective-display)))
      (push (cons "DISPLAY" effective-display) override-env))
    (let* ((final-env (%guest-merge-env base-env (nreverse override-env) merged-custom-env))
           (rt-p (and (guest-rt-audio-p guest) t))
           (iso (append (list :sandboxed-p sandboxed-p
                              :sandbox sandbox
                              :network-p (and (guest-network-p guest) t)
                              :wayland-p (and (guest-wayland-p guest) t)
                              :gpu-p (and (guest-gpu-p guest) t)
                              :audio-p (and (guest-audio-p guest) t)
                              :xwayland-p (and (guest-xwayland-p guest) t)
                              :input-devices-p (and (guest-input-devices-p guest) t)
                              :rt-audio-p rt-p)
                        (when rt-p (list :rt-audio t))
                        (list :cgroup-limits cgroup-limits))))
      (make-instance 'guest-launch-plan
                     :guest guest
                     :tier tier
                     :argv argv
                     :env final-env
                     :working-dir effective-wd
                     :isolation iso
                     :warnings (nreverse warnings)
                     :cgroup cgroup-path))))

(defun %guest-plan-bwrap (guest gname runtime tier command extra-args bwrap-path
                          ro-pairs rw-pairs merged-custom-env
                          effective-home effective-runtime-dir
                          effective-display effective-wayland-display
                          effective-wd cgroup-path cgroup-limits
                          check-binaries warnings)
  ;; Never silently downgrade :strict or :workspace when bwrap is unavailable!
  (when check-binaries
    (unless (%guest-executable-p bwrap-path)
      (%guest-error gname
                    "Bubblewrap binary ~A is missing or not executable; refusing to downgrade tier ~S to :PASSTHROUGH"
                    bwrap-path tier)))
  (when (string= effective-home "/")
    (%guest-error gname "Sandbox home directory must not be \"/\""))
  (let ((args (list bwrap-path))
        (base-env (list (cons "HOME" effective-home)
                        (cons "PATH" "/usr/local/bin:/usr/bin:/bin")
                        (cons "LANG" "C.UTF-8"))))
    (flet ((emit (&rest items)
             (setf args (nconc args (copy-list items)))))
      ;; Tier-specific namespace isolation
      (cond
        ((eq tier :strict)
         (emit "--unshare-all" "--die-with-parent" "--new-session" "--clearenv")
         (when (guest-network-p guest)
           (emit "--share-net")))
        ((eq tier :workspace)
         (emit "--unshare-pid" "--unshare-uts" "--unshare-ipc" "--die-with-parent" "--clearenv")
         (unless (guest-network-p guest)
           (emit "--unshare-net"))))
      ;; Minimal read-only OS base & merged-usr symlinks, private /tmp, /run, and empty $HOME
      (emit "--ro-bind" "/usr" "/usr"
            "--symlink" "usr/lib" "/lib"
            "--symlink" "usr/lib" "/lib64"
            "--symlink" "usr/bin" "/bin"
            "--symlink" "usr/bin" "/sbin"
            "--ro-bind" "/etc" "/etc"
            "--proc" "/proc"
            "--dev" "/dev"
            "--tmpfs" "/tmp"
            "--tmpfs" "/run"
            "--tmpfs" effective-home)
      ;; Optional GPU
      (when (guest-gpu-p guest)
        (emit "--dev-bind" "/dev/dri" "/dev/dri"))
      ;; Optional Wayland socket
      (when (guest-wayland-p guest)
        (cond
          ((and effective-runtime-dir (plusp (length effective-runtime-dir))
                effective-wayland-display (plusp (length effective-wayland-display)))
           (when (or (find #\/ effective-wayland-display)
                     (%guest-contains-bad-chars-p effective-wayland-display)
                     (string= effective-wayland-display ".."))
             (%guest-error gname "Invalid WAYLAND_DISPLAY socket name ~S" effective-wayland-display))
           (let ((sock (format nil "~A/~A"
                               (string-right-trim "/" effective-runtime-dir)
                               effective-wayland-display)))
             (if (or (not check-binaries) (%guest-path-exists-p sock))
                 (progn
                   (emit "--bind" sock sock)
                   (setf base-env (append base-env
                                          (list (cons "XDG_RUNTIME_DIR" effective-runtime-dir)
                                                (cons "WAYLAND_DISPLAY" effective-wayland-display)))))
                 (push (format nil "Wayland socket ~A does not exist; skipping bind." sock) warnings))))
          (t
           (push "Wayland is enabled on guest, but WAYLAND_DISPLAY or XDG_RUNTIME_DIR is unset." warnings))))
      ;; Optional PipeWire / PulseAudio socket
      (when (guest-audio-p guest)
        (if (and effective-runtime-dir (plusp (length effective-runtime-dir)))
            (let* ((rdir (string-right-trim "/" effective-runtime-dir))
                   (pw-sock (format nil "~A/pipewire-0" rdir))
                   (pulse-dir (format nil "~A/pulse" rdir)))
              (if (or (not check-binaries) (%guest-path-exists-p pw-sock))
                  (progn
                    (emit "--bind" pw-sock pw-sock)
                    (unless (assoc "XDG_RUNTIME_DIR" base-env :test #'string=)
                      (setf base-env (append base-env (list (cons "XDG_RUNTIME_DIR" effective-runtime-dir))))))
                  (push (format nil "PipeWire socket ~A not found; audio may be unavailable." pw-sock) warnings))
              (when (and check-binaries (%guest-path-exists-p pulse-dir))
                (emit "--bind" pulse-dir pulse-dir)))
            (push "Audio is enabled on guest, but XDG_RUNTIME_DIR is unset." warnings)))
      ;; Optional XWayland
      (when (guest-xwayland-p guest)
        (if (and effective-display (plusp (length effective-display)))
            (progn
              (when (%guest-contains-bad-chars-p effective-display)
                (%guest-error gname "Invalid DISPLAY value ~S" effective-display))
              (if (or (not check-binaries) (%guest-path-exists-p "/tmp/.X11-unix"))
                  (emit "--ro-bind" "/tmp/.X11-unix" "/tmp/.X11-unix")
                  (push "X11 socket directory /tmp/.X11-unix not found; skipping bind." warnings))
              (setf base-env (append base-env (list (cons "DISPLAY" effective-display)))))
            (push "XWayland is enabled on guest, but DISPLAY is unset." warnings)))
      ;; Optional /dev/input
      (when (guest-input-devices-p guest)
        (emit "--dev-bind" "/dev/input" "/dev/input"))
      ;; AppImage support without host FUSE inside bwrap
      (when (eq runtime :appimage)
        (setf base-env (append base-env (list (cons "APPIMAGE_EXTRACT_AND_RUN" "1")))))
      ;; RT-audio warning inside bwrap
      (when (guest-rt-audio-p guest)
        (push (format nil "Real-time audio (:rt-audio-p t) on tier ~S may lack RLIMIT_RTPRIO/MEMLOCK; prefer :passthrough for DAWs."
                      tier)
              warnings))
      ;; Explicit RO and RW/shared binds
      (dolist (pair ro-pairs)
        (emit "--ro-bind" (car pair) (cdr pair)))
      (dolist (pair rw-pairs)
        (emit "--bind" (car pair) (cdr pair)))
      ;; Merged sanitized environment via --setenv
      (let ((final-env (%guest-merge-env base-env merged-custom-env)))
        (dolist (kv final-env)
          (emit "--setenv" (car kv) (cdr kv)))
        (when effective-wd
          (emit "--chdir" effective-wd))
        (emit "--")
        (setf args (nconc args (copy-list command) (copy-list extra-args)))
        (let* ((rt-p (and (guest-rt-audio-p guest) t))
               (iso (append (list :sandboxed-p t
                                  :sandbox :bwrap
                                  :network-p (and (guest-network-p guest) t)
                                  :wayland-p (and (guest-wayland-p guest) t)
                                  :gpu-p (and (guest-gpu-p guest) t)
                                  :audio-p (and (guest-audio-p guest) t)
                                  :xwayland-p (and (guest-xwayland-p guest) t)
                                  :input-devices-p (and (guest-input-devices-p guest) t)
                                  :rt-audio-p rt-p)
                            (when rt-p (list :rt-audio t))
                            (list :cgroup-limits cgroup-limits))))
          (make-instance 'guest-launch-plan
                         :guest guest
                         :tier tier
                         :argv args
                         :env final-env
                         :working-dir effective-wd
                         :isolation iso
                         :warnings (nreverse warnings)
                         :cgroup cgroup-path))))))

(defun %guest-plan-passthrough (guest gname command extra-args merged-custom-env
                                effective-home home-supplied-p
                                effective-runtime-dir runtime-dir-supplied-p
                                effective-display display-supplied-p
                                effective-wayland-display wayland-display-supplied-p
                                effective-wd cgroup-path cgroup-limits warnings)
  (declare (ignore gname))
  (let* ((host-env (%guest-host-env-alist))
         (explicit-overrides nil)
         (rt-hints nil)
         (rt-p (and (guest-rt-audio-p guest) t)))
    (when (and home-supplied-p effective-home)
      (push (cons "HOME" effective-home) explicit-overrides))
    (when (and runtime-dir-supplied-p effective-runtime-dir (plusp (length effective-runtime-dir)))
      (push (cons "XDG_RUNTIME_DIR" effective-runtime-dir) explicit-overrides))
    (when (and display-supplied-p effective-display (plusp (length effective-display)))
      (push (cons "DISPLAY" effective-display) explicit-overrides))
    (when (and wayland-display-supplied-p effective-wayland-display (plusp (length effective-wayland-display)))
      (push (cons "WAYLAND_DISPLAY" effective-wayland-display) explicit-overrides))
    (when rt-p
      (unless (or (assoc "PIPEWIRE_LATENCY" host-env :test #'string=)
                  (assoc "PIPEWIRE_LATENCY" merged-custom-env :test #'string=))
        (push (cons "PIPEWIRE_LATENCY" "128/48000") rt-hints))
      (push (cons "LILAC_RT_AUDIO" "1") rt-hints))
    (let* ((final-env (%guest-merge-env host-env
                                        (nreverse explicit-overrides)
                                        (nreverse rt-hints)
                                        merged-custom-env))
           (argv (append (copy-list command) (copy-list extra-args)))
           (iso (append (list :sandboxed-p nil
                              :sandbox :none
                              :network-p (and (guest-network-p guest) t)
                              :wayland-p (and (guest-wayland-p guest) t)
                              :gpu-p (and (guest-gpu-p guest) t)
                              :audio-p (and (guest-audio-p guest) t)
                              :xwayland-p (and (guest-xwayland-p guest) t)
                              :input-devices-p (and (guest-input-devices-p guest) t)
                              :rt-audio-p rt-p)
                        (when rt-p (list :rt-audio t))
                        (list :cgroup-limits cgroup-limits))))
      (make-instance 'guest-launch-plan
                     :guest guest
                     :tier :passthrough
                     :argv argv
                     :env final-env
                     :working-dir effective-wd
                     :isolation iso
                     :warnings (nreverse warnings)
                     :cgroup cgroup-path))))

(defun plan-foreign-guest-launch
    (guest &key extra-args
                env-alist
                (bwrap-path "/usr/bin/bwrap")
                (flatpak-path "/usr/bin/flatpak")
                (runtime-dir nil runtime-dir-supplied-p)
                (home nil home-supplied-p)
                (display nil display-supplied-p)
                (wayland-display nil wayland-display-supplied-p)
                cgroup-root
                check-binaries)
  "Compute a pure, deterministic GUEST-LAUNCH-PLAN for GUEST (instance or registered name).
Signals GUEST-LAUNCH-ERROR on invalid descriptors, unsafe paths, or missing sandbox
binaries when CHECK-BINARIES is true. Never silently downgrades :STRICT or :WORKSPACE
to :PASSTHROUGH."
  (let* ((resolved (%guest-resolve guest))
         (gname (guest-name resolved))
         (runtime (guest-runtime resolved))
         (tier (guest-tier resolved)))
    (unless (member runtime *guest-allowed-runtimes* :test #'eq)
      (%guest-error gname "Unsupported guest runtime ~S (allowed: ~{~S~^, ~})"
                    runtime *guest-allowed-runtimes*))
    (unless (member tier *guest-allowed-tiers* :test #'eq)
      (%guest-error gname "Unsupported guest tier ~S (allowed: ~{~S~^, ~})"
                    tier *guest-allowed-tiers*))
    (let* ((command (%guest-validate-command gname (guest-command resolved) "Guest command"))
           (extra (%guest-validate-command gname extra-args "extra-args" :allow-empty t))
           (effective-home (if (and home-supplied-p home)
                               (%guest-validate-path gname home ":home")
                               (%guest-validate-path gname (%guest-default-home) "HOME")))
           (raw-runtime-dir (if runtime-dir-supplied-p
                                runtime-dir
                                (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
           (effective-runtime-dir (when (and raw-runtime-dir (plusp (length raw-runtime-dir)))
                                    (%guest-validate-path gname raw-runtime-dir ":runtime-dir")))
           (effective-display (if display-supplied-p
                                  display
                                  (sb-ext:posix-getenv "DISPLAY")))
           (effective-wayland-display (if wayland-display-supplied-p
                                          wayland-display
                                          (sb-ext:posix-getenv "WAYLAND_DISPLAY")))
           (effective-wd (when (guest-working-dir resolved)
                           (%guest-validate-path gname (guest-working-dir resolved) ":working-dir"
                                                 :home effective-home :allow-tilde t)))
           (ro-pairs (%guest-dedup-pairs
                      (%guest-parse-bind-list gname (guest-ro-paths resolved) ":ro-paths" effective-home)))
           (rw-pairs (%guest-dedup-pairs
                      (append (%guest-parse-bind-list gname (guest-rw-paths resolved) ":rw-paths" effective-home)
                              (%guest-parse-bind-list gname (guest-shared-paths resolved) ":shared-paths" effective-home))))
           (guest-env-pairs (%guest-parse-env-list gname (guest-env resolved) ":env"))
           (extra-env-pairs (%guest-parse-env-list gname env-alist ":env-alist"))
           (merged-custom-env (%guest-merge-env guest-env-pairs extra-env-pairs))
           (cgroup-limits (%guest-validate-cgroup-limits gname (guest-cgroup-limits resolved)))
           (cgroup-path (when cgroup-root
                          (let ((root (%guest-validate-path gname cgroup-root ":cgroup-root")))
                            (format nil "~A/guest-~A"
                                    (string-right-trim "/" root)
                                    (%guest-slug gname)))))
           (warnings nil))
      (unless (and (stringp bwrap-path) (plusp (length bwrap-path))
                   (not (%guest-contains-bad-chars-p bwrap-path)))
        (%guest-error gname "Invalid :bwrap-path ~S" bwrap-path))
      (unless (and (stringp flatpak-path) (plusp (length flatpak-path))
                   (not (%guest-contains-bad-chars-p flatpak-path)))
        (%guest-error gname "Invalid :flatpak-path ~S" flatpak-path))
      (cond
        ((eq runtime :flatpak)
         (%guest-plan-flatpak resolved gname tier command extra flatpak-path
                              ro-pairs rw-pairs merged-custom-env
                              effective-home effective-runtime-dir
                              effective-display effective-wayland-display
                              effective-wd cgroup-path cgroup-limits
                              check-binaries warnings))
        ((eq tier :passthrough)
         (%guest-plan-passthrough resolved gname command extra merged-custom-env
                                  effective-home home-supplied-p
                                  effective-runtime-dir runtime-dir-supplied-p
                                  effective-display display-supplied-p
                                  effective-wayland-display wayland-display-supplied-p
                                  effective-wd cgroup-path cgroup-limits warnings))
        (t
         (%guest-plan-bwrap resolved gname runtime tier command extra bwrap-path
                            ro-pairs rw-pairs merged-custom-env
                            effective-home effective-runtime-dir
                            effective-display effective-wayland-display
                            effective-wd cgroup-path cgroup-limits
                            check-binaries warnings))))))

(defun %guest-shell-quote (arg)
  "Render ARG safely for human-readable preview output."
  (if (and (plusp (length arg))
           (every (lambda (ch)
                    (or (alphanumericp ch)
                        (find ch "/._-:=+@,")))
                  arg))
      arg
      (with-output-to-string (out)
        (write-char #\' out)
        (loop for ch across arg
              do (if (char= ch #\')
                     (write-string "'\"'\"'" out)
                     (write-char ch out)))
        (write-char #\' out))))

(defun render-guest-launch-plan (plan &optional stream)
  "Render a readable multi-line operator preview of PLAN.
When STREAM is NIL, return the rendered string; when STREAM is T or an output stream,
write to it and return the rendered string."
  (unless (typep plan 'guest-launch-plan)
    (%guest-error nil "Expected a GUEST-LAUNCH-PLAN, got ~S" plan))
  (let* ((guest (guest-plan-guest plan))
         (iso (guest-plan-isolation plan))
         (text
           (with-output-to-string (out)
             (format out "=== Foreign Guest Launch Plan: ~(~A~) ===~%" (guest-name guest))
             (when (and (stringp (guest-description guest))
                        (plusp (length (guest-description guest))))
               (format out "  Description: ~A~%" (guest-description guest)))
             (format out "  Tier:        ~(~A~)~%" (guest-plan-tier plan))
             (format out "  Runtime:     ~(~A~)~%" (guest-runtime guest))
             (format out "  Isolation:   sandbox=~(~A~) sandboxed=~A net=~A wayland=~A gpu=~A audio=~A xwayland=~A input=~A rt-audio=~A~%"
                     (getf iso :sandbox)
                     (if (getf iso :sandboxed-p) "yes" "no")
                     (if (getf iso :network-p) "yes" "no")
                     (if (getf iso :wayland-p) "yes" "no")
                     (if (getf iso :gpu-p) "yes" "no")
                     (if (getf iso :audio-p) "yes" "no")
                     (if (getf iso :xwayland-p) "yes" "no")
                     (if (getf iso :input-devices-p) "yes" "no")
                     (if (getf iso :rt-audio-p) "yes" "no"))
             (when (guest-plan-working-dir plan)
               (format out "  Working dir: ~A~%" (guest-plan-working-dir plan)))
             (format out "  Cgroup:      ~A~%" (or (guest-plan-cgroup plan) "(none)"))
             (when (getf iso :cgroup-limits)
               (format out "  Limits:      ~{~(~A~)=~A~^ ~}~%" (getf iso :cgroup-limits)))
             (when (guest-plan-warnings plan)
               (format out "  Warnings:~%")
               (dolist (w (guest-plan-warnings plan))
                 (format out "    - ~A~%" w)))
             (format out "  Argv:        ~{~A~^ ~}~%"
                     (mapcar #'%guest-shell-quote (guest-plan-argv plan))))))
    (cond
      ((null stream) text)
      ((eq stream t)
       (write-string text *standard-output*)
       (finish-output *standard-output*)
       text)
      (t
       (write-string text stream)
       (finish-output stream)
       text))))

;;; ---------------------------------------------------------------------------
;;; Declarative Pure-Data Guest Spec Loader (*read-eval* NIL)
;;; ---------------------------------------------------------------------------

(defvar *guest-spec-readtable*
  (let ((rt (copy-readtable nil)))
    (flet ((reject-macro (stream char)
             (declare (ignore stream))
             (%guest-error nil "Disallowed reader macro ~S in foreign guest spec" char)))
      (dolist (ch '(#\# #\' #\` #\,))
        (set-macro-character ch #'reject-macro nil rt)))
    rt)
  "Standard readtable stripped of #, ', `, and , for pure-data foreign guest specs.")

(defparameter *guest-spec-allowed-keys*
  '(:name :runtime :tier :command :wayland-p :network-p :gpu-p :audio-p
    :xwayland-p :input-devices-p :rt-audio-p :shared-paths :ro-paths :rw-paths
    :env :working-dir :description :cgroup-limits))

(defun %guest-pure-data-p (value)
  "True when VALUE contains only pure data (keywords, booleans, strings, integers, and lists/pairs thereof)."
  (let ((budget 4096))
    (labels ((walk (node)
               (when (<= (decf budget) 0)
                 (return-from %guest-pure-data-p nil))
               (typecase node
                 ((or keyword boolean string integer) t)
                 (cons (and (walk (car node)) (walk (cdr node))))
                 (t nil))))
      (walk value))))

(defun %guest-plist-present-p (plist key)
  (not (eq (getf plist key :%guest-absent%) :%guest-absent%)))

(defun %guest-build-from-plist (plist path)
  (unless (and (%guest-pure-data-p plist) (%proper-list-p plist) (%plist-p plist))
    (%guest-error nil "Guest spec in ~A must be a pure-data plist with unique keyword keys" path))
  (loop for (k nil) on plist by #'cddr
        do (unless (member k *guest-spec-allowed-keys* :test #'eq)
             (%guest-error nil "Unknown key ~S in guest spec ~A" k path)))
  (let* ((raw-name (getf plist :name))
         (name (cond
                 ((keywordp raw-name) raw-name)
                 ((stringp raw-name) (%guest-normalize-name raw-name))
                 (t nil))))
    (unless name
      (%guest-error nil "Guest spec in ~A requires a keyword or string :name, got ~S" path raw-name))
    (let ((runtime (if (%guest-plist-present-p plist :runtime) (getf plist :runtime) :native))
          (tier (if (%guest-plist-present-p plist :tier) (getf plist :tier) :strict))
          (command (getf plist :command))
          (wayland-p (if (%guest-plist-present-p plist :wayland-p) (getf plist :wayland-p) t))
          (network-p (if (%guest-plist-present-p plist :network-p) (getf plist :network-p) t))
          (gpu-p (getf plist :gpu-p))
          (audio-p (getf plist :audio-p))
          (xwayland-p (getf plist :xwayland-p))
          (input-devices-p (getf plist :input-devices-p))
          (rt-audio-p (getf plist :rt-audio-p))
          (shared-paths (getf plist :shared-paths))
          (ro-paths (getf plist :ro-paths))
          (rw-paths (getf plist :rw-paths))
          (env (getf plist :env))
          (working-dir (getf plist :working-dir))
          (description (if (%guest-plist-present-p plist :description) (getf plist :description) ""))
          (cgroup-limits (getf plist :cgroup-limits))
          (home (%guest-default-home)))
      (unless (member runtime *guest-allowed-runtimes* :test #'eq)
        (%guest-error name "Unsupported :runtime ~S in ~A" runtime path))
      (unless (member tier *guest-allowed-tiers* :test #'eq)
        (%guest-error name "Unsupported :tier ~S in ~A" tier path))
      (%guest-validate-command name command ":command")
      (dolist (pair (list (cons :wayland-p wayland-p)
                          (cons :network-p network-p)
                          (cons :gpu-p gpu-p)
                          (cons :audio-p audio-p)
                          (cons :xwayland-p xwayland-p)
                          (cons :input-devices-p input-devices-p)
                          (cons :rt-audio-p rt-audio-p)))
        (unless (typep (cdr pair) 'boolean)
          (%guest-error name "~S must be a boolean (T or NIL) in ~A, got ~S" (car pair) path (cdr pair))))
      (%guest-parse-bind-list name shared-paths ":shared-paths" home)
      (%guest-parse-bind-list name ro-paths ":ro-paths" home)
      (%guest-parse-bind-list name rw-paths ":rw-paths" home)
      (%guest-parse-env-list name env ":env")
      (when working-dir
        (%guest-validate-path name working-dir ":working-dir" :home home :allow-tilde t))
      (unless (stringp description)
        (%guest-error name ":description must be a string in ~A, got ~S" path description))
      (%guest-validate-cgroup-limits name cgroup-limits)
      (make-instance 'foreign-guest-app
                     :name name
                     :runtime runtime
                     :tier tier
                     :command (copy-list command)
                     :wayland-p wayland-p
                     :network-p network-p
                     :gpu-p gpu-p
                     :audio-p audio-p
                     :xwayland-p xwayland-p
                     :input-devices-p input-devices-p
                     :rt-audio-p rt-audio-p
                     :shared-paths (copy-tree shared-paths)
                     :ro-paths (copy-tree ro-paths)
                     :rw-paths (copy-tree rw-paths)
                     :env (copy-tree env)
                     :working-dir working-dir
                     :description description
                     :cgroup-limits (when cgroup-limits (copy-list cgroup-limits))))))

(defun load-foreign-guest-spec (path)
  "Safely read one pure-data .lisp/.sexp guest spec file with *READ-EVAL* NIL,
validate all entries, register them in *FOREIGN-GUESTS*, and return the list of
loaded FOREIGN-GUEST-APP instances."
  (let* ((raw-path (if (pathnamep path) (namestring path) path))
         (expanded (if (stringp raw-path)
                       (%guest-expand-tilde raw-path (%guest-default-home))
                       (%guest-error nil "Guest spec path must be a string or pathname, got ~S" path)))
         (native (sb-ext:parse-native-namestring expanded))
         (forms nil))
    (handler-case
        (with-open-file (in native :direction :input :external-format :utf-8)
          (with-standard-io-syntax
            (let ((*read-eval* nil)
                  (*readtable* *guest-spec-readtable*)
                  (*package* (find-package :cl-lblm))
                  (eof (gensym "EOF")))
              (loop for form = (read in nil eof)
                    until (eq form eof)
                    do (push form forms)))))
      (guest-launch-error (e) (error e))
      (error (e)
        (%guest-error nil "Failed to read foreign guest spec ~A: ~A" expanded e)))
    ;; Validate all forms before registering any so partial/invalid files are atomic.
    (let ((guests (mapcar (lambda (form) (%guest-build-from-plist form expanded))
                          (nreverse forms))))
      (dolist (g guests)
        (%register-foreign-guest g))
      guests)))

(defun %guest-spec-filename-p (filename)
  (and (stringp filename)
       (plusp (length filename))
       (not (char= (char filename 0) #\.))
       (let ((len (length filename)))
         (or (and (> len 5) (string-equal filename ".lisp" :start1 (- len 5)))
             (and (> len 5) (string-equal filename ".sexp" :start1 (- len 5)))))))

(defun load-foreign-guest-dir (&key dir)
  "Load all *.lisp and *.sexp foreign guest specs sorted lexicographically from DIR.
Defaults to *DEFAULT-USER-GUESTS-DIR* (expanded relative to HOME). Returns NIL cleanly
if DIR does not exist."
  (let* ((raw (cond
                ((null dir) *default-user-guests-dir*)
                ((pathnamep dir) (namestring dir))
                ((stringp dir) dir)
                (t (%guest-error nil "Guest directory must be a string or pathname, got ~S" dir))))
         (expanded (%guest-normalize-trailing-slash
                    (%guest-expand-tilde raw (%guest-default-home)))))
    (unless (handler-case
                (let ((st (sb-posix:stat expanded)))
                  (sb-posix:s-isdir (sb-posix:stat-mode st)))
              (error () nil))
      (return-from load-foreign-guest-dir nil))
    (let ((files nil)
          (dh (sb-posix:opendir expanded)))
      (unwind-protect
           (loop for ent = (sb-posix:readdir dh)
                 until (sb-alien:null-alien ent)
                 for name = (sb-posix:dirent-name ent)
                 when (%guest-spec-filename-p name)
                   do (push name files))
        (sb-posix:closedir dh))
      (setf files (sort files #'string<))
      (loop for fname in files
            for full = (format nil "~A/~A" (string-right-trim "/" expanded) fname)
            append (load-foreign-guest-spec full)))))

;;; ---------------------------------------------------------------------------
;;; Live Launcher & Process Tracker
;;; ---------------------------------------------------------------------------

(defclass running-foreign-guest ()
  ((id         :initarg :id         :reader running-guest-id)
   (name       :initarg :name       :reader running-guest-name)
   (tier       :initarg :tier       :reader running-guest-tier)
   (pid        :initarg :pid        :reader running-guest-pid)
   (started-at :initarg :started-at :reader running-guest-started-at)
   (cgroup     :initarg :cgroup     :reader running-guest-cgroup     :initform nil)
   (command    :initarg :command    :reader running-guest-command    :initform nil)
   (process    :initarg :process    :reader %running-guest-process)
   (exit-code  :initarg :exit-code  :accessor %running-guest-exit-code :initform nil))
  (:documentation "Live process record for a launched FOREIGN-GUEST-APP."))

(defvar *running-foreign-guests* (make-hash-table :test #'eql)
  "Registry of active RUNNING-FOREIGN-GUEST records keyed by integer ID.")

(defvar *running-foreign-guest-seq* 0)

(defvar *running-foreign-guests-lock*
  (sb-thread:make-mutex :name "cl-lblm-running-foreign-guests"))

(defun %guest-attach-cgroup (cgroup-path pid limits)
  "Best-effort create CGROUP-PATH, apply LIMITS, and attach PID to cgroup.procs.
Silently returns NIL if cgroup2 delegation is unavailable or unwritable."
  (when (and cgroup-path (integerp pid) (plusp pid))
    (handler-case
        (progn
          (ensure-directories-exist (format nil "~A/" (string-right-trim "/" cgroup-path)))
          (loop for (k v) on limits by #'cddr
                for fname = (cdr (assoc k *guest-allowed-cgroup-keys* :test #'eq))
                when fname
                  do (ignore-errors
                       (with-open-file (out (format nil "~A/~A" (string-right-trim "/" cgroup-path) fname)
                                            :direction :output
                                            :if-exists :overwrite
                                            :if-does-not-exist nil)
                         (when out
                           (format out "~A~%" v)))))
          (with-open-file (out (format nil "~A/cgroup.procs" (string-right-trim "/" cgroup-path))
                               :direction :output
                               :if-exists :overwrite
                               :if-does-not-exist nil)
            (when out
              (format out "~D~%" pid)
              t)))
      (error () nil))))

(defun %guest-reap-and-remove-locked (id rg)
  (let ((proc (%running-guest-process rg)))
    (when proc
      (ignore-errors (sb-ext:process-wait proc))
      (ignore-errors (setf (%running-guest-exit-code rg) (sb-ext:process-exit-code proc)))
      (ignore-errors (sb-ext:process-close proc))))
  (remhash id *running-foreign-guests*))

(defun %guest-prune-running-locked ()
  (let ((dead nil))
    (maphash (lambda (id rg)
               (let ((proc (%running-guest-process rg)))
                 (unless (and proc (sb-ext:process-alive-p proc))
                   (push (cons id rg) dead))))
             *running-foreign-guests*)
    (dolist (pair dead)
      (%guest-reap-and-remove-locked (car pair) (cdr pair)))))

(defun list-running-foreign-guests ()
  "Prune exited guest processes and return currently active RUNNING-FOREIGN-GUEST objects."
  (sb-thread:with-mutex (*running-foreign-guests-lock*)
    (%guest-prune-running-locked)
    (let ((acc nil))
      (maphash (lambda (_id rg) (declare (ignore _id)) (push rg acc))
               *running-foreign-guests*)
      (sort acc #'< :key #'running-guest-id))))

(defun stop-foreign-guest (id-or-name &key (signal sb-posix:sigterm))
  "Send SIGNAL (default SIGTERM) to a tracked running foreign guest identified by
integer ID, guest name (symbol/string), or RUNNING-FOREIGN-GUEST instance.
Reaps and removes exited processes and returns the stopped RUNNING-FOREIGN-GUEST
(or NIL if no matching active guest was found)."
  (let ((matches nil))
    (sb-thread:with-mutex (*running-foreign-guests-lock*)
      (%guest-prune-running-locked)
      (cond
        ((integerp id-or-name)
         (let ((rg (gethash id-or-name *running-foreign-guests*)))
           (when rg (push rg matches))))
        ((typep id-or-name 'running-foreign-guest)
         (let ((rg (gethash (running-guest-id id-or-name) *running-foreign-guests*)))
           (when rg (push rg matches))))
        ((or (symbolp id-or-name) (stringp id-or-name))
         (let ((norm (%guest-normalize-name id-or-name)))
           (when norm
             (maphash (lambda (_id rg)
                        (declare (ignore _id))
                        (when (string-equal (symbol-name (running-guest-name rg))
                                            (symbol-name norm))
                          (push rg matches)))
                      *running-foreign-guests*))))))
    (unless matches
      (return-from stop-foreign-guest nil))
    (dolist (rg matches)
      (let ((proc (%running-guest-process rg)))
        (when (and proc (sb-ext:process-alive-p proc))
          (ignore-errors (sb-ext:process-kill proc signal)))
        ;; Wait briefly for clean termination so immediate status checks see it reaped.
        (let ((deadline (+ (get-internal-real-time)
                           (round (* 0.5 internal-time-units-per-second)))))
          (loop while (and proc
                           (sb-ext:process-alive-p proc)
                           (< (get-internal-real-time) deadline))
                do (sleep 0.01)))
        (sb-thread:with-mutex (*running-foreign-guests-lock*)
          (unless (and proc (sb-ext:process-alive-p proc))
            (%guest-reap-and-remove-locked (running-guest-id rg) rg)))))
    (first matches)))

(defun launch-foreign-guest (guest &key extra-args
                                        env-alist
                                        wait
                                        backend
                                        (bwrap-path "/usr/bin/bwrap")
                                        (flatpak-path "/usr/bin/flatpak")
                                        (runtime-dir nil runtime-dir-supplied-p)
                                        (home nil home-supplied-p)
                                        (display nil display-supplied-p)
                                        (wayland-display nil wayland-display-supplied-p)
                                        cgroup-root
                                        output
                                        error)
  "Plan (with :CHECK-BINARIES T) and spawn GUEST directly via SB-EXT:RUN-PROGRAM
without invoking a shell. Best-effort attaches PID to a user-writable cgroup leaf
when CGROUP-ROOT is provided and submits a structured :INFO log to BACKEND when given.

Returns (VALUES RUNNING-GUEST EXIT-CODE PLAN), where EXIT-CODE is the integer exit
status when WAIT is true and NIL when WAIT is nil."
  (let* ((plan-args (append (list :extra-args extra-args
                                  :env-alist env-alist
                                  :bwrap-path bwrap-path
                                  :flatpak-path flatpak-path
                                  :cgroup-root cgroup-root
                                  :check-binaries t)
                            (when runtime-dir-supplied-p (list :runtime-dir runtime-dir))
                            (when home-supplied-p (list :home home))
                            (when display-supplied-p (list :display display))
                            (when wayland-display-supplied-p (list :wayland-display wayland-display))))
         (plan (apply #'plan-foreign-guest-launch guest plan-args))
         (resolved (guest-plan-guest plan))
         (gname (guest-name resolved))
         (argv (guest-plan-argv plan))
         (program (first argv))
         (args (rest argv))
         (env-strings (mapcar (lambda (kv) (format nil "~A=~A" (car kv) (cdr kv)))
                              (guest-plan-env plan)))
         (search-p (not (and (plusp (length program))
                             (char= (char program 0) #\/))))
         (run-dir (when (and (eq (guest-plan-tier plan) :passthrough)
                             (guest-plan-working-dir plan))
                    (pathname (format nil "~A/" (string-right-trim "/" (guest-plan-working-dir plan))))))
         (proc (handler-case
                   (if run-dir
                       (sb-ext:run-program program args
                                           :search search-p
                                           :environment env-strings
                                           :wait nil
                                           :input nil
                                           :output output
                                           :error error
                                           :directory run-dir)
                       (sb-ext:run-program program args
                                           :search search-p
                                           :environment env-strings
                                           :wait nil
                                           :input nil
                                           :output output
                                           :error error))
                 (error (e)
                   (%guest-error gname "Failed to spawn ~A: ~A" program e))))
         (pid (sb-ext:process-pid proc))
         (started-at (get-universal-time))
         (cgroup (guest-plan-cgroup plan))
         (id (sb-thread:with-mutex (*running-foreign-guests-lock*)
               (incf *running-foreign-guest-seq*)))
         (rg (make-instance 'running-foreign-guest
                            :id id
                            :name gname
                            :tier (guest-plan-tier plan)
                            :pid pid
                            :started-at started-at
                            :cgroup cgroup
                            :command (copy-list argv)
                            :process proc)))
    ;; Best-effort cgroup2 leaf attachment
    (when cgroup
      (%guest-attach-cgroup cgroup pid (guest-cgroup-limits resolved)))
    ;; Best-effort structured log submission to os-protocol backend
    (when backend
      (ignore-errors
        (submit-os-log backend :info :guest
                       (format nil "Launched foreign guest ~(~A~) (tier=~(~A~) runtime=~(~A~) pid=~D)"
                               gname (guest-plan-tier plan) (guest-runtime resolved) pid)
                       :source :guest
                       :data (list :guest gname
                                   :id id
                                   :tier (guest-plan-tier plan)
                                   :runtime (guest-runtime resolved)
                                   :pid pid
                                   :cgroup cgroup))))
    (cond
      (wait
       (unwind-protect
            (progn
              (sb-ext:process-wait proc)
              (let ((code (sb-ext:process-exit-code proc)))
                (setf (%running-guest-exit-code rg) code)
                (values rg code plan)))
         (ignore-errors (sb-ext:process-close proc))))
      (t
       (sb-thread:with-mutex (*running-foreign-guests-lock*)
         (%guest-prune-running-locked)
         (setf (gethash id *running-foreign-guests*) rg))
       (values rg nil plan)))))
