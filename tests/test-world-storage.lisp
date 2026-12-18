;;;; Isolated world store and hostd desktop lifecycle. No user code executes
;;;; in this test. A controlled child stands in for the running compositor.
(in-package #:cl-lblm)

(defun %test-world-write (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede)
    (write-string text out)))

(defun %test-world-pack (tmp uid id &key parent digest extra)
  (let* ((base (format nil "~A/input-~A" tmp id))
         (dir (format nil "~A/~A" base id))
         (archive (format nil "~A/~A.tar.zst" tmp id)))
    (%test-world-write (format nil "~A/generix-desktop" dir) "stub")
    (%test-world-write (format nil "~A/generix.asd" dir) "(asdf:defsystem \"generix\")")
    (%test-world-write (format nil "~A/lisp/demo.lisp" dir) "base")
    (%test-world-write (format nil "~A/bin/side2d" dir) "helper")
    (sb-posix:symlink "side2d" (format nil "~A/bin/side2" dir))
    (%write-data-file (format nil "~A/bundle-manifest.sexp" dir)
                      (list :format 1 :slot :desktop :id id :executable "generix-desktop"
                            :arch :x86_64 :parent parent :parent-sha256 digest
                            :owner-uid 0 :origin :verified)) ; must never be trusted
    (when extra (funcall extra dir))
    ;; The production packer intentionally dereferences hard links. Build
    ;; foreign test archives with their original link and FIFO headers intact.
    (if extra
        (%build-run "tar" (list "--zstd" "-C" base "-cf" archive "--" id) :stage :pack)
        (%build-pack-tar-zst base id archive))
    (when (zerop (sb-posix:geteuid)) (sb-posix:chown archive uid uid))
    archive))

(defun %test-world-clean (path)
  (if (and (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
           (not (%world-subvolume-p path)))
      (progn
        (dolist (entry (%directory-entries path))
          (%test-world-clean (format nil "~A/~A" path entry)))
        (sb-posix:rmdir path))
      (%world-delete-tree path)))

(defun test-world-storage ()
  (let* ((tmp (format nil "~A/lilac-world-~A" (or (sb-ext:posix-getenv "LILAC_WORLD_TEST_ROOT")
                                                   "/tmp") (%world-token)))
         (uid (if (zerop (sb-posix:geteuid)) 65534 (sb-posix:geteuid)))
         (gid (if (zerop (sb-posix:geteuid)) 65534 (sb-posix:getegid)))
         (root (format nil "~A/generations" tmp))
         (slot (%slot-directory root :desktop))
         (user-dir (%world-user-directory slot uid))
         (passwd (format nil "~A/passwd" tmp))
         (home (format nil "~A/home" tmp))
         (sentinel (format nil "~A/precious" home))
         (socket (format nil "~A/hostd.sock" tmp))
         (env nil) (proc nil) (failed-spawn nil) (quit-on-eof nil) (launches 0)
         (provider (make-linux-session-provider
                    :passwd-path passwd :runtime-dir-root (format nil "~A/run" tmp)
                    :generations-root root :chown-p nil :user-supervisor-cmd nil
                    :logd-socket-path (format nil "~A/logd.sock" tmp)
                    :spawn-fn (lambda (cmd &rest args)
                                (declare (ignore cmd))
                                (setf env (getf args :env))
                                (incf launches)
                                (unless (and failed-spawn (member "LILAC_WORLD_TRIAL=1" env :test #'equal))
                                  (setf proc (if quit-on-eof
                                                 (sb-ext:run-program "/bin/cat" nil :input :stream :wait nil)
                                                 (sb-ext:run-program "/bin/sleep" '("60") :wait nil)))))))
         (server (make-hostd-server :providers (list provider) :socket-path socket
                                    :passwd-path passwd :group-path (format nil "~A/group" tmp)
                                    :policy-rules *default-hostd-policy* :owner-is-admin-p nil
                                    :logd-socket-path (format nil "~A/logd.sock" tmp)))
         (peer (make-instance '%hostd-client :socket nil :peer-pid (sb-posix:getpid)
                                            :peer-uid uid :peer-gid gid))
         (count 0))
    (sb-posix:mkdir tmp #o700)
    (labels ((check (name pass)
               (unless pass (error "World storage check failed: ~A" name))
               (format t "  [PASS] ~A~%" name) (incf count))
             (reply (op args &optional (client peer))
               (%dispatch-hostd-request server (list :id 1 :op op :args args) client))
             (request (op &optional args (client peer))
               (let ((res (reply op args client)))
                 (unless (getf res :ok) (error "~A: ~S" op res))
                 (getf res :result)))
             (denied (op args) (not (getf (reply op args) :ok)))
             (status () (request :world-status))
             (login ()
               (let ((session (provider-login-session provider "tester" "" :skip-auth t)))
                 (gethash (os-session-id session) (%session-records provider))))
             (ready (rec)
               (getf (reply :world-ready
                            (list :id (%session-world-id rec) :session-id (%session-record-id rec))
                            (make-instance '%hostd-client :socket nil :peer-pid (sb-ext:process-pid proc)
                                           :peer-uid uid :peer-gid gid))
                     :result))
             (crash ()
               (sb-ext:process-kill proc sb-posix:sigkill)
               (sb-ext:process-wait proc)
               (provider-reap-sessions provider))
             (trial () (request :world-trial '(:id "gen-002")))
             (expire (rec)
               ;; Advance this session's timer without sleeping or changing the system clock.
               (setf (%session-record-trial-deadline rec) (1- (monotonic-seconds)))
               (provider-reap-sessions provider)))
      (unwind-protect
           (progn
             (%test-world-write passwd (format nil "tester:x:~D:~D:T:~A:/bin/sh~%" uid gid home))
             (%test-world-write (format nil "~A/group" tmp) (format nil "seat:x:424:tester~%"))
             (%test-world-write sentinel "keep")
             (setf (%session-provider-config provider)
                   (list :generation-slot :desktop :manage-compositor t))
             (let ((log (format nil "~A/compositor.log" tmp)))
               (sb-posix:symlink sentinel log)
               (with-open-stream (stream (%session-open-log log uid gid))
                 (write-byte 1 stream))
               (check "opening the compositor log cannot truncate an unrelated file"
                      (and (equal "keep" (with-open-file (in sentinel) (read-line in)))
                           (= 1 (sb-posix:stat-size (sb-posix:stat log))))))
             (let* ((bundle (%test-world-pack tmp uid "gen-001"))
                    (gen (install-generation-bundle-archive :desktop bundle :root root))
                    (meta (os-generation-metadata gen))
                    (base (format nil "~A/gen-001" slot))
                    (hash (getf meta :bundle-sha256)))
               (check "installer hashes normalized bytes and ignores untrusted ownership and origin"
                      (and (equal (world-tree-sha256 base) (getf meta :tree-sha256))
                           (equal hash (compute-file-sha256 bundle))
                           (null (getf meta :owner-uid)) (eq :unsigned (getf meta :origin))))
               (check "single sealed Btrfs tree or ordinary directory, ledger outside"
                      (and (not (%exists-p (format nil "~A/state.sexp" base)))
                           (if (%world-btrfs-p slot)
                               (and (eq :btrfs (getf meta :storage)) (%world-subvolume-p base)
                                    (search "ro=true" (nth-value 1 (%world-btrfs "property" "get" "-ts" base "ro"))))
                               (eq :directory (getf meta :storage)))))
               (check "ordinary seat cannot use administrative install or override root"
                      (and (denied :gen-install (list :slot :desktop :bundle-path bundle))
                           (denied :world-install (list :id "gen-002" :bundle-path bundle :root home))
                           (denied :world-fork '(:id "../evil"))
                           (denied :world-status (list :uid (1+ uid)))))
               (check "even an administrator cannot pass a server root"
                      (not (getf (reply :gen-install
                                        (list :slot :desktop :bundle-path bundle :root home)
                                        (make-instance '%hostd-client :socket nil :peer-uid 0 :peer-gid 0))
                                 :ok)))
               (dolist (kind '(:symlink :hardlink :fifo))
                 (let* ((id (string-downcase (symbol-name kind)))
                        (archive (%test-world-pack
                                  tmp uid id :extra
                                  (lambda (dir)
                                    (let ((path (format nil "~A/bad" dir)))
                                      (ecase kind
                                        (:symlink (sb-posix:symlink sentinel path))
                                        (:hardlink (sb-posix:link (format nil "~A/generix-desktop" dir) path))
                                        (:fifo (sb-posix:mkfifo path #o600))))))))
                   (check (format nil "rejects ~A and cleans all private staging" kind)
                          (and (handler-case
                                   (progn (install-generation-bundle-archive :desktop archive :root root) nil)
                                 (error () t))
                               (not (%exists-p (format nil "~A/~A" slot id)))
                               (notany (lambda (name) (search "~staging" name)) (%directory-entries slot))))))
               (let* ((fork (request :world-fork '(:id "gen-001")))
                      (work (getf fork :path))
                      (file (format nil "~A/lisp/demo.lisp" work)))
                 (check "fork binds original ID and SHA to an editable clone"
                        (and (equal hash (getf fork :digest))
                             (equal (%world-base-record "gen-001" hash)
                                    (%read-data-file (format nil "~A/.lilac/base.sexp" work)))
                             (= uid (sb-posix:stat-uid (sb-posix:stat work)))))
                 (%test-world-write file "edited")
                 (check "repeated fork resumes edits without replacing them"
                        (and (getf (request :world-fork '(:id "gen-001")) :resumed-p)
                             (equal "edited" (with-open-file (in file) (read-line in)))))
                 (let* ((capture (request :world-freeze '(:id "gen-001")))
                        (frozen (getf capture :path)))
                   (%test-world-write file "later")
                   (check "freeze captures an independent tree and preserves the original"
                          (and (equal "edited" (with-open-file (in (format nil "~A/lisp/demo.lisp" frozen))
                                                 (read-line in)))
                               (equal (world-tree-sha256 base) (getf meta :tree-sha256))))
                   (check "thaw only removes this owner's exact frozen copy"
                          (and (denied :world-thaw '(:id "gen-001" :token "../escape"))
                               (getf (request :world-thaw (list :id "gen-001" :token (getf capture :token)))
                                     :released)
                               (not (%exists-p frozen)) (%exists-p file))))
                 (let ((bad (format nil "~A/lisp/external" work)))
                   (sb-posix:symlink sentinel bad)
                   (check "freeze refuses working links outside the tree"
                          (denied :world-freeze '(:id "gen-001")))
                   (sb-posix:unlink bad))
                 (check "discard requires confirmation and keeps a recoverable directory"
                        (and (denied :world-discard '(:id "gen-001"))
                             (%exists-p file)
                             (%exists-p (getf (request :world-discard '(:id "gen-001" :confirm t)) :path))
                             (not (%exists-p work)))))
               (let* ((child (%test-world-pack tmp uid "gen-002" :parent "gen-001" :digest hash))
                      (proof (list :type :local :id "gen-002" :parent "gen-001" :parent-sha256 hash
                                   :sha256 (compute-file-sha256 child)))
                      (args (list :id "gen-002" :bundle-path child :proof proof)))
                 (let ((bad (copy-list proof)))
                   (setf (getf bad :parent-sha256) (make-string 64 :initial-element #\0))
                   (check "local proof must match the immutable parent"
                          (denied :world-install (list :id "gen-002" :bundle-path child :proof bad))))
                 (let ((installed (request :world-install args)))
                   (check "personal install stays inert and cannot occupy a public slot"
                          (and (= uid (getf (getf installed :metadata) :owner-uid))
                               (eq :local (getf (getf installed :metadata) :origin))
                               (not (%exists-p (format nil "~A/gen-002" slot)))
                               (equal "gen-001" (getf (status) :active))
                               (equal '("gen-002") (getf (status) :user-ids))
                               (denied :world-install args)))))
               (login)
               (trial)
               (check "selected child does not mislabel the still running parent"
                      (and (equal "gen-001" (getf (status) :running))
                           (equal "gen-002" (getf (status) :trial))))
               (crash)
               (check "late parent exit does not count against a child"
                      (zerop (getf (status) :trial-failures)))
               (dolist (foreign (list 0 (1+ uid)))
                 (check "other users and root resolve only the system baseline"
                        (equal "gen-001" (nth-value 3 (%session-resolve-compositor-spec
                                                       provider (%session-provider-config provider) foreign)))))
               (let ((rec (login)))
                 (check "managed login pins the exact generation and signals trial mode"
                        (and (member "LILAC_WORLD_TRIAL=1" env :test #'equal)
                             (member (format nil "LILAC_GENERATION_DIR=~A/gen-002" user-dir)
                                     env :test #'equal)))
                 (check "wrong compositor PID and premature confirmation are rejected"
                        (and (denied :world-ready (list :id "gen-002" :session-id (%session-record-id rec)))
                             (denied :world-confirm nil)))
                 (provider-logout-session provider (%session-record-id rec)))
               (check "deliberate logout never counts as a launch fault"
                      (zerop (getf (status) :trial-failures)))
               (let ((rec (login)))
                 (request :world-rollback)
                 (trial)
                 (check "same ID retried under a new token rejects stale readiness"
                        (not (ready rec)))
                 (crash)
                 (check "a stale crash cannot debit the new trial"
                        (zerop (getf (status) :trial-failures))))
               (let ((rec (login)))
                 (check "verified first frame arms grace"
                        (and (getf (ready rec) :ready-p) (getf (status) :ready-p)))
                 (crash))
               (check "a crash inside grace charges exactly one failure"
                      (= 1 (getf (status) :trial-failures)))
               (expire (login))
               (check "a missing first frame on retry restores known-good and marks child unhealthy"
                      (let ((s (status)))
                        (and (equal "gen-001" (getf s :active))
                             (null (getf s :trial))
                             (member "gen-002" (getf s :unhealthy) :test #'equal))))
               (trial)
               (setf failed-spawn t)
               (check "failed exec counts without leaving a fake active session"
                      (and (handler-case (progn (login) nil) (session-provider-error () t))
                           (= 1 (getf (status) :trial-failures))
                           (null (provider-list-sessions provider))))
               (setf failed-spawn nil)
               (let ((rec (login)))
                 (ready rec)
                 (expire rec)
                 (check "stable grace after readiness automatically promotes this user only"
                        (and (equal "gen-002" (getf (status) :known-good))
                             (null (getf (status) :trial))
                             (equal "gen-001" (getf (%read-state slot :desktop) :active))))
                 (provider-logout-session provider (%session-record-id rec)))
               (check "rollback after confirmation restores the previous known-good"
                      (equal "gen-001" (getf (request :world-rollback) :active)))
               (trial)
               (let ((rec (login)))
                 (ready rec)
                 (check "trial owner can explicitly confirm after first frame"
                        (equal "gen-002" (getf (request :world-confirm) :known-good)))
                 (provider-logout-session provider (%session-record-id rec)))
               (request :world-rollback)
               (setf (getf (%session-provider-config provider) :mode) :autologin
                     (getf (%session-provider-config provider) :autologin-user) "tester")
               (trial)
               (%session-start-autologin provider)
               (crash)
               (check "autologin retries a trial once following early compositor death"
                      (and (equal "gen-002" (getf (status) :running))
                           (= 1 (getf (status) :trial-failures))))
               (crash)
               (check "second autologin failure launches the known-good"
                      (and (equal "gen-001" (getf (status) :running))
                           (null (getf (status) :trial))))
               (crash)
               (check "failure of the known-good never loops"
                      (null (provider-list-sessions provider)))
               (trial)
               (setf failed-spawn t launches 0)
               (let ((session (%session-start-autologin provider)))
                 (check "immediate spawn errors are bounded to two attempts and one recovery"
                        (and (= launches 3) (equal "gen-001" (getf (status) :running))))
                 (provider-logout-session provider (os-session-id session)))
               (setf failed-spawn nil quit-on-eof t)
               (trial)
               (let ((rec (login)))
                 (ready rec)
                 (close (sb-ext:process-input proc))
                 (sb-ext:process-wait proc)
                 (provider-reap-sessions provider)
                 (check "zero exit after readiness is deliberate even in autologin mode"
                        (and (zerop (getf (status) :trial-failures))
                             (null (provider-list-sessions provider)))))
               (request :world-rollback)
               (stage-os-generation :desktop "gen-abi" '("/bin/true") :root root
                                    :metadata '(:abi-requires (:glibc-min "999.0")))
               (check "incompatible generation cannot be selected for trial"
                      (denied :world-trial '(:id "gen-abi")))
               (let ((drift (%read-state user-dir :desktop)))
                 (setf (getf drift :active) "gen-abi" (getf drift :trial) "gen-abi")
                 (%world-write-ledger user-dir drift)
                 (check "login catches ABI drift after selection and falls back safely"
                        (and (equal "gen-001" (nth-value 3 (%session-resolve-compositor-spec
                                                            provider (%session-provider-config provider) uid)))
                             (member "gen-abi" (getf (status) :unhealthy) :test #'equal))))
               (stage-os-generation :desktop "gen-legacy" '("/bin/true") :root root)
               (let ((legacy (request :world-fork '(:id "gen-legacy"))))
                 (check "legacy plain generation forks without changing the original"
                        (and (%reg-hex64-p (getf legacy :digest))
                             (not (%world-subvolume-p (format nil "~A/gen-legacy" slot))))))
               (install-generation-bundle-archive :desktop (%test-world-pack tmp uid "unused")
                                                  :root root)
               (let ((path (format nil "~A/unused" slot)))
                 (if (%world-subvolume-p path)
                     (check "installed Btrfs tree refuses direct writes"
                            (handler-case (progn (%test-world-write (format nil "~A/change" path) "x") nil)
                              (file-error () t)))
                     (progn
                       (%test-world-write (format nil "~A/lisp/demo.lisp" path) "edit")
                       (check "integrity drift prevents trials and new work based on changed bytes"
                              (and (denied :world-trial '(:id "unused"))
                                   (denied :world-fork '(:id "unused")))))))
               (stage-os-generation :desktop "gen-003" '("/bin/true") :root root :set-known-good t)
               (check "pruning removes sealed orphans and preserves private parents and forks"
                      (and (equal '("gen-abi" "unused")
                                  (sort (prune-os-generations :desktop :root root :keep 0) #'string<))
                           (%exists-p base)
                           (%exists-p (format nil "~A/gen-legacy" slot))))
               (check "selection and recovery never overwrite user data"
                      (equal "keep" (with-open-file (in sentinel) (read-line in))))
               (format t "~&World storage: ~D passed.~%" count)))
        (provider-stop provider)
        (%test-world-clean tmp)))))

(test-world-storage)
