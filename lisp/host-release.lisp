;;;; Signed, locally approved host releases. Use the existing Btrfs boot ledger
;;;; and the approving account's separate desktop trial ledger.
(in-package #:cl-lblm)

(defun %host-regular (root file kind)
  ;; A package or administrator may have redirected a managed directory. Do
  ;; not follow it into a shared subvolume or back into the running system.
  (let ((path root))
    (loop for (part . more) on (%split-char file #\/)
          do (setf path (format nil "~A/~A" path part))
             (let* ((st (sb-posix:lstat path)) (mode (sb-posix:stat-mode st)))
               (unless (and (= (sb-posix:geteuid) (sb-posix:stat-uid st))
                            (if more
                                (and (sb-posix:s-isdir mode) (zerop (logand mode #o022)))
                                (and (sb-posix:s-isreg mode)
                                     (= (logand mode #o7777) (%host-mode kind))
                                     (= 1 (sb-posix:stat-nlink st)))))
                 (%generation-error "Changed owner, mode or file type at /~A. Review before updating." file))))
    path))

(defun %host-diff-lines (path)
  ;; READ-LINE's second value distinguishes "text" from "text\n".
  (with-open-file (in path)
    (loop for (line partial) = (multiple-value-list (read-line in nil))
          while line collect (cons line partial))))

(defun %host-fallback-diff (stock path)
  (let* ((before (%host-diff-lines stock)) (after (%host-diff-lines path))
         (first (mismatch before after :test #'equal)))
    (when first
      (let ((suffix (loop for a in (reverse (nthcdr first before))
                          for b in (reverse (nthcdr first after)) while (equal a b) count t)))
        (with-output-to-string (out)
          (format out "@@ line ~D @@~%" (1+ first))
          (flet ((emit (prefix lines)
                   (loop for (text . partial) in (subseq lines first (- (length lines) suffix))
                         do (format out "~A~A~%" prefix text)
                            (when partial (write-line "\\ No newline at end of file" out)))))
            (emit "-" before)
            (emit "+" after)))))))

(defun %host-text-diff (stock path)
  ;; Older hardware images lack diffutils. Show the changed range on those
  ;; machines, without invoking Git or loading any repository configuration.
  (when (%build-find-program "diff")
    (multiple-value-bind (code output)
        (%reg-run "diff" (list "-u" "--label" "stock" "--label" "local" "--" stock path) :check nil)
      (when (= code 1) (return-from %host-text-diff output))))
  (%host-fallback-diff stock path))

(defun %host-stock-change (root file kind expected)
  (handler-case
      (let* ((path (%host-regular root file kind))
             (actual (compute-file-sha256 path)))
        (unless (equal expected actual)
          ;; A missing, untrusted or unreadable reference cannot authorize
          ;; changes. Report digests even when we cannot show a text diff.
          (or (when (and (not (eq kind :binary)) (<= (%build-file-size path) 262144))
                (ignore-errors
                  (let* ((ref (format nil "usr/local/share/lilac/stock/~A" (%host-leaf file)))
                         (stock (%host-regular root ref :config)))
                    (when (and (<= (%build-file-size stock) 262144)
                               (equal expected (compute-file-sha256 stock)))
                      (%host-text-diff stock path)))))
              (format nil "- ~A~%+ ~A" expected actual))))
    ;; Never read through an unsafe path. Continue checking the other files.
    ((or os-generation-error sb-posix:syscall-error) (e) (princ-to-string e))))

(defun %host-report-conflicts (changes)
  ;; Put every path first and share the preview budget across changed files.
  (let ((limit (floor 3072 (length changes))))
    (%session-error :operation-failed
                    "Local edits to ~{/~A~^, ~}. Review against /usr/local/share/lilac/stock before updating.~%~A"
                    (mapcar #'car changes)
                    (with-output-to-string (out)
                      (loop for (file . diff) in changes
                            for section = (format nil "/~A~%~A~%" file diff)
                            do (if (<= (length section) limit)
                                   (write-string section out)
                                   (progn (write-string section out :end (- limit 4))
                                          (write-line "..." out))))))))

(defun %host-check-stock (root &optional baseline)
  (when (%exists-p (format nil "~A/var/lib/pacman/db.lck" root))
    (%generation-error "Package transaction in progress"))
  (let* ((manifest (or baseline (%host-read-manifest (%host-stock root))))
         (files (getf manifest :files)))
    (unless (and (equal manifest (%host-manifest (getf manifest :id) files))
                 (equal (mapcar #'first files) (mapcar #'first *host-files*))
                 (every #'%reg-hex64-p (mapcar #'second files)))
      (%generation-error "Invalid hardware host baseline"))
    (let ((changes (loop for (file kind) in *host-files* for (nil expected) in files
                         for diff = (%host-stock-change root file kind expected)
                         when diff collect (cons file diff))))
      (when changes (%host-report-conflicts changes)))
    manifest))

(defun %host-populate (root payload manifest baseline)
  (%host-check-stock root baseline)
  (loop for (file kind) in *host-files* for path = (format nil "~A/~A" root file)
        do (sb-posix:unlink path)
           (%build-copy-file (format nil "~A/~A" payload (%host-leaf file)) path (%host-mode kind)))
  (%host-write-stock root manifest)
  (unless (equal manifest (%host-check-stock root))
    (%generation-error "Staged host did not verify")))

(defun %host-receipt (path proof)
  (unless (and (%reg-unique-plist-p proof) (eq :registry (getf proof :type))
               (eq :host (getf proof :slot)) (%world-system-keys (getf proof :registry))
               (equal (getf proof :channel) (default-registry-channel :host)))
    (%generation-error "Host releases require a system-trusted host channel"))
  (let ((verified (verify-world-bundle path proof)))
    (unless (and (eq :verified (getf verified :origin)) (getf verified :desktop)
                 (eq :host (getf verified :slot)) (eq (detect-host-arch) (getf verified :arch))
                 (check-generation-abi (getf verified :abi-requires) :entry-arch (getf verified :arch)))
      (%generation-error "Invalid or incompatible host receipt"))
    verified))

(defun %host-delivery (provider params uid function)
  ;; Never extract the caller's pathname. Authenticate the private copy first.
  (%with-world-staging (dir tree (btrfs-snap-generations-dir provider))
    (let* ((proof (getf params :proof))
           (path (%world-stage-delivery (getf params :bundle-path) dir proof uid (* 256 1024 1024)))
           (verified (%host-receipt path proof)))
      (funcall function verified path tree))))

(defun %host-desktop (slot uid pin registry)
  (let ((id (getf pin :id)))
    (multiple-value-bind (desc dir) (%world-lookup slot uid id)
      (let ((meta (getf desc :metadata)))
        (unless (and (eq :verified (getf meta :origin))
                     (equal registry (getf meta :registry))
                     (equal (getf pin :channel) (getf meta :channel))
                     (equal (getf pin :sha256) (getf meta :bundle-sha256))
                     (%reg-hex64-p (getf meta :tree-sha256))
                     (eq :read-only (%epoch-subvolume-mode dir id)))
          (%generation-error "Install the matching sealed desktop from the system registry first"))
        (%world-check-launch slot uid id)))))

(defun %host-plan (provider params state status peer)
  (%epoch-fields params '(:bundle-path :proof :desktop))
  (let* ((uid (getf peer :uid)) (pin (getf params :desktop))
         (slot (%slot-directory (getf status :generations-root) :desktop))
         (running (getf state :running)) (login (getf state :login))
         (source (%epoch-require-point provider running (getf state :restore-id) nil)))
    (unless (and running (equal running (getf state :active))
                 (equal running (getf state :known-good)) (not (getf state :trial))
                 login (equal login (getf state :desktop)) (equal login (getf status :known-good))
                 (not (getf state :desktop-trial)) (not (equal login (getf pin :id)))
                 (%epoch-volume-p (%epoch-mounts) "/var/lib/lilac"))
      (%session-error :operation-failed "Require a confirmed OS, stable login and separate generation storage"))
    (%host-delivery provider params uid
      (lambda (receipt path tree)
        (declare (ignore path tree))
        (let* ((id (format nil "os-~A" (%host-id (getf receipt :id))))
               (registry (getf receipt :registry)) (sha (getf receipt :bundle-sha256)))
          (when (%btrfs-read-descriptor provider id)
            (%generation-error "Already installed ~A. Review the existing OS pair." id))
          (when pin
            (unless (equal pin (getf receipt :desktop))
              (%generation-error "Desktop recommendation changed"))
            (%host-desktop slot uid pin registry))
          (list :id id :source source :previous running :baseline (%host-check-stock "")
                :receipt receipt :login login :desktop pin
                :lines (append
                        (list (format nil "Install ~A from ~A for all users" id registry)
                              (format nil "SHA256 ~A" sha)
                              "Replace LILAC tools, splash, stock services, policy and hooks."
                              (format nil "One boot. Fall back to ~A if health checks fail." running)
                              (format nil "Auto-confirm after core services and stable login on ~A." login))
                        (if pin
                            (list (format nil "Then try ~A for ~A on next login." (getf pin :id) (getf peer :user))
                                  (format nil "SHA256 ~A" (getf pin :sha256)))
                            (list "Keep the current desktop.")))))))))

(defun %host-install-pair (provider plan payload manifest peer)
  (let* ((id (getf plan :id)) (old (getf plan :previous))
         (pair (%btrfs-create-pair
                provider id (format nil "LILAC hardware release ~A" (getf manifest :id))
                (getf plan :source) nil
                (lambda (root)
                  (%host-populate root payload manifest (getf plan :baseline)))))
         (tag (getf (os-snapshot-metadata pair) :restore-id))
         (state (%btrfs-read-state provider))
         (receipt (getf plan :receipt)))
    (unless (and (equal old (getf state :known-good)) (equal old (getf state :active))
                 (equal old (%btrfs-running-id provider)) (not (getf state :trial))
                 (not (%exists-p "/var/lib/pacman/db.lck")))
      (%generation-error "OS or package state changed. Left ~A inactive." id))
    ;; The one-shot authorization is in the same atomic write as boot selection.
    ;; Ordinary activation, cancellation and confirmation all discard it.
    (%btrfs-activate provider id t 1
                     (list :id id :identity tag :previous old :uid (getf peer :uid)
                           :user (getf peer :user) :login (getf plan :login)
                           :registry (getf receipt :registry) :sha256 (getf receipt :bundle-sha256)
                           :desktop (getf plan :desktop)))))

(defun %host-stage (provider plan params peer)
  (%host-delivery provider params (getf peer :uid)
    (lambda (receipt path tree)
      (unless (equal receipt (getf plan :receipt)) (%generation-error "Host receipt changed"))
      (let ((manifest (%unpack-host path tree (getf receipt :id))))
        (%host-install-pair provider plan tree manifest peer)))))

(defun %host-trial-matches (trial state running tag)
  (let ((id (getf trial :id)))
    (and id tag (equal tag (getf trial :identity)) (equal running id)
         (equal id (getf state :trial)) (equal id (getf state :active))
         (eql 1 (getf state :trial-boot-attempts)) (eql 1 (getf state :max-trial-boots))
         (equal (getf trial :previous) (getf state :known-good))
         (not (equal id (getf state :known-good))))))

(defun %host-current-trial (provider)
  (when (typep provider 'btrfs-snapshot-provider)
    (let* ((state (%btrfs-read-state provider)) (trial (getf state :host-trial))
           (id (getf trial :id)))
      (when (and id (%host-trial-matches
                     trial state (%btrfs-running-id provider)
                     (getf (getf (%btrfs-read-descriptor provider id) :metadata) :restore-id)))
        trial))))

(defun %host-core-pids (services)
  (loop for name in '(:lilac-hostd :lilac-logd :dbus :seatd :udevd)
        for svc = (find name services :key #'os-service-name :test #'string-equal)
        unless (and svc (eq :running (os-service-state svc)) (os-service-pid svc))
          do (return nil)
        collect (os-service-pid svc)))

(defun %host-health-sample (srv trial)
  (let* ((sp (%epoch-session-provider srv)) (uid (getf trial :uid))
         (rec (and sp (%session-user-world sp uid))))
    (when (and rec (eq :active (%session-record-state rec))
               (equal (getf trial :user) (%session-record-user rec))
               (equal (getf trial :login) (%session-world-id rec)))
      (let ((pids (%host-core-pids (list-os-services (make-cl-init-backend :timeout-seconds 1)))))
        (when pids (list (%session-record-id rec) (%session-record-compositor-pid rec) pids))))))

(defun %host-schedule-desktop (srv slot trial pin)
  (let* ((uid (getf trial :uid)) (selection (%world-selection slot uid))
         (peer (%epoch-fresh-peer srv (list :uid uid :user (getf trial :user)))))
    (unless (%epoch-allowed srv peer :world-trial)
      (%generation-error "Desktop trials denied by the new host policy"))
    (unless (and (null (getf selection :trial))
                 (equal (getf trial :login) (getf selection :active))
                 (equal (getf trial :login) (getf selection :known-good)))
      (%generation-error "Desktop selection changed"))
    (%host-desktop slot uid pin (getf trial :registry))
    (%world-select slot uid :world-trial (getf pin :id))))

(defun %host-finish-trial (srv provider trial session)
  (let* ((pin (getf trial :desktop))
         (slot (%slot-directory (%session-world-root (%epoch-session-provider srv)) :desktop)))
    (%call-with-generation-lock slot
      (lambda ()
        (unless (equal trial (%host-current-trial provider))
          (%generation-error "Host trial was cancelled or replaced"))
        ;; Confirm once. Never retry or replay the personal selection if the
        ;; account changed its mind or its pinned archive is no longer usable.
        (provider-confirm-snapshot provider)
        (setf (%host-check srv) nil)
        (flet ((notice (text &optional selection)
                 (make-host-notice :text text :uid (getf trial :uid) :user (getf trial :user)
                                   :session session :desktop (getf selection :trial)
                                   :token (getf selection :trial-token))))
          (setf (%host-notice srv)
                (if pin
                    (handler-case
                        (notice "Host confirmed. Sign out and back in for the desktop trial."
                                (%host-schedule-desktop srv slot trial pin))
                      (error (e) (notice (format nil "Host confirmed. Desktop trial skipped. ~A" e))))
                    (notice "Host confirmed. Desktop unchanged."))))))))

(defun %host-health-tick (srv)
  ;; Only inspect the boot ledger once on normal boots. A process restart or
  ;; interrupted login restarts the full grace period. No connectivity probes.
  (let ((now (monotonic-seconds)) (check (%host-check srv)))
    (when (or (eq check :initial) (>= now (getf check :next)))
      (handler-case
          (let* ((provider (find-host-provider srv :snapshot))
                 (trial (%host-current-trial provider)))
            (cond
              ((null trial) (setf (%host-check srv) nil (%host-notice srv) nil))
              (t
               (let* ((sample (%host-health-sample srv trial))
                      (since (if (and sample (listp check) (equal trial (getf check :trial))
                                      (equal sample (getf check :sample)))
                                 (getf check :since) now)))
                 (setf (%host-check srv) (list :trial trial :next (+ now 2) :sample sample :since since)
                       (%host-notice srv) (make-host-notice
                                           :text "Waiting for core services and 20 seconds of stable login."))
                 (when (and sample (>= (- now since) 20) (not (%epoch-busy-p srv)))
                   (%host-finish-trial srv provider trial (first sample)))))))
        (error (e)
          (setf (%host-check srv) (list :next (+ now 5))
                (%host-notice srv) (make-host-notice :text (format nil "Health checks pending. ~A" e))))))))
