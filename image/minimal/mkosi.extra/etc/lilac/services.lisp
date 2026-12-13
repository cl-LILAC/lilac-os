;; Declarative boot manifest for LILAC minimal serial QEMU MVP
;; Read by lilac-init with *read-eval* strictly NIL.

(:name :heartbeat
 :command ("/bin/sh" "-c" "i=0; while true; do i=$((i+1)); echo \"lilac-heartbeat tick=$i uptime=$(cut -d' ' -f1 /proc/uptime)\"; sleep 10; done")
 :dependencies ()
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Periodic heartbeat service proving pre-exec cgroup2 telemetry and stdout capture")

(:name :readiness-provider
 :command ("/bin/sh" "-c" "echo provider-init; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 300")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 10.0
 :restart-policy :on-failure
 :autostart t
 :description "Proves s6-style :notify-fd readiness before dependent services spawn")

(:name :unpriv-worker
 :command ("/bin/sh" "-c" "echo \"unpriv-worker uid=$(id -u) user=$(id -un) cwd=$(pwd)\"; exec sleep 300")
 :dependencies (:readiness-provider)
 :user "nobody"
 :working-dir "/tmp"
 :env ("LILAC_ROLE=unpriv-smoke")
 :restart-policy :on-failure
 :autostart t
 :description "Unprivileged service gated on :readiness-provider readiness")

(:name :gen-demo
 :command ("/bin/false")
 :generation-slot :demo-app
 :generation-grace-seconds 5.0
 :dependencies ()
 :restart-policy :on-failure
 :max-restarts 5
 :backoff-seconds 0.1
 :autostart t
 :description "Generation-managed service proving automatic PID 1 rollback on trial crash-loop")

(:name :crash-demo
 :command ("/bin/sh" "-c" "echo crash-demo-starting; exit 42")
 :dependencies ()
 :restart-policy :on-failure
 :max-restarts 1
 :backoff-seconds 0.2
 :autostart nil
 :description "On-demand failing service to test crash-loop backoff and remote :invoke-restart")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyS0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached directly to ttyS0 via lilac-spawn")
