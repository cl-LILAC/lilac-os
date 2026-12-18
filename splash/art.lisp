(in-package #:lilac-splash)

(defun backdrop (s tick)
  (let ((w (screen-width s)) (h (screen-height s)))
    (fill (screen-cells s) (char-code #\Space))
    ;; Fixed registration grid, with a slow travelling interference trace.
    (loop for y from 3 below (- h 2) by 3 do
      (loop for x from 2 below w by 6
            for n = (mod (+ (* 31 x) (* 17 y) (floor tick 6)) 113) do
            (paint s x y (cond ((< n 3) "+") ((zerop (mod (+ x y) 5)) "+") (t "·"))
                   (case n (0 :bloom) ((1 2) :plum) (t :grid)))))
    (loop for x below w
          for a = (+ (* x 0.15) (* tick 0.025))
          for y = (+ (floor h 2) (round (* (min 10 (/ h 5)) (sin a) (sin (* a 0.23)))))
          do (paint s x y "·" (if (< (mod (- x (floor tick 2)) 43) 3) :plum :rule)))))

;; The gold parentheses echo the source SVG. Each row is mirrored around
;; the core, with a different ink for each facet.
(defparameter *flower*
  '("        /     ll     \\        "
    "      /      lLLb      \\      "
    "    /       lLLBBb       \\    "
    "   (         LBBP         )   "
    "  (    llll   pp   bbbb    )  "
    "  (  lLLLBBBb rr lBBBLLLb  )  "
    "  (  pBBPPPPp rr pPPPPBBp  )  "
    "  (    pppp   ll   pppp    )  "
    "   (         LBBP         )   "
    "    \\       pLLBBp       /    "
    "      \\      pBBp      /      "
    "        \\     pp     /        "))

(defparameter *ascii-wordmark*
  '("#     ###  #      /\\    ###"
    "#      #   #     /==\\  #   "
    "####  ###  #### /    \\  ###"))

(defparameter *wordmark*
  '("█     ▀█▀  █      ▄▀█  █▀▀"
    "█      █   █     █▄▄█  █  "
    "▀▀▀▀  ▀▀▀  ▀▀▀▀  ▀  ▀  ▀▀▀"))

(defun emblem (s mid top p)
  (let* ((tick (panel-tick p))
         (scan (cond ((not (eq (panel-phase p) :boot)) 99)
                     ((eq (panel-mode p) :demo) (floor tick 2))
                     (t tick))))
    (loop for i from 0 below 16 do (rule s (- mid 16) (+ top i) 32 #\Space :night))
    (loop for line in *flower* for y from 0 while (<= y scan) do
      (loop for v across line for x from (- mid 15) unless (char= v #\Space) do
        (paint s x (+ top y)
               (case v (#\/ "╱") (#\\ "╲") (#\( "(") (#\) ")")
                     ((#\l #\b) (if (screen-ascii s) "." "▄"))
                     (#\p (if (screen-ascii s) "'" "▀"))
                     (#\r (if (screen-ascii s) "*" "█")) (t "█"))
               (cond ((= y scan) :paper)
                     ((find v "/\\()") :amber)
                     ((char= v #\r) (if (< (mod tick 36) 8) :amber :ember))
                     ((= y (mod (floor tick 3) 42)) :paper)
                     ((find v "lL") :bloom) ((find v "bB") :iris) (t :plum)))))
    (loop for text in (if (screen-ascii s) *ascii-wordmark* *wordmark*) for y from 13 while (<= y scan) do
      (center s mid (+ top y) text (if (= y scan) :bloom :paper)))))

(defun status-rails (s p)
  (let* ((w (screen-width s)) (h (screen-height s))
         (bottom (1- h)) (boot (eq (panel-phase p) :boot))
         (rhs (format nil "~A   ~A   ~A" (panel-wifi p) (panel-power p) (panel-clock p)))
         (hint (cond (boot (cond ((panel-verbose p) "F2  Return to splash")
                                ((eq :demo (panel-mode p)) "F2  Boot log    Enter  Skip replay")
                                (t "F2  Boot log")))
                     ((panel-confirm p) "Enter  Confirm     Esc  Cancel")
                     ((panel-prompt p) "Enter  Respond     Esc  Cancel")
                     (t "Tab  Focus    <>  Session    Enter  Sign in")))
         (power (if boot (label (panel-hardware p) 40) "F9 Reboot  F10 Off  F11 Suspend")))
    (rule s 0 0 w #\Space :paper :slate)
    (paint s 0 0 "  LILAC OS  " :night :iris)
    (paint s 14 0 (label (panel-host p) (- w (length rhs) 18)) :paper :slate)
    (paint s (- w (length rhs) 2) 0 (label rhs 40) :jade :slate)
    (rule s 0 1 w #\─ :grid)
    (paint s 2 2 "EPOCH " :iris)
    (paint s 8 2 (label (panel-epoch p) (min 18 (- w 40))) :dim)
    (let ((os (format nil "OS  ~A" (label (panel-os p) 25))))
      (paint s (- w 2 (length os)) 2 os :dim))
    (rule s 0 bottom w #\Space :dim :slate)
    (paint s 1 bottom hint :paper :slate)
    (when (>= w (+ 4 (length hint) (length power)))
      (paint s (- w 1 (length power)) bottom (label power 40) :dim :slate))))

(defun chassis (s x y w title tag accent)
  (loop for j from 0 to 14 do
    (rule s x (+ y j) w #\Space :dim :slate)
    (paint s x (+ y j) "│" :rule :slate)
    (paint s (+ x w -1) (+ y j) "│" :rule :slate))
  (loop for dy in '(0 14) for left in '("┌" "└") for right in '("┐" "┘") do
    (rule s x (+ y dy) w #\─ :rule :slate)
    (paint s x (+ y dy) left :rule :slate)
    (paint s (+ x w -1) (+ y dy) right :rule :slate))
  (rule s (+ x 3) y 7 #\━ accent :slate)
  (paint s (+ x 3) (+ y 1) title :paper :slate)
  (paint s (- (+ x w) 3 (length tag)) (+ y 1) tag accent :slate)
  (rule s (1+ x) (+ y 2) (- w 2) #\─ :rule :slate))

(defun spinner (tick)
  (string (char "|/-\\" (mod (floor tick 2) 4))))

(defun boot-card (s x y w p)
  (let* ((rows (panel-services p)) (tick (panel-tick p))
         (done (count :running rows :key #'cdr)) (n (length rows))
         (percent (floor (* 100 done) (max n 1))) (width (- w 12))
         (start (+ x 3)) (bar (floor (* width (progress p)))))
    (chassis s x y w "System startup" (if (eq (panel-mode p) :demo) "REPLAY" "LIVE") :amber)
    (loop for (name . state) in (last rows 6) for i from 4
          for color = (case state (:running :jade) (:failed :ember) (:waiting :dim) (t :amber)) do
      (paint s start (+ y i) (case state (:running "+") (:waiting "·") (:failed "!") (t (spinner tick))) color :slate)
      (paint s (+ start 3) (+ y i) (label (string-downcase name) (- w 20)) :paper :slate)
      (paint s (+ x w -11) (+ y i) (label (string-downcase state) 9) color :slate))
    (rule s start (+ y 11) width #\░ :rule :slate)
    (rule s start (+ y 11) bar #\█ :iris :slate)
    (when (< bar width) (paint s (+ start bar) (+ y 11) "▓" :bloom :slate))
    (paint s (+ x w -7) (+ y 11) (format nil "~3D%" percent) :paper :slate)
    (paint s start (+ y 12)
           (if rows (format nil "~D of ~D services running" done n) "Connecting to lilac-init...")
           :dim :slate)))

(defun login-card (s x y w p)
  (let* ((tick (panel-tick p)) (age (- tick (panel-failed-at p)))
         (phase (panel-phase p)) (pw (panel-secret p)) (prompt (panel-prompt p))
         (busy (eq phase :busy)) (launch (eq phase :launch))
         (accent (cond ((or (< age 10) (panel-confirm p)) :ember) (launch :jade)
                       ((< (mod tick 24) 6) :bloom) (t :iris)))
         (col (+ x 14)) (span (- w 17)))
    (chassis s x y w (if launch "Welcome" "Sign in")
             (ecase (panel-mode p) (:demo "DEMO") (:greetd "GREETD") (:native "PAM")) accent)
    (flet ((field (slot key row value)
             (let* ((focused (and (eq slot (panel-focus p)) (eq phase :login)
                                  (not (panel-confirm p))))
                    (bg (if focused :select :well))
                    (limit (- span 3))
                    (start (max 0 (- (length value) limit)))
                    (text (label (subseq value start) limit)))
               (paint s (+ x 3) (+ y row) key (if focused :bloom :dim) :slate)
               (rule s col (+ y row) span #\Space :paper bg)
               (paint s (1+ col) (+ y row) text :paper bg)
               (when focused
                 (paint s (- col 2) (+ y row) "▶" accent :slate)
                 (when (and (not (eq slot :session)) (< (mod tick 20) 12))
                   (paint s (+ col 1 (length text)) (+ y row) "▄" :bloom bg))))))
      (field :user "Username" 4 (panel-user p))
      (field :password (if prompt "Response" "Password") 6
             (if (panel-visible p) pw (make-string (min span (length pw)) :initial-element #\*)))
      (field :session "Session" 8 (label (car (selected p)) (- span 3)))
      (when (rest (panel-sessions p))
        (paint s (- (+ x w) 5) (+ y 8) ">" :bloom
               (if (and (eq :session (panel-focus p)) (eq :login phase) (not (panel-confirm p)))
                   :select :well))))
    (rule s (+ x 3) (+ y 10) (- w 6) #\─ :rule :slate)
    (cond
      ((panel-confirm p)
       (paint s (+ x 3) (+ y 11) (ecase (panel-confirm p)
                                      (:reboot "Reboot this machine?")
                                      (:poweroff "Power off this machine?")
                                      (:suspend "Suspend this machine?")) :ember :slate)
       (paint s (+ x 3) (+ y 12) "Enter to confirm / Esc to cancel" :paper :slate))
      ((or busy launch)
       (paint s (+ x 3) (+ y 11)
              (if busy (format nil "~A  Authenticating..." (spinner tick)) "Session ready")
              (if busy accent :jade) :slate)
       (rule s (+ x 3) (+ y 12)
             (if launch (min (- w 6) (* 7 (1+ (- tick (panel-since p))))) (- w 6))
             (if launch #\━ #\─) (if launch :jade accent) :slate))
      (t
       (paint s (+ x 3) (+ y 11)
              (label (cond ((panel-overlong p) "Input too long / Ctrl+U to retry")
                           (prompt prompt)
                           ((plusp (length (panel-message p))) (panel-message p))
                           ((eq (panel-mode p) :demo) "Demo only / use a test password")
                           (t "Enter your account credentials")) (- w 6))
              (if (or (panel-overlong p) (< age 55)) :ember :dim) :slate)
       (paint s (+ x 3) (+ y 12)
              (if (eq (panel-mode p) :demo) "Esc  Exit demo" "Enter  Continue") :paper :slate)
       (paint s (+ x w -9) (+ y 12) "░▒▓" accent :slate)))))

(defun draw (s p)
  (let* ((w (screen-width s)) (h (screen-height s))
         (boot (eq (panel-phase p) :boot))
         (wide (>= w 76)) (cw (min (if wide (- w 36) (- w 4)) 52))
         (gap (if wide (min 12 (max 2 (floor (- w 70) 4))) 0))
         (side (if wide (+ 32 gap) 0)) (left (floor (- w cw side) 2))
         (top (floor (- h 13) 2))
         (shake (case (- (panel-tick p) (panel-failed-at p)) ((0 2) 1) ((1 3) -1) (t 0)))
         (x (+ left side shake)))
    (backdrop s (panel-tick p))
    (cond
      ((or (< h 20) (< w 44))
       (center s (floor w 2) (floor h 2) "LILAC / resize to 44 x 20" :paper))
      (t
       (status-rails s p)
       (cond
         ((and boot (panel-verbose p))
          (loop for i from 3 below (1- h) do (rule s 0 i w #\Space :night))
          (paint s 2 4 "BOOT LOG" :amber)
          (loop for line in (last (panel-logs p) (- h 7)) for i from 6 do
            (paint s 2 i (label line (- w 4)) :paper)))
         (t
          (when wide (emblem s (+ left 16) top p))
          (if boot (boot-card s x top cw p) (login-card s x top cw p))
          (when (and (not boot) (>= h 24))
            (center s (floor w 2) (- h 3) (label (panel-hardware p) 40) :dim))))))
    s))
