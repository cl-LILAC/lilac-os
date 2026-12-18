;;;; Hostd tests. No real PAM invocation, mounts or changes outside the fixture.
(in-package #:cl-lblm)

(defvar *epoch-checks* 0)
(defmacro epoch-check (label &body body)
  `(progn
     (unless (progn ,@body) (error "Epoch failure: ~A" ,label))
     (incf *epoch-checks*)
     (format t "~&  [PASS] ~A~%" ,label)))

(defmacro epoch-denied (&body form)
  `(handler-case (progn ,@form nil) (session-provider-error () t)))

(defmacro with-epoch-fake ((symbol lambda-list &body implementation) &body tests)
  (let ((old (gensym)))
    `(let ((,old (symbol-function ',symbol)))
       (unwind-protect
            (progn (setf (symbol-function ',symbol) (lambda ,lambda-list ,@implementation))
                   ,@tests)
         (setf (symbol-function ',symbol) ,old)))))

(epoch-check "Inventory is read only and accepts no root override"
  (and (eq :inventory (getf (parse-ctl-args '("world" "inventory" "--sexp")) :subcommand))
       (eq :error (getf (parse-ctl-args '("world" "inventory" "--root" "/")) :command))))
(epoch-check "Only explicit publication accepts --no-latest"
  (and (getf (parse-ctl-args '("world" "publish" "child" "--channel" "private" "--no-latest")) :no-latest)
       (eq :error (getf (parse-ctl-args '("world" "save" "--no-latest")) :command))))
(epoch-check "No unexpected arguments or duplicate keys"
  (and (epoch-denied (%epoch-fields '(:id "a" :id "b") '(:id :from)))
       (epoch-denied (%epoch-fields '(:id "a" :root "/") '(:id)))
       (epoch-denied (%epoch-fields '(:id . "a") '(:id)))))

(defun test-epoch-protection (tmp)
  (let* ((slot (format nil "~A/desktop" tmp))
         (dir (%world-user-directory slot 1002))
         (file (format nil "~A/personal/generation.sexp" dir))
         (row '(:id "os-a" :subvol "@snapshots/os-a"
                :metadata (:restore-id "A" :restore-subvol "@restore-points/os-a"))))
    (ensure-directories-exist file)
    (flet ((write-link (tag)
             (%btrfs-write-sexp-atomic file
               (list :id "personal" :command '("generix") :metadata
                     (list :owner-uid 1002 :os-snapshot "os-a" :os-restore-id tag)))
             (%epoch-protection row (%epoch-root-references slot))))
      (epoch-check "An unused pair with no links is removable"
        (null (%epoch-protection row (%epoch-root-references slot))))
      (epoch-check "A link held by another account protects the exact pair"
        (equal "Linked desktop" (write-link "A")))
      (epoch-check "An old id-only link is conservative, a different identity is separate"
        (and (write-link nil) (null (write-link "B"))))
      (epoch-check "Never offer to delete active, pinned, unknown or unpaired roots"
        (let ((refs (%epoch-root-references slot)))
          (and (%epoch-protection (list* :pinned-p t row) refs)
               (%epoch-protection (list* :trial-p t row) refs)
               (%epoch-protection (list* :active-p t row) refs)
               (%epoch-protection (list* :subvol "@root" row) refs)
               (%epoch-protection row nil)))))))

(defun test-epoch-slots ()
  (let* ((args '(:slot :sample :id "old" :active "new" :known-good "old" :trial "new"))
         (old (make-instance 'os-generation :slot :sample :id "old" :known-good-p t :command '("old")))
         (new (make-instance 'os-generation :slot :sample :id "new" :trial-p t :active-p t :command '("new")))
         (rows (list old new)))
    (with-epoch-fake (list-os-generations (backend &key slot)
                      (declare (ignore backend)) (assert (eq slot :sample)) rows)
      (epoch-check "A supervisor rollback is scoped to the reviewed fallback"
        (equal "old" (getf (%epoch-slot-plan :slot-rollback args) :id)))
      (epoch-check "Cannot confirm the wrong generation or supersede a pending trial"
        (and (epoch-denied (%epoch-slot-plan :slot-confirm args))
             (epoch-denied (%epoch-slot-plan :slot-activate args))))
      (epoch-check "Desktop selection cannot be routed through a service operation"
        (epoch-denied (%epoch-slot-plan :slot-activate (list* :slot :desktop (cddr args)))))
      (setf rows (list old))
      (epoch-check "Changed supervisor state invalidates a plan"
        (epoch-denied (%epoch-slot-plan :slot-rollback args))))))

(defun test-epoch-authorization (tmp)
  (let* ((passwd (format nil "~A/passwd" tmp)) (group (format nil "~A/group" tmp))
         (srv (make-instance 'hostd-server :passwd-path passwd :group-path group
                             :logd-socket-path (format nil "~A/no-log" tmp)
                             :policy-rules *default-hostd-policy*))
         (os (make-btrfs-snapshot-provider :generations-dir (format nil "~A/os" tmp)))
         (sp (make-linux-session-provider))
         (rec (%make-session-record :id "s-1" :user "test" :uid 1001 :gid 1001 :vt 1
                                    :compositor-pid 999 :state :active :metadata '(:desktop-generation "gen-a")))
         (peer '(:pid 999 :uid 1001 :gid 1001 :user "test" :groups ("wheel")))
         (status (list :os-snapshot "os-a" :os-restore-id "A" :active "gen-a" :running "gen-a"))
         (prompts 0) (command "/usr/bin/true") (mode :writable))
    (%reg-write-file-atomic passwd (format nil "test:x:1001:1001::/nonexistent:/bin/sh~%"))
    (%reg-write-file-atomic group (format nil "wheel:x:10:test~%"))
    (setf (gethash "s-1" (%session-records sp)) rec)
    (register-host-provider srv os)
    (register-host-provider srv sp)
    (loop for id in '("os-a" "os-b") for identity in '("A" "B") do
      (%btrfs-write-sexp-atomic (%btrfs-descriptor-path os id)
        (list :id id :subvol (format nil "@snapshots/~A" id)
              :metadata (list :restore-subvol (format nil "@restore-points/~A" id) :restore-id identity))))
    (%btrfs-write-sexp-atomic (%btrfs-state-path os) '(:active "os-a" :known-good "os-a"))
    (with-epoch-fake (%epoch-status (server uid) (declare (ignore server uid)) status)
      (with-epoch-fake (%with-btrfs-top (provider fn) (declare (ignore provider)) (funcall fn tmp))
        (with-epoch-fake (%epoch-subvolume-mode (top subvol) (declare (ignore top subvol)) mode)
          (with-epoch-fake (%epoch-start-console (server actor record code lines)
                            (declare (ignore server actor))
                            (assert (and (eq record rec) (= 8 (length code)) (search "os-b" (first lines))))
                            (incf prompts)
                            (sb-ext:run-program command nil :wait nil :output nil :error nil :input nil))
            (labels ((request (&optional (who peer) (op :os-activate) (params '(:id "os-b" :identity "B")))
                       (%epoch-dispatch srv :epoch-request
                         (list :session "s-1" :operation op :parameters params :expected (%epoch-state os status)) who))
                     (poll (req &optional (who peer) (op :epoch-result))
                       (getf (%epoch-dispatch srv op (list :request (getf req :request)) who) :state))
                     (settle (req)
                       (loop repeat 200
                             do (%epoch-tick srv)
                             when (notany #'%er-process (%epoch-requests srv)) return (poll req)
                             do (sleep 0.005) finally (error "Helper failed to exit"))))
              (epoch-check "Seat access cannot authorize a system operation"
                (epoch-denied (request (list* :groups '("seat") peer))))
              (epoch-check "Another process of the very same user cannot request approval"
                (epoch-denied (request (list* :pid 1000 peer))))
              (epoch-check "An arbitrary privileged command is never a recognized plan"
                (epoch-denied (request peer :exec-privileged '(:command ("/bin/true")))))
              (epoch-check "Refuse a different restore identity before asking"
                (epoch-denied (request peer :os-activate '(:id "os-b" :identity "other"))))
              (epoch-check "Reject writable recovery sources"
                (epoch-denied (request peer :os-create '(:id "new" :identity "A" :from "os-a"))))
              (epoch-check "Invalid requests never reached the prompt" (zerop prompts))
              (let ((req (request)))
                (epoch-check "Only one console can be pending" (epoch-denied (request)))
                (epoch-check "A different peer cannot poll or cancel"
                  (and (epoch-denied (poll req (list* :pid 1000 peer)))
                       (epoch-denied (poll req (list* :uid 55 peer) :epoch-cancel))))
                (epoch-check "Cancellation wins over a queued result"
                  (and (eq :cancelled (poll req peer :epoch-cancel))
                       (eq :cancelled (settle req)))))
              (let ((req (request)))
                (setf (%er-deadline (first (%epoch-requests srv))) 0)
                (epoch-check "Expiry wins over a queued result" (eq :expired (settle req))))
              (setf command "/usr/bin/false")
              (epoch-check "An authentication failure stops before dispatch" (eq :denied (settle (request))))
              (setf command "/usr/bin/true")
              (let ((req (request)))
                (setf (getf status :active) "other")
                (epoch-check "A changed next login invalidates approval" (eq :failed (settle req)))
                (setf (getf status :active) "gen-a"))
              (let ((req (request)))
                (setf (%session-record-state rec) :locked)
                (epoch-check "Locking the session invalidates approval" (eq :failed (settle req)))
                (setf (%session-record-state rec) :active))
              (let ((req (request)))
                (setf mode :read-only)
                (epoch-check "The target is checked once more after PAM" (eq :failed (settle req)))
                (setf mode :writable))
              (epoch-check "All denied and cancelled cases left the boot selection alone"
                (equal "os-a" (getf (%btrfs-read-state os) :active)))
              (let ((req (request)))
                (epoch-check "Single approved operation selects a one-boot trial"
                  (and (eq :done (settle req))
                       (equal "os-b" (getf (%btrfs-read-state os) :trial))
                       (= 1 (getf (%btrfs-read-state os) :max-trial-boots))))
                (provider-rollback-snapshot os)
                (epoch-check "Result queries never replay the completed action"
                  (and (eq :done (settle req)) (eq :done (poll req peer :epoch-cancel))
                       (equal "os-a" (getf (%btrfs-read-state os) :active))))
                (epoch-check "Successful approval does not mint a uid-wide ticket"
                  (not (auth-ticket-valid-p (hostd-server-ticket-store srv) 1001)))))))))))

(let* ((tmp (%reg-make-temp-dir "epoch-test")) (mi (format nil "~A/mountinfo" tmp)))
  (unwind-protect
       (progn
         (%reg-write-file-atomic mi
           "10 1 0:3 /@root / rw - btrfs /dev/vda rw
11 1 0:3 /@home /home rw - btrfs /dev/vda rw
12 1 0:4 / /var/lib/lilac rw - ext4 /dev/vdb rw
13 1 0:5 / /proc rw - proc proc rw
")
         (let ((mounts (%epoch-mounts mi)))
           (epoch-check "Mount inventory separates same-disk Btrfs home from foreign volumes"
             (and (= 3 (length mounts)) (%epoch-volume-p mounts "/home")
                  (not (%epoch-volume-p mounts "/var/lib/lilac")))))
         (sb-posix:mkdir (format nil "~A/world-a" tmp) #o700)
         (sb-posix:symlink (format nil "~A/world-a" tmp) (format nil "~A/link" tmp))
         (let ((forks (%epoch-forks (list :work-root tmp :ids '("world-a" "link" "absent")) (sb-posix:geteuid))))
           (epoch-check "Fork discovery excludes symlinks and missing paths"
             (and (= 1 (length forks)) (equal "world-a" (getf (car forks) :id)))))
         (let* ((stage (format nil "~A/cleanup" tmp)) (sentinel (format nil "~A/world-a/keep" tmp)))
           (sb-posix:mkdir stage #o700)
           (%reg-write-file-atomic sentinel "outside")
           (sb-posix:symlink (format nil "~A/world-a" tmp) (format nil "~A/link" stage))
           (%reg-remove-tree stage)
           (epoch-check "Checkout cleanup unlinks a directory link without traversing it"
             (and (%exists-p sentinel) (not (%exists-p stage)))))
         (test-epoch-protection tmp)
         (test-epoch-slots)
         (test-epoch-authorization tmp)
         (format t "~&~D Epoch host checks passed~%" *epoch-checks*))
    (%reg-remove-tree tmp)))
