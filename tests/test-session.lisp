(in-package #:cl-user)

(defpackage #:cl-lblm-session-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-session-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defmacro check (desc form)
  `(if ,form
       (progn (incf *pass*) (format t "  [PASS] ~A~%" ,desc))
       (progn (incf *fail*) (format t "  [FAIL] ~A~%" ,desc))))

(defmacro signals (type form)
  `(handler-case (progn ,form nil)
     (,type (condition) condition)))

(defun write-file-text (path text)
  (let ((native (sb-ext:parse-native-namestring path)))
    (ensure-directories-exist native)
    (with-open-file (out native :direction :output :if-exists :supersede
                                :if-does-not-exist :create
                                :external-format :utf-8)
      (write-string text out))))

(defun read-file-text (path)
  (when (probe-file path)
    (with-open-file (in (sb-ext:parse-native-namestring path)
                        :direction :input :external-format :utf-8)
      (let ((buf (make-string (file-length in))))
        (read-sequence buf in)
        buf))))

(defun make-temp-dir (prefix)
  (let ((dir (format nil "/tmp/~A-~D-~D"
                     prefix (sb-posix:getpid) (get-internal-real-time))))
    (sb-posix:mkdir dir #o700)
    dir))

(defun rm-rf (path)
  (ignore-errors
    (sb-ext:run-program "/bin/rm" (list "-rf" path) :wait t :output nil :error nil)))

(defun start-daemon-thread (name fn)
  (sb-thread:make-thread fn :name name))

(defun wait-for-file (path &optional (timeout-s 3.0))
  (let ((deadline (+ (monotonic-seconds) timeout-s)))
    (loop until (or (probe-file path) (>= (monotonic-seconds) deadline))
          do (sleep 0.01))
    (not (null (probe-file path)))))

(defun pid-alive-p (pid)
  (and (integerp pid)
       (> pid 0)
       (handler-case
           (progn (sb-posix:kill pid 0) t)
         (sb-posix:syscall-error () nil))))

(defun write-mock-auth-helper (path)
  (write-file-text
   path
   "#!/usr/bin/env python3
import sys
data = sys.stdin.buffer.read(4097)
if len(data) == 0 or len(data) > 4096:
    sys.exit(2)
parts = data.split(b'\\x00')
if len(parts) != 3 or parts[2] != b'':
    sys.exit(2)
user = parts[0].decode('utf-8', 'strict')
pw   = parts[1].decode('utf-8', 'strict')
valid = {
    'lilac': 'lilac-secret',
    'alice': 'alice-secret',
    'bob':   'bob-secret',
}
if valid.get(user) == pw:
    sys.exit(0)
sys.exit(1)
")
  (sb-posix:chmod path #o755))

(defun write-mock-long-lived-script (path &optional marker-file)
  (write-file-text
   path
   (format nil "#!/bin/sh~%~
                ~@[printf 'USER=%s;XDG_RUNTIME_DIR=%s;XDG_SESSION_ID=%s;XDG_SEAT=%s;XDG_VTNR=%s;ARGS=%s\\n' \"$USER\" \"$XDG_RUNTIME_DIR\" \"$XDG_SESSION_ID\" \"$XDG_SEAT\" \"$XDG_VTNR\" \"$*\" > ~A~%~]~
                trap 'exit 0' TERM INT~%~
                exec sleep 60~%"
           marker-file))
  (sb-posix:chmod path #o755))

;;; ---------------------------------------------------------------------------
;;; 1. Pure-Data Session Config Loader & Passwd Lookup
;;; ---------------------------------------------------------------------------

(defun test-session-config-and-passwd (tmpdir)
  ;; Load real desktop, hardware, and MNT Reform 2 image session.sexp templates
  (let* ((root (truename "."))
         (dsk-cfg (load-session-config
                   :path (namestring (merge-pathnames "image/desktop/mkosi.extra/etc/lilac/session.sexp" root))))
         (hw-cfg (load-session-config
                  :path (namestring (merge-pathnames "image/hardware/mkosi.extra/etc/lilac/session.sexp" root))))
         (ref-cfg (load-session-config
                   :path (namestring (merge-pathnames "image/reform/etc/lilac/session.sexp" root)))))
    (check "staged desktop image session.sexp loads cleanly as :greeter with :generix default and :minimal/:kms-bridge/:kms/:kms-minimal profiles"
           (let ((kmsb (find :kms-bridge (getf dsk-cfg :sessions)
                             :key (lambda (p) (getf p :id)) :test #'eq))
                 (kms-min (find :kms-minimal (getf dsk-cfg :sessions)
                                :key (lambda (p) (getf p :id)) :test #'eq)))
             (and (eql 1 (getf dsk-cfg :version))
                  (eq :greeter (getf dsk-cfg :mode))
                  (string= "lilac" (getf dsk-cfg :autologin-user))
                  (string= "seat0" (getf dsk-cfg :seat))
                  (eql 1 (getf dsk-cfg :vt))
                  (eq t (getf dsk-cfg :manage-compositor))
                  (eq :desktop (getf dsk-cfg :generation-slot))
                  (eq :generix (getf dsk-cfg :default-session))
                  (equal '(:generix :minimal :kms-bridge :kms :kms-minimal)
                         (mapcar (lambda (p) (getf p :id)) (getf dsk-cfg :sessions)))
                  (not (member "XDG_SESSION_TYPE=wayland" (getf dsk-cfg :compositor-env) :test #'string=))
                  (equal '("--minimal") (getf (second (getf dsk-cfg :sessions)) :args))
                  kmsb
                  (equal '("--backend" "kms" "--with-wl-bridge") (getf kmsb :args))
                  (member "GENERIX_HAL_BACKEND=kms" (getf kmsb :env) :test #'string=)
                  (member "GENERIX_WL_BRIDGE=1" (getf kmsb :env) :test #'string=)
                  kms-min
                  (equal '("--backend" "kms" "--minimal") (getf kms-min :args))
                  (member "GENERIX_HAL_BACKEND=kms" (getf kms-min :env) :test #'string=)
                  (member "LILAC_SESSION_PROFILE=minimal" (getf kms-min :env) :test #'string=)
                  (not (member "XDG_SESSION_TYPE=wayland" (getf kms-min :env) :test #'string=))
                  (member "LIBSEAT_BACKEND=seatd" (getf dsk-cfg :compositor-env) :test #'string=)
                  (string= "/run/user" (getf dsk-cfg :runtime-dir-root)))))
    (check "staged hardware image session.sexp loads cleanly with :generix default and :minimal/:kms-bridge/:kms/:kms-minimal profiles"
           (let ((kms-min (find :kms-minimal (getf hw-cfg :sessions)
                                :key (lambda (p) (getf p :id)) :test #'eq)))
             (and (eq :greeter (getf hw-cfg :mode))
                  (eq :generix (getf hw-cfg :default-session))
                  (equal '(:generix :minimal :kms-bridge :kms :kms-minimal)
                         (mapcar (lambda (p) (getf p :id)) (getf hw-cfg :sessions)))
                  (not (member "XDG_SESSION_TYPE=wayland" (getf hw-cfg :compositor-env) :test #'string=))
                  kms-min
                  (equal '("--backend" "kms" "--minimal") (getf kms-min :args))
                  (member "GENERIX_HAL_BACKEND=kms" (getf kms-min :env) :test #'string=)
                  (member "LILAC_SESSION_PROFILE=minimal" (getf kms-min :env) :test #'string=))))
    (check "staged MNT Reform 2 session.sexp defaults to :kms-minimal (Pure KMS, no Wayland) and offers :kms, :generix, :minimal, :minimal-pixman, and :kms-bridge"
           (let ((kms-min (find :kms-minimal (getf ref-cfg :sessions)
                                :key (lambda (p) (getf p :id)) :test #'eq))
                 (pix (find :minimal-pixman (getf ref-cfg :sessions)
                            :key (lambda (p) (getf p :id)) :test #'eq)))
             (and (eq :greeter (getf ref-cfg :mode))
                  (eq :kms-minimal (getf ref-cfg :default-session))
                  (equal '(:kms-minimal :kms :generix :minimal :minimal-pixman :kms-bridge)
                         (mapcar (lambda (p) (getf p :id)) (getf ref-cfg :sessions)))
                  (not (member "XDG_SESSION_TYPE=wayland" (getf ref-cfg :compositor-env) :test #'string=))
                  kms-min
                  (equal '("--backend" "kms" "--minimal") (getf kms-min :args))
                  (member "GENERIX_HAL_BACKEND=kms" (getf kms-min :env) :test #'string=)
                  (member "LILAC_SESSION_PROFILE=minimal" (getf kms-min :env) :test #'string=)
                  (not (member "XDG_SESSION_TYPE=wayland" (getf kms-min :env) :test #'string=))
                  pix
                  (equal '("--minimal") (getf pix :args))
                  (member "WLR_RENDERER=pixman" (getf pix :env) :test #'string=)))))

  ;; Missing file returns safe disabled default
  (let ((missing (load-session-config :path (format nil "~A/nonexistent-session.sexp" tmpdir))))
    (check "load-session-config returns safe :disabled default when file is missing"
           (and (eql 1 (getf missing :version))
                (eq :disabled (getf missing :mode))
                (string= "seat0" (getf missing :seat))
                (eql 1 (getf missing :vt))
                (string= "/run/user" (getf missing :runtime-dir-root)))))

  ;; Valid :greeter and :disabled configs
  (let ((greeter-path (format nil "~A/greeter.sexp" tmpdir))
        (disabled-path (format nil "~A/disabled.sexp" tmpdir)))
    (write-file-text greeter-path "(:version 1 :mode :greeter :seat \"seat1\" :vt 2 :runtime-dir-root \"/tmp/rt\")")
    (write-file-text disabled-path "(:version 1 :mode :disabled)")
    (let ((g (load-session-config :path greeter-path))
          (d (load-session-config :path disabled-path)))
      (check "load-session-config accepts valid :greeter and :disabled configs"
             (and (eq :greeter (getf g :mode))
                  (string= "seat1" (getf g :seat))
                  (eql 2 (getf g :vt))
                  (string= "/tmp/rt" (getf g :runtime-dir-root))
                  (eq :disabled (getf d :mode))))))

  ;; Reject unsafe reader macros and invalid schema values
  (let ((bad-eval (format nil "~A/bad-eval.sexp" tmpdir))
        (bad-quote (format nil "~A/bad-quote.sexp" tmpdir))
        (bad-mode (format nil "~A/bad-mode.sexp" tmpdir))
        (bad-auto (format nil "~A/bad-auto.sexp" tmpdir))
        (bad-root (format nil "~A/bad-root.sexp" tmpdir))
        (bad-vt   (format nil "~A/bad-vt.sexp" tmpdir)))
    (write-file-text bad-eval  "(:version 1 :mode #.(intern \"DISABLED\" :keyword))")
    (write-file-text bad-quote "(:version 1 :mode ':disabled)")
    (write-file-text bad-mode  "(:version 1 :mode :magic)")
    (write-file-text bad-auto  "(:version 1 :mode :autologin)")
    (write-file-text bad-root  "(:version 1 :mode :disabled :runtime-dir-root \"/\")")
    (write-file-text bad-vt    "(:version 1 :mode :disabled :vt 99)")
    (check "load-session-config rejects #. read-eval"
           (not (null (signals error (load-session-config :path bad-eval)))))
    (check "load-session-config rejects quote reader syntax"
           (not (null (signals error (load-session-config :path bad-quote)))))
    (check "load-session-config rejects unknown :mode"
           (not (null (signals error (load-session-config :path bad-mode)))))
    (check "load-session-config rejects :autologin without :autologin-user"
           (not (null (signals error (load-session-config :path bad-auto)))))
    (check "load-session-config rejects unsafe :runtime-dir-root \"/\""
           (not (null (signals error (load-session-config :path bad-root)))))
    (check "load-session-config rejects out-of-range :vt"
           (not (null (signals error (load-session-config :path bad-vt))))))

  ;; Pure-Lisp passwd lookup & username validation
  (let ((passwd (format nil "~A/passwd-lookup" tmpdir)))
    (write-file-text
     passwd
     (format nil "# comment~%~
                  root:x:0:0:root:/root:/bin/sh~%~
                  lilac:x:1000:1000:Lilac User:~A/home/lilac:/bin/bash~%"
             tmpdir))
    (multiple-value-bind (uid gid home shell)
        (resolve-user-passwd-entry "lilac" :passwd-path passwd)
      (check "resolve-user-passwd-entry resolves uid, gid, home, and shell"
             (and (eql uid 1000)
                  (eql gid 1000)
                  (string= home (format nil "~A/home/lilac" tmpdir))
                  (string= shell "/bin/bash"))))
    (check "resolve-user-passwd-entry rejects invalid usernames (.., /, whitespace, empty)"
           (and (null (resolve-user-passwd-entry "" :passwd-path passwd))
                (null (resolve-user-passwd-entry ".." :passwd-path passwd))
                (null (resolve-user-passwd-entry "../root" :passwd-path passwd))
                (null (resolve-user-passwd-entry "a/b" :passwd-path passwd))
                (null (resolve-user-passwd-entry "bad user" :passwd-path passwd))
                (null (resolve-user-passwd-entry "-evil" :passwd-path passwd))
                (null (resolve-user-passwd-entry "nonexistent" :passwd-path passwd))))))

;;; ---------------------------------------------------------------------------
;;; 2. Direct linux-session-provider Autologin & Compositor Reaping
;;; ---------------------------------------------------------------------------

(defun test-provider-autologin-and-reaping (tmpdir)
  (let* ((rt-root (format nil "~A/direct-run-user" tmpdir))
         (home-dir (format nil "~A/direct-home/lilac" tmpdir))
         (passwd (format nil "~A/direct-passwd" tmpdir))
         (cfg-path (format nil "~A/direct-session.sexp" tmpdir))
         (mock-sup (format nil "~A/mock-direct-cl-init" tmpdir))
         (mock-comp (format nil "~A/mock-direct-comp" tmpdir))
         (sup-marker (format nil "~A/direct-sup.txt" tmpdir)))
    (write-file-text passwd (format nil "lilac:x:1000:1000:Lilac:~A:/bin/sh~%" home-dir))
    (write-mock-long-lived-script mock-sup sup-marker)
    (write-file-text mock-comp (format nil "#!/bin/sh~%exit 0~%"))
    (sb-posix:chmod mock-comp #o755)
    (write-file-text
     cfg-path
     (format nil "(:version 1 :mode :autologin :seat \"seat0\" :vt 1 :autologin-user \"lilac\" :manage-compositor nil :runtime-dir-root ~S :user-supervisor (~S \"--serve\"))"
             rt-root mock-sup))

    (let ((prov (make-linux-session-provider :config-path cfg-path
                                             :passwd-path passwd
                                             :runtime-dir-root rt-root
                                             :spawn-helper nil
                                             :chown-p nil
                                             :logd-socket-path nil)))
      (unwind-protect
           (progn
             (provider-start prov)
             (let* ((sessions (provider-list-sessions prov))
                    (s1 (first sessions))
                    (expected-rt (format nil "~A/1000" rt-root)))
               (check "provider-start autologin creates sess-1 with 0700 runtime-dir and user supervisor"
                      (and (= 1 (length sessions))
                           (string= "sess-1" (os-session-id s1))
                           (string= "lilac" (os-session-user s1))
                           (eql 1000 (os-session-uid s1))
                           (eq :active (os-session-state s1))
                           (string= expected-rt (os-session-runtime-dir s1))
                           (probe-file expected-rt)
                           (= #o700 (logand #o777 (sb-posix:stat-mode (sb-posix:stat expected-rt))))
                           (probe-file (format nil "~A/.config/lilac/services.d" home-dir))
                           (probe-file (format nil "~A/.cache" home-dir))
                           (integerp (os-session-user-supervisor-pid s1))))
               (wait-for-file sup-marker 2.0)
               (let ((marker (or (read-file-text sup-marker) "")))
                 (check "autologin user supervisor receives XDG_RUNTIME_DIR, XDG_SESSION_ID, --socket, --manifest"
                        (and (search (format nil "XDG_RUNTIME_DIR=~A" expected-rt) marker)
                             (search "XDG_SESSION_ID=sess-1" marker)
                             (search "--socket" marker)
                             (search "--manifest-dir" marker))))
               ;; Logout cleans up runtime dir and stops supervisor
               (let ((sup-pid (os-session-user-supervisor-pid s1))
                     (res (provider-logout-session prov "sess-1")))
                 (check "provider-logout-session stops supervisor, removes runtime-dir, clears active sessions"
                        (and (eq t (getf res :stopped))
                             (string= "sess-1" (getf res :id))
                             (string= "lilac" (getf res :user))
                             (null (provider-list-sessions prov))
                             (null (provider-get-session prov "sess-1"))
                             (null (probe-file expected-rt))
                             (not (pid-alive-p sup-pid)))))
               ;; Reaping when managed compositor exits immediately
               (let ((s2 (provider-login-session prov "lilac" ""
                                                 :seat "seat0" :vt 2
                                                 :command (list mock-comp)
                                                 :skip-auth t)))
                 (check "session with short-lived compositor starts cleanly"
                        (and (string= "sess-2" (os-session-id s2))
                             (integerp (os-session-compositor-pid s2))))
                 (let ((deadline (+ (monotonic-seconds) 2.0d0))
                       (reaped 0))
                   (loop until (or (> reaped 0) (>= (monotonic-seconds) deadline))
                         do (incf reaped (provider-reap-sessions prov))
                            (sleep 0.02))
                   (check "provider-reap-sessions closes session and cleans runtime-dir when compositor exits"
                          (and (> reaped 0)
                               (null (provider-get-session prov "sess-2"))
                               (null (probe-file expected-rt))))))))
        (ignore-errors (provider-stop prov))))))

;;; ---------------------------------------------------------------------------
;;; 3. End-to-End hostd + hostd-backend + lilac-system-backend + lilac-ctl + Greeter + Authz
;;; ---------------------------------------------------------------------------

(defun test-end-to-end-session-stack (tmpdir)
  ;; Default make-hostd-server registers :linux-session provider
  (let ((default-srv (make-hostd-server :socket-path (format nil "~A/unused-sess-default.sock" tmpdir)
                                        :session-config-path nil
                                        :auto-dhcp nil)))
    (check "default make-hostd-server registers :linux-session provider"
           (not (null (member :linux-session
                              (mapcar #'provider-name (list-registered-host-providers default-srv)))))))

  (let* ((euid (sb-posix:geteuid))
         (egid (sb-posix:getegid))
         (other-uid (+ euid 100))
         (other-gid (+ egid 100))
         (mock-auth (format nil "~A/e2e-mock-auth" tmpdir))
         (mock-sup  (format nil "~A/e2e-mock-sup" tmpdir))
         (mock-cmd  (format nil "~A/e2e-mock-cmd" tmpdir))
         (cmd-marker (format nil "~A/e2e-cmd-env.txt" tmpdir))
         (rt-root   (format nil "~A/e2e-run-user" tmpdir))
         (home-lilac (format nil "~A/e2e-home/lilac" tmpdir))
         (home-alice (format nil "~A/e2e-home/alice" tmpdir))
         (logd-dir  (format nil "~A/e2e-logd" tmpdir))
         (logd-sock (format nil "~A/e2e-logd.sock" tmpdir))
         (passwd-wheel (format nil "~A/e2e-passwd-wheel" tmpdir))
         (group-wheel  (format nil "~A/e2e-group-wheel" tmpdir))
         (passwd-nonwheel (format nil "~A/e2e-passwd-nonwheel" tmpdir))
         (group-nonwheel  (format nil "~A/e2e-group-nonwheel" tmpdir))
         (cfg-auto  (format nil "~A/e2e-session-auto.sexp" tmpdir))
         (sock-wheel (format nil "~A/hostd-sess-wheel.sock" tmpdir))
         (sock-nonwheel (format nil "~A/hostd-sess-nonwheel.sock" tmpdir))
         (logd-srv nil)
         (logd-thr nil))
    (write-mock-auth-helper mock-auth)
    (write-mock-long-lived-script mock-sup)
    (write-mock-long-lived-script mock-cmd cmd-marker)
    ;; Peer (euid) is "lilac" (wheel), "alice" is another uid (other-uid)
    (write-file-text passwd-wheel
                     (format nil "lilac:x:~D:~D:Lilac:~A:/bin/sh~%alice:x:~D:~D:Alice:~A:/bin/sh~%"
                             euid egid home-lilac other-uid other-gid home-alice))
    (write-file-text group-wheel
                     (format nil "lilac:x:~D:~%wheel:x:10:lilac~%alice:x:~D:~%" egid other-gid))
    ;; Peer (euid) is "bob" (non-wheel), "alice" is another uid (other-uid)
    (write-file-text passwd-nonwheel
                     (format nil "bob:x:~D:~D:Bob:~A:/bin/sh~%alice:x:~D:~D:Alice:~A:/bin/sh~%"
                             euid egid home-lilac other-uid other-gid home-alice))
    (write-file-text group-nonwheel
                     (format nil "bob:x:~D:~%alice:x:~D:~%" egid other-gid))
    (write-file-text
     cfg-auto
     (format nil "(:version 1 :mode :autologin :seat \"seat0\" :vt 1 :autologin-user \"lilac\" :manage-compositor nil :runtime-dir-root ~S :user-supervisor (~S \"--serve\"))"
             rt-root mock-sup))

    (unwind-protect
         (progn
           (setf logd-srv (make-logd-server :socket-path logd-sock
                                            :store-dir logd-dir
                                            :enable-kmsg nil
                                            :init-socket-path nil))
           (start-logd-server logd-srv)
           (setf logd-thr (start-daemon-thread "sess-test-logd" (lambda () (run-logd logd-srv :tick-seconds 0.01))))
           (wait-for-file logd-sock)

           ;; --- Server A: Wheel caller ("lilac" == euid) + autologin + interactive login/lock/unlock/logout + ctl + greeter ---
           (let* ((sess-prov (make-linux-session-provider :config-path cfg-auto
                                                          :passwd-path passwd-wheel
                                                          :group-path group-wheel
                                                          :runtime-dir-root rt-root
                                                          :auth-helper mock-auth
                                                          :spawn-helper nil
                                                          :user-supervisor-cmd (list mock-sup "--serve")
                                                          :logd-socket-path logd-sock
                                                          :chown-p nil))
                  (srv (make-hostd-server :socket-path sock-wheel
                                          :providers (list sess-prov)
                                          :auth-helper mock-auth
                                          :passwd-path passwd-wheel
                                          :group-path group-wheel
                                          :spawn-helper nil
                                          :logd-socket-path logd-sock
                                          :owner-is-admin-p nil))
                  (thr nil)
                  (hb (make-hostd-backend :socket-path sock-wheel))
                  (sys (make-lilac-system-backend :init-backend nil
                                                  :logd-backend (make-logd-backend :socket-path logd-sock)
                                                  :host-backend hb
                                                  :fallback-host-backend nil)))
             (unwind-protect
                  (progn
                    (start-hostd-server srv)
                    (setf thr (start-daemon-thread "sess-test-hostd-a" (lambda () (run-hostd srv :tick-seconds 0.01))))
                    (wait-for-file sock-wheel)

                    (check "hostd-backend and lilac-system-backend advertise :sessions capability"
                           (and (member :sessions (backend-capabilities hb))
                                (member :sessions (backend-capabilities sys))))

                    ;; 1. Autologin session visible over socket
                    (let* ((sessions (list-os-sessions sys))
                           (s1 (get-os-session sys "sess-1"))
                           (insp (inspect-os-object sys :session "sess-1")))
                      (check "autologin session sess-1 is hydrated via hostd-backend and inspect-os-object"
                             (and (= 1 (length sessions))
                                  (typep s1 'os-session)
                                  (string= "sess-1" (os-session-id s1))
                                  (string= "lilac" (os-session-user s1))
                                  (eq :active (os-session-state s1))
                                  (typep insp 'os-session)
                                  (string= "sess-1" (os-session-id insp)))))

                    ;; 2. Interactive login: wrong password rejected, right password succeeds & spawns command
                    (let ((bad (signals os-remote-error (login-os-session sys "alice" "wrong-pw"))))
                      (check "login-os-session rejects wrong password with :auth-failed"
                             (and bad (eq :auth-failed (os-error-type bad)))))

                    (let ((s2 (login-os-session sys "alice" "alice-secret"
                                                :seat "seat1" :vt 3
                                                :command (list mock-cmd "--desktop"))))
                      (check "login-os-session creates sess-2 for alice with spawned compositor + user supervisor"
                             (and (typep s2 'os-session)
                                  (string= "sess-2" (os-session-id s2))
                                  (string= "alice" (os-session-user s2))
                                  (eql other-uid (os-session-uid s2))
                                  (string= "seat1" (os-session-seat s2))
                                  (eql 3 (os-session-vt s2))
                                  (eq :active (os-session-state s2))
                                  (integerp (os-session-user-supervisor-pid s2))
                                  (integerp (os-session-compositor-pid s2))))
                      (wait-for-file cmd-marker 2.0)
                      (let ((txt (or (read-file-text cmd-marker) "")))
                        (check "spawned session command receives XDG_SESSION_ID, XDG_SEAT, XDG_VTNR, and XDG_RUNTIME_DIR"
                               (and (search "USER=alice" txt)
                                    (search "XDG_SESSION_ID=sess-2" txt)
                                    (search "XDG_SEAT=seat1" txt)
                                    (search "XDG_VTNR=3" txt)
                                    (search (format nil "~A/~D" rt-root other-uid) txt)))))

                    ;; 3. Owner lock & unlock on own session (lilac -> sess-1)
                    (let ((locked (lock-os-session sys "sess-1")))
                      (check "owner can lock own session without auth ticket -> :locked"
                             (and (typep locked 'os-session)
                                  (eq :locked (os-session-state locked))
                                  (eq :locked (os-session-state (get-os-session sys "sess-1"))))))
                    (let ((bad-unlock (signals os-remote-error (unlock-os-session sys "sess-1" "nope"))))
                      (check "unlock-os-session rejects wrong password with :auth-failed"
                             (and bad-unlock
                                  (eq :auth-failed (os-error-type bad-unlock))
                                  (eq :locked (os-session-state (get-os-session sys "sess-1"))))))
                    (let ((unlocked (unlock-os-session sys "sess-1" "lilac-secret")))
                      (check "unlock-os-session unlocks with valid owner password -> :active"
                             (and (typep unlocked 'os-session)
                                  (eq :active (os-session-state unlocked)))))

                    ;; 4. Wheel caller targeting ANOTHER user's session (alice's sess-2):
                    ;;    Requires auth ticket before lock/logout; allowed after authenticate-os-user!
                    (let ((e-lock (signals os-remote-error (lock-os-session sys "sess-2")))
                          (e-logout (signals os-remote-error (logout-os-session sys "sess-2"))))
                      (check "wheel user without ticket gets :auth-required when locking/logging out another user's session"
                             (and e-lock (eq :auth-required (os-error-type e-lock))
                                  e-logout (eq :auth-required (os-error-type e-logout)))))

                    (authenticate-os-user sys "lilac-secret" :ttl 120)
                    (let* ((alice-before (get-os-session sys "sess-2"))
                           (alice-comp-pid (os-session-compositor-pid alice-before))
                           (alice-sup-pid (os-session-user-supervisor-pid alice-before))
                           (alice-rt (os-session-runtime-dir alice-before))
                           (locked-other (lock-os-session sys "sess-2"))
                           (logout-other (logout-os-session sys "sess-2")))
                      (check "wheel user with valid ticket can lock and logout another user's session and clean resources"
                             (and (eq :locked (os-session-state locked-other))
                                  (eq t (getf logout-other :stopped))
                                  (string= "sess-2" (getf logout-other :id))
                                  (string= "alice" (getf logout-other :user))
                                  (null (get-os-session sys "sess-2"))
                                  (null (probe-file alice-rt))
                                  (not (pid-alive-p alice-comp-pid))
                                  (not (pid-alive-p alice-sup-pid)))))

                    ;; 5. Re-login works cleanly after logout
                    (let ((s3 (login-os-session sys "alice" "alice-secret" :seat "seat1" :vt 4)))
                      (check "re-login after logout creates fresh session sess-3 cleanly"
                             (and (string= "sess-3" (os-session-id s3))
                                  (eq :active (os-session-state s3))
                                  (probe-file (os-session-runtime-dir s3))))
                      (logout-os-session sys "sess-3"))

                    ;; 6. lilac-ctl session parser + execution round-trips
                    (let ((p-list (parse-ctl-args '("session")))
                          (p-stat (parse-ctl-args '("session" "status" "sess-1" "--sexp")))
                          (p-log  (parse-ctl-args '("session" "login" "alice" "--password-stdin" "--seat" "seat2" "--vt" "5" "--" "/bin/true")))
                          (p-lck  (parse-ctl-args '("session" "lock" "sess-1")))
                          (p-unl  (parse-ctl-args '("session" "unlock" "sess-1" "--password-stdin")))
                          (p-out  (parse-ctl-args '("session" "logout" "sess-1")))
                          (p-grt  (parse-ctl-args '("greeter" "--seat" "seat0" "--vt" "2" "--once" "--" "/bin/true"))))
                      (check "parse-ctl-args parses session and greeter subcommands accurately"
                             (and (eq :session (getf p-list :command))
                                  (eq :list (getf p-list :subcommand))
                                  (eq :status (getf p-stat :subcommand))
                                  (string= "sess-1" (getf p-stat :id))
                                  (eq t (getf p-stat :sexp))
                                  (eq :login (getf p-log :subcommand))
                                  (string= "alice" (getf p-log :username))
                                  (eq t (getf p-log :password-stdin))
                                  (string= "seat2" (getf p-log :seat))
                                  (eql 5 (getf p-log :vt))
                                  (equal '("/bin/true") (getf p-log :exec-command))
                                  (eq :lock (getf p-lck :subcommand))
                                  (eq :unlock (getf p-unl :subcommand))
                                  (eq t (getf p-unl :password-stdin))
                                  (eq :logout (getf p-out :subcommand))
                                  (eq :greeter (getf p-grt :command))
                                  (eql 2 (getf p-grt :vt))
                                  (eq t (getf p-grt :once))
                                  (equal '("/bin/true") (getf p-grt :exec-command)))))

                    (let ((out (make-string-output-stream)))
                      (multiple-value-bind (res code)
                          (execute-ctl-command sys (parse-ctl-args '("session" "list")) :stream out)
                        (let ((text (get-output-stream-string out)))
                          (check "lilac-ctl session list prints active sessions table"
                                 (and (eql 0 code)
                                      (= 1 (length res))
                                      (search "sess-1" text)
                                      (search "lilac" text))))))

                    (let ((out (make-string-output-stream)))
                      (let ((*standard-input* (make-string-input-stream (format nil "alice-secret~%"))))
                        (multiple-value-bind (res code)
                            (execute-ctl-command sys (parse-ctl-args '("session" "login" "alice" "--password-stdin" "--seat" "seat0" "--vt" "6"))
                                                 :stream out)
                          (let ((sid (getf res :id)))
                            (check "lilac-ctl session login --password-stdin opens session"
                                   (and (eql 0 code)
                                        (stringp sid)
                                        (string= "alice" (getf res :user))))
                            ;; lock, unlock, logout via ctl
                            (let ((out2 (make-string-output-stream)))
                              (multiple-value-bind (lres lcode)
                                  (execute-ctl-command sys (parse-ctl-args (list "session" "lock" sid)) :stream out2)
                                (check "lilac-ctl session lock locks session"
                                       (and (eql 0 lcode)
                                            (eq :locked (getf lres :state))))))
                            (let ((out3 (make-string-output-stream))
                                  (*standard-input* (make-string-input-stream (format nil "alice-secret~%"))))
                              (multiple-value-bind (ures ucode)
                                  (execute-ctl-command sys (parse-ctl-args (list "session" "unlock" sid "--password-stdin")) :stream out3)
                                (check "lilac-ctl session unlock --password-stdin unlocks session"
                                       (and (eql 0 ucode)
                                            (eq :active (getf ures :state))))))
                            (let ((out4 (make-string-output-stream)))
                              (multiple-value-bind (ores ocode)
                                  (execute-ctl-command sys (parse-ctl-args (list "session" "logout" sid)) :stream out4)
                                (check "lilac-ctl session logout terminates session"
                                       (and (eql 0 ocode)
                                            (eq t (getf ores :stopped))))))))))

                    ;; 7. run-greeter-session TUI test: bad login -> retry -> good login -> returns os-session
                    (let* ((in (make-string-input-stream (format nil "alice~%wrong-pw~%alice~%alice-secret~%")))
                           (out (make-string-output-stream)))
                      (multiple-value-bind (sess status)
                          (run-greeter-session sys :input in :output out :seat "seat0" :vt 2)
                        (let ((transcript (get-output-stream-string out)))
                          (check "run-greeter-session retries after failed login and returns os-session on success"
                                 (and (eq :ok status)
                                      (typep sess 'os-session)
                                      (string= "alice" (os-session-user sess))
                                      (search "LILAC OS Login" transcript)
                                      (search "Login failed:" transcript)
                                      (search "Welcome, alice!" transcript)))
                          (when sess
                            (logout-os-session sys (os-session-id sess))))))

                    ;; Greeter --once fails cleanly on bad password
                    (let* ((in (make-string-input-stream (format nil "alice~%wrong-pw~%")))
                           (out (make-string-output-stream)))
                      (multiple-value-bind (sess status)
                          (run-greeter-session sys :input in :output out :seat "seat0" :vt 2 :once-p t)
                        (check "run-greeter-session with :once-p t exits cleanly on failed login"
                               (and (null sess)
                                    (eq :failed status)
                                    (search "Login failed:" (get-output-stream-string out)))))))
               (setf (hostd-server-running-p srv) nil)
               (when thr (ignore-errors (sb-thread:join-thread thr)))
               (ignore-errors (stop-hostd-server srv))))

           ;; --- Server B: Non-wheel caller ("bob" == euid) vs other user ("alice" == other-uid) ---
           (let* ((sess-prov (make-linux-session-provider :config-path nil
                                                          :passwd-path passwd-nonwheel
                                                          :group-path group-nonwheel
                                                          :runtime-dir-root rt-root
                                                          :auth-helper mock-auth
                                                          :spawn-helper nil
                                                          :user-supervisor-cmd nil
                                                          :logd-socket-path logd-sock
                                                          :chown-p nil))
                  (srv (make-hostd-server :socket-path sock-nonwheel
                                          :providers (list sess-prov)
                                          :auth-helper mock-auth
                                          :passwd-path passwd-nonwheel
                                          :group-path group-nonwheel
                                          :spawn-helper nil
                                          :logd-socket-path logd-sock
                                          :owner-is-admin-p nil))
                  (thr nil)
                  (hb (make-hostd-backend :socket-path sock-nonwheel)))
             (unwind-protect
                  (progn
                    (start-hostd-server srv)
                    (setf thr (start-daemon-thread "sess-test-hostd-b" (lambda () (run-hostd srv :tick-seconds 0.01))))
                    (wait-for-file sock-nonwheel)

                    ;; Open sessions for alice (other-uid) and bob (euid)
                    (let ((s-alice (login-os-session hb "alice" "alice-secret"))
                          (s-bob   (login-os-session hb "bob" "bob-secret")))
                      ;; Non-wheel bob CANNOT lock or logout alice's session -> :permission-denied
                      (let ((e1 (signals os-remote-error (lock-os-session hb (os-session-id s-alice))))
                            (e2 (signals os-remote-error (logout-os-session hb (os-session-id s-alice)))))
                        (check "non-owner non-wheel user receives :permission-denied on lock/logout of another user's session"
                               (and e1 (eq :permission-denied (os-error-type e1))
                                    e2 (eq :permission-denied (os-error-type e2)))))
                      ;; Non-wheel bob CAN lock, unlock, and logout his OWN session!
                      (let ((l-bob (lock-os-session hb (os-session-id s-bob)))
                            (u-bob (unlock-os-session hb (os-session-id s-bob) "bob-secret"))
                            (o-bob (logout-os-session hb (os-session-id s-bob))))
                        (check "non-wheel session owner can lock, unlock, and logout own session"
                               (and (eq :locked (os-session-state l-bob))
                                    (eq :active (os-session-state u-bob))
                                    (eq t (getf o-bob :stopped)))))))
               (setf (hostd-server-running-p srv) nil)
               (when thr (ignore-errors (sb-thread:join-thread thr)))
               (ignore-errors (stop-hostd-server srv))))

           ;; Verify lilac-logd captured session audit events
           (sleep 0.05)
           (let* ((lb (make-logd-backend :socket-path logd-sock))
                  (logs (query-os-logs lb :subsystem :auth :limit 200))
                  (decisions (mapcar (lambda (r) (getf (os-log-data r) :decision)) logs)))
             (check "lilac-logd captured structured session audit events (login, lock, unlock, logout, deny, auth-failed)"
                    (and (member :session-login decisions)
                         (member :session-lock decisions)
                         (member :session-unlock decisions)
                         (member :session-logout decisions)
                         (member :auth-failed decisions)
                         (member :deny decisions)))))
      (when logd-srv (setf (logd-server-running-p logd-srv) nil))
      (when logd-thr (ignore-errors (sb-thread:join-thread logd-thr)))
      (when logd-srv (ignore-errors (stop-logd-server logd-srv))))))

(defclass mock-wait-greeter-backend (os-backend)
  ((sessions :initform nil :accessor mock-wg-sessions)
   (polls    :initform 0   :accessor mock-wg-polls)
   (logins   :initform 0   :accessor mock-wg-logins)
   (profiles :initarg :profiles :initform nil :accessor mock-wg-profiles)
   (last-profile :initform nil :accessor mock-wg-last-profile))
  (:default-initargs :name :mock-wait-greeter))

(defmethod list-os-sessions ((b mock-wait-greeter-backend))
  (copy-list (mock-wg-sessions b)))

(defmethod list-os-session-profiles ((b mock-wait-greeter-backend))
  (mock-wg-profiles b))

(defmethod get-os-session ((b mock-wait-greeter-backend) id)
  (incf (mock-wg-polls b))
  (let ((s (find id (mock-wg-sessions b) :key #'os-session-id :test #'string=)))
    ;; Simulate compositor exiting on the second poll so wait-loop returns cleanly!
    (when (and s (>= (mock-wg-polls b) 2))
      (setf (mock-wg-sessions b) (remove s (mock-wg-sessions b))
            (mock-wg-polls b) 0)
      (return-from get-os-session nil))
    s))

(defmethod login-os-session ((b mock-wait-greeter-backend) username password &key seat vt command profile)
  (declare (ignore command))
  (unless (and (string= username "lilac") (string= password "ok"))
    (error 'os-remote-error :backend b :operation :session-login
                            :type :auth-failed :message "Invalid credentials"))
  (incf (mock-wg-logins b))
  (setf (mock-wg-last-profile b) profile)
  (let ((s (make-instance 'os-session
                          :id (format nil "sess-~D" (mock-wg-logins b))
                          :user username :uid 1000 :gid 1000
                          :seat (or seat "seat0") :vt vt
                          :state :active :runtime-dir "/run/user/1000"
                          :metadata (when profile (list :session-profile profile))
                          :started-at 1)))
    (push s (mock-wg-sessions b))
    s))

(defun test-vt1-greeter-loop-and-generations (tmpdir)
  (let* ((base (format nil "~A/vt1-gen" tmpdir))
         (cfg-path (format nil "~A/session.sexp" base))
         (cmdline-path (format nil "~A/cmdline" base))
         (gen-root (format nil "~A/generations" base))
         (passwd-path (format nil "~A/passwd" base))
         (group-path (format nil "~A/group" base))
         (rt-root (format nil "~A/run-user" base))
         (home-dir (format nil "~A/home/lilac" base))
         (spawned-calls nil))
    (ensure-directories-exist (format nil "~A/" home-dir))
    (write-file-text passwd-path (format nil "lilac:x:1000:1000:LILAC:~A:/bin/bash~%" home-dir))
    (write-file-text group-path (format nil "wheel:x:998:lilac~%"))
    (stage-os-generation :desktop "gen-009"
                         '("/opt/generix/generix-gen-009")
                         :root gen-root
                         :description "Test active desktop generation")
    (write-file-text cfg-path
                (format nil "(:version 1
 :mode :greeter
 :seat \"seat0\"
 :vt 1
 :autologin-user \"lilac\"
 :manage-compositor t
 :generation-slot :desktop
 :generations-root ~S
 :runtime-dir-root ~S
 :compositor (\"/usr/bin/fallback-compositor\")
 :compositor-env (\"LIBSEAT_BACKEND=seatd\" \"WLR_RENDERER=pixman\")
 :working-dir ~S)" gen-root rt-root base))
    (write-file-text cmdline-path (format nil "console=ttyS0 lilac.session_mode=autologin~%"))
    (let ((cfg (load-session-config :path cfg-path)))
      (check "load-session-config parses :generation-slot, :generations-root, and :compositor-env"
             (and (eq :greeter (getf cfg :mode))
                  (eq :desktop (getf cfg :generation-slot))
                  (equal '("LIBSEAT_BACKEND=seatd" "WLR_RENDERER=pixman")
                         (getf cfg :compositor-env)))))
    (let ((prov (make-linux-session-provider
                 :config-path cfg-path
                 :cmdline-path cmdline-path
                 :generations-root gen-root
                 :passwd-path passwd-path
                 :group-path group-path
                 :runtime-dir-root rt-root
                 :chown-p nil
                 :spawn-fn (lambda (cmd &key user uid gid chdir env)
                             (declare (ignore uid gid chdir))
                             (push (list :cmd cmd :user user :env env) spawned-calls)
                             4242))))
      (provider-start prov)
      (let ((comp-call (find "/opt/generix/generix-gen-009" spawned-calls
                             :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "cmdline lilac.session_mode=autologin overrides :greeter and resolves active Pillar 2 :desktop generation + :compositor-env"
               (and (= 1 (length (provider-list-sessions prov)))
                    comp-call
                    (member "LIBSEAT_BACKEND=seatd" (getf comp-call :env) :test #'string=)
                    (member "WLR_RENDERER=pixman" (getf comp-call :env) :test #'string=))))
      (provider-stop prov))
    ;; Test run-greeter-session :wait-p t :loop-p t through 2 full login -> wait-for-logout cycles
    (let* ((mb (make-instance 'mock-wait-greeter-backend))
           (in (make-string-input-stream (format nil "lilac~%ok~%lilac~%ok~%")))
           (out (make-string-output-stream)))
      (multiple-value-bind (sess status)
          (run-greeter-session mb :input in :output out
                               :seat "seat0" :vt 1
                               :wait-p t :loop-p t :poll-seconds 0.01)
        (let ((text (get-output-stream-string out)))
          (check "run-greeter-session --loop waits for session logout and re-prompts cleanly for second login"
                 (and sess
                      (eq :ok status)
                      (= 2 (mock-wg-logins mb))
                      (string= "sess-2" (os-session-id sess))
                      (search "Session sess-1 active" text)
                      (search "Session sess-2 active" text))))))
    (let ((parsed (parse-ctl-args '("greeter" "--seat" "seat0" "--vt" "1" "--loop"))))
      (check "parse-ctl-args parses greeter --loop and sets :wait-p and :loop-p"
             (and (eq :greeter (getf parsed :command))
                  (getf parsed :wait-p)
                  (getf parsed :loop-p))))))

(defun test-multi-session-profiles (tmpdir)
  (let* ((base (format nil "~A/multi-sess" tmpdir))
         (cfg-path (format nil "~A/session.sexp" base))
         (bad-dup-path (format nil "~A/bad-dup.sexp" base))
         (bad-def-path (format nil "~A/bad-def.sexp" base))
         (bad-nodef-path (format nil "~A/bad-nodef.sexp" base))
         (bad-key-path (format nil "~A/bad-key.sexp" base))
         (implicit-def-path (format nil "~A/implicit-def.sexp" base))
         (cmdline-path (format nil "~A/cmdline" base))
         (gen-root (format nil "~A/generations" base))
         (passwd-path (format nil "~A/passwd" base))
         (group-path (format nil "~A/group" base))
         (rt-root (format nil "~A/run-user" base))
         (home-dir (format nil "~A/home/alice" base))
         (custom-wd (format nil "~A/custom-wd" base))
         (auth-helper (format nil "~A/fake-auth.sh" base))
         (sock-path (format nil "~A/hostd-multi.sock" base))
         (spawned-calls nil))
    (ensure-directories-exist (format nil "~A/" home-dir))
    (ensure-directories-exist (format nil "~A/" custom-wd))
    (write-file-text passwd-path
                     (format nil "alice:x:~D:~D:Alice:~A:/bin/sh~%"
                             (sb-posix:geteuid) (sb-posix:getegid) home-dir))
    (write-file-text group-path (format nil "wheel:x:998:alice~%"))
    (write-mock-auth-helper auth-helper)
    (stage-os-generation :desktop "gen-010"
                         '("/opt/generix/generix-desktop")
                         :root gen-root
                         :description "Test multi-session desktop generation")

    ;; 1. Valid multi-session config & implicit default-session
    (write-file-text cfg-path
                     (format nil "(:version 1
 :mode :greeter
 :seat \"seat0\"
 :vt 1
 :autologin-user \"alice\"
 :manage-compositor t
 :generation-slot :desktop
 :generations-root ~S
 :runtime-dir-root ~S
 :compositor (\"/usr/bin/fallback-generix\")
 :compositor-env (\"LIBSEAT_BACKEND=seatd\" \"WLR_RENDERER=gles2\")
 :working-dir ~S
 :default-session :generix
 :sessions ((:id :generix
             :label \"Generix Desktop\"
             :args ())
            (:id :minimal
             :label \"Generix Minimal (cadrlet)\"
             :args (\"--minimal\")
             :env (\"WLR_RENDERER=pixman\"))
            (:id :rescue
             :label \"Rescue Shell\"
             :command (\"/usr/bin/foot\" \"-F\")
             :args (\"/usr/local/bin/glish\" \"-l\")
             :working-dir ~S
             :env (\"RESCUE_MODE=1\"))))" gen-root rt-root base custom-wd))
    (let ((cfg (load-session-config :path cfg-path)))
      (check "load-session-config parses :default-session and :sessions profiles"
             (and (eq :generix (getf cfg :default-session))
                  (= 3 (length (getf cfg :sessions)))
                  (equal '("--minimal") (getf (second (getf cfg :sessions)) :args))
                  (equal '("WLR_RENDERER=pixman") (getf (second (getf cfg :sessions)) :env)))))

    (write-file-text implicit-def-path
                     "(:version 1 :mode :greeter :sessions ((:id :minimal :args (\"--minimal\"))))")
    (let ((cfg (load-session-config :path implicit-def-path)))
      (check "load-session-config defaults :default-session to first entry and synthesizes :label"
             (and (eq :minimal (getf cfg :default-session))
                  (string= "Minimal" (getf (first (getf cfg :sessions)) :label)))))

    ;; 2. Validation rejections
    (write-file-text bad-dup-path
                     "(:version 1 :mode :greeter :sessions ((:id :a) (:id :a)))")
    (check "load-session-config rejects duplicate session profile :id"
           (not (null (signals error (load-session-config :path bad-dup-path)))))

    (write-file-text bad-def-path
                     "(:version 1 :mode :greeter :default-session :missing :sessions ((:id :generix)))")
    (check "load-session-config rejects :default-session not in :sessions"
           (not (null (signals error (load-session-config :path bad-def-path)))))

    (write-file-text bad-nodef-path
                     "(:version 1 :mode :greeter :default-session :generix)")
    (check "load-session-config rejects :default-session without :sessions"
           (not (null (signals error (load-session-config :path bad-nodef-path)))))

    (write-file-text bad-key-path
                     "(:version 1 :mode :greeter :sessions ((:id :a :bogus 1)))")
    (check "load-session-config rejects unknown key inside :sessions entry"
           (not (null (signals error (load-session-config :path bad-key-path)))))

    ;; 3. Kernel cmdline lilac.session=minimal override + autologin uses generation + --minimal + pixman override
    (write-file-text cmdline-path
                     (format nil "quiet lilac.session_mode=autologin lilac.session=minimal~%"))
    (let ((prov (make-linux-session-provider
                 :config-path cfg-path
                 :cmdline-path cmdline-path
                 :generations-root gen-root
                 :passwd-path passwd-path
                 :group-path group-path
                 :runtime-dir-root rt-root
                 :auth-helper auth-helper
                 :chown-p nil
                 :spawn-fn (lambda (cmd &key user uid gid chdir env)
                             (declare (ignore uid gid))
                             (push (list :cmd cmd :user user :chdir chdir :env env) spawned-calls)
                             4300))))
      (provider-start prov)
      (let* ((pinfo (provider-list-session-profiles prov))
             (sessions (provider-list-sessions prov))
             (comp-call (find "/opt/generix/generix-desktop" spawned-calls
                              :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "cmdline lilac.session=minimal overrides default profile, appends --minimal to generation cmd, and overrides WLR_RENDERER"
               (and (eq :minimal (getf pinfo :default))
                    (= 1 (length sessions))
                    (eq :minimal (getf (os-session-metadata (first sessions)) :session-profile))
                    (equal "gen-010" (getf (os-session-metadata (first sessions)) :desktop-generation))
                    comp-call
                    (equal '("/opt/generix/generix-desktop" "--minimal") (getf comp-call :cmd))
                    (member "WLR_RENDERER=pixman" (getf comp-call :env) :test #'string=)
                    (not (member "WLR_RENDERER=gles2" (getf comp-call :env) :test #'string=))
                    (member "LILAC_SESSION_PROFILE=minimal" (getf comp-call :env) :test #'string=)
                    (member "LILAC_DESKTOP_GENERATION=gen-010" (getf comp-call :env) :test #'string=))))

      ;; Standalone :command profile (:rescue) uses its explicit command, args, working-dir, and env
      (setf spawned-calls nil)
      (let* ((s-rescue (provider-login-session prov "alice" "alice-secret" :profile :rescue))
             (rescue-call (find "/usr/bin/foot" spawned-calls
                                :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "explicit :command session profile launches its custom command, args, working-dir, and env"
               (and (eq :rescue (getf (os-session-metadata s-rescue) :session-profile))
                    (null (getf (os-session-metadata s-rescue) :desktop-generation))
                    rescue-call
                    (equal '("/usr/bin/foot" "-F" "/usr/local/bin/glish" "-l") (getf rescue-call :cmd))
                    (string= custom-wd (getf rescue-call :chdir))
                    (member "RESCUE_MODE=1" (getf rescue-call :env) :test #'string=)
                    (member "LILAC_SESSION_PROFILE=rescue" (getf rescue-call :env) :test #'string=))))

      ;; Unknown profile & conflicting :command + :profile are rejected
      (let ((e-unk (signals session-provider-error
                     (provider-login-session prov "alice" "alice-secret" :profile :nonexistent)))
            (e-both (signals session-provider-error
                      (provider-login-session prov "alice" "alice-secret"
                                              :profile :minimal
                                              :command '("/bin/true")))))
        (check "unknown :profile and conflicting :command + :profile are rejected with :invalid-args"
               (and e-unk (eq :invalid-args (session-error-type e-unk))
                    e-both (eq :invalid-args (session-error-type e-both)))))
      (provider-stop prov))

    ;; 4. End-to-end RPC + lilac-ctl session profiles / login --session over hostd socket
    (setf spawned-calls nil)
    (let* ((prov (make-linux-session-provider
                  :config-path cfg-path
                  :cmdline-path (format nil "~A/no-cmdline" base)
                  :generations-root gen-root
                  :passwd-path passwd-path
                  :group-path group-path
                  :runtime-dir-root rt-root
                  :auth-helper auth-helper
                  :chown-p nil
                  :spawn-fn (lambda (cmd &key user uid gid chdir env)
                              (declare (ignore uid gid))
                              (push (list :cmd cmd :user user :chdir chdir :env env) spawned-calls)
                              4400)))
           (srv (make-hostd-server :socket-path sock-path
                                   :providers (list prov)
                                   :policy-path (format nil "~A/no-policy.sexp" base)
                                   :owner-is-admin-p nil
                                   :passwd-path passwd-path
                                   :group-path group-path
                                   :auth-helper auth-helper))
           (thr nil))
      (unwind-protect
           (progn
             (start-hostd-server srv)
             (setf thr (start-daemon-thread "sess-multi-hostd"
                                            (lambda () (run-hostd srv :tick-seconds 0.01))))
             (wait-for-file sock-path)
             (let* ((hb (make-hostd-backend :socket-path sock-path))
                    (sb (make-lilac-system-backend :host-backend hb))
                    (pinfo (list-os-session-profiles sb)))
               (check "hostd-backend and lilac-system-backend serve :session-profiles over RPC"
                      (and (eq :generix (getf pinfo :default))
                           (= 3 (length (getf pinfo :profiles)))
                           (equal '(:generix :minimal :rescue)
                                  (mapcar (lambda (p) (getf p :id)) (getf pinfo :profiles)))))

               ;; CLI parse checks
               (let ((p-prof (parse-ctl-args '("session" "profiles" "--sexp")))
                     (p-login (parse-ctl-args '("session" "login" "alice" "--session" "minimal" "--password-stdin")))
                     (p-greet (parse-ctl-args '("greeter" "--session" "minimal" "--once")))
                     (p-conflict (parse-ctl-args '("session" "login" "alice" "--session" "minimal" "--" "/bin/true"))))
                 (check "parse-ctl-args handles session profiles, --session login/greeter, and rejects --session + -- cmd"
                        (and (eq :session (getf p-prof :command))
                             (eq :profiles (getf p-prof :subcommand))
                             (getf p-prof :sexp)
                             (eq :minimal (getf p-login :profile))
                             (eq :minimal (getf p-greet :profile))
                             (getf p-conflict :error))))

               ;; lilac-ctl session profiles human output
               (let ((out (make-string-output-stream)))
                 (multiple-value-bind (res code)
                     (execute-ctl-command sb (parse-ctl-args '("session" "profiles")) :stream out)
                   (declare (ignore res))
                   (let ((txt (get-output-stream-string out)))
                     (check "lilac-ctl session profiles prints configured profile table"
                            (and (= code 0)
                                 (search "Generix Desktop" txt)
                                 (search "Generix Minimal (cadrlet)" txt)
                                 (search "--minimal" txt))))))

               ;; lilac-ctl session login --session minimal
               (let ((*standard-input* (make-string-input-stream (format nil "alice-secret~%")))
                     (out (make-string-output-stream)))
                 (multiple-value-bind (res code)
                     (execute-ctl-command sb
                                          (parse-ctl-args '("session" "login" "alice" "--session" "minimal" "--password-stdin"))
                                          :stream out)
                   (let ((txt (get-output-stream-string out))
                         (comp-call (find "/opt/generix/generix-desktop" spawned-calls
                                          :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
                     (check "lilac-ctl session login --session minimal launches minimal profile via RPC"
                            (and (= code 0)
                                 (eq :minimal (getf (getf res :metadata) :session-profile))
                                 (search "Profile:         minimal" txt)
                                 comp-call
                                 (equal '("/opt/generix/generix-desktop" "--minimal") (getf comp-call :cmd)))))))

               ;; Greeter interactive session cycling (/s) and direct selection (/session <id>)
               (let* ((mb (make-instance 'mock-wait-greeter-backend :profiles pinfo))
                      (in (make-string-input-stream
                           (format nil "/s~%/session bogus~%/session rescue~%/s~%/s~%lilac~%ok~%")))
                      (out (make-string-output-stream)))
                 (multiple-value-bind (sess status)
                     (run-greeter-session mb :input in :output out :seat "seat0" :vt 1 :once-p t)
                   (let ((txt (get-output-stream-string out)))
                     ;; Started :generix -> /s => :minimal -> /session bogus (error) -> /session rescue => :rescue
                     ;; -> /s => :generix -> /s => :minimal -> login!
                     (check "run-greeter-session displays active profile, cycles via /s, selects via /session <id>, and logs into chosen profile"
                            (and sess
                                 (eq :ok status)
                                 (eq :minimal (mock-wg-last-profile mb))
                                 (eq :minimal (getf (os-session-metadata sess) :session-profile))
                                 (search "Session: Generix Desktop [generix]" txt)
                                 (search "Unknown session \"bogus\"" txt)
                                 (search "Session: Rescue Shell [rescue]" txt)
                                 (search "Session: Generix Minimal (cadrlet) [minimal]" txt))))))))
        (setf (hostd-server-running-p srv) nil)
        (when thr (ignore-errors (sb-thread:join-thread thr)))
        (ignore-errors (stop-hostd-server srv))))))

;;; ---------------------------------------------------------------------------
;;; Runner
;;; ---------------------------------------------------------------------------

(defun test-legacy-minimal-fallback (tmpdir)
  (let* ((base (format nil "~A/legacy-min" tmpdir))
         (cfg-path (format nil "~A/session.sexp" base))
         (passwd-path (format nil "~A/passwd" base))
         (group-path (format nil "~A/group" base))
         (gens-root (format nil "~A/generations" base))
         (spawned-calls nil))
    (ensure-directories-exist (format nil "~A/" base))
    (write-file-text passwd-path (format nil "lilac:x:~D:~D:Lilac:~A/home:/bin/sh~%"
                                         (sb-posix:geteuid) (sb-posix:getegid) base))
    (write-file-text group-path (format nil "seat:x:~D:lilac~%" (sb-posix:getegid)))
    (stage-os-generation :desktop "gen-020"
                         '("/opt/generix/generix-desktop")
                         :root gens-root)
    (write-file-text cfg-path
                     (format nil "(:version 1 :mode :greeter :seat \"seat0\" :vt 1~% ~
                                  :manage-compositor t :generation-slot :desktop~% ~
                                  :generations-root ~S~% ~
                                  :runtime-dir-root ~S~% ~
                                  :user-supervisor (\"/bin/true\")~% ~
                                  :compositor (\"/opt/generix/generix-desktop\")~% ~
                                  :compositor-env (\"XDG_CURRENT_DESKTOP=generix\" \"XDG_SESSION_TYPE=wayland\"))~%"
                             gens-root (format nil "~A/run" base)))
    (let ((prov (make-linux-session-provider
                 :config-path cfg-path :passwd-path passwd-path :group-path group-path
                 :runtime-dir-root (format nil "~A/run" base)
                 :generations-root gens-root
                 :cmdline-path (format nil "~A/no-cmdline" base)
                 :chown-p nil
                 :spawn-fn (lambda (cmd &key user uid gid chdir env)
                             (declare (ignore uid gid))
                             (push (list :cmd cmd :user user :chdir chdir :env env) spawned-calls)
                             4400))))
      (provider-start prov)
      (let ((pinfo (provider-list-session-profiles prov)))
        (check "legacy managed desktop session.sexp automatically synthesizes :generix, :minimal, :kms-bridge, :kms, and :kms-minimal profiles"
               (and (eq :generix (getf pinfo :default))
                    (equal '(:generix :minimal :kms-bridge :kms :kms-minimal)
                           (mapcar (lambda (p) (getf p :id)) (getf pinfo :profiles)))
                    (equal '("--minimal") (getf (second (getf pinfo :profiles)) :args))
                    (equal '("--backend" "kms" "--with-wl-bridge")
                           (getf (third (getf pinfo :profiles)) :args))
                    (equal '("--backend" "kms" "--minimal")
                           (getf (fifth (getf pinfo :profiles)) :args)))))
      (let* ((sess (provider-login-session prov "lilac" nil :profile :minimal :skip-auth t))
             (comp-call (find "/opt/generix/generix-desktop" spawned-calls
                              :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "legacy session.sexp login with :profile :minimal appends --minimal and sets LILAC_SESSION_PROFILE"
               (and (typep sess 'os-session)
                    (equal '("/opt/generix/generix-desktop" "--minimal") (getf comp-call :cmd))
                    (member "LILAC_SESSION_PROFILE=minimal" (getf comp-call :env) :test #'string=))))
      (setf spawned-calls nil)
      (let* ((sess-kms (provider-login-session prov "lilac" nil :profile :kms-bridge :skip-auth t))
             (comp-call (find "/opt/generix/generix-desktop" spawned-calls
                              :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "legacy session.sexp login with :profile :kms-bridge appends --backend kms --with-wl-bridge and sets env"
               (and (typep sess-kms 'os-session)
                    (equal '("/opt/generix/generix-desktop" "--backend" "kms" "--with-wl-bridge")
                           (getf comp-call :cmd))
                    (member "GENERIX_HAL_BACKEND=kms" (getf comp-call :env) :test #'string=)
                    (member "GENERIX_WL_BRIDGE=1" (getf comp-call :env) :test #'string=)
                    (member "LILAC_SESSION_PROFILE=kms-bridge" (getf comp-call :env) :test #'string=))))
      (setf spawned-calls nil)
      (let* ((sess-kms-min (provider-login-session prov "lilac" nil :profile :kms-minimal :skip-auth t))
             (comp-call (find "/opt/generix/generix-desktop" spawned-calls
                              :key (lambda (c) (first (getf c :cmd))) :test #'string=)))
        (check "legacy session.sexp login with :profile :kms-minimal appends --backend kms --minimal and overrides XDG_SESSION_TYPE=wayland"
               (and (typep sess-kms-min 'os-session)
                    (equal '("/opt/generix/generix-desktop" "--backend" "kms" "--minimal")
                           (getf comp-call :cmd))
                    (member "GENERIX_HAL_BACKEND=kms" (getf comp-call :env) :test #'string=)
                    (member "LILAC_SESSION_PROFILE=minimal" (getf comp-call :env) :test #'string=)
                    (member "XDG_SESSION_TYPE=unspecified" (getf comp-call :env) :test #'string=)
                    (not (member "XDG_SESSION_TYPE=wayland" (getf comp-call :env) :test #'string=))))))))

(defun main ()
  (format t "~&Running session manager test suite...~%")
  (let ((tmpdir (make-temp-dir "lilac-session-test")))
    (unwind-protect
         (progn
           (test-session-config-and-passwd tmpdir)
           (test-provider-autologin-and-reaping tmpdir)
           (test-end-to-end-session-stack tmpdir)
           (test-vt1-greeter-loop-and-generations tmpdir)
           (test-multi-session-profiles tmpdir)
           (test-legacy-minimal-fallback tmpdir))
      (rm-rf tmpdir)))
  (format t "~&Session manager results: ~D passed, ~D failed.~%" *pass* *fail*)
  (sb-ext:exit :code (if (zerop *fail*) 0 1)))

(main)
