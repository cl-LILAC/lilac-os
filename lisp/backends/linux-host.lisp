(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Read-Only Unprivileged Linux Host Backend
;;; Runs today on any standard Linux distro (/proc, /sys) without cl-init.
;;; ---------------------------------------------------------------------------

(defclass linux-host-backend (os-backend)
  ()
  (:default-initargs :name :linux-host)
  (:documentation "Unprivileged backend reading live Linux /proc and /sys state."))

(defun make-linux-host-backend ()
  (make-instance 'linux-host-backend))

(defmethod backend-capabilities ((backend linux-host-backend))
  '(:mounts :network-links :read-only))

(defun %split-whitespace (line)
  (let ((len (length line))
        (i 0)
        (parts '()))
    (loop while (< i len) do
      (loop while (and (< i len) (member (char line i) '(#\Space #\Tab))) do (incf i))
      (let ((start i))
        (loop while (and (< i len) (not (member (char line i) '(#\Space #\Tab)))) do (incf i))
        (when (> i start)
          (push (subseq line start i) parts))))
    (nreverse parts)))

(defun %read-trimmed-file (path)
  (when (probe-file path)
    (handler-case
        (with-open-file (in path :direction :input :if-does-not-exist nil)
          (when in
            (let ((line (read-line in nil nil)))
              (when line
                (string-trim '(#\Space #\Tab #\Newline #\Return) line)))))
      (error () nil))))

(defmethod list-os-mounts ((backend linux-host-backend))
  (let ((mounts '()))
    (with-open-file (in "/proc/mounts" :direction :input :if-does-not-exist nil)
      (when in
        (loop for line = (read-line in nil nil)
              while line
              for fields = (%split-whitespace line)
              when (>= (length fields) 4)
                do (push (make-instance 'os-mount
                                        :source (first fields)
                                        :target (second fields)
                                        :fstype (third fields)
                                        :options (fourth fields))
                         mounts))))
    (nreverse mounts)))

(defmethod list-os-network-links ((backend linux-host-backend))
  (let ((links '())
        (entries (directory #P"/sys/class/net/*")))
    (dolist (entry entries)
      (let* ((dir-str (namestring entry))
             (trimmed (string-right-trim "/" dir-str))
             (slash (position #\/ trimmed :from-end t))
             (ifname (if slash (subseq trimmed (1+ slash)) trimmed))
             (oper (%read-trimmed-file (format nil "/sys/class/net/~A/operstate" ifname)))
             (mac  (%read-trimmed-file (format nil "/sys/class/net/~A/address" ifname)))
             (mtu-s (%read-trimmed-file (format nil "/sys/class/net/~A/mtu" ifname)))
             (mtu (when mtu-s (ignore-errors (parse-integer mtu-s)))))
        (push (make-instance 'os-network-link
                             :name ifname
                             :operstate (if oper
                                            (intern (string-upcase oper) :keyword)
                                            :unknown)
                             :mac mac
                             :mtu mtu)
              links)))
    (sort links #'string< :key #'os-network-link-name)))

(defmethod list-os-services ((backend linux-host-backend))
  ;; Optional systemd D-Bus adapter can be layered in later without changing callers.
  nil)

(defmethod list-os-logs ((backend linux-host-backend) &key (limit 50) subsystem)
  (declare (ignore limit subsystem))
  nil)

(defmethod inspect-os-object ((backend linux-host-backend) kind name)
  (case kind
    (:mount (find name (list-os-mounts backend) :key #'os-mount-target :test #'string=))
    (:network-link (find name (list-os-network-links backend)
                         :key #'os-network-link-name :test #'string=))
    (otherwise nil)))
