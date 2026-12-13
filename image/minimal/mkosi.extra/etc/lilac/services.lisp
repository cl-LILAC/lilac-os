;; Declarative boot manifest for LILAC minimal serial QEMU MVP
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
 :description "Holistic structured logging daemon (ingests cl-init streams + /dev/kmsg to /var/log/lilac)")

(:name :lilac-hostd
 :command ("/usr/local/bin/lilac-hostd" "--serve" "--socket" "/run/lilac/hostd.sock")
 :dependencies ()
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 25.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Consolidated host daemon (pluggable Linux networking + future power/snapshot providers)")

(:name :ctl-probe
 :command ("/bin/sh" "-c" "echo \"CTL_STATUS=$(/usr/local/bin/lilac-ctl --sexp status | tr '\\n' ' ')\" && echo \"CTL_NET=$(/usr/local/bin/lilac-ctl --sexp net status | tr '\\n' ' ')\" && echo \"CTL_PROV=$(/usr/local/bin/lilac-ctl --sexp providers | tr '\\n' ' ')\"")
 :dependencies (:lilac-hostd :lilac-logd)
 :restart-policy :never
 :autostart nil
 :description "One-shot verification probe exercising lilac-ctl across cl-init, lilac-logd, and lilac-hostd")

(:name :logd-probe
 :command ("/bin/sh" "-c" "/usr/local/bin/lilac-logd --ctl /run/lilac/logd.sock '(:op :append :args (:source :app :level :info :subsystem :smoke :message \"logd-app-ping\" :data (:ok t)))' && echo \"KMSG=$(/usr/local/bin/lilac-logd --ctl /run/lilac/logd.sock '(:op :query :args (:source :kernel :limit 5))' | tr '\\n' ' ')\" && echo \"GENLOG=$(/usr/local/bin/lilac-logd --ctl /run/lilac/logd.sock '(:op :query :args (:source :generation :limit 5))' | tr '\\n' ' ')\" && echo \"STATS=$(/usr/local/bin/lilac-logd --ctl /run/lilac/logd.sock stats | tr '\\n' ' ')\"")
 :dependencies (:lilac-logd)
 :restart-policy :never
 :autostart nil
 :description "One-shot verification probe querying lilac-logd for /dev/kmsg, generation, and app logs")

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
