;; Declarative boot manifest for LILAC Bare-Metal Headless Micro-Server
;; Read by lilac-init with *read-eval* strictly NIL.
;; Local container and workload services belong in /etc/lilac/services.d/*.lisp.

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
 :description "Device coldplug/hotplug daemon loading storage, Wi-Fi, and Ethernet drivers")

(:name :udev-trigger
 :command ("/bin/sh" "-c" "udevadm trigger --type=subsystems --action=add && udevadm trigger --type=devices --action=add && udevadm settle --timeout=15; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:udevd)
 :readiness :notify-fd
 :readiness-timeout 20.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Coldplugs bare-metal PCI/USB/MMC/Wi-Fi/NIC devices before host services start")

(:name :dbus
 :command ("/bin/sh" "-c" "mkdir -p /run/dbus && exec /usr/bin/dbus-daemon --system --nofork --nopidfile --print-address=\"$LILAC_NOTIFY_FD\"")
 :dependencies (:udev-trigger)
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "System D-Bus message bus (used by iwd)")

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
 :description "Wireless daemon (Wi-Fi-first connectivity; manage with iwctl)")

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
 :description "Consolidated host daemon (networking, snapshots, power, auth/policy)")

(:name :user-runtime-prep
 :command ("/usr/local/bin/lilac-user-runtime-prep")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 1.0
 :autostart t
 :description "Provisions /run/user/<uid> and delegated cgroup2 subtrees for rootless Podman")

(:name :tailscaled
 :command ("/bin/sh" "-c" "mkdir -p /var/lib/tailscale /run/tailscale && (modprobe tun 2>/dev/null || true) && exec /usr/bin/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --port=41641")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd :iwd :lilac-hostd)
 :readiness (:path "/run/tailscale/tailscaled.sock")
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "Tailscale mesh VPN daemon (authenticate via: doas tailscale up)")

(:name :sshd
 :command ("/bin/sh" "-c" "ssh-keygen -A && exec /usr/bin/sshd -D")
 :dependencies (:lilac-hostd)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "OpenSSH server (autostart enabled for headless administration)")

(:name :tty1-console
 :command ("/bin/sh" "-c" "if [ -c /dev/fb0 ]; then exec /usr/local/bin/lilac-ctl status-display --fb /dev/fb0 --rotate auto --interval 2.0 --http-bind 0.0.0.0 --http-port 8089; else exec /usr/bin/agetty --noclear tty1 linux; fi")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd :lilac-hostd :iwd)
 :setsid t
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 1.0
 :autostart t
 :description "VT1 LILAC Chroma Lithograph /dev/fb0 status display + read-only HTTP/JSON on :8089")

(:name :tty2-rescue
 :command ("/usr/bin/agetty" "--noclear" "tty2" "linux")
 :dependencies (:udev-trigger)
 :setsid t
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 1.0
 :autostart t
 :description "VT2 text rescue console")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyS0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached directly to ttyS0")
