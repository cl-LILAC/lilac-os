;; Per-user PipeWire media daemon (managed by user cl-init --serve)
(:name :pipewire
 :command ("/usr/bin/pipewire")
 :dependencies (:dbus-session)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "PipeWire multimedia daemon")
