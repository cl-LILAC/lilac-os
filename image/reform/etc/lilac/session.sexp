;; Pure-data session manager configuration for MNT Reform 2 (imx8mq, aarch64).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;;
;; Defaults to :minimal (Generix thin Wayland WM + cadrlet in foot).
;; Use Tab / F2 or /s at the greeter to switch to :minimal-pixman (A/B test
;; software Pixman vs. etnaviv GLES2) or full :generix desktop.
;; Override at boot with kernel cmdline: lilac.session=generix|minimal|minimal-pixman

(:version 1
 :mode :greeter
 :seat "seat0"
 :vt 1
 :autologin-user "swatson"
 :manage-compositor t
 :generation-slot :desktop
 :runtime-dir-root "/run/user"
 :user-supervisor ("/usr/local/bin/cl-init" "--serve")
 :compositor ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop")
 :working-dir "/opt/generix"
 :compositor-env ("TERMINAL=/usr/bin/foot"
                  "XDG_SESSION_TYPE=wayland"
                  "XDG_CURRENT_DESKTOP=generix"
                  "LIBSEAT_BACKEND=seatd"
                  "WLR_LIBINPUT_NO_DEVICES=1")
 :default-session :minimal
 :sessions ((:id :minimal
             :label "Generix Minimal (cadrlet)"
             :args ("--minimal")
             :env ("LILAC_SESSION_PROFILE=minimal"))
            (:id :minimal-pixman
             :label "Generix Minimal (cadrlet, pixman)"
             :args ("--minimal")
             :env ("LILAC_SESSION_PROFILE=minimal"
                   "WLR_RENDERER=pixman"))
            (:id :generix
             :label "Generix Desktop"
             :args ())
            (:id :kms-bridge
             :label "Generix KMS + Wayland Bridge (experimental)"
             :args ("--backend" "kms" "--with-wl-bridge")
             :env ("GENERIX_HAL_BACKEND=kms"
                   "GENERIX_WL_BRIDGE=1"))
            (:id :kms
             :label "Generix Pure KMS (no Wayland)"
             :args ("--backend" "kms")
             :env ("GENERIX_HAL_BACKEND=kms"))))
