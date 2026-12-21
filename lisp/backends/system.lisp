(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Composite System Backend (lilac-system-backend)
;;;
;;; Unifies cl-init (PID 1 service/fault/generation/power/events), lilac-logd
;;; (structured persistent logs), lilac-hostd (network & pluggable host
;;; providers), and linux-host-backend (unprivileged /proc & /sys fallback)
;;; behind a single os-protocol backend.
;;; ---------------------------------------------------------------------------

(defclass lilac-system-backend (os-backend)
  ((init-backend          :initarg :init-backend
                          :reader system-init-backend
                          :initform nil)
   (user-init-backend     :initarg :user-init-backend
                          :reader system-user-init-backend
                          :initform nil)
   (logd-backend          :initarg :logd-backend
                          :reader system-logd-backend
                          :initform nil)
   (host-backend          :initarg :host-backend
                          :reader system-host-backend
                          :initform nil)
   (fallback-host-backend :initarg :fallback-host-backend
                          :reader system-fallback-host-backend
                          :initform nil))
  (:default-initargs :name :lilac-system)
  (:documentation "Composite OS backend routing os-protocol operations across
cl-init (and optional user cl-init), lilac-logd, lilac-hostd, and a local linux-host fallback."))

(defun %sys-default-hostd-socket-path ()
  (if (boundp '*default-hostd-socket-path*)
      (symbol-value '*default-hostd-socket-path*)
      "/run/lilac/hostd.sock"))

(defun default-user-init-socket-path ()
  "Return <XDG_RUNTIME_DIR>/cl-init.sock when XDG_RUNTIME_DIR is set and non-empty, else NIL."
  (let ((rt (sb-ext:posix-getenv "XDG_RUNTIME_DIR")))
    (when (and rt (> (length rt) 0))
      (format nil "~A/cl-init.sock" (string-right-trim "/" rt)))))

(defun make-lilac-system-backend
    (&key (init-backend nil init-supplied-p)
          (user-init-backend nil user-init-supplied-p)
          (logd-backend nil logd-supplied-p)
          (host-backend nil host-supplied-p)
          (fallback-host-backend nil fallback-supplied-p)
          (init-socket-path "/run/cl-init/control.sock")
          (user-init-socket-path nil)
          (logd-socket-path *default-logd-socket-path*)
          (hostd-socket-path (%sys-default-hostd-socket-path)))
  "Construct a composite LILAC-SYSTEM-BACKEND.

Explicitly passing NIL for any sub-backend disables that component; omitting it
builds the default client using the corresponding socket path. USER-INIT-BACKEND
is optional and only constructed when :USER-INIT-BACKEND or :USER-INIT-SOCKET-PATH
is supplied."
  (let ((init (if init-supplied-p
                  init-backend
                  (when init-socket-path
                    (make-cl-init-backend :socket-path init-socket-path))))
        (user-init (if user-init-supplied-p
                       user-init-backend
                       (when user-init-socket-path
                         (make-cl-init-backend :socket-path user-init-socket-path))))
        (logd (if logd-supplied-p
                  logd-backend
                  (when logd-socket-path
                    (make-logd-backend :socket-path logd-socket-path))))
        (host (if host-supplied-p
                  host-backend
                  (when (and hostd-socket-path (fboundp 'make-hostd-backend))
                    (funcall (symbol-function 'make-hostd-backend)
                             :socket-path hostd-socket-path))))
        (fallback (if fallback-supplied-p
                      fallback-host-backend
                      (make-linux-host-backend))))
    (make-instance 'lilac-system-backend
                   :init-backend init
                   :user-init-backend user-init
                   :logd-backend logd
                   :host-backend host
                   :fallback-host-backend fallback)))

;;; ---------------------------------------------------------------------------
;;; Internal delegation helpers
;;; ---------------------------------------------------------------------------

(defun %sys-require-init (backend op)
  (or (system-init-backend backend)
      (%unsupported backend op)))

(defun %sys-require-logd (backend op)
  (or (system-logd-backend backend)
      (%unsupported backend op)))

(defun %sys-require-host (backend op)
  (or (system-host-backend backend)
      (%unsupported backend op)))

(defun %sys-ping-component (sub)
  (if (null sub)
      (list :ok nil :error "Backend not configured" :error-type :unconfigured)
      (handler-case
          (let ((res (ping-os-backend sub)))
            (if (and (%plist-p res)
                     (eq (getf res :ok :%absent) :%absent))
                (list* :ok t res)
                (if (%plist-p res)
                    res
                    (list :ok t :result res))))
        (os-backend-error (c)
          (list :ok nil
                :error (or (os-error-message c) (princ-to-string c))
                :error-type (os-error-type c))))))

;;; ---------------------------------------------------------------------------
;;; Capabilities & composite health ping
;;; ---------------------------------------------------------------------------

(defmethod backend-capabilities ((backend lilac-system-backend))
  (let ((caps nil))
    (dolist (sub (list (system-init-backend backend)
                       (system-user-init-backend backend)
                       (system-logd-backend backend)
                       (system-host-backend backend)
                       (system-fallback-host-backend backend)))
      (when sub
        (dolist (cap (backend-capabilities sub))
          (unless (member cap caps :test #'eq)
            (push cap caps)))))
    (nreverse caps)))

(defmethod ping-os-backend ((backend lilac-system-backend))
  (let* ((init-res (%sys-ping-component (system-init-backend backend)))
         (user-init (system-user-init-backend backend))
         (user-init-res (when user-init (%sys-ping-component user-init)))
         (logd-res (%sys-ping-component (system-logd-backend backend)))
         (host-res (%sys-ping-component (system-host-backend backend)))
         (any-up (and (or (getf init-res :ok)
                          (and user-init-res (getf user-init-res :ok))
                          (getf logd-res :ok)
                          (getf host-res :ok))
                      t)))
    (if user-init
        (list :ok any-up
              :init init-res
              :user-init user-init-res
              :logd logd-res
              :host host-res)
        (list :ok any-up
              :init init-res
              :logd logd-res
              :host host-res))))

;;; ---------------------------------------------------------------------------
;;; Init-delegated operations: services, faults, generations, power, events
;;; ---------------------------------------------------------------------------

(defmethod list-os-services ((backend lilac-system-backend))
  (list-os-services (%sys-require-init backend :list-services)))

(defmethod start-os-service ((backend lilac-system-backend) name)
  (start-os-service (%sys-require-init backend :start-service) name))

(defmethod stop-os-service ((backend lilac-system-backend) name)
  (stop-os-service (%sys-require-init backend :stop-service) name))

(defmethod restart-os-service ((backend lilac-system-backend) name)
  (restart-os-service (%sys-require-init backend :restart-service) name))

(defmethod reload-os-manifests ((backend lilac-system-backend) &key path dir)
  (reload-os-manifests (%sys-require-init backend :reload-manifests)
                       :path path :dir dir))

(defmethod list-os-faults ((backend lilac-system-backend))
  (list-os-faults (%sys-require-init backend :list-faults)))

(defmethod invoke-os-restart ((backend lilac-system-backend) fault-id restart)
  (invoke-os-restart (%sys-require-init backend :invoke-restart) fault-id restart))

(defmethod request-os-power ((backend lilac-system-backend) action)
  (case action
    ((:suspend :hibernate :freeze :hybrid-sleep)
     (let ((state (case action (:suspend :mem) (:hibernate :disk) (t action))))
       (list* :action action (suspend-os backend :state state))))
    (otherwise (request-os-power (%sys-require-init backend :system-power) action))))

(defmethod list-os-generations ((backend lilac-system-backend) &key slot)
  (list-os-generations (%sys-require-init backend :list-generations) :slot slot))

(defmethod activate-os-generation ((backend lilac-system-backend) slot id
                                   &key (trial t) grace-seconds max-trial-failures)
  (activate-os-generation (%sys-require-init backend :activate-generation)
                          slot id
                          :trial trial
                          :grace-seconds grace-seconds
                          :max-trial-failures max-trial-failures))

(defmethod rollback-os-generation ((backend lilac-system-backend) slot &key id)
  (rollback-os-generation (%sys-require-init backend :rollback-generation) slot :id id))

(defmethod confirm-os-generation-healthy ((backend lilac-system-backend) slot)
  (confirm-os-generation-healthy (%sys-require-init backend :confirm-generation-healthy) slot))

(defmethod install-os-generation-bundle ((backend lilac-system-backend) slot bundle-path
                                         &key id activate-p (trial-p t) proof)
  (install-os-generation-bundle (%sys-require-host backend :gen-install)
                                slot bundle-path
                                :proof proof :id id
                                :activate-p activate-p
                                :trial-p trial-p))

(defmethod open-os-event-stream ((backend lilac-system-backend)
                                 &key (topics '(:service :log :uevent)))
  (open-os-event-stream (%sys-require-init backend :subscribe-events) :topics topics))

;;; ---------------------------------------------------------------------------
;;; Log operations (logd primary, cl-init fallback on list-os-logs)
;;; ---------------------------------------------------------------------------

(defmethod list-os-logs ((backend lilac-system-backend) &key (limit 50) subsystem)
  (let ((logd (system-logd-backend backend))
        (init (system-init-backend backend)))
    (cond
      (logd
       (handler-case
           (list-os-logs logd :limit limit :subsystem subsystem)
         (os-connection-error (c)
           (if init
               (list-os-logs init :limit limit :subsystem subsystem)
               (error c)))))
      (init
       (list-os-logs init :limit limit :subsystem subsystem))
      (t nil))))

(defmethod query-os-logs ((backend lilac-system-backend)
                          &key (limit 50) source min-level subsystem
                               since until contains data-key data-value after-seq)
  (query-os-logs (%sys-require-logd backend :query-logs)
                 :limit limit
                 :source source
                 :min-level min-level
                 :subsystem subsystem
                 :since since
                 :until until
                 :contains contains
                 :data-key data-key
                 :data-value data-value
                 :after-seq after-seq))

(defmethod submit-os-log ((backend lilac-system-backend) level subsystem message
                          &key (source :app) data)
  (submit-os-log (%sys-require-logd backend :append-log)
                 level subsystem message :source source :data data))

;;; ---------------------------------------------------------------------------
;;; Mounts, networking, and host providers (hostd primary, linux-host fallback)
;;; ---------------------------------------------------------------------------

(defmethod list-os-mounts ((backend lilac-system-backend))
  (let ((host (system-host-backend backend))
        (fallback (system-fallback-host-backend backend)))
    (cond
      ((and host (member :mounts (backend-capabilities host) :test #'eq))
       (handler-case
           (list-os-mounts host)
         (os-connection-error (c)
           (if fallback
               (list-os-mounts fallback)
               (error c)))))
      (fallback
       (list-os-mounts fallback))
      (t nil))))

(defmethod list-os-network-links ((backend lilac-system-backend))
  (let ((host (system-host-backend backend))
        (fallback (system-fallback-host-backend backend)))
    (cond
      (host
       (handler-case
           (list-os-network-links host)
         (os-connection-error (c)
           (if fallback
               (list-os-network-links fallback)
               (error c)))))
      (fallback
       (list-os-network-links fallback))
      (t nil))))

(defmethod list-os-network-routes ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (list-os-network-routes host))))

(defmethod os-network-dns ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (os-network-dns host))))

(defmethod configure-os-network-link ((backend lilac-system-backend) name &key state)
  (configure-os-network-link (%sys-require-host backend :configure-network-link)
                             name :state state))

(defmethod request-os-network-dhcp ((backend lilac-system-backend) name)
  (request-os-network-dhcp (%sys-require-host backend :network-dhcp) name))

(defmethod set-os-dns ((backend lilac-system-backend) nameservers &key search-domains)
  (set-os-dns (%sys-require-host backend :set-dns)
              nameservers :search-domains search-domains))

(defmethod list-os-host-providers ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (list-os-host-providers host))))

;;; ---------------------------------------------------------------------------
;;; Gear-2 OS snapshot operations (delegated to lilac-hostd)
;;; ---------------------------------------------------------------------------

(defmethod list-os-snapshots ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (list-os-snapshots host))))

(defmethod create-os-snapshot ((backend lilac-system-backend) id
                               &key description source-subvol pinned)
  (create-os-snapshot (%sys-require-host backend :os-create)
                      id
                      :description description
                      :source-subvol source-subvol
                      :pinned pinned))

(defmethod delete-os-snapshot ((backend lilac-system-backend) id)
  (delete-os-snapshot (%sys-require-host backend :os-delete) id))

(defmethod activate-os-snapshot ((backend lilac-system-backend) id
                                 &key (trial t) (max-trial-boots 2))
  (activate-os-snapshot (%sys-require-host backend :os-activate)
                        id
                        :trial trial
                        :max-trial-boots max-trial-boots))

(defmethod confirm-os-snapshot-healthy ((backend lilac-system-backend))
  (confirm-os-snapshot-healthy (%sys-require-host backend :os-confirm)))

(defmethod rollback-os-snapshot ((backend lilac-system-backend) &key id)
  (rollback-os-snapshot (%sys-require-host backend :os-rollback) :id id))

(defmethod prune-os-snapshots ((backend lilac-system-backend) &key (keep 5))
  (prune-os-snapshots (%sys-require-host backend :os-prune) :keep keep))

;;; ---------------------------------------------------------------------------
;;; Power & Audio operations (delegated to lilac-hostd)
;;; ---------------------------------------------------------------------------

(defmethod get-os-power-status ((backend lilac-system-backend))
  (get-os-power-status (%sys-require-host backend :power-status)))

(defmethod set-os-backlight ((backend lilac-system-backend) brightness-percent &key device)
  (set-os-backlight (%sys-require-host backend :power-set-backlight)
                    brightness-percent :device device))

(defmethod set-os-power-profile ((backend lilac-system-backend) profile)
  (set-os-power-profile (%sys-require-host backend :power-set-profile) profile))

(defmethod suspend-os ((backend lilac-system-backend) &key (state :mem) force)
  (suspend-os (%sys-require-host backend :power-suspend) :state state :force force))

(defmethod list-os-sleep-inhibitors ((backend lilac-system-backend))
  (list-os-sleep-inhibitors (%sys-require-host backend :power-inhibitors)))

(defmethod acquire-os-sleep-inhibitor ((backend lilac-system-backend) reason &key (seconds 300))
  (acquire-os-sleep-inhibitor (%sys-require-host backend :power-inhibit) reason :seconds seconds))

(defmethod release-os-sleep-inhibitor ((backend lilac-system-backend) id)
  (release-os-sleep-inhibitor (%sys-require-host backend :power-release) id))

(defmethod get-os-power-policy ((backend lilac-system-backend))
  (get-os-power-policy (%sys-require-host backend :power-policy)))

(defmethod set-os-power-policy ((backend lilac-system-backend) changes)
  (set-os-power-policy (%sys-require-host backend :power-set-policy) changes))

(defmethod handle-os-power-event ((backend lilac-system-backend) event &key idle-seconds)
  (handle-os-power-event (%sys-require-host backend :power-event) event :idle-seconds idle-seconds))

(defmethod watch-os-power ((backend lilac-system-backend) callback &key session stop-p)
  (watch-os-power (%sys-require-host backend :power-watch) callback :session session :stop-p stop-p))

(defmethod get-os-audio-status ((backend lilac-system-backend) &key runtime-dir)
  (get-os-audio-status (%sys-require-host backend :audio-status) :runtime-dir runtime-dir))

(defmethod set-os-audio-volume ((backend lilac-system-backend) node-id volume &key runtime-dir)
  (set-os-audio-volume (%sys-require-host backend :audio-set-volume)
                       node-id volume :runtime-dir runtime-dir))

(defmethod set-os-audio-mute ((backend lilac-system-backend) node-id muted &key runtime-dir)
  (set-os-audio-mute (%sys-require-host backend :audio-set-mute)
                     node-id muted :runtime-dir runtime-dir))

(defmethod set-os-default-audio-node ((backend lilac-system-backend) node-id &key runtime-dir)
  (set-os-default-audio-node (%sys-require-host backend :audio-set-default)
                             node-id :runtime-dir runtime-dir))

;;; ---------------------------------------------------------------------------
;;; Authentication & Zero-Setuid Privileged Execution (delegated to lilac-hostd)
;;; ---------------------------------------------------------------------------

(defmethod get-os-auth-status ((backend lilac-system-backend))
  (get-os-auth-status (%sys-require-host backend :auth-status)))

(defmethod authenticate-os-user ((backend lilac-system-backend) password &key ttl)
  (authenticate-os-user (%sys-require-host backend :auth-verify) password :ttl ttl))

(defmethod revoke-os-auth ((backend lilac-system-backend))
  (revoke-os-auth (%sys-require-host backend :auth-revoke)))

(defmethod exec-os-privileged ((backend lilac-system-backend) command &key working-dir env)
  (exec-os-privileged (%sys-require-host backend :exec-privileged)
                      command :working-dir working-dir :env env))

;;; ---------------------------------------------------------------------------
;;; Session / Login Management (delegated to lilac-hostd)
;;; ---------------------------------------------------------------------------

(defmethod list-os-sessions ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (list-os-sessions host))))

(defmethod list-os-session-profiles ((backend lilac-system-backend))
  (let ((host (system-host-backend backend)))
    (when host
      (list-os-session-profiles host))))

(defmethod get-os-session ((backend lilac-system-backend) id)
  (let ((host (system-host-backend backend)))
    (when host
      (get-os-session host id))))

(defmethod login-os-session ((backend lilac-system-backend) username password
                             &key seat vt command profile)
  (login-os-session (%sys-require-host backend :session-login)
                    username password :seat seat :vt vt :command command :profile profile))

(defmethod logout-os-session ((backend lilac-system-backend) id)
  (logout-os-session (%sys-require-host backend :session-logout) id))

(defmethod lock-os-session ((backend lilac-system-backend) id)
  (lock-os-session (%sys-require-host backend :session-lock) id))

(defmethod unlock-os-session ((backend lilac-system-backend) id password)
  (unlock-os-session (%sys-require-host backend :session-unlock) id password))

;;; ---------------------------------------------------------------------------
;;; Object inspection routing
;;; ---------------------------------------------------------------------------

(defmethod inspect-os-object ((backend lilac-system-backend) kind name)
  (case kind
    ((:service :generation :fault)
     (inspect-os-object (%sys-require-init backend :inspect-object) kind name))
    ((:snapshot :os-snapshot)
     (let ((host (system-host-backend backend)))
       (when host
         (inspect-os-object host :os-snapshot name))))
    (:mount
     (let ((host (system-host-backend backend))
           (fallback (system-fallback-host-backend backend)))
       (cond
         ((and host (member :mounts (backend-capabilities host) :test #'eq))
          (handler-case
              (inspect-os-object host :mount name)
            (os-connection-error (c)
              (if fallback
                  (inspect-os-object fallback :mount name)
                  (error c)))))
         (fallback
          (inspect-os-object fallback :mount name))
         (t nil))))
    (:network-link
     (let ((host (system-host-backend backend))
           (fallback (system-fallback-host-backend backend)))
       (cond
         (host
          (handler-case
              (or (inspect-os-object host :network-link name)
                  (find name (list-os-network-links host)
                        :key #'os-network-link-name :test #'string=))
            (os-connection-error (c)
              (if fallback
                  (inspect-os-object fallback :network-link name)
                  (error c)))))
         (fallback
          (inspect-os-object fallback :network-link name))
         (t nil))))
    (:stats
     (let ((logd (system-logd-backend backend)))
       (when logd
         (inspect-os-object logd :stats name))))
    (:power
     (let ((host (system-host-backend backend)))
       (when host
         (get-os-power-status host))))
    (:audio
     (let ((host (system-host-backend backend)))
       (when host
         (get-os-audio-status host))))
    (:session
     (let ((host (system-host-backend backend)))
       (when host
         (inspect-os-object host :session name))))
    (otherwise nil)))
