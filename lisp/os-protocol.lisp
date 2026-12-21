(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; OS Backend Protocol (seam between lisp-de Presentations and OS plumbing)
;;; ---------------------------------------------------------------------------

(defclass os-backend ()
  ((name :initarg :name :reader backend-name :initform :abstract))
  (:documentation "Base class for OS inspection/control backends."))

(defgeneric backend-capabilities (backend)
  (:documentation "Return list of capability keywords supported by BACKEND.")
  (:method ((backend os-backend)) nil))

(define-condition os-backend-error (error)
  ((backend :initarg :backend :reader os-error-backend)
   (operation :initarg :operation :reader os-error-operation)
   (type :initarg :type :reader os-error-type :initform :backend-error)
   (message :initarg :message :reader os-error-message)
   (restarts :initarg :restarts :reader os-error-restarts :initform nil))
  (:report (lambda (condition stream)
             (format stream "~S ~S (~S): ~A"
                     (backend-name (os-error-backend condition))
                     (os-error-operation condition)
                     (os-error-type condition)
                     (os-error-message condition)))))

(define-condition os-connection-error (os-backend-error) ()
  (:default-initargs :type :connection-error)
  (:documentation "Transport failure, including timeout or unexpected disconnect."))

(define-condition os-protocol-error (os-backend-error) ()
  (:default-initargs :type :protocol-error)
  (:documentation "A control message was invalid or the peer rejected the request."))

(define-condition os-remote-error (os-protocol-error) ()
  (:documentation "A well-formed error reply. TYPE, MESSAGE and RESTARTS come from the peer."))

(defun %unsupported (backend operation)
  (error 'os-backend-error :backend backend :operation operation
                           :type :unsupported-operation
                           :message "Operation unavailable on this backend"))

(defgeneric ping-os-backend (backend)
  (:documentation "Return a plist describing the backend's liveness and version.")
  (:method ((backend os-backend)) (%unsupported backend :ping)))

(defgeneric list-os-services (backend)
  (:documentation "Return list of OS-SERVICE objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-mounts (backend)
  (:documentation "Return list of OS-MOUNT objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-network-links (backend)
  (:documentation "Return list of OS-NETWORK-LINK objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-network-routes (backend)
  (:documentation "Return list of OS-NETWORK-ROUTE objects.")
  (:method ((backend os-backend)) nil))

(defgeneric os-network-dns (backend)
  (:documentation "Return an OS-DNS-CONFIG object describing active resolver configuration, or NIL.")
  (:method ((backend os-backend)) nil))

(defgeneric configure-os-network-link (backend name &key state)
  (:documentation "Set administrative link STATE (:UP or :DOWN) on interface NAME.")
  (:method ((backend os-backend) name &key state)
    (declare (ignore name state))
    (%unsupported backend :configure-network-link)))

(defgeneric request-os-network-dhcp (backend name)
  (:documentation "Request DHCP address/route/DNS configuration on interface NAME.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :network-dhcp)))

(defgeneric set-os-dns (backend nameservers &key search-domains)
  (:documentation "Configure resolver NAMESERVERS (list of IP strings) and optional SEARCH-DOMAINS.")
  (:method ((backend os-backend) nameservers &key search-domains)
    (declare (ignore nameservers search-domains))
    (%unsupported backend :set-dns)))

(defgeneric list-os-host-providers (backend)
  (:documentation "Return list of OS-HOST-PROVIDER-INFO objects registered in the host daemon.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-snapshots (backend)
  (:documentation "Return list of OS-SNAPSHOT objects representing Gear-2 OS filesystem generations.")
  (:method ((backend os-backend)) nil))

(defgeneric create-os-snapshot (backend id &key description source-subvol pinned)
  (:documentation "Create a bootable OS filesystem snapshot generation ID and return its OS-SNAPSHOT.")
  (:method ((backend os-backend) id &key description source-subvol pinned)
    (declare (ignore id description source-subvol pinned))
    (%unsupported backend :os-create)))

(defgeneric delete-os-snapshot (backend id)
  (:documentation "Delete an inactive, unpinned OS snapshot generation ID.")
  (:method ((backend os-backend) id)
    (declare (ignore id))
    (%unsupported backend :os-delete)))

(defgeneric activate-os-snapshot (backend id &key trial max-trial-boots)
  (:documentation "Select OS snapshot generation ID for next boot (trial by default) and return OS-SNAPSHOT.")
  (:method ((backend os-backend) id &key trial max-trial-boots)
    (declare (ignore id trial max-trial-boots))
    (%unsupported backend :os-activate)))

(defgeneric confirm-os-snapshot-healthy (backend)
  (:documentation "Promote the currently active trial OS snapshot to known-good and return OS-SNAPSHOT.")
  (:method ((backend os-backend))
    (%unsupported backend :os-confirm)))

(defgeneric rollback-os-snapshot (backend &key id)
  (:documentation "Stage rollback of OS generation slot to known-good (or explicit ID) for next boot.")
  (:method ((backend os-backend) &key id)
    (declare (ignore id))
    (%unsupported backend :os-rollback)))

(defgeneric prune-os-snapshots (backend &key keep)
  (:documentation "Delete oldest unpinned inactive OS snapshots beyond KEEP, returning deleted IDs.")
  (:method ((backend os-backend) &key keep)
    (declare (ignore keep))
    (%unsupported backend :os-prune)))

(defgeneric get-os-power-status (backend)
  (:documentation "Return an OS-POWER-STATUS snapshot (AC, batteries, sleep states, backlights, profile).")
  (:method ((backend os-backend))
    (%unsupported backend :power-status)))

(defgeneric set-os-backlight (backend brightness-percent &key device)
  (:documentation "Set backlight brightness (0..100 integer percent) on DEVICE (or primary backlight).")
  (:method ((backend os-backend) brightness-percent &key device)
    (declare (ignore brightness-percent device))
    (%unsupported backend :power-set-backlight)))

(defgeneric set-os-power-profile (backend profile)
  (:documentation "Set active power PROFILE (:POWER-SAVER, :BALANCED, or :PERFORMANCE).")
  (:method ((backend os-backend) profile)
    (declare (ignore profile))
    (%unsupported backend :power-set-profile)))

(defgeneric suspend-os (backend &key state force)
  (:documentation "Sleep until resume. STATE is :mem, :s2idle, :deep, :freeze, :disk or :hybrid-sleep.
FORCE requires separate authorization and only overrides advisory inhibitors.")
  (:method ((backend os-backend) &key state force)
    (declare (ignore state force))
    (%unsupported backend :power-suspend)))

(defgeneric list-os-sleep-inhibitors (backend)
  (:method ((backend os-backend)) (%unsupported backend :power-inhibitors)))

(defgeneric acquire-os-sleep-inhibitor (backend reason &key seconds)
  (:documentation "Return an expiring sleep inhibitor with an opaque :id owned by the peer UID.")
  (:method ((backend os-backend) reason &key seconds)
    (declare (ignore reason seconds))
    (%unsupported backend :power-inhibit)))

(defgeneric release-os-sleep-inhibitor (backend id)
  (:method ((backend os-backend) id)
    (declare (ignore id))
    (%unsupported backend :power-release)))

(defgeneric get-os-power-policy (backend)
  (:method ((backend os-backend)) (%unsupported backend :power-policy)))

(defgeneric set-os-power-policy (backend changes)
  (:documentation "Apply a validated plist of AC/battery policy changes. Return the full policy.")
  (:method ((backend os-backend) changes)
    (declare (ignore changes))
    (%unsupported backend :power-set-policy)))

(defgeneric handle-os-power-event (backend event &key idle-seconds)
  (:documentation "Apply host policy to a trusted :lid-close, :power-button or :idle event.")
  (:method ((backend os-backend) event &key idle-seconds)
    (declare (ignore event idle-seconds))
    (%unsupported backend :power-event)))

(defgeneric watch-os-power (backend callback &key session stop-p)
  (:documentation "Receive sleep events on a dedicated connection until STOP-P returns true.
Only a session's compositor can supply SESSION. Its callback must return true
on :prepare-sleep after locking, without making another synchronous hostd call.")
  (:method ((backend os-backend) callback &key session stop-p)
    (declare (ignore callback session stop-p))
    (%unsupported backend :power-watch)))

(defgeneric get-os-audio-status (backend &key runtime-dir)
  (:documentation "Return an OS-AUDIO-STATUS snapshot (PipeWire sinks/sources or ALSA card inventory).")
  (:method ((backend os-backend) &key runtime-dir)
    (declare (ignore runtime-dir))
    (%unsupported backend :audio-status)))

(defgeneric set-os-audio-volume (backend node-id volume &key runtime-dir)
  (:documentation "Set audio node NODE-ID volume (float 0.0..1.5, or integer percent 0..150).")
  (:method ((backend os-backend) node-id volume &key runtime-dir)
    (declare (ignore node-id volume runtime-dir))
    (%unsupported backend :audio-set-volume)))

(defgeneric set-os-audio-mute (backend node-id muted &key runtime-dir)
  (:documentation "Set audio node NODE-ID mute state (T, NIL, or :TOGGLE).")
  (:method ((backend os-backend) node-id muted &key runtime-dir)
    (declare (ignore node-id muted runtime-dir))
    (%unsupported backend :audio-set-mute)))

(defgeneric set-os-default-audio-node (backend node-id &key runtime-dir)
  (:documentation "Set default PipeWire/WirePlumber sink or source to NODE-ID.")
  (:method ((backend os-backend) node-id &key runtime-dir)
    (declare (ignore node-id runtime-dir))
    (%unsupported backend :audio-set-default)))

(defgeneric get-os-auth-status (backend)
  (:documentation "Return a plist describing caller identity and auth ticket status.")
  (:method ((backend os-backend))
    (%unsupported backend :auth-status)))

(defgeneric authenticate-os-user (backend password &key ttl)
  (:documentation "Verify caller's password via PAM helper and grant a monotonic auth ticket.")
  (:method ((backend os-backend) password &key ttl)
    (declare (ignore password ttl))
    (%unsupported backend :auth-verify)))

(defgeneric revoke-os-auth (backend)
  (:documentation "Revoke caller's active auth ticket on BACKEND.")
  (:method ((backend os-backend))
    (%unsupported backend :auth-revoke)))

(defgeneric exec-os-privileged (backend command &key working-dir env)
  (:documentation "Execute COMMAND (list of strings, no shell) with root privilege via BACKEND.
Returns a plist (:EXIT-CODE int :STDOUT string :STDERR string).")
  (:method ((backend os-backend) command &key working-dir env)
    (declare (ignore command working-dir env))
    (%unsupported backend :exec-privileged)))

(defgeneric list-os-sessions (backend)
  (:documentation "Return list of active OS-SESSION objects.")
  (:method ((backend os-backend)) nil))

(defgeneric list-os-session-profiles (backend)
  (:documentation "Return plist (:DEFAULT keyword-or-nil :PROFILES list) describing configured login session profiles, or NIL.")
  (:method ((backend os-backend)) nil))

(defgeneric get-os-session (backend id)
  (:documentation "Return the OS-SESSION object for ID, or NIL if not found.")
  (:method ((backend os-backend) id)
    (declare (ignore id))
    nil))

(defgeneric login-os-session (backend username password &key seat vt command profile)
  (:documentation "Authenticate USERNAME with PASSWORD and open a login session, returning OS-SESSION.")
  (:method ((backend os-backend) username password &key seat vt command profile)
    (declare (ignore username password seat vt command profile))
    (%unsupported backend :session-login)))

(defgeneric logout-os-session (backend id)
  (:documentation "Terminate login session ID and return plist (:STOPPED T :ID id :USER user).")
  (:method ((backend os-backend) id)
    (declare (ignore id))
    (%unsupported backend :session-logout)))

(defgeneric lock-os-session (backend id)
  (:documentation "Lock active login session ID and return its updated OS-SESSION.")
  (:method ((backend os-backend) id)
    (declare (ignore id))
    (%unsupported backend :session-lock)))

(defgeneric unlock-os-session (backend id password)
  (:documentation "Unlock locked login session ID by verifying owner's PASSWORD, returning OS-SESSION.")
  (:method ((backend os-backend) id password)
    (declare (ignore id password))
    (%unsupported backend :session-unlock)))

(defgeneric list-os-logs (backend &key limit subsystem)
  (:documentation "Return list of OS-LOG-RECORD objects.")
  (:method ((backend os-backend) &key limit subsystem)
    (declare (ignore limit subsystem))
    nil))

(defgeneric query-os-logs (backend &key limit source min-level subsystem
                                     since until contains data-key data-value after-seq)
  (:documentation "Query structured OS-LOG-RECORD objects with composable filters.")
  (:method ((backend os-backend) &key (limit 50) source min-level subsystem
                                   since until contains data-key data-value after-seq)
    (declare (ignore source min-level since until contains data-key data-value after-seq))
    (list-os-logs backend :limit limit :subsystem subsystem)))

(defgeneric submit-os-log (backend level subsystem message &key source data)
  (:documentation "Append a structured log record to BACKEND and return the stored OS-LOG-RECORD.")
  (:method ((backend os-backend) level subsystem message &key source data)
    (declare (ignore level subsystem message source data))
    (%unsupported backend :append-log)))

(defgeneric list-os-faults (backend)
  (:documentation "Return pending OS-FAULT objects, if supported.")
  (:method ((backend os-backend)) nil))

(defgeneric inspect-os-object (backend kind name)
  (:documentation "Return a live domain object or structured plist snapshot.")
  (:method ((backend os-backend) kind name)
    (declare (ignore kind name))
    nil))

(defgeneric start-os-service (backend name)
  (:documentation "Start NAME and its dependencies and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :start-service)))

(defgeneric stop-os-service (backend name)
  (:documentation "Stop NAME and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :stop-service)))

(defgeneric restart-os-service (backend name)
  (:documentation "Restart NAME and return an OS-SERVICE snapshot.")
  (:method ((backend os-backend) name)
    (declare (ignore name))
    (%unsupported backend :restart-service)))

(defgeneric reload-os-manifests (backend &key path dir)
  (:documentation "Reload declarative service manifests (and optional drop-in DIR) on BACKEND.
Returns a plist (:RELOADED boolean :ADDED keywords :UPDATED keywords :TOTAL non-neg-integer).")
  (:method ((backend os-backend) &key path dir)
    (declare (ignore path dir))
    (%unsupported backend :reload-manifests)))

(defgeneric invoke-os-restart (backend fault-id restart)
  (:documentation "Resolve FAULT-ID with a named restart and return the resolution plist.")
  (:method ((backend os-backend) fault-id restart)
    (declare (ignore fault-id restart))
    (%unsupported backend :invoke-restart)))

(defgeneric request-os-power (backend action)
  (:documentation "Request an explicit power ACTION and return its acknowledgement plist.")
  (:method ((backend os-backend) action)
    (declare (ignore action))
    (%unsupported backend :system-power)))

(defgeneric list-os-generations (backend &key slot)
  (:documentation "Return OS-GENERATION objects for SLOT, or for every slot when SLOT is NIL.")
  (:method ((backend os-backend) &key slot)
    (declare (ignore slot))
    nil))

(defgeneric activate-os-generation (backend slot id &key trial grace-seconds max-trial-failures)
  (:documentation "Make generation ID the active one for SLOT and return its OS-GENERATION.
With TRIAL (the default) it stays on probation: unless it is confirmed healthy,
MAX-TRIAL-FAILURES faults roll SLOT back to its known-good generation.
GRACE-SECONDS is how long it must run before it counts as healthy.")
  (:method ((backend os-backend) slot id &key trial grace-seconds max-trial-failures)
    (declare (ignore slot id trial grace-seconds max-trial-failures))
    (%unsupported backend :activate-generation)))

(defgeneric rollback-os-generation (backend slot &key id)
  (:documentation "Return SLOT to its known-good generation, or to ID when given.
The result is a plist (:SLOT keyword :FROM id-or-NIL :TO id :ROLLED-BACK T).")
  (:method ((backend os-backend) slot &key id)
    (declare (ignore slot id))
    (%unsupported backend :rollback-generation)))

(defgeneric confirm-os-generation-healthy (backend slot)
  (:documentation "Promote SLOT's active generation to known-good and return its OS-GENERATION.")
  (:method ((backend os-backend) slot)
    (declare (ignore slot))
    (%unsupported backend :confirm-generation-healthy)))

(defgeneric install-os-generation-bundle (backend slot bundle-path &key id activate-p trial-p proof)
  (:documentation "Safely verify and atomically install a self-contained .tar.zst generation
bundle at BUNDLE-PATH into SLOT, returning the resulting OS-GENERATION.
PROOF identifies an optional detached registry receipt to verify at installation.
When ACTIVATE-P is true, activates the new generation (in TRIAL-P probation by default).")
  (:method ((backend os-backend) slot bundle-path &key id activate-p (trial-p t) proof)
    (declare (ignore slot bundle-path id activate-p trial-p proof))
    (%unsupported backend :gen-install)))

(defclass os-event-stream () ()
  (:documentation "A single-reader subscription. Close it with CLOSE-OS-EVENT-STREAM."))

(defgeneric open-os-event-stream (backend &key topics)
  (:documentation "Subscribe to TOPICS, defaulting to (:SERVICE :LOG :UEVENT).
:GENERATION is also a topic, but only for a caller that asks for it.")
  (:method ((backend os-backend) &key topics)
    (declare (ignore topics))
    (%unsupported backend :subscribe-events)))

(defgeneric read-os-event (stream &key timeout-seconds)
  (:documentation "Return one event plist or NIL on timeout. Zero (default) polls.
Partial messages survive timeouts. Disconnection signals OS-CONNECTION-ERROR."))

(defgeneric close-os-event-stream (stream)
  (:documentation "Release a subscription. Repeated closes are harmless."))

;;; ---------------------------------------------------------------------------
;;; First-class CLOS OS Objects (designed to map 1:1 to lisp-de Presentations)
;;; ---------------------------------------------------------------------------

(defclass os-service ()
  ((name         :initarg :name         :reader os-service-name)
   (state        :initarg :state        :reader os-service-state        :initform :unknown)
   (pid          :initarg :pid          :reader os-service-pid          :initform nil)
   (dependencies :initarg :dependencies :reader os-service-dependencies :initform nil)
   (description  :initarg :description  :reader os-service-description  :initform "")
   (command      :initarg :command      :reader os-service-command      :initform nil)
   (autostart    :initarg :autostart    :reader os-service-autostart    :initform nil)
   (cgroup       :initarg :cgroup       :reader os-service-cgroup       :initform nil)
   (cgroup-stats :initarg :cgroup-stats :reader os-service-cgroup-stats :initform nil)
   (restart-policy :initarg :restart-policy :reader os-service-restart-policy :initform nil)
   (restart-count  :initarg :restart-count  :reader os-service-restart-count  :initform 0)
   (max-restarts   :initarg :max-restarts   :reader os-service-max-restarts   :initform nil)
   (exit-status    :initarg :exit-status    :reader os-service-exit-status    :initform nil)
   (last-fault     :initarg :last-fault     :reader os-service-last-fault     :initform nil
                   :documentation "Historical fault plist, independent of pending restarts.")
   (generation-slot   :initarg :generation-slot   :reader os-service-generation-slot
                      :initform nil
                      :documentation "Slot whose active generation supplies the command, if any.")
   (active-generation :initarg :active-generation :reader os-service-active-generation
                      :initform nil
                      :documentation "Id of the generation the service currently runs, if any.")))

(defclass os-mount ()
  ((source  :initarg :source  :reader os-mount-source)
   (target  :initarg :target  :reader os-mount-target)
   (fstype  :initarg :fstype  :reader os-mount-fstype)
   (options :initarg :options :reader os-mount-options :initform "")))

(defclass os-network-link ()
  ((name           :initarg :name           :reader os-network-link-name)
   (operstate      :initarg :operstate      :reader os-network-link-operstate      :initform :unknown)
   (mac            :initarg :mac            :reader os-network-link-mac            :initform nil)
   (mtu            :initarg :mtu            :reader os-network-link-mtu            :initform nil)
   (ipv4-addresses :initarg :ipv4-addresses :reader os-network-link-ipv4-addresses :initform nil)
   (ipv6-addresses :initarg :ipv6-addresses :reader os-network-link-ipv6-addresses :initform nil)
   (flags          :initarg :flags          :reader os-network-link-flags          :initform nil)))

(defclass os-network-route ()
  ((destination :initarg :destination :reader os-network-route-destination)
   (gateway     :initarg :gateway     :reader os-network-route-gateway  :initform nil)
   (device      :initarg :device      :reader os-network-route-device   :initform nil)
   (protocol    :initarg :protocol    :reader os-network-route-protocol :initform nil)
   (metric      :initarg :metric      :reader os-network-route-metric   :initform nil)
   (scope       :initarg :scope       :reader os-network-route-scope    :initform nil)))

(defclass os-dns-config ()
  ((nameservers    :initarg :nameservers    :reader os-dns-nameservers    :initform nil)
   (search-domains :initarg :search-domains :reader os-dns-search-domains :initform nil)
   (source         :initarg :source         :reader os-dns-source         :initform nil)))

(defclass os-host-provider-info ()
  ((name         :initarg :name         :reader os-host-provider-name)
   (domain       :initarg :domain       :reader os-host-provider-domain)
   (capabilities :initarg :capabilities :reader os-host-provider-capabilities :initform nil)
   (healthy-p    :initarg :healthy-p    :reader os-host-provider-healthy-p    :initform t)
   (details      :initarg :details      :reader os-host-provider-details      :initform nil)))

(defclass os-snapshot ()
  ((id           :initarg :id           :reader os-snapshot-id)
   (subvol       :initarg :subvol       :reader os-snapshot-subvol)
   (status       :initarg :status       :reader os-snapshot-status       :initform :available)
   (active-p     :initarg :active-p     :reader os-snapshot-active-p     :initform nil)
   (known-good-p :initarg :known-good-p :reader os-snapshot-known-good-p :initform nil)
   (trial-p      :initarg :trial-p      :reader os-snapshot-trial-p      :initform nil)
   (unhealthy-p  :initarg :unhealthy-p  :reader os-snapshot-unhealthy-p  :initform nil)
   (pinned-p     :initarg :pinned-p     :reader os-snapshot-pinned-p     :initform nil)
   (description  :initarg :description  :reader os-snapshot-description  :initform "")
   (created-at   :initarg :created-at   :reader os-snapshot-created-at   :initform nil)
   (metadata     :initarg :metadata     :reader os-snapshot-metadata     :initform nil))
  (:documentation "A bootable Gear-2 OS filesystem generation snapshot (e.g. btrfs @root / @snapshots/os-NNN)."))

(defclass os-power-status ()
  ((ac-online-p  :initarg :ac-online-p  :reader os-power-ac-online-p  :initform :unknown)
   (batteries    :initarg :batteries    :reader os-power-batteries    :initform nil)
   (sleep-states :initarg :sleep-states :reader os-power-sleep-states :initform nil)
   (sleep-mode   :initarg :sleep-mode   :reader os-power-sleep-mode   :initform nil)
   (sleep-capabilities :initarg :sleep-capabilities :reader os-power-sleep-capabilities :initform nil)
   (last-wake :initarg :last-wake :reader os-power-last-wake :initform nil)
   (backlights   :initarg :backlights   :reader os-power-backlights   :initform nil)
   (cpu-governor :initarg :cpu-governor :reader os-power-cpu-governor :initform nil)
   (profile      :initarg :profile      :reader os-power-profile      :initform :unknown))
  (:documentation "Live host power, battery, backlight, sleep, and CPU profile state."))

(defclass os-audio-node ()
  ((id        :initarg :id        :reader os-audio-node-id)
   (name      :initarg :name      :reader os-audio-node-name)
   (kind      :initarg :kind      :reader os-audio-node-kind      :initform :sink)
   (volume    :initarg :volume    :reader os-audio-node-volume    :initform nil)
   (muted-p   :initarg :muted-p   :reader os-audio-node-muted-p   :initform nil)
   (default-p :initarg :default-p :reader os-audio-node-default-p :initform nil)
   (state     :initarg :state     :reader os-audio-node-state     :initform :unknown)
   (metadata  :initarg :metadata  :reader os-audio-node-metadata  :initform nil))
  (:documentation "One audio output sink or input source node."))

(defclass os-audio-status ()
  ((backend-kind   :initarg :backend-kind   :reader os-audio-backend-kind   :initform :none)
   (sinks          :initarg :sinks          :reader os-audio-sinks          :initform nil)
   (sources        :initarg :sources        :reader os-audio-sources        :initform nil)
   (cards          :initarg :cards          :reader os-audio-cards          :initform nil)
   (default-sink   :initarg :default-sink   :reader os-audio-default-sink   :initform nil)
   (default-source :initarg :default-source :reader os-audio-default-source :initform nil))
  (:documentation "Snapshot of audio routing (PipeWire/WirePlumber or ALSA card inventory)."))

(defclass os-session ()
  ((id                  :initarg :id                  :reader os-session-id)
   (user                :initarg :user                :reader os-session-user)
   (uid                 :initarg :uid                 :reader os-session-uid)
   (gid                 :initarg :gid                 :reader os-session-gid)
   (seat                :initarg :seat                :reader os-session-seat                :initform "seat0")
   (vt                  :initarg :vt                  :reader os-session-vt                  :initform nil)
   (state               :initarg :state               :reader os-session-state               :initform :opening)
   (runtime-dir         :initarg :runtime-dir         :reader os-session-runtime-dir         :initform "")
   (user-supervisor-pid :initarg :user-supervisor-pid :reader os-session-user-supervisor-pid :initform nil)
   (compositor-pid      :initarg :compositor-pid      :reader os-session-compositor-pid      :initform nil)
   (started-at          :initarg :started-at          :reader os-session-started-at          :initform 0)
   (metadata            :initarg :metadata            :reader os-session-metadata            :initform nil))
  (:documentation "A first-class LILAC OS login session managed by lilac-hostd."))

(defclass os-log-record ()
  ((seq       :initarg :seq       :reader os-log-seq       :initform nil)
   (source    :initarg :source    :reader os-log-source    :initform nil)
   (timestamp :initarg :timestamp :reader os-log-timestamp)
   (level     :initarg :level     :reader os-log-level)
   (subsystem :initarg :subsystem :reader os-log-subsystem)
   (message   :initarg :message   :reader os-log-message)
   (data      :initarg :data      :reader os-log-data :initform nil)))

(defclass os-fault ()
  ((id        :initarg :id        :reader os-fault-id)
   (service   :initarg :service   :reader os-fault-service)
   (reason    :initarg :reason    :reader os-fault-reason)
   (message   :initarg :message   :reader os-fault-message)
   (exit-code :initarg :exit-code :reader os-fault-exit-code :initform nil)
   (timestamp :initarg :timestamp :reader os-fault-timestamp)
   (restarts  :initarg :restarts  :reader os-fault-restarts :initform nil))
  (:documentation "A pending service fault with an opaque ID and available restart names."))

(defclass os-generation ()
  ((slot         :initarg :slot         :reader os-generation-slot)
   (id           :initarg :id           :reader os-generation-id)
   (command      :initarg :command      :reader os-generation-command)
   (description  :initarg :description  :reader os-generation-description  :initform "")
   (status       :initarg :status       :reader os-generation-status       :initform :available)
   (active-p     :initarg :active-p     :reader os-generation-active-p     :initform nil)
   (known-good-p :initarg :known-good-p :reader os-generation-known-good-p :initform nil)
   (trial-p      :initarg :trial-p      :reader os-generation-trial-p      :initform nil)
   (unhealthy-p  :initarg :unhealthy-p  :reader os-generation-unhealthy-p  :initform nil)
   (created-at   :initarg :created-at   :reader os-generation-created-at   :initform nil)
   (metadata     :initarg :metadata     :reader os-generation-metadata     :initform nil))
  (:documentation "One version of what a slot runs. SLOT is a keyword and ID a string, both
safe as path components. STATUS is :TRIAL, :UNHEALTHY, :KNOWN-GOOD or :AVAILABLE,
in that order of precedence; ACTIVE-P is separate, since any of them may be active."))

;;; ---------------------------------------------------------------------------
;;; Pure-data predicates, shared by the wire decoder and the on-disk reader
;;; ---------------------------------------------------------------------------

(defun %proper-list-p (value)
  (handler-case (integerp (list-length value))
    (type-error () nil)))

(defun %plist-p (value)
  (loop with seen = (make-hash-table :test #'eq)
        for tail = value then (cddr tail)
        until (null tail)
        always (and (consp tail) (consp (cdr tail)) (keywordp (car tail))
                    (not (gethash (car tail) seen))
                    (setf (gethash (car tail) seen) t))))

(defun %string-list-p (value)
  (and (%proper-list-p value) (every #'stringp value)))
