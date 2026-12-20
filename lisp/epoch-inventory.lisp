;;;; Epoch inventory is a read-only projection. Personal selection still lives
;;;; in the World ledger. OS selection still lives in the Btrfs provider.
(in-package #:cl-lblm)

(defparameter *epoch-helper* "/usr/local/libexec/lilac-approve")
(defparameter *epoch-replica-root* "/var/lib/lilac/replicas")
(defparameter *epoch-mountinfo* "/proc/self/mountinfo")

(defun %epoch-mounts (&optional (path *epoch-mountinfo*))
  ;; Report mount boundaries, not device paths, remote URLs or mount options.
  ;; The kernel writes escaped whitespace. Leave escapes visible as text.
  (with-open-file (stream path :if-does-not-exist nil)
    (when stream
      (loop for line = (read-line stream nil nil) while line
            for fields = (%hostd-split-whitespace line)
            for where = (fifth fields) for dev = (third fields)
            for type = (second (member "-" fields :test #'equal))
            when (and where type
                      (not (some (lambda (prefix)
                                   (or (string= prefix where)
                                       (uiop:string-prefix-p (concatenate 'string prefix "/") where)))
                                 '("/proc" "/sys" "/dev" "/run")))
                      (not (member type '("autofs" "debugfs" "cgroup2" "devpts" "securityfs" "tracefs")
                                   :test #'equal)))
              collect (list :mount where :type type :device dev
                            :subvol (and (equal type "btrfs") (string-left-trim "/" (fourth fields))))))))

(defun %epoch-mount (mounts path)
  (find path mounts :test #'equal :key (lambda (m) (getf m :mount)) :from-end t))

(defun %epoch-volume-p (mounts path)
  (let ((root (%epoch-mount mounts "/")) (vol (%epoch-mount mounts path)))
    (and (equal "btrfs" (getf root :type)) (equal "btrfs" (getf vol :type))
         (equal (getf root :device) (getf vol :device))
         (%valid-snapshot-subvol-p (getf vol :subvol))
         (not (equal (getf root :subvol) (getf vol :subvol))))))

(defun %epoch-forks (status uid)
  ;; A user owns an individual checkout, never the inventory parent. Do not
  ;; descend into the checkout on behalf of the calling uid or follow a link.
  (loop for id in (getf status :ids)
        for path = (format nil "~A/~A" (getf status :work-root) (%world-check-id id))
        when (ignore-errors (%world-check-workspace path uid) t)
          collect (list :id id :path path)))

(defun %epoch-state (provider status)
  (when (typep provider 'btrfs-snapshot-provider)
    (let ((state (%btrfs-read-state provider)))
      (list :running (getf status :os-snapshot) :restore-id (getf status :os-restore-id)
            :active (getf state :active) :known-good (getf state :known-good)
            :trial (getf state :trial) :attempts (getf state :trial-boot-attempts)
            :desktop (getf status :running) :login (getf status :active)
            :desktop-trial (getf status :trial)))))

(defun %epoch-subvolume-mode (top name)
  "Read the property on the subvolume itself. A read-only mount proves nothing about it."
  (cond
    ((null name) :missing)
    ((not (and top (%valid-snapshot-subvol-p name))) :unavailable)
    (t
     (let ((path top))
       (dolist (part (%split-char name #\/))
         (setf path (format nil "~A/~A" path part))
         (unless (ignore-errors (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path))))
           (return-from %epoch-subvolume-mode :missing)))
       (unless (%world-subvolume-p path) (return-from %epoch-subvolume-mode :missing))
       (multiple-value-bind (rc out)
           (%run-program-capture (or (%find-executable '("btrfs")) (error "Missing btrfs utility"))
                                 (list "property" "get" "-ts" path "ro"))
         (let ((value (string-trim '(#\Newline #\Space #\Tab #\Return) out)))
           (cond ((not (eql rc 0)) :unavailable)
                 ((equal value "ro=true") :read-only)
                 ((equal value "ro=false") :writable)
                 (t :unavailable))))))))

(defun %epoch-root-references (slot)
  ;; Hostd controls these namespaces. Never descend into a user's editable
  ;; fork. Return no account or private generation names to another user.
  (let ((references (make-hash-table :test #'equal)))
    (labels ((visit (directory)
               (dolist (id (%directory-entries directory))
                 (when (%slug-p id)
                   (let* ((descriptor (%read-descriptor directory id))
                          (meta (getf descriptor :metadata)) (os (getf meta :os-snapshot)))
                     (when (and (null descriptor)
                                (%exists-p (format nil "~A/~A/generation.sexp" directory id)))
                       (error "Unreadable desktop descriptor"))
                     (when (%valid-snapshot-id-p os)
                       (push (getf meta :os-restore-id) (gethash os references))))))))
      (visit slot)
      (dolist (name (%directory-entries (format nil "~A/~~users" slot)))
        (when (and (plusp (length name)) (every #'digit-char-p name))
          (visit (%world-user-directory slot (parse-integer name))))))
    references))

(defun %epoch-referenced-p (references id tag)
  ;; A legacy link without a restore identity conservatively pins its ID.
  (and references
       (some (lambda (it) (or (null it) (null tag) (equal it tag))) (gethash id references))))

(defun %epoch-protection (row references)
  (let* ((id (getf row :id)) (meta (getf row :metadata)) (tag (getf meta :restore-id)))
    (cond ((or (getf row :active-p) (getf row :trial-p) (getf row :known-good-p)
               (getf row :running-p)) "In use")
          ((getf row :pinned-p) "Pinned")
          ((not (and tag (equal (getf row :subvol) (format nil "@snapshots/~A" id))
                     (equal (getf meta :restore-subvol) (%btrfs-restore-subvol id))))
           "Baseline or unpaired")
          ((null references) "References unknown")
          ((%epoch-referenced-p references id tag) "Linked desktop")
          (t nil))))

(defun %epoch-snapshot-rows (provider status)
  (when provider
    (let ((rows (mapcar #'%os-snapshot->plist (provider-list-snapshots provider)))
          (references (ignore-errors
                        (%epoch-root-references (%slot-directory (getf status :generations-root) :desktop)))))
      (flet ((inspect-rows (top)
               (loop for row in rows
                     for restore = (getf (getf row :metadata) :restore-subvol)
                     for running = (equal (getf status :os-snapshot) (getf row :id))
                     collect (list* :running-p running
                                    :protection (if running "Running" (%epoch-protection row references))
                                    :boot-mode (%epoch-subvolume-mode top (getf row :subvol))
                                    :restore-mode (%epoch-subvolume-mode top restore) row))))
        (or (and rows (typep provider 'btrfs-snapshot-provider)
                 (ignore-errors (%with-btrfs-top provider #'inspect-rows)))
            (inspect-rows nil))))))

(defun %epoch-allowed (srv peer op &optional approval)
  (and (hostd-server-enforce-policy-p srv)
       (let ((answer (evaluate-policy (hostd-server-policy-rules srv) peer op)))
         (or (eq answer :allow) (and approval (eq answer :auth-required))))))

(defun %epoch-session-provider (srv)
  (let ((sp (find-host-provider srv :session)))
    (when (typep sp 'linux-session-provider) sp)))

(defun %epoch-status (srv uid)
  (let ((sp (%epoch-session-provider srv)))
    (%hostd-world-status srv sp (if sp (%session-world-root sp) *default-generations-root*) uid)))

(defun %epoch-approval-availability (srv peer state)
  (let* ((sp (%epoch-session-provider srv))
         (rec (and sp (%session-user-world sp (getf peer :uid))))
         (ops (loop for op in (append '(:slot-activate :slot-rollback :slot-confirm)
                                     (when (getf state :running)
                                       '(:os-create :os-activate :os-rollback :os-confirm :os-delete
                                         :host-stage :replica-export :replica-import :replica-prepare)))
                    when (%epoch-allowed srv peer op t) collect op))
         (reason
           (cond ((or (null ops) (not (%epoch-allowed srv peer :epoch-request)))
                  "System operations are denied by host policy.")
                 ((not (and (zerop (sb-posix:geteuid)) (probe-file *epoch-helper*)
                            (probe-file "/dev/tty12")))
                  "The LILAC approval console is unavailable.")
                 ((not (and rec (eq :active (%session-record-state rec))))
                  "Sign in to a managed desktop to request system operations."))))
    (list :available (null reason) :reason reason :operations ops)))

(defstruct host-notice text uid user reboot session desktop token)

(defun %host-update-for (srv peer status state session token)
  ;; A second account may have selected the very same desktop. Even the
  ;; approving account can cancel and re-queue it during the same login.
  (let ((note (%host-notice srv)))
    (when (and note
               (or (null (host-notice-uid note))
                   (and (eql (host-notice-uid note) (getf peer :uid))
                        (equal (host-notice-user note) (getf peer :user))))
               (or (null (host-notice-reboot note))
                   (equal (host-notice-reboot note) (getf state :trial)))
               (or (null (host-notice-session note))
                   (equal (host-notice-session note) session))
               (or (null (host-notice-desktop note))
                   (and token (equal (host-notice-token note) token)
                        (equal (host-notice-desktop note) (getf status :trial))
                        (equal (getf status :trial) (getf status :active))
                        (not (equal (getf status :active) (getf status :running))))))
      (host-notice-text note))))

(defun %epoch-inventory (srv peer)
  (unless (%epoch-allowed srv peer :world-status)
    (%session-error :permission-denied "World inventory denied by policy"))
  (let ((uid (getf peer :uid)))
    (multiple-value-bind (status session token) (%epoch-status srv uid)
      (let* ((mounts (%epoch-mounts))
             (snapshot (and (%epoch-allowed srv peer :os-list) (find-host-provider srv :snapshot)))
             (state (%epoch-state snapshot status))
             (approval (%epoch-approval-availability srv peer state)))
        (list :status status :forks (%epoch-forks status uid)
              :snapshots (%epoch-snapshot-rows snapshot status) :os-state state
              :volumes (remove "/" mounts :test #'equal :key (lambda (vol) (getf vol :mount)))
              :host-update (%host-update-for srv peer status state session token)
              :approval approval :replication (%replica-inventory mounts approval uid))))))
