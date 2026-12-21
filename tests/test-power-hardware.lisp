(in-package #:cl-lblm-power-audio-tests)

(defun test-power-hardware (root)
  (let* ((dir (format nil "~A/reform" root))
         (supplies (format nil "~A/sys/class/power_supply" dir))
         (provider (make-linux-power-provider
                    :system-root dir :sys-power-dir (format nil "~A/sys/power" dir)
                    :backlight-dir dir :cpufreq-dir dir :platform-profile-path dir
                    :power-supply-dir supplies :cache-ttl-seconds 0)))
    (ensure-directories-exist (format nil "~A/" supplies))
    (with-open-file (in "tests/fixtures/reform2-power.sexp")
      (let ((*read-eval* nil))
        (loop for (path value) in (read in)
              do (write-fixture (format nil "~A/~A" dir path) value))))
    (flet ((put (file value) (write-fixture (format nil "~A/~A" supplies file) value))
           (status () (provider-power-status provider)))
      (let ((s (status)))
        (check "captured Reform without LPC driver reports unknown power and memory sleep only"
               (and (eq :unknown (os-power-ac-online-p s)) (null (os-power-batteries s))
                    (eq :deep (os-power-sleep-mode s))
                    (equal '(:freeze :mem :s2idle :deep) (getf (os-power-sleep-capabilities s) :targets)))))
      ;; Simulated bound reform2_lpc readings, including the driver's 6% floor.
      (put "BAT0/type" "Battery")
      (put "BAT0/status" "Discharging")
      (put "BAT0/charge_now" "250000")
      (put "BAT0/charge_empty" "100000")
      (put "BAT0/charge_full" "1100000")
      (put "BAT0/voltage_now" "26250000")
      (put "BAT0/current_now" "-500000")
      (let* ((s (status)) (b (first (os-power-batteries s))))
        (check "charge counters subtract empty, power uses micro-units, discharge implies battery"
               (and (null (os-power-ac-online-p s)) (eq :discharging (getf b :status))
                    (= 15 (getf b :capacity)) (= 13125000 (getf b :power-uw))
                    (null (getf b :energy-now-uwh)))))
      (put "BAT0/capacity" "6")
      (put "BAT0/status" "Charging")
      (check "valid gauge wins and Charging can identify external power without Mains"
             (and (eq t (os-power-ac-online-p (status)))
                  (= 6 (getf (first (os-power-batteries (status))) :capacity))))
      (put "BAT0/capacity" "255")
      (put "BAT0/charge_full" "0")
      (put "BAT0/status" "Full")
      (check "invalid counters and voltage alone cannot supply a percentage or AC state"
             (and (eq :unknown (os-power-ac-online-p (status)))
                  (null (getf (first (os-power-batteries (status))) :capacity))))
      (put "BAT0/energy_full" "5000")
      (put "BAT0/energy_now" "2500")
      (put "pen/type" "Battery")
      (put "pen/scope" "Device")
      (put "pen/capacity" "0")
      (put "BAT1/type" "Battery")
      (put "BAT1/present" "0")
      (let ((bats (os-power-batteries (status))))
        (check "energy ratio excludes detached and peripheral batteries"
               (and (= 1 (length bats)) (= 50 (getf (first bats) :capacity))))))))

(defun test-evdev (root)
  (let* ((dir (format nil "~A/reform/sys/class/input" root))
         (device (cl-lblm::make-power-input))
         (buf (make-array 48 :element-type '(unsigned-byte 8) :initial-element 0)))
    (check "captured keyboard advertises both buttons but no lid switch"
           (and (equal '("event0") (cl-lblm::%power-input-names dir))
                (let ((bitmap (read-fixture-trimmed (format nil "~A/event0/device/capabilities/key" dir))))
                  (and (cl-lblm::%input-capability-p bitmap 116)
                       (cl-lblm::%input-capability-p bitmap 142)))))
    (write-fixture (format nil "~A/event3/device/capabilities/sw" dir) "1")
    (write-fixture (format nil "~A/event4/device/capabilities/key" dir) "8000 10000000000000 0")
    (check "hotplug detects ACPI lid and power button on rescan"
           (equal '("event0" "event3" "event4") (cl-lblm::%power-input-names dir)))
    (flet ((edge (type code value &optional dropped)
             (sb-sys:with-pinned-objects (buf)
               (let ((ptr (sb-sys:vector-sap buf)))
                 (setf (sb-sys:sap-ref-16 ptr 16) type
                       (sb-sys:sap-ref-16 ptr 18) code
                       (sb-sys:sap-ref-32 ptr 20) value
                       (sb-sys:sap-ref-16 ptr 42) (if dropped 3 0))
                 (cl-lblm::%decode-power-input device ptr 48)))))
      (check "lid closure is edge-triggered and unrelated switches are ignored"
             (and (null (edge 5 2 1)) (eq :lid-close (edge 5 0 1))
                  (null (edge 5 0 1)) (null (edge 5 0 0)) (eq :lid-close (edge 5 0 1))))
      (check "power and sleep presses use button policy, releases and repeats are inert"
             (and (null (edge 1 32 1)) (eq :power-button (edge 1 116 1))
                  (null (edge 1 116 0)) (null (edge 1 142 2)) (eq :power-button (edge 1 142 1))))
      (check "SYN_DROPPED invalidates the batch" (eq :dropped (edge 1 116 1 t)))
      (check "standalone reader mode resolves the supplied socket"
             (let ((options (cl-lblm::%hostd-parse-cli '("--power-input" "--socket" "/test.sock"))))
               (and (eq :power-input (getf options :mode))
                    (equal "/test.sock" (getf options :socket))))))))
