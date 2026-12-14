(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Phase 3: Decoupled lilac-logd Client Backend (os-protocol adapter)
;;;
;;; Speaks lilac-logd's newline-delimited s-expression protocol over Unix domain
;;; sockets (/run/lilac/logd.sock) with *READ-EVAL* strictly NIL, bounded frames,
;;; and explicit deadlines. Can be used standalone or alongside cl-init-backend.
;;; ---------------------------------------------------------------------------

(defparameter *default-logd-socket-path* "/run/lilac/logd.sock")
(defparameter *default-logd-max-response-bytes* (* 2 1024 1024))

(defclass logd-backend (os-backend)
  ((socket-path        :initarg :socket-path        :reader logd-socket-path
                       :initform *default-logd-socket-path*)
   (timeout-seconds    :initarg :timeout-seconds    :reader logd-timeout-seconds
                       :initform 5.0)
   (max-response-bytes :initarg :max-response-bytes :reader logd-max-response-bytes
                       :initform *default-logd-max-response-bytes*)
   (next-id            :accessor %logd-next-id :initform 1))
  (:default-initargs :name :lilac-logd)
  (:documentation "OS backend adapter querying and submitting structured logs via lilac-logd."))

(defun make-logd-backend (&key (socket-path *default-logd-socket-path*)
                            (timeout-seconds 5.0)
                            (max-response-bytes *default-logd-max-response-bytes*))
  (check-type socket-path string)
  (check-type timeout-seconds (real (0) *))
  (check-type max-response-bytes (integer 256 *))
  (make-instance 'logd-backend
                 :socket-path socket-path
                 :timeout-seconds timeout-seconds
                 :max-response-bytes max-response-bytes))

(defmethod backend-capabilities ((backend logd-backend))
  '(:logs :structured-log-query :log-submit :persistent-logs))

(defun %logd-monotonic ()
  (/ (get-internal-real-time)
     (float internal-time-units-per-second 1.0d0)))

(defun %logd-wait-ready (sock direction deadline)
  (let ((remaining (- deadline (%logd-monotonic))))
    (and (> remaining 0.0d0)
         (sb-sys:wait-until-fd-usable
          (sb-bsd-sockets:socket-file-descriptor sock)
          direction
          remaining
          nil))))

(defun %logd-send-all (backend op sock octets deadline)
  (let ((total (length octets))
        (sent 0))
    (loop while (< sent total) do
      (when (>= (%logd-monotonic) deadline)
        (error 'os-connection-error :backend backend :operation op
                                    :type :timeout
                                    :message "Timed out sending request to lilac-logd"))
      (let* ((slice (if (zerop sent) octets (subseq octets sent)))
             (n (handler-case
                    (sb-bsd-sockets:socket-send sock slice (length slice) :nosignal t)
                  ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
                    (error 'os-connection-error :backend backend :operation op
                                                :message (princ-to-string c))))))
        (cond
          ((null n)
           (unless (%logd-wait-ready sock :output deadline)
             (error 'os-connection-error :backend backend :operation op
                                         :type :timeout
                                         :message "Timed out sending request to lilac-logd")))
          ((> n 0) (incf sent n))
          (t (error 'os-connection-error :backend backend :operation op
                                         :message "Short write to lilac-logd")))))))

(defun %logd-read-line (backend op sock deadline max-bytes)
  (let ((buf (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
        (chunk (make-array 4096 :element-type '(unsigned-byte 8)))
        (prev-len 0))
    (loop
      (let ((nl (position 10 buf :start prev-len)))
        (when nl
          (return (subseq buf 0 nl))))
      (setf prev-len (fill-pointer buf))
      (when (>= (%logd-monotonic) deadline)
        (error 'os-connection-error :backend backend :operation op
                                    :type :timeout
                                    :message "Timed out awaiting reply from lilac-logd"))
      (multiple-value-bind (_data len)
          (handler-case
              (sb-bsd-sockets:socket-receive sock chunk (length chunk))
            ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
              (error 'os-connection-error :backend backend :operation op
                                          :message (princ-to-string c))))
        (declare (ignore _data))
        (cond
          ((null len)
           (unless (%logd-wait-ready sock :input deadline)
             (error 'os-connection-error :backend backend :operation op
                                         :type :timeout
                                         :message "Timed out awaiting reply from lilac-logd")))
          ((zerop len)
           (error 'os-connection-error :backend backend :operation op
                                       :message "lilac-logd closed socket before newline"))
          (t
           (when (> (+ prev-len len) max-bytes)
             (error 'os-protocol-error :backend backend :operation op
                                       :message "lilac-logd reply exceeded max-response-bytes"))
           (dotimes (i len)
             (vector-push-extend (aref chunk i) buf))))))))

(defun %logd-parse-reply (backend op expected-id octets)
  (let ((form (handler-case
                  (let* ((str (sb-ext:octets-to-string octets :external-format :utf-8))
                         (*read-eval* nil)
                         (*package* (find-package :keyword)))
                    (multiple-value-bind (val pos) (read-from-string str)
                      (let ((tail (string-trim '(#\Space #\Tab #\Return) (subseq str pos))))
                        (when (> (length tail) 0)
                          (error "Trailing data after reply"))
                        val)))
                (error (c)
                  (error 'os-protocol-error :backend backend :operation op
                                            :message (format nil "Malformed lilac-logd reply: ~A" c))))))
    (unless (and (%plist-p form)
                 (eql (getf form :id) expected-id))
      (error 'os-protocol-error :backend backend :operation op
                                :message "Invalid lilac-logd reply envelope or mismatched :id"))
    (if (getf form :ok)
        (getf form :result)
        (let ((err (getf form :error)))
          (error 'os-remote-error
                 :backend backend
                 :operation op
                 :type (or (and (%plist-p err) (getf err :type)) :remote-error)
                 :message (or (and (%plist-p err) (stringp (getf err :message)) (getf err :message))
                              "lilac-logd rejected request")
                 :restarts nil)))))

(defun %logd-rpc (backend op &optional args)
  (let* ((id (%logd-next-id backend))
         (deadline (+ (%logd-monotonic) (logd-timeout-seconds backend)))
         (req (list :id id :op op :args args))
         (text (let ((*print-pretty* nil)
                     (*print-circle* nil)
                     (*print-readably* nil)
                     (*package* (find-package :keyword)))
                 (format nil "~S~%" req)))
         (octets (sb-ext:string-to-octets text :external-format :utf-8))
         (sock (make-instance 'sb-bsd-sockets:local-socket :type :stream)))
    (incf (%logd-next-id backend))
    (unwind-protect
         (progn
           (handler-case
               (progn
                 (setf (sb-bsd-sockets:non-blocking-mode sock) t)
                 (sb-bsd-sockets:socket-connect sock (logd-socket-path backend)))
             ((or sb-bsd-sockets:socket-error sb-posix:syscall-error) (c)
               (error 'os-connection-error :backend backend :operation op
                                           :message (princ-to-string c))))
           (%logd-send-all backend op sock octets deadline)
           (let ((line (%logd-read-line backend op sock deadline (logd-max-response-bytes backend))))
             (%logd-parse-reply backend op id line)))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defun %hydrate-logd-record (backend op plist)
  (unless (and (%plist-p plist)
               (integerp (getf plist :timestamp))
               (keywordp (getf plist :level))
               (symbolp (getf plist :subsystem))
               (stringp (getf plist :message)))
    (error 'os-protocol-error :backend backend :operation op
                              :message "Invalid log record from lilac-logd"))
  (make-instance 'os-log-record
                 :seq (getf plist :seq)
                 :source (getf plist :source)
                 :timestamp (getf plist :timestamp)
                 :level (getf plist :level)
                 :subsystem (getf plist :subsystem)
                 :message (getf plist :message)
                 :data (getf plist :data)))

(defmethod ping-os-backend ((backend logd-backend))
  (let ((res (%logd-rpc backend :ping nil)))
    (unless (and (%plist-p res) (getf res :pong))
      (error 'os-protocol-error :backend backend :operation :ping
                                :message "Invalid :ping reply from lilac-logd"))
    res))

(defmethod list-os-logs ((backend logd-backend) &key (limit 50) subsystem)
  (query-os-logs backend :limit limit :subsystem subsystem))

(defmethod query-os-logs ((backend logd-backend)
                          &key (limit 50) source min-level subsystem
                               since until contains data-key data-value after-seq)
  (let* ((args (list :limit limit
                     :source source
                     :min-level min-level
                     :subsystem subsystem
                     :since since
                     :until until
                     :contains contains
                     :data-key data-key
                     :data-value data-value
                     :after-seq after-seq))
         (rows (%logd-rpc backend :query args)))
    (unless (%proper-list-p rows)
      (error 'os-protocol-error :backend backend :operation :query
                                :message "Expected list of log records from lilac-logd"))
    (mapcar (lambda (row) (%hydrate-logd-record backend :query row)) rows)))

(defmethod submit-os-log ((backend logd-backend) level subsystem message
                          &key (source :app) data)
  (let ((row (%logd-rpc backend :append
                        (list :source source
                              :level level
                              :subsystem subsystem
                              :message (%strip-wire-newlines
                                        (if (stringp message) message (princ-to-string message)))
                              :data (%sanitize-log-value data)))))
    (%hydrate-logd-record backend :append row)))

(defmethod inspect-os-object ((backend logd-backend) kind name)
  (declare (ignore name))
  (case kind
    (:stats (%logd-rpc backend :stats nil))
    (otherwise nil)))
