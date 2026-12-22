(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; lilac-ctl — Operator CLI built strictly on top of os-protocol
;;; ---------------------------------------------------------------------------

(defun %ctl-default-hostd-socket-path ()
  ;; Match the socket selected by Generix itself for private test sessions.
  (or (and (plusp (sb-posix:geteuid)) (uiop:getenvp "LILAC_HOSTD_SOCKET"))
      (and (boundp '*default-hostd-socket-path*) (symbol-value '*default-hostd-socket-path*))
      "/run/lilac/hostd.sock"))

;;; ---------------------------------------------------------------------------
;;; Pure parsing helpers
;;; ---------------------------------------------------------------------------

(defun %ctl-to-keyword (str)
  "Convert STR to an uppercase keyword, stripping an optional leading ':'."
  (when (stringp str)
    (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) str))
           (clean (if (and (> (length trimmed) 0) (char= (char trimmed 0) #\:))
                      (subseq trimmed 1)
                      trimmed)))
      (when (> (length clean) 0)
        (intern (string-upcase clean) :keyword)))))

(defun %ctl-parse-int (str &key (min 0))
  (when (and (stringp str) (> (length str) 0))
    (handler-case
        (let ((val (parse-integer str :junk-allowed nil)))
          (when (>= val min) val))
      (error () nil))))

(defun %ctl-parse-positive-real (str)
  "Safely parse a positive decimal number (e.g. \"15\" or \"2.5\") without READ."
  (when (and (stringp str) (> (length str) 0))
    (let ((dot (position #\. str)))
      (cond
        ((null dot)
         (let ((n (%ctl-parse-int str :min 1)))
           (when n n)))
        ((position #\. str :start (1+ dot))
         nil)
        (t
         (let* ((whole-s (subseq str 0 dot))
                (frac-s (subseq str (1+ dot)))
                (whole (if (= (length whole-s) 0) 0 (%ctl-parse-int whole-s :min 0)))
                (frac  (if (= (length frac-s) 0) 0 (%ctl-parse-int frac-s :min 0))))
           (when (and whole frac
                      (or (> (length whole-s) 0) (> (length frac-s) 0)))
             (let ((val (+ (float whole 1.0d0)
                           (/ (float frac 1.0d0)
                              (expt 10.0d0 (length frac-s))))))
               (when (> val 0.0d0) val)))))))))

(defun %ctl-join-strings (parts &optional (sep " "))
  (with-output-to-string (out)
    (loop for (part . more) on parts
          do (write-string part out)
             (when more (write-string sep out)))))

(defun %ctl-parse-error (base message &rest args)
  (append base (list :command :error :error (apply #'format nil message args))))

(defun %ctl-extract-trailing-sexp (args base)
  "Allow --sexp to appear after simple subcommands too."
  (let ((sexp (getf base :sexp))
        (rest nil))
    (dolist (a args)
      (if (string= a "--sexp")
          (setf sexp t)
          (push a rest)))
    (values (nreverse rest)
            (if (eq sexp (getf base :sexp))
                base
                (let ((copy (copy-list base)))
                  (setf (getf copy :sexp) sexp)
                  copy)))))

(defun %ctl-parse-service (rest base)
  (multiple-value-bind (args base) (%ctl-extract-trailing-sexp rest base)
    (unless (= (length args) 2)
      (return-from %ctl-parse-service
        (%ctl-parse-error base "Usage: service <start|stop|restart|inspect> <name>")))
    (let ((action (%ctl-to-keyword (first args)))
          (name (%ctl-to-keyword (second args))))
      (unless (member action '(:start :stop :restart :inspect) :test #'eq)
        (return-from %ctl-parse-service
          (%ctl-parse-error base "Unknown service action ~S (expected start, stop, restart, or inspect)"
                            (first args))))
      (unless name
        (return-from %ctl-parse-service
          (%ctl-parse-error base "Service name must not be empty")))
      (append base (list :command :service :subcommand action :name name)))))

(defun %ctl-parse-fault (rest base)
  (multiple-value-bind (args base) (%ctl-extract-trailing-sexp rest base)
    (unless (and (= (length args) 3)
                 (string-equal (first args) "resolve"))
      (return-from %ctl-parse-fault
        (%ctl-parse-error base "Usage: fault resolve <id> <restart>")))
    (let ((fault-id (%ctl-parse-int (second args) :min 1))
          (restart (%ctl-to-keyword (third args))))
      (unless fault-id
        (return-from %ctl-parse-fault
          (%ctl-parse-error base "Invalid fault id ~S (expected positive integer)" (second args))))
      (unless restart
        (return-from %ctl-parse-fault
          (%ctl-parse-error base "Restart name must not be empty")))
      (append base (list :command :fault
                         :subcommand :resolve
                         :fault-id fault-id
                         :restart restart)))))

(defun %ctl-parse-logs (rest base)
  (let ((limit 50)
        (source nil)
        (level nil)
        (subsystem nil)
        (contains nil)
        (sexp (getf base :sexp))
        (tail rest))
    (loop while tail do
      (let ((flag (pop tail)))
        (cond
          ((string= flag "--sexp")
           (setf sexp t))
          ((string= flag "--limit")
           (unless tail
             (return-from %ctl-parse-logs (%ctl-parse-error base "Missing value for --limit")))
           (let* ((raw (pop tail))
                  (val (%ctl-parse-int raw :min 0)))
             (unless val
               (return-from %ctl-parse-logs
                 (%ctl-parse-error base "Invalid --limit ~S (expected non-negative integer)" raw)))
             (setf limit val)))
          ((string= flag "--source")
           (unless tail
             (return-from %ctl-parse-logs (%ctl-parse-error base "Missing value for --source")))
           (let* ((raw (pop tail))
                  (kw (%ctl-to-keyword raw)))
             (unless kw
               (return-from %ctl-parse-logs (%ctl-parse-error base "Invalid --source ~S" raw)))
             (setf source kw)))
          ((string= flag "--level")
           (unless tail
             (return-from %ctl-parse-logs (%ctl-parse-error base "Missing value for --level")))
           (let* ((raw (pop tail))
                  (kw (%ctl-to-keyword raw)))
             (unless kw
               (return-from %ctl-parse-logs (%ctl-parse-error base "Invalid --level ~S" raw)))
             (setf level kw)))
          ((string= flag "--subsystem")
           (unless tail
             (return-from %ctl-parse-logs (%ctl-parse-error base "Missing value for --subsystem")))
           (let* ((raw (pop tail))
                  (kw (%ctl-to-keyword raw)))
             (unless kw
               (return-from %ctl-parse-logs (%ctl-parse-error base "Invalid --subsystem ~S" raw)))
             (setf subsystem kw)))
          ((string= flag "--contains")
           (unless tail
             (return-from %ctl-parse-logs (%ctl-parse-error base "Missing value for --contains")))
           (setf contains (pop tail)))
          (t
           (return-from %ctl-parse-logs
             (%ctl-parse-error base "Unknown logs option or argument: ~A" flag))))))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :logs
                         :limit limit
                         :source source
                         :level level
                         :subsystem subsystem
                         :contains contains)))))

(defun %ctl-parse-log-submit (rest base)
  (when (< (length rest) 3)
    (return-from %ctl-parse-log-submit
      (%ctl-parse-error base "Usage: log-submit <level> <subsystem> <message...>")))
  (let ((level (%ctl-to-keyword (first rest)))
        (subsystem (%ctl-to-keyword (second rest)))
        (message (%ctl-join-strings (cddr rest) " ")))
    (unless level
      (return-from %ctl-parse-log-submit
        (%ctl-parse-error base "Invalid log level ~S" (first rest))))
    (unless subsystem
      (return-from %ctl-parse-log-submit
        (%ctl-parse-error base "Invalid log subsystem ~S" (second rest))))
    (append base (list :command :log-submit
                       :level level
                       :subsystem subsystem
                       :message message))))

(defun %ctl-parse-gen (rest base)
  (unless rest
    (return-from %ctl-parse-gen
      (%ctl-parse-error base "Usage: gen <list|activate|rollback|confirm> ...")))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:list
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when (> (length args) 1)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen list [slot]")))
         (let ((slot (when args (%ctl-to-keyword (first args)))))
           (when (and args (null slot))
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first args))))
           (append base (list :command :gen :subcommand :list :slot slot)))))
      (:activate
       (let ((trial t)
             (grace nil)
             (max-failures nil)
             (sexp (getf base :sexp))
             (pos nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp")
                (setf sexp t))
               ((string= tok "--no-trial")
                (setf trial nil))
               ((string= tok "--grace")
                (unless cur
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value for --grace")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-positive-real raw)))
                  (unless val
                    (return-from %ctl-parse-gen
                      (%ctl-parse-error base "Invalid --grace ~S (expected positive number)" raw)))
                  (setf grace val)))
               ((string= tok "--max-failures")
                (unless cur
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value for --max-failures")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-int raw :min 1)))
                  (unless val
                    (return-from %ctl-parse-gen
                      (%ctl-parse-error base "Invalid --max-failures ~S (expected positive integer)" raw)))
                  (setf max-failures val)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-gen
                  (%ctl-parse-error base "Unknown gen activate option: ~A" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 2)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen activate <slot> <id> [--no-trial] [--grace SECS] [--max-failures N]")))
         (let ((slot (%ctl-to-keyword (first pos)))
               (id (second pos))
               (opts (copy-list base)))
           (unless slot
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first pos))))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :activate
                              :slot slot
                              :id id
                              :trial trial
                              :grace-seconds grace
                              :max-trial-failures max-failures)))))
      (:rollback
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (<= 1 (length args) 2)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen rollback <slot> [id]")))
         (let ((slot (%ctl-to-keyword (first args)))
               (id (second args)))
           (unless slot
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first args))))
           (append base (list :command :gen :subcommand :rollback :slot slot :id id)))))
      (:confirm
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen confirm <slot>")))
         (let ((slot (%ctl-to-keyword (first args))))
           (unless slot
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first args))))
           (append base (list :command :gen :subcommand :confirm :slot slot)))))
      (:install
       (let ((pos nil)
             (id nil)
             (activate-p nil)
             (trial-p t)
             (sexp (getf base :sexp)))
         (loop while tail do
           (let ((tok (pop tail)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--activate") (setf activate-p t))
               ((string= tok "--trial") (setf trial-p t))
               ((string= tok "--no-trial") (setf trial-p nil))
               ((string= tok "--id")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --id")))
                (setf id (pop tail)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-gen
                  (%ctl-parse-error base "Unknown gen install option ~S" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 2)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen install <slot> <bundle.tar.zst> [--id ID] [--activate] [--no-trial]")))
         (let ((slot (%ctl-to-keyword (first pos)))
               (bpath (second pos))
               (opts (copy-list base)))
           (unless slot
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first pos))))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :install
                              :slot slot
                              :bundle-path bpath
                              :id id
                              :activate-p activate-p
                              :trial-p trial-p)))))
      (:remote-list
       (let ((pos nil)
             (registry nil)
             (channel nil)
             (arch nil)
             (reg-cfg nil)
             (require-sig t)
             (sexp (getf base :sexp)))
         (loop while tail do
           (let ((tok (pop tail)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--unsigned") (setf require-sig nil))
               ((string= tok "--registry")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --registry")))
                (setf registry (pop tail)))
               ((string= tok "--channel")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --channel")))
                (setf channel (pop tail)))
               ((string= tok "--arch")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --arch")))
                (let ((raw (pop tail)))
                  (handler-case
                      (setf arch (%build-normalize-registry-arch raw))
                    (registry-error (e)
                      (return-from %ctl-parse-gen
                        (%ctl-parse-error base "~A" (registry-error-message e)))))))
               ((string= tok "--registries-config")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --registries-config")))
                (setf reg-cfg (pop tail)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-gen
                  (%ctl-parse-error base "Unknown gen remote-list option ~S" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (when (> (length pos) 1)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen remote-list [slot] [--registry NAME|URL] [--channel CH] [--arch ARCH] [--registries-config PATH] [--unsigned]")))
         (let ((slot (when pos (%ctl-to-keyword (first pos))))
               (opts (copy-list base)))
           (when (and pos (null slot))
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first pos))))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :remote-list
                              :slot slot
                              :registry registry
                              :channel channel
                              :arch arch
                              :registries-config reg-cfg
                              :require-signature require-sig)))))
      (:pull
       (let ((pos nil)
             (id nil)
             (registry nil)
             (channel nil)
             (arch nil)
             (reg-cfg nil)
             (activate-p nil)
             (trial-p t)
             (plan-only nil)
             (allow-abi nil)
             (require-sig t)
             (sexp (getf base :sexp)))
         (loop while tail do
           (let ((tok (pop tail)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--activate") (setf activate-p t))
               ((string= tok "--trial") (setf trial-p t))
               ((string= tok "--no-trial") (setf trial-p nil))
               ((string= tok "--plan") (setf plan-only t))
               ((string= tok "--allow-abi-mismatch") (setf allow-abi t))
               ((string= tok "--unsigned") (setf require-sig nil))
               ((string= tok "--id")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --id")))
                (setf id (pop tail)))
               ((string= tok "--registry")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --registry")))
                (setf registry (pop tail)))
               ((string= tok "--channel")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --channel")))
                (setf channel (pop tail)))
               ((string= tok "--arch")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --arch")))
                (let ((raw (pop tail)))
                  (handler-case
                      (setf arch (%build-normalize-registry-arch raw))
                    (registry-error (e)
                      (return-from %ctl-parse-gen
                        (%ctl-parse-error base "~A" (registry-error-message e)))))))
               ((string= tok "--registries-config")
                (unless tail
                  (return-from %ctl-parse-gen
                    (%ctl-parse-error base "Missing value after --registries-config")))
                (setf reg-cfg (pop tail)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-gen
                  (%ctl-parse-error base "Unknown gen pull option ~S" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 1)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen pull <slot> [--id ID] [--registry NAME|URL] [--channel CH] [--arch ARCH] [--activate] [--no-trial] [--plan] [--allow-abi-mismatch] [--unsigned]")))
         (let ((slot (%ctl-to-keyword (first pos)))
               (opts (copy-list base)))
           (unless slot
             (return-from %ctl-parse-gen
               (%ctl-parse-error base "Invalid generation slot ~S" (first pos))))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :pull
                              :slot slot
                              :id id
                              :registry registry
                              :channel channel
                              :arch arch
                              :registries-config reg-cfg
                              :activate-p activate-p
                              :trial-p trial-p
                              :plan-only plan-only
                              :allow-abi-mismatch allow-abi
                              :require-signature require-sig)))))
      (:promote
       (let ((pos nil)
             (id nil)
             (registry nil)
             (reg-cfg nil)
             (set-latest t)
             (sexp (getf base :sexp)))
         (loop while tail do
           (let ((tok (pop tail)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--no-latest") (setf set-latest nil))
               ((string= tok "--id")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --id")))
                (setf id (pop tail)))
               ((string= tok "--registry")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --registry")))
                (setf registry (pop tail)))
               ((string= tok "--registries-config")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --registries-config")))
                (setf reg-cfg (pop tail)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-gen (%ctl-parse-error base "Unknown gen promote option ~S" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 2)
           (return-from %ctl-parse-gen
             (%ctl-parse-error base "Usage: gen promote <from-channel> <to-channel> [--id ID] [--registry NAME] [--no-latest]")))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :promote
                              :from-channel (first pos)
                              :to-channel (second pos)
                              :id id
                              :registry registry
                              :registries-config reg-cfg
                              :set-latest set-latest)))))
      (:gc
       (let ((registry nil)
             (reg-cfg nil)
             (keep nil)
             (grace 300)
             (dry-run t)
             (sexp (getf base :sexp)))
         (loop while tail do
           (let ((tok (pop tail)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--apply") (setf dry-run nil))
               ((string= tok "--dry-run") (setf dry-run t))
               ((string= tok "--registry")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --registry")))
                (setf registry (pop tail)))
               ((string= tok "--registries-config")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --registries-config")))
                (setf reg-cfg (pop tail)))
               ((string= tok "--keep")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --keep")))
                (let* ((raw (pop tail))
                       (val (%ctl-parse-int raw :min 1)))
                  (unless val
                    (return-from %ctl-parse-gen (%ctl-parse-error base "Invalid --keep ~S" raw)))
                  (setf keep val)))
               ((string= tok "--grace")
                (unless tail
                  (return-from %ctl-parse-gen (%ctl-parse-error base "Missing value after --grace")))
                (let* ((raw (pop tail))
                       (val (%ctl-parse-int raw :min 0)))
                  (unless val
                    (return-from %ctl-parse-gen (%ctl-parse-error base "Invalid --grace ~S" raw)))
                  (setf grace val)))
               (t
                (return-from %ctl-parse-gen (%ctl-parse-error base "Unknown gen gc option ~S" tok))))))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :gen
                              :subcommand :gc
                              :registry registry
                              :registries-config reg-cfg
                              :keep keep
                              :grace grace
                              :dry-run dry-run)))))
      (otherwise
       (%ctl-parse-error base "Unknown gen subcommand ~S (expected list, activate, rollback, confirm, install, remote-list, pull, promote, or gc)"
                         (first rest))))))

(defun %ctl-parse-net (rest base)
  (multiple-value-bind (args base) (%ctl-extract-trailing-sexp rest base)
    (if (null args)
        (append base (list :command :net :subcommand :status))
        (let ((sub (%ctl-to-keyword (first args)))
              (tail (rest args)))
          (case sub
            ((:status :links :routes :dns)
             (when tail
               (return-from %ctl-parse-net
                 (%ctl-parse-error base "Unexpected arguments for net ~(~A~): ~{~A~^ ~}" sub tail)))
             (append base (list :command :net :subcommand sub)))
            ((:up :down :dhcp)
             (unless (= (length tail) 1)
               (return-from %ctl-parse-net
                 (%ctl-parse-error base "Usage: net ~(~A~) <iface>" sub)))
             (append base (list :command :net :subcommand sub :iface (first tail))))
            (:set-dns
             (let ((nameservers nil)
                   (search-domains nil)
                   (cur tail))
               (loop while cur do
                 (let ((tok (pop cur)))
                   (cond
                     ((string= tok "--search")
                      (unless cur
                        (return-from %ctl-parse-net
                          (%ctl-parse-error base "Missing value for --search")))
                      (push (pop cur) search-domains))
                     ((and (> (length tok) 0) (char= (char tok 0) #\-))
                      (return-from %ctl-parse-net
                        (%ctl-parse-error base "Unknown net set-dns option: ~A" tok)))
                     (t (push tok nameservers)))))
               (setf nameservers (nreverse nameservers)
                     search-domains (nreverse search-domains))
               (unless nameservers
                 (return-from %ctl-parse-net
                   (%ctl-parse-error base "Usage: net set-dns <ip>... [--search DOMAIN]")))
               (append base (list :command :net
                                  :subcommand :set-dns
                                  :nameservers nameservers
                                  :search-domains search-domains))))
            (otherwise
             (%ctl-parse-error base "Unknown net subcommand ~S" (first args))))))))

(defun %ctl-parse-os (rest base)
  (unless rest
    (return-from %ctl-parse-os
      (%ctl-parse-error base "Usage: os <list|create|activate|confirm|rollback|delete|prune> ...")))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:list
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Unexpected arguments for os list: ~{~A~^ ~}" args)))
         (append base (list :command :os :subcommand :list))))
      (:create
       (let ((description nil)
             (source-subvol nil)
             (pinned nil)
             (sexp (getf base :sexp))
             (pos nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp")
                (setf sexp t))
               ((string= tok "--pinned")
                (setf pinned t))
               ((string= tok "--description")
                (unless cur
                  (return-from %ctl-parse-os
                    (%ctl-parse-error base "Missing value for --description")))
                (setf description (pop cur)))
               ((string= tok "--source")
                (unless cur
                  (return-from %ctl-parse-os
                    (%ctl-parse-error base "Missing value for --source")))
                (setf source-subvol (pop cur)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-os
                  (%ctl-parse-error base "Unknown os create option: ~A" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 1)
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Usage: os create <id> [--description TEXT] [--pinned] [--source SUBVOL]")))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :os
                              :subcommand :create
                              :id (first pos)
                              :description description
                              :source-subvol source-subvol
                              :pinned pinned)))))
      (:activate
       (let ((trial t)
             (max-boots 2)
             (sexp (getf base :sexp))
             (pos nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp")
                (setf sexp t))
               ((string= tok "--no-trial")
                (setf trial nil))
               ((string= tok "--max-boots")
                (unless cur
                  (return-from %ctl-parse-os
                    (%ctl-parse-error base "Missing value for --max-boots")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-int raw :min 1)))
                  (unless val
                    (return-from %ctl-parse-os
                      (%ctl-parse-error base "Invalid --max-boots ~S (expected positive integer)" raw)))
                  (setf max-boots val)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-os
                  (%ctl-parse-error base "Unknown os activate option: ~A" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 1)
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Usage: os activate <id> [--no-trial] [--max-boots N]")))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :os
                              :subcommand :activate
                              :id (first pos)
                              :trial trial
                              :max-trial-boots max-boots)))))
      (:confirm
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Unexpected arguments for os confirm: ~{~A~^ ~}" args)))
         (append base (list :command :os :subcommand :confirm))))
      (:rollback
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when (> (length args) 1)
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Usage: os rollback [id]")))
         (append base (list :command :os :subcommand :rollback :id (first args)))))
      (:delete
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-os
             (%ctl-parse-error base "Usage: os delete <id>")))
         (append base (list :command :os :subcommand :delete :id (first args)))))
      (:prune
       (let ((keep 5)
             (sexp (getf base :sexp))
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp")
                (setf sexp t))
               ((string= tok "--keep")
                (unless cur
                  (return-from %ctl-parse-os
                    (%ctl-parse-error base "Missing value for --keep")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-int raw :min 0)))
                  (unless val
                    (return-from %ctl-parse-os
                      (%ctl-parse-error base "Invalid --keep ~S (expected non-negative integer)" raw)))
                  (setf keep val)))
               (t
                (return-from %ctl-parse-os
                  (%ctl-parse-error base "Unknown os prune option or argument: ~A" tok))))))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :os :subcommand :prune :keep keep)))))
      (otherwise
       (%ctl-parse-error base "Unknown os subcommand ~S (expected list, create, activate, confirm, rollback, delete, or prune)"
                         (first rest))))))

(defun %ctl-parse-power (rest base)
  (when (null rest)
    (return-from %ctl-parse-power
      (append base (list :command :power :subcommand :status))))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      ((:poweroff :reboot :halt :stop)
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-power
             (%ctl-parse-error base "Unexpected arguments after power ~(~A~): ~{~A~^ ~}" sub args)))
         (append base (list :command :power :subcommand sub :action sub))))
      (:status
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-power
             (%ctl-parse-error base "Usage: power status")))
         (append base (list :command :power :subcommand :status))))
      (:backlight
       (let ((device nil)
             (sexp (getf base :sexp))
             (pos nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--device")
                (unless cur
                  (return-from %ctl-parse-power
                    (%ctl-parse-error base "Missing value for --device")))
                (setf device (pop cur)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-power
                  (%ctl-parse-error base "Unknown power backlight option: ~A" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 1)
           (return-from %ctl-parse-power
             (%ctl-parse-error base "Usage: power backlight <0..100> [--device DEV]")))
         (let ((pct (%ctl-parse-int (first pos) :min 0)))
           (unless (and pct (<= 0 pct 100))
             (return-from %ctl-parse-power
               (%ctl-parse-error base "Invalid backlight percent ~S (expected 0..100)" (first pos))))
           (let ((opts (copy-list base)))
             (setf (getf opts :sexp) sexp)
             (append opts (list :command :power :subcommand :backlight
                                :percent pct :device device))))))
      (:profile
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-power
             (%ctl-parse-error base "Usage: power profile <power-saver|balanced|performance>")))
         (let ((prof (%ctl-to-keyword (first args))))
           (unless (member prof '(:power-saver :balanced :performance) :test #'eq)
             (return-from %ctl-parse-power
               (%ctl-parse-error base "Unknown power profile ~S (expected power-saver, balanced, or performance)"
                                 (first args))))
           (append base (list :command :power :subcommand :profile :profile prof)))))
      ((:suspend :hibernate :hybrid-sleep :freeze :inhibitors :inhibit :release :policy :event)
       (multiple-value-bind (args opts) (%ctl-extract-trailing-sexp tail base)
         (flet ((parsed (&rest values)
                  (append opts (list :command :power :subcommand sub) values))
                (bad (usage)
                  (return-from %ctl-parse-power (%ctl-parse-error opts "Usage: power ~A" usage))))
           (ecase sub
             ((:suspend :hibernate :hybrid-sleep :freeze)
              (let ((state (case sub (:suspend nil) (:hibernate :disk) (t sub)))
                    (force nil))
                (loop while args for arg = (pop args) do
                  (cond
                    ((and (string= arg "--force") (not force)) (setf force t))
                    ((and (string= arg "--state") (null state)
                          (%valid-suspend-state-p (%ctl-to-keyword (first args))))
                     (setf state (%ctl-to-keyword (pop args))))
                    (t (bad "suspend [--state mem|s2idle|deep|freeze|disk|hybrid-sleep] [--force]"))))
                (parsed :state (or state :mem) :force force)))
             (:inhibitors
              (when args (bad "inhibitors"))
              (parsed))
             (:inhibit
              (let ((seconds (cond ((= 1 (length args)) 300)
                                   ((and (= 3 (length args)) (string= "--seconds" (second args)))
                                    (%ctl-parse-int (third args))))))
                (unless (%valid-inhibitor-p (first args) seconds)
                  (bad "inhibit REASON [--seconds 1..86400]"))
                (parsed :reason (first args) :seconds seconds)))
             (:release
              (unless (= 1 (length args)) (bad "release ID"))
              (parsed :id (first args)))
             (:policy
              (when (null args) (return-from %ctl-parse-power (parsed)))
              (unless (and (string-equal "set" (pop args)) args (evenp (length args)))
                (bad "policy [set KEY VALUE ...]"))
              (let ((changes (loop for (name raw) on args by #'cddr
                                   for key = (%ctl-to-keyword name)
                                   append (list key (if (member key '(:idle-ac :idle-battery))
                                                        (%ctl-parse-int raw)
                                                        (%ctl-to-keyword raw))))))
                (unless (%valid-power-changes-p changes)
                  (bad "policy set {lid|button|idle-action}-{ac|battery} STATE|ignore or idle-{ac|battery} SECONDS"))
                (parsed :changes changes)))
             (:event
              (let* ((event (%ctl-to-keyword (first args)))
                     (seconds (%ctl-parse-int (second args))))
                (unless (and (= (length args) (if (eq event :idle) 2 1))
                             (%valid-power-event-p event seconds))
                  (bad "event lid-close|power-button|idle SECONDS"))
                (parsed :event event :idle-seconds seconds)))))))
      (otherwise
       (%ctl-parse-error base "Unknown power action ~S" (first rest))))))

(defun %ctl-parse-audio-node-id (raw)
  (cond
    ((member raw '("@DEFAULT_AUDIO_SINK@" "@DEFAULT_AUDIO_SOURCE@" "@DEFAULT_SINK@" "@DEFAULT_SOURCE@")
             :test #'string=)
     raw)
    (t (%ctl-parse-int raw :min 1))))

(defun %ctl-parse-audio-volume (raw)
  (when (and (stringp raw) (> (length raw) 0))
    (let ((dot (position #\. raw)))
      (if dot
          (let ((val (if (string= raw "0.0") 0.0d0 (%ctl-parse-positive-real raw))))
            (when (and val (<= 0.0d0 val 1.5d0))
              val))
          (let ((iv (%ctl-parse-int raw :min 0)))
            (when (and iv (<= 0 iv 150))
              iv))))))

(defun %ctl-parse-audio (rest base)
  (when (null rest)
    (return-from %ctl-parse-audio
      (append base (list :command :audio :subcommand :status))))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:status
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-audio
             (%ctl-parse-error base "Usage: audio status")))
         (append base (list :command :audio :subcommand :status))))
      (:volume
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 2)
           (return-from %ctl-parse-audio
             (%ctl-parse-error base "Usage: audio volume <node-id|@DEFAULT_AUDIO_SINK@> <0..150|0.0..1.5>")))
         (let ((node-id (%ctl-parse-audio-node-id (first args)))
               (vol (%ctl-parse-audio-volume (second args))))
           (unless node-id
             (return-from %ctl-parse-audio
               (%ctl-parse-error base "Invalid audio node id ~S" (first args))))
           (unless vol
             (return-from %ctl-parse-audio
               (%ctl-parse-error base "Invalid audio volume ~S (expected 0..150 percent or 0.0..1.5)" (second args))))
           (append base (list :command :audio :subcommand :volume
                              :node-id node-id :volume vol)))))
      (:mute
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 2)
           (return-from %ctl-parse-audio
             (%ctl-parse-error base "Usage: audio mute <node-id|@DEFAULT_AUDIO_SINK@> <on|off|toggle>")))
         (let ((node-id (%ctl-parse-audio-node-id (first args)))
               (mode-str (string-downcase (second args))))
           (unless node-id
             (return-from %ctl-parse-audio
               (%ctl-parse-error base "Invalid audio node id ~S" (first args))))
           (multiple-value-bind (muted valid-p)
               (cond
                 ((member mode-str '("on" "1" "true" "yes") :test #'string=) (values t t))
                 ((member mode-str '("off" "0" "false" "no") :test #'string=) (values nil t))
                 ((string= mode-str "toggle") (values :toggle t))
                 (t (values nil nil)))
             (unless valid-p
               (return-from %ctl-parse-audio
                 (%ctl-parse-error base "Invalid mute mode ~S (expected on, off, or toggle)" (second args))))
             (append base (list :command :audio :subcommand :mute
                                :node-id node-id :muted muted))))))
      (:default
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-audio
             (%ctl-parse-error base "Usage: audio default <node-id>")))
         (let ((node-id (%ctl-parse-int (first args) :min 1)))
           (unless node-id
             (return-from %ctl-parse-audio
               (%ctl-parse-error base "Invalid audio node id ~S (expected positive integer)" (first args))))
           (append base (list :command :audio :subcommand :default :node-id node-id)))))
      (otherwise
       (%ctl-parse-error base "Unknown audio subcommand ~S (expected status, volume, mute, or default)"
                         (first rest))))))

(defun %ctl-parse-guest (rest base)
  (when (null rest)
    (return-from %ctl-parse-guest
      (append base (list :command :guest :subcommand :list))))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:list
       (let ((dir nil)
             (sexp (getf base :sexp))
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--dir")
                (unless cur
                  (return-from %ctl-parse-guest (%ctl-parse-error base "Missing value for --dir")))
                (setf dir (pop cur)))
               (t
                (return-from %ctl-parse-guest
                  (%ctl-parse-error base "Unknown guest list option: ~A" tok))))))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :guest :subcommand :list :dir dir)))))
      (:tiers
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-guest (%ctl-parse-error base "Usage: guest tiers")))
         (append base (list :command :guest :subcommand :tiers))))
      ((:plan :run)
       (let ((dir nil)
             (sexp (getf base :sexp))
             (name nil)
             (extra-args nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--")
                (setf extra-args cur)
                (return))
               ((and (null name) (string= tok "--sexp")) (setf sexp t))
               ((and (null name) (string= tok "--dir"))
                (unless cur
                  (return-from %ctl-parse-guest (%ctl-parse-error base "Missing value for --dir")))
                (setf dir (pop cur)))
               ((and (null name) (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-guest
                  (%ctl-parse-error base "Unknown guest ~(~A~) option: ~A" sub tok)))
               ((null name)
                (setf name tok))
               (t
                (setf extra-args (cons tok cur))
                (return)))))
         (unless name
           (return-from %ctl-parse-guest
             (%ctl-parse-error base "Usage: guest ~(~A~) [--dir DIR] <name> [-- <args...>]" sub)))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :guest :subcommand sub
                              :name name :dir dir :extra-args extra-args)))))
      (otherwise
       (%ctl-parse-error base "Unknown guest subcommand ~S (expected list, plan, run, or tiers)"
                         (first rest))))))

(defun %ctl-parse-auth (rest base)
  (when (null rest)
    (return-from %ctl-parse-auth
      (append base (list :command :auth :subcommand :status))))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:status
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-auth (%ctl-parse-error base "Usage: auth status")))
         (append base (list :command :auth :subcommand :status))))
      (:login
       (let ((password-stdin nil)
             (ttl nil)
             (sexp (getf base :sexp))
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--password-stdin") (setf password-stdin t))
               ((string= tok "--ttl")
                (unless cur
                  (return-from %ctl-parse-auth (%ctl-parse-error base "Missing value for --ttl")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-int raw :min 1)))
                  (unless (and val (<= val 3600))
                    (return-from %ctl-parse-auth
                      (%ctl-parse-error base "Invalid --ttl ~S (expected integer 1..3600)" raw)))
                  (setf ttl val)))
               (t
                (return-from %ctl-parse-auth
                  (%ctl-parse-error base "Unknown auth login option: ~A" tok))))))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :auth
                              :subcommand :login
                              :password-stdin password-stdin
                              :ttl ttl)))))
      (:revoke
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-auth (%ctl-parse-error base "Usage: auth revoke")))
         (append base (list :command :auth :subcommand :revoke))))
      (otherwise
       (%ctl-parse-error base "Unknown auth subcommand ~S (expected status, login, or revoke)"
                         (first rest))))))

(defun %ctl-parse-do (rest base)
  (let ((working-dir nil)
        (env nil)
        (sexp (getf base :sexp))
        (command nil)
        (cur rest))
    (loop while cur do
      (let ((tok (pop cur)))
        (cond
          ((string= tok "--")
           (setf command cur)
           (return))
          ((string= tok "--sexp")
           (setf sexp t))
          ((string= tok "--working-dir")
           (unless cur
             (return-from %ctl-parse-do (%ctl-parse-error base "Missing value for --working-dir")))
           (setf working-dir (pop cur)))
          ((string= tok "--env")
           (unless cur
             (return-from %ctl-parse-do (%ctl-parse-error base "Missing value for --env")))
           (push (pop cur) env))
          ((and (> (length tok) 0) (char= (char tok 0) #\-))
           (return-from %ctl-parse-do (%ctl-parse-error base "Unknown do option: ~A" tok)))
          (t
           (setf command (cons tok cur))
           (return)))))
    (unless command
      (return-from %ctl-parse-do
        (%ctl-parse-error base "Usage: do [--working-dir DIR] [--env KEY=VALUE] [--] <cmd> [args...]")))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :do
                         :exec-command command
                         :working-dir working-dir
                         :env (nreverse env))))))

(defun %ctl-parse-session-profile-id (raw)
  "Parse a session profile ID string (e.g. \"minimal\" or \":minimal\") into a keyword, or NIL if invalid."
  (when (stringp raw)
    (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) raw))
           (name (if (and (> (length trimmed) 0) (char= (char trimmed 0) #\:))
                     (subseq trimmed 1)
                     trimmed)))
      (when (and (<= 1 (length name) 64)
                 (every #'%session-ident-char-p name))
        (intern (string-upcase name) :keyword)))))

(defun %ctl-parse-session (rest base)
  (when (null rest)
    (return-from %ctl-parse-session
      (append base (list :command :session :subcommand :list))))
  (let ((sub (%ctl-to-keyword (first rest)))
        (tail (rest rest)))
    (case sub
      (:list
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session list")))
         (append base (list :command :session :subcommand :list))))
      (:profiles
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (when args
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session profiles")))
         (append base (list :command :session :subcommand :profiles))))
      (:status
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session status <id>")))
         (append base (list :command :session :subcommand :status :id (first args)))))
      (:login
       (let ((password-stdin nil)
             (seat nil)
             (vt nil)
             (profile nil)
             (sexp (getf base :sexp))
             (username nil)
             (command nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--")
                (setf command cur)
                (return))
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--password-stdin") (setf password-stdin t))
               ((string= tok "--session")
                (unless cur
                  (return-from %ctl-parse-session
                    (%ctl-parse-error base "Missing value for --session")))
                (let* ((raw (pop cur))
                       (parsed (%ctl-parse-session-profile-id raw)))
                  (unless parsed
                    (return-from %ctl-parse-session
                      (%ctl-parse-error base "Invalid --session ~S" raw)))
                  (setf profile parsed)))
               ((string= tok "--seat")
                (unless cur
                  (return-from %ctl-parse-session
                    (%ctl-parse-error base "Missing value for --seat")))
                (setf seat (pop cur)))
               ((string= tok "--vt")
                (unless cur
                  (return-from %ctl-parse-session
                    (%ctl-parse-error base "Missing value for --vt")))
                (let* ((raw (pop cur))
                       (val (%ctl-parse-int raw :min 1)))
                  (unless (and val (<= val 63))
                    (return-from %ctl-parse-session
                      (%ctl-parse-error base "Invalid --vt ~S (expected integer 1..63)" raw)))
                  (setf vt val)))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-session
                  (%ctl-parse-error base "Unknown session login option: ~A" tok)))
               ((null username)
                (setf username tok))
               (t
                (return-from %ctl-parse-session
                  (%ctl-parse-error base "Unexpected session login argument ~A (use -- before command)" tok))))))
         (unless username
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session login <user> [--session ID] [--password-stdin] [--seat S] [--vt N] [-- cmd...]")))
         (when (and profile command)
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Cannot combine --session with an explicit -- command")))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :session
                              :subcommand :login
                              :username username
                              :password-stdin password-stdin
                              :seat seat
                              :vt vt
                              :profile profile
                              :exec-command command)))))
      ((:logout :lock)
       (multiple-value-bind (args base) (%ctl-extract-trailing-sexp tail base)
         (unless (= (length args) 1)
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session ~(~A~) <id>" sub)))
         (append base (list :command :session :subcommand sub :id (first args)))))
      (:unlock
       (let ((password-stdin nil)
             (sexp (getf base :sexp))
             (pos nil)
             (cur tail))
         (loop while cur do
           (let ((tok (pop cur)))
             (cond
               ((string= tok "--sexp") (setf sexp t))
               ((string= tok "--password-stdin") (setf password-stdin t))
               ((and (> (length tok) 0) (char= (char tok 0) #\-))
                (return-from %ctl-parse-session
                  (%ctl-parse-error base "Unknown session unlock option: ~A" tok)))
               (t (push tok pos)))))
         (setf pos (nreverse pos))
         (unless (= (length pos) 1)
           (return-from %ctl-parse-session
             (%ctl-parse-error base "Usage: session unlock <id> [--password-stdin]")))
         (let ((opts (copy-list base)))
           (setf (getf opts :sexp) sexp)
           (append opts (list :command :session
                              :subcommand :unlock
                              :id (first pos)
                              :password-stdin password-stdin)))))
      (otherwise
       (%ctl-parse-error base "Unknown session subcommand ~S (expected list, profiles, status, login, logout, lock, or unlock)"
                         (first rest))))))

(defun %ctl-parse-greeter (rest base)
  (let ((seat "seat0")
        (vt 1)
        (profile nil)
        (once nil)
        (wait-p nil)
        (loop-p nil)
        (sexp (getf base :sexp))
        (command nil)
        (cur rest))
    (loop while cur do
      (let ((tok (pop cur)))
        (cond
          ((string= tok "--")
           (setf command cur)
           (return))
          ((string= tok "--sexp") (setf sexp t))
          ((string= tok "--once") (setf once t))
          ((string= tok "--wait") (setf wait-p t))
          ((string= tok "--loop") (setf loop-p t wait-p t))
          ((string= tok "--session")
           (unless cur
             (return-from %ctl-parse-greeter
               (%ctl-parse-error base "Missing value for --session")))
           (let* ((raw (pop cur))
                  (parsed (%ctl-parse-session-profile-id raw)))
             (unless parsed
               (return-from %ctl-parse-greeter
                 (%ctl-parse-error base "Invalid --session ~S" raw)))
             (setf profile parsed)))
          ((string= tok "--seat")
           (unless cur
             (return-from %ctl-parse-greeter
               (%ctl-parse-error base "Missing value for --seat")))
           (setf seat (pop cur)))
          ((string= tok "--vt")
           (unless cur
             (return-from %ctl-parse-greeter
               (%ctl-parse-error base "Missing value for --vt")))
           (let* ((raw (pop cur))
                  (val (%ctl-parse-int raw :min 1)))
             (unless (and val (<= val 63))
               (return-from %ctl-parse-greeter
                 (%ctl-parse-error base "Invalid --vt ~S (expected integer 1..63)" raw)))
             (setf vt val)))
          (t
           (return-from %ctl-parse-greeter
             (%ctl-parse-error base "Unknown greeter option or argument: ~A" tok))))))
    (when (and profile command)
      (return-from %ctl-parse-greeter
        (%ctl-parse-error base "Cannot combine --session with an explicit -- command")))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :greeter
                         :seat seat
                         :vt vt
                         :profile profile
                         :once once
                         :wait-p wait-p
                         :loop-p loop-p
                         :exec-command command)))))

(defun %ctl-parse-no-arg-command (cmd rest base)
  (multiple-value-bind (args base) (%ctl-extract-trailing-sexp rest base)
    (when args
      (return-from %ctl-parse-no-arg-command
        (%ctl-parse-error base "Unexpected arguments for ~(~A~): ~{~A~^ ~}" cmd args)))
    (append base (list :command cmd))))

(defun %ctl-parse-reload (rest base)
  (let ((path nil)
        (dir nil)
        (sexp (getf base :sexp))
        (cur rest))
    (loop while cur do
      (let ((tok (pop cur)))
        (cond
          ((string= tok "--sexp")
           (setf sexp t))
          ((string= tok "--path")
           (unless cur
             (return-from %ctl-parse-reload
               (%ctl-parse-error base "Missing value for --path")))
           (setf path (pop cur)))
          ((string= tok "--dir")
           (unless cur
             (return-from %ctl-parse-reload
               (%ctl-parse-error base "Missing value for --dir")))
           (setf dir (pop cur)))
          (t
           (return-from %ctl-parse-reload
             (%ctl-parse-error base "Unknown reload option or argument: ~A" tok))))))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :reload :path path :dir dir)))))

(defun %ctl-parse-import-unit (rest base)
  (let ((name nil)
        (instance nil)
        (autostart nil)
        (write nil)
        (out-path nil)
        (dropin-dir "/etc/lilac/services.d")
        (dropin-dir-supplied nil)
        (reload nil)
        (sexp (getf base :sexp))
        (pos nil)
        (cur rest))
    (loop while cur do
      (let ((tok (pop cur)))
        (cond
          ((string= tok "--sexp")
           (setf sexp t))
          ((string= tok "--name")
           (unless cur
             (return-from %ctl-parse-import-unit
               (%ctl-parse-error base "Missing value for --name")))
           (setf name (pop cur)))
          ((string= tok "--instance")
           (unless cur
             (return-from %ctl-parse-import-unit
               (%ctl-parse-error base "Missing value for --instance")))
           (setf instance (pop cur)))
          ((string= tok "--enable")
           (setf autostart t))
          ((string= tok "--write")
           (setf write t))
          ((string= tok "--out")
           (unless cur
             (return-from %ctl-parse-import-unit
               (%ctl-parse-error base "Missing value for --out")))
           (setf out-path (pop cur)))
          ((string= tok "--dropin-dir")
           (unless cur
             (return-from %ctl-parse-import-unit
               (%ctl-parse-error base "Missing value for --dropin-dir")))
           (setf dropin-dir (pop cur)
                 dropin-dir-supplied t))
          ((string= tok "--reload")
           (setf reload t))
          ((and (> (length tok) 0) (char= (char tok 0) #\-))
           (return-from %ctl-parse-import-unit
             (%ctl-parse-error base "Unknown import-unit option: ~A" tok)))
          (t
           (push tok pos)))))
    (setf pos (nreverse pos))
    (unless (= (length pos) 1)
      (return-from %ctl-parse-import-unit
        (%ctl-parse-error base
                          "Usage: import-unit <unit-path-or-name> [--name SLUG] [--instance STR] [--enable] [--write] [--out PATH] [--dropin-dir DIR] [--reload]")))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :import-unit
                         :unit (first pos)
                         :name name
                         :instance instance
                         :autostart autostart
                         :write write
                         :out-path out-path
                         :dropin-dir dropin-dir
                         :dropin-dir-supplied dropin-dir-supplied
                         :reload reload)))))

(defun %ctl-parse-swap (rest base argv)
  (multiple-value-bind (args opts) (%ctl-extract-trailing-sexp rest base)
    (let ((sub (and (= 1 (length args))
                    (find (first args) '(:status :enable :disable :activate) :test #'string-equal))))
      (if (and sub (not (getf opts :user-scope))
               (not (intersection argv '("--hostd-sock" "--logd-sock" "--init-sock") :test #'equal)))
          (append opts (list :command :swap :subcommand sub))
          (%ctl-parse-error opts "Usage: swap status|enable|disable|activate (local administrator only)")))))

(defun %ctl-parse-host (rest base)
  "Parse `lilac-ctl host <status|list|pull|stage> [options]`."
  (let* ((sub-str (or (first rest) "status"))
         (sub (%ctl-to-keyword sub-str))
         (tail (if rest (rest rest) nil))
         (registry nil) (id nil) (sha256 nil) (channel nil)
         (dry-run nil) (sexp (getf base :sexp)))
    (unless (member sub '(:status :list :pull :stage) :test #'eq)
      (return-from %ctl-parse-host
        (%ctl-parse-error base "Unknown host subcommand ~S (expected status, list, pull, or stage)" sub-str)))
    (flet ((need-val (flag)
             (unless tail
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "Missing argument after ~A" flag)))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((string= tok "--sexp") (setf sexp t))
            ((string= tok "--dry-run")
             (unless (eq sub :stage)
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "--dry-run is only valid for host stage")))
             (setf dry-run t))
            ((string= tok "--registry")
             (unless (member sub '(:list :pull :stage) :test #'eq)
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "--registry is not valid for host status")))
             (setf registry (need-val tok)))
            ((string= tok "--channel")
             (unless (member sub '(:list :pull :stage) :test #'eq)
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "--channel is not valid for host status")))
             (setf channel (need-val tok)))
            ((string= tok "--id")
             (unless (member sub '(:pull :stage) :test #'eq)
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "--id is only valid for host pull or host stage")))
             (setf id (need-val tok)))
            ((string= tok "--sha256")
             (unless (member sub '(:pull :stage) :test #'eq)
               (return-from %ctl-parse-host
                 (%ctl-parse-error base "--sha256 is only valid for host pull or host stage")))
             (setf sha256 (need-val tok)))
            ((and (plusp (length tok)) (char= (char tok 0) #\-))
             (return-from %ctl-parse-host
               (%ctl-parse-error base "Unknown host option: ~A" tok)))
            ((and (member sub '(:pull :stage) :test #'eq) (null id))
             (setf id tok))
            (t
             (return-from %ctl-parse-host
               (%ctl-parse-error base "Unexpected host argument: ~A" tok)))))))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :host
                         :subcommand sub
                         :registry registry
                         :id id
                         :sha256 sha256
                         :channel channel
                         :dry-run dry-run)))))

(defun %ctl-parse-status-display (rest base)
  "Parse `lilac-ctl status-display [--fb PATH] [--rotate 0|1|2|3|auto] [--interval SECS] [--idle-dim SECS] [--page 0|1|2] [--ansi] [--json] [--http-bind ADDR] [--http-port PORT] [--http-only] [--once] [--dump-ppm PATH]`."
  (let ((tail rest)
        (fb-path "/dev/fb0")
        (rotate :auto)
        (interval 2.0)
        (idle-dim 120.0)
        (page 0)
        (ansi nil)
        (json nil)
        (http-bind "127.0.0.1")
        (http-port nil)
        (http-only nil)
        (once nil)
        (dump-ppm nil)
        (sexp (getf base :sexp)))
    (flet ((need-val (flag)
             (unless tail
               (return-from %ctl-parse-status-display
                 (%ctl-parse-error base "Missing argument after ~A" flag)))
             (pop tail)))
      (loop while tail do
        (let ((tok (pop tail)))
          (cond
            ((string= tok "--sexp") (setf sexp t))
            ((string= tok "--ansi") (setf ansi t))
            ((string= tok "--json") (setf json t))
            ((string= tok "--http-only") (setf http-only t))
            ((string= tok "--once") (setf once t))
            ((string= tok "--fb") (setf fb-path (need-val tok)))
            ((string= tok "--dump-ppm") (setf dump-ppm (need-val tok)))
            ((string= tok "--http-bind")
             (let ((raw (need-val tok)))
               (unless (sd-parse-ipv4-vector raw)
                 (return-from %ctl-parse-status-display
                   (%ctl-parse-error base "Invalid --http-bind IPv4 address: ~S" raw)))
               (setf http-bind raw)))
            ((string= tok "--http-port")
             (let ((v (ignore-errors (parse-integer (need-val tok)))))
               (unless (and (integerp v) (<= 1 v 65535))
                 (return-from %ctl-parse-status-display
                   (%ctl-parse-error base "--http-port must be an integer between 1 and 65535")))
               (setf http-port v)))
            ((string= tok "--page")
             (let ((v (ignore-errors (parse-integer (need-val tok)))))
               (unless (and (integerp v) (<= 0 v 2))
                 (return-from %ctl-parse-status-display
                   (%ctl-parse-error base "--page must be 0, 1, or 2")))
               (setf page v)))
            ((string= tok "--rotate")
             (let ((raw (need-val tok)))
               (cond
                 ((string-equal raw "auto") (setf rotate :auto))
                 ((member raw '("0" "1" "2" "3") :test #'string=)
                  (setf rotate (parse-integer raw)))
                 (t (return-from %ctl-parse-status-display
                      (%ctl-parse-error base "Invalid --rotate ~S (expected 0, 1, 2, 3, or auto)" raw))))))
            ((string= tok "--interval")
             (let ((v (%ctl-parse-positive-real (need-val tok))))
               (unless v
                 (return-from %ctl-parse-status-display
                   (%ctl-parse-error base "--interval must be a positive number")))
               (setf interval v)))
            ((string= tok "--idle-dim")
             (let ((v (%ctl-parse-positive-real (need-val tok))))
               (unless v
                 (return-from %ctl-parse-status-display
                   (%ctl-parse-error base "--idle-dim must be a positive number")))
               (setf idle-dim v)))
            (t
             (return-from %ctl-parse-status-display
               (%ctl-parse-error base "Unknown status-display option: ~A" tok)))))))
    (let ((opts (copy-list base)))
      (setf (getf opts :sexp) sexp)
      (append opts (list :command :status-display
                         :fb-path fb-path
                         :rotate rotate
                         :interval interval
                         :idle-dim idle-dim
                         :page page
                         :ansi ansi
                         :json json
                         :http-bind http-bind
                         :http-port http-port
                         :http-only http-only
                         :once once
                         :dump-ppm dump-ppm)))))

(defun parse-ctl-args (argv)
  "Pure argument parser for lilac-ctl (ARGV excludes the program name).
Returns a plist describing global socket/format options and the parsed command."
  (let ((init-sock "/run/cl-init/control.sock")
        (init-sock-explicit nil)
        (user-scope nil)
        (logd-sock *default-logd-socket-path*)
        (hostd-sock (%ctl-default-hostd-socket-path))
        (sexp nil)
        (help nil)
        (tail argv))
    (flet ((base-plist ()
             (list :init-sock (if (and user-scope (not init-sock-explicit))
                                  (or (default-user-init-socket-path)
                                      "/run/user/1000/cl-init.sock")
                                  init-sock)
                   :user-scope user-scope
                   :logd-sock logd-sock
                   :hostd-sock hostd-sock
                   :sexp sexp
                   :help help)))
      ;; Parse global options appearing before the command
      (loop while tail do
        (let ((tok (first tail)))
          (cond
            ((or (string= tok "-h") (string= tok "--help"))
             (setf help t)
             (pop tail))
            ((string= tok "--sexp")
             (setf sexp t)
             (pop tail))
            ((string= tok "--user")
             (setf user-scope t)
             (pop tail))
            ((string= tok "--init-sock")
             (pop tail)
             (unless tail
               (return-from parse-ctl-args
                 (%ctl-parse-error (base-plist) "Missing path after --init-sock")))
             (setf init-sock (pop tail)
                   init-sock-explicit t))
            ((string= tok "--logd-sock")
             (pop tail)
             (unless tail
               (return-from parse-ctl-args
                 (%ctl-parse-error (base-plist) "Missing path after --logd-sock")))
             (setf logd-sock (pop tail)))
            ((string= tok "--hostd-sock")
             (pop tail)
             (unless tail
               (return-from parse-ctl-args
                 (%ctl-parse-error (base-plist) "Missing path after --hostd-sock")))
             (setf hostd-sock (pop tail)))
            ((and (> (length tok) 0) (char= (char tok 0) #\-))
             (return-from parse-ctl-args
               (%ctl-parse-error (base-plist) "Unknown global option: ~A" tok)))
            (t (return)))))
      (when (or help (null tail))
        (setf help t)
        (return-from parse-ctl-args
          (append (base-plist) (list :command :help))))
      (let* ((cmd-str (pop tail))
             (cmd (%ctl-to-keyword cmd-str))
             (base (base-plist)))
        (case cmd
          (:help
           (setf (getf base :help) t)
           (append base (list :command :help)))
          (:status      (%ctl-parse-no-arg-command :status tail base))
          (:services    (%ctl-parse-no-arg-command :services tail base))
          (:service     (%ctl-parse-service tail base))
          (:reload      (%ctl-parse-reload tail base))
          (:import-unit (%ctl-parse-import-unit tail base))
          (:faults      (%ctl-parse-no-arg-command :faults tail base))
          (:fault      (%ctl-parse-fault tail base))
          (:logs       (%ctl-parse-logs tail base))
          (:log-submit (%ctl-parse-log-submit tail base))
          (:world      (%ctl-parse-world tail base))
          (:pkg        (%ctl-parse-pkg tail base))
          (:gen        (%ctl-parse-gen tail base))
          (:host       (%ctl-parse-host tail base))
          (:status-display (%ctl-parse-status-display tail base))
          (:os         (%ctl-parse-os tail base))
          (:swap       (%ctl-parse-swap tail base argv))
          (:mounts     (%ctl-parse-no-arg-command :mounts tail base))
          (:net        (%ctl-parse-net tail base))
          (:providers  (%ctl-parse-no-arg-command :providers tail base))
          (:power      (%ctl-parse-power tail base))
          (:audio      (%ctl-parse-audio tail base))
          (:guest      (%ctl-parse-guest tail base))
          (:auth       (%ctl-parse-auth tail base))
          (:do         (%ctl-parse-do tail base))
          (:session    (%ctl-parse-session tail base))
          (:greeter    (%ctl-parse-greeter tail base))
          (otherwise
           (%ctl-parse-error base "Unknown command: ~A" cmd-str)))))))

;;; ---------------------------------------------------------------------------
;;; Domain object -> pure-data plist conversion
;;; ---------------------------------------------------------------------------

(defun %ctl-to-sexp (obj)
  "Recursively convert os-protocol CLOS domain objects to pure-data plists."
  (typecase obj
    (os-service
     (list :name (os-service-name obj)
           :state (os-service-state obj)
           :pid (os-service-pid obj)
           :dependencies (os-service-dependencies obj)
           :description (os-service-description obj)
           :command (os-service-command obj)
           :autostart (os-service-autostart obj)
           :cgroup (os-service-cgroup obj)
           :cgroup-stats (os-service-cgroup-stats obj)
           :restart-policy (os-service-restart-policy obj)
           :restart-count (os-service-restart-count obj)
           :max-restarts (os-service-max-restarts obj)
           :exit-status (os-service-exit-status obj)
           :last-fault (os-service-last-fault obj)
           :generation-slot (os-service-generation-slot obj)
           :active-generation (os-service-active-generation obj)))
    (os-fault
     (list :id (os-fault-id obj)
           :service (os-fault-service obj)
           :reason (os-fault-reason obj)
           :message (os-fault-message obj)
           :exit-code (os-fault-exit-code obj)
           :timestamp (os-fault-timestamp obj)
           :restarts (os-fault-restarts obj)))
    (os-generation
     (list :slot (os-generation-slot obj)
           :id (os-generation-id obj)
           :command (os-generation-command obj)
           :description (os-generation-description obj)
           :status (os-generation-status obj)
           :active-p (os-generation-active-p obj)
           :known-good-p (os-generation-known-good-p obj)
           :trial-p (os-generation-trial-p obj)
           :unhealthy-p (os-generation-unhealthy-p obj)
           :created-at (os-generation-created-at obj)
           :metadata (os-generation-metadata obj)))
    (os-log-record
     (list :seq (os-log-seq obj)
           :source (os-log-source obj)
           :timestamp (os-log-timestamp obj)
           :level (os-log-level obj)
           :subsystem (os-log-subsystem obj)
           :message (os-log-message obj)
           :data (os-log-data obj)))
    (os-mount
     (list :source (os-mount-source obj)
           :target (os-mount-target obj)
           :fstype (os-mount-fstype obj)
           :options (os-mount-options obj)))
    (os-network-link
     (list :name (os-network-link-name obj)
           :operstate (os-network-link-operstate obj)
           :mac (os-network-link-mac obj)
           :mtu (os-network-link-mtu obj)
           :ipv4-addresses (os-network-link-ipv4-addresses obj)
           :ipv6-addresses (os-network-link-ipv6-addresses obj)
           :flags (os-network-link-flags obj)))
    (os-network-route
     (list :destination (os-network-route-destination obj)
           :gateway (os-network-route-gateway obj)
           :device (os-network-route-device obj)
           :protocol (os-network-route-protocol obj)
           :metric (os-network-route-metric obj)
           :scope (os-network-route-scope obj)))
    (os-dns-config
     (list :nameservers (os-dns-nameservers obj)
           :search-domains (os-dns-search-domains obj)
           :source (os-dns-source obj)))
    (os-host-provider-info
     (list :name (os-host-provider-name obj)
           :domain (os-host-provider-domain obj)
           :capabilities (os-host-provider-capabilities obj)
           :healthy-p (os-host-provider-healthy-p obj)
           :details (os-host-provider-details obj)))
    (os-snapshot
     (list :id (os-snapshot-id obj)
           :subvol (os-snapshot-subvol obj)
           :status (os-snapshot-status obj)
           :active-p (os-snapshot-active-p obj)
           :known-good-p (os-snapshot-known-good-p obj)
           :trial-p (os-snapshot-trial-p obj)
           :unhealthy-p (os-snapshot-unhealthy-p obj)
           :pinned-p (os-snapshot-pinned-p obj)
           :description (os-snapshot-description obj)
           :created-at (os-snapshot-created-at obj)
           :metadata (os-snapshot-metadata obj)))
    (os-power-status (%power-status->plist obj))
    (os-audio-node
     (list :id (os-audio-node-id obj)
           :name (os-audio-node-name obj)
           :kind (os-audio-node-kind obj)
           :volume (os-audio-node-volume obj)
           :muted-p (os-audio-node-muted-p obj)
           :default-p (os-audio-node-default-p obj)
           :state (os-audio-node-state obj)
           :metadata (os-audio-node-metadata obj)))
    (os-audio-status
     (list :backend-kind (os-audio-backend-kind obj)
           :sinks (%ctl-to-sexp (os-audio-sinks obj))
           :sources (%ctl-to-sexp (os-audio-sources obj))
           :cards (os-audio-cards obj)
           :default-sink (os-audio-default-sink obj)
           :default-source (os-audio-default-source obj)))
    (os-session
     (list :id (os-session-id obj)
           :user (os-session-user obj)
           :uid (os-session-uid obj)
           :gid (os-session-gid obj)
           :seat (os-session-seat obj)
           :vt (os-session-vt obj)
           :state (os-session-state obj)
           :runtime-dir (os-session-runtime-dir obj)
           :user-supervisor-pid (os-session-user-supervisor-pid obj)
           :compositor-pid (os-session-compositor-pid obj)
           :started-at (os-session-started-at obj)
           :metadata (os-session-metadata obj)))
    (foreign-guest-app
     (list :name (guest-name obj)
           :runtime (guest-runtime obj)
           :tier (guest-tier obj)
           :command (guest-command obj)
           :wayland-p (guest-wayland-p obj)
           :network-p (guest-network-p obj)
           :gpu-p (guest-gpu-p obj)
           :audio-p (guest-audio-p obj)
           :xwayland-p (guest-xwayland-p obj)
           :input-devices-p (guest-input-devices-p obj)
           :rt-audio-p (guest-rt-audio-p obj)
           :ro-paths (guest-ro-paths obj)
           :rw-paths (guest-rw-paths obj)
           :shared-paths (guest-shared-paths obj)
           :working-dir (guest-working-dir obj)
           :description (guest-description obj)
           :cgroup-limits (guest-cgroup-limits obj)))
    (guest-launch-plan
     (list :guest (guest-name (guest-plan-guest obj))
           :tier (guest-plan-tier obj)
           :argv (guest-plan-argv obj)
           :env (guest-plan-env obj)
           :working-dir (guest-plan-working-dir obj)
           :isolation (guest-plan-isolation obj)
           :warnings (guest-plan-warnings obj)
           :cgroup (guest-plan-cgroup obj)))
    (running-foreign-guest
     (list :id (running-guest-id obj)
           :name (running-guest-name obj)
           :tier (running-guest-tier obj)
           :pid (running-guest-pid obj)
           :started-at (running-guest-started-at obj)
           :cgroup (running-guest-cgroup obj)
           :command (running-guest-command obj)))
    (cons
     (cons (%ctl-to-sexp (car obj))
           (%ctl-to-sexp (cdr obj))))
    (t obj)))

(defun %ctl-write-sexp (data stream)
  (with-standard-io-syntax
    (let ((*print-pretty* nil)
          (*print-circle* nil)
          (*print-readably* nil)
          (*package* (find-package :cl-lblm)))
      (format stream "~S~%" data))))

;;; ---------------------------------------------------------------------------
;;; Human-readable formatting helpers
;;; ---------------------------------------------------------------------------

(defun %ctl-str (value &optional (default "-"))
  (cond
    ((null value) default)
    ((stringp value) (if (> (length value) 0) value default))
    ((keywordp value) (string-downcase (symbol-name value)))
    ((symbolp value) (string-downcase (symbol-name value)))
    (t (princ-to-string value))))

(defun %ctl-format-timestamp (ts)
  (cond
    ((null ts) "-")
    ((and (integerp ts) (>= ts 3000000000))
     (multiple-value-bind (sec min hour day month year) (decode-universal-time ts 0)
       (format nil "~4,'0D-~2,'0D-~2,'0D ~2,'0D:~2,'0D:~2,'0D"
               year month day hour min sec)))
    (t (princ-to-string ts))))

(defun %ctl-print-table (stream headers rows)
  (let* ((ncols (length headers))
         (widths (make-array ncols :initial-element 0)))
    (loop for h in headers
          for i from 0
          do (setf (aref widths i) (max (aref widths i) (length h))))
    (dolist (row rows)
      (loop for cell in row
            for i from 0 below ncols
            for s = (if (stringp cell) cell (princ-to-string cell))
            do (setf (aref widths i) (max (aref widths i) (length s)))))
    (flet ((print-row (cells)
             (loop for cell in cells
                   for i from 0 below ncols
                   for s = (if (stringp cell) cell (princ-to-string cell))
                   do (write-string s stream)
                      (when (< (1+ i) ncols)
                        (let ((pad (+ 2 (- (aref widths i) (length s)))))
                          (dotimes (_ pad) (write-char #\Space stream)))))
             (terpri stream)))
      (print-row headers)
      (dolist (row rows)
        (print-row row)))))

(defun %ctl-print-usage (stream)
  (format stream "Usage: lilac-ctl [global-options] <command> [args...]~%~%")
  (format stream "Global options:~%")
  (format stream "  --user              Target per-user cl-init --serve ($XDG_RUNTIME_DIR/cl-init.sock)~%")
  (format stream "  --init-sock PATH    cl-init control socket (default /run/cl-init/control.sock)~%")
  (format stream "  --logd-sock PATH    lilac-logd socket (default ~A)~%" *default-logd-socket-path*)
  (format stream "  --hostd-sock PATH   lilac-hostd socket (default ~A)~%" (%ctl-default-hostd-socket-path))
  (format stream "  --sexp              Emit single-line pure-data s-expressions~%")
  (format stream "  -h, --help          Show this help message~%~%")
  (format stream "Commands:~%")
  (format stream "  status~%")
  (format stream "  services~%")
  (format stream "  service <start|stop|restart|inspect> <name>~%")
  (format stream "  reload [--path PATH] [--dir DIR]~%")
  (format stream "  import-unit <unit> [--name SLUG] [--instance STR] [--enable] [--write] [--out PATH] [--dropin-dir DIR] [--reload]~%")
  (format stream "  faults~%")
  (format stream "  fault resolve <id> <restart>~%")
  (format stream "  logs [--limit N] [--source S] [--level L] [--subsystem S] [--contains STR]~%")
  (format stream "  log-submit <level> <subsystem> <message...>~%")
  (format stream "  world status | list | remote-list [--registry NAME] [--channel CH] [--arch ARCH] [--unsigned]~%")
  (format stream "  world inventory | verify [ID] | epoch [ID]~%")
  (format stream "  world fork [--id BASE] | discard [--id BASE] --yes~%")
  (format stream "  world save [--base BASE] [--id ID] [--description TEXT]~%")
  (format stream "  world trial ID | confirm | rollback [ID]~%")
  (format stream "  world fetch-host host-ID --registry NAME --sha256 DIGEST~%")
  (format stream "  world pull [--id ID] [--sha256 DIGEST] [--channel CH] [--registry NAME] [--registries-config FILE] [--trial]~%")
  (format stream "  world publish ID --channel CH [--no-latest] [--registry NAME] [--registries-config FILE] [--signing-key FILE]~%")
  (format stream "  pkg status | list | remote-list [--registry NAME] [--channel CH]~%")
  (format stream "  pkg pull ID [--version VER] [--channel CH] [--registry NAME] [--activate]~%")
  (format stream "  pkg install BUNDLE.tar.zst [--activate] | activate ID VER|base | rollback ID [VER|base]~%")
  (format stream "  pkg mark-unhealthy ID VER | remove ID VER [--force] | verify ID [VER] | fork ID [VER]~%")
  (format stream "  os list | create <id> | activate <id> | confirm | rollback [id] | delete <id> | prune [--keep N]~%")
  (format stream "  swap status | enable | disable | activate (local administrator, existing file only)~%")
  (format stream "    enable activates now and at boot. disable affects future boots only.~%")
  (format stream "  replica init NAME | trust CARD SHA256 | exchange UID | list (system administrator)~%")
  (format stream "  gen <list|activate|rollback|confirm|install|remote-list|pull|promote|gc> ... (deprecated: prefer 'world'; kept for system slots/admin)~%")
  (format stream "  mounts~%")
  (format stream "  net [status|links|routes|dns|up <iface>|down <iface>|dhcp <iface>|set-dns <ip>...]~%")
  (format stream "  providers~%")
  (format stream "  power [status|backlight <0..100> [--device DEV]|profile <power-saver|balanced|performance>|poweroff|reboot|halt|stop]~%")
  (format stream "  power suspend [--state mem|s2idle|deep|freeze|disk|hybrid-sleep] [--force]~%")
  (format stream "  power hibernate|hybrid-sleep|freeze [--force]~%")
  (format stream "  power inhibitors | inhibit REASON [--seconds 1..86400] | release ID~%")
  (format stream "  power policy [set KEY VALUE ...] | event lid-close|power-button|idle SECONDS~%")
  (format stream "  audio [status|volume <node-id> <0..150|0.0..1.5>|mute <node-id> <on|off|toggle>|default <node-id>]~%")
  (format stream "  guest [list [--dir DIR]|plan [--dir DIR] <name> [-- args...]|run [--dir DIR] <name> [-- args...]|tiers]~%")
  (format stream "  auth [status|login [--password-stdin] [--ttl SECS]|revoke]~%")
  (format stream "  do [--working-dir DIR] [--env KEY=VALUE] [--] <cmd> [args...]~%")
  (format stream "  session [list|profiles|status <id>|login <user> [--session ID] [--password-stdin] [--seat S] [--vt N] [-- cmd...]|logout <id>|lock <id>|unlock <id> [--password-stdin]]~%")
  (format stream "  greeter [--session ID] [--seat S] [--vt N] [--once] [--wait] [--loop] [-- cmd...]~%")
  (format stream "  host [status|list [--registry R]|pull [--registry R] [--id ID] [--sha256 SHA]|stage [--registry R] [--id ID] [--sha256 SHA] [--dry-run]]~%")
  (format stream "  status-display [--fb PATH] [--rotate 0|1|2|3|auto] [--interval SECS] [--idle-dim SECS] [--ansi] [--once] [--dump-ppm PATH]~%"))

(defun %ctl-print-services-table (services stream)
  (if (null services)
      (format stream "No services.~%")
      (%ctl-print-table
       stream
       '("NAME" "STATE" "PID" "RESTARTS" "GENERATION" "DESCRIPTION")
       (mapcar (lambda (svc)
                 (list (%ctl-str (os-service-name svc))
                       (%ctl-str (os-service-state svc))
                       (%ctl-str (os-service-pid svc))
                       (if (os-service-max-restarts svc)
                           (format nil "~D/~D"
                                   (or (os-service-restart-count svc) 0)
                                   (os-service-max-restarts svc))
                           (format nil "~D" (or (os-service-restart-count svc) 0)))
                       (if (os-service-generation-slot svc)
                           (format nil "~A:~A"
                                   (%ctl-str (os-service-generation-slot svc))
                                   (%ctl-str (os-service-active-generation svc)))
                           "-")
                       (%ctl-str (os-service-description svc) "")))
               services))))

(defun %ctl-print-service-detail (svc stream)
  (format stream "Service: ~A~%" (%ctl-str (os-service-name svc)))
  (format stream "  State:          ~A~%" (%ctl-str (os-service-state svc)))
  (format stream "  PID:            ~A~%" (%ctl-str (os-service-pid svc)))
  (format stream "  Autostart:      ~A~%" (if (os-service-autostart svc) "yes" "no"))
  (format stream "  Restart policy: ~A (restarts: ~D~@[/~D~])~%"
          (%ctl-str (os-service-restart-policy svc))
          (or (os-service-restart-count svc) 0)
          (os-service-max-restarts svc))
  (when (os-service-dependencies svc)
    (format stream "  Dependencies:   ~{~A~^, ~}~%"
            (mapcar #'%ctl-str (os-service-dependencies svc))))
  (when (os-service-command svc)
    (format stream "  Command:        ~{~A~^ ~}~%" (os-service-command svc)))
  (when (os-service-cgroup svc)
    (format stream "  Cgroup:         ~A~%" (os-service-cgroup svc)))
  (when (os-service-cgroup-stats svc)
    (format stream "  Cgroup stats:   ~S~%" (os-service-cgroup-stats svc)))
  (when (os-service-generation-slot svc)
    (format stream "  Generation:     ~A / ~A~%"
            (%ctl-str (os-service-generation-slot svc))
            (%ctl-str (os-service-active-generation svc))))
  (when (os-service-exit-status svc)
    (format stream "  Exit status:    ~S~%" (os-service-exit-status svc)))
  (when (os-service-last-fault svc)
    (format stream "  Last fault:     ~S~%" (os-service-last-fault svc)))
  (when (and (os-service-description svc) (> (length (os-service-description svc)) 0))
    (format stream "  Description:    ~A~%" (os-service-description svc))))

(defun %ctl-print-faults-table (faults stream)
  (if (null faults)
      (format stream "No pending faults.~%")
      (%ctl-print-table
       stream
       '("ID" "SERVICE" "REASON" "EXIT" "RESTARTS" "MESSAGE")
       (mapcar (lambda (f)
                 (list (princ-to-string (os-fault-id f))
                       (%ctl-str (os-fault-service f))
                       (%ctl-str (os-fault-reason f))
                       (%ctl-str (os-fault-exit-code f))
                       (if (os-fault-restarts f)
                           (%ctl-join-strings (mapcar #'%ctl-str (os-fault-restarts f)) ",")
                           "-")
                       (%ctl-str (os-fault-message f) "")))
               faults))))

(defun %ctl-print-logs (logs stream)
  (if (null logs)
      (format stream "No log records.~%")
      (dolist (rec logs)
        (let ((seq (os-log-seq rec))
              (src (os-log-source rec))
              (sub (os-log-subsystem rec)))
          (format stream "~@[#~D ~]~A ~5A [~@[~A/~]~A] ~A~%"
                  seq
                  (%ctl-format-timestamp (os-log-timestamp rec))
                  (string-upcase (%ctl-str (os-log-level rec) "info"))
                  (and src (%ctl-str src))
                  (%ctl-str sub "sys")
                  (or (os-log-message rec) ""))))))

(defun %ctl-format-bytes (n)
  (cond
    ((not (integerp n)) "-")
    ((>= n (* 1024 1024)) (format nil "~,1F MiB" (/ n 1048576.0)))
    ((>= n 1024) (format nil "~,1F KiB" (/ n 1024.0)))
    (t (format nil "~D B" n))))

(defun %ctl-print-remote-generations-table (entries stream)
  (if (null entries)
      (format stream "No remote generations found.~%")
      (%ctl-print-table
       stream
       '("REGISTRY" "CHANNEL" "ID" "ARCH" "SIZE" "ABI" "LATEST" "DESCRIPTION")
       (mapcar (lambda (e)
                 (list (%ctl-str (getf e :registry))
                       (%ctl-str (getf e :channel))
                       (%ctl-str (getf e :id))
                       (%ctl-str (getf e :arch))
                       (%ctl-format-bytes (getf e :size-bytes))
                       (if (getf e :abi-compatible-p) "ok" "INCOMPAT")
                       (if (getf e :latest-p) "*" "-")
                       (%ctl-str (getf e :description))))
               entries))))

(defun %ctl-print-pull-plan (plan stream)
  (let ((sig (getf plan :signature)))
    (format stream "Pull plan: ~A/~A -> ~(~A~)/~A~%"
            (getf plan :registry)
            (getf plan :channel)
            (getf plan :slot)
            (getf plan :id))
    (format stream "  Arch:        ~(~A~)~%" (getf plan :arch))
    (format stream "  Size:        ~A (~D bytes)~%"
            (%ctl-format-bytes (getf plan :size-bytes))
            (getf plan :size-bytes))
    (format stream "  SHA-256:     ~A~%" (getf plan :sha256))
    (format stream "  Signature:   ~A~%"
            (if (and sig (getf sig :verified))
                (format nil "verified (~A)" (getf sig :principal))
                "unsigned (--unsigned)"))
    (format stream "  ABI check:   ~A~%"
            (if (getf plan :abi-compatible-p)
                "compatible"
                (format nil "INCOMPATIBLE (~{~A~^; ~})" (getf plan :abi-reasons))))
    (when (and (stringp (getf plan :description)) (plusp (length (getf plan :description))))
      (format stream "  Description: ~A~%" (getf plan :description)))))

(defun %ctl-print-generations-table (gens stream)
  (if (null gens)
      (format stream "No generations found.~%")
      (%ctl-print-table
       stream
       '("SLOT" "ID" "ACTIVE" "STATUS" "DESCRIPTION")
       (mapcar (lambda (g)
                 (list (%ctl-str (os-generation-slot g))
                       (%ctl-str (os-generation-id g))
                       (if (os-generation-active-p g) "*" "")
                       (%ctl-str (os-generation-status g))
                       (%ctl-str (os-generation-description g) "")))
               gens))))

(defun %ctl-print-snapshots-table (snapshots stream)
  (if (null snapshots)
      (format stream "No OS snapshots found.~%")
      (%ctl-print-table
       stream
       '("ID" "SUBVOL" "ACTIVE" "STATUS" "PINNED" "CREATED" "DESCRIPTION")
       (mapcar (lambda (s)
                 (list (%ctl-str (os-snapshot-id s))
                       (%ctl-str (os-snapshot-subvol s))
                       (if (os-snapshot-active-p s) "*" "")
                       (%ctl-str (os-snapshot-status s))
                       (if (os-snapshot-pinned-p s) "yes" "")
                       (%ctl-format-timestamp (os-snapshot-created-at s))
                       (%ctl-str (os-snapshot-description s) "")))
               snapshots))))

(defun %ctl-print-mounts-table (mounts stream)
  (if (null mounts)
      (format stream "No mounts.~%")
      (%ctl-print-table
       stream
       '("TARGET" "FSTYPE" "SOURCE" "OPTIONS")
       (mapcar (lambda (m)
                 (list (%ctl-str (os-mount-target m))
                       (%ctl-str (os-mount-fstype m))
                       (%ctl-str (os-mount-source m))
                       (%ctl-str (os-mount-options m) "")))
               mounts))))

(defun %ctl-print-links-table (links stream)
  (if (null links)
      (format stream "No network links.~%")
      (%ctl-print-table
       stream
       '("NAME" "STATE" "MTU" "MAC" "IPV4" "IPV6")
       (mapcar (lambda (l)
                 (list (%ctl-str (os-network-link-name l))
                       (%ctl-str (os-network-link-operstate l))
                       (%ctl-str (os-network-link-mtu l))
                       (%ctl-str (os-network-link-mac l))
                       (if (os-network-link-ipv4-addresses l)
                           (%ctl-join-strings (os-network-link-ipv4-addresses l) ",")
                           "-")
                       (if (os-network-link-ipv6-addresses l)
                           (%ctl-join-strings (os-network-link-ipv6-addresses l) ",")
                           "-")))
               links))))

(defun %ctl-print-routes-table (routes stream)
  (if (null routes)
      (format stream "No network routes.~%")
      (%ctl-print-table
       stream
       '("DESTINATION" "GATEWAY" "DEVICE" "PROTOCOL" "METRIC" "SCOPE")
       (mapcar (lambda (r)
                 (list (%ctl-str (os-network-route-destination r))
                       (%ctl-str (os-network-route-gateway r))
                       (%ctl-str (os-network-route-device r))
                       (%ctl-str (os-network-route-protocol r))
                       (%ctl-str (os-network-route-metric r))
                       (%ctl-str (os-network-route-scope r))))
               routes))))

(defun %ctl-print-dns (dns stream)
  (if (null dns)
      (format stream "No DNS configuration available.~%")
      (progn
        (format stream "DNS Nameservers: ~A~%"
                (if (os-dns-nameservers dns)
                    (%ctl-join-strings (os-dns-nameservers dns) ", ")
                    "(none)"))
        (when (os-dns-search-domains dns)
          (format stream "Search Domains:  ~A~%"
                  (%ctl-join-strings (os-dns-search-domains dns) ", ")))
        (when (os-dns-source dns)
          (format stream "Source:          ~A~%" (%ctl-str (os-dns-source dns)))))))

(defun %ctl-print-providers-table (providers stream)
  (if (null providers)
      (format stream "No host providers registered.~%")
      (%ctl-print-table
       stream
       '("NAME" "DOMAIN" "HEALTHY" "CAPABILITIES")
       (mapcar (lambda (p)
                 (list (%ctl-str (os-host-provider-name p))
                       (%ctl-str (os-host-provider-domain p))
                       (if (os-host-provider-healthy-p p) "yes" "no")
                       (if (os-host-provider-capabilities p)
                           (%ctl-join-strings (mapcar #'%ctl-str (os-host-provider-capabilities p)) ",")
                           "-")))
               providers))))

(defun %ctl-print-power-status (ps stream)
  (format stream "Power Status~%")
  (format stream "  AC online:    ~A~%"
          (cond ((eq (os-power-ac-online-p ps) t) "yes")
                ((null (os-power-ac-online-p ps)) "no")
                (t (%ctl-str (os-power-ac-online-p ps)))))
  (format stream "  Profile:      ~A~@[ (governor: ~A)~]~%"
          (%ctl-str (os-power-profile ps))
          (os-power-cpu-governor ps))
  (format stream "  Sleep states: ~A~@[ (mode: ~A)~]~%"
          (if (os-power-sleep-states ps)
              (%ctl-join-strings (mapcar #'%ctl-str (os-power-sleep-states ps)) ", ")
              "none")
          (when (os-power-sleep-mode ps) (%ctl-str (os-power-sleep-mode ps))))
  (let ((caps (os-power-sleep-capabilities ps)))
    (when caps
      (flet ((choices (key)
               (let ((modes (getf caps key)))
                 (if modes (%ctl-join-strings (mapcar #'%ctl-str modes) ", ") "none"))))
        (format stream "  Sleep via ~(~A~)  ~A~%" (getf caps :backend) (choices :targets))
        (format stream "  Memory modes  ~A~%" (choices :mem-modes))
        (format stream "  Disk modes    ~A~@[ (active ~(~A~))~]~%" (choices :disk-modes)
                (getf caps :disk-mode)))
      (format stream "  Resume device ~A~@[ (offset ~D pages)~]~@[  ~(~A~)~]~%"
              (or (getf caps :resume-device) "unavailable")
              (getf caps :resume-offset) (getf caps :resume-storage))))
  (format stream "  Last wake (UTC)  ~A~%" (%ctl-format-timestamp (os-power-last-wake ps)))
  (if (os-power-batteries ps)
      (dolist (b (os-power-batteries ps))
        (format stream "  Battery ~A: ~A~@[, ~D%~]~%"
                (or (getf b :name) "?")
                (%ctl-str (getf b :status))
                (getf b :capacity)))
      (format stream "  Batteries:    none~%"))
  (if (os-power-backlights ps)
      (dolist (bl (os-power-backlights ps))
        (format stream "  Backlight ~A: ~D% (~D/~D)~%"
                (or (getf bl :name) "?")
                (or (getf bl :percent) 0)
                (or (getf bl :brightness) 0)
                (or (getf bl :max-brightness) 0)))
      (format stream "  Backlights:   none~%")))

(defun %ctl-print-audio-status (as stream)
  (format stream "Audio Backend: ~A~%" (%ctl-str (os-audio-backend-kind as)))
  (when (os-audio-sinks as)
    (format stream "~%Sinks:~%")
    (%ctl-print-table
     stream
     '("DEF" "ID" "VOLUME" "MUTED" "NAME")
     (mapcar (lambda (n)
               (list (if (os-audio-node-default-p n) "*" "")
                     (%ctl-str (os-audio-node-id n))
                     (if (os-audio-node-volume n)
                         (format nil "~D%" (round (* 100 (os-audio-node-volume n))))
                         "-")
                     (if (os-audio-node-muted-p n) "yes" "no")
                     (%ctl-str (os-audio-node-name n))))
             (os-audio-sinks as))))
  (when (os-audio-sources as)
    (format stream "~%Sources:~%")
    (%ctl-print-table
     stream
     '("DEF" "ID" "VOLUME" "MUTED" "NAME")
     (mapcar (lambda (n)
               (list (if (os-audio-node-default-p n) "*" "")
                     (%ctl-str (os-audio-node-id n))
                     (if (os-audio-node-volume n)
                         (format nil "~D%" (round (* 100 (os-audio-node-volume n))))
                         "-")
                     (if (os-audio-node-muted-p n) "yes" "no")
                     (%ctl-str (os-audio-node-name n))))
             (os-audio-sources as))))
  (when (os-audio-cards as)
    (format stream "~%Hardware Cards:~%")
    (dolist (c (os-audio-cards as))
      (format stream "  [~D] ~A — ~A~%"
              (or (getf c :index) 0)
              (or (getf c :id) "?")
              (or (getf c :name) (getf c :description) ""))))
  (when (and (null (os-audio-sinks as))
             (null (os-audio-sources as))
             (null (os-audio-cards as)))
    (format stream "  No audio devices or PipeWire nodes detected.~%")))

(defun %ctl-load-guests-if-needed (&optional explicit-dir)
  (if explicit-dir
      (progn
        (clear-foreign-guests)
        (load-foreign-guest-dir :dir explicit-dir))
      (when (null (list-foreign-guests))
        (load-foreign-guest-dir :dir *default-system-guests-dir*)
        (load-foreign-guest-dir :dir *default-user-guests-dir*))))

(defun %ctl-print-guests-table (guests stream)
  (if (null guests)
      (format stream "No foreign guest apps registered.~%")
      (%ctl-print-table
       stream
       '("NAME" "TIER" "RUNTIME" "GRANTS" "DESCRIPTION")
       (mapcar (lambda (g)
                 (let ((grants (remove nil
                                       (list (when (guest-wayland-p g) "wayland")
                                             (when (guest-network-p g) "net")
                                             (when (guest-gpu-p g) "gpu")
                                             (when (guest-audio-p g) "audio")
                                             (when (guest-xwayland-p g) "x11")
                                             (when (guest-input-devices-p g) "input")
                                             (when (guest-rt-audio-p g) "rt-audio")))))
                   (list (%ctl-str (guest-name g))
                         (%ctl-str (guest-tier g))
                         (%ctl-str (guest-runtime g))
                         (if grants (%ctl-join-strings grants ",") "-")
                         (%ctl-str (guest-description g) ""))))
               guests))))

(defun %ctl-format-component-health (label comp stream)
  (cond
    ((null comp)
     (format stream "  ~4A : DOWN (unavailable)~%" label))
    ((getf comp :ok)
     (format stream "  ~4A : UP~@[ (pid ~D~@[, uptime ~Ds~]~@[, entries ~D~])~]~%"
             label
             (getf comp :pid)
             (getf comp :uptime-seconds)
             (getf comp :total-entries)))
    (t
     (format stream "  ~4A : DOWN (~A)~%"
             label (or (getf comp :error) "error")))))

(defun %ctl-summarize-services (services)
  (let ((total 0) (running 0) (stopped 0) (failed 0) (other 0))
    (dolist (svc services)
      (incf total)
      (case (os-service-state svc)
        (:running (incf running))
        (:stopped (incf stopped))
        ((:failed :faulted) (incf failed))
        (otherwise (incf other))))
    (list :total total :running running :stopped stopped :failed failed :other other)))

(defun %ctl-safe-call (thunk)
  (handler-case (funcall thunk)
    (os-backend-error () nil)))

(defun %ctl-unwrap-stream (stream)
  "Unwrap SYNONYM-STREAM / TWO-WAY-STREAM / ECHO-STREAM to the underlying FD-STREAM."
  (loop repeat 8
        do (cond
             ((typep stream 'synonym-stream)
              (setf stream (symbol-value (synonym-stream-symbol stream))))
             ((typep stream 'two-way-stream)
              (setf stream (two-way-stream-input-stream stream)))
             ((typep stream 'echo-stream)
              (setf stream (echo-stream-input-stream stream)))
             (t (return stream))))
  stream)

(defun %ctl-stream-tty-fd (stream)
  "Return the integer file descriptor of STREAM if it is a TTY, else NIL."
  (let* ((underlying (%ctl-unwrap-stream stream))
         (fd (ignore-errors (sb-sys:fd-stream-fd underlying))))
    (when (and (integerp fd) (>= fd 0)
               (ignore-errors (not (zerop (sb-unix:unix-isatty fd)))))
      fd)))

(defun %ctl-stdin-interactive-p ()
  (not (null (%ctl-stream-tty-fd *standard-input*))))

(defun %ctl-read-password-from-stream (in-stream out-stream prompt)
  (let ((fd (%ctl-stream-tty-fd in-stream)))
    (if fd
        (let* ((orig (sb-posix:tcgetattr fd))
               (noecho (sb-posix:tcgetattr fd)))
          (setf (sb-posix:termios-lflag noecho)
                (logandc2 (sb-posix:termios-lflag noecho) sb-posix:echo))
          (when prompt
            (write-string prompt out-stream)
            (finish-output out-stream))
          (unwind-protect
               (progn
                 (sb-posix:tcsetattr fd sb-posix:tcsanow noecho)
                 (string-right-trim '(#\Return) (or (read-line in-stream nil "") "")))
            (ignore-errors (sb-posix:tcsetattr fd sb-posix:tcsanow orig))
            (when prompt
              (terpri out-stream)
              (finish-output out-stream))))
        (string-right-trim '(#\Return) (or (read-line in-stream nil "") "")))))

(defun %ctl-read-password (&key (prompt "Password: ") (password-stdin nil))
  "Read a password line. When PASSWORD-STDIN is true, reads directly from
*STANDARD-INPUT*. Otherwise prefers /dev/tty when interactive, disabling echo
via POSIX termios and restoring it in UNWIND-PROTECT."
  (if password-stdin
      (string-right-trim '(#\Return) (or (read-line *standard-input* nil "") ""))
      (if (and (%ctl-stdin-interactive-p) (probe-file "/dev/tty"))
          (handler-case
              (with-open-file (tty "/dev/tty" :direction :io
                                              :if-exists :overwrite
                                              :external-format :utf-8)
                (%ctl-read-password-from-stream tty tty prompt))
            (error ()
              (%ctl-read-password-from-stream *standard-input* *error-output* prompt)))
          (%ctl-read-password-from-stream *standard-input* *error-output* prompt))))

(defun %ctl-print-auth-status (status stream)
  (format stream "User:   ~A (uid ~A)~%"
          (%ctl-str (getf status :user) "unknown")
          (%ctl-str (getf status :uid)))
  (let ((groups (getf status :groups)))
    (format stream "Groups: ~A~%"
            (if groups (%ctl-join-strings groups ", ") "none")))
  (if (getf status :ticket-active-p)
      (format stream "Ticket: active (~Ds remaining)~%" (or (getf status :remaining-seconds) 0))
      (format stream "Ticket: inactive~%")))

(defun %ctl-print-sessions-table (sessions stream)
  (if (null sessions)
      (format stream "No active sessions.~%")
      (%ctl-print-table
       stream
       '("ID" "USER" "UID" "SEAT" "VT" "STATE" "RUNTIME-DIR" "SUP-PID" "COMP-PID")
       (mapcar (lambda (s)
                 (list (%ctl-str (os-session-id s))
                       (%ctl-str (os-session-user s))
                       (%ctl-str (os-session-uid s))
                       (%ctl-str (os-session-seat s))
                       (%ctl-str (os-session-vt s))
                       (%ctl-str (os-session-state s))
                       (%ctl-str (os-session-runtime-dir s))
                       (%ctl-str (os-session-user-supervisor-pid s))
                       (%ctl-str (os-session-compositor-pid s))))
               sessions))))

(defun %ctl-print-session-detail (sess stream)
  (let ((profile (getf (os-session-metadata sess) :session-profile)))
    (format stream "Session: ~A~%" (%ctl-str (os-session-id sess)))
    (format stream "  User:            ~A (uid ~D, gid ~D)~%"
            (%ctl-str (os-session-user sess))
            (os-session-uid sess)
            (os-session-gid sess))
    (format stream "  Seat / VT:       ~A / ~A~%"
            (%ctl-str (os-session-seat sess))
            (%ctl-str (os-session-vt sess)))
    (when profile
      (format stream "  Profile:         ~(~A~)~%" profile))
    (format stream "  State:           ~A~%" (%ctl-str (os-session-state sess)))
    (format stream "  Runtime Dir:     ~A~%" (%ctl-str (os-session-runtime-dir sess)))
    (format stream "  Supervisor PID:  ~A~%" (%ctl-str (os-session-user-supervisor-pid sess)))
    (format stream "  Compositor PID:  ~A~%" (%ctl-str (os-session-compositor-pid sess)))
    (format stream "  Started At:      ~A~%" (%ctl-format-timestamp (os-session-started-at sess)))))

(defun %ctl-print-session-profiles (info stream)
  (let ((profiles (when (%plist-p info) (getf info :profiles))))
    (if (null profiles)
        (format stream "No session profiles configured.~%")
        (%ctl-print-table
         stream
         '("ID" "DEFAULT" "LABEL" "ARGS")
         (mapcar (lambda (p)
                   (list (string-downcase (symbol-name (getf p :id)))
                         (if (getf p :default-p) "*" "")
                         (%ctl-str (getf p :label))
                         (if (getf p :args)
                             (format nil "~{~A~^ ~}" (getf p :args))
                             "")))
                 profiles)))))

(defun %ctl-read-hostname ()
  (or (handler-case
          (with-open-file (in "/etc/hostname" :direction :input :external-format :utf-8)
            (let ((line (string-trim '(#\Space #\Tab #\Return #\Newline) (or (read-line in nil "") ""))))
              (when (> (length line) 0) line)))
        (error () nil))
      (handler-case (machine-instance) (error () nil))
      "lilac"))

(defun %greeter-find-active-session-for-seat (backend seat vt)
  "Return an active/locked OS-SESSION on SEAT (and matching VT when VT is non-nil), or NIL."
  (handler-case
      (find-if (lambda (s)
                 (and (string= (or (os-session-seat s) "") seat)
                      (or (null vt) (eql (os-session-vt s) vt))
                      (member (os-session-state s) '(:opening :active :locked) :test #'eq)))
               (list-os-sessions backend))
    (error () nil)))

(defun %greeter-wait-for-session-end (backend session-id &key (poll-seconds 0.3))
  "Sleep quietly without reading stdin until SESSION-ID is no longer active."
  (loop
    (let ((live (handler-case (get-os-session backend session-id)
                  (error () nil))))
      (unless (and live
                   (member (os-session-state live) '(:opening :active :locked) :test #'eq))
        (return t)))
    (sleep poll-seconds)))

(defun %greeter-find-profile (profiles id)
  (when id
    (find id profiles :key (lambda (p) (getf p :id)) :test #'eq)))

(defun %greeter-next-profile-id (profiles current-id)
  (when profiles
    (let ((pos (and current-id
                    (position current-id profiles :key (lambda (p) (getf p :id)) :test #'eq))))
      (getf (nth (if pos (mod (1+ pos) (length profiles)) 0) profiles) :id))))

(defun %greeter-read-username-tty (in-stream out-stream initial)
  "Read a username on a TTY with instant Tab / F2 session cycling.
Returns (values :line string), (values :cycle current-buffer), or (values :eof nil)."
  (let* ((fd (%ctl-stream-tty-fd in-stream))
         (orig (sb-posix:tcgetattr fd))
         (raw (sb-posix:tcgetattr fd))
         (buf (make-array 32 :element-type 'character :adjustable t :fill-pointer 0)))
    (when (and (stringp initial) (plusp (length initial)))
      (loop for ch across initial do (vector-push-extend ch buf))
      (write-string initial out-stream)
      (finish-output out-stream))
    (setf (sb-posix:termios-lflag raw)
          (logandc2 (sb-posix:termios-lflag raw)
                    (logior sb-posix:icanon sb-posix:echo)))
    (unwind-protect
         (progn
           (sb-posix:tcsetattr fd sb-posix:tcsanow raw)
           (loop
             (let ((ch (read-char in-stream nil :eof)))
               (cond
                 ((eq ch :eof)
                  (return (values :eof nil)))
                 ((or (char= ch #\Newline) (char= ch #\Return))
                  (terpri out-stream)
                  (finish-output out-stream)
                  (return (values :line (copy-seq buf))))
                 ((char= ch #\Tab)
                  (return (values :cycle (copy-seq buf))))
                 ((= (char-code ch) 4) ; Ctrl+D
                  (when (zerop (length buf))
                    (terpri out-stream)
                    (finish-output out-stream)
                    (return (values :eof nil))))
                 ((= (char-code ch) 21) ; Ctrl+U
                  (loop repeat (length buf) do (write-string (format nil "~C ~C" #\Backspace #\Backspace) out-stream))
                  (setf (fill-pointer buf) 0)
                  (finish-output out-stream))
                 ((or (= (char-code ch) 8) (= (char-code ch) 127)) ; BS / DEL
                  (when (plusp (length buf))
                    (decf (fill-pointer buf))
                    (write-string (format nil "~C ~C" #\Backspace #\Backspace) out-stream)
                    (finish-output out-stream)))
                 ((char= ch #\Escape)
                  ;; Detect F2: ESC O Q, ESC [ [ B (Linux VT), ESC [ 1 2 ~
                  (let ((c1 (read-char-no-hang in-stream nil nil)))
                    (cond
                      ((and c1 (char= c1 #\O))
                       (let ((c2 (read-char-no-hang in-stream nil nil)))
                         (when (and c2 (char= c2 #\Q))
                           (return (values :cycle (copy-seq buf))))))
                      ((and c1 (char= c1 #\[))
                       (let ((c2 (read-char-no-hang in-stream nil nil)))
                         (cond
                           ((and c2 (char= c2 #\[))
                            (let ((c3 (read-char-no-hang in-stream nil nil)))
                              (when (and c3 (char= c3 #\B))
                                (return (values :cycle (copy-seq buf))))))
                           ((and c2 (char= c2 #\1))
                            (let ((c3 (read-char-no-hang in-stream nil nil))
                                  (c4 (read-char-no-hang in-stream nil nil)))
                              (when (and c3 (char= c3 #\2) c4 (char= c4 #\~))
                                (return (values :cycle (copy-seq buf))))))))))))
                 ((<= 32 (char-code ch) 126)
                  (vector-push-extend ch buf)
                  (write-char ch out-stream)
                  (finish-output out-stream))))))
      (ignore-errors (sb-posix:tcsetattr fd sb-posix:tcsanow orig)))))

(defun run-greeter-session (backend &key (input *standard-input*)
                                      (output *standard-output*)
                                      (seat "seat0")
                                      (vt 1)
                                      command
                                      profile
                                      once-p
                                      wait-p
                                      loop-p
                                      (poll-seconds 0.3))
  "Minimal Common Lisp TUI login greeter over os-protocol.
Prompts for username and password (echo disabled on TTY), calls LOGIN-OS-SESSION,
and loops on authentication failure unless ONCE-P is true.
When session profiles are configured in lilac-hostd (and COMMAND is NIL), displays
the active session and lets the user cycle or choose profiles via Tab/F2 (on TTY)
or /s and /session <id> before entering credentials.
When WAIT-P or LOOP-P is true, waits silently while any session on SEAT/VT is
active (never contending for TTY input with the Wayland compositor), and with
LOOP-P re-displays the login screen automatically after logout.
Returns (values os-session-or-nil status-keyword)."
  (let* ((tty-p (not (null (%ctl-stream-tty-fd input))))
         (should-wait (or wait-p loop-p))
         (last-sess nil)
         (profile-info (when (null command)
                         (handler-case (list-os-session-profiles backend)
                           (error () nil))))
         (profiles (when (%plist-p profile-info) (getf profile-info :profiles)))
         (selected-profile
           (cond
             (command nil)
             ((and profile profiles (%greeter-find-profile profiles profile))
              profile)
             (profile profile)
             (profiles
              (or (getf profile-info :default)
                  (getf (first profiles) :id)))
             (t nil))))
    (flet ((print-banner ()
             (let ((hostname (%ctl-read-hostname))
                   (cur-prof (%greeter-find-profile profiles selected-profile)))
               (when tty-p
                 ;; ANSI clear screen + cursor home on real VT1
                 (format output "~C[2J~C[H" #\Escape #\Escape))
               (format output "~%========================================~%")
               (format output "  LILAC OS Login (~A)~%" hostname)
               (format output "  Seat: ~A~@[   VT: ~D~]~%" seat vt)
               (when cur-prof
                 (format output "  Session: ~A [~(~A~)]~%"
                         (getf cur-prof :label) (getf cur-prof :id))
                 (when (> (length profiles) 1)
                   (format output "  Switch:  ~A  [~{~(~A~)~^ | ~}]~%"
                           (if tty-p "Tab / F2 or /s" "/s or /session <id>")
                           (mapcar (lambda (p) (getf p :id)) profiles))))
               (format output "========================================~%")
               (finish-output output))))
      (loop
        ;; If a session (e.g. autologin) is already active on this seat/VT, wait for it to finish
        (when should-wait
          (let ((existing (%greeter-find-active-session-for-seat backend seat vt)))
            (when existing
              (setf last-sess existing)
              (%greeter-wait-for-session-end backend (os-session-id existing)
                                             :poll-seconds poll-seconds))))
        (print-banner)
        (let* ((typed-prefix "")
               (logged-in
                (loop
                  (write-string "Username: " output)
                  (finish-output output)
                  (multiple-value-bind (read-kind raw-user)
                      (if (and tty-p (> (length profiles) 1))
                          (%greeter-read-username-tty input output typed-prefix)
                          (let ((ln (read-line input nil :eof)))
                            (if (eq ln :eof)
                                (values :eof nil)
                                (values :line ln))))
                    (cond
                      ((eq read-kind :eof)
                       (return-from run-greeter-session
                         (values last-sess (if last-sess :ok :eof))))
                      ((eq read-kind :cycle)
                       (setf selected-profile (%greeter-next-profile-id profiles selected-profile)
                             typed-prefix (or raw-user ""))
                       (print-banner))
                      (t
                       (setf typed-prefix "")
                       (let ((username (string-trim '(#\Space #\Tab #\Return #\Newline) raw-user)))
                         (cond
                           ;; Non-TTY Tab or /s or /session cycles active session profile
                           ((and (> (length profiles) 1)
                                 (or (string= raw-user (string #\Tab))
                                     (string-equal username "/s")
                                     (string-equal username "/session")))
                            (setf selected-profile (%greeter-next-profile-id profiles selected-profile))
                            (let ((cur (%greeter-find-profile profiles selected-profile)))
                              (if tty-p
                                  (print-banner)
                                  (progn
                                    (format output "Session: ~A [~(~A~)]~%"
                                            (getf cur :label) (getf cur :id))
                                    (finish-output output)))))
                           ;; /session <id> selects a specific session profile by id
                           ((and (> (length profiles) 0)
                                 (>= (length username) 9)
                                 (string-equal username "/session " :end1 9))
                            (let* ((arg (string-trim '(#\Space #\Tab) (subseq username 9)))
                                   (cand (%ctl-parse-session-profile-id arg))
                                   (found (%greeter-find-profile profiles cand)))
                              (if found
                                  (progn
                                    (setf selected-profile (getf found :id))
                                    (if tty-p
                                        (print-banner)
                                        (progn
                                          (format output "Session: ~A [~(~A~)]~%"
                                                  (getf found :label) (getf found :id))
                                          (finish-output output))))
                                  (progn
                                    (format output "Unknown session ~S. Available: ~{~(~A~)~^, ~}~%"
                                            arg (mapcar (lambda (p) (getf p :id)) profiles))
                                    (finish-output output)))))
                           ((zerop (length username))
                            (when once-p
                              (return-from run-greeter-session (values nil :empty))))
                           (t
                            (let ((password
                                    (if tty-p
                                        (%ctl-read-password-from-stream input output "Password: ")
                                        (progn
                                          (write-string "Password: " output)
                                          (finish-output output)
                                          (let ((raw-pw (read-line input nil :eof)))
                                            (when (eq raw-pw :eof)
                                              (return-from run-greeter-session
                                                (values last-sess (if last-sess :ok :eof))))
                                            (string-right-trim '(#\Return) raw-pw))))))
                              (handler-case
                                  (let ((sess (if (and (null command) selected-profile)
                                                  (login-os-session backend username password
                                                                    :seat seat :vt vt
                                                                    :command command
                                                                    :profile selected-profile)
                                                  (login-os-session backend username password
                                                                    :seat seat :vt vt
                                                                    :command command))))
                                    (format output "~%Welcome, ~A! Session ~A active (~A).~%"
                                            (os-session-user sess)
                                            (os-session-id sess)
                                            (os-session-runtime-dir sess))
                                    (finish-output output)
                                    (return sess))
                                (error (c)
                                  (format output "Login failed: ~A~%"
                                          (if (typep c 'os-backend-error)
                                              (or (os-error-message c) (princ-to-string c))
                                              (princ-to-string c)))
                                  (finish-output output)
                                  (when once-p
                                    (return-from run-greeter-session (values nil :failed)))))))))))))))
          (setf last-sess logged-in)
          (when should-wait
            (%greeter-wait-for-session-end backend (os-session-id logged-in)
                                           :poll-seconds poll-seconds))
          (unless (and loop-p (not once-p))
            (return (values logged-in :ok))))))))

;;; ---------------------------------------------------------------------------
;;; Command execution
;;; ---------------------------------------------------------------------------

(defun execute-ctl-command (backend parsed-opts &key (stream *standard-output*))
  "Execute PARSED-OPTS against BACKEND using os-protocol, writing formatted
output to STREAM. Returns (values structured-result exit-code)."
  (let ((cmd (getf parsed-opts :command))
        (sub (getf parsed-opts :subcommand))
        (sexp (getf parsed-opts :sexp)))
    (flet ((emit (data human-fn &optional (code 0))
             (let ((pure (%ctl-to-sexp data)))
               (if sexp
                   (%ctl-write-sexp pure stream)
                   (funcall human-fn))
               (values pure code))))
      (case cmd
        (:help
         (if sexp
             (%ctl-write-sexp (list :ok t :help t) stream)
             (%ctl-print-usage stream))
         (values (list :ok t :help t) 0))

        (:error
         (let ((res (list :ok nil :error (getf parsed-opts :error))))
           (if sexp
               (%ctl-write-sexp res stream)
               (format stream "Error: ~A~%" (getf parsed-opts :error)))
           (values res 2)))

        (:status
         (let* ((health (handler-case (ping-os-backend backend)
                          (os-backend-error (c)
                            (list :ok nil :error (or (os-error-message c) (princ-to-string c))))))
                (services (%ctl-safe-call (lambda () (list-os-services backend))))
                (svc-counts (%ctl-summarize-services services))
                (faults (%ctl-safe-call (lambda () (list-os-faults backend))))
                (gens (%ctl-safe-call (lambda () (list-os-generations backend))))
                (active-gens (remove-if-not #'os-generation-active-p gens))
                (links (%ctl-safe-call (lambda () (list-os-network-links backend))))
                (dns (%ctl-safe-call (lambda () (os-network-dns backend))))
                (summary (list :health health
                               :services svc-counts
                               :fault-count (length faults)
                               :faults faults
                               :active-generations active-gens
                               :network-links links
                               :dns dns)))
           (emit summary
                 (lambda ()
                   (format stream "Lilac OS Status~%")
                   (format stream "===============~%")
                   (format stream "Health:~%")
                   (if (or (getf health :init) (getf health :logd) (getf health :host))
                       (progn
                         (%ctl-format-component-health "init" (getf health :init) stream)
                         (%ctl-format-component-health "logd" (getf health :logd) stream)
                         (%ctl-format-component-health "host" (getf health :host) stream))
                       (%ctl-format-component-health (%ctl-str (backend-name backend))
                                                     health stream))
                   (format stream "~%Services: ~D total (~D running, ~D stopped, ~D failed~@[, ~D other~])~%"
                           (getf svc-counts :total)
                           (getf svc-counts :running)
                           (getf svc-counts :stopped)
                           (getf svc-counts :failed)
                           (when (plusp (getf svc-counts :other))
                             (getf svc-counts :other)))
                   (format stream "Pending Faults: ~D~%" (length faults))
                   (when faults
                     (%ctl-print-faults-table faults stream))
                   (format stream "~%Active Generations:~%")
                   (%ctl-print-generations-table active-gens stream)
                   (format stream "~%Network:~%")
                   (%ctl-print-links-table links stream)
                   (%ctl-print-dns dns stream)))))

        (:services
         (let ((services (list-os-services backend)))
           (emit services (lambda () (%ctl-print-services-table services stream)))))

        (:service
         (let* ((name (getf parsed-opts :name))
                (svc (ecase sub
                       (:start   (start-os-service backend name))
                       (:stop    (stop-os-service backend name))
                       (:restart (restart-os-service backend name))
                       (:inspect (inspect-os-object backend :service name)))))
           (if svc
               (emit svc (lambda () (%ctl-print-service-detail svc stream)))
               (emit nil
                     (lambda () (format stream "Service ~A not found.~%" (%ctl-str name)))
                     1))))

        (:reload
         (let ((res (reload-os-manifests backend
                                         :path (getf parsed-opts :path)
                                         :dir (getf parsed-opts :dir))))
           (emit res
                 (lambda ()
                   (let ((added (getf res :added))
                         (updated (getf res :updated))
                         (total (getf res :total)))
                     (format stream "Reloaded manifests: ~D total (added: ~A; updated: ~A)~%"
                             total
                             (if added
                                 (%ctl-join-strings (mapcar #'%ctl-str added) ", ")
                                 "none")
                             (if updated
                                 (%ctl-join-strings (mapcar #'%ctl-str updated) ", ")
                                 "none")))))))

        (:import-unit
         (let* ((res (import-systemd-unit (getf parsed-opts :unit)
                                          :name (getf parsed-opts :name)
                                          :instance (getf parsed-opts :instance)
                                          :autostart (getf parsed-opts :autostart)
                                          :write (getf parsed-opts :write)
                                          :out-path (getf parsed-opts :out-path)
                                          :dropin-dir (getf parsed-opts :dropin-dir)))
                (reload-res (when (getf parsed-opts :reload)
                              (if (getf parsed-opts :dropin-dir-supplied)
                                  (reload-os-manifests backend :dir (getf parsed-opts :dropin-dir))
                                  (reload-os-manifests backend))))
                (full (if reload-res
                          (append res (list :reload reload-res))
                          res)))
           (emit full
                 (lambda ()
                   (when (getf res :written)
                     (format stream "Wrote ~A (service :~A)~%"
                             (getf res :written)
                             (%ctl-str (getf res :name))))
                   (when reload-res
                     (let ((added (getf reload-res :added))
                           (updated (getf reload-res :updated))
                           (total (getf reload-res :total)))
                       (format stream "Reloaded manifests: ~D total (added: ~A; updated: ~A)~%"
                               total
                               (if added
                                   (%ctl-join-strings (mapcar #'%ctl-str added) ", ")
                                   "none")
                               (if updated
                                   (%ctl-join-strings (mapcar #'%ctl-str updated) ", ")
                                   "none"))))
                   (let ((warnings (getf res :warnings))
                         (notes (getf res :notes)))
                     (when warnings
                       (format stream "Warnings (~D):~%" (length warnings))
                       (dolist (w warnings)
                         (format stream "  - ~A~%" w)))
                     (when notes
                       (format stream "Notes (~D):~%" (length notes))
                       (dolist (n notes)
                         (format stream "  - ~A~%" n))))
                   (when (or (getf res :written) (getf res :warnings) (getf res :notes) reload-res)
                     (terpri stream))
                   (write-string (getf res :rendered) stream)))))

        (:faults
         (let ((faults (list-os-faults backend)))
           (emit faults (lambda () (%ctl-print-faults-table faults stream)))))

        (:fault
         (let* ((fault-id (getf parsed-opts :fault-id))
                (restart (getf parsed-opts :restart))
                (res (invoke-os-restart backend fault-id restart)))
           (emit res
                 (lambda ()
                   (format stream "Resolved fault ~D on ~A with ~A (state: ~A)~%"
                           fault-id
                           (%ctl-str (getf res :service))
                           (%ctl-str (or (getf res :action) restart))
                           (%ctl-str (getf res :state)))))))

        (:logs
         (let* ((limit (getf parsed-opts :limit))
                (source (getf parsed-opts :source))
                (level (getf parsed-opts :level))
                (subsystem (getf parsed-opts :subsystem))
                (contains (getf parsed-opts :contains))
                (logs (if (or source level contains)
                          (query-os-logs backend
                                         :limit limit
                                         :source source
                                         :min-level level
                                         :subsystem subsystem
                                         :contains contains)
                          (list-os-logs backend :limit limit :subsystem subsystem))))
           (emit logs (lambda () (%ctl-print-logs logs stream)))))

        (:log-submit
         (let ((rec (submit-os-log backend
                                   (getf parsed-opts :level)
                                   (getf parsed-opts :subsystem)
                                   (getf parsed-opts :message))))
           (emit rec
                 (lambda ()
                   (format stream "Logged~@[ #~D~] [~A/~A] ~A~%"
                           (os-log-seq rec)
                           (%ctl-str (os-log-level rec))
                           (%ctl-str (os-log-subsystem rec))
                           (os-log-message rec))))))

        (:world
         (let ((result (%ctl-execute-world backend parsed-opts)))
           (emit result (lambda () (%ctl-print-world sub result stream))
                 (if (and (eq sub :verify) (not (eq (getf result :integrity) :intact))) 1 0))))

        (:pkg
         (let ((result (%ctl-execute-pkg backend parsed-opts)))
           (emit result (lambda () (%ctl-print-pkg sub result stream))
                 (if (and (eq sub :verify) (not (eq (getf result :integrity) :ok))) 1 0))))

        (:gen
         (format *error-output*
                 "lilac-ctl: warning: 'gen ~(~A~)' is deprecated; prefer 'lilac-ctl world' for desktop worlds.~%"
                 sub)
         (finish-output *error-output*)
         (ecase sub
           (:list
            (let ((gens (list-os-generations backend :slot (getf parsed-opts :slot))))
              (emit gens (lambda () (%ctl-print-generations-table gens stream)))))
           (:activate
            (let ((gen (activate-os-generation
                        backend
                        (getf parsed-opts :slot)
                        (getf parsed-opts :id)
                        :trial (getf parsed-opts :trial)
                        :grace-seconds (getf parsed-opts :grace-seconds)
                        :max-trial-failures (getf parsed-opts :max-trial-failures))))
              (emit gen
                    (lambda ()
                      (format stream "Activated generation ~A/~A (status: ~A, active: ~A)~%"
                              (%ctl-str (os-generation-slot gen))
                              (os-generation-id gen)
                              (%ctl-str (os-generation-status gen))
                              (if (os-generation-active-p gen) "yes" "no"))))))
           (:rollback
            (let ((res (rollback-os-generation backend
                                               (getf parsed-opts :slot)
                                               :id (getf parsed-opts :id))))
              (emit res
                    (lambda ()
                      (format stream "Rolled back ~A: ~A -> ~A~%"
                              (%ctl-str (getf res :slot))
                              (%ctl-str (getf res :from))
                              (%ctl-str (getf res :to)))))))
           (:confirm
            (let ((gen (confirm-os-generation-healthy backend (getf parsed-opts :slot))))
              (emit gen
                    (lambda ()
                      (format stream "Confirmed ~A/~A healthy (status: ~A)~%"
                              (%ctl-str (os-generation-slot gen))
                              (os-generation-id gen)
                              (%ctl-str (os-generation-status gen)))))))
           (:install
            (let ((gen (install-os-generation-bundle
                        backend
                        (getf parsed-opts :slot)
                        (sb-ext:native-namestring (truename (getf parsed-opts :bundle-path)))
                        :id (getf parsed-opts :id)
                        :activate-p (getf parsed-opts :activate-p)
                        :trial-p (getf parsed-opts :trial-p))))
              (emit gen
                    (lambda ()
                      (format stream "Installed ~A/~A (status: ~A, active: ~A)~%"
                              (%ctl-str (os-generation-slot gen))
                              (os-generation-id gen)
                              (%ctl-str (os-generation-status gen))
                              (if (os-generation-active-p gen) "yes" "no"))))))
           (:remote-list
            (let ((provider (resolve-registry-provider
                             (getf parsed-opts :registry)
                             :config-path (getf parsed-opts :registries-config))))
              (multiple-value-bind (entries signature index)
                  (list-remote-generations
                   provider
                   :slot (getf parsed-opts :slot)
                   :arch (getf parsed-opts :arch)
                   :channel (getf parsed-opts :channel)
                   :require-signature (getf parsed-opts :require-signature))
                (when signature (%attach-host-releases entries index))
                (emit entries (lambda () (%ctl-print-remote-generations-table entries stream))))))
           (:pull
            (let* ((slot (getf parsed-opts :slot))
                   (arch (or (getf parsed-opts :arch) (detect-host-arch)))
                   (channel (or (getf parsed-opts :channel)
                                (default-registry-channel slot arch)))
                   (provider (resolve-registry-provider
                              (getf parsed-opts :registry)
                              :config-path (getf parsed-opts :registries-config)))
                   (plan (plan-generation-pull
                          provider
                          :channel channel
                          :gen-id (getf parsed-opts :id)
                          :require-signature (getf parsed-opts :require-signature)
                          :include-receipt (not (getf parsed-opts :plan-only))
                          :allow-abi-mismatch (getf parsed-opts :allow-abi-mismatch))))
              (if (getf parsed-opts :plan-only)
                  (emit plan (lambda () (%ctl-print-pull-plan plan stream)))
                  (let* ((tmp-dir (%reg-make-temp-dir "lilac-ctl-pull"))
                         (dest (format nil "~A/~A.tar.zst" tmp-dir (getf plan :id))))
                    (unwind-protect
                         (progn
                           (fetch-verified-generation-bundle provider plan dest)
                           (let ((gen (install-os-generation-bundle
                                       backend
                                       slot
                                       dest
                                       :proof (%write-world-receipt dest plan)
                                       :id (getf plan :id)
                                       :activate-p (getf parsed-opts :activate-p)
                                       :trial-p (getf parsed-opts :trial-p))))
                             (emit gen
                                   (lambda ()
                                     (format stream "Pulled ~A/~A -> installed ~A/~A (status: ~A, active: ~A)~%"
                                             (getf plan :registry)
                                             (getf plan :channel)
                                             (%ctl-str (os-generation-slot gen))
                                             (os-generation-id gen)
                                             (%ctl-str (os-generation-status gen))
                                             (if (os-generation-active-p gen) "yes" "no"))))))
                      (%reg-remove-tree tmp-dir))))))
           (:promote
            (let* ((provider (resolve-registry-provider
                              (getf parsed-opts :registry)
                              :config-path (getf parsed-opts :registries-config)))
                   (res (promote-remote-generation
                         provider
                         :from-channel (getf parsed-opts :from-channel)
                         :to-channel (getf parsed-opts :to-channel)
                         :gen-id (getf parsed-opts :id)
                         :set-latest (getf parsed-opts :set-latest))))
              (emit res
                    (lambda ()
                      (format stream "Promoted ~A: ~A -> ~A~:[ (unsigned)~; (Ed25519-signed)~]~%"
                              (getf res :id)
                              (getf res :from-channel)
                              (getf res :to-channel)
                              (getf res :signed-p))))))
           (:gc
            (let* ((provider (resolve-registry-provider
                              (getf parsed-opts :registry)
                              :config-path (getf parsed-opts :registries-config)))
                   (res (gc-remote-registry
                         provider
                         :keep-per-channel (getf parsed-opts :keep)
                         :grace-seconds (getf parsed-opts :grace)
                         :dry-run (getf parsed-opts :dry-run))))
              (emit res
                    (lambda ()
                      (format stream "Herbarium GC (~A): trimmed ~D entries, kept ~D blobs, ~A ~D blobs (~A)~%"
                              (if (getf res :dry-run) "dry-run" "applied")
                              (or (getf res :trimmed-entries) 0)
                              (or (getf res :kept-blobs) 0)
                              (if (getf res :dry-run) "would delete" "deleted")
                              (or (getf res :deleted-count) 0)
                              (%ctl-format-bytes (or (getf res :reclaimed-bytes) 0)))))))))

        (:os
         (ecase sub
           (:list
            (let ((snaps (list-os-snapshots backend)))
              (emit snaps (lambda () (%ctl-print-snapshots-table snaps stream)))))
           (:create
            (let ((snap (create-os-snapshot backend
                                            (getf parsed-opts :id)
                                            :description (getf parsed-opts :description)
                                            :source-subvol (getf parsed-opts :source-subvol)
                                            :pinned (getf parsed-opts :pinned))))
              (emit snap
                    (lambda ()
                      (format stream "Created OS snapshot ~A (~A~@[, pinned~])~%"
                              (os-snapshot-id snap)
                              (os-snapshot-subvol snap)
                              (os-snapshot-pinned-p snap))))))
           (:activate
            (let ((snap (activate-os-snapshot backend
                                              (getf parsed-opts :id)
                                              :trial (getf parsed-opts :trial)
                                              :max-trial-boots (getf parsed-opts :max-trial-boots))))
              (emit snap
                    (lambda ()
                      (format stream "Activated OS snapshot ~A (subvol: ~A, status: ~A)~%"
                              (os-snapshot-id snap)
                              (os-snapshot-subvol snap)
                              (%ctl-str (os-snapshot-status snap)))))))
           (:confirm
            (let ((snap (confirm-os-snapshot-healthy backend)))
              (emit snap
                    (lambda ()
                      (format stream "Confirmed OS snapshot ~A healthy (status: ~A)~%"
                              (os-snapshot-id snap)
                              (%ctl-str (os-snapshot-status snap)))))))
           (:rollback
            (let ((res (rollback-os-snapshot backend :id (getf parsed-opts :id))))
              (emit res
                    (lambda ()
                      (format stream "Staged OS rollback: ~A -> ~A~%"
                              (%ctl-str (getf res :from))
                              (%ctl-str (getf res :to)))))))
           (:delete
            (let ((res (delete-os-snapshot backend (getf parsed-opts :id))))
              (emit res
                    (lambda ()
                      (format stream "Deleted OS snapshot ~A~%"
                              (%ctl-str (getf res :id)))))))
           (:prune
            (let ((deleted (prune-os-snapshots backend :keep (getf parsed-opts :keep))))
              (emit deleted
                    (lambda ()
                      (if deleted
                          (format stream "Pruned ~D OS snapshot(s): ~{~A~^, ~}~%"
                                  (length deleted) deleted)
                          (format stream "No OS snapshots pruned.~%"))))))))

        (:swap
         (let ((result (%local-swap sub)))
           (emit result (lambda ()
                          (format stream "Local swap is ~:[inactive~;active~] now, ~:[disabled~;enabled~] at boot.~%"
                                  (getf result :active) (getf result :enabled))))))

        (:mounts
         (let ((mounts (list-os-mounts backend)))
           (emit mounts (lambda () (%ctl-print-mounts-table mounts stream)))))

        (:net
         (ecase sub
           (:status
            (let* ((links (%ctl-safe-call (lambda () (list-os-network-links backend))))
                   (routes (%ctl-safe-call (lambda () (list-os-network-routes backend))))
                   (dns (%ctl-safe-call (lambda () (os-network-dns backend))))
                   (res (list :links links :routes routes :dns dns)))
              (emit res
                    (lambda ()
                      (format stream "Links:~%")
                      (%ctl-print-links-table links stream)
                      (format stream "~%Routes:~%")
                      (%ctl-print-routes-table routes stream)
                      (format stream "~%")
                      (%ctl-print-dns dns stream)))))
           (:links
            (let ((links (list-os-network-links backend)))
              (emit links (lambda () (%ctl-print-links-table links stream)))))
           (:routes
            (let ((routes (list-os-network-routes backend)))
              (emit routes (lambda () (%ctl-print-routes-table routes stream)))))
           (:dns
            (let ((dns (os-network-dns backend)))
              (emit dns (lambda () (%ctl-print-dns dns stream)))))
           (:up
            (let* ((iface (getf parsed-opts :iface))
                   (res (configure-os-network-link backend iface :state :up)))
              (emit res
                    (lambda ()
                      (if (typep res 'os-network-link)
                          (format stream "Link ~A state: ~A~%"
                                  (os-network-link-name res)
                                  (%ctl-str (os-network-link-operstate res)))
                          (format stream "Link ~A brought up: ~S~%" iface res))))))
           (:down
            (let* ((iface (getf parsed-opts :iface))
                   (res (configure-os-network-link backend iface :state :down)))
              (emit res
                    (lambda ()
                      (if (typep res 'os-network-link)
                          (format stream "Link ~A state: ~A~%"
                                  (os-network-link-name res)
                                  (%ctl-str (os-network-link-operstate res)))
                          (format stream "Link ~A brought down: ~S~%" iface res))))))
           (:dhcp
            (let* ((iface (getf parsed-opts :iface))
                   (res (request-os-network-dhcp backend iface)))
              (emit res
                    (lambda ()
                      (format stream "DHCP on ~A: ~S~%" iface (%ctl-to-sexp res))))))
           (:set-dns
            (let ((res (set-os-dns backend
                                   (getf parsed-opts :nameservers)
                                   :search-domains (getf parsed-opts :search-domains))))
              (emit res
                    (lambda ()
                      (if (typep res 'os-dns-config)
                          (%ctl-print-dns res stream)
                          (format stream "DNS updated: ~S~%" (%ctl-to-sexp res)))))))))

        (:providers
         (let ((providers (list-os-host-providers backend)))
           (emit providers (lambda () (%ctl-print-providers-table providers stream)))))

        (:power
         (ecase sub
           ((:poweroff :reboot :halt :stop)
            (let* ((action (getf parsed-opts :action))
                   (res (request-os-power backend action)))
              (emit res
                    (lambda ()
                      (format stream "Power action ~A accepted.~%"
                              (%ctl-str (or (getf res :action) action)))))))
           (:status
            (let ((ps (get-os-power-status backend)))
              (emit ps (lambda () (%ctl-print-power-status ps stream)))))
           (:backlight
            (let ((res (set-os-backlight backend (getf parsed-opts :percent)
                                         :device (getf parsed-opts :device))))
              (emit res
                    (lambda ()
                      (format stream "Backlight ~A set to ~D% (~D/~D)~%"
                              (or (getf res :device) "default")
                              (or (getf res :percent) (getf parsed-opts :percent))
                              (or (getf res :brightness) 0)
                              (or (getf res :max-brightness) 0))))))
           (:profile
            (let ((res (set-os-power-profile backend (getf parsed-opts :profile))))
              (emit res
                    (lambda ()
                      (format stream "Power profile set to ~A (~A~@[, governor ~A~])~%"
                              (%ctl-str (getf res :profile))
                              (%ctl-str (getf res :mechanism))
                              (getf res :governor))))))
           ((:suspend :hibernate :hybrid-sleep :freeze :event)
            (let ((res (if (eq sub :event)
                           (handle-os-power-event backend (getf parsed-opts :event)
                                                  :idle-seconds (getf parsed-opts :idle-seconds))
                           (suspend-os backend :state (getf parsed-opts :state)
                                               :force (getf parsed-opts :force)))))
              (emit res (lambda ()
                          (if (getf res :ignored)
                              (format stream "No action under current power policy.~%")
                              (format stream "Sleep (~A) accepted.~@[ Woke at ~A UTC.~]~%"
                                      (%ctl-str (getf res :state))
                                      (when (getf res :wake-time)
                                        (%ctl-format-timestamp (getf res :wake-time)))))))))
           (:inhibitors
            (let ((items (list-os-sleep-inhibitors backend)))
              (emit items
                    (lambda ()
                      (unless items (format stream "No sleep inhibitors.~%"))
                      (dolist (item items)
                        (if (getf item :hard)
                            (format stream "System (cannot override)  ~A~%" (getf item :reason))
                            (format stream "~A  uid ~D  ~Ds  ~A~%" (getf item :id) (getf item :uid)
                                    (getf item :seconds) (getf item :reason))))))))
           (:inhibit
            (let ((item (acquire-os-sleep-inhibitor backend (getf parsed-opts :reason)
                                                    :seconds (getf parsed-opts :seconds))))
              (emit item (lambda () (format stream "~A~%" (getf item :id))))))
           (:release
            (let ((res (release-os-sleep-inhibitor backend (getf parsed-opts :id))))
              (emit res (lambda () (format stream "Released ~A~%" (getf res :id))))))
           (:policy
            (let* ((changes (getf parsed-opts :changes))
                   (policy (if changes (set-os-power-policy backend changes)
                               (get-os-power-policy backend))))
              (emit policy (lambda ()
                             (loop for (key value) on policy by #'cddr
                                   do (format stream "~(~A~)  ~(~A~)~%" key value))))))))

        (:audio
         (ecase sub
           (:status
            (let ((as (get-os-audio-status backend)))
              (emit as (lambda () (%ctl-print-audio-status as stream)))))
           (:volume
            (let ((res (set-os-audio-volume backend
                                            (getf parsed-opts :node-id)
                                            (getf parsed-opts :volume))))
              (emit res
                    (lambda ()
                      (format stream "Audio node ~A volume updated: ~S~%"
                              (getf parsed-opts :node-id) (%ctl-to-sexp res))))))
           (:mute
            (let ((res (set-os-audio-mute backend
                                          (getf parsed-opts :node-id)
                                          (getf parsed-opts :muted))))
              (emit res
                    (lambda ()
                      (format stream "Audio node ~A mute updated: ~S~%"
                              (getf parsed-opts :node-id) (%ctl-to-sexp res))))))
           (:default
            (let ((res (set-os-default-audio-node backend (getf parsed-opts :node-id))))
              (emit res
                    (lambda ()
                      (format stream "Default audio node set to ~A.~%"
                              (getf parsed-opts :node-id))))))))

        (:guest
         (ecase sub
           (:tiers
            (let ((tiers '((:tier :strict :sandbox :bwrap
                            :description "Default tight bwrap sandbox: unshared namespaces, private tmpfs $HOME, explicit socket/path grants.")
                           (:tier :workspace :sandbox :bwrap
                            :description "Interactive workspace bwrap sandbox: PID/UTS/IPC isolation with explicit project, GPU, and audio grants.")
                           (:tier :passthrough :sandbox :none
                            :description "Zero bwrap cage for Steam/Proton, DAWs (RT audio/MIDI), and trusted native tools; orthogonal cgroup2 + logd tracking."))))
              (emit tiers
                    (lambda ()
                      (%ctl-print-table
                       stream
                       '("TIER" "SANDBOX" "DESCRIPTION")
                       (mapcar (lambda (row)
                                 (list (%ctl-str (getf row :tier))
                                       (%ctl-str (getf row :sandbox))
                                       (getf row :description)))
                               tiers))))))
           (:list
            (%ctl-load-guests-if-needed (getf parsed-opts :dir))
            (let ((guests (list-foreign-guests)))
              (emit guests (lambda () (%ctl-print-guests-table guests stream)))))
           (:plan
            (%ctl-load-guests-if-needed (getf parsed-opts :dir))
            (let ((plan (plan-foreign-guest-launch (getf parsed-opts :name)
                                                   :extra-args (getf parsed-opts :extra-args))))
              (emit plan (lambda () (render-guest-launch-plan plan stream)))))
           (:run
            (%ctl-load-guests-if-needed (getf parsed-opts :dir))
            (multiple-value-bind (running exit-code plan)
                (launch-foreign-guest (getf parsed-opts :name)
                                      :extra-args (getf parsed-opts :extra-args)
                                      :wait t
                                      :backend backend
                                      :output stream
                                      :error *error-output*)
              (let ((res (list :guest running :exit-code exit-code :plan plan)))
                (if sexp
                    (progn
                      (%ctl-write-sexp (%ctl-to-sexp res) stream)
                      (values (%ctl-to-sexp res) (or exit-code 0)))
                    (values (%ctl-to-sexp res) (or exit-code 0))))))))

        (:auth
         (ecase sub
           (:status
            (let ((st (get-os-auth-status backend)))
              (emit st (lambda () (%ctl-print-auth-status st stream)))))
           (:login
            (let* ((password (%ctl-read-password :prompt "Password: "
                                                 :password-stdin (getf parsed-opts :password-stdin)))
                   (res (authenticate-os-user backend password :ttl (getf parsed-opts :ttl))))
              (emit res
                    (lambda ()
                      (format stream "Authenticated as ~A (uid ~D, ticket valid for ~Ds).~%"
                              (%ctl-str (getf res :user))
                              (or (getf res :uid) 0)
                              (or (getf res :remaining-seconds) 0))))))
           (:revoke
            (let ((res (revoke-os-auth backend)))
              (emit res
                    (lambda ()
                      (format stream "Revoked authentication ticket (uid ~A).~%"
                              (%ctl-str (getf res :uid)))))))))

        (:do
         (let* ((command (getf parsed-opts :exec-command))
                (working-dir (getf parsed-opts :working-dir))
                (env (getf parsed-opts :env))
                (res (handler-case
                         (exec-os-privileged backend command
                                             :working-dir working-dir
                                             :env env)
                       (os-remote-error (c)
                         (if (and (eq (os-error-type c) :auth-required)
                                  (%ctl-stdin-interactive-p))
                             (let ((pw (%ctl-read-password
                                        :prompt "Authentication required. Password: "
                                        :password-stdin nil)))
                               (authenticate-os-user backend pw)
                               (exec-os-privileged backend command
                                                   :working-dir working-dir
                                                   :env env))
                             (error c)))))
                (exit-code (or (getf res :exit-code) 0))
                (stdout (or (getf res :stdout) ""))
                (stderr (or (getf res :stderr) "")))
           (if sexp
               (progn
                 (%ctl-write-sexp (%ctl-to-sexp res) stream)
                 (values (%ctl-to-sexp res) exit-code))
               (progn
                 (when (> (length stdout) 0)
                   (write-string stdout stream))
                 (when (> (length stderr) 0)
                   (write-string stderr *error-output*))
                 (values (%ctl-to-sexp res) exit-code)))))

        (:session
         (ecase sub
           (:list
            (let ((sessions (list-os-sessions backend)))
              (emit sessions (lambda () (%ctl-print-sessions-table sessions stream)))))
           (:profiles
            (let ((info (list-os-session-profiles backend)))
              (emit info (lambda () (%ctl-print-session-profiles info stream)))))
           (:status
            (let* ((sid (getf parsed-opts :id))
                   (sess (get-os-session backend sid)))
              (if sess
                  (emit sess (lambda () (%ctl-print-session-detail sess stream)))
                  (emit nil
                        (lambda () (format stream "Session ~A not found.~%" sid))
                        1))))
           (:login
            (let* ((username (getf parsed-opts :username))
                   (password (%ctl-read-password :prompt (format nil "Password for ~A: " username)
                                                 :password-stdin (getf parsed-opts :password-stdin)))
                   (profile (getf parsed-opts :profile))
                   (sess (if profile
                             (login-os-session backend username password
                                               :seat (getf parsed-opts :seat)
                                               :vt (getf parsed-opts :vt)
                                               :command (getf parsed-opts :exec-command)
                                               :profile profile)
                             (login-os-session backend username password
                                               :seat (getf parsed-opts :seat)
                                               :vt (getf parsed-opts :vt)
                                               :command (getf parsed-opts :exec-command)))))
              (emit sess (lambda () (%ctl-print-session-detail sess stream)))))
           (:logout
            (let* ((sid (getf parsed-opts :id))
                   (res (logout-os-session backend sid)))
              (emit res
                    (lambda ()
                      (format stream "Logged out session ~A (user ~A).~%"
                              (%ctl-str (getf res :id))
                              (%ctl-str (getf res :user)))))))
           (:lock
            (let* ((sid (getf parsed-opts :id))
                   (sess (lock-os-session backend sid)))
              (emit sess
                    (lambda ()
                      (format stream "Locked session ~A (state: ~A).~%"
                              (os-session-id sess)
                              (%ctl-str (os-session-state sess)))))))
           (:unlock
            (let* ((sid (getf parsed-opts :id))
                   (password (%ctl-read-password :prompt "Password: "
                                                 :password-stdin (getf parsed-opts :password-stdin)))
                   (sess (unlock-os-session backend sid password)))
              (emit sess
                    (lambda ()
                      (format stream "Unlocked session ~A (state: ~A).~%"
                              (os-session-id sess)
                              (%ctl-str (os-session-state sess)))))))))

        (:host
         (ecase (getf parsed-opts :subcommand)
           (:status
            (let ((st (%world-rpc backend :host-status nil)))
              (emit st
                    (lambda ()
                      (format stream "Host profile:  ~A~%" (%ctl-str (getf st :profile)))
                      (format stream "Running OS:    ~A (active: ~A, known-good: ~A~@[, trial: ~A~])~%"
                              (%ctl-str (getf st :running))
                              (%ctl-str (getf st :active))
                              (%ctl-str (getf st :known-good))
                              (getf st :trial))
                      (format stream "Stock base:    ~A~@[ (format ~D)~]~%"
                              (%ctl-str (getf st :baseline-id))
                              (getf st :baseline-format))
                      (let ((tr (getf st :host-trial)))
                        (when tr
                          (format stream "Host trial:    ~A (~A, ~:[unhealthy~;healthy~], ~D/~Ds)~%"
                                  (%ctl-str (getf tr :id))
                                  (%ctl-str (getf tr :mode))
                                  (getf tr :healthy-p)
                                  (or (getf tr :elapsed-seconds) 0)
                                  (or (getf tr :required-seconds) 30))))
                      (when (getf st :notice)
                        (format stream "Notice:        ~A~%" (getf st :notice)))))))
           (:list
            (let* ((reg (or (getf parsed-opts :registry)
                            (let ((providers (ignore-errors
                                               (load-registry-providers :path *default-registries-config-path*))))
                              (when providers (registry-name (first providers))))))
                   (provider (resolve-registry-provider reg :config-path *default-registries-config-path*))
                   (ch (or (getf parsed-opts :channel) (default-registry-channel :headless-host))))
              (multiple-value-bind (entries _sig _idx)
                  (list-remote-generations provider :channel ch :require-signature t)
                (declare (ignore _sig _idx))
                (emit entries (lambda () (%ctl-print-remote-generations-table entries stream))))))
           (:pull
            (let ((pulled (%fetch-headless-host (getf parsed-opts :registry)
                                                :id (getf parsed-opts :id)
                                                :sha256 (getf parsed-opts :sha256)
                                                :channel (getf parsed-opts :channel))))
              (emit pulled
                    (lambda ()
                      (format stream "Pulled & verified ~A from ~A/~A~%"
                              (getf pulled :id) (getf pulled :registry) (getf pulled :channel))
                      (format stream "  SHA256: ~A~%  Cached: ~A~%"
                              (getf pulled :sha256) (getf pulled :bundle-path))))))
           (:stage
            (let* ((pulled (%fetch-headless-host (getf parsed-opts :registry)
                                                 :id (getf parsed-opts :id)
                                                 :sha256 (getf parsed-opts :sha256)
                                                 :channel (getf parsed-opts :channel)))
                   (res (%world-rpc backend :host-stage
                                    (list :bundle-path (getf pulled :bundle-path)
                                          :proof (getf pulled :proof)
                                          :dry-run (getf parsed-opts :dry-run)))))
              (emit res
                    (lambda ()
                      (if (getf res :dry-run)
                          (format stream "Dry-run OK: would stage ~A (~A, ~D files, sha256 ~A) replacing ~A for a 1-boot ~Ds auto-confirm trial.~%"
                                  (getf res :id) (getf res :registry)
                                  (or (getf res :file-count) 0)
                                  (subseq (or (getf res :sha256) "") 0 (min 12 (length (or (getf res :sha256) ""))))
                                  (getf res :previous) (or (getf res :confirm-seconds) 30))
                          (format stream "Staged ~A (previous: ~A, 1-boot trial).~%Reboot to boot into the trial; auto-confirms after ~Ds with 6 core services + non-loopback IP.~%"
                                  (getf res :id) (getf res :previous)
                                  (or (getf res :confirm-seconds) 30)))))))))

        (:status-display
         (let ((res (run-status-display backend
                                        :fb-path (getf parsed-opts :fb-path)
                                        :rotate (getf parsed-opts :rotate)
                                        :interval (getf parsed-opts :interval)
                                        :idle-dim-seconds (getf parsed-opts :idle-dim)
                                        :page (getf parsed-opts :page)
                                        :ansi (getf parsed-opts :ansi)
                                        :json (getf parsed-opts :json)
                                        :http-bind (getf parsed-opts :http-bind)
                                        :http-port (getf parsed-opts :http-port)
                                        :http-only (getf parsed-opts :http-only)
                                        :once (getf parsed-opts :once)
                                        :dump-ppm (getf parsed-opts :dump-ppm)
                                        :stream stream)))
           (when (and sexp res)
             (%ctl-write-sexp res stream))
           (values res 0)))

        (:greeter
         (multiple-value-bind (sess status)
             (run-greeter-session backend
                                  :input *standard-input*
                                  :output (if sexp *error-output* stream)
                                  :seat (or (getf parsed-opts :seat) "seat0")
                                  :vt (getf parsed-opts :vt)
                                  :command (getf parsed-opts :exec-command)
                                  :profile (getf parsed-opts :profile)
                                  :once-p (getf parsed-opts :once)
                                  :wait-p (getf parsed-opts :wait-p)
                                  :loop-p (getf parsed-opts :loop-p))
           (if sess
               (let ((pure (%ctl-to-sexp sess)))
                 (when sexp
                   (%ctl-write-sexp pure stream))
                 (values pure 0))
               (let ((res (list :ok nil :status status)))
                 (when sexp
                   (%ctl-write-sexp res stream))
                 (values res 1)))))

        (otherwise
         (let ((res (list :ok nil :error (format nil "Unsupported command ~S" cmd))))
           (if sexp
               (%ctl-write-sexp res stream)
               (format stream "Error: ~A~%" (getf res :error)))
           (values res 2)))))))

;;; ---------------------------------------------------------------------------
;;; Standalone CLI entrypoint (build/lilac-ctl)
;;; ---------------------------------------------------------------------------

(defun %ctl-argv0-basename (argv0)
  (when (stringp argv0)
    (let ((slash (position #\/ argv0 :from-end t)))
      (string-downcase (if slash (subseq argv0 (1+ slash)) argv0)))))

(defun %ctl-translate-power-alias (prog-name args)
  "Translate POSIX poweroff/reboot/halt/shutdown symlinks into lilac-ctl argv."
  (cond
    ((member prog-name '("poweroff" "reboot" "halt") :test #'string=)
     (if (or (member "-h" args :test #'string=)
             (member "--help" args :test #'string=))
         '("--help")
         (list "power" prog-name)))
    ((string= prog-name "shutdown")
     (cond
       ((or (member "-h" args :test #'string=)
            (member "--help" args :test #'string=))
        ;; Note: `shutdown -h now` means halt/poweroff on POSIX, while `shutdown --help` shows help.
        (if (member "--help" args :test #'string=)
            '("--help")
            '("power" "poweroff")))
       ((or (member "-r" args :test #'string=)
            (member "--reboot" args :test #'string=))
        '("power" "reboot"))
       ((member "-H" args :test #'string=)
        '("power" "halt"))
       (t
        '("power" "poweroff"))))
    (t args)))

(defun lilac-ctl-cli-main ()
  "Executable toplevel for build/lilac-ctl (also serves poweroff/reboot/halt/shutdown symlinks)."
  (sb-ext:disable-debugger)
  (handler-case
      (let* ((prog-name (%ctl-argv0-basename (first sb-ext:*posix-argv*)))
             (effective-args (%ctl-translate-power-alias prog-name (rest sb-ext:*posix-argv*)))
             (parsed (if (equal "replica" (first effective-args))
                         (sb-ext:exit :code (%replica-cli (rest effective-args)))
                         (parse-ctl-args effective-args)))
             (cmd (getf parsed :command))
             (sexp (getf parsed :sexp)))
        (cond
          ((eq cmd :help)
           (if sexp
               (%ctl-write-sexp (list :ok t :help t) *standard-output*)
               (%ctl-print-usage *standard-output*))
           (finish-output *standard-output*)
           (sb-ext:exit :code 0))
          ((eq cmd :error)
           (if sexp
               (%ctl-write-sexp (list :ok nil :error (getf parsed :error)) *error-output*)
               (format *error-output* "lilac-ctl: ~A~%Run 'lilac-ctl --help' for usage.~%"
                       (getf parsed :error)))
           (finish-output *error-output*)
           (sb-ext:exit :code 2))
          (t
           (handler-case
               (let ((backend (make-lilac-system-backend
                               :init-socket-path (getf parsed :init-sock)
                               :logd-socket-path (getf parsed :logd-sock)
                               :hostd-socket-path (getf parsed :hostd-sock))))
                 (multiple-value-bind (_result code)
                     (execute-ctl-command backend parsed :stream *standard-output*)
                   (declare (ignore _result))
                   (finish-output *standard-output*)
                   (sb-ext:exit :code (or code 0))))
             (sb-int:broken-pipe ()
               (sb-ext:exit :code 0))
             (os-backend-error (c)
               (if sexp
                   (%ctl-write-sexp
                    (list :ok nil
                          :error (list :backend (and (os-error-backend c)
                                                     (backend-name (os-error-backend c)))
                                       :operation (os-error-operation c)
                                       :type (os-error-type c)
                                       :message (os-error-message c)
                                       :restarts (os-error-restarts c)))
                    *error-output*)
                   (format *error-output* "lilac-ctl: ~A~%" c))
               (finish-output *error-output*)
               (sb-ext:exit :code 1))
             (registry-error (c)
               (if sexp
                   (%ctl-write-sexp
                    (list :ok nil
                          :error (list :type :registry-error
                                       :stage (registry-error-stage c)
                                       :message (registry-error-message c)))
                    *error-output*)
                   (format *error-output* "lilac-ctl: ~A~%" c))
               (finish-output *error-output*)
               (sb-ext:exit :code 1))
             (error (c)
               (if sexp
                   (%ctl-write-sexp (list :ok nil :error (princ-to-string c)) *error-output*)
                   (format *error-output* "lilac-ctl: ~A~%" c))
               (finish-output *error-output*)
               (sb-ext:exit :code 1))))))
    (sb-int:broken-pipe ()
      (sb-ext:exit :code 0))))
