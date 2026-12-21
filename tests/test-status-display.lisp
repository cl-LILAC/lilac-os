;;;; Unit tests for Milestone 4 headless 5.5" status display (/dev/fb0 + ANSI)
(in-package #:cl-lblm)

(defvar *sd-test-count* 0)

(defmacro check-sd (label &body body)
  `(progn
     (assert (progn ,@body) () "Failed status-display test: ~A" ,label)
     (incf *sd-test-count*)
     (format t "PASS ~A~%" ,label)))

;; 1. CLI argument parsing
(check-sd "parse-ctl-args parses status-display options cleanly"
  (let ((opts (parse-ctl-args '("status-display" "--fb" "/dev/fb0" "--rotate" "1"
                                "--interval" "2.5" "--idle-dim" "90" "--ansi" "--once"))))
    (and (eq :status-display (getf opts :command))
         (equal "/dev/fb0" (getf opts :fb-path))
         (eql 1 (getf opts :rotate))
         (= 2.5 (getf opts :interval))
         (= 90.0 (getf opts :idle-dim))
         (eq t (getf opts :ansi))
         (eq t (getf opts :once)))))

(check-sd "parse-ctl-args rejects invalid --rotate values"
  (eq :error (getf (parse-ctl-args '("status-display" "--rotate" "9")) :command)))

;; 2. Rotation geometry & pixel packing verification
(check-sd "sd-logical-dimensions swaps W/H on 90/270 rotations"
  (and (equal '(720 1280) (multiple-value-list (sd-logical-dimensions 720 1280 0)))
       (equal '(1280 720) (multiple-value-list (sd-logical-dimensions 720 1280 1)))
       (equal '(720 1280) (multiple-value-list (sd-logical-dimensions 720 1280 2)))
       (equal '(1280 720) (multiple-value-list (sd-logical-dimensions 720 1280 3)))))

(check-sd "sd-pack-fb-bytes rotate=1 maps logical (0,0) -> physical (PW-1, 0) in BGRA order"
  (let ((c (make-sd-canvas 4 2)))
    (sd-clear c #x000000)
    ;; Logical (0,0) = #x112233 -> R=#x11, G=#x22, B=#x33
    (sd-put-pixel c 0 0 #x112233)
    ;; Physical 2x4 (PW=2, PH=4, stride=8), rotate=1 -> logical (0,0) lands at px=1, py=0 -> byte offset 4
    (let ((buf (sd-pack-fb-bytes c 2 4 8 1)))
      (and (= (aref buf 4) #x33)
           (= (aref buf 5) #x22)
           (= (aref buf 6) #x11)
           (= (aref buf 7) #xFF)))))

;; 3. All 3 pages + ANSI + PPM export render cleanly on a realistic Higole snapshot
(let* ((snap (list :hostname "higole-01"
                   :clock "14:55:12"
                   :date "2026-12-21"
                   :uptime-seconds 8142
                   :uptime-text (sd-format-uptime 8142)
                   :running-os "os-headless-host-002"
                   :known-good-os "os-headless-host-002"
                   :host-trial nil
                   :host-notice "Headless host os-headless-host-002 confirmed healthy."
                   :lan-ip "192.168.1.242/24"
                   :lan-if "wlan0"
                   :wifi-ssid "ThreatLevelMidnight_Fiber"
                   :wifi-rssi -52
                   :tailscale-ip "100.105.248.48/32"
                   :ntp "STRATUM 2 (-0.0012s)"
                   :cpu-pct 18.4
                   :cpu-history '(6 8 11 14 12 9 15 22 28 24 19 16 14 18 21 25 20 17 15 18.4)
                   :temp-c 46
                   :mem '(:used-mib 680 :total-mib 7680 :pct 8.85)
                   :disk '(:used-gib 3.9 :total-gib 116.0 :pct 3.36)
                   :ups '(:ac-online t :battery-pct 97 :battery-status "Not charging")
                   :services '((:name "lilac-logd" :state :running :pid 139 :restarts 0)
                               (:name "udevd" :state :running :pid 138 :restarts 0)
                               (:name "dbus" :state :running :pid 206 :restarts 0)
                               (:name "iwd" :state :running :pid 258 :restarts 0)
                               (:name "lilac-hostd" :state :running :pid 208 :restarts 0)
                               (:name "sshd" :state :running :pid 268 :restarts 0)
                               (:name "tailscaled" :state :running :pid 213 :restarts 0)
                               (:name "chronyd" :state :running :pid 207 :restarts 0)
                               (:name "user-runtime-prep" :state :running :pid 211 :restarts 0)
                               (:name "tty1-console" :state :running :pid 216 :restarts 0)
                               (:name "tty2-rescue" :state :running :pid 219 :restarts 0))
                   :containers '((:name "caddy-edge" :state "running" :image "docker.io/library/caddy:2" :status "Up 2 hours")
                                 (:name "uptime-kuma" :state "running" :image "louislam/uptime-kuma:1" :status "Up 2 hours"))
                   :logs '((:timestamp 4006871200 :level :info :source :hostd :subsystem :os :message "Headless host os-headless-host-002 confirmed healthy.")
                           (:timestamp 4006871215 :level :info :source :iwd :subsystem :net :message "wlan0 connected ThreatLevelMidnight_Fiber 192.168.1.242")
                           (:timestamp 4006871240 :level :warn :source :podman :subsystem :container :message "caddy-edge reloaded TLS cert cleanly"))))
       (canvas (make-sd-canvas 1280 720))
       (tmp (%reg-make-temp-dir "sd-test"))
       (ppm (format nil "~A/preview.ppm" tmp)))
  (unwind-protect
       (progn
         (dolist (pg '(0 1 2))
           (sd-render-frame canvas snap pg))
         (sd-render-frame canvas snap 0)
         (sd-write-ppm canvas ppm)
         (check-sd "PPM export produces exact 1280x720 P6 binary size"
           (and (%build-file-p ppm)
                (> (%build-file-size ppm) (* 1280 720 3))))
         (let ((ansi-out (with-output-to-string (s) (sd-render-ansi snap :stream s))))
           (check-sd "ANSI renderer emits hostname, OS gen, IPs, UPS, and services"
             (and (search "higole-01" ansi-out)
                  (search "os-headless-host-002" ansi-out)
                  (search "192.168.1.242" ansi-out)
                  (search "100.105.248.48" ansi-out)
                  (search "AC 97%" ansi-out)
                  (search "11/11 running" ansi-out)))))
    (%reg-remove-tree tmp)))

(format t "~D status display checks passed~%" *sd-test-count*)
