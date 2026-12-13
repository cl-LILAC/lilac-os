;; Per-user session manifest supervised by unprivileged `cl-init --serve`
;; on /run/user/1000/cl-init.sock (ADR-006).
;; Drop additional user services into ~/.config/lilac/services.d/*.lisp and
;; run `lilac-ctl --user reload`.

(:name :session-ready
 :command ("/bin/sh" "-c" "printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 5.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Lightweight per-user session anchor service")
