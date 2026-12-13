(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Path C: Import-time systemd .service -> lilac-init S-expression translator
;;;
;;; Pure-Lisp INI parser and service descriptor translator. Emits pure-data
;;; service plists readable by lilac-init with *READ-EVAL* NIL, with zero
;;; dependency on the cl-init package.
;;; ---------------------------------------------------------------------------

(define-condition unit-import-error (simple-error) ()
  (:documentation "Signaled when a systemd .service unit cannot be located, parsed, translated, or written."))

(defun %ui-error (control &rest args)
  (error 'unit-import-error :format-control control :format-arguments args))

;;; ---------------------------------------------------------------------------
;;; String and filesystem helpers
;;; ---------------------------------------------------------------------------

(defun %ui-whitespace-char-p (ch)
  (or (char= ch #\Space) (char= ch #\Tab)))

(defun %ui-trim-ws (str)
  (string-trim '(#\Space #\Tab #\Return) str))

(defun %ui-strip-cr (line)
  (let ((len (length line)))
    (if (and (> len 0) (char= (char line (1- len)) #\Return))
        (subseq line 0 (1- len))
        line)))

(defun %ui-split-lines (text)
  (let ((lines nil)
        (start 0)
        (len (length text)))
    (loop while (<= start len) do
      (let ((nl (position #\Newline text :start start)))
        (cond
          (nl
           (push (%ui-strip-cr (subseq text start nl)) lines)
           (setf start (1+ nl)))
          (t
           (when (< start len)
             (push (%ui-strip-cr (subseq text start len)) lines))
           (return)))))
    (nreverse lines)))

(defun %ui-split-ws (str)
  "Split STR on ASCII whitespace (#\\Space, #\\Tab, #\\Newline, #\\Return)."
  (let ((tokens nil)
        (start nil)
        (len (length str)))
    (dotimes (i len)
      (let ((ch (char str i)))
        (if (member ch '(#\Space #\Tab #\Newline #\Return))
            (when start
              (push (subseq str start i) tokens)
              (setf start nil))
            (unless start
              (setf start i)))))
    (when start
      (push (subseq str start len) tokens))
    (nreverse tokens)))

(defun %ui-starts-with-ci-p (str prefix)
  (and (>= (length str) (length prefix))
       (string-equal str prefix :end1 (length prefix))))

(defun %ui-ends-with-ci-p (str suffix)
  (let ((slen (length str))
        (plen (length suffix)))
    (and (>= slen plen)
         (string-equal str suffix :start1 (- slen plen)))))

(defun %ui-regular-file-p (path)
  "Return T when PATH exists and is a regular file (following symlinks)."
  (handler-case
      (let ((st (sb-posix:stat path)))
        (sb-posix:s-isreg (sb-posix:stat-mode st)))
    (sb-posix:syscall-error () nil)))

(defun %ui-basename (path)
  (let* ((s (typecase path
              (pathname (namestring path))
              (string path)
              (symbol (string-downcase (symbol-name path)))
              (t (princ-to-string path))))
         (trimmed (string-right-trim "/" s))
         (slash (position #\/ trimmed :from-end t)))
    (if slash (subseq trimmed (1+ slash)) trimmed)))

(defun %ui-read-file-text (path)
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input
                          :external-format :utf-8)
        (let ((buf (make-string-output-stream)))
          (loop for line = (read-line in nil nil)
                while line
                do (write-line line buf))
          (get-output-stream-string buf)))
    ((or file-error stream-error sb-posix:syscall-error) (c)
      (%ui-error "Failed to read unit file ~A: ~A" path c))))

(defun %ui-write-text-atomic (path text)
  "Atomically write UTF-8 TEXT to PATH via a sibling temp file + fsync + rename."
  (when (or (not (stringp path)) (zerop (length path)) (find (code-char 0) path))
    (%ui-error "Invalid output path: ~S" path))
  (let ((temporary (format nil "~A.tmp.~D" path (sb-posix:getpid))))
    (handler-case
        (progn
          (ensure-directories-exist (sb-ext:parse-native-namestring path))
          (unwind-protect
               (progn
                 (with-open-file (out (sb-ext:parse-native-namestring temporary)
                                      :direction :output
                                      :if-exists :supersede
                                      :external-format :utf-8)
                   (write-string text out)
                   (finish-output out)
                   (sb-posix:fsync (sb-sys:fd-stream-fd out)))
                 (sb-posix:rename temporary path))
            (when (%exists-p temporary)
              (ignore-errors (sb-posix:unlink temporary)))))
      ((or file-error stream-error sb-posix:syscall-error) (c)
        (%ui-error "Failed to write ~A: ~A" path c)))))

;;; ---------------------------------------------------------------------------
;;; INI Parser: parse-systemd-unit
;;; ---------------------------------------------------------------------------

(defun parse-systemd-unit (text)
  "Parse a systemd INI unit string TEXT into an alist of
(SECTION-KEYWORD . LIST-OF-(KEY-STRING . VALUE-STRING)).

Supports:
- [Unit], [Service], [Install], and arbitrary [Section] headers
- # and ; comment lines and blank lines (including comments inside continuations)
- Trailing backslash (\\) line continuations
- Repeated keys preserved in order
- Systemd Key= empty-value reset semantics (clears prior entries for Key in that section)"
  (unless (stringp text)
    (%ui-error "parse-systemd-unit expected a string, got ~S" text))
  (let ((sections nil)           ; alist of (kw . reversed-entries)
        (current-section nil)
        (pending nil))           ; string-output-stream when in trailing-\ continuation
    (labels ((get-or-add-section (kw)
               (or (assoc kw sections :test #'eq)
                   (let ((cell (cons kw nil)))
                     (setf sections (nconc sections (list cell)))
                     cell)))
             (record-kv (line)
               (unless current-section
                 (%ui-error "Directive outside any [Section]: ~S" line))
               (let ((eq-pos (position #\= line)))
                 (unless eq-pos
                   (%ui-error "Malformed directive (missing '='): ~S" line))
                 (let ((key (%ui-trim-ws (subseq line 0 eq-pos)))
                       (val (%ui-trim-ws (subseq line (1+ eq-pos)))))
                   (when (zerop (length key))
                     (%ui-error "Malformed directive (empty key): ~S" line))
                   (if (zerop (length val))
                       ;; Systemd empty-value reset clears all previous entries for KEY in section
                       (setf (cdr current-section)
                             (remove key (cdr current-section) :key #'car :test #'string=))
                       (push (cons key val) (cdr current-section)))))))
      (dolist (raw-line (%ui-split-lines text))
        (let* ((trimmed (%ui-trim-ws raw-line))
               (tlen (length trimmed)))
          (cond
            ;; Inside a line continuation: skip comment lines, join everything else
            (pending
             (unless (and (> tlen 0) (or (char= (char trimmed 0) #\#)
                                         (char= (char trimmed 0) #\;)))
               (let ((rlen (length raw-line)))
                 (cond
                   ((and (> rlen 0) (char= (char raw-line (1- rlen)) #\\))
                    (write-string (subseq raw-line 0 (1- rlen)) pending)
                    (write-char #\Space pending))
                   (t
                    (write-string raw-line pending)
                    (let ((full (get-output-stream-string pending)))
                      (setf pending nil)
                      (record-kv full)))))))
            ;; Blank or comment line outside continuation
            ((or (zerop tlen)
                 (char= (char trimmed 0) #\#)
                 (char= (char trimmed 0) #\;))
             nil)
            ;; Section header [Section]
            ((and (>= tlen 2)
                  (char= (char trimmed 0) #\[)
                  (char= (char trimmed (1- tlen)) #\]))
             (let ((sec-name (%ui-trim-ws (subseq trimmed 1 (1- tlen)))))
               (when (zerop (length sec-name))
                 (%ui-error "Empty section header: ~S" raw-line))
               (setf current-section
                     (get-or-add-section (intern (string-upcase sec-name) :keyword)))))
            ;; Directive line (possibly with trailing \)
            (t
             (let ((rlen (length raw-line)))
               (if (and (> rlen 0) (char= (char raw-line (1- rlen)) #\\))
                   (progn
                     (setf pending (make-string-output-stream))
                     (write-string (subseq raw-line 0 (1- rlen)) pending)
                     (write-char #\Space pending))
                   (record-kv raw-line)))))))
      ;; Flush any dangling continuation at EOF
      (when pending
        (let ((full (get-output-stream-string pending)))
          (setf pending nil)
          (record-kv full))))
    (mapcar (lambda (cell)
              (cons (car cell) (nreverse (cdr cell))))
            sections)))

;;; ---------------------------------------------------------------------------
;;; Unit location: find-systemd-unit-file
;;; ---------------------------------------------------------------------------

(defparameter *systemd-unit-search-dirs*
  '("/etc/systemd/system/"
    "/usr/lib/systemd/system/"
    "/lib/systemd/system/")
  "Standard systemd unit directories searched by FIND-SYSTEMD-UNIT-FILE.")

(defun %ui-template-fallback-name (spec)
  "If SPEC names a template instance like foo@bar or foo@bar.service, return foo@.service."
  (let* ((base (if (%ui-ends-with-ci-p spec ".service")
                   (subseq spec 0 (- (length spec) 8))
                   spec))
         (at (position #\@ base)))
    (when (and at (< at (1- (length base))))
      (format nil "~A@.service" (subseq base 0 at)))))

(defun find-systemd-unit-file (spec)
  "Locate a systemd .service file from SPEC (an existing file path or unit name).
Searches /etc/systemd/system/, /usr/lib/systemd/system/, and /lib/systemd/system/
for SPEC and SPEC.service (plus template fallback <prefix>@.service). Returns
path string or NIL."
  (let ((s (typecase spec
             (pathname (namestring spec))
             (string spec)
             (symbol (string-downcase (symbol-name spec)))
             (t (%ui-error "Invalid unit spec: ~S" spec)))))
    (when (zerop (length s))
      (return-from find-systemd-unit-file nil))
    ;; Direct existing file path
    (when (%ui-regular-file-p s)
      (return-from find-systemd-unit-file s))
    ;; If spec looks like an explicit path with '/', don't search system dirs
    (when (find #\/ s)
      (return-from find-systemd-unit-file nil))
    (let* ((candidates (remove nil
                               (list s
                                     (unless (%ui-ends-with-ci-p s ".service")
                                       (format nil "~A.service" s))
                                     (%ui-template-fallback-name s)))))
      (dolist (dir *systemd-unit-search-dirs*)
        (dolist (cand candidates)
          (let ((full (concatenate 'string dir cand)))
            (when (%ui-regular-file-p full)
              (return-from find-systemd-unit-file full)))))
      nil)))

;;; ---------------------------------------------------------------------------
;;; Translation helpers (names, specifiers, ExecStart, durations, deps)
;;; ---------------------------------------------------------------------------

(defun %ui-slugify (raw)
  "Convert RAW unit name to a clean lowercase slug suitable for a Lisp keyword and filename."
  (let ((out (make-string-output-stream))
        (prev-dash t))
    (loop for ch across (string-downcase raw) do
      (cond
        ((or (char<= #\a ch #\z) (char<= #\0 ch #\9))
         (write-char ch out)
         (setf prev-dash nil))
        ((not prev-dash)
         (write-char #\- out)
         (setf prev-dash t))))
    (string-right-trim "-" (get-output-stream-string out))))

(defun %ui-derive-name-and-instance (name instance)
  "Return (values service-keyword effective-instance warning-or-nil)."
  (let* ((raw-str (typecase name
                    (null nil)
                    (symbol (string-downcase (symbol-name name)))
                    (pathname (%ui-basename name))
                    (string (%ui-basename name))
                    (t (%ui-error "Invalid :name ~S" name))))
         (base (when raw-str
                 (if (%ui-ends-with-ci-p raw-str ".service")
                     (subseq raw-str 0 (- (length raw-str) 8))
                     raw-str)))
         (eff-instance (and (stringp instance) (> (length instance) 0) instance))
         (warn nil)
         (slug-source nil))
    (when base
      (let ((at (position #\@ base)))
        (cond
          ((and at (= at (1- (length base))))
           ;; Template unit ending in '@', e.g. syncthing@
           (let ((prefix (subseq base 0 at)))
             (if eff-instance
                 (setf slug-source (format nil "~A-~A" prefix eff-instance))
                 (progn
                   (setf slug-source prefix
                         warn (format nil "Template unit ~A imported without :instance; %i/%I placeholders were not expanded"
                                      raw-str))))))
          ((and at (< at (1- (length base))))
           ;; Concrete instance unit like syncthing@alice
           (let ((prefix (subseq base 0 at))
                 (embedded (subseq base (1+ at))))
             (unless eff-instance
               (setf eff-instance embedded))
             (setf slug-source (format nil "~A-~A" prefix eff-instance))))
          (t
           (setf slug-source base)))))
    (if slug-source
        (let ((slug (%ui-slugify slug-source)))
          (unless (and (> (length slug) 0) (%slug-p slug))
            (%ui-error "Cannot derive a valid service slug from ~S" name))
          (values (intern (string-upcase slug) :keyword) eff-instance warn))
        (values nil eff-instance warn))))

(defun %ui-expand-specifiers (str instance)
  "Replace %i and %I with INSTANCE (and %% with %) when INSTANCE is non-NIL."
  (if (or (null instance) (not (find #\% str)))
      str
      (let ((out (make-string-output-stream))
            (len (length str))
            (i 0))
        (loop while (< i len) do
          (let ((ch (char str i)))
            (if (and (char= ch #\%) (< (1+ i) len))
                (let ((next (char str (1+ i))))
                  (case next
                    (#\% (write-char #\% out) (incf i 2))
                    ((#\i #\I) (write-string instance out) (incf i 2))
                    (otherwise
                     (write-char #\% out)
                     (write-char next out)
                     (incf i 2))))
                (progn
                  (write-char ch out)
                  (incf i)))))
        (get-output-stream-string out))))

(defun %ui-strip-exec-prefixes (raw)
  "Strip leading systemd ExecStart prefixes (-, @, +, !, !!, :).
Returns (values remainder prefixes-list)."
  (let ((i 0)
        (len (length raw))
        (prefixes nil))
    (loop while (< i len) do
      (let ((ch (char raw i)))
        (cond
          ((and (char= ch #\!) (< (1+ i) len) (char= (char raw (1+ i)) #\!))
           (push "!!" prefixes)
           (incf i 2))
          ((find ch "-@+!:")
           (push (string ch) prefixes)
           (incf i))
          (t (return)))))
    (values (%ui-trim-ws (subseq raw i)) (nreverse prefixes))))

(defun %ui-tokenize-command (str)
  "Split systemd ExecStart / Environment string respecting single quotes,
double quotes, and backslash escapes."
  (let ((tokens nil)
        (buf (make-string-output-stream))
        (in-token nil)
        (quote nil)
        (len (length str))
        (i 0))
    (flet ((flush ()
             (when in-token
               (push (get-output-stream-string buf) tokens)
               (setf buf (make-string-output-stream)
                     in-token nil))))
      (loop while (< i len) do
        (let ((ch (char str i)))
          (cond
            ((eql quote #\')
             (if (char= ch #\')
                 (setf quote nil)
                 (write-char ch buf))
             (incf i))
            ((eql quote #\")
             (cond
               ((char= ch #\")
                (setf quote nil)
                (incf i))
               ((and (char= ch #\\) (< (1+ i) len))
                (let ((next (char str (1+ i))))
                  (if (find next "\"\\$`")
                      (write-char next buf)
                      (progn (write-char #\\ buf) (write-char next buf))))
                (incf i 2))
               (t
                (write-char ch buf)
                (incf i))))
            (t
             (cond
               ((%ui-whitespace-char-p ch)
                (flush)
                (incf i))
               ((char= ch #\')
                (setf quote #\' in-token t)
                (incf i))
               ((char= ch #\")
                (setf quote #\" in-token t)
                (incf i))
               ((and (char= ch #\\) (< (1+ i) len))
                (setf in-token t)
                (write-char (char str (1+ i)) buf)
                (incf i 2))
               (t
                (setf in-token t)
                (write-char ch buf)
                (incf i)))))))
      (when quote
        (%ui-error "Unterminated quote (~C) in ~S" quote str))
      (flush))
    (nreverse tokens)))

(defun %ui-var-start-char-p (ch)
  (or (char<= #\a ch #\z) (char<= #\A ch #\Z) (char= ch #\_)))

(defun %ui-var-cont-char-p (ch)
  (or (%ui-var-start-char-p ch) (char<= #\0 ch #\9)))

(defun %ui-detect-env-vars (raw)
  "Return list of distinct $VAR / ${VAR} variable references found in RAW."
  (let ((found nil)
        (len (length raw))
        (i 0)
        (in-single nil))
    (loop while (< i len) do
      (let ((ch (char raw i)))
        (cond
          (in-single
           (when (char= ch #\')
             (setf in-single nil))
           (incf i))
          ((char= ch #\')
           (setf in-single t)
           (incf i))
          ((and (char= ch #\\) (< (1+ i) len))
           (incf i 2))
          ((char= ch #\$)
           (cond
             ;; $$ is a literal dollar sign in systemd
             ((and (< (1+ i) len) (char= (char raw (1+ i)) #\$))
              (incf i 2))
             ;; ${VAR}
             ((and (< (+ i 2) len) (char= (char raw (1+ i)) #\{))
              (let ((close (position #\} raw :start (+ i 2))))
                (if (and close (> close (+ i 2))
                         (%ui-var-start-char-p (char raw (+ i 2)))
                         (every #'%ui-var-cont-char-p (subseq raw (+ i 3) close)))
                    (let ((tok (subseq raw i (1+ close))))
                      (pushnew tok found :test #'string=)
                      (setf i (1+ close)))
                    (incf i))))
             ;; $VAR
             ((and (< (1+ i) len) (%ui-var-start-char-p (char raw (1+ i))))
              (let ((j (+ i 2)))
                (loop while (and (< j len) (%ui-var-cont-char-p (char raw j)))
                      do (incf j))
                (let ((tok (subseq raw i j)))
                  (pushnew tok found :test #'string=)
                  (setf i j))))
             (t (incf i))))
          (t (incf i)))))
    (nreverse found)))

(defun %ui-resolve-binary (cmd)
  "If CMD has no '/', check /usr/bin, /usr/sbin, /bin on disk.
Returns (values resolved-string resolved-p)."
  (if (or (null cmd) (find #\/ cmd))
      (values cmd nil)
      (dolist (dir '("/usr/bin/" "/usr/sbin/" "/bin/") (values cmd nil))
        (let ((cand (concatenate 'string dir cmd)))
          (when (%ui-regular-file-p cand)
            (return-from %ui-resolve-binary (values cand t)))))))

(defun %ui-parse-decimal (str)
  "Safely parse a non-negative integer or decimal string without READ."
  (when (and (stringp str) (> (length str) 0))
    (let ((dot (position #\. str)))
      (cond
        ((null dot)
         (handler-case
             (let ((n (parse-integer str :junk-allowed nil)))
               (when (>= n 0) n))
           (error () nil)))
        ((position #\. str :start (1+ dot))
         nil)
        (t
         (let* ((w-s (subseq str 0 dot))
                (f-s (subseq str (1+ dot)))
                (w (if (zerop (length w-s))
                       0
                       (handler-case (parse-integer w-s :junk-allowed nil) (error () nil))))
                (f (if (zerop (length f-s))
                       0
                       (handler-case (parse-integer f-s :junk-allowed nil) (error () nil)))))
           (when (and w f (>= w 0) (>= f 0)
                      (or (> (length w-s) 0) (> (length f-s) 0)))
             (+ (float w 1.0)
                (/ (float f 1.0) (expt 10.0 (length f-s)))))))))))

(defun %ui-parse-duration-seconds (text)
  "Parse a systemd time span (e.g. \"1\", \"5s\", \"500ms\", \"1min\", \"1min 30s\")
into seconds (integer when exact whole seconds, float otherwise), or NIL if invalid."
  (let ((parts (%ui-split-ws text)))
    (when (null parts)
      (return-from %ui-parse-duration-seconds nil))
    (let ((total 0)
          (any-float nil))
      (dolist (part parts)
        (let* ((len (length part))
               (split (or (position-if-not (lambda (ch) (or (digit-char-p ch) (char= ch #\.)))
                                           part)
                          len))
               (num-str (subseq part 0 split))
               (unit (string-downcase (subseq part split)))
               (num (%ui-parse-decimal num-str)))
          (unless num
            (return-from %ui-parse-duration-seconds nil))
          (when (floatp num)
            (setf any-float t))
          (let ((mult (cond
                        ((member unit '("" "s" "sec" "second" "seconds") :test #'string=) 1)
                        ((member unit '("ms" "msec") :test #'string=)
                         (setf any-float t) 0.001)
                        ((member unit '("us" "usec") :test #'string=)
                         (setf any-float t) 0.000001)
                        ((member unit '("m" "min" "minute" "minutes") :test #'string=) 60)
                        ((member unit '("h" "hr" "hour" "hours") :test #'string=) 3600)
                        ((member unit '("d" "day" "days") :test #'string=) 86400)
                        (t (return-from %ui-parse-duration-seconds nil)))))
            (incf total (* num mult)))))
      (if any-float
          (float total 1.0)
          total))))

(defun %ui-truthy-p (val)
  (and (stringp val)
       (member (string-downcase (%ui-trim-ws val))
               '("yes" "true" "1" "on")
               :test #'string=)))

;;; ---------------------------------------------------------------------------
;;; Directive classification tables
;;; ---------------------------------------------------------------------------

(defparameter *ui-network-targets*
  '("network.target" "network-online.target" "network-pre.target"))

(defparameter *ui-milestone-targets*
  '("local-fs.target" "local-fs-pre.target"
    "basic.target" "multi-user.target" "sysinit.target"
    "remote-fs.target" "remote-fs-pre.target"
    "sockets.target" "timers.target" "paths.target"
    "graphical.target" "nss-lookup.target" "nss-user-lookup.target"
    "time-sync.target" "time-set.target" "syslog.target"
    "shutdown.target" "default.target" "cryptsetup.target"
    "swap.target" "slices.target" "machines.target"))

(defparameter *ui-filtered-network-units*
  '("networkmanager.service" "networkmanager-wait-online.service"))

(defparameter *ui-silent-metadata-keys*
  '("Documentation" "WantedBy" "RequiredBy" "Alias" "Before"
    "KillMode" "KillSignal" "TimeoutStartSec" "TimeoutStopSec"
    "NotifyAccess" "SendSIGKILL" "StandardOutput" "StandardError"
    "SyslogIdentifier"))

(defparameter *ui-silent-unit-keys*
  '("Documentation" "Before" "StartLimitIntervalSec" "StartLimitBurst"
    "StartLimitInterval" "DefaultDependencies" "Conflicts" "PartOf"
    "BindsTo" "RefuseManualStart" "RefuseManualStop"))

(defparameter *ui-silent-install-keys*
  '("WantedBy" "RequiredBy" "Alias" "Also" "DefaultInstance"))

(defparameter *ui-hardening-keys*
  '("ProtectSystem" "ProtectHome" "PrivateTmp" "PrivateDevices" "PrivateNetwork"
    "NoNewPrivileges" "CapabilityBoundingSet" "AmbientCapabilities"
    "SystemCallFilter" "SystemCallErrorNumber" "SystemCallArchitectures"
    "DevicePolicy" "DeviceAllow"
    "RestrictNamespaces" "RestrictRealtime" "RestrictAddressFamilies" "RestrictSUIDSGID"
    "LockPersonality" "MemoryDenyWriteExecute"
    "ProtectKernelTunables" "ProtectKernelModules" "ProtectKernelLogs"
    "ProtectControlGroups" "ProtectClock" "ProtectHostname"
    "ProtectProc" "ProcSubset" "IPAddressDeny" "IPAddressAllow"
    "UMask" "LimitNPROC" "LimitNOFILE"
    "ReadWritePaths" "ReadOnlyPaths" "InaccessiblePaths"
    "StateDirectoryMode" "RuntimeDirectoryMode" "CacheDirectoryMode"
    "ConfigurationDirectoryMode" "LogsDirectoryMode"
    "RemoveIPC" "PrivateIPC" "PrivatePIDs" "PrivateUsers"
    "NoExecPaths" "ExecPaths" "BindPaths" "BindReadOnlyPaths"
    "KeyringMode" "MountAPIVFS" "TemporaryFileSystem"))

(defparameter *ui-actionable-service-warnings*
  '(("EnvironmentFile"        . "EnvironmentFile=~A is not loaded automatically by lilac-init; inline variables into :env or wrap startup")
    ("ExecStartPre"           . "ExecStartPre=~A is not executed by lilac-init; run setup before start or wrap :command")
    ("ExecStartPost"          . "ExecStartPost=~A is not executed by lilac-init")
    ("ExecReload"             . "ExecReload=~A is not modeled by lilac-init (use restart or signal the process)")
    ("ExecStop"               . "ExecStop=~A is not executed by lilac-init (services stop via SIGTERM/cgroup)")
    ("ExecStopPost"           . "ExecStopPost=~A is not executed by lilac-init; handle post-stop cleanup separately")
    ("DynamicUser"            . "DynamicUser=~A is not provisioned by lilac-init; create a static user or set :user/:group")
    ("RuntimeDirectory"       . "RuntimeDirectory=~A is not auto-created; ensure /run/~A exists with proper ownership")
    ("StateDirectory"         . "StateDirectory=~A is not auto-created; ensure /var/lib/~A exists with proper ownership")
    ("CacheDirectory"         . "CacheDirectory=~A is not auto-created; ensure /var/cache/~A exists with proper ownership")
    ("ConfigurationDirectory" . "ConfigurationDirectory=~A is not auto-created; ensure /etc/~A exists with proper ownership")
    ("PIDFile"                . "PIDFile=~A is ignored by lilac-init (supervises foreground PID directly)")
    ("Sockets"                . "Sockets=~A (systemd socket activation) is not supported by lilac-init")
    ("FileDescriptorName"     . "FileDescriptorName=~A (systemd socket activation FD name) is not supported by lilac-init")))

(defun %ui-map-dependency-list (entries key-name self-kw add-note-fn)
  "Map After=/Wants=/Requires= entries into a deduplicated list of service keywords."
  (let ((result nil))
    (dolist (pair entries)
      (when (string= (car pair) key-name)
        (dolist (tok (%ui-split-ws (cdr pair)))
          (let ((low (string-downcase tok)))
            (cond
              ((member low *ui-network-targets* :test #'string=)
               (unless (or (eq self-kw :lilac-hostd)
                           (member :lilac-hostd result :test #'eq))
                 (push :lilac-hostd result)))
              ((member low *ui-milestone-targets* :test #'string=)
               ;; Silently drop pure systemd milestone targets
               nil)
              ((%ui-starts-with-ci-p low "systemd-")
               (funcall add-note-fn
                        (format nil "Omitted systemd-internal unit ~A from ~A=" tok key-name)))
              ((member low *ui-filtered-network-units* :test #'string=)
               (funcall add-note-fn
                        (format nil "Omitted ~A from ~A= (networking handled by :lilac-hostd)" tok key-name)))
              ((%ui-ends-with-ci-p low ".service")
               (multiple-value-bind (dep-kw _inst _warn)
                   (%ui-derive-name-and-instance tok nil)
                 (declare (ignore _inst _warn))
                 (when (and dep-kw
                            (not (eq dep-kw self-kw))
                            (not (member dep-kw result :test #'eq)))
                   (push dep-kw result))))
              ((%ui-ends-with-ci-p low ".target")
               (funcall add-note-fn
                        (format nil "Omitted systemd target ~A from ~A=" tok key-name)))
              (t
               (funcall add-note-fn
                        (format nil "Omitted non-service unit ~A from ~A=" tok key-name))))))))
    (nreverse result)))

;;; ---------------------------------------------------------------------------
;;; Translator: translate-systemd-unit
;;; ---------------------------------------------------------------------------

(defun %ui-read-env-file (raw-path)
  "Best-effort read of a systemd EnvironmentFile= (strips leading '-' optional marker).
Returns list of (KEY . VAL) pairs or NIL if absent/unreadable."
  (let* ((opt-p (and (> (length raw-path) 0) (char= (char raw-path 0) #\-)))
         (path (if opt-p (subseq raw-path 1) raw-path))
         (pairs nil))
    (when (%ui-regular-file-p path)
      (handler-case
          (with-open-file (in path :direction :input :external-format :utf-8)
            (loop for line = (read-line in nil nil)
                  while line do
                    (let ((trimmed (%ui-trim-ws line)))
                      (when (and (> (length trimmed) 0)
                                 (not (char= (char trimmed 0) #\#))
                                 (not (char= (char trimmed 0) #\;)))
                        (let ((eq-pos (position #\= trimmed)))
                          (when (and eq-pos (> eq-pos 0))
                            (let* ((k (%ui-trim-ws (subseq trimmed 0 eq-pos)))
                                   (v (%ui-trim-ws (subseq trimmed (1+ eq-pos)))))
                              (when (and (>= (length v) 2)
                                         (or (and (char= (char v 0) #\") (char= (char v (1- (length v))) #\"))
                                             (and (char= (char v 0) #\') (char= (char v (1- (length v))) #\'))))
                                (setf v (subseq v 1 (1- (length v)))))
                              (push (cons k v) pairs))))))))
        (error () nil)))
    (nreverse pairs)))

(defun %ui-expand-exec-argv (argv env-table)
  "Expand systemd $VAR (word-splitting, empty -> 0 words) and ${VAR} (single-word) in ARGV
using known bindings from ENV-TABLE. Returns (VALUES new-argv expanded-names unresolved-refs)."
  (let ((out nil)
        (expanded nil)
        (unresolved nil))
    (flet ((var-char-p (c)
             (or (char<= #\A c #\Z) (char<= #\a c #\z)
                 (char<= #\0 c #\9) (char= c #\_))))
      (dolist (tok argv)
        (let ((n (length tok)))
          (cond
            ;; Exact unbraced $VAR token -> systemd splits value into 0..N words
            ((and (>= n 2)
                  (char= (char tok 0) #\$)
                  (loop for i from 1 below n always (var-char-p (char tok i))))
             (let ((vname (subseq tok 1)))
               (multiple-value-bind (val present) (gethash vname env-table)
                 (if present
                     (progn
                       (pushnew tok expanded :test #'string=)
                       (dolist (w (%ui-tokenize-command val))
                         (push w out)))
                     (progn
                       (pushnew tok unresolved :test #'string=)
                       (push tok out))))))
            ;; Inline ${VAR} expansion inside token
            ((search "${" tok)
             (let ((s (make-string-output-stream))
                   (i 0))
               (loop while (< i n) do
                 (if (and (< (1+ i) n)
                          (char= (char tok i) #\$)
                          (char= (char tok (1+ i)) #\{))
                     (let ((close (position #\} tok :start (+ i 2))))
                       (if close
                           (let* ((vname (subseq tok (+ i 2) close))
                                  (ref (subseq tok i (1+ close))))
                             (multiple-value-bind (val present) (gethash vname env-table)
                               (if present
                                   (progn
                                     (pushnew ref expanded :test #'string=)
                                     (write-string val s))
                                   (progn
                                     (pushnew ref unresolved :test #'string=)
                                     (write-string ref s))))
                             (setf i (1+ close)))
                           (progn (write-char (char tok i) s) (incf i))))
                     (progn (write-char (char tok i) s) (incf i))))
               (push (get-output-stream-string s) out)))
            (t
             ;; Check for any remaining embedded $VAR
             (dolist (r (%ui-detect-env-vars tok))
               (pushnew r unresolved :test #'string=))
             (push tok out))))))
    (values (nreverse out) (nreverse expanded) (nreverse unresolved))))

(defun translate-systemd-unit (unit-alist &key name instance (autostart nil) (resolve-command-p t))
  "Translate a parsed systemd UNIT-ALIST into a lilac-init pure-data service plist.
Returns (values service-plist warnings-list notes-list)."
  (unless (listp unit-alist)
    (%ui-error "translate-systemd-unit expected an alist, got ~S" unit-alist))
  (let ((warnings nil)
        (notes nil))
    (flet ((add-warning (msg)
             (unless (member msg warnings :test #'string=)
               (push msg warnings)))
           (add-note (msg)
             (unless (member msg notes :test #'string=)
               (push msg notes))))
      ;; Derive service keyword and effective template instance
      (multiple-value-bind (svc-kw eff-instance name-warn)
          (%ui-derive-name-and-instance name instance)
        (when name-warn
          (add-warning name-warn))
        ;; Expand %i / %I across all section values when eff-instance is present
        (let* ((expanded
                 (mapcar (lambda (sec)
                           (cons (car sec)
                                 (mapcar (lambda (kv)
                                           (cons (car kv)
                                                 (%ui-expand-specifiers (cdr kv) eff-instance)))
                                         (cdr sec))))
                         unit-alist))
               (unit-sec (cdr (assoc :unit expanded :test #'eq)))
               (svc-sec  (cdr (assoc :service expanded :test #'eq)))
               (inst-sec (cdr (assoc :install expanded :test #'eq))))
          (declare (ignore inst-sec))
          (labels ((last-val (entries key)
                     (let ((found nil))
                       (dolist (kv entries found)
                         (when (string= (car kv) key)
                           (setf found (cdr kv))))))
                   (all-vals (entries key)
                     (loop for kv in entries
                           when (string= (car kv) key)
                             collect (cdr kv))))
            ;; 1. ExecStart= -> :command
            (let ((exec-starts (all-vals svc-sec "ExecStart")))
              (unless exec-starts
                (%ui-error "Unit ~@[~A ~]has no ExecStart= directive" (or name svc-kw)))
              (when (> (length exec-starts) 1)
                (add-warning (format nil "Unit defines ~D ExecStart= directives; only the first is mapped to :command"
                                     (length exec-starts))))
              (multiple-value-bind (clean-exec prefixes)
                  (%ui-strip-exec-prefixes (first exec-starts))
                (when (or (member "+" prefixes :test #'string=)
                          (member "!" prefixes :test #'string=)
                          (member "!!" prefixes :test #'string=))
                  (add-warning (format nil "ExecStart uses systemd privilege prefix (~{~A~^, ~}) which is not enforced by lilac-init; review :user/:group and privileges"
                                       (remove-if-not (lambda (p) (member p '("+" "!" "!!") :test #'string=))
                                                      prefixes))))
                (when (member "@" prefixes :test #'string=)
                  (add-warning "ExecStart uses '@' custom argv[0] prefix which is not supported by lilac-init and was stripped"))
                (when (member "-" prefixes :test #'string=)
                  (add-note "Stripped '-' ignore-exit-status prefix from ExecStart"))
                (when (member ":" prefixes :test #'string=)
                  (add-note "Stripped ':' no-env-expansion prefix from ExecStart"))
                ;; Collect Environment= and readable EnvironmentFile= bindings before expanding ExecStart
                (let ((env-list nil)
                      (env-table (make-hash-table :test #'equal)))
                  (dolist (env-line (all-vals svc-sec "Environment"))
                    (dolist (tok (%ui-tokenize-command env-line))
                      (let ((eq-pos (position #\= tok)))
                        (if eq-pos
                            (progn
                              (push tok env-list)
                              (setf (gethash (subseq tok 0 eq-pos) env-table)
                                    (subseq tok (1+ eq-pos))))
                            (add-warning (format nil "Ignored malformed Environment= token ~S (missing '=')" tok))))))
                  (setf env-list (nreverse env-list))
                  (dolist (ef (all-vals svc-sec "EnvironmentFile"))
                    (dolist (pair (%ui-read-env-file ef))
                      (setf (gethash (car pair) env-table) (cdr pair))))
                  (let ((argv (%ui-tokenize-command clean-exec)))
                    (unless (member ":" prefixes :test #'string=)
                      (multiple-value-bind (new-argv expanded-refs unresolved-refs)
                          (%ui-expand-exec-argv argv env-table)
                        (setf argv new-argv)
                        (when expanded-refs
                          (add-note (format nil "Expanded ExecStart variable(s) (~{~A~^, ~}) from unit environment"
                                            expanded-refs)))
                        (when unresolved-refs
                          (add-warning
                           (format nil "ExecStart references unresolved environment variable(s) (~{~A~^, ~}); lilac-init runs :command directly without a shell or variable expansion — substitute concrete values or wrap with /bin/sh -c"
                                   unresolved-refs)))))
                    (when (null argv)
                      (%ui-error "ExecStart= produced an empty command"))
                    ;; Resolve bare binary if requested
                    (when (and resolve-command-p (not (find #\/ (first argv))))
                      (multiple-value-bind (resolved found-p) (%ui-resolve-binary (first argv))
                        (if found-p
                            (progn
                              (add-note (format nil "Resolved bare command ~S -> ~S" (first argv) resolved))
                              (setf (first argv) resolved))
                            (add-note (format nil "Bare command ~S not found in /usr/bin, /usr/sbin, or /bin; left unresolved"
                                              (first argv))))))
                    ;; Fallback service name from binary basename if :name was omitted
                    (unless svc-kw
                      (multiple-value-bind (derived _i _w)
                          (%ui-derive-name-and-instance (%ui-basename (first argv)) eff-instance)
                        (declare (ignore _i _w))
                        (setf svc-kw derived)))
                    (unless svc-kw
                      (%ui-error "Could not derive service :name"))

                    ;; 2. Description, User, Group, WorkingDirectory
                    (let* ((description (last-val unit-sec "Description"))
                           (user (last-val svc-sec "User"))
                           (group (last-val svc-sec "Group"))
                           (raw-workdir (last-val svc-sec "WorkingDirectory"))
                           (working-dir (when raw-workdir
                                          (if (and (> (length raw-workdir) 1)
                                                   (char= (char raw-workdir 0) #\-))
                                              (progn
                                                (add-note "Stripped optional '-' prefix from WorkingDirectory")
                                                (subseq raw-workdir 1))
                                              raw-workdir))))

                    ;; 3. Type=, BusName=, RemainAfterExit=, Restart=, RestartSec=
                    (let* ((raw-type (last-val svc-sec "Type"))
                           (type-low (if raw-type (string-downcase raw-type) "simple"))
                           (bus-name (last-val svc-sec "BusName"))
                           (remain-after-exit (last-val svc-sec "RemainAfterExit"))
                           (raw-restart (last-val svc-sec "Restart"))
                           (raw-restart-sec (last-val svc-sec "RestartSec"))
                           (readiness :immediate)
                           (restart-policy nil)
                           (backoff-seconds nil))
                      ;; Type= mapping
                      (cond
                        ((member type-low '("simple" "exec") :test #'string=)
                         (setf readiness :immediate))
                        ((member type-low '("notify" "notify-reload") :test #'string=)
                         (setf readiness :immediate)
                         (add-warning (format nil "Type=~A uses systemd sd_notify; mapped to :readiness :immediate (switch to (:path \"...\") or :notify-fd if readiness gating is required)"
                                              raw-type)))
                        ((string= type-low "forking")
                         (setf readiness :immediate)
                         (add-warning "Type=forking is not supported (lilac-init supervises foreground processes); pass a foreground/no-daemonize flag in :command"))
                        ((string= type-low "oneshot")
                         (setf readiness :immediate
                               restart-policy :never)
                         (when (%ui-truthy-p remain-after-exit)
                           (add-warning "Type=oneshot with RemainAfterExit=yes is not modeled by lilac-init; service will transition to stopped after exit")))
                        ((string= type-low "dbus")
                         (setf readiness :immediate)
                         (add-warning (if bus-name
                                          (format nil "Type=dbus (BusName=~A) mapped to :readiness :immediate; ensure a D-Bus daemon is running and ordered before this service"
                                                  bus-name)
                                          "Type=dbus mapped to :readiness :immediate; ensure a D-Bus daemon is running and ordered before this service")))
                        (t
                         (setf readiness :immediate)
                         (add-warning (format nil "Unsupported Type=~A; mapped to :readiness :immediate" raw-type))))

                      (when (and bus-name (not (string= type-low "dbus")))
                        (add-warning (format nil "BusName=~A specified without Type=dbus; ensure D-Bus ordering manually" bus-name)))

                      ;; Restart= mapping
                      (when raw-restart
                        (let ((rlow (string-downcase raw-restart)))
                          (cond
                            ((string= rlow "always")
                             (setf restart-policy :always))
                            ((member rlow '("on-failure" "on-abnormal" "on-abort" "on-watchdog") :test #'string=)
                             (setf restart-policy :on-failure))
                            ((string= rlow "no")
                             (setf restart-policy :never))
                            (t
                             (setf restart-policy :on-failure)
                             (add-warning (format nil "Restart=~A has no exact lilac-init equivalent; mapped to :on-failure" raw-restart))))))
                      (unless restart-policy
                        (setf restart-policy :on-failure))

                      ;; RestartSec= mapping
                      (when raw-restart-sec
                        (let ((secs (%ui-parse-duration-seconds raw-restart-sec)))
                          (if secs
                              (setf backoff-seconds secs)
                              (add-warning (format nil "Could not parse RestartSec=~A; omitted :backoff-seconds"
                                                   raw-restart-sec)))))

                      ;; 4. Dependencies: After=, Wants=, Requires=
                      (let ((after-deps (%ui-map-dependency-list unit-sec "After" svc-kw #'add-note))
                            (wants-deps (%ui-map-dependency-list unit-sec "Wants" svc-kw #'add-note))
                            (req-deps   (%ui-map-dependency-list unit-sec "Requires" svc-kw #'add-note)))

                        ;; 5. Audit remaining [Unit] and [Service] keys for high-signal warnings
                        (dolist (kv unit-sec)
                          (let ((k (car kv)))
                            (cond
                              ((member k '("Description" "After" "Wants" "Requires") :test #'string=)
                               nil)
                              ((member k *ui-silent-unit-keys* :test #'string=)
                               nil)
                              ((or (%ui-starts-with-ci-p k "Condition")
                                   (%ui-starts-with-ci-p k "Assert"))
                               (add-note (format nil "Ignored systemd [Unit] condition ~A=~A" k (cdr kv))))
                              (t
                               (add-note (format nil "Ignored [Unit] directive ~A=~A" k (cdr kv)))))))

                        (let ((hardening-count 0)
                              (hardening-keys nil))
                          (dolist (kv svc-sec)
                            (let ((k (car kv))
                                  (v (cdr kv)))
                              (cond
                                ((member k '("ExecStart" "Type" "BusName" "User" "Group"
                                             "WorkingDirectory" "Environment" "Restart"
                                             "RestartSec" "RemainAfterExit")
                                         :test #'string=)
                                 nil)
                                ((member k *ui-silent-metadata-keys* :test #'string=)
                                 nil)
                                ((member k *ui-hardening-keys* :test #'string=)
                                 (incf hardening-count)
                                 (unless (member k hardening-keys :test #'string=)
                                   (push k hardening-keys)))
                                ((assoc k *ui-actionable-service-warnings* :test #'string=)
                                 (let ((fmt (cdr (assoc k *ui-actionable-service-warnings* :test #'string=))))
                                   (if (member k '("RuntimeDirectory" "StateDirectory"
                                                   "CacheDirectory" "ConfigurationDirectory")
                                               :test #'string=)
                                       (add-warning (format nil fmt v v))
                                       (add-warning (format nil fmt v)))))
                                (t
                                 (add-warning (format nil "Unsupported [Service] directive ~A=~A; review manually"
                                                      k v))))))
                          (when (> hardening-count 0)
                            (let* ((ordered-keys (nreverse hardening-keys))
                                   (sample (subseq ordered-keys 0 (min 5 (length ordered-keys))))
                                   (extra (- (length ordered-keys) (length sample))))
                              (add-warning
                               (format nil "Ignored ~D systemd sandboxing/hardening directive~:P (not enforced by lilac-init): ~{~A~^, ~}~@[ (+~D more)~]"
                                       hardening-count
                                       sample
                                       (when (> extra 0) extra))))))

                        ;; 6. Build pure-data service plist
                        (let ((plist (list :name svc-kw)))
                          (flet ((append-prop (k v)
                                   (setf plist (nconc plist (list k v)))))
                            (when (and description (> (length description) 0))
                              (append-prop :description description))
                            (append-prop :command argv)
                            (append-prop :autostart (and autostart t))
                            (append-prop :restart-policy restart-policy)
                            (when backoff-seconds
                              (append-prop :backoff-seconds backoff-seconds))
                            (append-prop :readiness readiness)
                            (when (and user (> (length user) 0))
                              (append-prop :user user))
                            (when (and group (> (length group) 0))
                              (append-prop :group group))
                            (when (and working-dir (> (length working-dir) 0))
                              (append-prop :working-dir working-dir))
                            (when env-list
                              (append-prop :env env-list))
                            (when req-deps
                              (append-prop :dependencies req-deps))
                            (when wants-deps
                              (append-prop :wants wants-deps))
                            (when after-deps
                              (append-prop :after after-deps)))
                          (values plist (nreverse warnings) (nreverse notes))))))))))))))))

;;; ---------------------------------------------------------------------------
;;; Renderer: render-imported-service-lisp
;;; ---------------------------------------------------------------------------

(defun %ui-write-comment-lines (stream prefix text)
  (dolist (line (%ui-split-lines text))
    (format stream "; ~A~A~%" prefix line)))

(defun render-imported-service-lisp (service-plist &key source-path warnings notes)
  "Render SERVICE-PLIST into a readable, comment-annotated .lisp drop-in file
loadable by lilac-init with *READ-EVAL* NIL."
  (with-output-to-string (out)
    (format out ";;; Imported from ~A~%" (or source-path "<inline systemd unit>"))
    (format out ";;; Generated by lilac-ctl import-unit (pure data, *read-eval* safe).~%")
    (when warnings
      (format out ";~%")
      (dolist (w warnings)
        (%ui-write-comment-lines out "WARNING: " w)))
    (when notes
      (format out ";~%")
      (dolist (n notes)
        (%ui-write-comment-lines out "NOTE: " n)))
    (terpri out)
    (with-standard-io-syntax
      (let ((*print-pretty* nil)
            (*print-readably* nil)
            (*print-circle* nil)
            (*print-gensym* nil)
            (*print-case* :downcase)
            (*package* (find-package :cl-lblm)))
        (write-char #\( out)
        (loop for (k v) on service-plist by #'cddr
              for first-p = t then nil
              do (unless first-p
                   (terpri out)
                   (write-char #\Space out))
                 (format out "~S ~S" k v))
        (write-string ")" out)
        (terpri out)))))

;;; ---------------------------------------------------------------------------
;;; End-to-end importer: import-systemd-unit
;;; ---------------------------------------------------------------------------

(defun import-systemd-unit (unit-spec &key name instance autostart write out-path
                                           (dropin-dir "/etc/lilac/services.d"))
  "Locate, parse, translate, and render UNIT-SPEC (file path or unit name).
When WRITE or OUT-PATH is non-NIL, validates target slug safety and atomically
writes the rendered .lisp drop-in file. Returns a structured result plist."
  (let ((source-path (find-systemd-unit-file unit-spec)))
    (unless source-path
      (%ui-error "Systemd unit not found: ~A" unit-spec))
    (when (and name (stringp name)
               (or (find #\/ name) (search ".." name) (find (code-char 0) name)))
      (%ui-error "Refusing unsafe service :name ~S" name))
    ;; If :name is omitted, prefer unit-spec (so e.g. "syncthing@alice.service"
    ;; keeps its instance even when resolved to /usr/lib/systemd/system/syncthing@.service)
    (let* ((effective-name (or name unit-spec source-path))
           (raw-text (%ui-read-file-text source-path))
           (parsed (parse-systemd-unit raw-text)))
      (multiple-value-bind (service-plist warnings notes)
          (translate-systemd-unit parsed
                                  :name effective-name
                                  :instance instance
                                  :autostart autostart)
        (let* ((svc-name (getf service-plist :name))
               (slug (string-downcase (symbol-name svc-name)))
               (rendered (render-imported-service-lisp service-plist
                                                       :source-path source-path
                                                       :warnings warnings
                                                       :notes notes))
               (written-path nil))
          (when (or write out-path)
            (unless (%slug-p slug)
              (%ui-error "Refusing to write unsafe service slug ~S" slug))
            (let ((target (if out-path
                              (typecase out-path
                                (pathname (namestring out-path))
                                (string out-path)
                                (t (%ui-error "Invalid :out-path ~S" out-path)))
                              (format nil "~A/~A.lisp"
                                      (string-right-trim "/" (namestring dropin-dir))
                                      slug))))
              (%ui-write-text-atomic target rendered)
              (setf written-path target)))
          (list :ok t
                :name svc-name
                :source source-path
                :written written-path
                :service service-plist
                :warnings warnings
                :notes notes
                :rendered rendered))))))
