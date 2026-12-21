;; MNT Reform 2 (i.MX8MQ) on Debian arm64. First sign-in requires the local console.

(:name :mount-local
 :command ("/usr/local/libexec/lilac-reform-mount")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Mount and check the Reform data subvolumes")

(:name :lilac-local-swap
 :command ("/usr/local/bin/lilac-ctl" "swap" "activate")
 :dependencies (:mount-local)
 :readiness :immediate
 :restart-policy :never
 :autostart t
 :description "Activate explicitly enabled swap on the shared LILAC volume")

(:name :lilac-logd
 :command ("/usr/local/bin/lilac-logd" "--serve" "--socket" "/run/lilac/logd.sock" "--store-dir" "/var/log/lilac")
 :dependencies (:mount-local)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Holistic structured logging daemon")

(:name :udevd
 :command ("/usr/lib/systemd/systemd-udevd")
 :dependencies ()
 :readiness (:path "/run/udev/control")
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Device coldplug/hotplug daemon (loads imx-dcss, etnaviv, fec, Wi-Fi, input)")

(:name :udev-trigger
 :command ("/bin/sh" "-c" "udevadm trigger --type=subsystems --action=add && udevadm trigger --type=devices --action=add && udevadm settle --timeout=20; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep infinity")
 :dependencies (:udevd)
 :readiness :notify-fd
 :readiness-timeout 30.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Coldplugs i.MX8MQ platform, DRM, Ethernet, USB, and PCIe devices")

(:name :zram-swap
 :command ("/bin/sh" "-c" "modprobe zram num_devices=1 2>/dev/null || true; if [ -e /sys/block/zram0 ]; then echo zstd > /sys/block/zram0/comp_algorithm 2>/dev/null || true; echo 1073741824 > /sys/block/zram0/disksize && mkswap /dev/zram0 >/dev/null && swapon -p 100 /dev/zram0; fi; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep infinity")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :never
 :autostart t
 :description "1 GiB compressed zstd zram swap for 2 GiB RAM MNT Reform")

(:name :dbus
 :command ("/bin/sh" "-c" "mkdir -p /run/dbus && exec /usr/bin/dbus-daemon --system --nofork --nopidfile --print-address=\"$LILAC_NOTIFY_FD\"")
 :dependencies (:udev-trigger :mount-local)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "System D-Bus message bus")

(:name :iwd
 :command ("/bin/sh" "-c" "mkdir -p /var/lib/iwd && chmod 0700 /var/lib/iwd && exec /usr/libexec/iwd")
 :env ("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
 :dependencies (:dbus :udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "Wireless daemon (manage Wi-Fi with iwctl)")

(:name :dhcpcd
 :command ("/usr/sbin/dhcpcd" "-B" "--nobackground")
 :dependencies (:udev-trigger :mount-local)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 2.0
 :autostart t
 :description "DHCP and DNS for Ethernet, USB networking and iwd-managed Wi-Fi")

(:name :chronyd
 :command ("/bin/sh" "-c" "mkdir -p /run/chrony /var/lib/chrony && (chown _chrony:_chrony /run/chrony /var/lib/chrony 2>/dev/null || true) && exec /usr/bin/chronyd -d -u _chrony")
 :dependencies (:udev-trigger :mount-local)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "NTP time synchronization daemon")

(:name :bluetooth
 :command ("/usr/libexec/bluetooth/bluetoothd" "--nodetach" "--noplugin=hostname")
 :dependencies (:dbus :udev-trigger :mount-local)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "BlueZ for built-in and USB Bluetooth adapters")

(:name :reform-setup
 :command ("/usr/local/libexec/lilac-reform-setup")
 :dependencies (:mount-local :udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 86400.0
 :restart-policy :on-failure
 :max-restarts 6
 :backoff-seconds 2.0
 :autostart t
 :description "Set the local account password and create the initial read-only OS restore point")

(:name :lilac-hostd
 :command ("/usr/local/bin/lilac-hostd" "--serve" "--socket" "/run/lilac/hostd.sock")
 :dependencies (:mount-local :udev-trigger :reform-setup)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 30.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Consolidated host daemon (networking, snapshots, power, audio, auth/policy, session manager)")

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
 :command ("/usr/sbin/seatd" "-g" "seat")
 :dependencies (:udev-trigger)
 :readiness (:path "/run/seatd.sock")
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Lightweight DRM/input seat daemon (no systemd-logind)")

(:name :sshd
 :command ("/bin/sh" "-c" "mkdir -p /run/sshd && chmod 0755 /run/sshd && ssh-keygen -A && exec /usr/sbin/sshd -D")
 :dependencies (:mount-local :udev-trigger :lilac-hostd)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "OpenSSH server (autostart enabled for Reform bring-up)")

(:name :greeter
 :command ("/usr/local/bin/lilac-splash" "--vt1")
 :dependencies (:mount-local :lilac-hostd :seatd)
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
 :description "Unprivileged CL VT1 login greeter")

(:name :tty2-rescue
 :command ("/sbin/agetty" "--noclear" "tty2" "linux")
 :dependencies (:udev-trigger :reform-setup)
 :setsid t
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 1.0
 :autostart t
 :description "VT2 text login console (Ctrl+Alt+F2 rescue)")
