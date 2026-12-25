;; Pure-data session manager configuration for MNT Reform 2 (imx8mq, aarch64).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;;
;; Defaults to :kms-minimal (Generix Pure KMS Minimal — zero Wayland/wlroots).
;; Use Tab / F2 or /s at the greeter to switch to full :generix (Wayland),
;; legacy :minimal / :minimal-pixman (Wayland + cadrlet in foot), :kms-bridge,
;; or full Pure KMS :kms.
;; Override at boot with kernel cmdline:
;;   lilac.session=kms-minimal|kms|generix|minimal|minimal-pixman|kms-bridge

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
                  "XDG_CURRENT_DESKTOP=generix"
                  "LIBSEAT_BACKEND=seatd"
                  "WLR_LIBINPUT_NO_DEVICES=1")
 :default-session :kms-minimal
 :sessions ((:id :kms-minimal
             :label "Generix Minimal (Pure KMS, no Wayland)"
             :args ("--backend" "kms" "--minimal")
             :env ("GENERIX_HAL_BACKEND=kms"
                   "LILAC_SESSION_PROFILE=minimal"))
            (:id :kms
             :label "Generix Pure KMS (no Wayland)"
             :args ("--backend" "kms")
             :env ("GENERIX_HAL_BACKEND=kms"))
            (:id :generix
             :label "Generix Desktop"
             :args ()
             :env ("XDG_SESSION_TYPE=wayland"))
            (:id :minimal
             :label "Generix Minimal (Wayland + cadrlet)"
             :args ("--minimal")
             :env ("XDG_SESSION_TYPE=wayland"
                   "LILAC_SESSION_PROFILE=minimal"))
            (:id :minimal-pixman
             :label "Generix Minimal (Wayland + cadrlet, pixman)"
             :args ("--minimal")
             :env ("XDG_SESSION_TYPE=wayland"
                   "LILAC_SESSION_PROFILE=minimal"
                   "WLR_RENDERER=pixman"))
            (:id :kms-bridge
             :label "Generix KMS + Wayland Bridge (experimental)"
             :args ("--backend" "kms" "--with-wl-bridge")
             :env ("XDG_SESSION_TYPE=wayland"
                   "GENERIX_HAL_BACKEND=kms"
                   "GENERIX_WL_BRIDGE=1"))))
