;; Per-user PipeWire PulseAudio compatibility server
(:name :pipewire-pulse
 :command ("/usr/bin/pipewire-pulse")
 :dependencies (:pipewire)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "PipeWire PulseAudio compatibility layer")
