;; Per-user D-Bus session bus (managed by user cl-init --serve)
(:name :dbus-session
 :command ("/bin/sh" "-c" "exec /usr/bin/dbus-daemon --session --nofork --nopidfile --address=\"unix:path=$XDG_RUNTIME_DIR/bus\" --print-address=\"$LILAC_NOTIFY_FD\"")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Per-user D-Bus session bus")
