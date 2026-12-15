;; Per-user WirePlumber session/policy manager for PipeWire
(:name :wireplumber
 :command ("/usr/bin/wireplumber")
 :dependencies (:pipewire :dbus-session)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "WirePlumber PipeWire session manager (controlled via wpctl / lilac-ctl audio)")
