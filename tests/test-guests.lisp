(require :asdf)

(asdf:load-asd (merge-pathnames "cl-lblm.asd" (truename ".")))
(asdf:load-system "cl-lblm")

(defpackage #:cl-lblm-guest-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-guest-tests)

(defvar *pass* 0)
(defvar *fail* 0)
(defvar *eval-sentinel* nil)

(defmacro check (desc form)
  `(if ,form
       (progn (incf *pass*) (format t "  [PASS] ~A~%" ,desc))
       (progn (incf *fail*) (format t "  [FAIL] ~A~%" ,desc))))

(defmacro signals (type form)
  `(handler-case (progn ,form nil)
     (,type (condition) condition)))

(defun argv-has-seq-p (argv seq)
  "True when contiguous sublist SEQ appears inside ARGV."
  (let ((n (length seq)))
    (loop for tail on argv
          when (and (>= (length tail) n)
                    (every #'string= tail seq))
            return t)))

(defun write-text-file (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out)))

(defclass mock-log-backend (os-backend)
  ((records :initform nil :accessor mock-log-records)))

(defmethod submit-os-log ((backend mock-log-backend) level subsystem message &key source data)
  (let ((rec (make-instance 'os-log-record
                            :seq (1+ (length (mock-log-records backend)))
                            :source source
                            :timestamp (get-universal-time)
                            :level level
                            :subsystem subsystem
                            :message message
                            :data data)))
    (push rec (mock-log-records backend))
    rec))

(format t "~&Running Pillar 4 tiered foreign-guest test suite...~%")

;;; ---------------------------------------------------------------------------
;;; 1. Backwards-compatible define-foreign-guest & full slot coverage
;;; ---------------------------------------------------------------------------

(clear-foreign-guests)

(define-foreign-guest :firefox
  :runtime :flatpak
  :command '("flatpak" "run" "org.mozilla.firefox")
  :wayland-p t
  :network-p t
  :shared-paths '("~/Downloads"))

(define-foreign-guest :chromium
  :command '("/usr/bin/chromium" "--enable-features=UseOzonePlatform")
  :gpu-p t
  :audio-p t
  :ro-paths '(("/usr/share/fonts" . "/usr/share/fonts"))
  :rw-paths '("~/Downloads")
  :env '(("MOZ_ENABLE_WAYLAND" . "1"))
  :working-dir "~/Downloads"
  :description "Sandboxed web browser"
  :cgroup-limits '(:memory-max "2G" :cpu-max "200000 100000"))

(let ((ff (find-foreign-guest :firefox))
      (cr (find-foreign-guest "chromium")))
  (check "define-foreign-guest preserves backwards-compatible :flatpak registration"
         (and ff
              (eq (guest-name ff) :firefox)
              (eq (guest-runtime ff) :flatpak)
              (eq (guest-tier ff) :strict)
              (guest-wayland-p ff)
              (guest-network-p ff)
              (equal (guest-shared-paths ff) '("~/Downloads"))))
  (check "define-foreign-guest defaults to :native :strict and populates all ADR-008 slots"
         (and cr
              (eq (guest-runtime cr) :native)
              (eq (guest-tier cr) :strict)
              (guest-gpu-p cr)
              (guest-audio-p cr)
              (not (guest-xwayland-p cr))
              (not (guest-input-devices-p cr))
              (not (guest-rt-audio-p cr))
              (equal (guest-ro-paths cr) '(("/usr/share/fonts" . "/usr/share/fonts")))
              (equal (guest-rw-paths cr) '("~/Downloads"))
              (equal (guest-env cr) '(("MOZ_ENABLE_WAYLAND" . "1")))
              (string= (guest-working-dir cr) "~/Downloads")
              (string= (guest-description cr) "Sandboxed web browser")
              (equal (guest-cgroup-limits cr) '(:memory-max "2G" :cpu-max "200000 100000"))))
  (check "find-foreign-guest resolves keyword, symbol, and string names; list-foreign-guests sorts"
         (and (eq ff (find-foreign-guest "firefox"))
              (eq ff (find-foreign-guest 'firefox))
              (eq cr (find-foreign-guest :chromium))
              (equal '(:chromium :firefox) (mapcar #'guest-name (list-foreign-guests))))))

;;; ---------------------------------------------------------------------------
;;; 2. :STRICT tier planning (:native and :appimage)
;;; ---------------------------------------------------------------------------

(let* ((strict-offline
         (make-instance 'foreign-guest-app
                        :name :pdf-viewer
                        :runtime :native
                        :tier :strict
                        :command '("/usr/bin/zathura")
                        :wayland-p t
                        :network-p nil
                        :gpu-p t
                        :audio-p t
                        :xwayland-p t
                        :input-devices-p t
                        :ro-paths '("/srv/docs" ("/opt/books" . "/mnt/books"))
                        :rw-paths '("~/Notes")
                        :shared-paths '("~/Notes" "~/Downloads")
                        :env '(("CUSTOM_A" . "1"))
                        :working-dir "~/Notes"
                        :cgroup-limits '(:memory-max "512M")))
       (plan (plan-foreign-guest-launch strict-offline
                                        :extra-args '("book.pdf")
                                        :env-alist '(("CUSTOM_A" . "override") ("CUSTOM_B" . "2"))
                                        :home "/home/alice"
                                        :runtime-dir "/run/user/1000"
                                        :wayland-display "wayland-0"
                                        :display ":0"
                                        :cgroup-root "/sys/fs/cgroup/lilac.slice"))
       (argv (guest-plan-argv plan))
       (iso (guest-plan-isolation plan)))
  (check ":strict native plan starts with bwrap, --unshare-all, --die-with-parent, --new-session, --clearenv"
         (and (typep plan 'guest-launch-plan)
              (eq (guest-plan-tier plan) :strict)
              (string= (first argv) "/usr/bin/bwrap")
              (member "--unshare-all" argv :test #'string=)
              (member "--die-with-parent" argv :test #'string=)
              (member "--new-session" argv :test #'string=)
              (member "--clearenv" argv :test #'string=)))
  (check ":strict native omits --share-net when network-p is nil"
         (and (not (member "--share-net" argv :test #'string=))
              (null (getf iso :network-p))))
  (check ":strict native sets up read-only /usr, merged-usr symlinks, /etc, and private empty $HOME"
         (and (argv-has-seq-p argv '("--ro-bind" "/usr" "/usr"))
              (argv-has-seq-p argv '("--symlink" "usr/lib" "/lib"))
              (argv-has-seq-p argv '("--symlink" "usr/lib" "/lib64"))
              (argv-has-seq-p argv '("--symlink" "usr/bin" "/bin"))
              (argv-has-seq-p argv '("--symlink" "usr/bin" "/sbin"))
              (argv-has-seq-p argv '("--ro-bind" "/etc" "/etc"))
              (argv-has-seq-p argv '("--proc" "/proc"))
              (argv-has-seq-p argv '("--dev" "/dev"))
              (argv-has-seq-p argv '("--tmpfs" "/tmp"))
              (argv-has-seq-p argv '("--tmpfs" "/run"))
              (argv-has-seq-p argv '("--tmpfs" "/home/alice"))))
  (check ":strict native binds GPU, Wayland, PipeWire audio, XWayland, and /dev/input when enabled"
         (and (argv-has-seq-p argv '("--dev-bind" "/dev/dri" "/dev/dri"))
              (argv-has-seq-p argv '("--bind" "/run/user/1000/wayland-0" "/run/user/1000/wayland-0"))
              (argv-has-seq-p argv '("--bind" "/run/user/1000/pipewire-0" "/run/user/1000/pipewire-0"))
              (argv-has-seq-p argv '("--ro-bind" "/tmp/.X11-unix" "/tmp/.X11-unix"))
              (argv-has-seq-p argv '("--dev-bind" "/dev/input" "/dev/input"))))
  (check ":strict native binds ro-paths and deduplicated rw-paths + shared-paths with ~ expansion"
         (and (argv-has-seq-p argv '("--ro-bind" "/srv/docs" "/srv/docs"))
              (argv-has-seq-p argv '("--ro-bind" "/opt/books" "/mnt/books"))
              (argv-has-seq-p argv '("--bind" "/home/alice/Notes" "/home/alice/Notes"))
              (argv-has-seq-p argv '("--bind" "/home/alice/Downloads" "/home/alice/Downloads"))
              ;; /home/alice/Notes appears twice in --bind src dst plus once in --chdir -> 3 total (deduplicated)
              (= 3 (count "/home/alice/Notes" argv :test #'string=))))
  (check ":strict native emits sanitized --setenv, --chdir, and -- followed by command + extra-args"
         (and (argv-has-seq-p argv '("--setenv" "HOME" "/home/alice"))
              (argv-has-seq-p argv '("--setenv" "WAYLAND_DISPLAY" "wayland-0"))
              (argv-has-seq-p argv '("--setenv" "DISPLAY" ":0"))
              (argv-has-seq-p argv '("--setenv" "CUSTOM_A" "override"))
              (argv-has-seq-p argv '("--setenv" "CUSTOM_B" "2"))
              (argv-has-seq-p argv '("--chdir" "/home/alice/Notes"))
              (argv-has-seq-p argv '("--" "/usr/bin/zathura" "book.pdf"))))
  (check ":strict native isolation metadata and orthogonal cgroup path are accurate"
         (and (eq t (getf iso :sandboxed-p))
              (eq :bwrap (getf iso :sandbox))
              (eq t (getf iso :gpu-p))
              (eq t (getf iso :audio-p))
              (eq t (getf iso :xwayland-p))
              (eq t (getf iso :input-devices-p))
              (null (getf iso :rt-audio-p))
              (equal (getf iso :cgroup-limits) '(:memory-max "512M"))
              (string= (guest-plan-cgroup plan) "/sys/fs/cgroup/lilac.slice/guest-pdf-viewer")
              (null (guest-plan-warnings plan)))))

;; Strict tier with network-p t and missing WAYLAND_DISPLAY produces --share-net + warning
(let* ((net-app (make-instance 'foreign-guest-app
                               :name :chat
                               :runtime :appimage
                               :tier :strict
                               :command '("/opt/Element.AppImage")
                               :wayland-p t
                               :network-p t))
       (plan (plan-foreign-guest-launch net-app
                                        :home "/home/alice"
                                        :runtime-dir nil
                                        :wayland-display nil)))
  (check ":strict :appimage includes --share-net, APPIMAGE_EXTRACT_AND_RUN=1, and warns when WAYLAND_DISPLAY unset"
         (and (member "--share-net" (guest-plan-argv plan) :test #'string=)
              (equal "1" (cdr (assoc "APPIMAGE_EXTRACT_AND_RUN" (guest-plan-env plan) :test #'string=)))
              (= 1 (length (guest-plan-warnings plan)))
              (search "WAYLAND_DISPLAY" (first (guest-plan-warnings plan))))))

;;; ---------------------------------------------------------------------------
;;; 3. :WORKSPACE tier planning
;;; ---------------------------------------------------------------------------

(let* ((ws-net (make-instance 'foreign-guest-app
                              :name :editor
                              :runtime :native
                              :tier :workspace
                              :command '("/usr/bin/hx")
                              :wayland-p nil
                              :network-p t
                              :rw-paths '("/srv/project")))
       (ws-offline (make-instance 'foreign-guest-app
                                  :name :build-tool
                                  :runtime :native
                                  :tier :workspace
                                  :command '("/usr/bin/make")
                                  :wayland-p nil
                                  :network-p nil
                                  :ro-paths '("/srv/project")))
       (p-net (plan-foreign-guest-launch ws-net :home "/home/dev"))
       (p-off (plan-foreign-guest-launch ws-offline :home "/home/dev")))
  (check ":workspace uses --unshare-pid/uts/ipc (without --unshare-all or --new-session) and hides host $HOME"
         (let ((argv (guest-plan-argv p-net)))
           (and (eq (guest-plan-tier p-net) :workspace)
                (member "--unshare-pid" argv :test #'string=)
                (member "--unshare-uts" argv :test #'string=)
                (member "--unshare-ipc" argv :test #'string=)
                (member "--die-with-parent" argv :test #'string=)
                (not (member "--unshare-all" argv :test #'string=))
                (not (member "--new-session" argv :test #'string=))
                (not (member "--unshare-net" argv :test #'string=))
                (argv-has-seq-p argv '("--tmpfs" "/home/dev"))
                (argv-has-seq-p argv '("--bind" "/srv/project" "/srv/project"))
                (eq :bwrap (getf (guest-plan-isolation p-net) :sandbox)))))
  (check ":workspace adds --unshare-net when network-p is nil"
         (and (member "--unshare-net" (guest-plan-argv p-off) :test #'string=)
              (null (getf (guest-plan-isolation p-off) :network-p)))))

;;; ---------------------------------------------------------------------------
;;; 4. :PASSTHROUGH tier planning (Games & DAWs — ADR-008)
;;; ---------------------------------------------------------------------------

(let* ((daw (make-instance 'foreign-guest-app
                           :name :reaper
                           :runtime :native
                           :tier :passthrough
                           :command '("/usr/bin/reaper")
                           :wayland-p t
                           :xwayland-p t
                           :audio-p t
                           :rt-audio-p t
                           :gpu-p t
                           :input-devices-p t
                           :env '(("LV2_PATH" . "/usr/lib/lv2"))
                           :working-dir "/tmp"
                           :cgroup-limits '(:cpu-weight 200)))
       (plan (plan-foreign-guest-launch daw
                                        :extra-args '("-nosplash")
                                        :cgroup-root "/sys/fs/cgroup/user.slice"))
       (argv (guest-plan-argv plan))
       (iso (guest-plan-isolation plan))
       (env (guest-plan-env plan)))
  (check ":passthrough emits zero bwrap wrapper and executes command + extra-args directly"
         (and (eq (guest-plan-tier plan) :passthrough)
              (equal argv '("/usr/bin/reaper" "-nosplash"))
              (not (member "/usr/bin/bwrap" argv :test #'string=))))
  (check ":passthrough isolation marks sandbox :none, sandboxed-p nil, :rt-audio t, and computes orthogonal cgroup"
         (and (null (getf iso :sandboxed-p))
              (eq :none (getf iso :sandbox))
              (eq t (getf iso :rt-audio-p))
              (eq t (getf iso :rt-audio))
              (equal (getf iso :cgroup-limits) '(:cpu-weight 200))
              (string= (guest-plan-cgroup plan) "/sys/fs/cgroup/user.slice/guest-reaper")))
  (check ":passthrough preserves host env and adds guest env + RT-audio hints"
         (and (assoc "PATH" env :test #'string=)
              (equal "/usr/lib/lv2" (cdr (assoc "LV2_PATH" env :test #'string=)))
              (assoc "PIPEWIRE_LATENCY" env :test #'string=)
              (equal "1" (cdr (assoc "LILAC_RT_AUDIO" env :test #'string=))))))

;;; ---------------------------------------------------------------------------
;;; 5. :FLATPAK runtime planning (:strict & :passthrough)
;;; ---------------------------------------------------------------------------

(let* ((fp-strict (make-instance 'foreign-guest-app
                                 :name :obs
                                 :runtime :flatpak
                                 :tier :strict
                                 :command '("flatpak" "run" "com.obsproject.Studio")
                                 :wayland-p nil
                                 :network-p nil
                                 :gpu-p t
                                 :audio-p t
                                 :ro-paths '("/srv/assets")
                                 :rw-paths '("/srv/recordings")
                                 :env '(("OBS_USE_EGL" . "1"))))
       (p-strict (plan-foreign-guest-launch fp-strict :extra-args '("--minimize-to-tray")))
       (argv (guest-plan-argv p-strict))
       (iso (guest-plan-isolation p-strict)))
  (check ":flatpak :strict deduplicates 'flatpak run' and emits explicit sandbox flags"
         (and (string= (first argv) "/usr/bin/flatpak")
              (string= (second argv) "run")
              (= 1 (count "run" argv :test #'string=))
              (member "--unshare=network" argv :test #'string=)
              (member "--nosocket=wayland" argv :test #'string=)
              (member "--device=dri" argv :test #'string=)
              (member "--socket=pulseaudio" argv :test #'string=)
              (member "--filesystem=/srv/assets:ro" argv :test #'string=)
              (member "--filesystem=/srv/recordings" argv :test #'string=)
              (member "--env=OBS_USE_EGL=1" argv :test #'string=)
              (argv-has-seq-p argv '("com.obsproject.Studio" "--minimize-to-tray"))
              (eq t (getf iso :sandboxed-p))
              (eq :flatpak (getf iso :sandbox)))))

;; Also verify planning a registered guest by name (:firefox from section 1)
(let* ((ff-plan (plan-foreign-guest-launch :firefox :home "/home/bob" :wayland-display "wayland-1"))
       (argv (guest-plan-argv ff-plan)))
  (check "plan-foreign-guest-launch accepts registered guest name and expands ~/Downloads"
         (and (member "--share=network" argv :test #'string=)
              (member "--socket=wayland" argv :test #'string=)
              (member "--filesystem=/home/bob/Downloads" argv :test #'string=)
              (member "org.mozilla.firefox" argv :test #'string=))))

;;; ---------------------------------------------------------------------------
;;; 6. Validation, path-traversal rejections, and refusal to downgrade
;;; ---------------------------------------------------------------------------

(check "unknown guest name signals guest-launch-error"
       (signals guest-launch-error (plan-foreign-guest-launch :does-not-exist)))

(check "empty command signals guest-launch-error"
       (signals guest-launch-error
                (plan-foreign-guest-launch
                 (make-instance 'foreign-guest-app :name :bad :command nil))))

(check "invalid tier signals guest-launch-error"
       (signals guest-launch-error
                (plan-foreign-guest-launch
                 (make-instance 'foreign-guest-app :name :bad :tier :yolo :command '("/bin/true")))))

(check "invalid runtime signals guest-launch-error"
       (signals guest-launch-error
                (plan-foreign-guest-launch
                 (make-instance 'foreign-guest-app :name :bad :runtime :docker :command '("/bin/true")))))

(check "path traversal '..' in ro-paths, rw-paths, shared-paths, and ~/../ is rejected"
       (and (signals guest-launch-error
                     (plan-foreign-guest-launch
                      (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                     :ro-paths '("/tmp/../etc/shadow"))))
            (signals guest-launch-error
                     (plan-foreign-guest-launch
                      (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                     :rw-paths '("~/../root"))))
            (signals guest-launch-error
                     (plan-foreign-guest-launch
                      (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                     :shared-paths '(("/tmp/ok" . "/tmp/a/../../etc")))))) )

(check "relative bind path is rejected"
       (signals guest-launch-error
                (plan-foreign-guest-launch
                 (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                :rw-paths '("relative/dir")))))

(check "NUL and newline in bind paths are rejected"
       (and (signals guest-launch-error
                     (plan-foreign-guest-launch
                      (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                     :ro-paths (list (format nil "/tmp/bad~Cpath" #\Nul)))))
            (signals guest-launch-error
                     (plan-foreign-guest-launch
                      (make-instance 'foreign-guest-app :name :bad :command '("/bin/true")
                                     :ro-paths (list (format nil "/tmp/bad~%path")))))))

(check "refuses to downgrade :strict or :workspace to :passthrough when bwrap is missing (:check-binaries t)"
       (let ((strict-g (make-instance 'foreign-guest-app :name :s :tier :strict :command '("/bin/true")))
             (ws-g (make-instance 'foreign-guest-app :name :w :tier :workspace :command '("/bin/true"))))
         (and (signals guest-launch-error
                       (plan-foreign-guest-launch strict-g
                                                  :bwrap-path "/nonexistent/lilac-no-bwrap"
                                                  :check-binaries t))
              (signals guest-launch-error
                       (plan-foreign-guest-launch ws-g
                                                  :bwrap-path "/nonexistent/lilac-no-bwrap"
                                                  :check-binaries t)))))

(check "refuses missing flatpak binary when :check-binaries t"
       (signals guest-launch-error
                (plan-foreign-guest-launch
                 (make-instance 'foreign-guest-app :name :fp :runtime :flatpak :command '("org.example.App"))
                 :flatpak-path "/nonexistent/lilac-no-flatpak"
                 :check-binaries t)))

;;; ---------------------------------------------------------------------------
;;; 7. render-guest-launch-plan operator preview
;;; ---------------------------------------------------------------------------

(let* ((g (make-instance 'foreign-guest-app
                         :name :browser
                         :runtime :native
                         :tier :strict
                         :command '("/usr/bin/firefox")
                         :description "Primary browser"
                         :wayland-p t
                         :network-p t
                         :cgroup-limits '(:memory-max "4G")))
       (plan (plan-foreign-guest-launch g
                                        :home "/home/alice"
                                        :runtime-dir nil
                                        :wayland-display nil
                                        :cgroup-root "/sys/fs/cgroup/lilac"))
       (rendered (render-guest-launch-plan plan))
       (stream-out (make-string-output-stream)))
  (render-guest-launch-plan plan stream-out)
  (check "render-guest-launch-plan produces multi-line summary with tier, runtime, cgroup, warnings, and argv"
         (and (stringp rendered)
              (search "browser" rendered)
              (search "strict" rendered)
              (search "native" rendered)
              (search "/sys/fs/cgroup/lilac/guest-browser" rendered)
              (search "Warnings:" rendered)
              (search "/usr/bin/bwrap" rendered)
              (search "/usr/bin/firefox" rendered)
              (string= rendered (get-output-stream-string stream-out)))))

;;; ---------------------------------------------------------------------------
;;; 8. Declarative pure-data guest loader (*read-eval* nil)
;;; ---------------------------------------------------------------------------

(let ((tmp-dir (format nil "/tmp/cl-lblm-guests-test-~D" (sb-posix:getpid))))
  (unwind-protect
       (progn
         (clear-foreign-guests)
         (check "load-foreign-guest-dir returns NIL cleanly when directory does not exist"
                (null (load-foreign-guest-dir :dir (format nil "~A/missing" tmp-dir))))

         (write-text-file
          (format nil "~A/01-browsers.sexp" tmp-dir)
          ";; Pure-data guest specs
(:name :librewolf
 :tier :strict
 :runtime :native
 :command (\"/usr/bin/librewolf\")
 :wayland-p t
 :network-p t
 :gpu-p t
 :audio-p t
 :ro-paths ((\"/usr/share/fonts\" . \"/usr/share/fonts\"))
 :rw-paths (\"~/Downloads\")
 :env ((\"MOZ_ENABLE_WAYLAND\" . \"1\"))
 :description \"Hardened browser\"
 :cgroup-limits (:memory-max \"3G\"))

(:name :steam
 :tier :passthrough
 :runtime :native
 :command (\"/usr/bin/steam\")
 :xwayland-p t
 :gpu-p t
 :audio-p t
 :input-devices-p t
 :description \"Gaming client\")
")
         (write-text-file
          (format nil "~A/02-audio.lisp" tmp-dir)
          "(:name :ardour
 :tier :passthrough
 :runtime :native
 :command (\"/usr/bin/ardour\")
 :audio-p t
 :rt-audio-p t
 :description \"DAW\")
")
         (write-text-file (format nil "~A/README.txt" tmp-dir) "ignored non-lisp file")

         (let ((loaded (load-foreign-guest-dir :dir tmp-dir)))
           (check "load-foreign-guest-dir loads *.sexp and *.lisp in lexicographic order and registers them"
                  (and (= 3 (length loaded))
                       (equal '(:librewolf :steam :ardour) (mapcar #'guest-name loaded))
                       (eq :strict (guest-tier (find-foreign-guest :librewolf)))
                       (eq :passthrough (guest-tier (find-foreign-guest :steam)))
                       (guest-rt-audio-p (find-foreign-guest :ardour)))))

         ;; Reject #. read-eval without executing payload!
         (let ((evil-file (format nil "~A/evil.sexp" tmp-dir)))
           (setf *eval-sentinel* nil)
           (write-text-file evil-file
                            "(:name :evil :command (#.(setf cl-lblm-guest-tests::*eval-sentinel* :pwned)))")
           (check "load-foreign-guest-spec rejects #. read-eval and never evaluates forms"
                  (and (signals guest-launch-error (load-foreign-guest-spec evil-file))
                       (null *eval-sentinel*)
                       (null (find-foreign-guest :evil)))))

         ;; Reject unknown keys & path traversal atomically (first entry must not be registered!)
         (let ((bad-file (format nil "~A/bad.sexp" tmp-dir)))
           (write-text-file bad-file
                            "(:name :should-rollback :command (\"/bin/true\"))
(:name :bad-second :command (\"/bin/true\") :ro-paths (\"/tmp/../etc/passwd\"))")
           (check "load-foreign-guest-spec validates all entries atomically before registering"
                  (and (signals guest-launch-error (load-foreign-guest-spec bad-file))
                       (null (find-foreign-guest :should-rollback))
                       (null (find-foreign-guest :bad-second))))))
    (ignore-errors (sb-ext:run-program "/bin/rm" (list "-rf" tmp-dir) :wait t))))

;;; ---------------------------------------------------------------------------
;;; 9. Live launcher, cgroup leaf attachment, log submission & process tracking
;;; ---------------------------------------------------------------------------

(let ((tmp-cg (format nil "/tmp/cl-lblm-guest-cg-~D" (sb-posix:getpid)))
      (backend (make-instance 'mock-log-backend :name :mock-logd)))
  (unwind-protect
       (progn
         ;; 9a. Synchronous :passthrough launch with stdout capture, fake cgroup dir & backend log
         (let* ((echo-guest (make-instance 'foreign-guest-app
                                           :name :echo-test
                                           :runtime :native
                                           :tier :passthrough
                                           :command '("/bin/sh" "-c" "echo LILAC_GUEST_OK:$TEST_GREET")
                                           :env '(("TEST_GREET" . "hello"))
                                           :cgroup-limits '(:memory-max "128M")))
                (out (make-string-output-stream))
                (cg-leaf (format nil "~A/guest-echo-test" tmp-cg)))
           (ensure-directories-exist (format nil "~A/" cg-leaf))
           (write-text-file (format nil "~A/cgroup.procs" cg-leaf) "")
           (write-text-file (format nil "~A/memory.max" cg-leaf) "")
           (multiple-value-bind (rg exit-code plan)
               (launch-foreign-guest echo-guest
                                     :wait t
                                     :backend backend
                                     :cgroup-root tmp-cg
                                     :output out
                                     :error out)
             (let ((captured (string-trim '(#\Space #\Tab #\Newline #\Return)
                                          (get-output-stream-string out))))
               (check "live :passthrough launch runs without shell wrapper, captures stdout, and returns (rg exit-code plan)"
                      (and (typep rg 'running-foreign-guest)
                           (integerp (running-guest-id rg))
                           (eq (running-guest-name rg) :echo-test)
                           (eq (running-guest-tier rg) :passthrough)
                           (plusp (running-guest-pid rg))
                           (integerp (running-guest-started-at rg))
                           (string= (running-guest-cgroup rg) cg-leaf)
                           (equal (running-guest-command rg) (guest-plan-argv plan))
                           (eql exit-code 0)
                           (typep plan 'guest-launch-plan)
                           (string= captured "LILAC_GUEST_OK:hello")))
               (check "live launch submits structured :info log to backend"
                      (and (= 1 (length (mock-log-records backend)))
                           (let ((rec (first (mock-log-records backend))))
                             (and (eq (os-log-level rec) :info)
                                  (eq (os-log-subsystem rec) :guest)
                                  (eq (getf (os-log-data rec) :guest) :echo-test)
                                  (eql (getf (os-log-data rec) :pid) (running-guest-pid rg))))))
               (check "live launch best-effort writes cgroup limits and PID when cgroup dir is writable"
                      (and (string= "128M"
                                    (string-trim '(#\Newline #\Return #\Space)
                                                 (with-open-file (in (format nil "~A/memory.max" cg-leaf))
                                                   (read-line in nil ""))))
                           (string= (format nil "~D" (running-guest-pid rg))
                                    (string-trim '(#\Newline #\Return #\Space)
                                                 (with-open-file (in (format nil "~A/cgroup.procs" cg-leaf))
                                                   (read-line in nil "")))))))))

         ;; 9b. Asynchronous :passthrough launch, list-running-foreign-guests, and stop-foreign-guest
         (let* ((sleeper (make-instance 'foreign-guest-app
                                        :name :sleeper-test
                                        :runtime :native
                                        :tier :passthrough
                                        :command '("/usr/bin/sleep" "30"))))
           (multiple-value-bind (rg exit-code plan)
               (launch-foreign-guest sleeper :wait nil)
             (unwind-protect
                  (progn
                    (check "async launch returns nil exit-code and registers active process"
                           (and (null exit-code)
                                (typep plan 'guest-launch-plan)
                                (find (running-guest-id rg) (list-running-foreign-guests)
                                      :key #'running-guest-id)))
                    (let ((stopped (stop-foreign-guest (running-guest-id rg))))
                      (check "stop-foreign-guest terminates and removes tracked process by ID"
                             (and stopped
                                  (= (running-guest-id stopped) (running-guest-id rg))
                                  (null (find (running-guest-id rg) (list-running-foreign-guests)
                                              :key #'running-guest-id))))))
               (stop-foreign-guest (running-guest-id rg) :signal sb-posix:sigkill))))

         ;; 9c. Stop by guest name
         (let* ((sleeper2 (make-instance 'foreign-guest-app
                                         :name :named-sleeper
                                         :runtime :native
                                         :tier :passthrough
                                         :command '("/usr/bin/sleep" "30"))))
           (multiple-value-bind (rg _code _plan)
               (launch-foreign-guest sleeper2 :wait nil)
             (declare (ignore _code _plan))
             (unwind-protect
                  (progn
                    (check "stop-foreign-guest terminates tracked process by guest name"
                           (and (stop-foreign-guest :named-sleeper)
                                (null (find (running-guest-id rg) (list-running-foreign-guests)
                                            :key #'running-guest-id)))))
               (stop-foreign-guest (running-guest-id rg) :signal sb-posix:sigkill))))

         ;; 9d. Live :strict bwrap launch test (when /usr/bin/bwrap is available on host)
         (if (probe-file "/usr/bin/bwrap")
             (let* ((ro-dir (format nil "~A/ro-data" tmp-cg))
                    (rw-dir (format nil "~A/rw-data" tmp-cg))
                    (out (make-string-output-stream))
                    (strict-live
                      (make-instance 'foreign-guest-app
                                     :name :bwrap-smoke
                                     :runtime :native
                                     :tier :strict
                                     :command '("/usr/bin/sh" "-c"
                                                "cat /mnt/ro/secret.txt && echo wrote > /mnt/rw/out.txt && echo HOME_COUNT=$(ls -A \"$HOME\" | wc -l)")
                                     :wayland-p nil
                                     :network-p nil
                                     :ro-paths (list (cons ro-dir "/mnt/ro"))
                                     :rw-paths (list (cons rw-dir "/mnt/rw")))))
               (write-text-file (format nil "~A/secret.txt" ro-dir) (format nil "RO_DATA_OK~%"))
               (ensure-directories-exist (format nil "~A/" rw-dir))
               (multiple-value-bind (rg exit-code plan)
                   (launch-foreign-guest strict-live
                                         :wait t
                                         :home "/home/sandbox-user"
                                         :runtime-dir nil
                                         :wayland-display nil
                                         :output out
                                         :error out)
                 (let ((captured (get-output-stream-string out)))
                   (check "live :strict bwrap launch isolates $HOME, mounts ro/rw paths, and exits 0"
                          (and (typep rg 'running-foreign-guest)
                               (eq (running-guest-tier rg) :strict)
                               (eql exit-code 0)
                               (eq :bwrap (getf (guest-plan-isolation plan) :sandbox))
                               (search "RO_DATA_OK" captured)
                               (search "HOME_COUNT=0" captured)
                               (probe-file (format nil "~A/out.txt" rw-dir)))))))
             (format t "  [SKIP] /usr/bin/bwrap not installed on host; skipping live strict bwrap test.~%")))
    (ignore-errors (sb-ext:run-program "/bin/rm" (list "-rf" tmp-cg) :wait t))))

(format t "~&Guest tests finished: ~D passed, ~D failed.~%" *pass* *fail*)
(when (> *fail* 0)
  (sb-ext:exit :code 1))
