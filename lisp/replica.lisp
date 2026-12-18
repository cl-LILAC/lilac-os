;;;; Administrative setup, scoped transfer plans and background workers.
(in-package #:cl-lblm)

(defun %replica-boundaries (mounts)
  (unless (and (%epoch-volume-p mounts "/var/lib/lilac") (%epoch-volume-p mounts "/home")
               (not (equal (getf (%epoch-mount mounts "/home") :subvol)
                           (getf (%epoch-mount mounts "/var/lib/lilac") :subvol))))
    (error "Private transfer requires separate Btrfs subvolumes for the root, /home and /var/lib/lilac"))
  (list :root (getf (%epoch-mount mounts "/") :subvol)
        :home (getf (%epoch-mount mounts "/home") :subvol)
        :lilac (getf (%epoch-mount mounts "/var/lib/lilac") :subvol)))

(defun %replica-exchange (uid)
  (check-type uid (integer 1 *))
  (%replica-path (format nil "exchange/~D" uid)))

(defun %replica-create-exchange (uid)
  (let* ((dir (%replica-exchange uid))
         (inbox (%rp dir "inbox")) (outbox (%rp dir "outbox")))
    (unless (resolve-uid-info uid) (error "Unknown account"))
    (%world-private-directory dir uid)
    (unless (%exists-p inbox) (sb-posix:mkdir inbox #o700))
    (%world-private-directory outbox uid)
    (unless (and (zerop (sb-posix:stat-uid (sb-posix:lstat inbox)))
                 (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat inbox))))
      (error "Invalid inbox"))
    (%build-run "setfacl" (list "--set" (format nil "u::rwx,u:~D:rwx,g::---,m::rwx,o::---" uid)
                                 "--" inbox) :stage :replica)
    dir))

(defun %replica-peers ()
  (sort (loop for name in (%directory-entries (%replica-path "peers"))
              when (ignore-errors (%replica-peer name)) collect name) #'string<))

(defun %replica-cli (argv)
  (unless (zerop (sb-posix:geteuid)) (error "Replica setup requires a system administrator"))
  (%replica-boundaries (%epoch-mounts))
  (destructuring-bind (&optional op arg digest &rest extra) argv
    (when extra (error "Unexpected argument to replica"))
    (cond
      ((and (equal op "init") (%replica-id-p arg) (null digest))
       (%replica-dir *epoch-replica-root* #o711)
       (dolist (leaf '("work" "store" "jobs" "peers")) (%replica-dir (%replica-path leaf)))
       (%replica-dir (%replica-path "exchange") #o711)
       (let ((public (%replica-pair-init arg)))
         (format t "Public peer card ~A~%Verify its SHA-256 independently   ~A~%"
                 public (compute-file-sha256 public))))
      ((and (equal op "trust") arg digest)
       (format t "Paired privileged sender and recipient ~A~%" (%replica-trust arg digest)))
      ((and (equal op "exchange") arg (null digest))
       (format t "Transfer directory ~A~%" (%replica-create-exchange (parse-integer arg))))
      ((and (equal op "list") (null arg))
       (format t "Machine ~A~%Trusted peers ~{~A~^, ~}~%" (getf (%replica-own-card) :name) (%replica-peers)))
      (t (error "Expected replica init NAME | trust CARD SHA256 | exchange UID | list"))))
  0)

(defun %replica-file-name-p (name)
  (and (%slug-p name) (> (length name) 6) (%ascii-alnum-p (char name 0))
       (uiop:string-suffix-p name ".epoch")))

(defun %replica-user-archive (home digest)
  ;; Never accept an arbitrary filesystem path from the compositor.
  (when (and (%valid-session-abs-path-p home) (%reg-hex64-p digest))
    (format nil "~A/.local/share/lilac/bundles/~A.tar.zst" (string-right-trim "/" home) digest)))

(defun %replica-file-stamp (path uid)
  (%with-world-input (fd st ref path)
    (declare (ignore ref))
    (unless (and (sb-posix:s-isreg (sb-posix:stat-mode st))
                 (eql uid (sb-posix:stat-uid st)) (<= 1 (sb-posix:stat-size st) +replica-size-limit+))
      (error "Select an encrypted regular file owned by the sender"))
    (%world-file-stamp fd)))

(defun %replica-box-names (dir owner)
  (loop for name in (%directory-entries dir)
        when (and (%replica-file-name-p name) (ignore-errors (%replica-file-stamp (%rp dir name) owner)))
          collect name))

(defun %replica-record (id uid)
  (multiple-value-bind (dir receipt) (%replica-stored id uid)
    (let ((data (%btrfs-read-sexp-file (%rp dir "manifest.sexp"))))
      (list :id id :peer (getf receipt :peer) :desktop (getf data :desktop)
            :digest (getf data :digest) :source (getf data :source) :captured (getf data :captured)
            :base-created (getf data :base-created) :restore-id (getf data :restore-id)
            :home (getf data :home) :home-captured (getf data :home-captured)
            :kernel (getf data :kernel) :arch (getf data :arch)))))

(defun %replica-inventory (mounts approval uid)
  (handler-case
      (progn
        (unless (and (getf approval :available)
                     (intersection (getf approval :operations) '(:replica-export :replica-import :replica-prepare)))
          (return-from %replica-inventory
            (list :available nil :reason (or (getf approval :reason) "Transfer denied by host policy."))))
        (%replica-boundaries mounts)
        (let* ((peers (%replica-peers)) (dir (%replica-exchange uid))
               (in (%rp dir "inbox")) (out (%rp dir "outbox")))
          (unless (and peers (%exists-p in) (%exists-p out) (%build-find-program "age"))
            (return-from %replica-inventory
              (list :available nil :reason "An administrator must pair both machines and enable your exchange directory first.")))
          (list :available t :home t :peers peers :directory dir
                :inbox (%replica-box-names in uid) :outbox (%replica-box-names out 0)
                :stored (loop for id in (%directory-entries (%replica-path "store"))
                              for record = (ignore-errors (%replica-record id uid))
                              when record collect record))))
    (error (e) (list :available nil :reason (princ-to-string e)))))

(defun %replica-plan (srv provider op args state status peer)
  (let* ((uid (getf peer :uid)) (dir (%replica-exchange uid))
         (mounts (%replica-boundaries (%epoch-mounts)))
         (slot (%slot-directory (getf status :generations-root) :desktop))
         (which (getf args :peer)) (card (%replica-peer which))
         (base (list :worker nil :card card :peer which :slot slot :mounts mounts)))
    (unless (and (%exists-p dir) (%build-find-program "age") (%replica-own-card))
      (%session-error :operation-failed "Private transfer is unavailable"))
    (append
     (ecase op
       (:replica-export
        (%epoch-fields args '(:desktop :digest :peer :from :home :identity))
        (let* ((name (%world-check-id (getf args :desktop))) (digest (getf args :digest))
               (meta (getf (%world-lookup slot uid name) :metadata))
               (record (%session-user-world (%epoch-session-provider srv) uid))
               (from (getf args :from)) (current (eq from :current))
               (tag (if current (getf state :restore-id) (getf args :identity)))
               (home (getf args :home)) (stored (getf meta :replica-id))
               (archive (if stored
                            (%rp (%replica-stored stored uid) (%replica-part-name :desktop))
                            (%replica-user-archive (%session-record-home record) digest))))
          (unless (and (typep home 'boolean) (%reg-hex64-p digest)
                       (equal digest (getf meta :bundle-sha256)) (%reg-hex64-p (getf meta :tree-sha256))
                       (or (not current) (null (getf args :identity)))
                       (ignore-errors (%replica-file-stamp archive (if stored 0 uid))))
            (%session-error :operation-failed "Select a desktop with a retained verified archive"))
          (let* ((source (%epoch-require-point provider (if current (getf state :running) from) tag (not current)))
                 (created (unless current (getf (%btrfs-read-descriptor provider from) :created-at))))
            (list :desktop name :digest digest :source (if current :current source) :identity tag
                  :home home :archive archive :stored stored :base-created created :outbox (%rp dir "outbox")
                  :lines (list (format nil "Export ~A and system data to ~A" name which)
                               (format nil "Desktop SHA-256   ~A" digest)
                               (format nil "Root   ~A (~A)" source (if current "live capture" "sealed point"))
                               (if home "INCLUDE ALL HOME DIRECTORIES" "Exclude home")
                               "System files may include passwords and machine keys. Encrypt for this peer only.")))))
       (:replica-import
        (%epoch-fields args '(:file :peer))
        (let ((file (getf args :file)))
          (unless (%replica-file-name-p file) (%session-error :invalid-args "Invalid inbox file"))
          (let ((path (%rp (%rp dir "inbox") file)))
            (list :inbox path :stamp (%replica-file-stamp path uid)
                  :lines (list (format nil "Receive a private system from ~A" which)
                               (format nil "Inbox   ~A" file)
                               "Verify pinned signer and contents, then receive sealed Btrfs volumes."
                               "Trust this sender with system files. No boot or account change.")))))
       (:replica-prepare
        (%epoch-fields args '(:replica :peer :id :desktop :digest))
        (let* ((id (getf args :id)) (source (getf args :replica))
               (store (%replica-stored source uid)) (data (%replica-authenticate store card)))
          (unless (and (%replica-id-p id) (not (%btrfs-read-descriptor provider id))
                       (equal source (getf data :id))
                       (equal (getf args :desktop) (getf data :desktop))
                       (equal (getf args :digest) (getf data :digest)))
            (%session-error :operation-failed "The target exists or the requested receipt changed"))
          (%replica-boot-check data)
          (list :id id :replica source :data data
                :lines (list (format nil "Prepare ~A from ~A / ~A" id which source)
                             (format nil "Desktop   ~A" (getf data :desktop)) (getf data :digest)
                             "Install or verify the desktop. Derive a bootable OS clone."
                             "Keep local users, machine identity, mount and network settings."
                             "Do not change home, boot or login selection.")))))
     base)))

(defun %replica-start (provider operation plan peer)
  (let* ((token (%world-token)) (file (%rp (%replica-path "jobs") token))
         (tool (or (%build-find-program "unshare") (error "Missing unshare")))
         (exe (namestring sb-ext:*runtime-pathname*)))
    (unless (equal (file-namestring exe) "lilac-hostd")
      (error "Private transfer needs a packaged host daemon"))
    (%btrfs-write-sexp-atomic file
      (list :uid (getf peer :uid) :operation operation :plan plan
            :generations (btrfs-snap-generations-dir provider)))
    (let ((proc (sb-ext:run-program tool
                  (list "--mount" "--propagation" "private" "--" exe "--epoch-job" token)
                  :input nil :output nil :error nil :wait nil
                  :environment '("PATH=/usr/sbin:/usr/bin:/sbin:/bin" "HOME=/root" "LC_ALL=C"))))
      (setf (getf plan :worker) token)
      proc)))

(defun %replica-run-job (token)
  (unless (and (zerop (sb-posix:geteuid)) (%replica-id-p token)) (return-from %replica-run-job 1))
  (let* ((file (%rp (%replica-path "jobs") token)) (output (concatenate 'string file ".result"))
         (work (%rp (%replica-path "work") token)) (top (concatenate 'string work ".mnt"))
         (request (%btrfs-read-sexp-file file))
         (op (getf request :operation)) (uid (getf request :uid)) (plan (getf request :plan))
         (provider (make-btrfs-snapshot-provider :generations-dir (getf request :generations)
                                                  :btrfs-top-mount top)))
    (sb-posix:unlink file)
    (handler-case
        (unwind-protect
             (progn
               (unless (equal (getf plan :mounts) (%replica-boundaries (%epoch-mounts)))
                 (error "Mount boundaries changed during approval"))
               (sb-posix:mkdir work #o700)
               (sb-posix:mkdir top #o700)
               (let ((result (ecase op
                               (:replica-export (%replica-export provider work plan uid))
                               (:replica-import (%replica-import provider work plan uid))
                               (:replica-prepare (%replica-prepare provider work plan uid)))))
                 (%btrfs-write-sexp-atomic output (list :ok t :message result))
                 0))
          (%replica-remove-stage work)
          (when (%exists-p top) (sb-posix:rmdir top)))
      (error (e)
        (%btrfs-write-sexp-atomic output
          (list :ok nil :message (subseq (princ-to-string e) 0 (min 700 (length (princ-to-string e))))))
        1))))

(defun %replica-complete (request code)
  (let* ((file (%rp (%replica-path "jobs") (getf (%er-plan request) :worker)))
         (result (concatenate 'string file ".result"))
         (reply (ignore-errors (%btrfs-read-sexp-file result))))
    (dolist (path (list file result)) (when (%exists-p path) (sb-posix:unlink path)))
    (%epoch-finish request (if (and (eql 0 code) (getf reply :ok)) :done :failed)
                   (or (getf reply :message) "Transfer worker stopped. Inspect the inventory before retrying."))))
