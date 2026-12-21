;; Declarative boot manifest for LILAC Bare-Metal Hardware Desktop
;; Login requires: udevd -> udev-trigger -> (dbus -> iwd, chronyd, lilac-hostd, seatd) -> VT1 :greeter + VT2 rescue
;; Read by lilac-init with *read-eval* strictly NIL.

(:name :lilac-local-swap
 :command ("/usr/local/bin/lilac-ctl" "swap" "activate")
 :dependencies ()
 :readiness :immediate
 :restart-policy :never
 :autostart t
 :description "Activate explicitly enabled swap on the shared LILAC volume")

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
 :description "Device coldplug/hotplug daemon loading GPU, Wi-Fi, audio, and input drivers")

(:name :udev-trigger
 :command ("/bin/sh" "-c" "udevadm trigger --type=subsystems --action=add && udevadm trigger --type=devices --action=add && udevadm settle --timeout=15; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:udevd)
 :readiness :notify-fd
 :readiness-timeout 20.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Coldplugs bare-metal PCI/USB/DRM/Wi-Fi/input devices before desktop services start")

(:name :dbus
 :command ("/bin/sh" "-c" "mkdir -p /run/dbus && exec /usr/bin/dbus-daemon --system --nofork --nopidfile --print-address=\"$LILAC_NOTIFY_FD\"")
 :dependencies (:udev-trigger)
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "System D-Bus message bus (used by iwd and desktop portals)")

(:name :iwd
 :command ("/bin/sh" "-c" "mkdir -p /var/lib/iwd && chmod 0700 /var/lib/iwd && exec /usr/lib/iwd/iwd")
 :env ("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
 :dependencies (:dbus :udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "Wireless daemon (manage Wi-Fi with iwctl)")

(:name :chronyd
 :command ("/bin/sh" "-c" "mkdir -p /run/chrony /var/lib/chrony && (chown chrony:chrony /run/chrony /var/lib/chrony 2>/dev/null || true) && exec /usr/bin/chronyd -d -u chrony")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "NTP time synchronization daemon")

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
       "LANG=en_US.UTF-8"
       "TERM=linux")
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 0.5
 :autostart t
 :description "Unprivileged CL VT1 login greeter (talks to lilac-hostd session-provider)")

(:name :tty2-rescue
 :command ("/usr/bin/agetty" "--noclear" "tty2" "linux")
 :dependencies (:udev-trigger)
 :setsid t
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 1.0
 :autostart t
 :description "VT2 text login console (Ctrl+Alt+F2 rescue if graphics hang)")

(:name :sshd
 :command ("/bin/sh" "-c" "ssh-keygen -A && exec /usr/bin/sshd -D")
 :dependencies (:lilac-hostd)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart nil
 :description "On-demand OpenSSH server (enable via: doas lilac-ctl start sshd)")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyS0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached directly to ttyS0")
