;; Pure-data authorization policy for headless lilac-hostd (ADR-011).
;; Loaded with *read-eval* strictly NIL and reader macros rejected.
;; Rules are evaluated in order; first match wins; default fallback is :deny.

((:match (:uid 0) :ops :all :action :allow)
 (:match :any :ops (:ping :list-providers :net-links :net-routes :net-dns :net-status :os-list :host-status :power-status :power-policy :power-inhibitors :power-watch :auth-status :auth-verify :auth-revoke) :action :allow)
 (:match (:group "wheel") :ops (:net-up :net-down :net-dhcp :net-set-dns :host-stage :replica-export :replica-import :replica-prepare :slot-activate :slot-confirm :slot-rollback :os-create :os-delete :os-activate :os-confirm :os-rollback :os-prune :gen-install :power-suspend :power-set-policy :power-event :exec-privileged :service-control :system-power) :action :auth-required :ticket-ttl 300)
 (:match :any :ops :all :action :deny))
