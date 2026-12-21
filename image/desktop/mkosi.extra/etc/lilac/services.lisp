;; Declarative boot manifest for LILAC Graphical QEMU Desktop
;; Login requires: udevd -> udev-trigger -> (lilac-hostd + seatd) -> unprivileged VT1 :greeter
;; On login, lilac-hostd's linux-session-provider prepares /run/user/<uid>,
;; starts per-user cl-init --serve, and launches the active :desktop generation (Generix).
;; Read by lilac-init with *read-eval* strictly NIL.

(:name :lilac-logd
 :command ("/usr/local/bin/lilac-logd" "--serve" "--socket" "/run/lilac/logd.sock" "--store-dir" "/var/log/lilac")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Holistic structured logging daemon (ingests cl-init streams + /dev/kmsg)")

(:name :udevd
 :command ("/usr/lib/systemd/systemd-udevd")
 :dependencies ()
 :readiness (:path "/run/udev/control")
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Device coldplug/hotplug daemon populating libudev DRM and input metadata")

(:name :udev-trigger
 :command ("/bin/sh" "-c" "modprobe bochs 2>/dev/null || true; modprobe virtio_gpu 2>/dev/null || true; udevadm trigger --type=subsystems --action=add && udevadm trigger --type=devices --action=add && udevadm settle --timeout=10; ls -la /dev/dri 2>&1 || true; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:udevd)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Coldplugs DRM/input devices before seatd and lilac-hostd start")

(:name :lilac-hostd
 :command ("/usr/local/bin/lilac-hostd" "--serve" "--socket" "/run/lilac/hostd.sock")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 25.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Consolidated host daemon (networking, snapshots, power, audio, auth/policy, and session manager)")

(:name :lilac-power-input
 :command ("/usr/local/bin/lilac-hostd" "--power-input" "--socket" "/run/lilac/hostd.sock")
 :dependencies (:lilac-hostd :udev-trigger)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "Forward lid and sleep button edges to hostd policy")

(:name :seatd
 :command ("/usr/bin/seatd" "-g" "seat")
 :dependencies (:udev-trigger)
 :readiness (:path "/run/seatd.sock")
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Lightweight DRM/input seat daemon (no systemd-logind)")

(:name :greeter
 :command ("/usr/local/bin/lilac-splash" "--vt1")
 ;; Paint during coldplug. Consult PID 1 for hostd and seatd readiness before login.
 :dependencies (:udevd)
 :wants (:lilac-logd)
 :user "greeter"
 :stdio (:tty "/dev/tty1")
 :setsid t
 :env ("PATH=/usr/local/bin:/usr/bin:/bin"
       "LANG=C.UTF-8"
       "TERM=linux")
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 0.5
 :autostart t
 :description "Unprivileged CL VT1 login greeter (talks to lilac-hostd session-provider)")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyS0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached directly to ttyS0")
