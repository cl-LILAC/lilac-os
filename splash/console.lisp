(in-package #:lilac-splash)

(defvar *stop* nil)
(defparameter *enter-screen* (format nil "~C[?1049h~C[?25l~C[0m~C[2J" #\Escape #\Escape #\Escape #\Escape))
(defparameter *leave-screen* (format nil "~C[0m~C[2J~C[H~C[?25h~C[?1049l" #\Escape #\Escape #\Escape #\Escape #\Escape))

(defun tty-size ()
  ;; Linux TIOCGWINSZ (four unsigned shorts). Query on each redraw so a
  ;; framebuffer mode switch does not depend on delivery of SIGWINCH.
  (sb-alien:with-alien ((size (sb-alien:array sb-alien:unsigned-short 4)))
    (sb-posix:ioctl 1 #x5413 (sb-alien:addr size))
    (flet ((pixels (n default limit) (if (zerop n) default (min limit n))))
      (values (pixels (sb-alien:deref size 1) 80 512)
              (pixels (sb-alien:deref size 0) 24 256)))))

(defun output (str)
  (write-string str)
  (finish-output))

(defun with-terminal (p fn &optional (fd 0))
  (let ((original (sb-posix:tcgetattr fd)) (raw (sb-posix:tcgetattr fd)))
    (setf (sb-posix:termios-lflag raw)
          (logandc2 (sb-posix:termios-lflag raw)
                    (logior sb-posix:echo sb-posix:echonl sb-posix:icanon
                            sb-posix:isig sb-posix:iexten))
          (sb-posix:termios-iflag raw)
          (logandc2 (sb-posix:termios-iflag raw)
                    (logior sb-posix:icrnl sb-posix:inlcr sb-posix:igncr
                            sb-posix:ixon sb-posix:istrip))
          (aref (sb-posix:termios-cc raw) sb-posix:vmin) 1
          (aref (sb-posix:termios-cc raw) sb-posix:vtime) 0)
    (unwind-protect
         (progn
           (sb-posix:tcsetattr fd sb-posix:tcsaflush raw)
           (output *enter-screen*)
           (funcall fn))
      (wipe (panel-secret p))
      (ignore-errors (output *leave-screen*))
      (sb-posix:tcsetattr fd sb-posix:tcsaflush original))))

(defparameter *special-keys*
  '(("[A" . :up) ("[B" . :down) ("[C" . :right) ("[D" . :left)
    ("[Z" . :backtab) ("OQ" . :f2) ("[[B" . :f2) ("[12~" . :f2)
    ("[20~" . :reboot) ("[21~" . :poweroff) ("[23~" . :suspend)))

(defun input-byte (timeout)
  (when (sb-sys:wait-until-fd-usable 0 :input timeout nil)
    (sb-alien:with-alien ((c sb-alien:unsigned-char))
      (if (zerop (sb-posix:read 0 (sb-alien:addr c) 1)) :eof
          (prog1 c (setf c 0))))))

(defun escape-key ()
  (loop with seq = (make-array 12 :element-type 'character :fill-pointer 0)
        repeat 12 for c = (input-byte 0.04)
        unless (integerp c) return (when (zerop (length seq)) :esc)
        do (vector-push (code-char c) seq)
           (when (and (>= (length seq) 2) (<= 64 c 126) (/= c 91))
             (return (cdr (assoc seq *special-keys* :test #'equal))))))

(defun read-key (timeout)
  ;; Do not put passwords in a character stream's read-ahead buffer.
  (let ((c (input-byte timeout)))
    (case c
      ((nil) nil) ((:eof 3 4) :quit) (27 (escape-key))
      ((8 127) :erase) (9 :tab) ((10 13) :enter) (21 :clear)
      (otherwise
       (cond ((<= 32 c 126) (code-char c))
             ((<= #xc2 c #xf4)
              (let* ((count (cond ((< c #xe0) 1) ((< c #xf0) 2) (t 3)))
                     (value (ldb (byte (- 6 count) 0) c)))
                (dotimes (i count)
                  (let ((b (input-byte 0.1)))
                    (unless (and (integerp b) (<= #x80 b #xbf)) (return-from read-key nil))
                    (setf value (+ (ash value 6) (logand b 63)))))
                (when (and (<= (aref #(0 160 2048 65536) count) value #x10ffff)
                           (not (<= #xd800 value #xdfff)))
                  (code-char value)))))))))

(defun auth-result (mode backend conversation path user password command answer &optional profile)
  (unwind-protect
       (handler-case
           (ecase mode
             (:demo (sleep 0.65) (if (equal password "fail") :failed :started))
             (:greetd (greetd-step conversation path user password command :answer answer))
             (:native (if profile
                          (login-os-session backend user password :seat "seat0" :vt 1 :profile profile)
                          (login-os-session backend user password :seat "seat0" :vt 1 :command command))))
         (sb-ext:timeout () :unavailable)
         (os-connection-error () :unavailable)
         (error () :failed))
    (wipe password)))

(defun start-auth (p backend c path answer)
  ;; The worker owns the old buffer exclusively until it has scrubbed it.
  (let* ((secret (panel-secret p)) (user (panel-user p))
         (entry (selected p))
         (cmd (session-entry-command entry))
         (profile (session-entry-profile entry))
         (mode (panel-mode p)))
    (setf (panel-secret p) (secret-buffer)
          (panel-prompt p) nil (panel-visible p) nil)
    (set-phase p :busy)
    (sb-thread:make-thread
     (lambda () (auth-result mode backend c path user secret cmd answer profile))
     :name "LILAC login")))

(defun complete-auth (p result)
  (cond ((or (eq result :started) (typep result 'os-session))
         (set-phase p :launch))
        ((and (consp result) (eq :prompt (car result)))
         (setf (panel-prompt p) (second result) (panel-visible p) (third result)
               (panel-focus p) :password)
         (set-phase p :login))
        ((eq result :unavailable) (reject p "Login service unavailable"))
        (t (reject p "Sign-in failed. Try again."))))

(defun power-action (p backend action)
  (setf (panel-message p)
        (if (eq :demo (panel-mode p)) "Demo only / no power change"
            (handler-case
                (progn
                  (ecase action
                    ((:reboot :poweroff) (request-os-power backend action))
                    (:suspend (suspend-os backend)))
                  "Request accepted")
              (error () "Power request denied or unavailable")))))

(defun seat-in-use (backend)
  (find-if (lambda (session)
             (and (equal "seat0" (os-session-seat session))
                  (eql 1 (os-session-vt session))
                  (member (os-session-state session) '(:opening :active :locked))))
           (list-os-sessions backend)))

(defun tick-now ()
  (floor (* 20 (get-internal-real-time)) internal-time-units-per-second))

(defun console-loop (p backend path depth ascii)
  (let ((zero (tick-now)) (next-hw 100) (next-boot 0) screen worker pending
        (c (make-conversation)) (native (eq (panel-mode p) :native)))
    (unwind-protect
         (loop until *stop* for tick = (- (tick-now) zero) do
           (setf (panel-tick p) tick)
           (when (>= tick next-hw)
             (update-telemetry p)
             (setf next-hw (+ tick 100)))
           (when (and (eq :boot (panel-phase p)) (>= tick next-boot))
             (setf next-boot (+ tick (if native 5 1)))
             (if native
                 (handler-case (read-boot p (system-init-backend backend))
                   (error () (setf (panel-ready p) (probe-file "/run/seatd.sock"))))
                 (replay p))
             (update-progress p)
             (when (panel-ready p)
               (cond
                 (native
                  ;; An autologin takes priority even if F2 is held open.
                  (handler-case
                      (cond ((seat-in-use backend) (return :occupied))
                            ((and (not (panel-verbose p)) (>= tick 18))
                             (inventory p backend)
                             (set-phase p :login)))
                    (os-connection-error () nil)))
                 ((and (not (panel-verbose p)) (>= tick 80)) (set-phase p :login)))))
           (when (and worker (not (sb-thread:thread-alive-p worker)))
             (complete-auth p (sb-thread:join-thread worker :default :failed))
             (setf worker nil pending nil))
           (when (and (eq (panel-phase p) :launch) (>= (- tick (panel-since p)) 7))
             (return :launched))
           (multiple-value-bind (width height) (tty-size)
             (unless (and screen (= width (screen-width screen)) (= height (screen-height screen)))
               (setf screen (screen width height depth ascii)))
             (output (emit-diff (draw screen p)))
             (cond
               ;; No input while PAM or a newly launched session owns the seat.
               ((or worker (eq :launch (panel-phase p))) (sleep 0.05))
               (t
                (let* ((idle (and (eq :login (panel-phase p)) (> (- tick (panel-failed-at p)) 10)))
                       (key (read-key (if idle 0.2 0.05))))
                  (when (and key (or (eq key :quit) (and (>= width 44) (>= height 20))))
                    (let ((action (key-action p key)))
                      (case action
                        (:quit (return :quit))
                        (:cancel (disconnect c :cancel t) (reject p "Sign-in cancelled"))
                        ((:authenticate :answer)
                         (setf pending (panel-secret p)
                               worker (start-auth p backend c path (eq action :answer))))
                        ((:reboot :poweroff :suspend) (power-action p backend action))))))))))
      (when worker
        (when (sb-thread:thread-alive-p worker) (sb-thread:terminate-thread worker))
        (sb-thread:join-thread worker :default nil))
      (when pending (wipe pending))
      (disconnect c :cancel t))))

(defun run (mode depth ascii)
  (let* ((native (eq mode :native))
         (backend (unless (eq mode :demo)
                    (make-lilac-system-backend
                     :init-backend (make-cl-init-backend :timeout-seconds 0.5))))
         (path (uiop:getenv "GREETD_SOCK")) (first t))
    (when (and (eq mode :greetd) (or (null path) (zerop (length path))))
      (error "--greeter requires GREETD_SOCK"))
    (unless (ignore-errors (sb-posix:tcgetattr 0) (sb-posix:tcgetattr 1))
      (error "This greeter needs an interactive terminal"))
    (dolist (signal (list sb-posix:sigterm sb-posix:sighup sb-posix:sigint))
      (sb-sys:enable-interrupt signal (lambda (&rest args) (declare (ignore args)) (setf *stop* t))))
    (loop until *stop* do
      ;; Keep the terminal completely released throughout a desktop session.
      (when native
        (loop until (or *stop* (handler-case (not (seat-in-use backend))
                                (os-connection-error () first)))
              do (sleep 0.5)))
      (when *stop* (return))
      (let ((p (new-panel mode)))
        (when native
          (inventory p backend)
          (unless first (set-phase p :login)))
        (setf first nil)
        (let ((status (with-terminal p (lambda () (console-loop p backend path depth ascii)))))
          (unless (and native (member status '(:occupied :launched))) (return status)))))))

(defun ascii-mode-p (depth)
  (let ((encoding (stream-external-format *standard-output*)))
    (or (not (eq (if (listp encoding) (first encoding) encoding) :utf-8))
        (and (eq :16 depth) (not (equal "linux" (uiop:getenv "TERM")))))))

(defun main ()
  (let* ((args (rest sb-ext:*posix-argv*))
         (mode (cdr (assoc (first args) '(("--demo" . :demo) ("--preview" . :demo)
                                          ("--greeter" . :greetd) ("--vt1" . :native))
                           :test #'equal)))
         (depth (if (member "--16" args :test #'equal) :16 (terminal-mode))))
    (unless (and mode (every (lambda (a) (member a '("--ascii" "--16") :test #'equal)) (rest args)))
      (format t "Usage: lilac-splash --demo | --preview | --greeter | --vt1  [--16] [--ascii]~%")
      (sb-ext:exit :code (if (equal (first args) "--help") 0 2)))
    (handler-case
        (let ((status (run mode depth (or (member "--ascii" args :test #'equal)
                                          (ascii-mode-p depth)))))
          (sb-ext:exit :code (if (and (eq mode :greetd) (not (eq status :launched))) 1 0)))
      (error (e) (format *error-output* "lilac-splash: ~A~%" e) (sb-ext:exit :code 1)))))
