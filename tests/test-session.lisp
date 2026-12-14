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
  ;; Load real desktop image session.sexp
  (let* ((dsk-cfg-path (namestring (merge-pathnames "image/desktop/mkosi.extra/etc/lilac/session.sexp"
                                                    (truename "."))))
         (cfg (load-session-config :path dsk-cfg-path)))
    (check "staged desktop image session.sexp loads cleanly as :greeter with :manage-compositor t and :generation-slot :desktop"
           (and (eql 1 (getf cfg :version))
                (eq :greeter (getf cfg :mode))
                (string= "lilac" (getf cfg :autologin-user))
                (string= "seat0" (getf cfg :seat))
                (eql 1 (getf cfg :vt))
                (eq t (getf cfg :manage-compositor))
                (eq :desktop (getf cfg :generation-slot))
                (member "LIBSEAT_BACKEND=seatd" (getf cfg :compositor-env) :test #'string=)
                (string= "/run/user" (getf cfg :runtime-dir-root)))))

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
   (logins   :initform 0   :accessor mock-wg-logins))
  (:default-initargs :name :mock-wait-greeter))

(defmethod list-os-sessions ((b mock-wait-greeter-backend))
  (copy-list (mock-wg-sessions b)))

(defmethod get-os-session ((b mock-wait-greeter-backend) id)
  (incf (mock-wg-polls b))
  (let ((s (find id (mock-wg-sessions b) :key #'os-session-id :test #'string=)))
    ;; Simulate compositor exiting on the second poll so wait-loop returns cleanly!
    (when (and s (>= (mock-wg-polls b) 2))
      (setf (mock-wg-sessions b) (remove s (mock-wg-sessions b))
            (mock-wg-polls b) 0)
      (return-from get-os-session nil))
    s))

(defmethod login-os-session ((b mock-wait-greeter-backend) username password &key seat vt command)
  (declare (ignore command))
  (unless (and (string= username "lilac") (string= password "ok"))
    (error 'os-remote-error :backend b :operation :session-login
                            :type :auth-failed :message "Invalid credentials"))
  (incf (mock-wg-logins b))
  (let ((s (make-instance 'os-session
                          :id (format nil "sess-~D" (mock-wg-logins b))
                          :user username :uid 1000 :gid 1000
                          :seat (or seat "seat0") :vt vt
                          :state :active :runtime-dir "/run/user/1000"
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

;;; ---------------------------------------------------------------------------
;;; Runner
;;; ---------------------------------------------------------------------------

(defun main ()
  (format t "~&Running session manager test suite...~%")
  (let ((tmpdir (make-temp-dir "lilac-session-test")))
    (unwind-protect
         (progn
           (test-session-config-and-passwd tmpdir)
           (test-provider-autologin-and-reaping tmpdir)
           (test-end-to-end-session-stack tmpdir)
           (test-vt1-greeter-loop-and-generations tmpdir))
      (rm-rf tmpdir)))
  (format t "~&Session manager results: ~D passed, ~D failed.~%" *pass* *fail*)
  (sb-ext:exit :code (if (zerop *fail*) 0 1)))

(main)
