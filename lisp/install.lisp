(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Deterministic Persistent Btrfs Installer Engine (lilac-install)
;;;
;;; Executes an install plan produced by PLAN-INSTALL with explicit argv
;;; invocations (zero /bin/sh interpolation), live mounted-disk preflight,
;;; clean unwind-protect unmounting, and initial @snapshots/os-001 baseline.
;;; ---------------------------------------------------------------------------

(defparameter *inst-search-paths* '("/usr/sbin" "/usr/bin" "/sbin" "/bin")
  "Standard system directories searched when resolving installer helper binaries.")

(defun %inst-log (stream control &rest args)
  (when stream
    (apply #'format stream control args)
    (terpri stream)
    (finish-output stream)))

(defun %inst-find-program (name)
  "Resolve program NAME to an absolute path, or NIL if not found."
  (if (and (plusp (length name)) (char= (char name 0) #\/))
      (when (%exists-p name) name)
      (loop for dir in *inst-search-paths*
            for candidate = (format nil "~A/~A" dir name)
            when (%exists-p candidate)
              do (return candidate))))

(defun %inst-run (program args &key input-string (check t) (allow-missing nil))
  "Run PROGRAM with explicit ARGS list via SB-EXT:RUN-PROGRAM (never /bin/sh).
Returns (VALUES exit-code stdout stderr). Signals INSTALL-ERROR on non-zero exit when CHECK is T."
  (let ((exe (%inst-find-program program)))
    (unless exe
      (when allow-missing
        (return-from %inst-run (values 127 "" (format nil "Program not found: ~A" program))))
      (%install-error "Required installer command not found in PATH: ~A" program))
    (let ((stdout-str "")
          (stderr-str "")
          (code 1))
      (flet ((invoke (in-stream)
               (with-output-to-string (out-s)
                 (with-output-to-string (err-s)
                   (let ((proc (sb-ext:run-program exe args
                                                   :input in-stream
                                                   :output out-s
                                                   :error err-s
                                                   :wait t)))
                     (setf code (sb-ext:process-exit-code proc)))
                   (setf stderr-str (get-output-stream-string err-s)))
                 (setf stdout-str (get-output-stream-string out-s)))))
        (if input-string
            (with-input-from-string (in-s input-string)
              (invoke in-s))
            (invoke nil)))
      (when (and check (not (zerop code)))
        (%install-error "Command failed (exit ~D): ~A~{ ~A~}~@[~%stdout: ~A~]~@[~%stderr: ~A~]"
                        code exe args
                        (when (plusp (length stdout-str)) (string-right-trim '(#\Newline #\Return) stdout-str))
                        (when (plusp (length stderr-str)) (string-right-trim '(#\Newline #\Return) stderr-str))))
      (values code stdout-str stderr-str))))

;;; ---------------------------------------------------------------------------
;;; Filesystem & block-device helpers
;;; ---------------------------------------------------------------------------

(defun %inst-trim-trailing-slash (path)
  (let ((trimmed (string-right-trim "/" path)))
    (if (zerop (length trimmed)) "/" trimmed)))

(defun %inst-join-path (base rel)
  (let ((b (%inst-trim-trailing-slash base))
        (r (string-left-trim "/" rel)))
    (cond
      ((zerop (length r)) b)
      ((string= b "/") (format nil "/~A" r))
      (t (format nil "~A/~A" b r)))))

(defun %inst-ensure-dir (path &optional mode)
  (let* ((clean (%inst-trim-trailing-slash path))
         (dir-str (if (string= clean "/") "/" (format nil "~A/" clean))))
    (ensure-directories-exist (sb-ext:parse-native-namestring dir-str))
    (when mode
      (sb-posix:chmod clean mode))
    clean))

(defun %inst-write-text-file (path content)
  (let* ((native (sb-ext:parse-native-namestring path)))
    (ensure-directories-exist native)
    (with-open-file (out native
                         :direction :output
                         :if-exists :supersede
                         :external-format :utf-8)
      (write-string content out)
      (finish-output out)
      (ignore-errors (sb-posix:fsync (sb-sys:fd-stream-fd out))))
    path))

(defun %inst-write-sexp-file (path form &key header)
  (let ((text (with-output-to-string (out)
                (when header
                  (format out "; ~A~%" header))
                (with-standard-io-syntax
                  (let ((*print-pretty* t)
                        (*print-case* :downcase)
                        (*print-circle* nil)
                        (*print-readably* nil)
                        (*package* (find-package :cl-lblm)))
                    (prin1 form out)
                    (terpri out))))))
    (%inst-write-text-file path text)))

(defun %inst-copy-file-bytes (src dst)
  "Copy regular file SRC to DST using raw byte I/O (safe on FAT32/vfat without chown/xattr failures)."
  (let ((src-path (sb-ext:parse-native-namestring src))
        (dst-path (sb-ext:parse-native-namestring dst))
        (buf (make-array 65536 :element-type '(unsigned-byte 8))))
    (ensure-directories-exist dst-path)
    (with-open-file (in src-path :direction :input :element-type '(unsigned-byte 8))
      (with-open-file (out dst-path
                           :direction :output
                           :if-exists :supersede
                           :element-type '(unsigned-byte 8))
        (loop for n = (read-sequence buf in)
              while (plusp n)
              do (write-sequence buf out :end n))
        (finish-output out)
        (ignore-errors (sb-posix:fsync (sb-sys:fd-stream-fd out)))))
    dst))

(defun %inst-block-device-p (path)
  (handler-case
      (sb-posix:s-isblk (sb-posix:stat-mode (sb-posix:stat path)))
    (error () nil)))

(defun %inst-regular-file-p (path)
  (handler-case
      (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:stat path)))
    (error () nil)))

(defun %inst-dir-p (path)
  (handler-case
      (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
    (error () nil)))

(defun %inst-wait-for-block-devices (devices &key (timeout-seconds 5.0))
  (let ((deadline (+ (get-internal-real-time)
                     (round (* timeout-seconds internal-time-units-per-second)))))
    (loop
      (when (every #'%inst-block-device-p devices)
        (return t))
      (when (>= (get-internal-real-time) deadline)
        (let ((missing (remove-if #'%inst-block-device-p devices)))
          (%install-error "Timed out waiting for partition block device(s) to appear: ~{~A~^, ~}"
                          missing)))
      (sleep 0.1))))

;;; ---------------------------------------------------------------------------
;;; Live ESP & boot artifact discovery
;;; ---------------------------------------------------------------------------

(defun %inst-strip-partition-suffix (dev)
  "Given a partition device like /dev/vda2 or /dev/nvme0n1p2, return its parent disk path."
  (when (and (stringp dev) (> (length dev) 5) (string= dev "/dev/" :end1 5))
    (let ((end (length dev)))
      (loop while (and (> end 5) (digit-char-p (char dev (1- end))))
            do (decf end))
      (when (< end (length dev))
        (cond
          ;; nvme0n1p2 / mmcblk0p2 / loop0p2
          ((and (> end 6)
                (char= (char dev (1- end)) #\p)
                (digit-char-p (char dev (- end 2))))
           (subseq dev 0 (1- end)))
          ;; vda2 / sda2
          ((alpha-char-p (char dev (1- end)))
           (subseq dev 0 end))
          (t nil))))))

(defun %inst-read-root-mount-device ()
  "Return the /dev/... source currently mounted on /, or NIL."
  (handler-case
      (with-open-file (in "/proc/mounts" :direction :input :if-does-not-exist nil)
        (when in
          (let ((found nil))
            (loop for line = (read-line in nil nil)
                  while line
                  for fields = (%split-whitespace line)
                  when (and (>= (length fields) 2)
                            (string= (second fields) "/")
                            (>= (length (first fields)) 5)
                            (string= (first fields) "/dev/" :end1 5))
                    do (setf found (first fields)))
            found)))
    (error () nil)))

(defun %inst-find-live-esp-candidates (target-disk)
  "Return a list of candidate block devices that may hold the live boot ESP,
strictly excluding TARGET-DISK and its partitions."
  (let ((candidates nil)
        (resolved-target (ignore-errors (namestring (truename target-disk)))))
    (flet ((add-candidate (dev)
             (when (and dev (%inst-block-device-p dev))
               (let ((canon (or (ignore-errors (namestring (truename dev))) dev)))
                 (unless (or (%ispec-source-on-disk-p dev target-disk)
                             (%ispec-source-on-disk-p canon target-disk)
                             (and resolved-target
                                  (%ispec-source-on-disk-p canon resolved-target))
                             (member canon candidates :test #'string=))
                   (push canon candidates))))))
      ;; 1. Partition 1 of the live root disk
      (let* ((root-dev (%inst-read-root-mount-device))
             (live-disk (and root-dev (%inst-strip-partition-suffix root-dev))))
        (when live-disk
          (add-candidate (%ispec-partition-device live-disk 1))))
      ;; 2. GPT ESP by-parttype symlinks (if udev created them)
      (dolist (guid '("c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
                      "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
        (let ((by-type (format nil "/dev/disk/by-parttype/~A" guid)))
          (when (%exists-p by-type)
            (add-candidate by-type))))
      ;; 3. Scan /sys/block for other non-virtual disks' partition 1
      (dolist (blk (%directory-entries "/sys/block"))
        (unless (or (and (>= (length blk) 4) (string= blk "loop" :end1 4))
                    (and (>= (length blk) 3) (string= blk "ram" :end1 3))
                    (and (>= (length blk) 4) (string= blk "zram" :end1 4))
                    (and (>= (length blk) 2) (string= blk "sr" :end1 2)))
          (let ((disk-path (format nil "/dev/~A" blk)))
            (add-candidate (%ispec-partition-device disk-path 1))))))
    (nreverse candidates)))

(defun %inst-parse-boot-entries (esp-dir)
  "Inspect <esp-dir>/loader/entries/*.conf to locate live vmlinuz and initrd paths."
  (let ((entries-dir (%inst-join-path esp-dir "loader/entries"))
        (vmlinuz nil)
        (lilac-initrd nil)
        (modules-initrd nil)
        (other-initrds nil))
    (when (%inst-dir-p entries-dir)
      (dolist (name (sort (copy-list (%directory-entries entries-dir)) #'string<))
        (when (and (> (length name) 5)
                   (string= ".conf" name :start2 (- (length name) 5)))
          (let ((entry-path (%inst-join-path entries-dir name)))
            (handler-case
                (with-open-file (in (sb-ext:parse-native-namestring entry-path)
                                    :direction :input :external-format :utf-8)
                  (loop for line = (read-line in nil nil)
                        while line
                        for fields = (%split-whitespace line)
                        when (>= (length fields) 2)
                          do (let* ((key (first fields))
                                    (rel (second fields))
                                    (full (%inst-join-path esp-dir rel)))
                               (when (%inst-regular-file-p full)
                                 (cond
                                   ((and (string-equal key "linux") (null vmlinuz))
                                    (setf vmlinuz full))
                                   ((string-equal key "initrd")
                                    (let ((lower (string-downcase rel)))
                                      (cond
                                        ((and (search "lilac-initrd" lower) (null lilac-initrd))
                                         (setf lilac-initrd full))
                                        ((and (search "modules" lower) (null modules-initrd))
                                         (setf modules-initrd full))
                                        (t (pushnew full other-initrds :test #'string=))))))))))
              (error () nil))))))
    (setf other-initrds (nreverse other-initrds))
    (when (and (null lilac-initrd) other-initrds)
      (setf lilac-initrd (pop other-initrds)))
    (when (and (null modules-initrd) other-initrds)
      (setf modules-initrd (pop other-initrds)))
    (values vmlinuz lilac-initrd modules-initrd)))

(defun %inst-find-in-tree (root predicate &key (max-depth 5))
  (labels ((walk (dir depth)
             (when (and (<= depth max-depth) (%inst-dir-p dir))
               (dolist (name (sort (copy-list (%directory-entries dir)) #'string<))
                 (let ((full (%inst-join-path dir name)))
                   (cond
                     ((%inst-dir-p full)
                      (let ((hit (walk full (1+ depth))))
                        (when hit (return-from walk hit))))
                     ((%inst-regular-file-p full)
                      (when (funcall predicate name full)
                        (return-from walk full)))))))))
    (walk root 0)))

(defun %inst-locate-boot-artifacts-in-esp (esp-dir kver)
  "Locate (VALUES vmlinuz lilac-initrd modules-initrd) under ESP-DIR with rootfs fallbacks."
  (multiple-value-bind (vmlinuz lilac-initrd modules-initrd)
      (%inst-parse-boot-entries esp-dir)
    ;; Recursive ESP fallbacks
    (unless lilac-initrd
      (setf lilac-initrd
            (%inst-find-in-tree
             esp-dir
             (lambda (name full)
               (declare (ignore full))
               (let ((low (string-downcase name)))
                 (or (string= low "lilac-initrd.cpio.zst")
                     (not (null (search "lilac-initrd" low)))))))))
    (unless modules-initrd
      (setf modules-initrd
            (%inst-find-in-tree
             esp-dir
             (lambda (name full)
               (let ((low (string-downcase name)))
                 (and (or (null lilac-initrd) (string/= full lilac-initrd))
                      (or (string= low "kernel-modules.initrd")
                          (and (search "modules" low)
                               (or (search ".initrd" low) (search ".img" low) (search ".zst" low)))
                          (and (search "initrd" low) (null (search "lilac-initrd" low))))))))))
    (unless vmlinuz
      (setf vmlinuz
            (%inst-find-in-tree
             esp-dir
             (lambda (name full)
               (declare (ignore full))
               (let ((low (string-downcase name)))
                 (or (string= low "vmlinuz")
                     (string= low "linux")
                     (and (>= (length low) 8) (string= low "vmlinuz-" :end1 8))))))))
    ;; Rootfs fallbacks for vmlinuz & lilac-initrd
    (unless vmlinuz
      (let ((kver-vm (format nil "/usr/lib/modules/~A/vmlinuz" kver)))
        (cond
          ((%inst-regular-file-p kver-vm) (setf vmlinuz kver-vm))
          ((%inst-regular-file-p "/boot/vmlinuz-linux") (setf vmlinuz "/boot/vmlinuz-linux"))
          (t
           (setf vmlinuz
                 (%inst-find-in-tree
                  "/usr/lib/modules"
                  (lambda (name full)
                    (declare (ignore full))
                    (string= name "vmlinuz"))
                  :max-depth 2))))))
    (unless lilac-initrd
      (cond
        ((%inst-regular-file-p "/boot/lilac-initrd.cpio.zst")
         (setf lilac-initrd "/boot/lilac-initrd.cpio.zst"))
        ((%inst-regular-file-p "/usr/local/share/lilac/lilac-initrd.cpio.zst")
         (setf lilac-initrd "/usr/local/share/lilac/lilac-initrd.cpio.zst"))))
    (values vmlinuz lilac-initrd modules-initrd)))

(defun %inst-install-bootloader-and-kernel (plan mount-root stream)
  "Install systemd-boot EFI binaries, kernel, initrds, and loader configs onto <mount-root>/efi."
  (let* ((target-efi (%inst-join-path mount-root "efi"))
         (target-disk (getf plan :disk))
         (kver (getf plan :kernel-version))
         (efi-src #+arm64 "/usr/lib/systemd/boot/efi/systemd-bootaa64.efi"
                  #-arm64 "/usr/lib/systemd/boot/efi/systemd-bootx64.efi")
         (efi-fallback-name #+arm64 "BOOTAA64.EFI"
                            #-arm64 "BOOTX64.EFI")
         (efi-systemd-name #+arm64 "systemd-bootaa64.efi"
                           #-arm64 "systemd-bootx64.efi")
         (dst-vmlinuz (%inst-join-path target-efi (format nil "lilac/~A/vmlinuz" kver)))
         (dst-initrd (%inst-join-path target-efi "lilac/lilac-initrd.cpio.zst"))
         (dst-modules (%inst-join-path target-efi (format nil "lilac/~A/kernel-modules.initrd" kver))))
    (unless (%inst-regular-file-p efi-src)
      (%install-error "systemd-boot EFI binary not found at ~A" efi-src))
    (%inst-log stream "  Copying systemd-boot from ~A..." efi-src)
    (%inst-copy-file-bytes efi-src (%inst-join-path target-efi (format nil "EFI/BOOT/~A" efi-fallback-name)))
    (%inst-copy-file-bytes efi-src (%inst-join-path target-efi (format nil "EFI/systemd/~A" efi-systemd-name)))
    ;; Locate and copy vmlinuz, lilac-initrd.cpio.zst, and kernel-modules.initrd
    (let ((copied nil))
      ;; Try live /efi first if already mounted and non-empty
      (when (and (%inst-dir-p "/efi") (%directory-entries "/efi"))
        (multiple-value-bind (vm initrd mods)
            (%inst-locate-boot-artifacts-in-esp "/efi" kver)
          (when (and vm initrd mods)
            (%inst-log stream "  Copying boot artifacts from mounted /efi...")
            (%inst-copy-file-bytes vm dst-vmlinuz)
            (%inst-copy-file-bytes initrd dst-initrd)
            (%inst-copy-file-bytes mods dst-modules)
            (setf copied t))))
      ;; Otherwise temporarily mount candidate live ESP partitions read-only
      (unless copied
        (let ((live-esp-mnt (format nil "~A-live-esp" (%inst-trim-trailing-slash mount-root)))
              (candidates (%inst-find-live-esp-candidates target-disk)))
          (dolist (cand candidates)
            (when copied (return))
            (%inst-ensure-dir live-esp-mnt #o755)
            (let ((mounted nil))
              (unwind-protect
                   (multiple-value-bind (rc _out _err)
                       (%inst-run "mount" (list "-t" "vfat" "-o" "ro" cand live-esp-mnt) :check nil)
                     (declare (ignore _out _err))
                     (when (zerop rc)
                       (setf mounted t)
                       (multiple-value-bind (vm initrd mods)
                           (%inst-locate-boot-artifacts-in-esp live-esp-mnt kver)
                         (when (and vm initrd mods)
                           (%inst-log stream "  Copying boot artifacts from live ESP ~A..." cand)
                           (%inst-copy-file-bytes vm dst-vmlinuz)
                           (%inst-copy-file-bytes initrd dst-initrd)
                           (%inst-copy-file-bytes mods dst-modules)
                           (setf copied t)))))
                (when mounted
                  (%inst-run "umount" (list live-esp-mnt) :check nil))
                (ignore-errors (sb-posix:rmdir live-esp-mnt)))))))
      (unless copied
        (%install-error "Unable to locate required live boot artifacts (vmlinuz, lilac-initrd.cpio.zst, kernel-modules.initrd) in /efi or any live ESP partition")))
    ;; Copy CPU microcode initrds (amd-ucode.img / intel-ucode.img) if planned
    (dolist (uc (getf plan :ucode-initrds))
      (let* ((src-boot (format nil "/boot/~A" uc))
             (src-efi (format nil "/efi/lilac/~A" uc))
             (src (cond ((%inst-regular-file-p src-boot) src-boot)
                        ((%inst-regular-file-p src-efi) src-efi)
                        (t nil))))
        (if src
            (progn
              (%inst-log stream "  Copying microcode ~A..." src)
              (%inst-copy-file-bytes src (%inst-join-path target-efi (format nil "lilac/~A" uc))))
            (%inst-log stream "  Warning: planned microcode ~A not found in /boot or /efi/lilac" uc))))
    ;; Write loader.conf and entries/lilac.conf
    (%inst-write-text-file (%inst-join-path target-efi "loader/loader.conf")
                           (getf plan :loader-conf))
    (%inst-write-text-file (%inst-join-path target-efi "loader/entries/lilac.conf")
                           (getf plan :boot-entry-text))
    ;; Best-effort UEFI NVRAM boot entry (fallback /EFI/BOOT/BOOTX64.EFI is always present)
    (when (and (%inst-dir-p "/sys/firmware/efi/efivars")
               (%inst-find-program "efibootmgr"))
      (let ((loader-path #+arm64 "\\EFI\\systemd\\systemd-bootaa64.efi"
                         #-arm64 "\\EFI\\systemd\\systemd-bootx64.efi"))
        (%inst-log stream "  Registering UEFI NVRAM boot entry 'LILAC OS' on ~A..." target-disk)
        (multiple-value-bind (rc _out err)
            (%inst-run "efibootmgr"
                       (list "--create" "--disk" target-disk "--part" "1"
                             "--label" "LILAC OS" "--loader" loader-path)
                       :check nil :allow-missing t)
          (declare (ignore _out))
          (unless (zerop rc)
            (%inst-log stream "  Note: efibootmgr returned exit ~D (~A); UEFI fallback path will still boot."
                       rc (string-right-trim '(#\Newline #\Return) err))))))))

;;; ---------------------------------------------------------------------------
;;; Live rootfs copy & user provisioning
;;; ---------------------------------------------------------------------------

(defun %inst-join-csv (strings)
  (with-output-to-string (out)
    (loop for (s . more) on strings
          do (write-string s out)
             (when more (write-char #\, out)))))

(defun %inst-parse-passwd-entry (passwd-path username)
  "Look up USERNAME in PASSWD-PATH. Returns (VALUES uid gid home) or (VALUES NIL NIL NIL)."
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring passwd-path)
                          :direction :input :if-does-not-exist nil
                          :external-format :utf-8)
        (when in
          (loop for line = (read-line in nil nil)
                while line
                for fields = (%split-char line #\:)
                when (and (>= (length fields) 6)
                          (string= (first fields) username))
                  do (let ((uid (ignore-errors (parse-integer (third fields))))
                           (gid (ignore-errors (parse-integer (fourth fields))))
                           (home (sixth fields)))
                       (return-from %inst-parse-passwd-entry (values uid gid home))))))
    (error () nil))
  (values nil nil nil))

(defun %inst-parse-subid-line (line)
  "Parse a 'name:start:count' line from /etc/subuid or /etc/subgid.
Returns (VALUES name start count) or (VALUES NIL NIL NIL)."
  (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) line))
         (parts (%split-char trimmed #\:)))
    (when (and (plusp (length trimmed))
               (char/= (char trimmed 0) #\#)
               (= (length parts) 3))
      (let ((start (ignore-errors (parse-integer (second parts))))
            (count (ignore-errors (parse-integer (third parts)))))
        (when (and (plusp (length (first parts)))
                   (integerp start) (>= start 0)
                   (integerp count) (> count 0))
          (values (first parts) start count))))))

(defun %inst-ensure-subid-file (path username &key (range-size 65536) (base-start 100000))
  "Ensure USERNAME has a non-overlapping subordinate ID range in PATH (/etc/subuid or /etc/subgid).
Preserves existing lines and is idempotent if USERNAME already has an entry."
  (let ((lines nil)
        (found nil)
        (next-start base-start))
    (when (%inst-regular-file-p path)
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input :external-format :utf-8)
        (loop for line = (read-line in nil nil)
              while line
              do (push line lines)
                 (multiple-value-bind (entry-name start count)
                     (%inst-parse-subid-line line)
                   (when entry-name
                     (when (string= entry-name username)
                       (setf found t))
                     (setf next-start (max next-start (+ start count))))))))
    (unless found
      (push (format nil "~A:~D:~D" username next-start range-size) lines)
      (%inst-write-text-file
       path
       (with-output-to-string (out)
         (dolist (l (nreverse lines))
           (write-line l out))))
      (ignore-errors (sb-posix:chmod path #o644)))
    (not found)))

(defun %inst-ensure-subids (mount-root username)
  "Ensure USERNAME has subordinate UID/GID ranges in target /etc/subuid and /etc/subgid."
  (let ((clean-root (%inst-trim-trailing-slash mount-root)))
    (%inst-ensure-subid-file (%inst-join-path clean-root "etc/subuid") username)
    (%inst-ensure-subid-file (%inst-join-path clean-root "etc/subgid") username)))

(defun %inst-provision-users (mount-root users stream)
  "Provision each user plist in USERS inside MOUNT-ROOT using explicit-argv tools (zero /bin/sh)."
  (let* ((clean-root (%inst-trim-trailing-slash mount-root))
         (passwd-path (%inst-join-path clean-root "etc/passwd"))
         (has-groupadd (not (null (%inst-find-program "groupadd")))))
    (dolist (user users)
      (let* ((name (getf user :name))
             (spec-uid (getf user :uid))
             (groups (getf user :groups))
             (shell (or (getf user :shell) "/bin/sh"))
             (auth (getf user :auth))
             (auth-method (getf auth :method))
             (csv-groups (when groups (%inst-join-csv groups))))
        (%inst-log stream "  Provisioning user ~A (uid ~D)..." name spec-uid)
        ;; Ensure every requested supplementary group exists in target /etc/group
        (when has-groupadd
          (dolist (grp groups)
            (%inst-run "groupadd" (list "-R" clean-root "-f" grp))))
        ;; Create or update user in target root
        (multiple-value-bind (existing-uid _existing-gid _existing-home)
            (%inst-parse-passwd-entry passwd-path name)
          (declare (ignore _existing-gid _existing-home))
          (if existing-uid
              (%inst-run "usermod"
                         (append (list "-R" clean-root "-s" shell)
                                 (when csv-groups (list "-aG" csv-groups))
                                 (list name)))
              (%inst-run "useradd"
                         (append (list "-R" clean-root "-m"
                                       "-u" (princ-to-string spec-uid)
                                       "-s" shell)
                                 (when csv-groups (list "-G" csv-groups))
                                 (list name)))))
        ;; Read resulting uid/gid from target /etc/passwd (falling back to spec :uid)
        (multiple-value-bind (pw-uid pw-gid _pw-home)
            (%inst-parse-passwd-entry passwd-path name)
          (declare (ignore _pw-home))
          (let* ((target-uid (or pw-uid spec-uid))
                 (target-gid (or pw-gid spec-uid))
                 (owner (format nil "~D:~D" target-uid target-gid))
                 (home-dir (%inst-join-path clean-root (format nil "home/~A" name))))
            (%inst-ensure-dir home-dir)
            (%inst-run "chown" (list owner home-dir))
            ;; Configure authentication method
            (case auth-method
              (:password-hash
               (let ((hash (getf auth :hash)))
                 (%inst-run "usermod" (list "-R" clean-root "-p" hash name))))
              (:ssh-keys
               (let* ((keys (getf auth :keys))
                      (ssh-dir (%inst-join-path home-dir ".ssh"))
                      (auth-keys-path (%inst-join-path ssh-dir "authorized_keys"))
                      (keys-text (with-output-to-string (out)
                                   (dolist (k keys)
                                     (write-string k out)
                                     (terpri out)))))
                 (%inst-ensure-dir ssh-dir #o700)
                 (%inst-write-text-file auth-keys-path keys-text)
                 (sb-posix:chmod auth-keys-path #o600)
                 (%inst-run "chown" (list "-R" owner ssh-dir))))
              (:dev-autologin
               (%inst-run "passwd" (list "-R" clean-root "-d" name)
                          :check nil :allow-missing t)))
            ;; Ensure rootless container subordinate UID/GID ranges exist for every provisioned user
            (%inst-ensure-subids clean-root name)))))))

(defun %inst-top-level-component (abs-path)
  (let* ((trimmed (string-left-trim "/" abs-path))
         (slash (position #\/ trimmed)))
    (if slash (subseq trimmed 0 slash) trimmed)))

(defun %inst-generate-machine-id ()
  "Return a fresh 32-lowercase-hex-character machine-id."
  (remove #\- (%ispec-generate-uuidv4)))

(defun %inst-uncomment-locale-gen (locale-gen-path locale)
  "Uncomment matching LOCALE line in LOCALE-GEN-PATH if present. Returns T if enabled."
  (when (%inst-regular-file-p locale-gen-path)
    (let ((lines nil)
          (found nil)
          (needle (string-downcase locale)))
      (with-open-file (in (sb-ext:parse-native-namestring locale-gen-path)
                          :direction :input :external-format :utf-8)
        (loop for line = (read-line in nil nil)
              while line
              do (let* ((trimmed (string-left-trim '(#\Space #\Tab) line))
                        (commented-p (and (plusp (length trimmed))
                                          (char= (char trimmed 0) #\#)))
                        (body (if commented-p
                                  (string-left-trim '(#\# #\Space #\Tab) trimmed)
                                  trimmed))
                        (tok (first (%split-whitespace body))))
                   (if (and tok (string= (string-downcase tok) needle))
                       (progn
                         (setf found t)
                         (push body lines))
                       (push line lines)))))
      (unless found
        (push (format nil "~A UTF-8" locale) lines))
      (%inst-write-text-file locale-gen-path
                             (with-output-to-string (out)
                               (dolist (l (nreverse lines))
                                 (write-line l out))))
      t)))

(defun %inst-configure-target-system (mount-root system stream &key (run-chroot-tools t))
  "Write core system identity & localization config into MOUNT-ROOT:
/etc/hostname, /etc/hosts, /etc/machine-id, /etc/localtime, /etc/adjtime,
/etc/locale.conf (+ locale-gen when non-C.UTF-8), and /etc/vconsole.conf."
  (let* ((clean-root (%inst-trim-trailing-slash mount-root))
         (hostname (or (getf system :hostname) "lilac-box"))
         (timezone (or (getf system :timezone) "UTC"))
         (locale (or (getf system :locale) "C.UTF-8"))
         (keymap (or (getf system :keymap) "us"))
         (machine-id (%inst-generate-machine-id)))
    ;; 1. /etc/hostname & /etc/hosts
    (%inst-write-text-file (%inst-join-path clean-root "etc/hostname")
                           (format nil "~A~%" hostname))
    (%inst-write-text-file
     (%inst-join-path clean-root "etc/hosts")
     (format nil "# Generated by lilac-install~%127.0.0.1~Clocalhost~%::1~Clocalhost~%127.0.1.1~C~A.localdomain ~A~%"
             #\Tab #\Tab #\Tab hostname hostname))
    ;; 2. Fresh per-install /etc/machine-id (+ /var/lib/dbus/machine-id)
    (%inst-write-text-file (%inst-join-path clean-root "etc/machine-id")
                           (format nil "~A~%" machine-id))
    (when (%inst-dir-p (%inst-join-path clean-root "var/lib/dbus"))
      (%inst-write-text-file (%inst-join-path clean-root "var/lib/dbus/machine-id")
                             (format nil "~A~%" machine-id)))
    ;; 3. Timezone symlink /etc/localtime & /etc/adjtime (UTC RTC)
    (let ((zone-target (%inst-join-path clean-root (format nil "usr/share/zoneinfo/~A" timezone)))
          (localtime-path (%inst-join-path clean-root "etc/localtime")))
      (if (%inst-regular-file-p zone-target)
          (progn
            (ignore-errors (sb-posix:unlink localtime-path))
            (sb-posix:symlink (format nil "../usr/share/zoneinfo/~A" timezone) localtime-path))
          (%inst-log stream "  Note: zoneinfo ~A not present in target; skipping /etc/localtime symlink" timezone)))
    (%inst-write-text-file (%inst-join-path clean-root "etc/adjtime")
                           (format nil "0.0 0 0.0~%0~%UTC~%"))
    ;; 4. Locale (/etc/locale.conf + /etc/locale.gen + best-effort locale-gen)
    (%inst-write-text-file (%inst-join-path clean-root "etc/locale.conf")
                           (format nil "LANG=~A~%" locale))
    (unless (or (string-equal locale "C.UTF-8") (string-equal locale "C") (string-equal locale "POSIX"))
      (let ((lgen-path (%inst-join-path clean-root "etc/locale.gen")))
        (when (%inst-uncomment-locale-gen lgen-path locale)
          (when (and run-chroot-tools
                     (%inst-regular-file-p (%inst-join-path clean-root "usr/bin/locale-gen")))
            (%inst-log stream "  Generating locale ~A inside target..." locale)
            (multiple-value-bind (rc _out err)
                (%inst-run "chroot" (list clean-root "/usr/bin/locale-gen")
                           :check nil :allow-missing t)
              (declare (ignore _out))
              (unless (zerop rc)
                (%inst-log stream "  Note: locale-gen returned exit ~D (~A)"
                           rc (string-right-trim '(#\Newline #\Return) err))))))))
    ;; 5. Console keymap (/etc/vconsole.conf)
    (%inst-write-text-file (%inst-join-path clean-root "etc/vconsole.conf")
                           (format nil "KEYMAP=~A~%" keymap))
    ;; 6. Register /usr/local/bin/glish in /etc/shells when glish is installed in target
    (let ((glish-bin (%inst-join-path clean-root "usr/local/bin/glish"))
          (shells-path (%inst-join-path clean-root "etc/shells")))
      (when (and (%inst-regular-file-p glish-bin)
                 (%inst-regular-file-p shells-path))
        (let ((existing (with-open-file (in (sb-ext:parse-native-namestring shells-path)
                                            :direction :input :external-format :utf-8)
                          (loop for line = (read-line in nil nil)
                                while line collect line))))
          (unless (member "/usr/local/bin/glish" existing :test #'string=)
            (%inst-write-text-file
             shells-path
             (with-output-to-string (out)
               (dolist (l existing) (write-line l out))
               (write-line "/usr/local/bin/glish" out)))))))
    (list :hostname hostname :timezone timezone :locale locale
          :keymap keymap :machine-id machine-id)))

(defun %inst-init-pacman-keyring (mount-root stream &key (runner #'%inst-run))
  "Best-effort pacman GPG keyring initialization inside installed target so
`doas pacman -S ...` works immediately on first boot.
Always terminates background chroot gpg-agent/dirmngr daemons via gpgconf so
the target mount can be cleanly unmounted at the end of installation."
  (let* ((clean-root (%inst-trim-trailing-slash mount-root))
         (pacman-key (%inst-join-path clean-root "usr/bin/pacman-key"))
         (gpgconf (%inst-join-path clean-root "usr/bin/gpgconf"))
         (pubring (%inst-join-path clean-root "etc/pacman.d/gnupg/pubring.gpg")))
    (when (and (%inst-regular-file-p pacman-key)
               (not (%inst-regular-file-p pubring)))
      (%inst-log stream "  Initializing pacman GPG keyring inside target...")
      (unwind-protect
           (multiple-value-bind (rc1 _o1 err1)
               (funcall runner "chroot" (list clean-root "/usr/bin/pacman-key" "--init")
                        :check nil :allow-missing t)
             (declare (ignore _o1))
             (if (zerop rc1)
                 (multiple-value-bind (rc2 _o2 err2)
                     (funcall runner "chroot" (list clean-root "/usr/bin/pacman-key" "--populate" "archlinux")
                              :check nil :allow-missing t)
                   (declare (ignore _o2))
                   (unless (zerop rc2)
                     (%inst-log stream "  Note: pacman-key --populate returned exit ~D (~A)"
                                rc2 (string-right-trim '(#\Newline #\Return) err2))))
                 (%inst-log stream "  Note: pacman-key --init returned exit ~D (~A)"
                            rc1 (string-right-trim '(#\Newline #\Return) err1))))
        ;; Shut down gpg-agent/dirmngr spawned by pacman-key inside the chroot so
        ;; they do not pin MOUNT-ROOT busy during final umount.
        (when (%inst-regular-file-p gpgconf)
          (funcall runner "chroot"
                   (list clean-root "/usr/bin/gpgconf"
                         "--homedir" "/etc/pacman.d/gnupg"
                         "--kill" "all")
                   :check nil :allow-missing t))))))

(defun %inst-copy-live-rootfs (mount-root stream)
  "Clone live / into MOUNT-ROOT without crossing mounts, preserving symlinks at /."
  (let* ((clean-root (%inst-trim-trailing-slash mount-root))
         (mount-top (%inst-top-level-component clean-root))
         (skip (remove nil (list "proc" "sys" "dev" "run" "tmp" "mnt" "efi" "lost+found" mount-top)))
         (entries (sort (copy-list (%directory-entries "/")) #'string<)))
    (dolist (name entries)
      (unless (member name skip :test #'string=)
        (let ((src (format nil "/~A" name)))
          (%inst-log stream "  Copying ~A..." src)
          (%inst-run "cp" (list "-ax" src (format nil "~A/" clean-root))))))
    ;; Clear live boot logs under /var/log/lilac so installed system starts clean
    (let ((target-lilac-logs (%inst-join-path clean-root "var/log/lilac")))
      (when (%exists-p target-lilac-logs)
        (%delete-tree target-lilac-logs))
      (%inst-ensure-dir target-lilac-logs #o755))
    ;; Ensure essential virtual/runtime mountpoint directories exist with proper modes
    (dolist (dir '("proc" "sys" "dev" "run" "mnt" "efi"))
      (%inst-ensure-dir (%inst-join-path clean-root dir) #o755))
    (%inst-ensure-dir (%inst-join-path clean-root "tmp") #o1777)))

(defun %inst-seal-desktop-seed (mount-root restore-id)
  "Move the live image's desktop into its own read-only subvolume.
Minimal images have no desktop. Older images may have no bundle manifest."
  (let* ((slot (%inst-join-path mount-root "var/lib/lilac/generations/desktop"))
         (id "gen-001")
         (seed (format nil "~A/~A" slot id))
         (installed "/var/lib/lilac/generations/desktop/gen-001"))
    (when (%exists-p seed)
      (let ((desc (%read-descriptor slot id)))
        (unless (and desc (%build-file-p (format nil "~A/generix-desktop" seed)))
          (%install-error "Incomplete desktop seed in the live image"))
        (%with-world-staging (stage tree slot)
          (%world-create-tree tree :btrfs)
          (%world-walk-tree seed :copy-to tree)
          (let* ((manifest (when (%build-file-p (format nil "~A/bundle-manifest.sexp" tree))
                             (%world-read-manifest tree :desktop id)))
                 (metadata (getf desc :metadata)))
            (when manifest
              (dolist (key '(:arch :git-revs :shims :sbcl-version :abi-requires))
                (setf (getf metadata key) (getf manifest key))))
            (setf (getf metadata :storage) :btrfs
                  (getf metadata :origin) :image
                  (getf metadata :working-dir) installed
                  (getf metadata :os-snapshot) "os-001"
                  (getf metadata :os-restore-id) restore-id
                  (getf metadata :tree-sha256) (world-tree-sha256 tree)
                  (getf desc :metadata) metadata
                  (getf desc :id) id
                  (getf desc :command) (list (format nil "~A/generix-desktop" installed)))
            (%write-data-file (format nil "~A/generation.sexp" tree) desc))
          ;; Only the target copy is replaced. The live image remains intact.
          (sb-posix:rename seed (format nil "~A/original" stage))
          (handler-case (%world-publish-sealed tree seed :btrfs)
            (error (cause)
              (unless (%exists-p seed)
                (sb-posix:rename (format nil "~A/original" stage) seed))
              (error cause))))
        id))))

;;; ---------------------------------------------------------------------------
;;; Plan execution engine
;;; ---------------------------------------------------------------------------

(defun %inst-validate-plan-plist (plan)
  (unless (and (listp plan) (%proper-list-p plan) (%plist-p plan))
    (%install-error "Invalid install plan: expected a plan plist from PLAN-INSTALL"))
  (dolist (key '(:spec :disk :esp-dev :root-dev :esp-partuuid :root-partuuid
                 :kernel-version :sfdisk-script :fstab-text :loader-conf
                 :boot-entry-text :subvolumes))
    (unless (getf plan key)
      (%install-error "Install plan is missing required key ~S" key)))
  plan)

(defun apply-install-plan (plan &key (dry-run nil) (stream *standard-output*)
                                     (mount-root "/mnt/lilac-install"))
  "Execute an install PLAN produced by PLAN-INSTALL.
When DRY-RUN is T, renders the plan and returns (:OK T :DRY-RUN T) with zero disk writes.
Otherwise partitions, formats, creates btrfs subvolumes, clones the live rootfs,
installs systemd-boot + kernel + initrds, creates @snapshots/os-001, and unmounts cleanly."
  (%inst-validate-plan-plist plan)
  (when dry-run
    (render-install-plan plan stream)
    (return-from apply-install-plan (list :ok t :dry-run t :disk (getf plan :disk))))
  (let* ((spec (getf plan :spec))
         (disk (getf plan :disk))
         (esp-dev (getf plan :esp-dev))
         (root-dev (getf plan :root-dev))
         (esp-partuuid (getf plan :esp-partuuid))
         (root-partuuid (getf plan :root-partuuid))
         (kver (getf plan :kernel-version))
         (storage (getf spec :storage))
         (system (getf spec :system))
         (mount-options (getf storage :mount-options))
         (subvolumes (%ispec-sort-subvolumes (getf plan :subvolumes)))
         (root-subvol (getf (find "/" subvolumes :key (lambda (s) (getf s :mount)) :test #'string=)
                            :name))
         (profile (getf system :profile))
         (users (getf spec :users))
         (network (getf spec :network))
         (clean-mount-root (%inst-trim-trailing-slash mount-root))
         (top-dir (format nil "~A-btrfs-top" clean-mount-root))
         (baseline-id (%world-token))
         (mounted-stack nil))
    (flet ((do-mount (fstype options source target)
             (%inst-ensure-dir target #o755)
             (%inst-run "mount" (list "-t" fstype "-o" options source target))
             (push target mounted-stack))
           (do-umount (target &key (check t))
             (%inst-run "umount" (list target) :check check)
             (setf mounted-stack (remove target mounted-stack :test #'string= :count 1))))
      ;; 1. Live safety preflight
      (%inst-log stream "[1/11] Running live safety preflight on ~A..." disk)
      (unless (%inst-block-device-p disk)
        (%install-error "Target disk ~A does not exist or is not a block device" disk))
      (let ((live-sources (%ispec-read-proc-mount-sources))
            (resolved (ignore-errors (namestring (truename disk)))))
        (%ispec-check-disk-not-mounted disk live-sources)
        (when (and resolved (string/= resolved disk))
          (%ispec-check-disk-not-mounted resolved live-sources)))

      ;; 2. Wipe & partition
      (%inst-log stream "[2/11] Wiping and partitioning ~A with sfdisk..." disk)
      (%inst-run "sfdisk" (list "--wipe" "always" "--wipe-partitions" "always" disk)
                 :input-string (getf plan :sfdisk-script))
      (%inst-run "blockdev" (list "--rereadpt" disk) :check nil :allow-missing t)
      (%inst-run "udevadm" (list "settle" "--timeout=5") :check nil :allow-missing t)
      (%inst-wait-for-block-devices (list esp-dev root-dev) :timeout-seconds 5.0)

      ;; 3. Format ESP
      (%inst-log stream "[3/11] Formatting ESP ~A as FAT32..." esp-dev)
      (%inst-run "mkfs.fat" (list "-F" "32" "-n" "ESP" esp-dev))

      ;; 4. Format root as btrfs
      (%inst-log stream "[4/11] Formatting root ~A as btrfs..." root-dev)
      (%inst-run "mkfs.btrfs" (list "-f" "-L" "lilac-root" root-dev))

      (unwind-protect
           (progn
             ;; 5. Create btrfs subvolumes + @snapshots
             (%inst-log stream "[5/11] Creating btrfs subvolumes...")
             (do-mount "btrfs" "subvolid=5" root-dev top-dir)
             (dolist (sub subvolumes)
               (%inst-run "btrfs" (list "subvolume" "create"
                                        (%inst-join-path top-dir (getf sub :name)))))
             (%inst-run "btrfs" (list "subvolume" "create"
                                      (%inst-join-path top-dir "@snapshots")))
             (do-umount top-dir)

             ;; 6. Mount target tree
             (%inst-log stream "[6/11] Mounting target subvolumes and ESP under ~A..." clean-mount-root)
             (do-mount "btrfs" (format nil "subvol=~A,~A" root-subvol mount-options)
                       root-dev clean-mount-root)
             (dolist (sub subvolumes)
               (let ((mnt (getf sub :mount)))
                 (unless (string= mnt "/")
                   (do-mount "btrfs" (format nil "subvol=~A,~A" (getf sub :name) mount-options)
                             root-dev (%inst-join-path clean-mount-root mnt)))))
             (do-mount "vfat" "umask=0077,noatime"
                       esp-dev (%inst-join-path clean-mount-root "efi"))

             ;; 7. Copy live rootfs
             (%inst-log stream "[7/11] Cloning live rootfs into ~A..." clean-mount-root)
             (%inst-copy-live-rootfs clean-mount-root stream)

             ;; 8. Write target config files, provision users, and initialize OS generation ledger
             (%inst-log stream "[8/11] Writing target configuration, provisioning users, and initializing OS generation ledger...")
             (%inst-configure-target-system clean-mount-root system stream)
             (%inst-write-text-file (%inst-join-path clean-mount-root "etc/fstab")
                                    (getf plan :fstab-text))
             (%inst-write-sexp-file (%inst-join-path clean-mount-root "etc/lilac/install-spec.sexp")
                                    spec
                                    :header "Generated by lilac-install")
             (%inst-write-sexp-file (%inst-join-path clean-mount-root "etc/lilac/network.sexp")
                                    network
                                    :header "Generated by lilac-install")
             (%inst-provision-users clean-mount-root users stream)
             (%inst-init-pacman-keyring clean-mount-root stream)
             (%inst-write-sexp-file (%inst-join-path clean-mount-root "var/lib/lilac/os-generations/os-001/generation.sexp")
                                    (list :id "os-001"
                                          :subvol root-subvol
                                          :description "Initial LILAC OS installation"
                                          :created-at (get-universal-time)
                                          :pinned nil
                                          :metadata (list :profile profile
                                                          :restore-subvol "@snapshots/os-001"
                                                          :restore-id baseline-id
                                                          :desktop-generation
                                                          (%inst-seal-desktop-seed clean-mount-root baseline-id))))
             (%inst-write-sexp-file (%inst-join-path clean-mount-root "var/lib/lilac/os-generations/state.sexp")
                                    (list :slot :os
                                          :active "os-001"
                                          :known-good "os-001"
                                          :trial nil
                                          :trial-boot-attempts 0
                                          :max-trial-boots 2
                                          :unhealthy nil
                                          :last-rollback nil))

             ;; 9. Install bootloader + kernel + initrds onto ESP
             (%inst-log stream "[9/11] Installing systemd-boot, kernel (~A), and initrds on ESP..." kver)
             (%inst-install-bootloader-and-kernel plan clean-mount-root stream)

             ;; 10. Create read-only baseline snapshot @snapshots/os-001
             (%inst-log stream "[10/11] Creating read-only baseline snapshot @snapshots/os-001...")
             (%inst-run "sync" nil)
             (do-mount "btrfs" "subvolid=5" root-dev top-dir)
             (%inst-run "btrfs" (list "subvolume" "snapshot" "-r"
                                      (%inst-join-path top-dir root-subvol)
                                      (%inst-join-path top-dir "@snapshots/os-001")))
             (do-umount top-dir)

             ;; 11. Sync and cleanly unmount target tree in reverse order
             (%inst-log stream "[11/11] Syncing and unmounting target filesystems...")
             (%inst-run "sync" nil)
             (loop while mounted-stack
                   do (do-umount (first mounted-stack) :check t)))
        ;; Guaranteed cleanup on error or normal exit
        (when mounted-stack
          (%inst-run "sync" nil :check nil :allow-missing t)
          (dolist (mnt (copy-list mounted-stack))
            (do-umount mnt :check nil)))
        (ignore-errors (sb-posix:rmdir top-dir))))

    (list :ok t
          :dry-run nil
          :disk disk
          :esp-dev esp-dev
          :root-dev root-dev
          :esp-partuuid esp-partuuid
          :root-partuuid root-partuuid
          :kernel-version kver
          :baseline-snapshot "@snapshots/os-001")))

;;; ---------------------------------------------------------------------------
;;; Standalone CLI entrypoint (lilac-install)
;;; ---------------------------------------------------------------------------

(defun %inst-print-usage (stream)
  (format stream "Usage: lilac-install <mode> [options]~%~%")
  (format stream "Modes:~%")
  (format stream "  --print-default-spec [--disk DEV] [--hostname NAME] [--profile minimal|desktop|hardware|headless]~%")
  (format stream "      Print a valid v1 pure-data install-spec.sexp to stdout.~%~%")
  (format stream "  --plan <spec-file>~%")
  (format stream "      Validate <spec-file>, compute and print the install plan (no disk writes).~%~%")
  (format stream "  --apply <spec-file> --yes-wipe-target [--mount-root DIR]~%")
  (format stream "      Validate, plan, and apply the install to the target disk.~%")
  (format stream "      Requires explicit --yes-wipe-target confirmation flag.~%~%")
  (format stream "  -h, --help~%")
  (format stream "      Show this help message.~%"))

(defun %inst-parse-profile-arg (raw)
  (let ((clean (string-downcase (string-left-trim ":" raw))))
    (cond
      ((string= clean "minimal") :minimal)
      ((string= clean "desktop") :desktop)
      ((string= clean "hardware") :hardware)
      ((string= clean "headless") :headless)
      (t nil))))

(defun %inst-parse-cli-args (argv)
  (let ((mode nil)
        (spec-file nil)
        (disk "/dev/vdb")
        (hostname "lilac-box")
        (profile :minimal)
        (yes-wipe nil)
        (mount-root "/mnt/lilac-install")
        (tail argv))
    (when (null tail)
      (return-from %inst-parse-cli-args (list :mode :help)))
    (loop while tail do
      (let ((tok (pop tail)))
        (cond
          ((or (string= tok "-h") (string= tok "--help"))
           (return-from %inst-parse-cli-args (list :mode :help)))
          ((string= tok "--print-default-spec")
           (when mode
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Multiple modes specified")))
           (setf mode :print-default-spec))
          ((string= tok "--plan")
           (when mode
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Multiple modes specified")))
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing <spec-file> after --plan")))
           (setf mode :plan
                 spec-file (pop tail)))
          ((string= tok "--apply")
           (when mode
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Multiple modes specified")))
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing <spec-file> after --apply")))
           (setf mode :apply
                 spec-file (pop tail)))
          ((string= tok "--yes-wipe-target")
           (setf yes-wipe t))
          ((string= tok "--disk")
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing value after --disk")))
           (setf disk (pop tail)))
          ((string= tok "--hostname")
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing value after --hostname")))
           (setf hostname (pop tail)))
          ((string= tok "--profile")
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing value after --profile")))
           (let* ((raw (pop tail))
                  (parsed (%inst-parse-profile-arg raw)))
             (unless parsed
               (return-from %inst-parse-cli-args
                 (list :mode :error :error (format nil "Invalid --profile ~S (expected minimal, desktop, hardware, or headless)" raw))))
             (setf profile parsed)))
          ((string= tok "--mount-root")
           (unless tail
             (return-from %inst-parse-cli-args
               (list :mode :error :error "Missing value after --mount-root")))
           (setf mount-root (pop tail)))
          (t
           (return-from %inst-parse-cli-args
             (list :mode :error :error (format nil "Unknown option or argument: ~A" tok)))))))
    (unless mode
      (return-from %inst-parse-cli-args
        (list :mode :error :error "No mode specified (expected --print-default-spec, --plan, or --apply)")))
    (list :mode mode
          :spec-file spec-file
          :disk disk
          :hostname hostname
          :profile profile
          :yes-wipe yes-wipe
          :mount-root mount-root)))

(defun lilac-install-cli-main ()
  "Executable toplevel for build/lilac-install."
  (sb-ext:disable-debugger)
  (let* ((parsed (%inst-parse-cli-args (rest sb-ext:*posix-argv*)))
         (mode (getf parsed :mode)))
    (case mode
      (:help
       (%inst-print-usage *standard-output*)
       (finish-output *standard-output*)
       (sb-ext:exit :code 0))
      (:error
       (format *error-output* "lilac-install: ~A~%Run 'lilac-install --help' for usage.~%"
               (getf parsed :error))
       (finish-output *error-output*)
       (sb-ext:exit :code 2))
      (:print-default-spec
       (handler-case
           (let ((spec (validate-install-spec
                        (default-install-spec :disk (getf parsed :disk)
                                              :hostname (getf parsed :hostname)
                                              :profile (getf parsed :profile)))))
             (with-standard-io-syntax
               (let ((*print-pretty* t)
                     (*print-case* :downcase)
                     (*print-circle* nil)
                     (*print-readably* nil)
                     (*package* (find-package :cl-lblm)))
                 (prin1 spec *standard-output*)
                 (terpri *standard-output*)))
             (finish-output *standard-output*)
             (sb-ext:exit :code 0))
         (error (c)
           (format *error-output* "lilac-install: ~A~%" c)
           (finish-output *error-output*)
           (sb-ext:exit :code 1))))
      (:plan
       (handler-case
           (let* ((spec (read-install-spec (getf parsed :spec-file)))
                  (plan (plan-install spec)))
             (render-install-plan plan *standard-output*)
             (finish-output *standard-output*)
             (sb-ext:exit :code 0))
         (error (c)
           (format *error-output* "lilac-install: ~A~%" c)
           (finish-output *error-output*)
           (sb-ext:exit :code 1))))
      (:apply
       (unless (getf parsed :yes-wipe)
         (format *error-output*
                 "lilac-install: refusing --apply without explicit --yes-wipe-target flag.~%Pass --yes-wipe-target to confirm wiping the target disk.~%")
         (finish-output *error-output*)
         (sb-ext:exit :code 2))
       (handler-case
           (let* ((spec (read-install-spec (getf parsed :spec-file)))
                  (plan (plan-install spec)))
             (render-install-plan plan *standard-output*)
             (let ((result (apply-install-plan plan
                                               :dry-run nil
                                               :stream *standard-output*
                                               :mount-root (getf parsed :mount-root))))
               (format *standard-output* "~%Install complete: ~A (root PARTUUID=~A, baseline=~A)~%"
                       (getf result :disk)
                       (getf result :root-partuuid)
                       (getf result :baseline-snapshot))
               (finish-output *standard-output*)
               (sb-ext:exit :code 0)))
         (error (c)
           (format *error-output* "lilac-install: ~A~%" c)
           (finish-output *error-output*)
           (sb-ext:exit :code 1)))))))
