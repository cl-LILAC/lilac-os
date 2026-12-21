(in-package #:cl-user)

(defpackage #:cl-lblm-power-audio-tests
  (:use #:cl #:cl-lblm))

(in-package #:cl-lblm-power-audio-tests)

(defvar *pass* 0)
(defvar *fail* 0)

(defmacro check (desc form)
  `(if ,form
       (progn (incf *pass*) (format t "  [PASS] ~A~%" ,desc))
       (progn (incf *fail*) (format t "  [FAIL] ~A~%" ,desc))))

(defmacro signals (type form)
  `(handler-case (progn ,form nil)
     (,type (condition) condition)))

(defun write-fixture (path text)
  (let ((native (sb-ext:parse-native-namestring path)))
    (ensure-directories-exist native)
    (with-open-file (out native :direction :output :if-exists :supersede
                                :if-does-not-exist :create
                                :external-format :utf-8)
      (write-string text out))))

(defun read-fixture-trimmed (path)
  (with-open-file (in (sb-ext:parse-native-namestring path)
                      :direction :input :external-format :utf-8)
    (string-trim '(#\Space #\Tab #\Newline #\Return) (read-line in nil ""))))

(defun approx= (a b &optional (eps 1.0d-4))
  (and (realp a) (realp b) (< (abs (- a b)) eps)))

;;; ---------------------------------------------------------------------------
;;; 1. Pure Audio Parsers
;;; ---------------------------------------------------------------------------

(defun test-pure-audio-parsers ()
  (let ((wpctl-sample
          (format nil "PipeWire 'pipewire-0' [1.2.6, alice@lilac, cookie:12345]~%~
                        └─ Clients:~%~
                               32. WirePlumber                         [1.2.6, alice@lilac, pid:123]~%~
                       ~%~
                       Audio~%~
                        ├─ Devices:~%~
                        │      42. Built-in Audio                      [alsa]~%~
                        │~%~
                        ├─ Sinks:~%~
                        │  *   47. Built-in Audio Analog Stereo        [vol: 0.75]~%~
                        │      52. HDMI / DisplayPort Stereo           [vol: 0.50 MUTED]~%~
                        │~%~
                        ├─ Sources:~%~
                        │  *   48. Built-in Audio Analog Stereo        [vol: 1.00]~%~
                        │      55. USB Microphone Mono                 [vol: 0.80 MUTED]~%~
                        │~%~
                        ├─ Filters:~%~
                        │~%~
                        └─ Streams:~%~
                               60. Firefox~%~
                       ~%~
                       Video~%~
                        ├─ Sinks:~%~
                        │  *   70. Fake Video Sink                     [vol: 1.00]~%~
                        └─ Sources:~%~
                               71. Webcam Source                       [vol: 1.00]~%")))
    (multiple-value-bind (sinks sources) (parse-wpctl-status wpctl-sample)
      (check "parse-wpctl-status extracts only Audio sinks and sources (ignoring Video)"
             (and (= 2 (length sinks))
                  (= 2 (length sources))
                  (every (lambda (n) (typep n 'os-audio-node)) sinks)
                  (every (lambda (n) (typep n 'os-audio-node)) sources)))
      (let ((s1 (first sinks))
            (s2 (second sinks))
            (r1 (first sources))
            (r2 (second sources)))
        (check "parse-wpctl-status parses default sink ID, name, volume, and mute flag"
               (and (= 47 (os-audio-node-id s1))
                    (string= "Built-in Audio Analog Stereo" (os-audio-node-name s1))
                    (eq :sink (os-audio-node-kind s1))
                    (approx= 0.75d0 (os-audio-node-volume s1))
                    (not (os-audio-node-muted-p s1))
                    (os-audio-node-default-p s1)))
        (check "parse-wpctl-status parses muted non-default sink"
               (and (= 52 (os-audio-node-id s2))
                    (string= "HDMI / DisplayPort Stereo" (os-audio-node-name s2))
                    (approx= 0.50d0 (os-audio-node-volume s2))
                    (os-audio-node-muted-p s2)
                    (not (os-audio-node-default-p s2))))
        (check "parse-wpctl-status parses default and muted sources"
               (and (= 48 (os-audio-node-id r1))
                    (eq :source (os-audio-node-kind r1))
                    (os-audio-node-default-p r1)
                    (not (os-audio-node-muted-p r1))
                    (approx= 1.0d0 (os-audio-node-volume r1))
                    (= 55 (os-audio-node-id r2))
                    (string= "USB Microphone Mono" (os-audio-node-name r2))
                    (not (os-audio-node-default-p r2))
                    (os-audio-node-muted-p r2)
                    (approx= 0.80d0 (os-audio-node-volume r2)))))))

  (multiple-value-bind (sinks sources) (parse-wpctl-status "")
    (check "parse-wpctl-status handles empty input cleanly"
           (and (null sinks) (null sources))))

  (multiple-value-bind (v1 m1) (parse-wpctl-volume "Volume: 0.65 [MUTED]")
    (multiple-value-bind (v2 m2) (parse-wpctl-volume (format nil "Volume: 1.00~%"))
      (multiple-value-bind (v3 m3) (parse-wpctl-volume "not a volume line")
        (check "parse-wpctl-volume parses muted, unmuted, and invalid outputs"
               (and (approx= 0.65d0 v1) m1
                    (approx= 1.0d0 v2) (not m2)
                    (null v3) (null m3))))))

  (let* ((cards-text
           (format nil " 0 [PCH            ]: HDA-Intel - HDA Intel PCH~%~
                                              HDA Intel PCH at 0xf7c30000 irq 135~%~
                         1 [HDMI           ]: HDA-Intel - HDA ATI HDMI~%~
                                              HDA ATI HDMI at 0xf7e60000 irq 136~%"))
         (cards (parse-proc-asound-cards cards-text))
         (no-cards (parse-proc-asound-cards "--- no soundcards ---")))
    (check "parse-proc-asound-cards parses multi-card /proc/asound/cards output"
           (and (= 2 (length cards))
                (eql 0 (getf (first cards) :index))
                (string= "PCH" (getf (first cards) :id))
                (string= "HDA-Intel - HDA Intel PCH" (getf (first cards) :name))
                (string= "HDA Intel PCH at 0xf7c30000 irq 135" (getf (first cards) :description))
                (eql 1 (getf (second cards) :index))
                (string= "HDMI" (getf (second cards) :id))
                (null no-cards)))))

;;; ---------------------------------------------------------------------------
;;; 2. Hermetic Linux Power Provider (Temp Sysfs Fixture + Minimal Missing Tree)
;;; ---------------------------------------------------------------------------

(defun test-linux-power-provider (root)
  (let* ((ps-dir (format nil "~A/sys/class/power_supply" root))
         (bl-dir (format nil "~A/sys/class/backlight" root))
         (sp-dir (format nil "~A/sys/power" root))
         (pp-path (format nil "~A/sys/firmware/acpi/platform_profile" root))
         (cf-dir (format nil "~A/sys/devices/system/cpu/cpu0/cpufreq" root)))
    ;; Populate sysfs fixture tree
    (write-fixture (format nil "~A/AC/type" ps-dir) (format nil "Mains~%"))
    (write-fixture (format nil "~A/AC/online" ps-dir) (format nil "1~%"))
    (write-fixture (format nil "~A/BAT0/type" ps-dir) (format nil "Battery~%"))
    (write-fixture (format nil "~A/BAT0/status" ps-dir) (format nil "Charging~%"))
    (write-fixture (format nil "~A/BAT0/capacity" ps-dir) (format nil "78~%"))
    (write-fixture (format nil "~A/BAT0/voltage_now" ps-dir) (format nil "12450000~%"))
    (write-fixture (format nil "~A/BAT0/power_now" ps-dir) (format nil "15200000~%"))
    (write-fixture (format nil "~A/BAT0/energy_now" ps-dir) (format nil "42000000~%"))
    (write-fixture (format nil "~A/BAT0/energy_full" ps-dir) (format nil "54000000~%"))
    (write-fixture (format nil "~A/BAT1/type" ps-dir) (format nil "Battery~%"))
    (write-fixture (format nil "~A/BAT1/status" ps-dir) (format nil "Not charging~%"))
    (write-fixture (format nil "~A/BAT1/capacity" ps-dir) (format nil "95~%"))

    (write-fixture (format nil "~A/state" sp-dir) (format nil "freeze mem disk~%"))
    (write-fixture (format nil "~A/mem_sleep" sp-dir) (format nil "s2idle [deep]~%"))

    (write-fixture (format nil "~A/amdgpu_bl0/brightness" bl-dir) (format nil "128~%"))
    (write-fixture (format nil "~A/amdgpu_bl0/max_brightness" bl-dir) (format nil "255~%"))
    (write-fixture (format nil "~A/intel_backlight/brightness" bl-dir) (format nil "500~%"))
    (write-fixture (format nil "~A/intel_backlight/max_brightness" bl-dir) (format nil "1000~%"))

    (write-fixture pp-path (format nil "balanced~%"))
    (write-fixture (format nil "~A/scaling_governor" cf-dir) (format nil "schedutil~%"))

    (let* ((prov (make-linux-power-provider :power-supply-dir ps-dir
                                            :backlight-dir bl-dir
                                            :sys-power-dir sp-dir :sleep-sync (constantly nil)
                                            :platform-profile-path pp-path
                                            :cpufreq-dir cf-dir
                                            :cache-ttl-seconds 0))
           (st (provider-power-status prov)))
      (check "linux-power-provider advertises expected capabilities"
             (equal '(:power-status :backlight :power-profile :suspend)
                    (provider-capabilities prov)))
      (check "linux-power-provider reads AC online and multi-battery sysfs fixture"
             (and (typep st 'os-power-status)
                  (eq t (os-power-ac-online-p st))
                  (= 2 (length (os-power-batteries st)))
                  (string= "BAT0" (getf (first (os-power-batteries st)) :name))
                  (eq :charging (getf (first (os-power-batteries st)) :status))
                  (eql 78 (getf (first (os-power-batteries st)) :capacity))
                  (eql 12450000 (getf (first (os-power-batteries st)) :voltage-uv))
                  (eql 15200000 (getf (first (os-power-batteries st)) :power-uw))
                  (eql 42000000 (getf (first (os-power-batteries st)) :energy-now-uwh))
                  (eql 54000000 (getf (first (os-power-batteries st)) :energy-full-uwh))
                  (string= "BAT1" (getf (second (os-power-batteries st)) :name))
                  (eq :not-charging (getf (second (os-power-batteries st)) :status))
                  (eql 95 (getf (second (os-power-batteries st)) :capacity))
                  (null (getf (second (os-power-batteries st)) :voltage-uv))))
      (check "linux-power-provider reads sleep states, active mem_sleep mode, backlights, governor, and profile"
             (and (equal '(:freeze :mem :disk) (os-power-sleep-states st))
                  (eq :deep (os-power-sleep-mode st))
                  (= 2 (length (os-power-backlights st)))
                  (string= "amdgpu_bl0" (getf (first (os-power-backlights st)) :name))
                  (eql 50 (getf (first (os-power-backlights st)) :percent))
                  (string= "intel_backlight" (getf (second (os-power-backlights st)) :name))
                  (eql 50 (getf (second (os-power-backlights st)) :percent))
                  (string= "schedutil" (os-power-cpu-governor st))
                  (eq :balanced (os-power-profile st))))

      ;; Flip AC offline
      (write-fixture (format nil "~A/AC/online" ps-dir) (format nil "0~%"))
      (check "linux-power-provider detects AC offline (NIL)"
             (null (os-power-ac-online-p (provider-power-status prov))))

      ;; Backlight write: default first backlight + explicit device
      (let ((r1 (provider-set-backlight prov 75))
            (r2 (provider-set-backlight prov 25 :device "intel_backlight")))
        (check "provider-set-backlight writes computed raw brightness to sysfs files"
               (and (string= "amdgpu_bl0" (getf r1 :device))
                    (eql 191 (getf r1 :brightness))
                    (eql 255 (getf r1 :max-brightness))
                    (eql 75 (getf r1 :percent))
                    (string= "191" (read-fixture-trimmed (format nil "~A/amdgpu_bl0/brightness" bl-dir)))
                    (string= "intel_backlight" (getf r2 :device))
                    (eql 250 (getf r2 :brightness))
                    (eql 1000 (getf r2 :max-brightness))
                    (eql 25 (getf r2 :percent))
                    (string= "250" (read-fixture-trimmed (format nil "~A/intel_backlight/brightness" bl-dir))))))

      ;; Backlight validation & path-traversal rejection
      (check "provider-set-backlight rejects out-of-range percents and unsafe device names"
             (and (signals error (provider-set-backlight prov -1))
                  (signals error (provider-set-backlight prov 101))
                  (signals error (provider-set-backlight prov 50.5))
                  (signals error (provider-set-backlight prov 50 :device "../evil"))
                  (signals error (provider-set-backlight prov 50 :device "a/b"))
                  (signals error (provider-set-backlight prov 50 :device "-leading"))
                  (signals error (provider-set-backlight prov 50 :device "nonexistent"))))

      ;; Platform profile write (without platform_profile_choices -> defaults to low-power)
      (let ((p1 (provider-set-power-profile prov :power-saver))
            (p2 (provider-set-power-profile prov :performance)))
        (check "provider-set-power-profile writes platform_profile when present"
               (and (eq :power-saver (getf p1 :profile))
                    (eq :platform-profile (getf p1 :mechanism))
                    (string= "schedutil" (getf p1 :governor))
                    (eq :performance (getf p2 :profile))
                    (eq :platform-profile (getf p2 :mechanism))
                    (string= "performance" (read-fixture-trimmed pp-path))
                    (eq :performance (os-power-profile (provider-power-status prov))))))

      ;; Platform profile write with ASUS-style platform_profile_choices ('quiet balanced performance')
      (let ((choices-path (format nil "~A_choices" pp-path)))
        (write-fixture choices-path (format nil "quiet balanced performance~%"))
        (let ((pq (provider-set-power-profile prov :power-saver)))
          (check "provider-set-power-profile selects 'quiet' when platform_profile_choices uses quiet"
                 (and (eq :power-saver (getf pq :profile))
                      (eq :platform-profile (getf pq :mechanism))
                      (string= "quiet" (read-fixture-trimmed pp-path))
                      (eq :power-saver (os-power-profile (provider-power-status prov))))))
        (delete-file (sb-ext:parse-native-namestring choices-path)))

      ;; Remove platform_profile -> cpufreq scaling_governor fallback
      (delete-file (sb-ext:parse-native-namestring pp-path))
      (let ((p3 (provider-set-power-profile prov :power-saver)))
        (check "provider-set-power-profile falls back to cpufreq scaling_governor when platform_profile absent"
               (and (eq :power-saver (getf p3 :profile))
                    (eq :cpufreq (getf p3 :mechanism))
                    (string= "powersave" (getf p3 :governor))
                    (string= "powersave" (read-fixture-trimmed (format nil "~A/scaling_governor" cf-dir)))
                    (eq :power-saver (os-power-profile (provider-power-status prov))))))
      (check "provider-set-power-profile rejects unknown profile"
             (signals error (provider-set-power-profile prov :turbo)))

      ;; Suspend write to tmp state file
      (let ((s1 (provider-suspend prov :state :freeze)))
        (check "provider-suspend validates state and writes to sys/power/state"
               (and (getf s1 :accepted)
                    (eq :freeze (getf s1 :state))
                    (string= "freeze" (read-fixture-trimmed (format nil "~A/state" sp-dir))))))
      ;; Now state only contains "freeze", so :mem must be rejected while :disk is unavailable
      (check "provider-suspend rejects unsupported or disallowed sleep states"
             (and (signals error (provider-suspend prov :state :mem))
                  (signals error (provider-suspend prov :state :disk)))))

    ;; Verify power provider TTL cache hits and mutator invalidation
    (write-fixture (format nil "~A/AC/online" ps-dir) (format nil "1~%"))
    (write-fixture (format nil "~A/amdgpu_bl0/brightness" bl-dir) (format nil "128~%"))
    (let* ((cached-prov (make-linux-power-provider :power-supply-dir ps-dir
                                                   :backlight-dir bl-dir
                                                   :sys-power-dir sp-dir :sleep-sync (constantly nil)
                                                   :platform-profile-path pp-path
                                                   :cpufreq-dir cf-dir
                                                   :cache-ttl-seconds 2.0))
           (s1 (provider-power-status cached-prov)))
      ;; External change within TTL returns cached snapshot
      (write-fixture (format nil "~A/AC/online" ps-dir) (format nil "0~%"))
      (let ((s2 (provider-power-status cached-prov)))
        (check "linux-power-provider serves repeated status probes from TTL cache"
               (and (eq s1 s2)
                    (eq t (os-power-ac-online-p s2)))))
      ;; Mutating via provider-set-backlight invalidates the TTL cache immediately
      (provider-set-backlight cached-prov 40)
      (let ((s3 (provider-power-status cached-prov)))
        (check "linux-power-provider invalidates TTL cache on mutating actions"
               (and (not (eq s1 s3))
                    (null (os-power-ac-online-p s3))
                    (eql 40 (getf (first (os-power-backlights s3)) :percent)))))))

  ;; Minimal QEMU VM case: all sysfs dirs missing
  (let* ((empty-base (format nil "~A/missing-sysfs" root))
         (prov (make-linux-power-provider
                :power-supply-dir (format nil "~A/power_supply" empty-base)
                :backlight-dir (format nil "~A/backlight" empty-base)
                :sys-power-dir (format nil "~A/power" empty-base)
                :platform-profile-path (format nil "~A/platform_profile" empty-base)
                :cpufreq-dir (format nil "~A/cpufreq" empty-base)))
         (st (provider-power-status prov))
         (h (provider-health prov)))
    (check "linux-power-provider degrades gracefully with zero errors when sysfs is missing"
           (and (getf h :healthy-p)
                (eq :unknown (os-power-ac-online-p st))
                (null (os-power-batteries st))
                (null (os-power-sleep-states st))
                (null (os-power-sleep-mode st))
                (null (os-power-backlights st))
                (null (os-power-cpu-governor st))
                (eq :unknown (os-power-profile st))
                (signals error (provider-set-power-profile prov :balanced))
                (signals error (provider-set-backlight prov 50))
                (signals error (provider-suspend prov :state :mem))))))

;;; ---------------------------------------------------------------------------
;;; 3. Hermetic Linux Audio Provider (Mock Command Runner + Fallbacks)
;;; ---------------------------------------------------------------------------

(defun test-linux-audio-provider (root)
  (let* ((cards-path (format nil "~A/proc-asound-cards" root))
         (missing-cards (format nil "~A/no-asound-cards" root))
         (calls '())
         (wpctl-status-out
           (format nil "Audio~%~
                         ├─ Sinks:~%~
                         │  *   47. Speakers [vol: 0.60]~%~
                         │      51. Headphones [vol: 0.40 MUTED]~%~
                         └─ Sources:~%~
                            *   48. Built-in Mic [vol: 0.90]~%")))
    (write-fixture cards-path
                   (format nil " 0 [PCH            ]: HDA-Intel - HDA Intel PCH~%~
                                                      HDA Intel PCH at 0xf7c30000 irq 135~%"))
    (let* ((runner (lambda (binary argv)
                     (push (list binary argv) calls)
                     (let ((sub (if (search "env" binary) (third argv) (first argv))))
                       (if (string= sub "status")
                           (values 0 wpctl-status-out)
                           (values 0 "")))))
           (prov (make-linux-audio-provider :wpctl-path "/usr/bin/wpctl"
                                            :asound-cards-path cards-path
                                            :default-runtime-dir "/run/user/1000"
                                            :command-runner runner))
           (st (provider-audio-status prov)))
      (check "linux-audio-provider advertises expected capabilities"
             (equal '(:audio-status :audio-volume :audio-mute :audio-default)
                    (provider-capabilities prov)))
      (check "linux-audio-provider returns :pipewire status with sinks, sources, defaults, and ALSA cards"
             (and (typep st 'os-audio-status)
                  (eq :pipewire (os-audio-backend-kind st))
                  (= 2 (length (os-audio-sinks st)))
                  (= 1 (length (os-audio-sources st)))
                  (= 1 (length (os-audio-cards st)))
                  (eql 47 (os-audio-default-sink st))
                  (eql 48 (os-audio-default-source st))))
      (check "linux-audio-provider passes XDG_RUNTIME_DIR via /usr/bin/env without shell"
             (let* ((last-call (first calls))
                    (bin (first last-call))
                    (argv (second last-call)))
               (and (search "env" bin)
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "status") argv))))

      ;; TTL cache hit on repeated provider-audio-status without re-running wpctl
      (let ((st2 (provider-audio-status prov)))
        (check "linux-audio-provider serves repeated status probes from TTL cache without invoking wpctl"
               (and (eq st st2)
                    (= 1 (length calls)))))

      ;; Volume normalization: integer percent vs float
      (setf calls nil)
      (let ((v-int (provider-set-audio-volume prov 47 75 :runtime-dir "/run/user/2000"))
            (v-one (provider-set-audio-volume prov "@DEFAULT_AUDIO_SINK@" 1))
            (v-zero (provider-set-audio-volume prov "@DEFAULT_AUDIO_SOURCE@" 0))
            (v-flt (provider-set-audio-volume prov 51 1.0)))
        (check "provider-set-audio-volume normalizes integer percents (75, 1, 0) and floats (1.0)"
               (and (getf v-int :ok) (approx= 0.75d0 (getf v-int :volume))
                    (getf v-one :ok) (approx= 0.01d0 (getf v-one :volume))
                    (getf v-zero :ok) (approx= 0.0d0 (getf v-zero :volume))
                    (getf v-flt :ok) (approx= 1.0d0 (getf v-flt :volume))
                    (equal '("XDG_RUNTIME_DIR=/run/user/2000" "/usr/bin/wpctl" "set-volume" "47" "0.75")
                           (second (fourth calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "0.01")
                           (second (third calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-volume" "@DEFAULT_AUDIO_SOURCE@" "0.00")
                           (second (second calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-volume" "51" "1.00")
                           (second (first calls))))))

      ;; Mute T / NIL / :TOGGLE and default node
      (setf calls nil)
      (let ((m1 (provider-set-audio-mute prov 47 t))
            (m2 (provider-set-audio-mute prov 47 nil))
            (m3 (provider-set-audio-mute prov "@DEFAULT_AUDIO_SINK@" :toggle))
            (d1 (provider-set-default-audio-node prov 51)))
        (check "provider-set-audio-mute and provider-set-default-audio-node emit exact wpctl argvs"
               (and (getf m1 :ok) (eq t (getf m1 :muted))
                    (getf m2 :ok) (null (getf m2 :muted))
                    (getf m3 :ok) (eq :toggle (getf m3 :muted))
                    (getf d1 :ok) (eql 51 (getf d1 :node-id))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-mute" "47" "1")
                           (second (fourth calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-mute" "47" "0")
                           (second (third calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-mute" "@DEFAULT_AUDIO_SINK@" "toggle")
                           (second (second calls)))
                    (equal '("XDG_RUNTIME_DIR=/run/user/1000" "/usr/bin/wpctl" "set-default" "51")
                           (second (first calls))))))

      ;; Verify mutating audio commands invalidated the TTL cache
      (setf calls nil)
      (let ((st3 (provider-audio-status prov)))
        (check "linux-audio-provider invalidates TTL cache after mutating actions"
               (and (not (eq st st3))
                    (= 1 (length calls)))))

      ;; Input validation rejections
      (check "linux-audio-provider rejects bad node-ids, volumes, mute values, and unsafe runtime-dir"
             (and (signals error (provider-set-audio-volume prov 0 50))
                  (signals error (provider-set-audio-volume prov "47;rm" 50))
                  (signals error (provider-set-audio-volume prov 47 151))
                  (signals error (provider-set-audio-volume prov 47 -5))
                  (signals error (provider-set-audio-volume prov 47 1.6))
                  (signals error (provider-set-audio-mute prov 47 :maybe))
                  (signals error (provider-set-default-audio-node prov "@DEFAULT_AUDIO_SINK@"))
                  (signals error (provider-audio-status prov :runtime-dir "relative/path"))
                  (signals error (provider-audio-status prov :runtime-dir "/run/user/../etc")))))

    ;; ALSA-only degradation (wpctl fails, cards exist)
    (let* ((failing-runner (lambda (bin argv) (declare (ignore bin argv)) (values 1 "no pipewire")))
           (alsa-prov (make-linux-audio-provider :asound-cards-path cards-path
                                                 :command-runner failing-runner))
           (st (provider-audio-status alsa-prov)))
      (check "linux-audio-provider degrades to :alsa-readonly when wpctl fails but ALSA cards exist"
             (and (eq :alsa-readonly (os-audio-backend-kind st))
                  (null (os-audio-sinks st))
                  (null (os-audio-sources st))
                  (= 1 (length (os-audio-cards st))))))

    ;; :none degradation (wpctl missing and no cards)
    (let* ((none-prov (make-linux-audio-provider :wpctl-path "/nonexistent/wpctl"
                                                 :asound-cards-path missing-cards))
           (st (provider-audio-status none-prov)))
      (check "linux-audio-provider degrades to :none when neither wpctl nor ALSA cards exist"
             (and (eq :none (os-audio-backend-kind st))
                  (null (os-audio-sinks st))
                  (null (os-audio-cards st))
                  (signals error (provider-set-audio-volume none-prov 47 50)))))))

;;; ---------------------------------------------------------------------------
;;; 4. End-to-End Unix Socket Round-Trip (hostd-server <-> hostd-backend <-> system)
;;; ---------------------------------------------------------------------------

(defun test-hostd-and-system-roundtrip (root)
  ;; Verify default hostd-server registers all 4 default providers
  (let ((default-srv (make-hostd-server :socket-path (format nil "~A/unused-default.sock" root)
                                        :auto-dhcp nil)))
    (check "default make-hostd-server registers network, snapshot, power, and audio providers"
           (let ((names (mapcar #'provider-name (list-registered-host-providers default-srv))))
             (and (member :linux-network names)
                  (member :btrfs-snapshot names)
                  (member :linux-power names)
                  (member :linux-audio names)))))

  ;; Set up fixture power + mock audio providers behind a live Unix-socket hostd-server
  (let* ((ps-dir (format nil "~A/e2e/power_supply" root))
         (bl-dir (format nil "~A/e2e/backlight" root))
         (sp-dir (format nil "~A/e2e/power" root))
         (pp-path (format nil "~A/e2e/platform_profile" root))
         (cf-dir (format nil "~A/e2e/cpufreq" root))
         (cards-path (format nil "~A/e2e/cards" root))
         (hostd-sock (format nil "~A/hostd-pa.sock" root))
         (user-init-sock (format nil "~A/user-init.sock" root))
         (missing-sock (format nil "~A/missing.sock" root))
         (audio-calls '()))
    (write-fixture (format nil "~A/USB/type" ps-dir) (format nil "USB~%"))
    (write-fixture (format nil "~A/USB/online" ps-dir) (format nil "1~%"))
    (write-fixture (format nil "~A/BAT0/type" ps-dir) (format nil "Battery~%"))
    (write-fixture (format nil "~A/BAT0/status" ps-dir) (format nil "Discharging~%"))
    (write-fixture (format nil "~A/BAT0/capacity" ps-dir) (format nil "64~%"))
    (write-fixture (format nil "~A/state" sp-dir) (format nil "freeze mem~%"))
    (write-fixture (format nil "~A/mem_sleep" sp-dir) (format nil "[s2idle] deep~%"))
    (write-fixture (format nil "~A/panel0/brightness" bl-dir) (format nil "400~%"))
    (write-fixture (format nil "~A/panel0/max_brightness" bl-dir) (format nil "800~%"))
    (write-fixture pp-path (format nil "low-power~%"))
    (write-fixture (format nil "~A/scaling_governor" cf-dir) (format nil "powersave~%"))
    (write-fixture cards-path (format nil " 0 [Dummy]: Dummy - Dummy~%   Dummy 1~%"))

    (let* ((power-prov (make-linux-power-provider :power-supply-dir ps-dir
                                                  :backlight-dir bl-dir
                                                  :sys-power-dir sp-dir :sleep-sync (constantly nil)
                                                  :platform-profile-path pp-path
                                                  :cpufreq-dir cf-dir))
           (audio-prov (make-linux-audio-provider
                        :wpctl-path "/usr/bin/wpctl"
                        :asound-cards-path cards-path
                        :command-runner
                        (lambda (bin argv)
                          (push (list bin argv) audio-calls)
                          (let ((sub (if (search "env" bin) (third argv) (first argv))))
                            (if (string= sub "status")
                                (values 0 (format nil "Audio~% ├─ Sinks:~% │ * 41. Main Out [vol: 0.70]~% └─ Sources:~%   * 42. Mic In [vol: 0.50 MUTED]~%"))
                                (values 0 ""))))))
           (srv (make-hostd-server :socket-path hostd-sock
                                   :providers (list power-prov audio-prov)))
           (srv-thread nil)
           (user-init-listener nil)
           (user-init-thread nil))
      (unwind-protect
           (progn
             (start-hostd-server srv)
             (setf srv-thread (sb-thread:make-thread (lambda () (run-hostd srv))
                                                     :name "test-hostd-pa"))
             ;; Mock user cl-init responder on user-init-sock for ping-os-backend
             (setf user-init-listener (make-instance 'sb-bsd-sockets:local-socket :type :stream))
             (sb-bsd-sockets:socket-bind user-init-listener user-init-sock)
             (sb-bsd-sockets:socket-listen user-init-listener 4)
             (setf user-init-thread
                   (sb-thread:make-thread
                    (lambda ()
                      (handler-case
                          (let ((peer (sb-bsd-sockets:socket-accept user-init-listener)))
                            (unwind-protect
                                 (let ((s (sb-bsd-sockets:socket-make-stream
                                           peer :input t :output t :element-type 'character
                                                :external-format :utf-8)))
                                   (read-line s nil nil)
                                   (format s "(:id 1 :ok t :result (:pong t :pid 4242 :uptime-seconds 10 :protocol-version 0))~%")
                                   (finish-output s))
                              (ignore-errors (sb-bsd-sockets:socket-close peer))))
                        (error () nil)))
                    :name "test-user-init-mock"))

             (let* ((hc (make-hostd-backend :socket-path hostd-sock :timeout-seconds 5.0))
                    (sys-no-ui (make-lilac-system-backend :init-socket-path missing-sock
                                                          :logd-socket-path missing-sock
                                                          :host-backend hc))
                    (sys (make-lilac-system-backend :init-socket-path missing-sock
                                                    :user-init-socket-path user-init-sock
                                                    :logd-socket-path missing-sock
                                                    :host-backend hc)))
               (check "hostd-backend and lilac-system-backend advertise :power and :audio capabilities"
                      (and (member :power (backend-capabilities hc))
                           (member :audio (backend-capabilities hc))
                           (member :power (backend-capabilities sys))
                           (member :audio (backend-capabilities sys))))

               ;; Power round-trip through lilac-system-backend -> hostd-backend -> hostd-server
               (let ((pst (get-os-power-status sys)))
                 (check "round-trip get-os-power-status hydrates os-power-status over Unix socket"
                        (and (typep pst 'os-power-status)
                             (eq t (os-power-ac-online-p pst))
                             (eq :s2idle (os-power-sleep-mode pst))
                             (eq :power-saver (os-power-profile pst))
                             (eql 50 (getf (first (os-power-backlights pst)) :percent)))))
               (let ((bl (set-os-backlight sys 80 :device "panel0")))
                 (check "round-trip set-os-backlight updates fixture file over Unix socket"
                        (and (string= "panel0" (getf bl :device))
                             (eql 640 (getf bl :brightness))
                             (string= "640" (read-fixture-trimmed (format nil "~A/panel0/brightness" bl-dir))))))
               (let ((pr (set-os-power-profile sys :balanced)))
                 (check "round-trip set-os-power-profile updates platform_profile over Unix socket"
                        (and (eq :balanced (getf pr :profile))
                             (eq :platform-profile (getf pr :mechanism))
                             (string= "balanced" (read-fixture-trimmed pp-path)))))
               (let ((su (suspend-os sys :state :mem)))
                 (check "round-trip suspend-os writes mem to tmp sys/power/state"
                        (and (getf su :accepted)
                             (eq :mem (getf su :state))
                             (string= "mem" (read-fixture-trimmed (format nil "~A/state" sp-dir))))))

               ;; Audio round-trip through lilac-system-backend -> hostd-backend -> hostd-server
               (let ((ast (get-os-audio-status sys :runtime-dir "/run/user/1234")))
                 (check "round-trip get-os-audio-status hydrates os-audio-status and nodes over Unix socket"
                        (and (typep ast 'os-audio-status)
                             (eq :pipewire (os-audio-backend-kind ast))
                             (eql 41 (os-audio-default-sink ast))
                             (eql 42 (os-audio-default-source ast))
                             (= 1 (length (os-audio-sinks ast)))
                             (typep (first (os-audio-sinks ast)) 'os-audio-node)
                             (approx= 0.70d0 (os-audio-node-volume (first (os-audio-sinks ast))))
                             (os-audio-node-muted-p (first (os-audio-sources ast)))
                             (= 1 (length (os-audio-cards ast)))
                             (equal '("XDG_RUNTIME_DIR=/run/user/1234" "/usr/bin/wpctl" "status")
                                    (second (first audio-calls))))))
               (let ((rv (set-os-audio-volume sys 41 65 :runtime-dir "/run/user/1234"))
                     (rm (set-os-audio-mute sys 41 :toggle :runtime-dir "/run/user/1234"))
                     (rd (set-os-default-audio-node sys 41 :runtime-dir "/run/user/1234")))
                 (check "round-trip audio volume, mute, and default node succeed over Unix socket"
                        (and (getf rv :ok) (approx= 0.65d0 (getf rv :volume))
                             (getf rm :ok) (eq :toggle (getf rm :muted))
                             (getf rd :ok) (eql 41 (getf rd :node-id)))))

               ;; XDG_RUNTIME_DIR auto-forwarding when :runtime-dir is omitted
               (let ((env-rt (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
                 (when (and env-rt (> (length env-rt) 0))
                   (setf audio-calls nil)
                   (get-os-audio-status sys)
                   (check "hostd-backend auto-forwards XDG_RUNTIME_DIR when :runtime-dir is NIL"
                          (equal (list (format nil "XDG_RUNTIME_DIR=~A" env-rt) "/usr/bin/wpctl" "status")
                                 (second (first audio-calls))))))

               ;; inspect-os-object :power & :audio on both hostd-backend and lilac-system-backend
               (check "inspect-os-object routes :power and :audio on hostd-backend and lilac-system-backend"
                      (and (typep (inspect-os-object hc :power nil) 'os-power-status)
                           (typep (inspect-os-object hc :audio nil) 'os-audio-status)
                           (typep (inspect-os-object sys :power nil) 'os-power-status)
                           (typep (inspect-os-object sys :audio nil) 'os-audio-status)))

               ;; Client-side validation guards
               (check "hostd-backend validates power/audio arguments client-side before RPC"
                      (and (signals os-backend-error (set-os-backlight sys 120))
                           (signals os-backend-error (set-os-backlight sys 50 :device "../bad"))
                           (signals os-backend-error (set-os-power-profile sys :bogus))
                           (signals os-backend-error (suspend-os sys :state :bogus))
                           (signals os-backend-error (get-os-audio-status sys :runtime-dir "../bad"))
                           (signals os-backend-error (set-os-audio-volume sys 41 200))
                           (signals os-backend-error (set-os-default-audio-node sys "@DEFAULT_AUDIO_SINK@"))))

               ;; user-init-backend & default-user-init-socket-path
               (let ((p-no-ui (ping-os-backend sys-no-ui))
                     (p-with-ui (ping-os-backend sys))
                     (sys-explicit-ui (make-lilac-system-backend
                                       :init-backend nil
                                       :user-init-backend (make-cl-init-backend :socket-path missing-sock)
                                       :logd-backend nil
                                       :host-backend nil)))
                 (check "lilac-system-backend ping omits :user-init when unconfigured and pings it when configured"
                        (and (null (system-user-init-backend sys-no-ui))
                             (not (member :user-init p-no-ui))
                             (typep (system-user-init-backend sys) 'cl-init-backend)
                             (string= user-init-sock (cl-init-socket-path (system-user-init-backend sys)))
                             (getf p-with-ui :ok)
                             (getf (getf p-with-ui :user-init) :ok)
                             (eql 4242 (getf (getf p-with-ui :user-init) :pid))
                             (typep (system-user-init-backend sys-explicit-ui) 'cl-init-backend)
                             (null (getf (getf (ping-os-backend sys-explicit-ui) :user-init) :ok)))))
               (let* ((env-rt (sb-ext:posix-getenv "XDG_RUNTIME_DIR"))
                      (def-path (default-user-init-socket-path)))
                 (check "default-user-init-socket-path derives <XDG_RUNTIME_DIR>/cl-init.sock when set"
                        (if (and env-rt (> (length env-rt) 0))
                            (string= (format nil "~A/cl-init.sock" (string-right-trim "/" env-rt))
                                     def-path)
                            (null def-path))))))
        (when (hostd-server-running-p srv)
          (setf (hostd-server-running-p srv) nil))
        (when (and srv-thread (sb-thread:thread-alive-p srv-thread))
          (ignore-errors (sb-thread:join-thread srv-thread)))
        (ignore-errors (stop-hostd-server srv))
        (when user-init-listener
          (ignore-errors (sb-bsd-sockets:socket-close user-init-listener)))
        (when (and user-init-thread (sb-thread:thread-alive-p user-init-thread))
          (ignore-errors (sb-thread:join-thread user-init-thread)))
        (when (probe-file hostd-sock) (ignore-errors (delete-file hostd-sock)))
        (when (probe-file user-init-sock) (ignore-errors (delete-file user-init-sock)))))))

;;; ---------------------------------------------------------------------------
;;; Runner
;;; ---------------------------------------------------------------------------

(load (merge-pathnames "test-suspend.lisp" *load-truename*))
(load (merge-pathnames "test-power-hardware.lisp" *load-truename*))

(format t "~&Running power & audio provider test suite...~%")
(handler-case
    (let ((root (sb-posix:mkdtemp "/tmp/cl-lblm-pa-test-XXXXXX")))
      (unwind-protect
           (progn
             (test-pure-audio-parsers)
             (test-linux-power-provider root)
             (test-power-hardware root)
             (test-evdev root)
             (test-sleep-transitions (format nil "~A/transitions" root))
             (test-sleep-policy (format nil "~A/policy" root))
             (test-sleep-roundtrip (format nil "~A/sleep" root))
             (test-linux-audio-provider root)
             (test-hostd-and-system-roundtrip root))
        (ignore-errors (sb-ext:delete-directory (format nil "~A/" root) :recursive t))))
  (error (c)
    (incf *fail*)
    (format *error-output* "~&  [FAIL] unexpected error: ~A~%" c)))

(format t "~&Power/Audio Results: ~D passed, ~D failed.~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
