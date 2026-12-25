;; Pure-data session manager configuration for LILAC Bare-Metal Hardware Desktop.
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;;
;; Uses native hardware GPU acceleration (wlr_renderer_autocreate -> GLES2/EGL on
;; AMD Radeon / Intel / Mesa) and hardware cursors. To force software rendering
;; for troubleshooting, add "WLR_RENDERER=pixman" to :compositor-env.
;; Override greeter at boot with kernel cmdline: lilac.session_mode=autologin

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
                  "WLR_LIBINPUT_NO_DEVICES=1")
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
