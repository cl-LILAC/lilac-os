;; Pure-data authorization policy for lilac-hostd (ADR-011).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;; Rules are evaluated in order; first match wins; default fallback is :deny.

((:match (:uid 0) :ops :all :action :allow)
 (:match :any :ops (:ping :list-providers :net-links :net-routes :net-dns :net-status :os-list :power-status :power-policy :power-inhibitors :power-watch :audio-status :auth-status :auth-verify :auth-revoke :session-list :session-profiles :session-get :session-login :session-unlock :session-lock :session-logout) :action :allow)
 (:match (:group "seat") :ops (:world-fork :world-status :epoch-inventory :epoch-request :epoch-result :epoch-cancel :world-freeze :world-thaw :world-discard :world-install :world-trial :world-ready :world-confirm :world-rollback :pkg-status :pkg-install :pkg-activate :pkg-rollback :pkg-mark-unhealthy :pkg-remove :pkg-fork :power-inhibit :power-release :power-set-backlight :power-set-profile :audio-set-volume :audio-set-mute :audio-set-default) :action :allow)
 (:match (:group "wheel") :ops (:world-fork :world-status :epoch-inventory :epoch-request :epoch-result :epoch-cancel :world-freeze :world-thaw :world-discard :world-install :world-trial :world-ready :world-confirm :world-rollback :pkg-status :pkg-install :pkg-activate :pkg-rollback :pkg-mark-unhealthy :pkg-remove :pkg-fork :power-inhibit :power-release :power-set-backlight :power-set-profile :audio-set-volume :audio-set-mute :audio-set-default) :action :allow)
 (:match (:group "wheel") :ops (:net-up :net-down :net-dhcp :net-set-dns :host-stage :replica-export :replica-import :replica-prepare :slot-activate :slot-confirm :slot-rollback :os-create :os-delete :os-activate :os-confirm :os-rollback :os-prune :gen-install :power-suspend :power-set-policy :power-event :exec-privileged :service-control :system-power) :action :auth-required :ticket-ttl 300)
 (:match :any :ops :all :action :deny))
