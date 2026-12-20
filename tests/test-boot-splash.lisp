;;;; Run with make test-splash. No real PAM, service sockets or power control.
(in-package #:lilac-splash)

(defvar *checks* 0)
(defun check (name value)
  (unless value (error "Splash regression: ~A" name))
  (incf *checks*)
  (format t "  [PASS] ~A~%" name))

(defun cells-text (s)
  (map 'string (lambda (cell) (code-char (logand cell #xffff))) (screen-cells s)))

(defun empty-buffer-p (v)
  (and (zerop (length v))
       (loop for i below (array-total-size v) always (eql (aref v i) #\Nul))))

(defun type-text (p text)
  (map nil (lambda (ch) (key-action p ch)) text))

(defun test-frames ()
  (let* ((p (make-panel :tick 48))
         (s (screen 80 24 :rgb nil)))
    (replay p)
    (update-progress p)
    (incf (panel-tick p) 2)
    (check "progress eases toward observed service count"
           (< 0 (progress p) (panel-bar-target p)))
    (let ((full (emit-diff (draw s p))))
      (check "RGB boot plate includes ticker, progress and focus-independent controls"
             (and (search "[38;2;" full) (search "[48;2;" full)
                  (search "System startup" full) (search "57%" full) (search "F2" full)))
      (check "same tick is reproducible with an empty incremental redraw"
             (and (equal full (emit-diff (draw (screen 80 24 :rgb nil) p)))
                  (equal "" (emit-diff (draw s p)))))
      (incf (panel-tick p) 2)
      (let ((delta (emit-diff (draw s p))))
        (check "animated diff changes only a fraction of the screen"
               (< 0 (length delta) (floor (length full) 3)))))
    (key-action p :f2)
    (setf (panel-logs p) (list (format nil "udevd ~C[2J~%ready" #\Escape)))
    (check "verbose log neutralizes control sequences"
           (search "udevd ?[2J?ready" (cells-text (draw s p))))
    (key-action p :esc)
    (check "Esc returns from boot log" (not (panel-verbose p)))
    (key-action p :enter)
    (type-text p "lilac")
    (key-action p :enter)
    (type-text p "never-echo")
    (dolist (size '((80 24) (160 45) (240 67) (44 20) (80 24)))
      (let* ((new (screen (first size) (second size) :256 nil))
             (ansi (emit-diff (draw new p))) (str (cells-text new)))
        (check (format nil "~Ax~A resize preserves masked login and session" (first size) (second size))
               (and (search "[38;5;" ansi) (search "lilac" str)
                    (search "**********" str) (not (search "never-echo" ansi))
                    (search "Generix Desktop" str)))))
    (check "small terminal requests resize" (search "resize" (cells-text (draw (screen 30 10 :16 t) p))))
    (let ((ansi (emit-diff (draw (screen 80 24 :16 t) p))))
      (check "VT fallback is seven-bit with no extended SGR colors"
             (and (every (lambda (ch) (< (char-code ch) 128)) ansi)
                  (not (search "[38;" ansi)) (not (search "[48;" ansi)))))
    (check "capability detection prioritizes Linux VT safety"
           (and (eq :16 (terminal-mode "linux" "truecolor"))
                (eq :256 (terminal-mode "xterm-256color" nil))
                (eq :rgb (terminal-mode "xterm-256color" "24bit"))))
    (key-action p :erase)
    (check "backspace scrubs discarded character" (eql #\Nul (aref (panel-secret p) 9)))
    (key-action p :clear)
    (check "Ctrl-U scrubs full storage" (empty-buffer-p (panel-secret p)))
    (type-text p (make-string 257 :initial-element #\x))
    (check "overflow wipes and refuses to submit a truncated password"
           (and (panel-overlong p) (empty-buffer-p (panel-secret p))
                (null (key-action p :enter))))
    (key-action p :clear)
    (setf (panel-sessions p) '(("Desktop") ("Shell" "/bin/sh")))
    (key-action p :left)
    (check "picker wraps and Enter submits selected session"
           (and (equal (selected p) '("Shell" "/bin/sh")) (eq :authenticate (key-action p :enter))))
    (dolist (action '(:reboot :poweroff :suspend))
      (type-text p "sample")
      (check (format nil "~A requires confirmation and cancels on Esc" action)
             (and (null (key-action p action)) (empty-buffer-p (panel-secret p))
                  (null (key-action p :esc)) (null (panel-confirm p))
                  (null (key-action p action)) (eq action (key-action p :enter))))
      (power-action p nil action)
      (check "demo never invokes the OS" (search "Demo only" (panel-message p))))))

(defclass fake-seat (os-backend) ((ready :initform nil :accessor seat-ready)))
(defmethod request-os-power ((b fake-seat) action)
  (setf (seat-ready b) action))
(defmethod suspend-os ((b fake-seat) &key state force)
  (declare (ignore state force))
  (setf (seat-ready b) :suspend))
(defmethod list-os-services ((b fake-seat))
  (loop for name in '(:seatd :lilac-hostd)
        collect (make-instance 'os-service :name name :autostart t
                               :state (if (or (seat-ready b) (eq name :seatd)) :running :starting))))
(defmethod login-os-session ((b fake-seat) user password &key seat vt command)
  (declare (ignore b))
  (unless (and (equal user "lilac") (equal password "pass")
               (equal seat "seat0") (eql vt 1) (null command))
    (error "Rejected"))
  (make-instance 'os-session :id "sess-1" :state :active :seat seat :vt vt))

(defun test-seat ()
  (let ((p (make-panel :mode :native)) (b (make-instance 'fake-seat)))
    (read-boot p b)
    (check "do not accept credentials while hostd is starting" (not (panel-ready p)))
    (setf (seat-ready b) t)
    (read-boot p b)
    (check "hostd and seatd both running" (panel-ready p))
    (set-phase p :login)
    (dolist (action '(:poweroff :reboot :suspend))
      (key-action p action)
      (power-action p b (key-action p :enter))
      (check (format nil "confirmed ~A dispatches through the OS backend" action)
             (eq action (seat-ready b))))
    (type-text p "lilac")
    (key-action p :enter)
    (loop for word in '("wrong" "pass") for expected in '(:login :launch) do
      (type-text p word)
      (let* ((secret (panel-secret p)) (worker (start-auth p b nil nil nil)))
        (check "auth worker and UI use separate buffers"
               (and (eq (panel-phase p) :busy) (not (eq secret (panel-secret p)))))
        (complete-auth p (sb-thread:join-thread worker))
        (check (format nil "native PAM result ~A wipes password" expected)
               (and (eq expected (panel-phase p)) (empty-buffer-p secret)
                    (empty-buffer-p (panel-secret p))))))))

(defun test-terminal ()
  ;; Exercise the real kernel line discipline without changing the caller's TTY.
  (sb-alien:with-alien ((master sb-alien:int) (slave sb-alien:int))
    (assert (zerop (sb-alien:alien-funcall
                    (sb-alien:extern-alien "openpty"
                      (function sb-alien:int (* sb-alien:int) (* sb-alien:int)
                                (* t) (* t) (* t)))
                    (sb-alien:addr master) (sb-alien:addr slave) nil nil nil)))
    (unwind-protect
         (let* ((p (make-panel :phase :login :focus :password))
                (orig (sb-posix:tcgetattr slave))
                (raw nil)
                (out (with-output-to-string (*standard-output*)
                       (catch 'abort-login
                         (with-terminal
                          p (lambda ()
                              (type-text p "example")
                              (setf raw (sb-posix:tcgetattr slave))
                              (throw 'abort-login nil)) slave))))
                (after (sb-posix:tcgetattr slave)))
           (check "raw mode disables echo and canonical input"
                  (not (logtest (logior sb-posix:icanon sb-posix:echo) (sb-posix:termios-lflag raw))))
           (check "non-local exit restores tty, SGR, cursor and input buffers"
                  (and (= (sb-posix:termios-lflag orig) (sb-posix:termios-lflag after))
                       (= (sb-posix:termios-iflag orig) (sb-posix:termios-iflag after))
                       (equalp (sb-posix:termios-cc orig) (sb-posix:termios-cc after))
                       (search "[?25l" out) (search "[0m" out) (search "[?25h" out)
                       (search "[?1049l" out) (empty-buffer-p (panel-secret p)))))
      (sb-posix:close master)
      (sb-posix:close slave))))

(defun mock-send (socket str)
  ;; Write the prefix byte by byte. The client must tolerate a split header.
  (let* ((body (sb-ext:string-to-octets str :external-format :utf-8))
         (size (length body)))
    (dotimes (i 4)
      (sb-bsd-sockets:socket-send socket
        (make-array 1 :element-type '(unsigned-byte 8)
                      :initial-element (ldb (byte 8 (header-shift i)) size)) 1 :nosignal t))
    (sb-bsd-sockets:socket-send socket body size :nosignal t)))

(defun mock-peer (server script)
  (let ((peer (sb-bsd-sockets:socket-accept server)))
    (unwind-protect
         (loop for (expected response) in script do
           (assert (equal expected (receive-json peer)))
           (etypecase response
             (string (mock-send peer response))
             (vector (sb-bsd-sockets:socket-send peer response (length response) :nosignal t)))
           finally (return t))
      (sb-bsd-sockets:socket-close peer))))

(defun run-dialogue (script expected)
  (let* ((path (format nil "build/greetd-~D.sock" (sb-posix:getpid)))
         (listener (make-instance 'sb-bsd-sockets:local-socket :type :stream))
         (c (make-conversation)) (p (make-panel :phase :login :focus :password))
         thread)
    (sb-bsd-sockets:socket-bind listener path)
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-listen listener 1)
           (setf thread (sb-thread:make-thread (lambda () (mock-peer listener script))))
           (flet ((turn (text answer)
                    (type-text p text)
                    (prog1 (auth-result :greetd nil c path "lilac" (panel-secret p) '("/bin/sh" "-l") answer)
                      (check "greetd scrubs credential buffer" (empty-buffer-p (panel-secret p))))))
             (let ((result (turn "p\"\\é" nil)))
               (when (consp result)
                 (check "secondary PAM challenge gets a fresh prompt"
                        (or (equal result '(:prompt "Code?" nil))
                            (equal result '(:prompt "PAM response" t))))
                 (setf result (turn "4321" t)))
               (check (format nil "greetd handshake returns ~A" expected)
                      (and (eq expected result) (sb-thread:join-thread thread :timeout 2 :default nil)
                           (null (conversation-socket c)))))))
      (disconnect c)
      (when (and thread (sb-thread:thread-alive-p thread)) (sb-thread:terminate-thread thread))
      (sb-bsd-sockets:socket-close listener)
      (delete-file path))))

(defun test-greetd ()
  (let ((create "{\"type\":\"create_session\",\"username\":\"lilac\"}")
        (secret "{\"type\":\"auth_message\",\"auth_message_type\":\"secret\"}")
        (password "{\"type\":\"post_auth_message_response\",\"response\":\"p\\\"\\\\é\"}")
        (cancel "{\"type\":\"cancel_session\"}")
        (ok "{\"type\":\"success\"}"))
    (run-dialogue
     (list (list create "{\"type\":\"auth_message\",\"auth_message_type\":\"info\"}")
           (list "{\"type\":\"post_auth_message_response\"}" secret)
           (list password "{\"auth_message_type\":\"secret\",\"type\":\"auth_message\",\"auth_message\":\"Code?\"}")
           (list "{\"type\":\"post_auth_message_response\",\"response\":\"4321\"}" ok)
           (list "{\"type\":\"start_session\",\"env\":[],\"cmd\":[\"/bin/sh\",\"-l\"]}" ok))
     :started)
    (run-dialogue
     (list (list create "{\"type\":\"auth_message\",\"auth_message_type\":\"visible\"}")
           (list "{\"type\":\"post_auth_message_response\",\"response\":\"4321\"}" ok)
           (list "{\"type\":\"start_session\",\"env\":[],\"cmd\":[\"/bin/sh\",\"-l\"]}" ok))
     :started)
    (dolist (bad (list "{\"type\":\"error\",\"description\":\"success\"}"
                       "{\"type\":\"error\",\"type\":\"success\"}"
                       (make-array 4 :element-type '(unsigned-byte 8) :initial-element 255)))
      (run-dialogue (list (list create secret) (list password bad) (list cancel ok)) :failed))
    (run-dialogue (list (list create ok)
                        (list "{\"type\":\"start_session\",\"env\":[],\"cmd\":[\"/bin/sh\",\"-l\"]}"
                              "{\"type\":\"error\"}")
                        (list cancel ok)) :failed)))

(defun test-extra-sessions ()
  (let* ((dir (format nil "/tmp/lilac-splash-sessions-~D" (sb-posix:getpid)))
         (exe (format nil "~A/cadrlet-session" dir))
         (noexec (format nil "~A/not-exec" dir)))
    (sb-posix:mkdir dir #o755)
    (unwind-protect
         (progn
           (with-open-file (out exe :direction :output :if-exists :supersede)
             (write-line "#!/bin/sh" out))
           (sb-posix:chmod exe #o755)
           (with-open-file (out noexec :direction :output :if-exists :supersede)
             (write-line "#!/bin/sh" out))
           (sb-posix:chmod noexec #o644)
           (flet ((write-entry (name content)
                    (with-open-file (out (format nil "~A/~A" dir name)
                                         :direction :output :if-exists :supersede)
                      (write-string content out))))
             (write-entry "10-cadrlet.sexp"
                          (format nil "(:name \"Cadrlet\" :command (~S \"--no-intro\"))~%" exe))
             (write-entry "20-missing.sexp"
                          "(:name \"Missing\" :command (\"/nonexistent/cadrlet-session\"))")
             (write-entry "30-noexec.sexp"
                          (format nil "(:name \"NoExec\" :command (~S))~%" noexec))
             (write-entry "40-relative.sexp"
                          "(:name \"Rel\" :command (\"cadrlet-session\"))")
             (write-entry "50-eval.sexp"
                          "(:name \"Eval\" :command #.(list \"/bin/sh\"))")
             (write-entry "60-extra-key.sexp"
                          (format nil "(:name \"BadKey\" :command (~S) :evil t)~%" exe))
             (write-entry "70-shadow.sexp"
                          (format nil "(:name \"Generix Desktop\" :command (~S))~%" exe))
             (write-entry "80-dup.sexp"
                          (format nil "(:name \"cadrlet\" :command (~S))~%" exe))
             (write-entry "90-second.sexp"
                          "(:name \"Shell\" :command (\"/bin/sh\" \"-l\"))"))
           (let ((*sessions-dir* dir))
             (let ((entries (extra-sessions))
                   (expected (list (list "Cadrlet" exe "--no-intro")
                                   (list "Shell" "/bin/sh" "-l"))))
               (unless (equal entries expected)
                 (format *error-output* "~&  GOT: ~S~%  EXP: ~S~%" entries expected))
               (check "extra-sessions loads only valid executable drop-ins in sorted order"
                      (equal entries expected)))
             (let ((p (make-panel :mode :native))
                   (b (make-instance 'fake-seat)))
               (inventory p b)
               (check "inventory places sessions.d targets right after Generix Desktop"
                      (equal (panel-sessions p)
                             (list (list "Generix Desktop")
                                   (list "Cadrlet" exe "--no-intro")
                                   (list "Shell" "/bin/sh" "-l"))))
               (set-phase p :login)
               (key-action p :right)
               (check "session picker selects Cadrlet drop-in"
                      (equal (selected p) (list "Cadrlet" exe "--no-intro"))))))
      (dolist (p (ignore-errors (directory (format nil "~A/*" dir))))
        (ignore-errors (delete-file p)))
      (ignore-errors (sb-posix:rmdir dir)))))

(test-frames)
(test-seat)
(test-terminal)
(test-greetd)
(test-extra-sessions)
(format t "~&Boot splash: ~D checks passed~%" *checks*)
