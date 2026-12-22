(in-package #:lilac-splash)

(defun secret-buffer ()
  (make-array 256 :element-type 'character :initial-element #\Nul :fill-pointer 0))

;; The renderer uses explicit ticks (50 ms). Each session holds a label and argv.
(defstruct panel
  (mode :demo) (phase :boot) (tick 0) (since 0) verbose
  (host "lilac") (clock "--:--") (power "AC") (wifi "Wi-Fi --")
  (hardware "") (epoch "--") (os "--")
  (services nil) logs (ready nil) (bar-start 0) (bar-target 0) (bar-tick 0)
  (sessions '(("Generix Desktop"))) (selection 0)
  (focus :user) (user (make-array 64 :element-type 'character :fill-pointer 0))
  (secret (secret-buffer)) overlong
  (message "") (failed-at -100) confirm prompt visible)

(defun selected (p)
  (nth (panel-selection p) (panel-sessions p)))

(defun session-entry-profile (entry)
  (when (and (consp entry) (eq :profile (second entry)))
    (third entry)))

(defun session-entry-command (entry)
  (when (and (consp entry) (not (eq :profile (second entry))))
    (rest entry)))

(defun set-phase (p name)
  (setf (panel-phase p) name (panel-since p) (panel-tick p)))

(defun wipe (buffer)
  ;; FILL respects a fill pointer. Erase the entire backing store, including
  ;; any characters left behind by edits.
  (setf (fill-pointer buffer) (array-total-size buffer))
  (fill buffer #\Nul)
  (setf (fill-pointer buffer) 0))

(defun reject (p message)
  (wipe (panel-secret p))
  (setf (panel-message p) message (panel-failed-at p) (panel-tick p)
        (panel-prompt p) nil (panel-visible p) nil (panel-focus p) :password)
  (set-phase p :login))

(defun line-at (path)
  (ignore-errors
    (with-open-file (in path :if-does-not-exist nil)
      (when in (read-line in nil)))))

(defun hardware ()
  (let* ((line (line-at "/proc/meminfo"))
         (n (and line (position-if #'digit-char-p line))))
    (format nil "~A~@[  /  ~D MiB~]" (machine-type)
            (and n (round (parse-integer line :start n :junk-allowed t) 1024)))))

(defun update-telemetry (p)
  (multiple-value-bind (s m h) (get-decoded-time)
    (declare (ignore s))
    (setf (panel-clock p) (format nil "~2,'0D:~2,'0D" h m)))
  (let* ((battery (first (ignore-errors (directory "/sys/class/power_supply/*/capacity"))))
         (charge (and battery (line-at battery))))
    (setf (panel-power p)
          (cond (charge
                 (format nil "BAT ~A%~A" charge
                         (if (equal "Charging" (line-at (merge-pathnames "status" battery)))
                             " +" "")))
                (t "AC"))
          (panel-wifi p)
          (or (ignore-errors
                (loop for path in (directory "/sys/class/net/*/operstate")
                      when (or (probe-file (merge-pathnames "wireless/" path))
                               (probe-file (merge-pathnames "phy80211/" path)))
                        return (if (equal "up" (line-at path)) "Wi-Fi up" "Wi-Fi down")))
              "Wi-Fi --"))))

(defparameter *replay*
  '(:lilac-logd :udevd :udev-trigger :dbus :iwd :seatd :lilac-hostd))

(defun replay (p)
  (let ((n (min (length *replay*) (floor (panel-tick p) 10))))
    (setf (panel-services p)
          (loop for name in *replay* for i from 0
                collect (cons name (cond ((< i n) :running) ((= i n) :starting) (t :waiting))))
          (panel-logs p)
          (loop for (name . state) in (panel-services p) unless (eq state :waiting)
                collect (format nil "[~2,'0D]  ~12A  ~A" (position name *replay*) state name))
          (panel-ready p) (= n (length *replay*)))))

(defun read-boot (p init)
  ;; Use the bounded PID 1 ring, not a persistent system log on an unlocked VT.
  (let ((rows (list-os-services init)))
    (setf (panel-services p)
          (loop for row in rows when (os-service-autostart row)
                collect (cons (os-service-name row) (os-service-state row)))
          (panel-ready p)
          (every (lambda (name)
                   (eq :running (cdr (assoc name (panel-services p) :test #'string-equal))))
                 '(:lilac-hostd :seatd))))
  (when (panel-verbose p)
    (setf (panel-logs p)
          (loop for row in (list-os-logs init :limit 32)
                collect (format nil "~A  ~A" (os-log-subsystem row) (os-log-message row))))))

(defun progress (p)
  (let ((blend (/ (min 5 (- (panel-tick p) (panel-bar-tick p))) 5)))
    (+ (* (- 1 blend) (panel-bar-start p)) (* blend (panel-bar-target p)))))

(defun update-progress (p)
  (let* ((rows (panel-services p))
         (fraction (/ (count :running rows :key #'cdr) (max 1 (length rows)))))
    (unless (= fraction (panel-bar-target p))
      (setf (panel-bar-start p) (progress p) (panel-bar-target p) fraction
            (panel-bar-tick p) (panel-tick p)))))

(defun public-session (generation)
  ;; One-session override of a public, self-contained desktop. Do not activate
  ;; a slot, inspect a user's World ledger, or execute arbitrary descriptor args.
  (let* ((id (os-generation-id generation))
         (dir (format nil "/var/lib/lilac/generations/desktop/~A" id))
         (exe (format nil "~A/generix-desktop" dir)))
    (when (and (cl-lblm::%slug-p id) (not (os-generation-unhealthy-p generation))
               (equal (os-generation-command generation) (list exe))
               (ignore-errors (zerop (sb-posix:access exe sb-posix:x-ok))))
      (list (format nil "Generix / ~A" id)
            "/usr/bin/env" (format nil "--chdir=~A" dir)
            (format nil "LILAC_DESKTOP_GENERATION=~A" id)
            (format nil "LILAC_GENERATION_DIR=~A" dir)
            (format nil "LD_LIBRARY_PATH=~A/lib:/usr/local/lib:/usr/lib" dir)
            (format nil "PATH=~A/bin:/usr/local/bin:/usr/bin:/bin" dir) exe))))

(defun inventory (p backend)
  (let* ((gens (ignore-errors (list-os-generations backend :slot :desktop)))
         (active (find-if #'os-generation-active-p gens))
         (root (ignore-errors (cl-lblm::%btrfs-running-subvol)))
         (os (and root (find root (ignore-errors (list-os-snapshots backend))
                             :test #'equal :key #'os-snapshot-subvol)))
         (pinfo (ignore-errors (list-os-session-profiles backend)))
         (profiles (and (listp pinfo) (getf pinfo :profiles)))
         (pub (remove nil (mapcar #'public-session gens))))
    (setf (panel-epoch p) (if active (os-generation-id active) "--")
          (panel-os p) (cond (os (os-snapshot-id os)) (root root) (t "--")))
    (if profiles
        (setf (panel-sessions p)
              (append (loop for pr in profiles
                            for id = (getf pr :id)
                            for lbl = (or (getf pr :label)
                                          (string-downcase (princ-to-string id)))
                            collect (list lbl :profile id))
                      pub)
              (panel-selection p)
              (or (position-if (lambda (pr) (getf pr :default-p)) profiles) 0))
        (setf (panel-sessions p) (cons '("Generix Desktop") pub)
              (panel-selection p) 0))))

(defun new-panel (mode)
  (let ((p (make-panel :mode mode :host (or (machine-instance) "lilac")
                       :hardware (hardware))))
    (update-telemetry p)
    (case mode
      (:demo
       (setf (panel-epoch p) "gen-008" (panel-os p) "os-epoch-008"
             (panel-sessions p) '(("Generix Desktop") ("Glish shell") ("Generix / gen-007")))
       (replay p))
      (:greetd
       (setf (panel-sessions p)
             (list (list "Generix Desktop" (or (sb-ext:posix-getenv "LILAC_SESSION")
                                               "/opt/generix/generix-desktop"))
                   (if (probe-file "/usr/local/bin/glish")
                       '("Glish shell" "/usr/local/bin/glish")
                       '("Recovery shell" "/bin/sh" "-l"))))
       (set-phase p :login)))
    p))

(defun edit-field (p buffer key)
  (cond ((eq key :clear) (wipe buffer))
        ((eq key :erase)
         (when (plusp (length buffer))
           (setf (aref buffer (decf (fill-pointer buffer))) #\Nul)))
        ((and (characterp key) (not (vector-push key buffer)))
         ;; Never submit silently truncated credentials.
         (wipe buffer)
         (setf (panel-overlong p) t))))

(defun key-action (p key)
  "Return an effect for the console loop. Never authenticate or power off here."
  (let ((field (panel-focus p)) (secret (panel-secret p)))
    (cond
      ((eq key :quit) :quit)
      ((eq (panel-phase p) :boot)
       (cond ((member key '(:esc :f2)) (setf (panel-verbose p) (not (panel-verbose p))) nil)
             ((and (eq (panel-mode p) :demo) (eq key :enter))
              (set-phase p :login) nil)))
      ((not (eq (panel-phase p) :login)) nil)
      ((panel-confirm p)
       (prog1 (and (eq key :enter) (panel-confirm p)) (setf (panel-confirm p) nil)))
      ((panel-overlong p)
       (when (member key '(:clear :esc :erase))
         (setf (panel-overlong p) nil))
       nil)
      ((panel-prompt p)
       (case key
         (:esc :cancel)
         (:enter :answer)
         (otherwise (edit-field p secret key) nil)))
      ((member key '(:reboot :poweroff :suspend))
       (wipe secret)
       (setf (panel-confirm p) key) nil)
      ((eq key :esc)
       (wipe secret)
       (if (eq (panel-mode p) :demo) :quit
           (progn (wipe (panel-user p)) (setf (panel-focus p) :user) nil)))
      ((member key '(:tab :up :down :backtab))
       (let ((fields '(:user :password :session)))
         (setf (panel-focus p)
               (nth (mod (+ (position field fields)
                            (if (member key '(:up :backtab)) -1 1)) 3) fields))) nil)
      ((member key '(:left :right))
       (setf (panel-selection p)
             (mod (+ (panel-selection p) (if (eq key :left) -1 1))
                  (length (panel-sessions p)))) nil)
      ((eq key :enter)
       (cond ((zerop (length (panel-user p)))
              (setf (panel-focus p) :user (panel-message p) "Enter your username") nil)
             ((eq field :user) (setf (panel-focus p) :password) nil)
             (t :authenticate)))
      (t
       (setf (panel-message p) "")
       (case field
         (:user (when (or (not (characterp key)) (<= 33 (char-code key) 126))
                  (wipe secret)
                  (edit-field p (panel-user p) key)))
         (:password (edit-field p secret key)))
       nil))))
