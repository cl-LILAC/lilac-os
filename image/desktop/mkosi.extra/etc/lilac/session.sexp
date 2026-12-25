;; Pure-data session manager configuration for lilac-hostd (ADR-011 Slice 3).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;;
;; Default desktop boot runs the unprivileged VT1 greeter (:mode :greeter).
;; On successful PAM login via lilac-auth, lilac-hostd prepares /run/user/<uid>,
;; starts the user's cl-init --serve supervisor, resolves the active Pillar 2
;; :desktop generation command, and launches Generix on DRM/KMS via seatd.
;; Override at boot with kernel cmdline: lilac.session_mode=autologin

(:version 1
 :mode :greeter
 :seat "seat0"
 :vt 1
 :autologin-user "lilac"
 :manage-compositor t
 :generation-slot :desktop
 :runtime-dir-root "/run/user"
 :user-supervisor ("/usr/local/bin/cl-init" "--serve")
 :compositor ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop")
 :working-dir "/opt/generix"
 :compositor-env ("TERMINAL=/usr/bin/foot"
                  "XDG_CURRENT_DESKTOP=generix"
                  "LIBSEAT_BACKEND=seatd"
                  "WLR_RENDERER=pixman"
                  "WLR_LIBINPUT_NO_DEVICES=1"
                  "WLR_NO_HARDWARE_CURSORS=1")
 :default-session :generix
 :sessions ((:id :generix
             :label "Generix Desktop"
             :args ()
             :env ("XDG_SESSION_TYPE=wayland"))
            (:id :minimal
             :label "Generix Minimal (cadrlet)"
             :args ("--minimal")
             :env ("XDG_SESSION_TYPE=wayland"
                   "LILAC_SESSION_PROFILE=minimal"))
            (:id :kms-bridge
             :label "Generix KMS + Wayland Bridge (experimental)"
             :args ("--backend" "kms" "--with-wl-bridge")
             :env ("XDG_SESSION_TYPE=wayland"
                   "GENERIX_HAL_BACKEND=kms"
                   "GENERIX_WL_BRIDGE=1"))
            (:id :kms
             :label "Generix Pure KMS (no Wayland)"
             :args ("--backend" "kms")
             :env ("GENERIX_HAL_BACKEND=kms"))
            (:id :kms-minimal
             :label "Generix Minimal (Pure KMS, no Wayland)"
             :args ("--backend" "kms" "--minimal")
             :env ("GENERIX_HAL_BACKEND=kms"
                   "LILAC_SESSION_PROFILE=minimal"))))
