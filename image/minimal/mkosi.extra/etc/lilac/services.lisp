;; Declarative boot manifest for LILAC minimal serial QEMU MVP
;; Read by lilac-init with *read-eval* strictly NIL.

(:name :heartbeat
 :command ("/bin/sh" "-c" "i=0; while true; do i=$((i+1)); echo \"lilac-heartbeat tick=$i uptime=$(cut -d' ' -f1 /proc/uptime)\"; sleep 10; done")
 :dependencies ()
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Periodic heartbeat service proving live stdout capture and cgroup2 supervision")

(:name :crash-demo
 :command ("/bin/sh" "-c" "echo crash-demo-starting; exit 42")
 :dependencies ()
 :restart-policy :on-failure
 :max-restarts 1
 :backoff-seconds 0.2
 :autostart nil
 :description "On-demand failing service to test crash-loop backoff and remote :invoke-restart")

(:name :console-shell
 :command ("/bin/sh" "-c" "exec /usr/bin/setsid -cw /bin/sh -i </dev/ttyS0 >/dev/ttyS0 2>&1")
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand interactive root shell attached to ttyS0")
