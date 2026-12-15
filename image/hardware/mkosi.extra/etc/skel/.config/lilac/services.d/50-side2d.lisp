;; Per-user SIDE2 daemon (managed by user cl-init --serve)
(:name :side2d
 :command ("/usr/local/bin/side2d" "daemon" "--allow-mcp-terminal-read")
 :dependencies (:dbus-session)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "SIDE2 unified daemon for Generix Mission Control, editor, and terminal panes")
