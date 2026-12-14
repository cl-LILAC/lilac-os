;; Declarative boot manifest for LILAC Graphical QEMU Desktop (Phase 4A)
;; Boot chain: udevd -> udev-trigger -> seatd -> desktop-env -> generix (:generation-slot :desktop)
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
 :description "Consolidated host daemon (pluggable Linux networking + future power/snapshot providers)")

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

(:name :desktop-env
 :command ("/bin/sh" "-c" "mkdir -p /run/user/1000 /home/lilac/.cache /home/lilac/.config/lilac/services.d /home/lilac/.config/generix/plugins /home/lilac/.local/state && chown -R lilac:lilac /home/lilac && chown -R lilac:seat /run/user/1000 && chmod 0700 /run/user/1000 && chmod 0666 /run/cl-init/control.sock 2>/dev/null || true; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:seatd)
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Prepares XDG_RUNTIME_DIR and /home/lilac for the unprivileged desktop user")

(:name :user-session
 :command ("/usr/local/bin/cl-init" "--serve" "--socket" "/run/user/1000/cl-init.sock" "--manifest" "/home/lilac/.config/lilac/services.lisp" "--manifest-dir" "/home/lilac/.config/lilac/services.d")
 :dependencies (:desktop-env)
 :user "lilac"
 :group "seat"
 :working-dir "/home/lilac"
 :env ("HOME=/home/lilac"
       "USER=lilac"
       "SHELL=/bin/bash"
       "PATH=/usr/local/bin:/usr/bin:/bin"
       "LANG=C.UTF-8"
       "XDG_RUNTIME_DIR=/run/user/1000")
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Per-user unprivileged cl-init --serve session supervisor (ADR-006)")

(:name :generix
 :command ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop")
 :generation-slot :desktop
 :generation-grace-seconds 10.0
 :dependencies (:desktop-env :seatd)
 :wants (:lilac-logd :lilac-hostd :user-session)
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
