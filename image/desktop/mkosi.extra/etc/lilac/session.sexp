;; Pure-data session manager configuration for lilac-hostd (ADR-011 Slice 3).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;; In :autologin mode, lilac-hostd prepares /run/user/<uid>, user home dirs,
;; and spawns the per-user cl-init --serve supervisor before signaling readiness.
;; :manage-compositor NIL leaves :generix supervised by PID 1 under :generation-slot :desktop.

(:version 1
 :mode :autologin
 :seat "seat0"
 :vt 1
 :autologin-user "lilac"
 :manage-compositor nil
 :runtime-dir-root "/run/user"
 :user-supervisor ("/usr/local/bin/cl-init" "--serve")
 :compositor ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop")
 :working-dir "/opt/generix")
