(in-package #:cl-user)

(defpackage #:cl-lblm-auth-policy-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-auth-policy-tests)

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

(defun make-temp-dir (prefix)
  (let ((dir (format nil "/tmp/~A-~D-~D"
                     prefix (sb-posix:getpid) (get-internal-real-time))))
    (sb-posix:mkdir dir #o700)
    dir))

(defun rm-rf (path)
  (ignore-errors
    (sb-ext:run-program "/bin/rm" (list "-rf" path) :wait t :output nil :error nil)))

(defun run-auth-binary (binary args input-octets)
  (let ((proc (sb-ext:run-program binary args
                                  :input :stream
                                  :output nil
                                  :error nil
                                  :search nil
                                  :wait nil)))
    (unwind-protect
         (progn
           (let ((in (sb-ext:process-input proc)))
             (when in
               (unwind-protect
                    (when (and input-octets (> (length input-octets) 0))
                      (sb-sys:with-pinned-objects (input-octets)
                        (sb-posix:write (sb-sys:fd-stream-fd in)
                                        (sb-sys:vector-sap input-octets)
                                        (length input-octets))))
                 (ignore-errors (close in)))))
           (sb-ext:process-wait proc)
           (sb-ext:process-exit-code proc))
      (ignore-errors (sb-ext:process-close proc)))))

(defun make-nul-payload (&rest strings)
  (let* ((chunks (mapcar (lambda (s) (sb-ext:string-to-octets s :external-format :utf-8)) strings))
         (total (reduce #'+ chunks :key (lambda (c) (1+ (length c))) :initial-value 0))
         (buf (make-array total :element-type '(unsigned-byte 8) :initial-element 0))
         (pos 0))
    (dolist (c chunks)
      (replace buf c :start1 pos)
      (incf pos (1+ (length c))))
    buf))

;;; ---------------------------------------------------------------------------
;;; 1. C11 PAM Helper Binary (build/lilac-auth)
;;; ---------------------------------------------------------------------------

(defun test-lilac-auth-binary ()
  (let ((bin (namestring (merge-pathnames "build/lilac-auth" (truename ".")))))
    (check "build/lilac-auth binary exists and is NOT setuid"
           (and (probe-file bin)
                (zerop (logand (sb-posix:stat-mode (sb-posix:stat bin)) #o4000))))
    (check "lilac-auth exits 2 on empty stdin"
           (eql 2 (run-auth-binary bin nil (make-array 0 :element-type '(unsigned-byte 8)))))
    (check "lilac-auth exits 2 when missing second NUL"
           (eql 2 (run-auth-binary bin nil (sb-ext:string-to-octets "alice" :external-format :utf-8))))
    (check "lilac-auth exits 2 on invalid username chars"
           (eql 2 (run-auth-binary bin nil (make-nul-payload "bad:user" "pw"))))
    (check "lilac-auth exits 2 on trailing bytes after second NUL"
           (let* ((base (make-nul-payload "alice" "pw"))
                  (extra (concatenate '(vector (unsigned-byte 8)) base #(65))))
             (eql 2 (run-auth-binary bin nil extra))))
    (check "lilac-auth exits 2 on invalid --service name"
           (eql 2 (run-auth-binary bin '("--service" "../evil") (make-nul-payload "alice" "pw"))))
    (check "lilac-auth exits 2 on unknown CLI flag"
           (eql 2 (run-auth-binary bin '("--password" "nope") (make-nul-payload "alice" "pw"))))
    (check "lilac-auth exits 1 for nonexistent user"
           (eql 1 (run-auth-binary bin '("--service" "login")
                                   (make-nul-payload "nonexistent_lilac_user_999" "wrongpw"))))))

;;; ---------------------------------------------------------------------------
;;; 2. SO_PEERCRED on Real Unix Domain Socket
;;; ---------------------------------------------------------------------------

(defun test-socket-peer-credentials (tmpdir)
  (let ((sock-path (format nil "~A/peercred.sock" tmpdir))
        (srv nil)
        (cli nil)
        (acc nil))
    (unwind-protect
         (progn
           (setf srv (make-instance 'sb-bsd-sockets:local-socket :type :stream))
           (sb-bsd-sockets:socket-bind srv sock-path)
           (sb-bsd-sockets:socket-listen srv 4)
           (setf cli (make-instance 'sb-bsd-sockets:local-socket :type :stream))
           (sb-bsd-sockets:socket-connect cli sock-path)
           (setf acc (sb-bsd-sockets:socket-accept srv))
           (multiple-value-bind (pid uid gid) (socket-peer-credentials acc)
             (check "socket-peer-credentials returns current process pid, uid, and gid"
                    (and (eql pid (sb-posix:getpid))
                         (eql uid (sb-posix:getuid))
                         (eql gid (sb-posix:getgid))))))
      (when acc (ignore-errors (sb-bsd-sockets:socket-close acc)))
      (when cli (ignore-errors (sb-bsd-sockets:socket-close cli)))
      (when srv (ignore-errors (sb-bsd-sockets:socket-close srv)))
      (when (probe-file sock-path) (ignore-errors (delete-file sock-path))))))

;;; ---------------------------------------------------------------------------
;;; 3. Pure-Lisp /etc/passwd & /etc/group Resolver
;;; ---------------------------------------------------------------------------

(defun test-resolve-uid-info (tmpdir)
  (let ((passwd (format nil "~A/passwd" tmpdir))
        (group  (format nil "~A/group" tmpdir)))
    (write-file-text
     passwd
     (format nil "# comment~%~
                  root:x:0:0:root:/root:/bin/sh~%~
                  lilac:x:1000:1000:Lilac Operator:/home/lilac:/bin/sh~%~
                  seatonly:x:1001:1001:Seat User:/home/seatonly:/bin/sh~%~
                  nobody:x:65534:65534:Nobody:/:/sbin/nologin~%"))
    (write-file-text
     group
     (format nil "root:x:0:root~%~
                  wheel:x:10:lilac~%~
                  seat:x:20:lilac,seatonly~%~
                  lilac:x:1000:~%~
                  seatonly:x:1001:~%~
                  nogroup:x:65534:~%"))
    (multiple-value-bind (u g groups) (resolve-uid-info 1000 :passwd-path passwd :group-path group)
      (check "resolve-uid-info resolves primary and supplementary groups for wheel+seat user"
             (and (string= u "lilac")
                  (eql g 1000)
                  (member "lilac" groups :test #'string=)
                  (member "wheel" groups :test #'string=)
                  (member "seat" groups :test #'string=))))
    (multiple-value-bind (u g groups) (resolve-uid-info 65534 :passwd-path passwd :group-path group)
      (check "resolve-uid-info resolves nobody without wheel/seat"
             (and (string= u "nobody")
                  (eql g 65534)
                  (equal groups '("nogroup")))))
    (multiple-value-bind (u g groups) (resolve-uid-info 42424 :passwd-path passwd :group-path group)
      (check "resolve-uid-info returns NILs for unknown UID"
             (and (null u) (null g) (null groups))))))

;;; ---------------------------------------------------------------------------
;;; 4. Pure-Data Policy Loader & Rule Evaluation
;;; ---------------------------------------------------------------------------

(defun test-policy-loader-and-eval (tmpdir)
  (let ((min-pol (namestring (merge-pathnames "image/minimal/mkosi.extra/etc/lilac/policy.sexp" (truename "."))))
        (dsk-pol (namestring (merge-pathnames "image/desktop/mkosi.extra/etc/lilac/policy.sexp" (truename ".")))))
    (let ((rules-min (load-hostd-policy :path min-pol))
          (rules-dsk (load-hostd-policy :path dsk-pol)))
      (check "load-hostd-policy loads both staged image policy.sexp files cleanly"
             (and (= (length rules-min) 6)
                  (equal rules-min rules-dsk)))
      ;; Evaluate rules across root, seat, wheel, nobody
      (let ((root-peer   '(:uid 0 :gid 0 :user "root" :groups ("root")))
            (seat-peer   '(:uid 1001 :gid 1001 :user "seatonly" :groups ("seatonly" "seat")))
            (wheel-peer  '(:uid 1000 :gid 1000 :user "lilac" :groups ("lilac" "wheel" "seat")))
            (nobody-peer '(:uid 65534 :gid 65534 :user "nobody" :groups ("nogroup"))))
        (check "root is allowed all ops including exec-privileged and shutdown"
               (and (eq :allow (evaluate-policy rules-min root-peer :exec-privileged))
                    (eq :allow (evaluate-policy rules-min root-peer :net-set-dns))
                    (eq :allow (evaluate-policy rules-min root-peer :shutdown))))
        (check "seat user is allowed audio/backlight/power-profile but denied network/exec-privileged"
               (and (eq :allow (evaluate-policy rules-min seat-peer :power-set-backlight))
                    (eq :allow (evaluate-policy rules-min seat-peer :power-set-profile))
                    (eq :allow (evaluate-policy rules-min seat-peer :audio-set-volume))
                    (eq :allow (evaluate-policy rules-min seat-peer :audio-set-mute))
                    (eq :allow (evaluate-policy rules-min seat-peer :audio-set-default))
                    (eq :deny  (evaluate-policy rules-min seat-peer :net-set-dns))
                    (eq :deny  (evaluate-policy rules-min seat-peer :exec-privileged))))
        (multiple-value-bind (act rule) (evaluate-policy rules-min wheel-peer :exec-privileged)
          (check "wheel user gets :auth-required with 300s TTL for privileged ops"
                 (and (eq :auth-required act)
                      (eql 300 (getf rule :ticket-ttl))
                      (eq :auth-required (evaluate-policy rules-min wheel-peer :net-set-dns))
                      (eq :auth-required (evaluate-policy rules-min wheel-peer :os-create))
                      (eq :auth-required (evaluate-policy rules-min wheel-peer :power-suspend))
                      (eq :allow (evaluate-policy rules-min wheel-peer :ping))
                      (eq :allow (evaluate-policy rules-min wheel-peer :power-set-backlight))
                      (eq :allow (evaluate-policy rules-min wheel-peer :power-set-profile))
                      (eq :deny  (evaluate-policy rules-min wheel-peer :shutdown)))))
        (check "nobody gets read-only ops allowed and all mutating ops denied"
               (and (eq :allow (evaluate-policy rules-min nobody-peer :ping))
                    (eq :allow (evaluate-policy rules-min nobody-peer :net-status))
                    (eq :allow (evaluate-policy rules-min nobody-peer :power-status))
                    (eq :allow (evaluate-policy rules-min nobody-peer :audio-status))
                    (eq :allow (evaluate-policy rules-min nobody-peer :auth-status))
                    (eq :deny  (evaluate-policy rules-min nobody-peer :power-set-backlight))
                    (eq :deny  (evaluate-policy rules-min nobody-peer :power-set-profile))
                    (eq :deny  (evaluate-policy rules-min nobody-peer :net-set-dns))
                    (eq :deny  (evaluate-policy rules-min nobody-peer :exec-privileged)))))))

  ;; Reject unsafe reader macros & malformed policies
  (let ((bad-eval   (format nil "~A/bad-eval.sexp" tmpdir))
        (bad-quote  (format nil "~A/bad-quote.sexp" tmpdir))
        (bad-bquote (format nil "~A/bad-bquote.sexp" tmpdir))
        (bad-action (format nil "~A/bad-action.sexp" tmpdir)))
    (write-file-text bad-eval   "((:match :any :ops #.(list :ping) :action :allow))")
    (write-file-text bad-quote  "((:match :any :ops '(:ping) :action :allow))")
    (write-file-text bad-bquote "((:match :any :ops `(:ping) :action :allow))")
    (write-file-text bad-action "((:match :any :ops :all :action :sudo))")
    (check "load-hostd-policy rejects #. reader-eval"
           (not (null (signals error (load-hostd-policy :path bad-eval)))))
    (check "load-hostd-policy rejects quote reader macro"
           (not (null (signals error (load-hostd-policy :path bad-quote)))))
    (check "load-hostd-policy rejects backquote reader macro"
           (not (null (signals error (load-hostd-policy :path bad-bquote)))))
    (check "load-hostd-policy rejects unknown action keyword"
           (not (null (signals error (load-hostd-policy :path bad-action)))))))

;;; ---------------------------------------------------------------------------
;;; 5. Monotonic Auth Ticket Store
;;; ---------------------------------------------------------------------------

(defun test-monotonic-tickets ()
  (let* ((now 1000.0d0)
         (store (make-auth-ticket-store :clock (lambda () now))))
    (check "monotonic-seconds returns positive double-float"
           (and (typep (monotonic-seconds) 'double-float)
                (> (monotonic-seconds) 0.0d0)))
    (check "fresh store has no active ticket"
           (and (not (auth-ticket-valid-p store 1000))
                (= 0 (auth-ticket-remaining store 1000))))
    (grant-auth-ticket store 1000 :ttl 300 :user "lilac")
    (check "granted ticket is active with 300s remaining"
           (and (auth-ticket-valid-p store 1000)
                (= 300 (auth-ticket-remaining store 1000))))
    (incf now 200.0d0)
    (check "remaining seconds tracks monotonic elapsed time"
           (and (auth-ticket-valid-p store 1000)
                (= 100 (auth-ticket-remaining store 1000))))
    (incf now 100.5d0)
    (check "expired ticket becomes invalid and remaining returns 0"
           (and (not (auth-ticket-valid-p store 1000))
                (= 0 (auth-ticket-remaining store 1000))))
    ;; Prune and revoke
    (grant-auth-ticket store 1000 :ttl 10 :user "lilac")
    (grant-auth-ticket store 1001 :ttl 100 :user "bob")
    (incf now 20.0d0)
    (check "prune-expired-tickets removes only expired entries"
           (and (= 1 (prune-expired-tickets store))
                (not (auth-ticket-valid-p store 1000))
                (auth-ticket-valid-p store 1001)))
    (check "revoke-auth-ticket immediately invalidates active ticket"
           (and (revoke-auth-ticket store 1001)
                (not (auth-ticket-valid-p store 1001))
                (not (revoke-auth-ticket store 1001))))))

;;; ---------------------------------------------------------------------------
;;; 6. End-to-End hostd + hostd-backend + lilac-system-backend + lilac-ctl + logd
;;; ---------------------------------------------------------------------------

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
if user == 'lilac' and pw == 'correct-horse':
    sys.exit(0)
sys.exit(1)
")
  (sb-posix:chmod path #o755))

(defun start-daemon-thread (name fn)
  (sb-thread:make-thread fn :name name))

(defun wait-for-file (path &optional (timeout-s 3.0))
  (let ((deadline (+ (monotonic-seconds) timeout-s)))
    (loop until (or (probe-file path) (>= (monotonic-seconds) deadline))
          do (sleep 0.01))
    (not (null (probe-file path)))))

(defun test-end-to-end-hostd-policy-and-ctl (tmpdir)
  (let* ((euid (sb-posix:geteuid))
         (egid (sb-posix:getegid))
         (mock-auth (format nil "~A/mock-lilac-auth" tmpdir))
         (logd-dir  (format nil "~A/logd-store" tmpdir))
         (logd-sock (format nil "~A/logd.sock" tmpdir))
         (nobody-passwd (format nil "~A/passwd-nobody" tmpdir))
         (nobody-group  (format nil "~A/group-nobody" tmpdir))
         (wheel-passwd  (format nil "~A/passwd-wheel" tmpdir))
         (wheel-group   (format nil "~A/group-wheel" tmpdir))
         (nobody-sock   (format nil "~A/hostd-nobody.sock" tmpdir))
         (wheel-sock    (format nil "~A/hostd-wheel.sock" tmpdir))
         (resolv-path   (format nil "~A/resolv.conf" tmpdir))
         (logd-srv nil)
         (logd-thr nil))
    (write-mock-auth-helper mock-auth)
    (write-file-text resolv-path "nameserver 1.1.1.1\n")
    (write-file-text nobody-passwd (format nil "nobody:x:~D:~D:Nobody:/:/sbin/nologin~%" euid egid))
    (write-file-text nobody-group  (format nil "nogroup:x:~D:~%" egid))
    (write-file-text wheel-passwd  (format nil "lilac:x:~D:~D:Lilac:/home/lilac:/bin/sh~%" euid egid))
    (write-file-text wheel-group   (format nil "lilac:x:~D:~%wheel:x:10:lilac~%seat:x:20:lilac~%" egid))

    ;; Start real lilac-logd for audit capture
    (unwind-protect
         (progn
           (setf logd-srv (make-logd-server :socket-path logd-sock
                                            :store-dir logd-dir
                                            :enable-kmsg nil
                                            :init-socket-path nil))
           (start-logd-server logd-srv)
           (setf logd-thr (start-daemon-thread "test-logd" (lambda () (run-logd logd-srv :tick-seconds 0.01))))
           (wait-for-file logd-sock)

           ;; Scenario A: Non-wheel user ("nobody") with owner-is-admin-p NIL
           (let* ((srv (make-hostd-server :socket-path nobody-sock
                                          :resolv-conf-path resolv-path
                                          :auto-dhcp nil
                                          :auth-helper mock-auth
                                          :passwd-path nobody-passwd
                                          :group-path nobody-group
                                          :spawn-helper nil
                                          :logd-socket-path logd-sock
                                          :owner-is-admin-p nil))
                  (thr nil)
                  (hb (make-hostd-backend :socket-path nobody-sock))
                  (sys (make-lilac-system-backend :init-backend nil
                                                  :logd-backend (make-logd-backend :socket-path logd-sock)
                                                  :host-backend hb
                                                  :fallback-host-backend nil)))
             (unwind-protect
                  (progn
                    (start-hostd-server srv)
                    (setf thr (start-daemon-thread "test-hostd-nobody" (lambda () (run-hostd srv :tick-seconds 0.01))))
                    (wait-for-file nobody-sock)

                    (check "non-wheel user is allowed read-only net-status and power-status"
                           (and (listp (list-os-network-links sys))
                                (typep (get-os-power-status sys) 'os-power-status)))
                    (let ((st (get-os-auth-status sys)))
                      (check "non-wheel user auth-status reflects nobody identity and inactive ticket"
                             (and (eql (getf st :uid) euid)
                                  (string= (getf st :user) "nobody")
                                  (equal (getf st :groups) '("nogroup"))
                                  (not (getf st :ticket-active-p)))))
                    (let ((dns-err (signals os-remote-error (set-os-dns sys '("9.9.9.9"))))
                          (exec-err (signals os-remote-error (exec-os-privileged sys '("/bin/true")))))
                      (check "non-wheel user receives :permission-denied on :net-set-dns and :exec-privileged"
                             (and dns-err (eq :permission-denied (os-error-type dns-err))
                                  exec-err (eq :permission-denied (os-error-type exec-err))))))
               (setf (hostd-server-running-p srv) nil)
               (when thr (ignore-errors (sb-thread:join-thread thr)))
               (ignore-errors (stop-hostd-server srv))))

           ;; Scenario B: Wheel user ("lilac") full auth + exec + revoke + lilac-ctl round-trip
           (let* ((srv (make-hostd-server :socket-path wheel-sock
                                          :resolv-conf-path resolv-path
                                          :auto-dhcp nil
                                          :auth-helper mock-auth
                                          :passwd-path wheel-passwd
                                          :group-path wheel-group
                                          :spawn-helper nil
                                          :logd-socket-path logd-sock
                                          :owner-is-admin-p nil))
                  (thr nil)
                  (hb (make-hostd-backend :socket-path wheel-sock))
                  (sys (make-lilac-system-backend :init-backend nil
                                                  :logd-backend (make-logd-backend :socket-path logd-sock)
                                                  :host-backend hb
                                                  :fallback-host-backend nil)))
             (unwind-protect
                  (progn
                    (start-hostd-server srv)
                    (setf thr (start-daemon-thread "test-hostd-wheel" (lambda () (run-hostd srv :tick-seconds 0.01))))
                    (wait-for-file wheel-sock)

                    (check "hostd-backend advertises :auth and :exec-privileged capabilities"
                           (and (member :auth (backend-capabilities hb))
                                (member :exec-privileged (backend-capabilities hb))))

                    ;; Before auth: :auth-required
                    (let ((e1 (signals os-remote-error (exec-os-privileged sys '("/bin/echo" "hi"))))
                          (e2 (signals os-remote-error (set-os-dns sys '("9.9.9.9")))))
                      (check "wheel user gets :auth-required before login on :exec-privileged and :net-set-dns"
                             (and e1 (eq :auth-required (os-error-type e1))
                                  e2 (eq :auth-required (os-error-type e2)))))

                    ;; Wrong password rejected
                    (let ((bad (signals os-remote-error (authenticate-os-user sys "wrong-pass"))))
                      (check "wrong password signals :auth-failed and does not grant ticket"
                             (and bad (eq :auth-failed (os-error-type bad))
                                  (not (getf (get-os-auth-status sys) :ticket-active-p)))))

                    ;; Right password grants ticket
                    (let ((ok (authenticate-os-user sys "correct-horse" :ttl 120))
                          (st (get-os-auth-status sys)))
                      (check "right password grants active ticket with expected TTL"
                             (and (eq t (getf ok :authenticated))
                                  (string= "lilac" (getf ok :user))
                                  (<= 1 (getf ok :remaining-seconds) 120)
                                  (getf st :ticket-active-p)
                                  (<= 1 (getf st :remaining-seconds) 120))))

                    ;; Privileged execution works with multiline output, stderr, cwd, and env
                    (let ((res (exec-os-privileged
                                sys
                                '("/bin/sh" "-c" "printf 'line1\\nline2\\n'; printf 'warn-err\\n' >&2; pwd; printf '%s\\n' \"$LILAC_TEST_VAR\"")
                                :working-dir "/tmp"
                                :env '("LILAC_TEST_VAR=zero-setuid"))))
                      (check "exec-os-privileged captures exit code, multiline stdout, stderr, cwd, and env"
                             (and (eql 0 (getf res :exit-code))
                                  (search (format nil "line1~%line2~%/tmp~%zero-setuid~%") (getf res :stdout))
                                  (search "warn-err" (getf res :stderr)))))

                    (let ((nz (exec-os-privileged sys '("/bin/sh" "-c" "exit 7"))))
                      (check "exec-os-privileged propagates non-zero exit code"
                             (eql 7 (getf nz :exit-code))))

                    (let ((env-err (signals os-remote-error
                                     (exec-os-privileged sys '("/bin/true")
                                                         :env '("LD_PRELOAD=/tmp/evil.so")))))
                      (check "exec-os-privileged rejects dangerous LD_PRELOAD env override"
                             (and env-err (eq :invalid-args (os-error-type env-err)))))

                    ;; Revoke immediately restores :auth-required
                    (let ((rev (revoke-os-auth sys))
                          (after (signals os-remote-error (exec-os-privileged sys '("/bin/true")))))
                      (check "revoke-os-auth immediately restores :auth-required"
                             (and (getf rev :revoked)
                                  (not (getf (get-os-auth-status sys) :ticket-active-p))
                                  after (eq :auth-required (os-error-type after)))))

                    ;; lilac-ctl CLI parser & execution round-trips
                    (let ((p-st   (parse-ctl-args '("auth")))
                          (p-log  (parse-ctl-args '("auth" "login" "--password-stdin" "--ttl" "60")))
                          (p-rev  (parse-ctl-args '("auth" "revoke" "--sexp")))
                          (p-do1  (parse-ctl-args '("do" "--working-dir" "/tmp" "--env" "FOO=bar" "--" "/bin/echo" "-n" "hi")))
                          (p-do2  (parse-ctl-args '("do" "/bin/ls" "-la" "/tmp")))
                          (p-err  (parse-ctl-args '("do"))))
                      (check "parse-ctl-args parses auth and do commands accurately"
                             (and (eq :auth (getf p-st :command))
                                  (eq :status (getf p-st :subcommand))
                                  (eq :login (getf p-log :subcommand))
                                  (eq t (getf p-log :password-stdin))
                                  (eql 60 (getf p-log :ttl))
                                  (eq :revoke (getf p-rev :subcommand))
                                  (eq t (getf p-rev :sexp))
                                  (eq :do (getf p-do1 :command))
                                  (string= "/tmp" (getf p-do1 :working-dir))
                                  (equal '("FOO=bar") (getf p-do1 :env))
                                  (equal '("/bin/echo" "-n" "hi") (getf p-do1 :exec-command))
                                  (equal '("/bin/ls" "-la" "/tmp") (getf p-do2 :exec-command))
                                  (eq :error (getf p-err :command)))))

                    ;; lilac-ctl auth status (inactive)
                    (let ((out (make-string-output-stream)))
                      (multiple-value-bind (res code)
                          (execute-ctl-command sys (parse-ctl-args '("auth" "status")) :stream out)
                        (let ((text (get-output-stream-string out)))
                          (check "lilac-ctl auth status prints user and inactive ticket"
                                 (and (eql 0 code)
                                      (not (getf res :ticket-active-p))
                                      (search "lilac" text)
                                      (search "inactive" text))))))

                    ;; lilac-ctl auth login --password-stdin
                    (let ((out (make-string-output-stream)))
                      (let ((*standard-input* (make-string-input-stream (format nil "correct-horse~%"))))
                        (multiple-value-bind (res code)
                            (execute-ctl-command sys (parse-ctl-args '("auth" "login" "--password-stdin" "--ttl" "90"))
                                                 :stream out)
                          (let ((text (get-output-stream-string out)))
                            (check "lilac-ctl auth login --password-stdin authenticates cleanly"
                                   (and (eql 0 code)
                                        (eq t (getf res :authenticated))
                                        (search "Authenticated as lilac" text)))))))

                    ;; lilac-ctl do executes and emits stdout + exit code
                    (let ((out (make-string-output-stream)))
                      (multiple-value-bind (res code)
                          (execute-ctl-command sys (parse-ctl-args '("do" "/bin/echo" "hello-from-ctl-do"))
                                               :stream out)
                        (check "lilac-ctl do writes stdout and returns 0"
                               (and (eql 0 code)
                                    (string= (format nil "hello-from-ctl-do~%") (get-output-stream-string out))
                                    (eql 0 (getf res :exit-code))))))

                    (let ((out (make-string-output-stream)))
                      (multiple-value-bind (_res code)
                          (execute-ctl-command sys (parse-ctl-args '("do" "/bin/sh" "-c" "exit 9")) :stream out)
                        (declare (ignore _res))
                        (check "lilac-ctl do propagates non-zero exit code"
                               (eql 9 code))))

                    ;; lilac-ctl auth revoke
                    (let ((out (make-string-output-stream)))
                      (multiple-value-bind (res code)
                          (execute-ctl-command sys (parse-ctl-args '("auth" "revoke")) :stream out)
                        (check "lilac-ctl auth revoke revokes ticket"
                               (and (eql 0 code)
                                    (getf res :revoked)
                                    (search "Revoked" (get-output-stream-string out))))))

                    ;; lilac-ctl do after revoke fails with :auth-required (non-interactive stdin)
                    (let* ((*standard-input* (make-string-input-stream ""))
                           (out (make-string-output-stream))
                           (err (signals os-remote-error
                                  (execute-ctl-command sys (parse-ctl-args '("do" "/bin/true")) :stream out))))
                      (check "lilac-ctl do signals :auth-required after revoke when non-interactive"
                             (and err (eq :auth-required (os-error-type err))))))
               (setf (hostd-server-running-p srv) nil)
               (when thr (ignore-errors (sb-thread:join-thread thr)))
               (ignore-errors (stop-hostd-server srv))))

           ;; Give logd one tick to flush any in-flight audit lines
           (sleep 0.05)
           (let* ((lb (make-logd-backend :socket-path logd-sock))
                  (auth-logs (query-os-logs lb :subsystem :auth :limit 100))
                  (decisions (mapcar (lambda (r) (getf (os-log-data r) :decision)) auth-logs)))
             (check "lilac-logd captured structured :auth audit trail for deny, auth-required, auth-failed, auth-granted, exec-privileged, auth-revoked"
                    (and (>= (length auth-logs) 6)
                         (member :deny decisions)
                         (member :auth-required decisions)
                         (member :auth-failed decisions)
                         (member :auth-granted decisions)
                         (member :exec-privileged decisions)
                         (member :auth-revoked decisions)))))
      (when logd-srv (setf (logd-server-running-p logd-srv) nil))
      (when logd-thr (ignore-errors (sb-thread:join-thread logd-thr)))
      (when logd-srv (ignore-errors (stop-logd-server logd-srv))))))

;;; ---------------------------------------------------------------------------
;;; Runner
;;; ---------------------------------------------------------------------------

(defun main ()
  (format t "~&Running auth & policy test suite...~%")
  (let ((tmpdir (make-temp-dir "lilac-auth-policy-test")))
    (unwind-protect
         (progn
           (test-lilac-auth-binary)
           (test-socket-peer-credentials tmpdir)
           (test-resolve-uid-info tmpdir)
           (test-policy-loader-and-eval tmpdir)
           (test-monotonic-tickets)
           (test-end-to-end-hostd-policy-and-ctl tmpdir))
      (rm-rf tmpdir)))
  (format t "~&Auth & policy results: ~D passed, ~D failed.~%" *pass* *fail*)
  (sb-ext:exit :code (if (zerop *fail*) 0 1)))

(main)
