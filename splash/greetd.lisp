(in-package #:lilac-splash)

;;;; greetd-ipc(7). Only the flat string objects in the reply grammar are
;;;; accepted. No Lisp reader, substring tests for success or unbounded frames.
(defun parse-reply (s)
  (let ((i 0) (fields nil))
    (labels ((peek () (when (< i (length s)) (char s i)))
             (take () (prog1 (or (peek) (error "Truncated reply")) (incf i)))
             (space-skip () (loop while (member (peek) '(#\Space #\Newline #\Tab #\Return))
                                  do (incf i)))
             (expect (c) (space-skip) (unless (char= c (take)) (error "Bad JSON")))
             (escape ()
               (let ((c (take)))
                 (case c
                   ((#\\ #\/ #\") c)
                   (#\n #\Newline) (#\t #\Tab) (#\b #\Backspace) (#\f #\Page) (#\r #\Return)
                   (#\u (let ((n 0))
                          (dotimes (j 4)
                            (setf n (+ (* 16 n) (or (digit-char-p (take) 16)
                                                    (error "Invalid JSON hex")))))
                          (if (<= #xd800 n #xdfff) #\? (code-char n))))
                   (t (error "Bad JSON escape")))))
             (quoted ()
               (expect #\")
               (with-output-to-string (out)
                 (loop for c = (take) until (char= c #\") do
                   (when (< (char-code c) 32) (error "Control character"))
                   (write-char (if (char= c #\\) (escape) c) out)))))
      (expect #\{)
      (loop repeat 16 for key = (quoted) do
        (when (assoc key fields :test #'equal) (error "Duplicate key"))
        (expect #\:)
        (push (cons key (quoted)) fields)
        (space-skip)
        (when (eql #\} (peek)) (return))
        (expect #\,))
      (expect #\})
      (space-skip)
      (unless (= i (length s)) (error "Trailing JSON"))
      (flet ((field (key) (cdr (assoc key fields :test #'equal))))
        (values (field "type") (field "auth_message_type") (field "auth_message"))))))

(defun header-shift (i)
  (* 8 #+little-endian i #-little-endian (- 3 i)))

(defun read-exact (socket size)
  (let ((v (make-array size :element-type '(unsigned-byte 8)))
        (fd (sb-bsd-sockets:socket-file-descriptor socket)))
    (sb-sys:with-pinned-objects (v)
      (loop for start = 0 then (+ start n) while (< start size)
            for n = (sb-posix:read fd (sb-sys:sap+ (sb-sys:vector-sap v) start) (- size start))
            when (zerop n) do (error "Short greetd frame")))
    v))

(defun receive-json (socket)
  (let* ((hdr (read-exact socket 4))
         (size (loop for i below 4 sum (ash (aref hdr i) (header-shift i)))))
    (unless (<= 1 size 65536) (error "Bad greetd frame length"))
    (sb-ext:octets-to-string (read-exact socket size) :external-format :utf-8)))

(defun send-json (socket json)
  ;; Four ASCII placeholders reserve the header in the same erasable vector.
  (let ((v (sb-ext:string-to-octets json :external-format :utf-8)))
    (unwind-protect
         (progn
           (dotimes (i 4)
             (setf (aref v i) (ldb (byte 8 (header-shift i)) (- (length v) 4))))
           (loop with left = (length v) while (plusp left)
                 for n = (sb-bsd-sockets:socket-send socket v left :nosignal t)
                 do (unless (and n (plusp n)) (error "Short greetd write"))
                    (decf left n)
                    (when (plusp left) (replace v v :start2 n :end2 (+ n left)))))
      (fill v 0))))

(defun exchange (socket type &optional value)
  (let ((json (make-array 8192 :element-type 'character :fill-pointer 0)))
    (labels ((put (c) (unless (vector-push c json) (error "greetd request too long")))
             (text (str) (map nil #'put str))
             (quoted (str)
               (put #\")
               (loop for c across str do
                 (when (< (char-code c) 32) (error "Invalid input character"))
                 (when (find c "\"\\") (put #\\))
                 (put c))
               (put #\")))
      (unwind-protect
           (progn
             (text "    {\"type\":")
             (quoted type)
             (cond ((equal type "create_session") (text ",\"username\":") (quoted value))
                   ((equal type "start_session")
                    (text ",\"env\":[],\"cmd\":[")
                    (loop for (v . more) on value do (quoted v) (when more (put #\,)))
                    (put #\]))
                   (value (text ",\"response\":") (quoted value)))
             (put #\})
             (send-json socket json))
        (wipe json))
      (parse-reply (receive-json socket)))))

(defstruct conversation socket (prompts 0))

(defun disconnect (c &key cancel)
  (let ((socket (conversation-socket c)))
    (when socket
      (setf (conversation-socket c) nil)
      (unwind-protect
           (when cancel
             (handler-case (sb-ext:with-timeout 0.25 (exchange socket "cancel_session"))
               (sb-ext:timeout () nil) (error () nil)))
        (sb-bsd-sockets:socket-close socket)))))

(defun greetd-step (c path user secret command &key answer)
  "One worker turn. A follow-up prompt returns to the UI on the same socket.
Only the first secret prompt can consume the password already entered."
  (let ((keep nil) (started nil) (used answer))
    (unwind-protect
         (sb-ext:with-timeout 20
           (unless answer
             (setf (conversation-socket c) (make-instance 'sb-bsd-sockets:local-socket :type :stream))
             (sb-bsd-sockets:socket-connect (conversation-socket c) path))
           (let ((socket (conversation-socket c)))
             (multiple-value-bind (type kind message)
                 (if answer (exchange socket "post_auth_message_response" secret)
                     (exchange socket "create_session" user))
               (loop
                 (cond
                   ((equal type "success")
                    (unless (equal "success" (exchange socket "start_session" command))
                      (return :failed))
                    (setf started t)
                    (return :started))
                   ((or (not (equal type "auth_message"))
                        (> (incf (conversation-prompts c)) 32))
                    (return :failed))
                   ((member kind '("info" "error") :test #'equal)
                    (multiple-value-setq (type kind message)
                      (exchange socket "post_auth_message_response")))
                   ((and (equal kind "secret") (not used))
                    (setf used t)
                    (multiple-value-setq (type kind message)
                      (exchange socket "post_auth_message_response" secret)))
                   ((member kind '("secret" "visible") :test #'equal)
                    (setf keep t)
                    (return (list :prompt (or message "PAM response") (equal kind "visible"))))
                   (t (return :failed)))))))
      (unless keep (disconnect c :cancel (not started))))))
