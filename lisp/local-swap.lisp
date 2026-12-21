;;;; One opt-in swap area on the generation volume. Neither the file nor the
;;;; decision to use it belongs to a particular writable OS clone.
(in-package #:cl-lblm)

(defun %local-swap-active-p (file &optional (table "/proc/swaps"))
  (with-open-file (in table)
    (loop for line = (read-line in nil) while line
          for fields = (%hostd-split-whitespace line)
          thereis (and (equal file (first fields)) (equal "file" (second fields))))))

(defun %local-swap-volume-p (mounts dir)
  ;; No intervening mount, including a bind mount over just the file or marker.
  (let ((prefix (concatenate 'string dir "/")))
    (and (%epoch-volume-p mounts "/var/lib/lilac")
         (loop for mount in mounts for at = (getf mount :mount)
               never (or (equal dir at) (uiop:string-prefix-p prefix at))))))

(defun %local-swap-directory ()
  "Return the trusted private subvolume, or NIL on an unconfigured system."
  (let ((dir "/var/lib/lilac/local-swap"))
    (dolist (path '("/" "/var" "/var/lib" "/var/lib/lilac"))
      (unless (%exists-p path) (return-from %local-swap-directory nil))
      (let* ((st (sb-posix:lstat path)) (mode (sb-posix:stat-mode st)))
        (unless (and (sb-posix:s-isdir mode) (zerop (sb-posix:stat-uid st))
                     (zerop (logand mode #o022)))
          (error "Unsafe local swap directory ~A" path))))
    (when (%exists-p dir)
      (let* ((st (sb-posix:lstat dir)) (mode (sb-posix:stat-mode st)))
        ;; A nested Btrfs subvolume root has inode 256.
        (unless (and (sb-posix:s-isdir mode) (zerop (sb-posix:stat-uid st))
                     (= #o700 (logand mode #o7777)) (= 256 (sb-posix:stat-ino st))
                     (%local-swap-volume-p (%epoch-mounts) dir))
          (error "Expected a private swap subvolume on the separate LILAC volume")))
      dir)))

(defun %local-swap-check-file (st path)
  (unless (and (sb-posix:s-isreg (sb-posix:stat-mode st))
               (= #o600 (logand #o7777 (sb-posix:stat-mode st)))
               (= 1 (sb-posix:stat-nlink st))
               (= (sb-posix:geteuid) (sb-posix:stat-uid st)))
    (error "Expected a private, single-link regular file at ~A" path)))

;; Ask Linux to validate the header and extents. Never run mkswap, repair
;; a header, select another device or force a live swap area offline.
(sb-alien:define-alien-routine ("swapon" %swapon) sb-alien:int
  (path sb-alien:c-string) (flags sb-alien:int))

(defun %local-swap-activate (ref)
  (unless (zerop (%swapon ref 0))
    (error "Cannot activate local swap: ~A" (sb-int:strerror (sb-alien:get-errno)))))

(defun %local-swap-apply (dir action &key (active-p #'%local-swap-active-p)
                                         (activate #'%local-swap-activate))
  "Run with the private directory locked. Publish intent only after kernel acceptance."
  (let* ((marker (format nil "~A/boot-enabled" dir))
         (file (format nil "~A/swapfile" dir))
         (enabled (%exists-p marker))
         (active (funcall active-p file)))
    (when enabled
      (let ((st (sb-posix:lstat marker)))
        (%local-swap-check-file st marker)
        (unless (zerop (sb-posix:stat-size st))
          (error "Unrecognized local swap marker ~A" marker))))
    (ecase action
      (:status)
      (:disable
       (when enabled
         (sb-posix:unlink marker)
         (%generation-sync-directory dir)
         (setf enabled nil)))
      ((:enable :activate)
       (when (or enabled (eq action :enable))
         (%with-world-input (fd st ref file)
           (%local-swap-check-file st file)
           (unless active
             (funcall activate ref)
             (unless (setf active (funcall active-p file))
               (error "Local swap did not appear in /proc/swaps"))))
         (unless enabled
           (let ((fd (sb-posix:open marker (logior sb-posix:o-creat sb-posix:o-excl
                                                    sb-posix:o-wronly sb-posix:o-nofollow) #o600)))
             (unwind-protect (sb-posix:fsync fd) (sb-posix:close fd)))
           (%generation-sync-directory dir)
           (setf enabled t)))))
    (list :active active :enabled enabled)))

(defun %local-swap (action)
  "Local administrative operation only. No peer-supplied paths or socket authority."
  (unless (zerop (sb-posix:geteuid)) (error "Local swap requires administrator access"))
  (let ((dir (%local-swap-directory)))
    (cond (dir (%call-with-generation-lock dir (lambda () (%local-swap-apply dir action))))
          ((eq action :enable) (error "Provision /var/lib/lilac/local-swap/swapfile first"))
          (t (list :active nil :enabled nil)))))
