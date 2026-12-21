(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Consolidated Host Daemon — Pluggable Power & Audio Providers
;;;
;;; Power provider reads/controls Linux sysfs (/sys/class/power_supply,
;;; /sys/class/backlight, /sys/power, /sys/firmware/acpi/platform_profile,
;;; /sys/devices/system/cpu/cpu0/cpufreq) directly with zero shell invocations.
;;;
;;; Audio provider inspects ALSA cards (/proc/asound/cards) and controls
;;; PipeWire/WirePlumber via direct `wpctl` argv execution (passing
;;; XDG_RUNTIME_DIR via /usr/bin/env when configured, zero shell).
;;;
;;; All sysfs/proc/tool paths and command runners are injectable so tests run
;;; 100% hermetically against temporary fixture trees.
;;; ---------------------------------------------------------------------------

;;; ---------------------------------------------------------------------------
;;; Shared Input Validation Helpers
;;; ---------------------------------------------------------------------------

(defun %sysfs-name-char-p (ch)
  (or (%ascii-alnum-p ch)
      (char= ch #\.)
      (char= ch #\_)
      (char= ch #\:)
      (char= ch #\-)
      (char= ch #\+)
      (char= ch #\@)))

(defun %valid-sysfs-name-p (name)
  "Return T iff NAME is a safe single sysfs entry name: 1..128 safe ASCII chars,
no '/', no '..', not '.', and no leading '-'."
  (and (stringp name)
       (<= 1 (length name) 128)
       (not (char= (char name 0) #\-))
       (not (string= name "."))
       (null (search ".." name))
       (null (find #\/ name))
       (every #'%sysfs-name-char-p name)))

(defun %valid-backlight-percent-p (pct)
  (and (integerp pct) (<= 0 pct 100)))

(defun %valid-power-profile-p (profile)
  (not (null (member profile '(:power-saver :balanced :performance) :test #'eq))))

(defun %valid-suspend-state-p (state)
  (not (null (member state '(:mem :freeze :deep :s2idle :disk :hybrid-sleep) :test #'eq))))

(defparameter *default-power-policy*
  '(:lid-ac :ignore :lid-battery :ignore :button-ac :ignore :button-battery :ignore
    :idle-ac 0 :idle-battery 0 :idle-action-ac :mem :idle-action-battery :mem))

(defun %valid-power-changes-p (changes)
  (and changes (%plist-p changes)
       (loop for (key value) on changes by #'cddr
             always (case key
                      ((:idle-ac :idle-battery) (typep value '(integer 0 86400)))
                      ((:lid-ac :lid-battery :button-ac :button-battery
                        :idle-action-ac :idle-action-battery)
                       (or (eq value :ignore) (%valid-suspend-state-p value)))))))

(defun %valid-power-event-p (event seconds)
  (case event
    (:idle (typep seconds '(integer 0 *)))
    ((:lid-close :power-button) (null seconds))))

(defun power-policy-action (policy event ac-online-p &key idle-seconds)
  "Pure decision for an edge or elapsed idle time. Unknown power source and
zero timeouts disable automatic sleep. No caller-supplied AC hint crosses IPC."
  (unless (and (%valid-power-changes-p policy) (%valid-power-event-p event idle-seconds))
    (error "Invalid power policy or event"))
  (when (eq ac-online-p :unknown) (return-from power-policy-action :ignore))
  (check-type ac-online-p boolean)
  (flet ((setting (ac battery) (getf policy (if ac-online-p ac battery) :ignore)))
    (ecase event
      (:lid-close (setting :lid-ac :lid-battery))
      (:power-button (setting :button-ac :button-battery))
      (:idle
       (let ((limit (getf policy (if ac-online-p :idle-ac :idle-battery) 0)))
         (if (and (plusp limit) (>= idle-seconds limit))
             (setting :idle-action-ac :idle-action-battery)
             :ignore))))))

(defun %valid-inhibitor-p (reason seconds)
  (and (stringp reason) (<= 1 (length reason) 160)
       (every #'graphic-char-p reason) (some (lambda (c) (char/= c #\Space)) reason)
       (typep seconds '(integer 1 86400))))

(defun %runtime-dir-char-p (ch)
  (or (%ascii-alnum-p ch)
      (char= ch #\/)
      (char= ch #\.)
      (char= ch #\_)
      (char= ch #\-)
      (char= ch #\+)))

(defun %valid-runtime-dir-p (dir)
  "Return T iff DIR is NIL or a safe absolute directory path with no '..'."
  (or (null dir)
      (and (stringp dir)
           (<= 1 (length dir) 256)
           (char= (char dir 0) #\/)
           (null (search ".." dir))
           (every #'%runtime-dir-char-p dir))))

(defun %valid-audio-node-id-p (node-id &key (allow-default-alias t))
  "Return T iff NODE-ID is a positive integer or (when ALLOW-DEFAULT-ALIAS is
true) one of \"@DEFAULT_AUDIO_SINK@\" / \"@DEFAULT_AUDIO_SOURCE@\"."
  (or (and (integerp node-id) (> node-id 0))
      (and allow-default-alias
           (stringp node-id)
           (or (string= node-id "@DEFAULT_AUDIO_SINK@")
               (string= node-id "@DEFAULT_AUDIO_SOURCE@")))))

(defun %valid-audio-mute-p (muted)
  (or (eq muted t) (null muted) (eq muted :toggle)))

(defun %normalize-audio-volume (volume)
  "Validate and normalize VOLUME to a double-float in [0.0d0, 1.5d0], or NIL if invalid.
- Integer 0..150 is interpreted as percent: 75 -> 0.75d0, 0 -> 0.0d0, 1 -> 0.01d0.
- Non-integer real (float/ratio) 0.0..1.5 is interpreted directly: 1.0 -> 1.0d0."
  (cond
    ((integerp volume)
     (when (<= 0 volume 150)
       (float (/ volume 100) 1.0d0)))
    ((realp volume)
     (when (and (not (and (floatp volume)
                          (or (sb-ext:float-nan-p volume)
                              (sb-ext:float-infinity-p volume))))
                (<= 0.0d0 volume 1.5d0))
       (float volume 1.0d0)))
    (t nil)))

;;; ---------------------------------------------------------------------------
;;; Sysfs & Pure Numeric Parsing Helpers
;;; ---------------------------------------------------------------------------

(defun %pa-trim-dir (path)
  (let ((trimmed (string-right-trim "/" path)))
    (if (zerop (length trimmed)) "/" trimmed)))

(defun %pa-read-trimmed-file (path)
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input :if-does-not-exist nil
                          :external-format :utf-8)
        (when in
          (let ((line (read-line in nil nil)))
            (when line
              (string-trim '(#\Space #\Tab #\Newline #\Return) line)))))
    (error () nil)))

(defun %pa-read-whole-file (path)
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input :if-does-not-exist nil
                          :external-format :utf-8)
        (when in
          (with-output-to-string (out)
            (let ((buf (make-string 4096)))
              (loop for n = (read-sequence buf in)
                    while (> n 0)
                    do (write-string buf out :end n))))))
    (error () nil)))

(defun %pa-write-sysfs-value (path text)
  "Write TEXT directly to an existing sysfs/fixture file at PATH without shell."
  (with-open-file (out (sb-ext:parse-native-namestring path)
                       :direction :output
                       :if-exists :supersede
                       :if-does-not-exist :error
                       :external-format :utf-8)
    (write-string text out)
    (finish-output out)))

(defun %pa-parse-int-or-nil (str)
  (when (and (stringp str) (> (length str) 0))
    (handler-case
        (parse-integer str :junk-allowed nil)
      (error () nil))))

(defun %pa-parse-decimal-float (str)
  "Pure character parser for non-negative decimal numbers (e.g. \"0.75\", \"1.00\", \"0\").
Never invokes READ. Returns a double-float or NIL."
  (when (and (stringp str) (> (length str) 0))
    (let ((dot (position #\. str)))
      (cond
        ((null dot)
         (when (every #'%ascii-digit-p str)
           (float (parse-integer str) 1.0d0)))
        ((position #\. str :start (1+ dot))
         nil)
        (t
         (let ((whole-s (subseq str 0 dot))
               (frac-s (subseq str (1+ dot))))
           (when (and (or (> (length whole-s) 0) (> (length frac-s) 0))
                      (every #'%ascii-digit-p whole-s)
                      (every #'%ascii-digit-p frac-s))
             (let ((whole (if (zerop (length whole-s)) 0 (parse-integer whole-s)))
                   (frac (if (zerop (length frac-s)) 0 (parse-integer frac-s))))
               (+ (float whole 1.0d0)
                  (/ (float frac 1.0d0)
                     (expt 10.0d0 (length frac-s))))))))))))

(defun %pa-list-sysfs-subdirs (dir-path)
  "Return sorted list of valid subdirectory names inside DIR-PATH, or NIL if absent."
  (let ((clean (%pa-trim-dir dir-path))
        (names '()))
    (handler-case
        (let ((dir (sb-posix:opendir clean)))
          (unwind-protect
               (loop for entry = (sb-posix:readdir dir)
                     until (sb-alien:null-alien entry)
                     for name = (sb-posix:dirent-name entry)
                     when (and (not (string= name "."))
                               (not (string= name ".."))
                               (%valid-sysfs-name-p name))
                       do (let* ((full (format nil "~A/~A" clean name))
                                 (st (ignore-errors (sb-posix:stat full))))
                            (when (and st (sb-posix:s-isdir (sb-posix:stat-mode st)))
                              (push name names))))
            (sb-posix:closedir dir)))
      (error () nil))
    (sort names #'string<)))

;;; ---------------------------------------------------------------------------
;;; Power Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass power-provider (host-provider)
  ()
  (:default-initargs :domain :power)
  (:documentation "Abstract host provider for power status, backlight, profiles, and sleep."))

(defgeneric provider-power-status (provider)
  (:documentation "Return an OS-POWER-STATUS snapshot of host power, battery, backlight, and profile state.")
  (:method ((provider power-provider))
    (%provider-unsupported provider :provider-power-status)))

(defgeneric provider-set-backlight (provider brightness-percent &key device)
  (:documentation "Set backlight brightness (0..100 integer percent) on DEVICE (or primary backlight).
Returns plist (:DEVICE name :BRIGHTNESS raw :MAX-BRIGHTNESS max :PERCENT pct).")
  (:method ((provider power-provider) brightness-percent &key device)
    (declare (ignore brightness-percent device))
    (%provider-unsupported provider :provider-set-backlight)))

(defgeneric provider-set-power-profile (provider profile)
  (:documentation "Set power PROFILE (:POWER-SAVER, :BALANCED, or :PERFORMANCE).
Returns plist (:PROFILE kw :MECHANISM :PLATFORM-PROFILE|:CPUFREQ :GOVERNOR str-or-nil).")
  (:method ((provider power-provider) profile)
    (declare (ignore profile))
    (%provider-unsupported provider :provider-set-power-profile)))

(defgeneric provider-suspend (provider &key state notify)
  (:documentation "Call NOTIFY with a :prepare-sleep event before sync and a :resume
or :sleep-failed event on return. A preparation error aborts sleep.")
  (:method ((provider power-provider) &key state notify)
    (declare (ignore state notify))
    (%provider-unsupported provider :provider-suspend)))

(defun %write-sleep-attribute (path mode)
  ;; Open the existing attribute in place. Never create, rename or retry a
  ;; partial state write. The write itself blocks until the kernel resumes.
  (let* ((bytes (sb-ext:string-to-octets (format nil "~(~A~)~%" mode)))
         (fd (sb-posix:open path (logior sb-posix:o-wronly sb-posix:o-trunc))))
    (unwind-protect
         (sb-sys:with-pinned-objects (bytes)
           (unless (= (length bytes) (sb-posix:write fd (sb-sys:vector-sap bytes) (length bytes)))
             (error "Short write to ~A" path)))
      (sb-posix:close fd))))

;;; ---------------------------------------------------------------------------
;;; Concrete Linux Power Provider
;;; ---------------------------------------------------------------------------

(defclass linux-power-provider (power-provider)
  ((power-supply-dir      :initarg :power-supply-dir      :reader linux-power-supply-dir
                          :initform "/sys/class/power_supply")
   (backlight-dir         :initarg :backlight-dir         :reader linux-power-backlight-dir
                          :initform "/sys/class/backlight")
   (sys-power-dir         :initarg :sys-power-dir         :reader linux-power-sys-power-dir
                          :initform "/sys/power")
   (system-root :initarg :system-root :reader %power-system-root :initform "")
   (sleep-sync :initarg :sleep-sync :reader %sleep-sync :initform #'sb-posix:sync)
   (sleep-writer :initarg :sleep-writer :reader %sleep-writer :initform #'%write-sleep-attribute)
   (last-wake :accessor %power-last-wake :initform nil)
   (platform-profile-path :initarg :platform-profile-path :reader linux-power-platform-profile-path
                          :initform "/sys/firmware/acpi/platform_profile")
   (cpufreq-dir           :initarg :cpufreq-dir           :reader linux-power-cpufreq-dir
                          :initform "/sys/devices/system/cpu/cpu0/cpufreq")
   (command-runner        :initarg :command-runner        :reader linux-power-command-runner
                          :initform nil)
   (cache-ttl-seconds     :initarg :cache-ttl-seconds     :reader linux-power-cache-ttl-seconds
                          :initform 1.5d0)
   (cache-lock            :reader   %linux-power-cache-lock
                          :initform (sb-thread:make-mutex :name "linux-power-cache"))
   (status-cache          :accessor %linux-power-status-cache    :initform nil)
   (status-cache-at       :accessor %linux-power-status-cache-at :initform nil))
  (:default-initargs :name :linux-power :domain :power)
  (:documentation "Linux sysfs-backed power, battery, backlight, sleep, and CPU profile provider."))

(defun make-linux-power-provider
    (&key (power-supply-dir "/sys/class/power_supply")
          (backlight-dir "/sys/class/backlight")
          (sys-power-dir "/sys/power")
          (system-root "")
          (sleep-sync #'sb-posix:sync)
          (sleep-writer #'%write-sleep-attribute)
          (platform-profile-path "/sys/firmware/acpi/platform_profile")
          (cpufreq-dir "/sys/devices/system/cpu/cpu0/cpufreq")
          (command-runner nil)
          (cache-ttl-seconds 1.5d0))
  "Construct a LINUX-POWER-PROVIDER with injectable sysfs paths for hermetic testing."
  (check-type power-supply-dir string)
  (check-type backlight-dir string)
  (check-type sys-power-dir string)
  (check-type system-root string)
  (check-type sleep-sync function)
  (check-type sleep-writer function)
  (check-type platform-profile-path string)
  (check-type cpufreq-dir string)
  (check-type command-runner (or null function))
  (check-type cache-ttl-seconds (real 0 *))
  (make-instance 'linux-power-provider
                 :power-supply-dir power-supply-dir
                 :backlight-dir backlight-dir
                 :sys-power-dir sys-power-dir
                 :system-root system-root
                 :sleep-sync sleep-sync :sleep-writer sleep-writer
                 :platform-profile-path platform-profile-path
                 :cpufreq-dir cpufreq-dir
                 :command-runner command-runner
                 :cache-ttl-seconds (float cache-ttl-seconds 1.0d0)))

(defun %invalidate-power-cache (provider)
  (sb-thread:with-mutex ((%linux-power-cache-lock provider))
    (setf (%linux-power-status-cache provider) nil
          (%linux-power-status-cache-at provider) nil))
  provider)

(defmethod provider-capabilities ((provider linux-power-provider))
  '(:power-status :backlight :power-profile :suspend))

(defmethod provider-health ((provider linux-power-provider))
  (let ((ps-ok (not (null (probe-file (sb-ext:parse-native-namestring (linux-power-supply-dir provider))))))
        (bl-ok (not (null (probe-file (sb-ext:parse-native-namestring (linux-power-backlight-dir provider))))))
        (sp-ok (not (null (probe-file (sb-ext:parse-native-namestring (linux-power-sys-power-dir provider))))))
        (pp-ok (not (null (probe-file (sb-ext:parse-native-namestring (linux-power-platform-profile-path provider))))))
        (cf-ok (not (null (probe-file (sb-ext:parse-native-namestring (linux-power-cpufreq-dir provider)))))))
    (list :healthy-p t
          :details (list :power-supply-dir (linux-power-supply-dir provider)
                         :power-supply-present-p ps-ok
                         :backlight-dir (linux-power-backlight-dir provider)
                         :backlight-present-p bl-ok
                         :sys-power-dir (linux-power-sys-power-dir provider)
                         :sys-power-present-p sp-ok
                         :platform-profile-present-p pp-ok
                         :cpufreq-present-p cf-ok))))

(defun %battery-status-keyword (raw)
  (cond
    ((null raw) :unknown)
    ((string-equal raw "Charging") :charging)
    ((string-equal raw "Discharging") :discharging)
    ((string-equal raw "Full") :full)
    ((string-equal raw "Not charging") :not-charging)
    (t :unknown)))

(defun %counter-percent (now full empty)
  ;; Keep the units paired. A zero denominator or disconnected meter is
  ;; unknown, not a reason to estimate capacity from LiFePO4 voltage.
  (when (and (integerp now) (integerp full) (integerp empty)
             (<= 0 empty now full) (< empty full))
    (round (* 100 (- now empty)) (- full empty))))

(defun %read-power-supplies (power-supply-dir)
  "Return (VALUES ac-online-p batteries) from system supplies only."
  (let ((base (%pa-trim-dir power-supply-dir))
        (ac :unknown) (batteries nil))
    (dolist (name (%pa-list-sysfs-subdirs base))
      (labels ((attr (file)
                 (%pa-read-trimmed-file (format nil "~A/~A/~A" base name file)))
               (number-at (file) (%pa-parse-int-or-nil (attr file)))
               (counter (kind)
                 (%counter-percent (number-at (concatenate 'string kind "_now"))
                                   (number-at (concatenate 'string kind "_full"))
                                   (or (number-at (concatenate 'string kind "_empty")) 0))))
        (unless (or (string-equal (attr "scope") "Device") (equal "0" (attr "present")))
          (let ((type (attr "type")))
            (cond
              ((member type '("Mains" "USB" "USB_C" "USB_PD" "USB_PD_DRP") :test #'string-equal)
               (case (number-at "online")
                 (1 (setf ac t))
                 (0 (unless (eq ac t) (setf ac nil)))))
              ((string-equal type "Battery")
               (let* ((capacity (number-at "capacity"))
                      (now (number-at "energy_now"))
                      (full (number-at "energy_full"))
                      (voltage (number-at "voltage_now"))
                      (power (or (number-at "power_now")
                                 (when (and voltage (plusp voltage))
                                   (let ((current (number-at "current_now")))
                                     (when current (round (* (abs current) voltage) 1000000)))))))
                 (push (list :name name :status (%battery-status-keyword (attr "status"))
                             :capacity (or (and (typep capacity '(integer 0 100)) capacity)
                                           (%counter-percent now full (or (number-at "energy_empty") 0))
                                           (counter "charge"))
                             :voltage-uv voltage :power-uw power
                             :energy-now-uwh now :energy-full-uwh full)
                       batteries))))))))
    ;; Some controllers (including reform2_lpc) expose only a battery.
    ;; Never treat Full, Not charging or conflicting readings as a source.
    (when (and (eq ac :unknown) batteries)
      (cond ((every (lambda (b) (eq :discharging (getf b :status))) batteries) (setf ac nil))
            ((every (lambda (b) (eq :charging (getf b :status))) batteries) (setf ac t))))
    (values ac (nreverse batteries))))

(defun %sleep-options (dir file allowed)
  "Read a kernel choice list, including its optional [active] choice.
Only known tokens become keywords. Never turn diagnostic modes into actions."
  (let ((line (%pa-read-trimmed-file (format nil "~A/~A" dir file)))
        (choices nil) (active nil))
    (dolist (token (and line (%hostd-split-whitespace line)))
      (let* ((selected (and (> (length token) 2) (char= (char token 0) #\[)
                            (char= (char token (1- (length token))) #\])))
             (name (if selected (subseq token 1 (1- (length token))) token))
             (mode (find name allowed :test #'string-equal)))
        (when mode
          (pushnew mode choices)
          (when selected (setf active mode)))))
    (values (nreverse choices) active)))

(defun %hibernate-mode (modes active)
  (or (and (member active '(:platform :shutdown)) active)
      (find :platform modes) (find :shutdown modes)))

(defun %configured-resume-device-p (device)
  (let ((colon (and device (position #\: device))))
    (and colon (< 0 colon (1- (length device)))
         (every #'%ascii-digit-p (subseq device 0 colon))
         (every #'%ascii-digit-p (subseq device (1+ colon)))
         (plusp (parse-integer device :end colon)))))

(defun %pa-split-whitespace (text)
  (when (stringp text)
    (let ((tokens '())
          (start nil)
          (len (length text)))
      (dotimes (i len)
        (let ((ws (member (char text i) '(#\Space #\Tab #\Newline #\Return))))
          (cond
            ((and (not ws) (null start)) (setf start i))
            ((and ws start)
             (push (subseq text start i) tokens)
             (setf start nil)))))
      (when start
        (push (subseq text start len) tokens))
      (nreverse tokens))))

(defun %resume-storage (root device offset)
  "Verify the initrd handoff against the currently active swap, in KiB."
  (unless (%configured-resume-device-p device) (return-from %resume-storage :unconfigured))
  (unless (eql 0 offset) (return-from %resume-storage :invalid-offset))
  (flet ((path (file) (concatenate 'string root file)))
    (let* ((record (%pa-split-whitespace (%pa-read-trimmed-file (path "/run/lilac-resume"))))
           (partition (first record))
           (name (and partition (uiop:string-prefix-p "/dev/" partition) (subseq partition 5))))
      (unless (and (= 2 (length record)) (equal device (second record))
                   (%valid-sysfs-name-p name)
                   (not (uiop:string-prefix-p "zram" name))
                   (equal device (%pa-read-trimmed-file (path (format nil "/sys/class/block/~A/dev" name))))
                   (plusp (or (%pa-parse-int-or-nil
                               (%pa-read-trimmed-file (path (format nil "/sys/class/block/~A/partition" name)))) 0)))
        (return-from %resume-storage :unverified))
      (let* ((mem (%pa-split-whitespace (%pa-read-trimmed-file (path "/proc/meminfo"))))
             (total (and (equal (first mem) "MemTotal:") (equal (third mem) "kB")
                         (%pa-parse-int-or-nil (second mem)))))
        (with-open-file (in (path "/proc/swaps") :if-does-not-exist nil)
          (when in
            (loop for line = (read-line in nil) while line
                  for fields = (%pa-split-whitespace line)
                  when (and (equal partition (first fields)) (equal "partition" (second fields)))
                    do (let ((size (%pa-parse-int-or-nil (third fields)))
                             (used (%pa-parse-int-or-nil (fourth fields))))
                         (return-from %resume-storage
                           (if (and total (plusp total) size used (<= 0 used size)
                                    (>= (- size used) total))
                               :ready :insufficient-space))))))
        :inactive))))

(defun %sleep-capabilities (provider)
  (let ((dir (%pa-trim-dir (linux-power-sys-power-dir provider))))
    (multiple-value-bind (mem-modes mem-mode)
        (%sleep-options dir "mem_sleep" '(:s2idle :shallow :deep))
      (multiple-value-bind (disk-modes disk-mode)
          (%sleep-options dir "disk" '(:platform :shutdown :suspend :reboot :test_resume))
        (let* ((states (%sleep-options dir "state" '(:freeze :standby :mem :disk)))
               (resume (%pa-read-trimmed-file (format nil "~A/resume" dir)))
               (offset (%pa-parse-int-or-nil (%pa-read-trimmed-file (format nil "~A/resume_offset" dir))))
               (storage (handler-case (%resume-storage (%power-system-root provider) resume offset)
                          (error () :unverified)))
               (targets
                 (append (when (member :freeze states) '(:freeze))
                         (when (member :mem states)
                           (cons :mem (when mem-mode
                                        (remove :shallow mem-modes))))
                         ;; Without a configured restore device a successful
                         ;; power-off could still lose the user's session.
                         (when (and (member :disk states) disk-mode
                                    (eq storage :ready))
                           (append (when (%hibernate-mode disk-modes disk-mode) '(:disk))
                                   (when (and (member :mem states) (member :suspend disk-modes))
                                     '(:hybrid-sleep)))))))
          (list :backend :sysfs :states states :mem-modes mem-modes :mem-mode mem-mode
                :disk-modes disk-modes :disk-mode disk-mode :resume-device resume
                :resume-offset offset :resume-storage storage :targets targets))))))

(defun %external-display-active-p (provider)
  (let ((base (concatenate 'string (%power-system-root provider) "/sys/class/drm")))
    (loop for name in (%pa-list-sysfs-subdirs base)
          for dash = (position #\- name)
          thereis (and dash (uiop:string-prefix-p "card" name)
                       (some (lambda (prefix) (uiop:string-prefix-p prefix (subseq name dash)))
                             '("-DP-" "-HDMI-" "-DVI-" "-VGA-" "-USB-" "-Virtual-"))
                       (equal "enabled" (%pa-read-trimmed-file (format nil "~A/~A/enabled" base name)))))))

(defun %read-backlights (backlight-dir)
  (let ((base (%pa-trim-dir backlight-dir))
        (entries '()))
    (dolist (name (%pa-list-sysfs-subdirs base))
      (let ((cur (%pa-parse-int-or-nil
                  (%pa-read-trimmed-file (format nil "~A/~A/brightness" base name))))
            (max-b (%pa-parse-int-or-nil
                    (%pa-read-trimmed-file (format nil "~A/~A/max_brightness" base name)))))
        (when (and (integerp cur) (>= cur 0)
                   (integerp max-b) (> max-b 0))
          (let ((pct (min 100 (max 0 (round (* 100 cur) max-b)))))
            (push (list :name name
                        :brightness cur
                        :max-brightness max-b
                        :percent pct)
                  entries)))))
    (nreverse entries)))

(defun %platform-profile-string->keyword (raw)
  (cond
    ((null raw) nil)
    ((or (string-equal raw "low-power")
         (string-equal raw "quiet")
         (string-equal raw "cool"))
     :power-saver)
    ((or (string-equal raw "balanced")
         (string-equal raw "balanced-performance"))
     :balanced)
    ((string-equal raw "performance") :performance)
    (t nil)))

(defun %resolve-platform-profile-value (plat-path profile)
  "Select a kernel-supported platform_profile token using sibling
platform_profile_choices when present (e.g. ASUS Z13 uses 'quiet' rather than
'low-power'). Falls back to standard defaults when _choices is absent."
  (let* ((candidates (ecase profile
                       (:power-saver '("low-power" "quiet" "cool"))
                       (:balanced '("balanced" "balanced-performance"))
                       (:performance '("performance"))))
         (choices-raw (%pa-read-trimmed-file (format nil "~A_choices" plat-path)))
         (available (%pa-split-whitespace choices-raw)))
    (if available
        (or (find-if (lambda (cand) (member cand available :test #'string-equal))
                     candidates)
            (first candidates))
        (first candidates))))

(defun %governor-string->profile (gov)
  (cond
    ((null gov) :unknown)
    ((string-equal gov "powersave") :power-saver)
    ((string-equal gov "performance") :performance)
    ((or (string-equal gov "schedutil")
         (string-equal gov "ondemand")
         (string-equal gov "conservative"))
     :balanced)
    (t :unknown)))

(defun %read-cpu-governor (cpufreq-dir)
  (let ((raw (%pa-read-trimmed-file (format nil "~A/scaling_governor" (%pa-trim-dir cpufreq-dir)))))
    (when (and raw (> (length raw) 0))
      raw)))

(defmethod provider-power-status ((provider linux-power-provider))
  (let ((ttl (linux-power-cache-ttl-seconds provider)))
    (when (> ttl 0.0d0)
      (let ((now (%hostd-monotonic-seconds)))
        (sb-thread:with-mutex ((%linux-power-cache-lock provider))
          (let ((cached-at (%linux-power-status-cache-at provider)))
            (when (and cached-at (< (- now cached-at) ttl))
              (return-from provider-power-status
                (%linux-power-status-cache provider)))))))
    (multiple-value-bind (ac-online batteries)
        (%read-power-supplies (linux-power-supply-dir provider))
      (let* ((caps (%sleep-capabilities provider))
             (backlights (%read-backlights (linux-power-backlight-dir provider)))
             (governor (%read-cpu-governor (linux-power-cpufreq-dir provider)))
             (plat-raw (%pa-read-trimmed-file (linux-power-platform-profile-path provider)))
             (profile (or (%platform-profile-string->keyword plat-raw)
                          (%governor-string->profile governor)))
             (status (make-instance 'os-power-status
                                    :ac-online-p ac-online
                                    :batteries batteries
                                    :sleep-states (getf caps :states)
                                    :sleep-mode (getf caps :mem-mode)
                                    :sleep-capabilities caps
                                    :last-wake (%power-last-wake provider)
                                    :backlights backlights
                                    :cpu-governor governor
                                    :profile profile)))
        (when (> ttl 0.0d0)
          (let ((now (%hostd-monotonic-seconds)))
            (sb-thread:with-mutex ((%linux-power-cache-lock provider))
              (setf (%linux-power-status-cache provider) status
                    (%linux-power-status-cache-at provider) now))))
        status))))

(defmethod provider-set-backlight ((provider linux-power-provider) brightness-percent &key device)
  (unless (%valid-backlight-percent-p brightness-percent)
    (error "Invalid backlight brightness ~S (expected integer 0..100)" brightness-percent))
  (when (and device (not (%valid-sysfs-name-p device)))
    (error "Invalid backlight device name ~S" device))
  (let* ((base (%pa-trim-dir (linux-power-backlight-dir provider)))
         (backlights (%read-backlights base))
         (target (if device
                     (find device backlights
                           :key (lambda (b) (getf b :name))
                           :test #'string=)
                     (first backlights))))
    (unless target
      (if device
          (error "Backlight device ~A not found under ~A" device base)
          (error "No backlight devices found under ~A" base)))
    (let* ((name (getf target :name))
           (max-b (getf target :max-brightness))
           (raw (min max-b (max 0 (round (* max-b brightness-percent) 100))))
           (brightness-path (format nil "~A/~A/brightness" base name)))
      (%pa-write-sysfs-value brightness-path (format nil "~D~%" raw))
      (%invalidate-power-cache provider)
      (list :device name
            :brightness raw
            :max-brightness max-b
            :percent brightness-percent))))

(defmethod provider-set-power-profile ((provider linux-power-provider) profile)
  (unless (%valid-power-profile-p profile)
    (error "Invalid power profile ~S (expected :POWER-SAVER, :BALANCED, or :PERFORMANCE)" profile))
  (let* ((plat-path (linux-power-platform-profile-path provider))
         (gov-path (format nil "~A/scaling_governor" (%pa-trim-dir (linux-power-cpufreq-dir provider)))))
    (cond
      ((probe-file (sb-ext:parse-native-namestring plat-path))
       (let ((val (%resolve-platform-profile-value plat-path profile)))
         (%pa-write-sysfs-value plat-path (format nil "~A~%" val))
         (%invalidate-power-cache provider)
         (list :profile profile
               :mechanism :platform-profile
               :governor (%read-cpu-governor (linux-power-cpufreq-dir provider)))))
      ((probe-file (sb-ext:parse-native-namestring gov-path))
       (let ((gov (ecase profile
                    (:power-saver "powersave")
                    (:balanced "schedutil")
                    (:performance "performance"))))
         (%pa-write-sysfs-value gov-path (format nil "~A~%" gov))
         (%invalidate-power-cache provider)
         (list :profile profile
               :mechanism :cpufreq
               :governor gov)))
      (t
       (error "No writable platform_profile (~A) or cpufreq governor (~A) found"
              plat-path gov-path)))))

(defun %sleep-plan (target caps)
  "Return the kernel state and optional selector, requested and original modes."
  (unless (member target (getf caps :targets))
    (error "Sleep target ~S unavailable (supported ~S~A)" target (getf caps :targets)
           (if (member target '(:disk :hybrid-sleep))
               ", check disk modes and the configured resume device" "")))
  (ecase target
    ((:mem :freeze) target)
    ((:s2idle :deep) (values :mem "mem_sleep" target (getf caps :mem-mode)))
    ((:disk :hybrid-sleep)
     (let ((active (getf caps :disk-mode)))
       (values :disk "disk" (if (eq target :disk)
                                (%hibernate-mode (getf caps :disk-modes) active)
                                :suspend)
               active)))))

(defmethod provider-suspend ((provider linux-power-provider) &key (state :mem) notify)
  (let ((dir (%pa-trim-dir (linux-power-sys-power-dir provider)))
        (wake nil))
    ;; Bypass the status TTL. Check the current kernel choices before locking.
    (multiple-value-bind (kernel selector mode previous)
        (%sleep-plan state (%sleep-capabilities provider))
      (flet ((write-mode (file value)
               (funcall (%sleep-writer provider) (format nil "~A/~A" dir file) value))
             (announce (event)
               (when notify
                 (funcall notify (list :event event :state state
                                       :time (or wake (get-universal-time)))))))
        (unwind-protect
             (progn
               (announce :prepare-sleep)
               (funcall (%sleep-sync provider))
               ;; Lock callbacks and sync can take seconds. Swap may have
               ;; filled or been disabled since the initial capability probe.
               (when (eq kernel :disk)
                 (%sleep-plan state (%sleep-capabilities provider)))
               (when (and selector (not (eq mode previous))) (write-mode selector mode))
               (unwind-protect
                    (progn
                      (write-mode "state" kernel)
                      (setf wake (get-universal-time) (%power-last-wake provider) wake))
                 (when (and selector (not (eq mode previous))) (write-mode selector previous)))
               (list :accepted t :state state :wake-time wake))
          (%invalidate-power-cache provider)
          (announce (if wake :resume :sleep-failed)))))))

;;; ---------------------------------------------------------------------------
;;; Audio Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass audio-provider (host-provider)
  ()
  (:default-initargs :domain :audio)
  (:documentation "Abstract host provider for PipeWire/WirePlumber and ALSA audio status/control."))

(defgeneric provider-audio-status (provider &key runtime-dir)
  (:documentation "Return an OS-AUDIO-STATUS snapshot (PipeWire sinks/sources and ALSA cards).")
  (:method ((provider audio-provider) &key runtime-dir)
    (declare (ignore runtime-dir))
    (%provider-unsupported provider :provider-audio-status)))

(defgeneric provider-set-audio-volume (provider node-id volume &key runtime-dir)
  (:documentation "Set volume on NODE-ID (float 0.0..1.5 or integer percent 0..150).")
  (:method ((provider audio-provider) node-id volume &key runtime-dir)
    (declare (ignore node-id volume runtime-dir))
    (%provider-unsupported provider :provider-set-audio-volume)))

(defgeneric provider-set-audio-mute (provider node-id muted &key runtime-dir)
  (:documentation "Set mute state (T, NIL, or :TOGGLE) on NODE-ID.")
  (:method ((provider audio-provider) node-id muted &key runtime-dir)
    (declare (ignore node-id muted runtime-dir))
    (%provider-unsupported provider :provider-set-audio-mute)))

(defgeneric provider-set-default-audio-node (provider node-id &key runtime-dir)
  (:documentation "Set default PipeWire/WirePlumber audio sink or source to integer NODE-ID.")
  (:method ((provider audio-provider) node-id &key runtime-dir)
    (declare (ignore node-id runtime-dir))
    (%provider-unsupported provider :provider-set-default-audio-node)))

;;; ---------------------------------------------------------------------------
;;; Pure Audio Parsers (unit-testable, side-effect free)
;;; ---------------------------------------------------------------------------

(defun %wpctl-tree-char-p (ch)
  (let ((code (char-code ch)))
    (or (member ch '(#\Space #\Tab #\Return #\| #\+ #\- #\`))
        (= code #x2500)   ; ─
        (= code #x2502)   ; │
        (= code #x2514)   ; └
        (= code #x251C)))) ; ├

(defun %wpctl-strip-tree-prefix (line)
  (let ((len (length line))
        (i 0))
    (loop while (and (< i len) (%wpctl-tree-char-p (char line i)))
          do (incf i))
    (string-right-trim '(#\Space #\Tab #\Return) (subseq line i))))

(defun %wpctl-parse-node-line (stripped kind)
  "Parse a stripped `wpctl status` node line such as:
\"*   47. Built-in Audio Analog Stereo [vol: 0.75]\"
or \"52. HDMI Stereo [vol: 0.50 MUTED]\" into an OS-AUDIO-NODE, or NIL."
  (when (> (length stripped) 0)
    (let ((default-p nil)
          (s stripped))
      (when (char= (char s 0) #\*)
        (setf default-p t
              s (string-left-trim '(#\Space #\Tab) (subseq s 1))))
      (let ((dot (position #\. s)))
        (when (and dot (> dot 0)
                   (every #'%ascii-digit-p (subseq s 0 dot)))
          (let* ((id (parse-integer (subseq s 0 dot)))
                 (rest (string-trim '(#\Space #\Tab) (subseq s (1+ dot))))
                 (vol-pos (search "[vol:" rest :test #'char-equal :from-end t))
                 (vol-end (and vol-pos (position #\] rest :start (+ vol-pos 5))))
                 (name (string-trim '(#\Space #\Tab)
                                    (if (and vol-pos vol-end)
                                        (subseq rest 0 vol-pos)
                                        rest)))
                 (volume nil)
                 (muted-p nil))
            (when (and vol-pos vol-end)
              (let* ((inside (subseq rest (+ vol-pos 5) vol-end))
                     (tokens (%hostd-split-whitespace inside)))
                (when tokens
                  (setf volume (%pa-parse-decimal-float (first tokens)))
                  (setf muted-p (not (null (some (lambda (tok)
                                                   (search "MUTED" tok :test #'char-equal))
                                                 (rest tokens))))))))
            (when (> (length name) 0)
              (make-instance 'os-audio-node
                             :id id
                             :name name
                             :kind kind
                             :volume volume
                             :muted-p (and muted-p t)
                             :default-p (and default-p t)
                             :state :unknown
                             :metadata nil))))))))

(defun parse-wpctl-status (text)
  "Parse `wpctl status` TEXT and return (VALUES sinks sources) where each is a
list of OS-AUDIO-NODE objects from the Audio -> Sinks: and Sources: sections."
  (let ((top-section nil)
        (sub-section nil)
        (sinks '())
        (sources '()))
    (dolist (line (%hostd-split-lines text))
      (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
        (cond
          ((zerop (length trimmed))
           nil)
          ;; Top-level section header starts at column 0 with an ASCII letter.
          ((and (> (length line) 0)
                (alpha-char-p (char line 0)))
           (let ((clean-top (string-right-trim ":" trimmed)))
             (if (string-equal clean-top "Audio")
                 (setf top-section :audio sub-section nil)
                 (setf top-section :other sub-section nil))))
          ((eq top-section :audio)
           (let ((stripped (%wpctl-strip-tree-prefix line)))
             (cond
               ((zerop (length stripped))
                nil)
               ((string-equal stripped "Sinks:")
                (setf sub-section :sinks))
               ((string-equal stripped "Sources:")
                (setf sub-section :sources))
               ((and (> (length stripped) 1)
                     (char= (char stripped (1- (length stripped))) #\:)
                     (not (char= (char stripped 0) #\*))
                     (not (%ascii-digit-p (char stripped 0))))
                (setf sub-section :other))
               ((eq sub-section :sinks)
                (let ((node (%wpctl-parse-node-line stripped :sink)))
                  (when node (push node sinks))))
               ((eq sub-section :sources)
                (let ((node (%wpctl-parse-node-line stripped :source)))
                  (when node (push node sources))))))))))
    (values (nreverse sinks) (nreverse sources))))

(defun parse-wpctl-volume (text)
  "Parse `wpctl get-volume` output such as \"Volume: 0.65 [MUTED]\".
Returns (VALUES volume-double-float muted-p), or (VALUES NIL NIL) if unparseable."
  (dolist (line (%hostd-split-lines text))
    (let ((pos (search "Volume:" line :test #'char-equal)))
      (when pos
        (let* ((after (subseq line (+ pos 7)))
               (tokens (%hostd-split-whitespace after))
               (vol (and tokens (%pa-parse-decimal-float (first tokens)))))
          (when vol
            (let ((muted (not (null (some (lambda (tok)
                                            (search "MUTED" tok :test #'char-equal))
                                          (rest tokens))))))
              (return-from parse-wpctl-volume (values vol muted))))))))
  (values nil nil))

(defun %parse-asound-card-header (line)
  "Parse a `/proc/asound/cards` header line like:
\" 0 [PCH            ]: HDA-Intel - HDA Intel PCH\"
Returns (VALUES index id name) or (VALUES NIL NIL NIL)."
  (let* ((trimmed (string-left-trim '(#\Space #\Tab) line))
         (len (length trimmed)))
    (when (> len 0)
      (let ((i 0))
        (loop while (and (< i len) (%ascii-digit-p (char trimmed i)))
              do (incf i))
        (when (> i 0)
          (let* ((idx (parse-integer (subseq trimmed 0 i)))
                 (rest (string-left-trim '(#\Space #\Tab) (subseq trimmed i))))
            (when (and (> (length rest) 0) (char= (char rest 0) #\[))
              (let* ((close (position #\] rest :start 1))
                     (colon (and close (position #\: rest :start (1+ close)))))
                (when (and close colon)
                  (let ((id (string-trim '(#\Space #\Tab) (subseq rest 1 close)))
                        (name (string-trim '(#\Space #\Tab #\Return) (subseq rest (1+ colon)))))
                    (when (> (length id) 0)
                      (return-from %parse-asound-card-header
                        (values idx id name))))))))))
      (values nil nil nil))))

(defun parse-proc-asound-cards (text)
  "Parse `/proc/asound/cards` TEXT into a list of plists:
(:INDEX int :ID str :NAME str :DESCRIPTION str)."
  (let ((cards '())
        (current nil))
    (dolist (line (%hostd-split-lines text))
      (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
        (unless (zerop (length trimmed))
          (multiple-value-bind (idx id name) (%parse-asound-card-header line)
            (cond
              (idx
               (when current
                 (push current cards))
               (setf current (list :index idx
                                   :id id
                                   :name name
                                   :description "")))
              ((and current
                    (not (and (>= (length trimmed) 3)
                              (string= (subseq trimmed 0 3) "---"))))
               (let ((prev (getf current :description)))
                 (setf (getf current :description)
                       (if (zerop (length prev))
                           trimmed
                           (format nil "~A ~A" prev trimmed))))))))))
    (when current
      (push current cards))
    (nreverse cards)))

;;; ---------------------------------------------------------------------------
;;; Concrete Linux Audio Provider (PipeWire/wpctl + ALSA fallback)
;;; ---------------------------------------------------------------------------

(defclass linux-audio-provider (audio-provider)
  ((wpctl-path          :initarg :wpctl-path          :reader linux-audio-wpctl-path
                        :initform "/usr/bin/wpctl")
   (asound-cards-path   :initarg :asound-cards-path   :reader linux-audio-asound-cards-path
                        :initform "/proc/asound/cards")
   (default-runtime-dir :initarg :default-runtime-dir :reader linux-audio-default-runtime-dir
                        :initform nil)
   (command-runner      :initarg :command-runner      :reader linux-audio-command-runner
                        :initform nil)
   (cache-ttl-seconds   :initarg :cache-ttl-seconds   :reader linux-audio-cache-ttl-seconds
                        :initform 1.5d0)
   (cache-lock          :reader   %linux-audio-cache-lock
                        :initform (sb-thread:make-mutex :name "linux-audio-cache"))
   (status-cache        :reader   %linux-audio-status-cache
                        :initform (make-hash-table :test #'equal)))
  (:default-initargs :name :linux-audio :domain :audio)
  (:documentation "Linux PipeWire/WirePlumber (wpctl) + /proc/asound/cards audio provider."))

(defun make-linux-audio-provider
    (&key (wpctl-path "/usr/bin/wpctl")
          (asound-cards-path "/proc/asound/cards")
          (default-runtime-dir nil)
          (command-runner nil)
          (cache-ttl-seconds 1.5d0))
  "Construct a LINUX-AUDIO-PROVIDER with injectable paths and command runner."
  (check-type wpctl-path string)
  (check-type asound-cards-path string)
  (unless (%valid-runtime-dir-p default-runtime-dir)
    (error "Invalid :default-runtime-dir ~S (must be NIL or safe absolute path)" default-runtime-dir))
  (check-type command-runner (or null function))
  (check-type cache-ttl-seconds (real 0 *))
  (make-instance 'linux-audio-provider
                 :wpctl-path wpctl-path
                 :asound-cards-path asound-cards-path
                 :default-runtime-dir default-runtime-dir
                 :command-runner command-runner
                 :cache-ttl-seconds (float cache-ttl-seconds 1.0d0)))

(defun %invalidate-audio-cache (provider)
  (sb-thread:with-mutex ((%linux-audio-cache-lock provider))
    (clrhash (%linux-audio-status-cache provider)))
  provider)

(defmethod provider-capabilities ((provider linux-audio-provider))
  '(:audio-status :audio-volume :audio-mute :audio-default))

(defun %executable-file-p (path)
  (and (stringp path)
       (> (length path) 0)
       (probe-file (sb-ext:parse-native-namestring path))
       (ignore-errors (zerop (sb-posix:access path sb-posix:x-ok)))))

(defmethod provider-health ((provider linux-audio-provider))
  (let ((wpctl-ok (or (not (null (linux-audio-command-runner provider)))
                      (not (null (%executable-file-p (linux-audio-wpctl-path provider))))))
        (cards-ok (not (null (probe-file (sb-ext:parse-native-namestring
                                          (linux-audio-asound-cards-path provider)))))))
    (list :healthy-p t
          :details (list :wpctl-path (linux-audio-wpctl-path provider)
                         :wpctl-present-p wpctl-ok
                         :asound-cards-path (linux-audio-asound-cards-path provider)
                         :asound-cards-present-p cards-ok
                         :default-runtime-dir (linux-audio-default-runtime-dir provider)))))

(defun %audio-resolve-runtime-dir (provider runtime-dir)
  (unless (%valid-runtime-dir-p runtime-dir)
    (error "Invalid :runtime-dir ~S (must be NIL or safe absolute path without '..')" runtime-dir))
  (or runtime-dir
      (linux-audio-default-runtime-dir provider)
      (let ((env (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
        (when (and env (> (length env) 0) (%valid-runtime-dir-p env))
          env))))

(defun %audio-run-wpctl (provider wpctl-args runtime-dir)
  "Execute `wpctl` with WPCTL-ARGS without a shell.
When an effective runtime-dir is resolved, invokes `/usr/bin/env XDG_RUNTIME_DIR=<dir> <wpctl> ...`.
Returns (VALUES exit-code-or-nil output-string)."
  (let* ((eff-dir (%audio-resolve-runtime-dir provider runtime-dir))
         (wpctl (linux-audio-wpctl-path provider))
         (runner (linux-audio-command-runner provider)))
    (multiple-value-bind (binary argv)
        (if eff-dir
            (values (or (%find-executable '("env")) "/usr/bin/env")
                    (list* (format nil "XDG_RUNTIME_DIR=~A" eff-dir)
                           wpctl
                           wpctl-args))
            (values wpctl wpctl-args))
      (if runner
          (handler-case
              (funcall runner binary argv)
            (error (c)
              (values nil (princ-to-string c))))
          (if (and (%executable-file-p wpctl)
                   (%executable-file-p binary))
              (handler-case
                  (%run-program-capture binary argv)
                (error (c)
                  (values nil (princ-to-string c))))
              (values nil "wpctl executable not found"))))))

(defun %audio-node-id->arg (node-id)
  (if (integerp node-id)
      (princ-to-string node-id)
      node-id))

(defmethod provider-audio-status ((provider linux-audio-provider) &key runtime-dir)
  (let* ((eff-dir (%audio-resolve-runtime-dir provider runtime-dir))
         (cache-key (or eff-dir :default))
         (ttl (linux-audio-cache-ttl-seconds provider)))
    (when (> ttl 0.0d0)
      (let ((now (%hostd-monotonic-seconds)))
        (sb-thread:with-mutex ((%linux-audio-cache-lock provider))
          (let ((entry (gethash cache-key (%linux-audio-status-cache provider))))
            (when (and entry (< (- now (cdr entry)) ttl))
              (return-from provider-audio-status (car entry)))))))
    (let* ((cards-text (%pa-read-whole-file (linux-audio-asound-cards-path provider)))
           (cards (if cards-text (parse-proc-asound-cards cards-text) nil))
           (status
             (multiple-value-bind (code output)
                 (%audio-run-wpctl provider '("status") eff-dir)
               (if (eql code 0)
                   (multiple-value-bind (sinks sources) (parse-wpctl-status (or output ""))
                     (let ((def-sink (find-if #'os-audio-node-default-p sinks))
                           (def-source (find-if #'os-audio-node-default-p sources)))
                       (make-instance 'os-audio-status
                                      :backend-kind :pipewire
                                      :sinks sinks
                                      :sources sources
                                      :cards cards
                                      :default-sink (and def-sink (os-audio-node-id def-sink))
                                      :default-source (and def-source (os-audio-node-id def-source)))))
                   (make-instance 'os-audio-status
                                  :backend-kind (if cards :alsa-readonly :none)
                                  :sinks nil
                                  :sources nil
                                  :cards cards
                                  :default-sink nil
                                  :default-source nil)))))
      (when (> ttl 0.0d0)
        (let ((now (%hostd-monotonic-seconds)))
          (sb-thread:with-mutex ((%linux-audio-cache-lock provider))
            (setf (gethash cache-key (%linux-audio-status-cache provider))
                  (cons status now)))))
      status)))

(defmethod provider-set-audio-volume ((provider linux-audio-provider) node-id volume &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias t)
    (error "Invalid audio node-id ~S (expected positive integer or @DEFAULT_AUDIO_SINK@/@DEFAULT_AUDIO_SOURCE@)"
           node-id))
  (let ((norm (%normalize-audio-volume volume))
        (eff-dir (%audio-resolve-runtime-dir provider runtime-dir)))
    (unless norm
      (error "Invalid audio volume ~S (expected float 0.0..1.5 or integer percent 0..150)" volume))
    (let* ((id-arg (%audio-node-id->arg node-id))
           (vol-arg (format nil "~,2F" norm)))
      (multiple-value-bind (code output)
          (%audio-run-wpctl provider (list "set-volume" id-arg vol-arg) eff-dir)
        (%invalidate-audio-cache provider)
        (unless (eql code 0)
          (error "wpctl set-volume ~A ~A failed (exit ~S): ~A"
                 id-arg vol-arg code
                 (string-trim '(#\Space #\Tab #\Newline #\Return) (or output ""))))
        (list :ok t
              :node-id node-id
              :volume norm)))))

(defmethod provider-set-audio-mute ((provider linux-audio-provider) node-id muted &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias t)
    (error "Invalid audio node-id ~S (expected positive integer or @DEFAULT_AUDIO_SINK@/@DEFAULT_AUDIO_SOURCE@)"
           node-id))
  (unless (%valid-audio-mute-p muted)
    (error "Invalid mute value ~S (expected T, NIL, or :TOGGLE)" muted))
  (let* ((eff-dir (%audio-resolve-runtime-dir provider runtime-dir))
         (id-arg (%audio-node-id->arg node-id))
         (mute-arg (cond
                     ((eq muted :toggle) "toggle")
                     (muted "1")
                     (t "0"))))
    (multiple-value-bind (code output)
        (%audio-run-wpctl provider (list "set-mute" id-arg mute-arg) eff-dir)
      (%invalidate-audio-cache provider)
      (unless (eql code 0)
        (error "wpctl set-mute ~A ~A failed (exit ~S): ~A"
               id-arg mute-arg code
               (string-trim '(#\Space #\Tab #\Newline #\Return) (or output ""))))
      (list :ok t
            :node-id node-id
            :muted muted))))

(defmethod provider-set-default-audio-node ((provider linux-audio-provider) node-id &key runtime-dir)
  (unless (%valid-audio-node-id-p node-id :allow-default-alias nil)
    (error "Invalid audio node-id ~S (expected positive integer)" node-id))
  (let* ((eff-dir (%audio-resolve-runtime-dir provider runtime-dir))
         (id-arg (%audio-node-id->arg node-id)))
    (multiple-value-bind (code output)
        (%audio-run-wpctl provider (list "set-default" id-arg) eff-dir)
      (%invalidate-audio-cache provider)
      (unless (eql code 0)
        (error "wpctl set-default ~A failed (exit ~S): ~A"
               id-arg code
               (string-trim '(#\Space #\Tab #\Newline #\Return) (or output ""))))
      (list :ok t
            :node-id node-id))))
