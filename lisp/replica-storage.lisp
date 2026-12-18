;;;; Invoked in a separate hostd worker with its own mount namespace.
(in-package #:cl-lblm)

(defparameter *replica-local-paths*
  '("etc/fstab" "etc/crypttab" "etc/machine-id" "etc/hostname" "etc/hosts"
    "etc/passwd" "etc/passwd-" "etc/shadow" "etc/shadow-" "etc/group" "etc/group-"
    "etc/gshadow" "etc/gshadow-" "etc/subuid" "etc/subgid" "etc/ssh" "etc/lilac"
    "etc/NetworkManager" "etc/systemd/network" "var/lib/iwd" "var/lib/NetworkManager"
    "var/lib/systemd/random-seed" "var/lib/dbus/machine-id"))

(defun %replica-kernel () (%reg-trim (uiop:read-file-string "/proc/sys/kernel/osrelease")))

(defun %replica-pipeline (producer consumer)
  ;; Neither subprocess inherits the worker's protocol or any input device.
  (let* ((left (or (%build-find-program (first producer)) (error "Missing ~A" (first producer))))
         (right (or (%build-find-program (first consumer)) (error "Missing ~A" (first consumer))))
         (child (sb-ext:run-program left (rest producer) :input nil :output :stream :error nil :wait nil))
         (pipe (sb-ext:process-output child)))
    (unwind-protect
         (let ((sink (sb-ext:run-program right (rest consumer) :input pipe :output nil :error nil :wait nil)))
           (unwind-protect
                (progn
                  (close pipe)
                  (sb-ext:process-wait sink)
                  (sb-ext:process-wait child)
                  (unless (and (eq :exited (sb-ext:process-status child))
                               (eq :exited (sb-ext:process-status sink))
                               (eql 0 (sb-ext:process-exit-code child))
                               (eql 0 (sb-ext:process-exit-code sink)))
                    (error "~A / ~A stream failed" (first producer) (first consumer))))
             (sb-ext:process-close sink)))
      (ignore-errors (close pipe))
      (when (sb-ext:process-alive-p child)
        (sb-ext:process-kill child sb-posix:sigterm)
        (sb-ext:process-wait child))
      (sb-ext:process-close child))))

(defun %replica-stream-send (dir kind)
  (let ((path (%rp dir (string-downcase kind))) (file (%rp dir (%replica-part-name kind))))
    (unless (eq :read-only (%epoch-subvolume-mode dir (string-downcase kind)))
      (error "Refusing to stream a writable snapshot"))
    (%replica-pipeline (list "btrfs" "send" path)
                       (list "zstd" "-q" "-T1" "-3" "-o" file))))

(defun %replica-stage-relative (dir plan)
  ;; The job directory is host-chosen. Resolve the very same subvolume
  ;; through the worker's private subvolid=5 mount, as required by receive -m.
  (let ((base (getf (getf plan :mounts) :lilac))
        (token (subseq dir (1+ (position #\/ dir :from-end t)))))
    (unless (and (%valid-snapshot-subvol-p base) (%replica-id-p token)
                 (equal dir (%rp (%replica-path "work") token)))
      (error "Invalid replica staging directory"))
    (format nil "~A/replicas/work/~A" base token)))

(defun %replica-stream-receive (dir top plan kind)
  ;; The sole caller has authenticated a privileged peer and checked all
  ;; component digests. Only full sends to a fresh private directory are valid.
  (let* ((target (%rp (%rp top (%replica-stage-relative dir plan)) "volumes"))
         (file (%rp dir (%replica-part-name kind)))
         (name (string-downcase kind)))
    (when (%exists-p (%rp target name)) (error "Duplicate incoming subvolume"))
    (%replica-pipeline (list "zstd" "-qdc" "--" file)
                       (list "btrfs" "receive" "-C" "-m" top target))
    (unless (eq :read-only (%epoch-subvolume-mode target name))
      (error "Incoming point is absent or writable"))
    (sb-posix:unlink file)))

(defun %replica-remove-stage (dir)
  ;; Never walk or chmod received contents during cleanup. Only delete the
  ;; subvolume itself. Unknown leftovers stay in root-only quarantine.
  (labels ((clean (path)
             (let ((st (sb-posix:lstat path)))
               (cond ((not (sb-posix:s-isdir (sb-posix:stat-mode st))) (sb-posix:unlink path))
                     ((%world-subvolume-p path) (%world-btrfs "subvolume" "delete" path))
                     (t
                      (dolist (name (%directory-entries path)) (clean (%rp path name)))
                      (sb-posix:rmdir path))))))
    (when (%exists-p dir) (clean dir))))

(defun %replica-snapshot (provider root source)
  (if (eq source :current)
      (%world-btrfs "subvolume" "snapshot" "-r" "/" root)
      (%with-btrfs-top provider
        (lambda (top)
          (unless (eq :read-only (%epoch-subvolume-mode top source))
            (error "Selected point is no longer sealed"))
          (%world-btrfs "subvolume" "snapshot" "-r" (%rp top source) root)))))

(defun %replica-verified-desktop (slot uid name digest)
  (multiple-value-bind (desc where) (%world-lookup slot uid name)
    (let ((meta (getf desc :metadata)))
      (unless (and (%reg-hex64-p digest) (equal digest (getf meta :bundle-sha256))
                   (%reg-hex64-p (getf meta :tree-sha256)))
        (error "Desktop identity is unavailable or differs"))
      (%world-checked-tree desc (%rp where name) name)
      meta)))

(defun %replica-export (provider dir plan uid)
  (let* ((mounts (%epoch-mounts)) (name (getf plan :desktop)) (digest (getf plan :digest))
         (meta (%replica-verified-desktop (getf plan :slot) uid name digest))
         (source (getf plan :source)) (home (getf plan :home))
         (file (%rp dir "encrypted")) (peer (%replica-peer (getf plan :peer)))
         (archive (%rp dir (%replica-part-name :desktop)))
         (id (format nil "rep-~(~A~)" (%world-token)))
         (filename (format nil "~A.epoch" id))
         (dest (%rp (getf plan :outbox) filename))
         (captured nil) (home-time nil))
    (unless (and (equal (getf plan :card) peer)
                 (equal (getf plan :mounts) (%replica-boundaries mounts)))
      (error "Peer or mount boundaries changed"))
    (%world-copy-delivery (getf plan :archive) archive (unless (getf plan :stored) uid)
                          (* 2 1024 1024 1024))
    (unless (verify-file-sha256 archive digest) (error "Retained archive differs"))
    (%replica-snapshot provider (%rp dir "root") source)
    (setf captured (get-universal-time))
    (when home
      (%world-btrfs "subvolume" "snapshot" "-r" "/home" (%rp dir "home"))
      (setf home-time (get-universal-time)))
    (%replica-stream-send dir :root)
    (when home (%replica-stream-send dir :home))
    (%replica-seal dir
      (list :id id :desktop name :digest digest :arch (detect-host-arch)
            :abi-requires (getf meta :abi-requires) :kernel (%replica-kernel)
            :sbcl-version (getf meta :sbcl-version)
            :captured captured :home home :home-captured home-time
            :parent nil :source source :restore-id (getf plan :identity)
            :base-created (getf plan :base-created) :mounts (getf plan :mounts)
            :excluded (loop for volume in mounts for path = (getf volume :mount)
                            unless (or (equal path "/") (and home (equal path "/home"))) collect path))
      peer file)
    ;; The user's outbox exposes only the completed encrypted file.
    (sb-posix:chmod file #o600)
    (%build-run "setfacl" (list "--set" (format nil "u::rw-,u:~D:r--,g::---,m::r--,o::---" uid)
                                 "--" file) :stage :replica)
    (sb-posix:link file dest)
    (%generation-sync-directory (getf plan :outbox))
    (format nil "Encrypted export ready at ~A" dest)))

(defun %replica-import (provider dir plan uid)
  (let ((copy (%rp dir "inbound.epoch")) (inbox (getf plan :inbox))
        (peer (%replica-peer (getf plan :peer))))
    (unless (and (equal peer (getf plan :card))
                 (equal (getf plan :stamp) (%replica-file-stamp inbox uid)))
      (error "Source or peer changed"))
    (%world-copy-delivery inbox copy uid +replica-size-limit+)
    (unless (equal (getf plan :stamp) (%replica-file-stamp inbox uid))
      (error "File changed during transfer"))
    (let* ((data (%replica-open copy dir peer)) (id (getf data :id))
           (dest (%rp (%replica-path "store") id)) (home (getf data :home))
           (target (%rp dir "volumes")))
      (when (%exists-p dest) (error "This replica has already been received"))
      (sb-posix:unlink copy)
      (sb-posix:mkdir target #o700)
      (%with-btrfs-top provider
        (lambda (top)
          (%replica-stream-receive dir top plan :root)
          (when home (%replica-stream-receive dir top plan :home))))
      (unless (= (length (%directory-entries target)) (if home 2 1))
        (error "Unexpected volume in replica"))
      (%btrfs-write-sexp-atomic (%rp dir "receipt.sexp")
                                (list :owner uid :peer (getf peer :name) :id id :received (get-universal-time)))
      (sb-posix:rename dir dest)
      (%generation-sync-directory (%replica-path "store"))
      (format nil "Received ~A from ~A. Contents sealed. Boot and login are unchanged." id (getf peer :name)))))

(defun %replica-stored (id uid)
  (unless (%replica-id-p id) (error "Invalid replica ID"))
  (let* ((dir (%rp (%replica-path "store") id))
         (receipt (%btrfs-read-sexp-file (%rp dir "receipt.sexp"))))
    (unless (and (equal id (getf receipt :id)) (eql uid (getf receipt :owner)))
      (error "No such replica for this account"))
    (values dir receipt)))

(defun %replica-lstat (path)
  (handler-case (sb-posix:lstat path)
    (sb-posix:syscall-error (e)
      (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e)))))

(defun %replica-local-copy (clone relative &optional (local-root ""))
  ;; Walk both trees without following incoming links. If a local parent
  ;; does not exist, omit the corresponding incoming credential or setting.
  (let ((dst clone) (src local-root))
    (loop for (name . more) on (%split-char relative #\/) do
      (setf dst (%rp dst name) src (and src (%rp src name)))
      (when more
        (let ((local (when src (%replica-lstat src))) (incoming (%replica-lstat dst)))
          (cond ((null local) (setf src nil))
                ((not (sb-posix:s-isdir (sb-posix:stat-mode local)))
                 (error "Unsafe local path ~A" src)))
          (cond ((and (null incoming) (null local)) (return-from %replica-local-copy))
                ((null incoming) (sb-posix:mkdir dst #o755))
                ((not (sb-posix:s-isdir (sb-posix:stat-mode incoming)))
                 (error "Unsafe path on incoming clone"))))))
    (when (%replica-lstat dst) (%delete-tree dst))
    (when (and src (%replica-lstat src))
      (%build-run "cp" (list "-a" "--" src dst) :stage :replica))))

(defun %replica-boot-check (data)
  (unless (and (eq (detect-host-arch) (getf data :arch))
               (equal (%replica-kernel) (getf data :kernel))
               (check-generation-abi (getf data :abi-requires) :entry-arch (getf data :arch)))
    (error "Kernel, architecture or desktop ABI differs. Keep this as a sealed archive.")))

(defun %replica-install-desktop (dir data slot uid)
  (let ((name (getf data :desktop)) (digest (getf data :digest))
        (archive (%rp dir (%replica-part-name :desktop))))
    (unless (verify-file-sha256 archive digest) (error "Stored archive changed"))
    (%call-with-generation-lock slot
      (lambda ()
        (if (or (%read-descriptor slot name) (%read-descriptor (%world-user-directory slot uid) name))
            (%replica-verified-desktop slot uid name digest)
            (%world-install-locked slot :desktop archive name uid nil nil nil nil nil nil :replica data))))))

(defun %replica-prepare (provider dir plan uid)
  (multiple-value-bind (store receipt) (%replica-stored (getf plan :replica) uid)
    (let* ((peer (%replica-peer (getf receipt :peer))) (data (%replica-authenticate store peer))
           (id (getf plan :id)) (root (%rp store "volumes/root"))
           (clone (%rp dir "adapted")) (slot (getf plan :slot)))
      (unless (and (equal peer (getf plan :card)) (equal data (getf plan :data))
                   (eq :read-only (%epoch-subvolume-mode store "volumes/root"))
                   (not (%btrfs-read-descriptor provider id)))
        (error "Stored replica or destination changed"))
      (%replica-boot-check data)
      (%world-btrfs "subvolume" "snapshot" root clone)
      (unless (and (%exists-p (%rp clone (format nil "usr/lib/modules/~A" (%replica-kernel))))
                   (%exists-p (%rp clone "usr/local/bin/cl-init"))
                   (%exists-p (%rp clone "usr/local/bin/lilac-hostd")))
        (error "Missing modules or LILAC boot services in this root"))
      (dolist (path *replica-local-paths*) (%replica-local-copy clone path))
      ;; Seal the adapted base under the local snapshot namespace. A failed
      ;; desktop install may leave an inert point, never an active selection.
      (let ((relative (%rp (%replica-stage-relative dir plan) "adapted")))
        (provider-create-snapshot provider id :source-subvol relative
                                  :description (format nil "Derived from ~A / ~A" (getf data :sender) (getf data :id))))
      (%replica-install-desktop store data slot uid)
      (format nil "Prepared ~A and ~A. Trial the OS first. No selection changed." id (getf data :desktop)))))
