;; Declarative boot manifest for LILAC Graphical QEMU Desktop (Phase 4A / ADR-011 Slice 3)
;; Boot chain: udevd -> udev-trigger -> (lilac-hostd + seatd) -> generix (:generation-slot :desktop)
;; lilac-hostd's linux-session-provider handles autologin (/etc/lilac/session.sexp),
;; /run/user/<uid> preparation, and per-user cl-init --serve before signaling LILAC_NOTIFY_FD ready.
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
 :description "Coldplugs DRM/input devices before seatd and generix start")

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

(:name :generix
 :command ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop")
 :generation-slot :desktop
 :generation-grace-seconds 10.0
 :dependencies (:lilac-hostd :seatd)
 :wants (:lilac-logd)
 :user "lilac"
 :group "seat"
 :working-dir "/opt/generix"
 :env ("HOME=/home/lilac"
       "USER=lilac"
       "SHELL=/bin/bash"
       "PATH=/usr/local/bin:/usr/bin:/bin"
       "LANG=C.UTF-8"
       "TERMINAL=/usr/bin/foot"
       "XDG_RUNTIME_DIR=/run/user/1000"
       "XDG_SESSION_TYPE=wayland"
       "XDG_CURRENT_DESKTOP=generix"
       "LIBSEAT_BACKEND=seatd"
       "WLR_RENDERER=pixman"
       "WLR_LIBINPUT_NO_DEVICES=1"
       "WLR_NO_HARDWARE_CURSORS=1")
 :readiness (:path "/run/user/1000/wayland-0")
 :readiness-timeout 45.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 1.0
 :autostart t
 :description "Generix Motif/CDE x Genera Wayland compositor supervised by lilac-init")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyS0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached directly to ttyS0")
