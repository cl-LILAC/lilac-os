;; Per-user SIDE2 daemon (managed by user cl-init --serve)
;; Uses PATH lookup so self-contained desktop generation bin/side2d takes precedence
;; over /usr/local/bin/side2d, keeping side2d ABI-locked to libgenerix_side2.so.
(:name :side2d
 :command ("/bin/sh" "-c" "exec side2d daemon --allow-mcp-terminal-read")
 :dependencies (:dbus-session)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "SIDE2 unified daemon for Generix Mission Control, editor, and terminal panes")
