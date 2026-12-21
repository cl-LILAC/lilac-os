;;;; Loaded by test-power-audio.lisp. Only fixture attributes, mocked sync,
;;;; private sockets and this process's credentials are used here.
(in-package #:cl-lblm-power-audio-tests)

(defun sleep-fixture (dir &key (states "freeze mem disk") (mem "[s2idle] deep")
                               (disk "[platform] shutdown suspend reboot test_resume")
                               (resume "8:2"))
  (loop for (file text) in '(("run/lilac-resume" "/dev/sda2 8:2")
                             ("sys/class/block/sda2/dev" "8:2")
                             ("sys/class/block/sda2/partition" "2")
                             ("resume_offset" "0")
                             ("proc/swaps" "/dev/sda2 partition 8000000 300 -1")
                             ("proc/meminfo" "MemTotal: 4096000 kB"))
        do (write-fixture (format nil "~A/~A" dir file) text))
  (loop for file in '("state" "mem_sleep" "disk" "resume" "AC/type" "AC/online")
        for text in (list states mem disk resume "Mains" "1")
        do (write-fixture (format nil "~A/~A" dir file) text)))

(defun sleep-provider (dir &rest options)
  (apply #'make-linux-power-provider
         :system-root dir :sys-power-dir dir :power-supply-dir dir :backlight-dir dir
         :cpufreq-dir dir :platform-profile-path (format nil "~A/profile" dir)
         :cache-ttl-seconds 60 options))

(defun test-sleep-transitions (dir)
  (sleep-fixture dir)
  (let* ((history nil) (failure nil)
         (provider
           (sleep-provider dir
            :sleep-sync (lambda () (push :sync history)
                          (when (eq failure :sync) (error "mock sync failed")))
            :sleep-writer (lambda (path value)
                            (let ((name (file-namestring path)))
                              (push (list name value) history)
                              (when (and failure (equal name failure)) (error "mock write failed")))))))
    (flet ((run (state)
             (setf history nil)
             (provider-suspend provider :state state
                :notify (lambda (e)
                          (push (getf e :event) history)
                          (when (eq failure (getf e :event)) (error "mock lock failed"))))))
      (let* ((status (provider-power-status provider))
             (caps (os-power-sleep-capabilities status)))
        (check "probe exposes raw modes, active options, device and usable targets"
               (and (eq (getf caps :backend) :sysfs)
                    (equal (getf caps :mem-modes) '(:s2idle :deep))
                    (eq (getf caps :disk-mode) :platform)
                    (equal (getf caps :disk-modes) '(:platform :shutdown :suspend :reboot :test_resume))
                    (equal (getf caps :resume-device) "8:2")
                    (equal (getf caps :targets) '(:freeze :mem :s2idle :deep :disk :hybrid-sleep))
                    (null (os-power-last-wake status))))
        (let ((result (run :deep)))
          (check "deep selects mem_sleep before mem and restores it before resume"
                 (equal (reverse history)
                        '(:prepare-sleep :sync ("mem_sleep" :deep) ("state" :mem)
                          ("mem_sleep" :s2idle) :resume)))
          (check "wake timestamp survives cache refresh"
                 (and (integerp (getf result :wake-time))
                      (eql (getf result :wake-time)
                           (os-power-last-wake (provider-power-status provider)))))))
      (sleep-fixture dir :mem "s2idle [deep]")
      (run :s2idle)
      (check "s2idle uses a fresh probe and restores deep"
             (equal (reverse history)
                    '(:prepare-sleep :sync ("mem_sleep" :s2idle) ("state" :mem)
                      ("mem_sleep" :deep) :resume)))
      (run :hybrid-sleep)
      (check "hybrid selects suspend in disk, writes disk and restores platform"
             (equal (reverse history)
                    '(:prepare-sleep :sync ("disk" :suspend) ("state" :disk)
                      ("disk" :platform) :resume)))
      (sleep-fixture dir :disk "shutdown [suspend]")
      (run :disk)
      (check "hibernate never inherits a hybrid or diagnostic selector"
             (equal (reverse history)
                    '(:prepare-sleep :sync ("disk" :shutdown) ("state" :disk)
                      ("disk" :suspend) :resume)))
      (setf failure "state")
      (check "kernel failure restores selector, announces failure and never reports resume"
             (and (signals error (run :deep))
                  (equal (reverse history)
                         '(:prepare-sleep :sync ("mem_sleep" :deep) ("state" :mem)
                           ("mem_sleep" :s2idle) :sleep-failed))))
      (setf failure "mem_sleep")
      (check "selector failure never reaches the state write"
             (and (signals error (run :deep))
                  (equal (reverse history) '(:prepare-sleep :sync ("mem_sleep" :deep) :sleep-failed))))
      (setf failure :prepare-sleep)
      (check "failed prepare vetoes sync and every write"
             (and (signals error (run :freeze)) (equal history '(:sleep-failed :prepare-sleep))))
      (setf failure :sync)
      (check "failed sync aborts before changing a selector"
             (and (signals error (run :deep)) (equal history '(:sleep-failed :sync :prepare-sleep))))
      (setf failure nil)
      (sleep-fixture dir :mem "[s2idle]" :disk "[shutdown]")
      (check "unsupported modes fail before preparation, no implicit downgrade"
             (and (signals error (run :deep)) (null history)
                  (signals error (run :hybrid-sleep)) (null history)
                  (signals error (run :reboot)) (null history)))
      (sleep-fixture dir :resume "0:0")
      (check "unconfigured restore device gates both disk operations"
             (and (signals error (run :disk)) (signals error (run :hybrid-sleep)) (null history)))
      (sleep-fixture dir :resume "invalid")
      (check "malformed restore device cannot enable disk"
             (and (signals error (run :disk)) (null history)))
      (dolist (bad '(("run/lilac-resume" "" :unverified)
                     ("sys/class/block/sda2/dev" "8:3" :unverified)
                     ("resume_offset" "22" :invalid-offset)
                     ("resume_offset" "invalid" :invalid-offset)
                     ("proc/swaps" "/dev/zram0 partition 8000000 0 100" :inactive)
                     ("proc/swaps" "/dev/sda2 file 8000000 0 1" :inactive)
                     ("proc/swaps" "/dev/sda2 partition 5000000 1000000 1" :insufficient-space)))
        (sleep-fixture dir)
        (write-fixture (format nil "~A/~A" dir (first bad)) (second bad))
        (check (format nil "~A blocks disk and hybrid before sync" bad)
               (and (eq (third bad) (getf (cl-lblm::%sleep-capabilities provider) :resume-storage))
                    (signals error (run :disk)) (signals error (run :hybrid-sleep)) (null history))))
      (sleep-fixture dir)
      (check "swap lost during preparation prevents the state write"
             (signals error
               (provider-suspend provider :state :disk
                 :notify (lambda (event)
                           (when (eq :prepare-sleep (getf event :event))
                             (write-fixture (format nil "~A/proc/swaps" dir) ""))))))
      (check "failed second probe wrote no selectors" (equal '(:sync) history))
      (sleep-fixture dir :disk "[test_resume] reboot")
      (check "diagnostic-only disk is not usable for hibernation"
             (and (signals error (run :disk)) (null history)))
      (sleep-fixture dir :states "freeze" :mem "s2idle [deep]")
      (check "mode file alone cannot enable mem or disk"
             (and (signals error (run :s2idle)) (signals error (run :disk)) (null history)))
      (run :freeze)
      (check "freeze only touches state"
             (equal (reverse history) '(:prepare-sleep :sync ("state" :freeze) :resume))))))

(defun test-sleep-policy (dir)
  (let ((pending (cl-lblm::%hostd-line-buffer)))
    (loop for byte across (sb-ext:string-to-octets (format nil "one~%two~%"))
          do (vector-push-extend byte pending))
    (flet ((frame ()
             (sb-ext:octets-to-string
              (cl-lblm::%hostd-read-line nil :power-watch nil 0 4 pending))))
      (check "watch buffers coalesced replies and bounds each frame independently"
             (and (equal (frame) "one") (equal (frame) "two") (zerop (length pending))))))
  (let ((policy '(:lid-ac :ignore :lid-battery :deep :idle-ac 0 :idle-battery 40
                  :idle-action-battery :disk :button-ac :mem :button-battery :freeze)))
    (check "lid, power button and unknown source decisions"
           (and (eq :ignore (power-policy-action policy :lid-close t))
                (eq :deep (power-policy-action policy :lid-close nil))
                (eq :mem (power-policy-action policy :power-button t))
                (eq :freeze (power-policy-action policy :power-button nil))
                (eq :ignore (power-policy-action policy :power-button :unknown))))
    (check "idle disabled at zero, triggers at threshold"
           (and (eq :ignore (power-policy-action policy :idle t :idle-seconds 4000))
                (eq :ignore (power-policy-action policy :idle nil :idle-seconds 39))
                (eq :disk (power-policy-action policy :idle nil :idle-seconds 40)))))
  (check "malformed CLI arguments never produce a power operation"
         (loop for tail in '(("suspend" "--state" "reboot") ("suspend" "--force" "--force")
                             ("hibernate" "--state" "mem") ("freeze" "--state")
                             ("inhibit" "build" "--seconds" "0") ("inhibit" "  ")
                             ("event" "idle") ("event" "lid-close" "1") ("event" "idle" "-3")
                             ("policy" "set" "idle-ac" "-1") ("policy" "set" "button-ac" "halt")
                             ("policy" "set" "idle-ac" "1" "idle-ac" "2"))
               always (eq :error (getf (parse-ctl-args (cons "power" tail)) :command))))
  (check "wheel needs authentication, seat can inhibit, override defaults to root only"
         (loop for policy in (cons cl-lblm::*default-hostd-policy*
                                   (loop for profile in '("minimal" "desktop" "hardware")
                                         collect (load-hostd-policy
                                                  :path (format nil "image/~A/mkosi.extra/etc/lilac/policy.sexp"
                                                                profile))))
               for wheel = '(:uid 17 :groups ("wheel"))
               for seat = '(:uid 18 :groups ("seat"))
               always (and (eq :allow (evaluate-policy policy seat :power-inhibit))
                           (eq :deny (evaluate-policy policy seat :power-event))
                           (eq :deny (evaluate-policy policy seat :power-suspend))
                           (eq :auth-required (evaluate-policy policy wheel :power-suspend))
                           (eq :auth-required (evaluate-policy policy wheel :power-event))
                           (eq :auth-required (evaluate-policy policy wheel :power-set-policy))
                           (eq :deny (evaluate-policy policy wheel :power-suspend-force))
                           (eq :allow (evaluate-policy policy '(:uid 0) :power-suspend-force)))))
  (sleep-fixture dir)
  (let* ((prov (sleep-provider dir :sleep-sync (constantly nil)))
         (srv (make-hostd-server :providers (list prov) :policy-path nil
                                 :logd-socket-path (format nil "~A/missing.sock" dir)))
         (item (cl-lblm::%acquire-inhibitor srv 17 "build" 100)))
    (let* ((uid 42424)
           (passwd (format nil "~A/passwd" dir)) (groups (format nil "~A/group" dir))
           (peer (make-instance 'cl-lblm::%hostd-client :peer-uid uid :peer-pid 123 :peer-gid uid))
           (tickets (make-auth-ticket-store)))
      (write-fixture passwd "mock:x:42424:42424::/:/bin/false")
      (write-fixture groups "wheel:x:10:mock")
      (let ((server (make-hostd-server :policy-path nil :providers (list prov)
                                       :passwd-path passwd :group-path groups
                                       :ticket-store tickets :owner-is-admin-p nil
                                       :logd-socket-path (format nil "~A/missing.sock" dir))))
        (flet ((request (op)
                 (cl-lblm::%dispatch-hostd-request server (list :id 1 :op op :args nil) peer)))
          (check "hostd challenges a wheel peer and refuses override even with a ticket"
                 (and (eq :auth-required (getf (getf (request :power-suspend) :error) :type))
                      (progn (grant-auth-ticket tickets uid :ttl 300 :user "mock") t)
                      (eq :permission-denied (getf (getf (request :power-suspend-force) :error) :type))
                      (getf (request :power-suspend) :ok))))))
    (sleep-fixture dir)
    (check "owner check cannot be bypassed by knowing the inhibitor ID"
           (and (signals error (cl-lblm::%release-inhibitor srv 18 (getf item :id)))
                (equal (getf item :id) (getf (first (cl-lblm::%sleep-inhibitors srv)) :id))))
    (check "expired inhibitors are collected on a monotonic clock"
           (null (cl-lblm::%active-inhibitors srv (+ 101 (monotonic-seconds)))))
    (dolist (state '(:pending :running))
      (setf (cl-lblm::%epoch-requests srv) (list (cl-lblm::make-epoch-request :state state)))
      (check "Epoch blocks even forced sleep without touching state"
             (and (getf (first (cl-lblm::%sleep-inhibitors srv)) :hard)
                  (signals cl-lblm::session-provider-error (cl-lblm::%hostd-sleep srv prov :mem t))
                  (equal "freeze mem disk" (read-fixture-trimmed (format nil "~A/state" dir))))))
    (check "direct cl-init client refuses suspend before connecting"
           (eq :unsupported-operation
               (os-error-type
                (signals os-backend-error
                  (request-os-power (make-cl-init-backend :socket-path (format nil "~A/absent" dir))
                                    :suspend)))))))

(defclass sleep-sessions (session-provider)
  ((active :initform nil :accessor sleep-active))
  (:default-initargs :name :sleep-test))

(defmethod provider-list-sessions ((sp sleep-sessions)) (sleep-active sp))
(defmethod provider-get-session ((sp sleep-sessions) id)
  (find id (sleep-active sp) :test #'equal :key #'os-session-id))

(defun test-sleep-roundtrip (dir)
  (sleep-fixture dir)
  (let* ((socket (format nil "~A/hostd.sock" dir))
         (file (format nil "~A/policy.sexp" dir))
         (history nil)
         (sp (make-instance 'sleep-sessions))
         (prov (sleep-provider dir :sleep-sync (lambda () (push :sync history))))
         (srv (make-hostd-server :socket-path socket :providers (list prov sp)
                                 :power-policy-path file :policy-path nil
                                 :logd-socket-path (format nil "~A/no-log.sock" dir)))
         (client (make-hostd-backend :socket-path socket :timeout-seconds 5))
         (sys (make-lilac-system-backend :init-backend nil :host-backend client))
         (worker nil) (watch nil) (stop nil) (allow-lock nil)
         (event-received (sb-thread:make-semaphore)))
    (labels ((cli (&rest args)
               (let ((output (make-string-output-stream)))
                 (multiple-value-bind (result code)
                     (execute-ctl-command sys (parse-ctl-args (cons "power" args)) :stream output)
                   (unless (zerop code) (error "Unexpected CLI failure ~S" result))
                   (values result (get-output-stream-string output)))))
             (remote-error (op args kind)
               (let ((err (signals os-remote-error (cl-lblm::%hostd-rpc client op args))))
                 (and err (eq kind (os-error-type err)))))
             (attribute (file) (read-fixture-trimmed (format nil "~A/~A" dir file)))
             (listener ()
               (watch-os-power (make-hostd-backend :socket-path socket)
                 (lambda (event)
                   (push (getf event :event) history)
                   (unless (eq (getf event :event) :prepare-sleep)
                     (sb-thread:signal-semaphore event-received))
                   allow-lock)
                 :session "sess-1" :stop-p (lambda () stop))))
      (unwind-protect
           (progn
             (start-hostd-server srv)
             (setf worker (sb-thread:make-thread (lambda () (run-hostd srv :tick-seconds 0.005))))
             (multiple-value-bind (status line) (cli "status" "--sexp")
               (check "CLI and wire expose hydrated capabilities"
                      (and (search "HYBRID-SLEEP" (string-upcase line))
                           (equal (getf (getf status :sleep-capabilities) :disk-mode) :platform))))
             (check "malformed and spoofed mutations are denied before sysfs"
                    (and (remote-error :power-suspend '(:state :mem :force t) :invalid-args)
                         (remote-error :power-suspend '(:state :disk :state :mem) :invalid-args)
                         (remote-error :power-inhibit '(:reason "bad" :uid 0) :invalid-args)
                         (remote-error :power-inhibit '(:reason "bad" :seconds 86401) :invalid-args)
                         (remote-error :power-event '(:event :lid-close :ac nil) :invalid-args)
                         (remote-error :power-set-policy '(:lid-ac :halt) :invalid-args)
                         (remote-error :power-watch '(:session "sess-1") :permission-denied)
                         (null history)))
             (cli "policy" "set" "lid-battery" "freeze" "idle-ac" "90" "idle-action-ac" "deep")
             (check "power policy updates persist and round-trip"
                    (and (eq :freeze (getf (cli "policy") :lid-battery))
                         (= 90 (getf (cl-lblm::%power-policy
                                      (make-hostd-server :power-policy-path file :providers nil
                                                         :policy-path nil)) :idle-ac))
                         (getf (cli "event" "lid-close") :ignored)
                         (getf (cli "event" "idle" "89") :ignored)))
             ;; Passive listeners have no authority to acknowledge a lock.
             (let ((done (sb-thread:make-semaphore)) (events nil) (end nil))
               (let ((passive
                       (sb-thread:make-thread
                        (lambda ()
                          (watch-os-power (make-hostd-backend :socket-path socket)
                            (lambda (event)
                              (push event events)
                              (when (eq (getf event :event) :resume)
                                (sb-thread:signal-semaphore done)))
                            :stop-p (lambda () end))))))
                 (unwind-protect
                      (progn
                        (loop repeat 200 until (some #'cl-lblm::%power-watch (cl-lblm::%hostd-clients srv))
                              do (sleep 0.01))
                        (cli "freeze")
                        (check "passive watch receives preparation and wake without lock tokens"
                               (and (sb-thread:wait-on-semaphore done :timeout 2)
                                    (equal (mapcar (lambda (e) (getf e :event)) events)
                                           '(:resume :prepare-sleep))
                                    (every (lambda (e) (and (null (getf e :lock-token))
                                                           (eq (getf e :state) :freeze))) events))))
                   (setf end t)
                   (sb-thread:join-thread passive :timeout 3 :default nil)))
               (setf history nil)
               (sleep-fixture dir))
             (let* ((item (cli "inhibit" "media" "--seconds" "600" "--sexp"))
                    (id (getf item :id)))
               (check "CLI inhibitor blocks direct and policy transitions before sync"
                      (and (equal id (getf (first (cli "inhibitors")) :id))
                           (remote-error :power-suspend '(:state :disk) :inhibited)
                           (remote-error :power-event '(:event :idle :idle-seconds 90) :inhibited)
                           (equal "freeze mem disk" (attribute "state")) (null history)))
               (check "authorized force overrides advisory inhibition, preserves lease"
                      (and (eq :deep (getf (cli "suspend" "--force" "--state" "deep") :state))
                           (equal "mem" (attribute "state")) (equal "s2idle" (attribute "mem_sleep"))
                           (= 1 (length (list-os-sleep-inhibitors sys)))))
               (check "release is single use"
                      (and (getf (cli "release" id) :released)
                           (remote-error :power-release (list :id id) :permission-denied)
                           (null (cli "inhibitors")))))
             (sleep-fixture dir)
             (write-fixture (format nil "~A/AC/online" dir) "0")
             (let ((display (format nil "~A/sys/class/drm/card1-DP-2/enabled" dir)))
               (write-fixture display "enabled")
               (check "external display vetoes lid sleep"
                      (getf (handle-os-power-event client :lid-close) :ignored))
               (write-fixture display "disabled")
               (write-fixture (format nil "~A/sys/class/drm/card1-eDP-1/enabled" dir) "enabled"))
             (let ((id (getf (cli "inhibit" "lid test") :id)))
               (cli "policy" "set" "button-battery" "mem")
               (check "lid and button edges respect the same inhibitor"
                      (and (remote-error :power-event '(:event :lid-close) :inhibited)
                           (remote-error :power-event '(:event :power-button) :inhibited)))
               (cli "release" id))
             (check "lid-close re-probes AC and sleeps through the common path"
                    (and (eq :freeze (getf (cli "event" "lid-close") :state))
                         (equal "freeze" (attribute "state"))))
             (dolist (verb '("hibernate" "hybrid-sleep"))
               (sleep-fixture dir)
               (let ((res (cli verb "--sexp")))
                 (check "disk command, selector restoration and wake timestamp round-trip"
                        (and (equal "disk" (attribute "state"))
                             (eql (getf res :wake-time) (getf (cli "status") :last-wake))
                             (or (equal verb "hibernate") (equal "platform" (attribute "disk")))))))
             (sleep-fixture dir)
             (setf history nil
                   (sleep-active sp)
                   (list (make-instance 'os-session :id "sess-1" :uid (sb-posix:geteuid)
                                        :state :locked :compositor-pid (sb-posix:getpid))))
             (check "session ID alone does not authorize an unrelated PID to acknowledge"
                    (let ((fake (make-instance 'cl-lblm::%hostd-client :peer-uid (sb-posix:geteuid)
                                               :peer-pid (1+ (sb-posix:getpid)))))
                      (signals cl-lblm::session-provider-error (cl-lblm::%watch-power srv fake "sess-1"))))
             (check "a session record alone cannot attest to a screen lock"
                    (and (remote-error :power-suspend-force nil :lock-failed) (null history)))
             (setf watch (sb-thread:make-thread #'listener))
             (loop repeat 200 until (find "sess-1" (cl-lblm::%hostd-clients srv)
                                          :key #'cl-lblm::%power-watch :test #'equal)
                   do (sleep 0.01))
             (check "negative compositor acknowledgement aborts before sync and broadcasts failure"
                    (and (remote-error :power-suspend nil :lock-failed)
                         (sb-thread:wait-on-semaphore event-received :timeout 2)
                         (equal (reverse history) '(:prepare-sleep :sleep-failed))))
             (setf history nil allow-lock t)
             (check "composite power request uses hostd, waits for lock and sends resume"
                    (and (getf (request-os-power sys :suspend) :accepted)
                         (sb-thread:wait-on-semaphore event-received :timeout 2)
                         (equal (reverse history) '(:prepare-sleep :sync :resume))
                         (equal "mem" (attribute "state")))))
        (setf stop t)
        (when watch (sb-thread:join-thread watch :timeout 3 :default nil))
        (setf (hostd-server-running-p srv) nil)
        (when worker (sb-thread:join-thread worker :timeout 3 :default nil))
        (stop-hostd-server srv)))))
