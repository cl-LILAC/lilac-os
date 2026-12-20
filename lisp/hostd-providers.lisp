(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Consolidated Host Daemon — Pluggable Provider Framework & Linux Network
;;;
;;; Providers isolate privileged Linux subsystem operations behind clean CLOS
;;; protocols so lilac-hostd stays modular (network today; storage/audio/
;;; bluetooth/input later) and pure parsers remain directly unit-testable.
;;; ---------------------------------------------------------------------------

;;; ---------------------------------------------------------------------------
;;; Base Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass host-provider ()
  ((name   :initarg :name   :reader provider-name)
   (domain :initarg :domain :reader provider-domain :initform :generic))
  (:documentation "Base class for pluggable privileged domain providers inside lilac-hostd."))

(defgeneric provider-capabilities (provider)
  (:documentation "Return a list of capability keywords provided by PROVIDER.")
  (:method ((provider host-provider)) nil))

(defgeneric provider-start (provider)
  (:documentation "Initialize PROVIDER during lilac-hostd startup. Must be best-effort safe.")
  (:method ((provider host-provider)) t))

(defgeneric provider-stop (provider)
  (:documentation "Cleanly stop PROVIDER during lilac-hostd shutdown.")
  (:method ((provider host-provider)) t))

(defgeneric provider-health (provider)
  (:documentation "Return a health plist (:HEALTHY-P bool :DETAILS plist-or-nil).")
  (:method ((provider host-provider))
    (list :healthy-p t :details nil)))

;;; ---------------------------------------------------------------------------
;;; Network Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass network-provider (host-provider)
  ()
  (:default-initargs :domain :network)
  (:documentation "Abstract host provider for network links, routes, DNS, and DHCP."))

(defun %provider-unsupported (provider op)
  (error "Provider ~S (~S) does not implement ~S"
         (provider-name provider) (provider-domain provider) op))

(defgeneric provider-list-links (provider)
  (:documentation "Return a list of OS-NETWORK-LINK objects sorted by interface name.")
  (:method ((provider network-provider))
    (%provider-unsupported provider :provider-list-links)))

(defgeneric provider-list-routes (provider)
  (:documentation "Return a list of OS-NETWORK-ROUTE objects.")
  (:method ((provider network-provider))
    (%provider-unsupported provider :provider-list-routes)))

(defgeneric provider-get-dns (provider)
  (:documentation "Return an OS-DNS-CONFIG object describing active resolver settings.")
  (:method ((provider network-provider))
    (%provider-unsupported provider :provider-get-dns)))

(defgeneric provider-link-up (provider name)
  (:documentation "Bring network interface NAME administratively up and return OS-NETWORK-LINK.")
  (:method ((provider network-provider) name)
    (declare (ignore name))
    (%provider-unsupported provider :provider-link-up)))

(defgeneric provider-link-down (provider name)
  (:documentation "Bring network interface NAME administratively down and return OS-NETWORK-LINK.")
  (:method ((provider network-provider) name)
    (declare (ignore name))
    (%provider-unsupported provider :provider-link-down)))

(defgeneric provider-run-dhcp (provider name)
  (:documentation "Acquire a DHCP lease on interface NAME and return a summary plist.")
  (:method ((provider network-provider) name)
    (declare (ignore name))
    (%provider-unsupported provider :provider-run-dhcp)))

(defgeneric provider-set-dns (provider nameservers &key search-domains)
  (:documentation "Configure resolver NAMESERVERS and optional SEARCH-DOMAINS, returning OS-DNS-CONFIG.")
  (:method ((provider network-provider) nameservers &key search-domains)
    (declare (ignore nameservers search-domains))
    (%provider-unsupported provider :provider-set-dns)))

;;; ---------------------------------------------------------------------------
;;; Strict Input Validation (zero shell / zero path traversal)
;;; ---------------------------------------------------------------------------

(defun %ascii-alnum-p (ch)
  (let ((code (char-code ch)))
    (or (<= (char-code #\A) code (char-code #\Z))
        (<= (char-code #\a) code (char-code #\z))
        (<= (char-code #\0) code (char-code #\9)))))

(defun %iface-char-p (ch)
  (or (%ascii-alnum-p ch)
      (char= ch #\.)
      (char= ch #\_)
      (char= ch #\:)
      (char= ch #\-)))

(defun valid-interface-name-p (name)
  "Return T iff NAME is a safe Linux interface name: 1..15 ASCII [A-Za-z0-9._:-],
no '..', not '.', no '/', no whitespace, and no leading '-'."
  (and (stringp name)
       (<= 1 (length name) 15)
       (not (char= (char name 0) #\-))
       (not (string= name "."))
       (null (search ".." name))
       (every #'%iface-char-p name)))

(defun %ascii-digit-p (ch)
  (<= (char-code #\0) (char-code ch) (char-code #\9)))

(defun %ascii-hex-p (ch)
  (let ((code (char-code ch)))
    (or (<= (char-code #\0) code (char-code #\9))
        (<= (char-code #\a) code (char-code #\f))
        (<= (char-code #\A) code (char-code #\F)))))

(defun %split-char (str sep)
  (let ((len (length str))
        (start 0)
        (out '()))
    (loop for i from 0 below len
          when (char= (char str i) sep) do
            (push (subseq str start i) out)
            (setf start (1+ i)))
    (push (subseq str start len) out)
    (nreverse out)))

(defun %valid-ipv4-p (str)
  (let ((parts (%split-char str #\.)))
    (and (= (length parts) 4)
         (every (lambda (part)
                  (and (<= 1 (length part) 3)
                       (every #'%ascii-digit-p part)
                       (let ((n (parse-integer part)))
                         (<= 0 n 255))))
                parts))))

(defun %valid-ip-string-p (str)
  "Validate strict IPv4 or IPv6 literal string: ASCII [0-9a-fA-F.:]+ with no
newlines, whitespace, or control characters."
  (and (stringp str)
       (<= 2 (length str) 45)
       (every (lambda (ch)
                (or (%ascii-hex-p ch) (char= ch #\.) (char= ch #\:)))
              str)
       (if (find #\: str)
           (and (>= (count #\: str) 2)
                (null (search ":::" str)))
           (%valid-ipv4-p str))))

(defun %valid-cidr-p (str)
  "Validate strict IPv4 or IPv6 CIDR literal (e.g. \"192.168.1.10/24\" or \"fd00::1/64\")."
  (when (stringp str)
    (let ((slash (position #\/ str)))
      (and slash
           (null (position #\/ str :start (1+ slash)))
           (let ((ip (subseq str 0 slash))
                 (prefix-s (subseq str (1+ slash))))
             (and (%valid-ip-string-p ip)
                  (<= 1 (length prefix-s) 3)
                  (every #'%ascii-digit-p prefix-s)
                  (let ((prefix (parse-integer prefix-s)))
                    (if (find #\: ip)
                        (<= 0 prefix 128)
                        (<= 0 prefix 32)))))))))

(defun %valid-snapshot-id-p (id)
  "Validate a Gear-2 OS snapshot ID slug: 1..64 ASCII [A-Za-z0-9._-], not '.', no '..', no '/'."
  (and (stringp id)
       (<= 1 (length id) 64)
       (not (string= id "."))
       (null (search ".." id))
       (null (find #\/ id))
       (every (lambda (ch)
                (or (%ascii-alnum-p ch)
                    (char= ch #\.)
                    (char= ch #\_)
                    (char= ch #\-)))
              id)))

(defun %valid-snapshot-subvol-p (subvol)
  "Validate a relative btrfs subvolume path (e.g. \"@root\" or \"@snapshots/os-001\")."
  (and (stringp subvol)
       (<= 1 (length subvol) 192)
       (not (char= (char subvol 0) #\/))
       (not (char= (char subvol (1- (length subvol))) #\/))
       (null (search ".." subvol))
       (null (search "//" subvol))
       (every (lambda (seg)
                (and (<= 1 (length seg) 96)
                     (not (string= seg "."))
                     (not (string= seg ".."))
                     (every (lambda (ch)
                              (or (%ascii-alnum-p ch)
                                  (char= ch #\@)
                                  (char= ch #\.)
                                  (char= ch #\_)
                                  (char= ch #\-)))
                            seg)))
              (%split-char subvol #\/))))

(defun %valid-search-domain-p (str)
  "Validate a DNS search domain: 1..253 ASCII [A-Za-z0-9.-], no '..', no leading/trailing '-'."
  (and (stringp str)
       (<= 1 (length str) 253)
       (not (char= (char str 0) #\-))
       (not (char= (char str (1- (length str))) #\-))
       (not (string= str "."))
       (null (search ".." str))
       (every (lambda (ch)
                (or (%ascii-alnum-p ch) (char= ch #\.) (char= ch #\-)))
              str)))

;;; ---------------------------------------------------------------------------
;;; Pure Text Parsers (unit-testable, side-effect free)
;;; ---------------------------------------------------------------------------

(defun %hostd-split-whitespace (line)
  (let ((len (length line))
        (i 0)
        (parts '()))
    (loop while (< i len) do
      (loop while (and (< i len)
                       (member (char line i) '(#\Space #\Tab #\Return)))
            do (incf i))
      (let ((start i))
        (loop while (and (< i len)
                         (not (member (char line i) '(#\Space #\Tab #\Return))))
              do (incf i))
        (when (> i start)
          (push (subseq line start i) parts))))
    (nreverse parts)))

(defun %hostd-split-lines (text)
  (if (or (null text) (zerop (length text)))
      nil
      (let ((len (length text))
            (start 0)
            (lines '()))
        (loop for i from 0 below len
              when (char= (char text i) #\Newline) do
                (push (string-right-trim '(#\Return) (subseq text start i)) lines)
                (setf start (1+ i)))
        (when (< start len)
          (push (string-right-trim '(#\Return) (subseq text start len)) lines))
        (nreverse lines))))

(defun parse-ip-addr-output (text)
  "Parse output of `ip -o addr show` into a hash-table (test #'EQUAL) mapping
interface name -> plist (:IPV4 list-of-cidrs :IPV6 list-of-cidrs)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (line (%hostd-split-lines text))
      (let ((tokens (%hostd-split-whitespace line)))
        (when (>= (length tokens) 4)
          (let* ((raw-if (second tokens))
                 (at-pos (position #\@ raw-if))
                 (ifname (if at-pos (subseq raw-if 0 at-pos) raw-if))
                 (family (third tokens))
                 (addr (string-right-trim "\\" (fourth tokens))))
            (when (and (> (length ifname) 0) (> (length addr) 0)
                       (or (string= family "inet") (string= family "inet6")))
              (let ((entry (or (gethash ifname table)
                               (setf (gethash ifname table)
                                     (list :ipv4 nil :ipv6 nil)))))
                (if (string= family "inet")
                    (setf (getf entry :ipv4) (cons addr (getf entry :ipv4)))
                    (setf (getf entry :ipv6) (cons addr (getf entry :ipv6))))))))))
    (maphash (lambda (k entry)
               (setf (getf entry :ipv4) (nreverse (getf entry :ipv4))
                     (getf entry :ipv6) (nreverse (getf entry :ipv6))
                     (gethash k table) entry))
             table)
    table))

(defparameter *ip-route-type-prefixes*
  '("unicast" "local" "broadcast" "anycast" "multicast"
    "blackhole" "unreachable" "prohibit" "throw" "nat"))

(defparameter *ip-route-val-keywords*
  '("via" "dev" "proto" "scope" "metric" "src" "table" "mtu" "advmss"
    "window" "rtt" "rttvar" "ssthresh" "cwnd" "initcwnd" "initrwnd"
    "pref" "expires" "realm" "hoplimit" "rto_min" "quickack" "congctl"))

(defun parse-ip-route-output (text)
  "Parse output of `ip -o route show` into a list of OS-NETWORK-ROUTE objects."
  (let ((routes '()))
    (dolist (line (%hostd-split-lines text))
      (let* ((clean-line (substitute #\Space #\\ line))
             (tokens (%hostd-split-whitespace clean-line)))
        (when tokens
          (let ((dest nil)
                (rest-tokens nil))
            (if (and (member (first tokens) *ip-route-type-prefixes* :test #'string=)
                     (second tokens)
                     (not (member (second tokens) *ip-route-val-keywords* :test #'string=)))
                (setf dest (if (string= (first tokens) "unicast")
                               (second tokens)
                               (format nil "~A ~A" (first tokens) (second tokens)))
                      rest-tokens (cddr tokens))
                (setf dest (first tokens)
                      rest-tokens (cdr tokens)))
            (let ((gateway nil)
                  (device nil)
                  (protocol nil)
                  (metric nil)
                  (scope nil)
                  (tail rest-tokens))
              (loop while tail do
                (let ((tok (car tail)))
                  (cond
                    ((and (string= tok "via") (cdr tail))
                     (setf gateway (cadr tail)
                           tail (cddr tail)))
                    ((and (string= tok "dev") (cdr tail))
                     (setf device (cadr tail)
                           tail (cddr tail)))
                    ((and (string= tok "proto") (cdr tail))
                     (setf protocol (cadr tail)
                           tail (cddr tail)))
                    ((and (string= tok "scope") (cdr tail))
                     (setf scope (cadr tail)
                           tail (cddr tail)))
                    ((and (string= tok "metric") (cdr tail))
                     (setf metric (ignore-errors (parse-integer (cadr tail)))
                           tail (cddr tail)))
                    ((and (member tok *ip-route-val-keywords* :test #'string=) (cdr tail))
                     (setf tail (cddr tail)))
                    (t
                     (setf tail (cdr tail))))))
              (push (make-instance 'os-network-route
                                   :destination dest
                                   :gateway gateway
                                   :device device
                                   :protocol protocol
                                   :metric metric
                                   :scope scope)
                    routes))))))
    (nreverse routes)))

(defun parse-resolv-conf (text &key source)
  "Parse resolv.conf TEXT into an OS-DNS-CONFIG object. Ignores '#' and ';' comments."
  (let ((nameservers '())
        (search-domains '()))
    (dolist (raw-line (%hostd-split-lines text))
      (let* ((hash-pos (position #\# raw-line))
             (semi-pos (position #\; raw-line))
             (cut (cond
                    ((and hash-pos semi-pos) (min hash-pos semi-pos))
                    (hash-pos hash-pos)
                    (semi-pos semi-pos)
                    (t nil)))
             (trimmed (string-trim '(#\Space #\Tab #\Return)
                                   (if cut (subseq raw-line 0 cut) raw-line)))
             (tokens (%hostd-split-whitespace trimmed)))
        (when (>= (length tokens) 2)
          (cond
            ((string-equal (first tokens) "nameserver")
             (let ((ns (second tokens)))
               (unless (member ns nameservers :test #'string=)
                 (push ns nameservers))))
            ((or (string-equal (first tokens) "search")
                 (string-equal (first tokens) "domain"))
             (dolist (dom (rest tokens))
               (unless (member dom search-domains :test #'string=)
                 (push dom search-domains))))))))
    (make-instance 'os-dns-config
                   :nameservers (nreverse nameservers)
                   :search-domains (nreverse search-domains)
                   :source source)))

;;; ---------------------------------------------------------------------------
;;; Linux Network Provider Helpers (direct exec, no shell)
;;; ---------------------------------------------------------------------------

(defun %hostd-read-trimmed-file (path)
  (handler-case
      (with-open-file (in path :direction :input :if-does-not-exist nil
                               :external-format :utf-8)
        (when in
          (let ((line (read-line in nil nil)))
            (when line
              (string-trim '(#\Space #\Tab #\Newline #\Return) line)))))
    (error () nil)))

(defun %hostd-read-whole-file (path)
  (handler-case
      (with-open-file (in path :direction :input :if-does-not-exist nil
                               :external-format :utf-8)
        (when in
          (with-output-to-string (out)
            (let ((buf (make-string 4096)))
              (loop for n = (read-sequence buf in)
                    while (> n 0)
                    do (write-string buf out :end n))))))
    (error () nil)))

(defun %decode-iff-flags (hex-str)
  "Decode a Linux /sys/class/net/<iface>/flags hex string (e.g. \"0x1003\") into keywords."
  (when (and (stringp hex-str) (> (length hex-str) 0))
    (let* ((clean (if (and (>= (length hex-str) 2)
                           (or (string-equal (subseq hex-str 0 2) "0x")))
                      (subseq hex-str 2)
                      hex-str))
           (val (ignore-errors (parse-integer clean :radix 16))))
      (when (integerp val)
        (loop for (bit . kw) in '((#x0001 . :up)
                                  (#x0002 . :broadcast)
                                  (#x0004 . :debug)
                                  (#x0008 . :loopback)
                                  (#x0010 . :pointopoint)
                                  (#x0040 . :running)
                                  (#x0080 . :noarp)
                                  (#x0100 . :promisc)
                                  (#x0200 . :allmulti)
                                  (#x1000 . :multicast))
              when (not (zerop (logand val bit)))
                collect kw)))))

(defparameter *hostd-exec-search-dirs*
  '("/usr/bin" "/sbin" "/usr/sbin" "/bin"))

(defun %find-executable (names)
  "Locate the first executable matching any name in NAMES across standard Linux paths."
  (dolist (name names)
    (dolist (dir *hostd-exec-search-dirs*)
      (let ((candidate (format nil "~A/~A" dir name)))
        (when (and (probe-file candidate)
                   (ignore-errors (zerop (sb-posix:access candidate sb-posix:x-ok))))
          (return-from %find-executable candidate)))))
  nil)

(defun %run-program-capture (binary args &key (use-temp-file nil))
  "Invoke BINARY directly with ARGS (zero shell). Returns (values exit-code combined-output).
When USE-TEMP-FILE is true, redirects stdout/stderr to a temporary regular file so
daemonizing tools (like dhcpcd) never hold a Lisp pipe open after forking."
  (if use-temp-file
      (let ((tmp (format nil "/tmp/lilac-hostd-cmd-~D-~D.log"
                         (sb-posix:getpid) (get-internal-real-time))))
        (unwind-protect
             (let* ((proc (sb-ext:run-program binary args
                                              :input nil
                                              :output tmp
                                              :error :output
                                              :if-output-exists :supersede
                                              :search nil
                                              :wait t))
                    (code (sb-ext:process-exit-code proc))
                    (text (or (%hostd-read-whole-file tmp) "")))
               (values code text))
          (ignore-errors (when (probe-file tmp) (delete-file tmp)))))
      (let ((out (make-string-output-stream)))
        (let* ((proc (sb-ext:run-program binary args
                                         :input nil
                                         :output out
                                         :error :output
                                         :search nil
                                         :wait t))
               (code (sb-ext:process-exit-code proc)))
          (values code (get-output-stream-string out))))))

(defun %list-sys-net-interfaces (sys-net-dir)
  "List valid interface directory entries inside SYS-NET-DIR via POSIX readdir."
  (let ((clean (string-right-trim "/" sys-net-dir))
        (names '()))
    (handler-case
        (let ((dir (sb-posix:opendir clean)))
          (unwind-protect
               (loop for entry = (sb-posix:readdir dir)
                     until (sb-alien:null-alien entry)
                     for name = (sb-posix:dirent-name entry)
                     when (and (not (string= name "."))
                               (not (string= name ".."))
                               (valid-interface-name-p name))
                       do (let* ((full (format nil "~A/~A" clean name))
                                 (st (ignore-errors (sb-posix:stat full))))
                            (when (and st (sb-posix:s-isdir (sb-posix:stat-mode st)))
                              (push name names))))
            (sb-posix:closedir dir)))
      (error () nil))
    (sort names #'string<)))

;;; ---------------------------------------------------------------------------
;;; Concrete Linux Network Provider
;;; ---------------------------------------------------------------------------

(defun %hostd-monotonic-seconds ()
  (/ (get-internal-real-time)
     (float internal-time-units-per-second 1.0d0)))

(defclass linux-network-provider (network-provider)
  ((sys-net-dir       :initarg :sys-net-dir       :reader linux-net-sys-dir
                      :initform "/sys/class/net")
   (resolv-conf-path  :initarg :resolv-conf-path  :reader linux-net-resolv-conf-path
                      :initform "/etc/resolv.conf")
   (config-path       :initarg :config-path       :reader linux-net-config-path
                      :initform "/etc/lilac/network.sexp")
   (auto-dhcp-p       :initarg :auto-dhcp-p       :reader linux-net-auto-dhcp-p
                      :initform t)
   (dhcp-timeout      :initarg :dhcp-timeout      :reader linux-net-dhcp-timeout
                      :initform 15)
   (cache-ttl-seconds :initarg :cache-ttl-seconds :reader linux-net-cache-ttl-seconds
                      :initform 1.5d0)
   (cache-lock        :reader   %linux-net-cache-lock
                      :initform (sb-thread:make-mutex :name "linux-net-cache"))
   (links-cache       :accessor %linux-net-links-cache    :initform nil)
   (links-cache-at    :accessor %linux-net-links-cache-at :initform nil)
   (routes-cache      :accessor %linux-net-routes-cache   :initform nil)
   (routes-cache-at   :accessor %linux-net-routes-cache-at :initform nil)
   (dhcp-lock         :reader   %linux-net-dhcp-lock
                      :initform (sb-thread:make-mutex :name "linux-net-dhcp"))
   (dhcp-thread       :accessor %linux-net-dhcp-thread    :initform nil)
   (dhcp-stop-p       :accessor %linux-net-dhcp-stop-p    :initform nil)
   (last-dhcp-results :accessor %linux-net-last-dhcp-results :initform nil))
  (:default-initargs :name :linux-network :domain :network)
  (:documentation "Privileged Linux networking provider backed by /sys/class/net, iproute2, and dhcpcd."))

(defun make-linux-network-provider (&key (sys-net-dir "/sys/class/net")
                                      (resolv-conf-path "/etc/resolv.conf")
                                      (config-path "/etc/lilac/network.sexp")
                                      (auto-dhcp t)
                                      (dhcp-timeout 15)
                                      (cache-ttl-seconds 1.5d0))
  (check-type sys-net-dir string)
  (check-type resolv-conf-path string)
  (check-type config-path (or null string))
  (check-type dhcp-timeout (integer 1 300))
  (check-type cache-ttl-seconds (real 0 *))
  (make-instance 'linux-network-provider
                 :sys-net-dir sys-net-dir
                 :resolv-conf-path resolv-conf-path
                 :config-path config-path
                 :auto-dhcp-p (and auto-dhcp t)
                 :dhcp-timeout dhcp-timeout
                 :cache-ttl-seconds (float cache-ttl-seconds 1.0d0)))

(defun %invalidate-network-cache (provider)
  (sb-thread:with-mutex ((%linux-net-cache-lock provider))
    (setf (%linux-net-links-cache provider) nil
          (%linux-net-links-cache-at provider) nil
          (%linux-net-routes-cache provider) nil
          (%linux-net-routes-cache-at provider) nil))
  provider)

(defun %read-network-config (path)
  "Pure reader for persistent network.sexp (*READ-EVAL* strictly NIL, no # reader macros).
Returns a plist when PATH exists and contains a valid plist, or NIL otherwise."
  (when (and (stringp path) (plusp (length path)))
    (handler-case
        (with-open-file (in (sb-ext:parse-native-namestring path)
                            :direction :input :if-does-not-exist nil
                            :external-format :utf-8)
          (when in
            (with-standard-io-syntax
              (let* ((*read-eval* nil)
                     (*readtable* *data-readtable*)
                     (*package* (find-package :cl-lblm))
                     (eof (gensym "EOF"))
                     (form (read in nil eof)))
                (when (and (not (eq form eof))
                           (eq (read in nil eof) eof)
                           (%proper-list-p form)
                           (%plist-p form))
                  form)))))
      (error () nil))))

(defmethod provider-capabilities ((provider linux-network-provider))
  '(:network-links :network-routes :network-dns :network-control :network-dhcp))

(defmethod provider-health ((provider linux-network-provider))
  (let ((sys-ok (not (null (probe-file (linux-net-sys-dir provider)))))
        (ip-bin (%find-executable '("ip")))
        (dhcp-bin (%find-executable '("dhcpcd" "dhclient" "udhcpc")))
        (dhcp-results (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
                        (copy-list (%linux-net-last-dhcp-results provider)))))
    (list :healthy-p (and sys-ok t)
          :details (list :sys-net-dir (linux-net-sys-dir provider)
                         :sys-net-present-p sys-ok
                         :ip-binary ip-bin
                         :dhcp-binary dhcp-bin
                         :resolv-conf (linux-net-resolv-conf-path provider)
                         :config-path (linux-net-config-path provider)
                         :auto-dhcp-p (linux-net-auto-dhcp-p provider)
                         :auto-dhcp-results dhcp-results))))

(defmethod provider-list-links ((provider linux-network-provider))
  (let ((ttl (linux-net-cache-ttl-seconds provider)))
    (when (> ttl 0.0d0)
      (let ((now (%hostd-monotonic-seconds)))
        (sb-thread:with-mutex ((%linux-net-cache-lock provider))
          (let ((cached-at (%linux-net-links-cache-at provider)))
            (when (and cached-at (< (- now cached-at) ttl))
              (return-from provider-list-links
                (copy-list (%linux-net-links-cache provider))))))))
    (let* ((sys-dir (string-right-trim "/" (linux-net-sys-dir provider)))
           (ifnames (%list-sys-net-interfaces sys-dir))
           (ip-bin (%find-executable '("ip")))
           (addr-map (if ip-bin
                         (handler-case
                             (multiple-value-bind (code out)
                                 (%run-program-capture ip-bin '("-o" "addr" "show"))
                               (if (zerop code)
                                   (parse-ip-addr-output out)
                                   (make-hash-table :test #'equal)))
                           (error () (make-hash-table :test #'equal)))
                         (make-hash-table :test #'equal)))
           (links '()))
      (dolist (ifname ifnames)
        (let* ((oper (%hostd-read-trimmed-file (format nil "~A/~A/operstate" sys-dir ifname)))
               (raw-mac (%hostd-read-trimmed-file (format nil "~A/~A/address" sys-dir ifname)))
               (mac (and raw-mac (> (length raw-mac) 0) raw-mac))
               (mtu-s (%hostd-read-trimmed-file (format nil "~A/~A/mtu" sys-dir ifname)))
               (mtu (and mtu-s (ignore-errors (parse-integer mtu-s))))
               (flags-s (%hostd-read-trimmed-file (format nil "~A/~A/flags" sys-dir ifname)))
               (flags (%decode-iff-flags flags-s))
               (addrs (gethash ifname addr-map)))
          (push (make-instance 'os-network-link
                               :name ifname
                               :operstate (if (and oper (> (length oper) 0))
                                              (intern (string-upcase oper) :keyword)
                                              :unknown)
                               :mac mac
                               :mtu mtu
                               :ipv4-addresses (getf addrs :ipv4)
                               :ipv6-addresses (getf addrs :ipv6)
                               :flags flags)
                links)))
      (let ((sorted (sort links #'string< :key #'os-network-link-name)))
        (when (> ttl 0.0d0)
          (let ((now (%hostd-monotonic-seconds)))
            (sb-thread:with-mutex ((%linux-net-cache-lock provider))
              (setf (%linux-net-links-cache provider) sorted
                    (%linux-net-links-cache-at provider) now))))
        (copy-list sorted)))))

(defmethod provider-list-routes ((provider linux-network-provider))
  (let ((ttl (linux-net-cache-ttl-seconds provider)))
    (when (> ttl 0.0d0)
      (let ((now (%hostd-monotonic-seconds)))
        (sb-thread:with-mutex ((%linux-net-cache-lock provider))
          (let ((cached-at (%linux-net-routes-cache-at provider)))
            (when (and cached-at (< (- now cached-at) ttl))
              (return-from provider-list-routes
                (copy-list (%linux-net-routes-cache provider))))))))
    (let* ((ip-bin (%find-executable '("ip")))
           (routes (when ip-bin
                     (handler-case
                         (multiple-value-bind (code out)
                             (%run-program-capture ip-bin '("-o" "route" "show"))
                           (if (zerop code)
                               (parse-ip-route-output out)
                               nil))
                       (error () nil)))))
      (when (> ttl 0.0d0)
        (let ((now (%hostd-monotonic-seconds)))
          (sb-thread:with-mutex ((%linux-net-cache-lock provider))
            (setf (%linux-net-routes-cache provider) routes
                  (%linux-net-routes-cache-at provider) now))))
      (copy-list routes))))

(defmethod provider-get-dns ((provider linux-network-provider))
  (let* ((path (linux-net-resolv-conf-path provider))
         (text (%hostd-read-whole-file path)))
    (parse-resolv-conf (or text "") :source path)))

(defun %linux-set-link-state (provider name state-str)
  (unless (valid-interface-name-p name)
    (error "Invalid network interface name: ~S" name))
  (let ((ip-bin (%find-executable '("ip"))))
    (unless ip-bin
      (error "Cannot set link ~A ~A: ip binary not found" name state-str))
    (multiple-value-bind (code out)
        (%run-program-capture ip-bin (list "link" "set" "dev" name state-str))
      (%invalidate-network-cache provider)
      (unless (zerop code)
        (error "ip link set dev ~A ~A failed (exit ~D): ~A"
               name state-str code (string-trim '(#\Space #\Tab #\Newline #\Return) out)))))
  (or (find name (provider-list-links provider) :key #'os-network-link-name :test #'string=)
      (make-instance 'os-network-link
                     :name name
                     :operstate (if (string= state-str "up") :up :down))))

(defmethod provider-link-up ((provider linux-network-provider) name)
  (%linux-set-link-state provider name "up"))

(defmethod provider-link-down ((provider linux-network-provider) name)
  (%linux-set-link-state provider name "down"))

(defun %dhcp-command-for-binary (binary name timeout)
  (let ((base (file-namestring (pathname binary))))
    (cond
      ((string= base "dhcpcd")
       (values binary
               (list "-4" "--nohook" "hostname" "-t" (princ-to-string timeout) name)
               base))
      ((string= base "dhclient")
       (values binary (list "-4" "-1" name) base))
      ((string= base "udhcpc")
       (values binary (list "-i" name "-n" "-q" "-t" (princ-to-string (max 1 (min 15 timeout)))) base))
      (t
       (values binary (list name) base)))))

(defmethod provider-run-dhcp ((provider linux-network-provider) name)
  (unless (valid-interface-name-p name)
    (error "Invalid network interface name: ~S" name))
  ;; Ensure link is administratively up before DHCP discovery
  (provider-link-up provider name)
  (let ((dhcp-bin (%find-executable '("dhcpcd" "dhclient" "udhcpc"))))
    (unless dhcp-bin
      (error "Cannot run DHCP on ~A: no DHCP client (dhcpcd/dhclient/udhcpc) found" name))
    (multiple-value-bind (bin args client-name)
        (%dhcp-command-for-binary dhcp-bin name (linux-net-dhcp-timeout provider))
      (multiple-value-bind (code out)
          (%run-program-capture bin args :use-temp-file t)
        (%invalidate-network-cache provider)
        (unless (zerop code)
          (error "~A failed on ~A (exit ~D): ~A"
                 client-name name code
                 (string-trim '(#\Space #\Tab #\Newline #\Return) out)))
        (let* ((link (find name (provider-list-links provider)
                           :key #'os-network-link-name :test #'string=))
               (dns (provider-get-dns provider)))
          (list :interface name
                :ok t
                :client client-name
                :ipv4-addresses (and link (os-network-link-ipv4-addresses link))
                :nameservers (and dns (os-dns-nameservers dns))))))))

(defmethod provider-set-dns ((provider linux-network-provider) nameservers &key search-domains)
  (unless (and (consp nameservers) (%string-list-p nameservers)
               (every #'%valid-ip-string-p nameservers))
    (error "Invalid DNS nameservers: expected non-empty list of valid IPv4/IPv6 addresses"))
  (unless (and (%string-list-p search-domains)
               (every #'%valid-search-domain-p search-domains))
    (error "Invalid DNS search-domains: expected list of valid domain names"))
  (let* ((target (linux-net-resolv-conf-path provider))
         (tmp (format nil "~A.tmp.~D.~D" target (sb-posix:getpid) (get-internal-real-time)))
         (committed nil))
    (ensure-directories-exist target)
    (unwind-protect
         (progn
           (with-open-file (out tmp :direction :output
                                    :if-exists :supersede
                                    :if-does-not-exist :create
                                    :external-format :utf-8)
             (format out "# Generated by lilac-hostd~%")
             (when search-domains
               (format out "search~{ ~A~}~%" search-domains))
             (dolist (ns nameservers)
               (format out "nameserver ~A~%" ns)))
           (ignore-errors (sb-posix:chmod tmp #o644))
           (sb-posix:rename tmp target)
           (setf committed t))
      (unless committed
        (ignore-errors (when (probe-file tmp) (delete-file tmp)))))
    (%invalidate-network-cache provider)
    (provider-get-dns provider)))

(defun %ethernet-link-p (link)
  (let ((name (os-network-link-name link))
        (flags (os-network-link-flags link)))
    (and (not (member :loopback flags))
         (stringp name)
         (or (and (>= (length name) 3) (string= (subseq name 0 3) "eth"))
             (and (>= (length name) 2) (string= (subseq name 0 2) "en"))))))

(defun %linux-apply-static-network-config (provider cfg)
  "Apply static network configuration plist CFG to PROVIDER using direct iproute2 argv calls."
  (let ((iface (getf cfg :interface))
        (cidr (or (getf cfg :address) (getf cfg :cidr)))
        (gateway (getf cfg :gateway))
        (dns (getf cfg :dns))
        (search-domains (getf cfg :search-domains)))
    (unless (valid-interface-name-p iface)
      (error "Invalid static network :interface ~S" iface))
    (unless (%valid-cidr-p cidr)
      (error "Invalid static network :address/:cidr ~S" cidr))
    (when (and gateway (not (%valid-ip-string-p gateway)))
      (error "Invalid static network :gateway ~S" gateway))
    (provider-link-up provider iface)
    (let ((ip-bin (%find-executable '("ip"))))
      (unless ip-bin
        (error "Cannot apply static network config on ~A: ip binary not found" iface))
      (multiple-value-bind (code out)
          (%run-program-capture ip-bin (list "addr" "replace" cidr "dev" iface))
        (unless (zerop code)
          (error "ip addr replace ~A dev ~A failed (exit ~D): ~A"
                 cidr iface code (string-trim '(#\Space #\Tab #\Newline #\Return) out))))
      (when gateway
        (multiple-value-bind (code out)
            (%run-program-capture ip-bin (list "route" "replace" "default" "via" gateway "dev" iface))
          (unless (zerop code)
            (error "ip route replace default via ~A dev ~A failed (exit ~D): ~A"
                   gateway iface code (string-trim '(#\Space #\Tab #\Newline #\Return) out))))))
    (%invalidate-network-cache provider)
    (when dns
      (provider-set-dns provider dns :search-domains search-domains))
    (list :mode :static :interface iface :address cidr :gateway gateway :ok t)))

(defun %linux-run-auto-dhcp (provider)
  "Run best-effort DHCP bring-up on ethernet interfaces in a background thread."
  (unwind-protect
       (let ((results '()))
         (handler-case
             (dolist (link (provider-list-links provider))
               (when (%linux-net-dhcp-stop-p provider)
                 (return))
               (when (%ethernet-link-p link)
                 (let ((ifname (os-network-link-name link)))
                   (handler-case
                       (let ((res (provider-run-dhcp provider ifname)))
                         (push (list :interface ifname :ok t
                                     :ipv4-addresses (getf res :ipv4-addresses))
                               results))
                     (error (c)
                       (push (list :interface ifname :ok nil :error (princ-to-string c))
                             results))))))
           (error (c)
             (push (list :ok nil :error (princ-to-string c)) results)))
         (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
           (setf (%linux-net-last-dhcp-results provider) (nreverse results))))
    (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
      (setf (%linux-net-dhcp-thread provider) nil))))

(defmethod provider-start ((provider linux-network-provider))
  (let ((cfg (%read-network-config (linux-net-config-path provider))))
    (cond
      ((and cfg (eq (getf cfg :mode) :static))
       (handler-case
           (let ((res (%linux-apply-static-network-config provider cfg)))
             (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
               (setf (%linux-net-last-dhcp-results provider) (list res))))
         (error (c)
           (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
             (setf (%linux-net-last-dhcp-results provider)
                   (list (list :mode :static
                               :interface (getf cfg :interface)
                               :ok nil
                               :error (princ-to-string c))))))))
      ((linux-net-auto-dhcp-p provider)
       ;; Spawn DHCP bring-up asynchronously so LILAC_NOTIFY_FD readiness never
       ;; blocks on dhcpcd -t 15 per interface past lilac-init's startup timeout.
       (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
         (unless (%linux-net-dhcp-thread provider)
           (setf (%linux-net-dhcp-stop-p provider) nil
                 (%linux-net-last-dhcp-results provider)
                 (list (list :mode :dhcp :status :pending))
                 (%linux-net-dhcp-thread provider)
                 (handler-case
                     (sb-thread:make-thread
                      (lambda () (%linux-run-auto-dhcp provider))
                      :name "hostd-auto-dhcp")
                   (error (c)
                     (setf (%linux-net-last-dhcp-results provider)
                           (list (list :mode :dhcp :ok nil :error (princ-to-string c))))
                     nil))))))))
  t)

(defmethod provider-stop ((provider linux-network-provider))
  (sb-thread:with-mutex ((%linux-net-dhcp-lock provider))
    (setf (%linux-net-dhcp-stop-p provider) t))
  t)

;;; ---------------------------------------------------------------------------
;;; Gear-2 OS Snapshot Provider Protocol
;;; ---------------------------------------------------------------------------

(defclass snapshot-provider (host-provider)
  ()
  (:default-initargs :domain :snapshot)
  (:documentation "Abstract host provider for Gear-2 OS filesystem snapshot generations."))

(defgeneric provider-list-snapshots (provider)
  (:documentation "Return a list of OS-SNAPSHOT objects sorted by creation time and ID.")
  (:method ((provider snapshot-provider))
    (%provider-unsupported provider :provider-list-snapshots)))

(defgeneric provider-create-snapshot (provider id &key description source-subvol pinned)
  (:documentation "Create writable OS snapshot ID and return its OS-SNAPSHOT object.")
  (:method ((provider snapshot-provider) id &key description source-subvol pinned)
    (declare (ignore id description source-subvol pinned))
    (%provider-unsupported provider :provider-create-snapshot)))

(defgeneric provider-delete-snapshot (provider id)
  (:documentation "Delete an inactive, unpinned OS snapshot ID and return (:DELETED T :ID id).")
  (:method ((provider snapshot-provider) id)
    (declare (ignore id))
    (%provider-unsupported provider :provider-delete-snapshot)))

(defgeneric provider-activate-snapshot (provider id &key trial max-trial-boots)
  (:documentation "Activate OS snapshot ID for next boot (trial by default) and return OS-SNAPSHOT.")
  (:method ((provider snapshot-provider) id &key (trial t) (max-trial-boots 2))
    (declare (ignore id trial max-trial-boots))
    (%provider-unsupported provider :provider-activate-snapshot)))

(defgeneric provider-confirm-snapshot (provider)
  (:documentation "Promote active OS snapshot to known-good and return updated OS-SNAPSHOT.")
  (:method ((provider snapshot-provider))
    (%provider-unsupported provider :provider-confirm-snapshot)))

(defgeneric provider-rollback-snapshot (provider &key id)
  (:documentation "Stage rollback of OS snapshot slot to known-good (or explicit ID) and return transition plist.")
  (:method ((provider snapshot-provider) &key id)
    (declare (ignore id))
    (%provider-unsupported provider :provider-rollback-snapshot)))

(defgeneric provider-prune-snapshots (provider &key keep)
  (:documentation "Prune oldest unpinned inactive OS snapshots beyond KEEP and return list of deleted IDs.")
  (:method ((provider snapshot-provider) &key (keep 5))
    (declare (ignore keep))
    (%provider-unsupported provider :provider-prune-snapshots)))

;;; ---------------------------------------------------------------------------
;;; Concrete Btrfs Snapshot Provider (Gear-2 OS Generations)
;;; ---------------------------------------------------------------------------

(defclass btrfs-snapshot-provider (snapshot-provider)
  ((generations-dir :initarg :generations-dir :reader btrfs-snap-generations-dir
                    :initform "/var/lib/lilac/os-generations")
   (root-device     :initarg :root-device     :reader btrfs-snap-root-device
                    :initform nil)
   (btrfs-top-mount :initarg :btrfs-top-mount :reader btrfs-snap-top-mount
                    :initform "/run/lilac/btrfs-top"))
  (:default-initargs :name :btrfs-snapshot :domain :snapshot)
  (:documentation "Gear-2 OS snapshot provider backed by btrfs subvolumes (@root, @snapshots/*)
and atomic pure-data generation descriptors under /var/lib/lilac/os-generations."))

(defun make-btrfs-snapshot-provider (&key (generations-dir "/var/lib/lilac/os-generations")
                                       (root-device nil)
                                       (btrfs-top-mount "/run/lilac/btrfs-top"))
  (check-type generations-dir string)
  (check-type root-device (or null string))
  (check-type btrfs-top-mount string)
  (make-instance 'btrfs-snapshot-provider
                 :generations-dir generations-dir
                 :root-device root-device
                 :btrfs-top-mount btrfs-top-mount))

(defmethod provider-capabilities ((provider btrfs-snapshot-provider))
  '(:os-snapshots :os-snapshot-create :os-snapshot-delete
    :os-snapshot-activate :os-snapshot-rollback :os-snapshot-prune))

(defun %detect-btrfs-root-device (&optional (mounts-path "/proc/mounts"))
  "Return the source block device mounted on / with fstype btrfs, or NIL."
  (handler-case
      (with-open-file (in mounts-path :direction :input :if-does-not-exist nil
                                      :external-format :utf-8)
        (when in
          (let ((found nil))
            (loop for line = (read-line in nil nil)
                  while line
                  for fields = (%hostd-split-whitespace line)
                  when (and (>= (length fields) 3)
                            (string= (second fields) "/")
                            (string= (third fields) "btrfs"))
                    do (setf found (first fields)))
            found)))
    (error () nil)))

(defun %btrfs-effective-root-device (provider)
  (or (btrfs-snap-root-device provider)
      (%detect-btrfs-root-device)))

(defmethod provider-health ((provider btrfs-snapshot-provider))
  (let* ((root-dev (%btrfs-effective-root-device provider))
         (btrfs-bin (%find-executable '("btrfs")))
         (gens-dir (btrfs-snap-generations-dir provider))
         (gens-present (%exists-p gens-dir)))
    (if root-dev
        (list :healthy-p t
              :details (list :btrfs-available t
                             :btrfs-root-device root-dev
                             :btrfs-binary btrfs-bin
                             :generations-dir gens-dir
                             :generations-dir-present-p gens-present))
        (list :healthy-p t
              :details (list :btrfs-available nil
                             :btrfs-root-device nil
                             :btrfs-binary btrfs-bin
                             :generations-dir gens-dir
                             :generations-dir-present-p gens-present)))))

(defun %btrfs-trim-dir (path)
  (let ((trimmed (string-right-trim "/" path)))
    (if (zerop (length trimmed)) "/" trimmed)))

(defvar *btrfs-active-top-mount* nil
  "When non-NIL, a cons (PROVIDER . TOP-PATH) indicating subvolid=5 is already mounted for PROVIDER.")

(defun %with-btrfs-top (provider fn)
  "Temporarily mount PROVIDER's btrfs root device (subvolid=5) at btrfs-top-mount,
call (FUNCALL FN top-mount), and ALWAYS unmount in UNWIND-PROTECT.
Reuses an enclosing mount when already active for PROVIDER (e.g. batch pruning)."
  (when (and *btrfs-active-top-mount*
             (eq (car *btrfs-active-top-mount*) provider))
    (return-from %with-btrfs-top (funcall fn (cdr *btrfs-active-top-mount*))))
  (let ((root-dev (%btrfs-effective-root-device provider)))
    (unless root-dev
      (error "Btrfs root filesystem not detected (is / mounted on btrfs?)"))
    (let ((mount-bin (%find-executable '("mount")))
          (umount-bin (%find-executable '("umount")))
          (top (%btrfs-trim-dir (btrfs-snap-top-mount provider)))
          (mounted nil))
      (unless (and mount-bin umount-bin)
        (error "Cannot manage btrfs snapshots: mount/umount binaries not found"))
      (ensure-directories-exist (sb-ext:parse-native-namestring (format nil "~A/" top)))
      (unwind-protect
           (progn
             (multiple-value-bind (code out)
                 (%run-program-capture mount-bin (list "-t" "btrfs" "-o" "subvolid=5" root-dev top))
               (unless (zerop code)
                 (error "Failed to mount btrfs top-level ~A on ~A (exit ~D): ~A"
                        root-dev top code (string-trim '(#\Space #\Tab #\Newline #\Return) out)))
               (setf mounted t))
             (let ((*btrfs-active-top-mount* (cons provider top)))
               (funcall fn top)))
        (when mounted
          (ignore-errors (%run-program-capture umount-bin (list top))))))))

(defun %btrfs-read-sexp-file (path)
  "Read one pure-data s-expression from PATH (*READ-EVAL* NIL, no # macros).
Returns (VALUES form T) if PATH exists, or (VALUES NIL NIL) if missing."
  (with-open-file (in (sb-ext:parse-native-namestring path)
                      :direction :input :if-does-not-exist nil
                      :external-format :utf-8)
    (if (null in)
        (values nil nil)
        (with-standard-io-syntax
          (let* ((*read-eval* nil)
                 (*readtable* *data-readtable*)
                 (*package* (find-package :cl-lblm))
                 (eof (gensym "EOF"))
                 (form (read in nil eof)))
            (when (eq form eof)
              (error "~A is empty" path))
            (unless (eq (read in nil eof) eof)
              (error "Unexpected trailing form in ~A" path))
            (values form t))))))

(defun %btrfs-write-sexp-atomic (path form)
  "Write pure-data s-expression FORM to PATH atomically via temp file + fsync + rename."
  (let* ((tmp (format nil "~A.tmp.~D.~D" path (sb-posix:getpid) (get-internal-real-time)))
         (committed nil))
    (ensure-directories-exist (sb-ext:parse-native-namestring path))
    (unwind-protect
         (progn
           (with-open-file (out (sb-ext:parse-native-namestring tmp)
                                :direction :output
                                :if-exists :supersede
                                :if-does-not-exist :create
                                :external-format :utf-8)
             (with-standard-io-syntax
               (let ((*print-pretty* t)
                     (*print-case* :downcase)
                     (*print-circle* nil)
                     (*print-readably* nil)
                     (*package* (find-package :cl-lblm)))
                 (prin1 form out)
                 (terpri out)))
             (finish-output out)
             (ignore-errors (sb-posix:fsync (sb-sys:fd-stream-fd out))))
           (ignore-errors (sb-posix:chmod tmp #o644))
           (sb-posix:rename tmp path)
           (setf committed t))
      (unless committed
        (when (%exists-p tmp)
          (ignore-errors (sb-posix:unlink tmp)))))
    path))

(defun %btrfs-state-path (provider)
  (format nil "~A/state.sexp" (%btrfs-trim-dir (btrfs-snap-generations-dir provider))))

(defun %btrfs-descriptor-dir (provider id)
  (format nil "~A/~A" (%btrfs-trim-dir (btrfs-snap-generations-dir provider)) id))

(defun %btrfs-descriptor-path (provider id)
  (format nil "~A/generation.sexp" (%btrfs-descriptor-dir provider id)))

(defun %btrfs-default-state ()
  (list :slot :os
        :active nil
        :known-good nil
        :trial nil
        :trial-boot-attempts 0
        :max-trial-boots 2
        :unhealthy nil
        :last-rollback nil))

(defun %btrfs-read-state (provider)
  (let ((path (%btrfs-state-path provider)))
    (multiple-value-bind (raw present) (%btrfs-read-sexp-file path)
      (if (not present)
          (%btrfs-default-state)
          (progn
            (unless (and (%proper-list-p raw) (%plist-p raw)
                         (typep (getf raw :active) '(or null string))
                         (typep (getf raw :known-good) '(or null string))
                         (typep (getf raw :trial) '(or null string))
                         (typep (getf raw :trial-boot-attempts) '(or null (integer 0 *)))
                         (typep (getf raw :max-trial-boots) '(or null (integer 1 *)))
                         (%string-list-p (getf raw :unhealthy)))
              (error "Malformed OS generation state file ~A" path))
            (list :slot :os
                  :active (getf raw :active)
                  :known-good (getf raw :known-good)
                  :trial (getf raw :trial)
                  :trial-boot-attempts (or (getf raw :trial-boot-attempts) 0)
                  :max-trial-boots (or (getf raw :max-trial-boots) 2)
                  :unhealthy (copy-list (getf raw :unhealthy))
                  :host-trial (getf raw :host-trial)
                  :last-rollback (getf raw :last-rollback)))))))

(defun %btrfs-read-descriptor (provider id)
  (when (%valid-snapshot-id-p id)
    (let ((raw (handler-case
                   (multiple-value-bind (form present)
                       (%btrfs-read-sexp-file (%btrfs-descriptor-path provider id))
                     (when present form))
                 (error () nil))))
      (when (and (consp raw) (%proper-list-p raw) (%plist-p raw)
                 (%valid-snapshot-subvol-p (getf raw :subvol))
                 (typep (getf raw :description) '(or null string))
                 (typep (getf raw :created-at) '(or null (integer 0 *)))
                 (typep (getf raw :pinned) 'boolean)
                 (%proper-list-p (getf raw :metadata))
                 (%plist-p (getf raw :metadata)))
        raw))))

(defun %btrfs-hydrate-snapshot (id desc state)
  (let* ((active-p (and (stringp (getf state :active)) (string= id (getf state :active))))
         (known-good-p (and (stringp (getf state :known-good)) (string= id (getf state :known-good))))
         (trial-p (and (stringp (getf state :trial)) (string= id (getf state :trial))))
         (unhealthy-p (and (member id (getf state :unhealthy) :test #'string=) t))
         (pinned-p (and (getf desc :pinned) t))
         (status (cond
                   (trial-p :trial)
                   (unhealthy-p :unhealthy)
                   (known-good-p :known-good)
                   (t :available))))
    (make-instance 'os-snapshot
                   :id id
                   :subvol (getf desc :subvol)
                   :status status
                   :active-p active-p
                   :known-good-p known-good-p
                   :trial-p trial-p
                   :unhealthy-p unhealthy-p
                   :pinned-p pinned-p
                   :description (or (getf desc :description) "")
                   :created-at (getf desc :created-at)
                   :metadata (getf desc :metadata))))

(defun %snapshot-older-p (a b)
  (let ((ta (or (os-snapshot-created-at a) 0))
        (tb (or (os-snapshot-created-at b) 0)))
    (or (< ta tb)
        (and (= ta tb) (string< (os-snapshot-id a) (os-snapshot-id b))))))

(defun %snapshot-newer-p (a b)
  (let ((ta (or (os-snapshot-created-at a) 0))
        (tb (or (os-snapshot-created-at b) 0)))
    (or (> ta tb)
        (and (= ta tb) (string> (os-snapshot-id a) (os-snapshot-id b))))))

(defmethod provider-list-snapshots ((provider btrfs-snapshot-provider))
  (let* ((gens-dir (%btrfs-trim-dir (btrfs-snap-generations-dir provider)))
         (state (%btrfs-read-state provider))
         (snaps nil))
    (dolist (entry (%directory-entries gens-dir))
      (when (%valid-snapshot-id-p entry)
        (let ((desc (%btrfs-read-descriptor provider entry)))
          (when desc
            (push (%btrfs-hydrate-snapshot entry desc state) snaps)))))
    (sort snaps #'%snapshot-older-p)))

(defun %btrfs-running-subvol (&optional (path "/proc/self/mountinfo"))
  "The kernel's root subvolume, independent of a pending next-boot selection."
  (with-open-file (in path :if-does-not-exist nil)
    (when in
      (loop for line = (read-line in nil nil)
            while line
            for fields = (%hostd-split-whitespace line)
            for subvol = (and (equal "/" (fifth fields))
                              (equal "btrfs" (second (member "-" fields :test #'equal)))
                              (string-left-trim "/" (fourth fields)))
            when (%valid-snapshot-subvol-p subvol) return subvol))))

(defun %btrfs-running-id (provider &optional (path "/proc/self/mountinfo"))
  (let ((subvol (%btrfs-running-subvol path)))
    (when subvol
      (let ((snapshot (find subvol (provider-list-snapshots provider)
                            :key #'os-snapshot-subvol :test #'equal)))
        (and snapshot (os-snapshot-id snapshot))))))

(defun %btrfs-restore-subvol (id)
  (format nil "@restore-points/~A" id))

(defun %btrfs-subvolume (bin &rest args)
  (multiple-value-bind (code out) (%run-program-capture bin (cons "subvolume" args))
    (unless (zerop code)
      (error "btrfs subvolume ~{~A~^ ~} failed (exit ~D): ~A" args code
             (string-trim '(#\Space #\Tab #\Newline #\Return) out)))))

(defmethod provider-create-snapshot ((provider btrfs-snapshot-provider) id
                                     &key description source-subvol pinned)
  (%btrfs-create-pair provider id description source-subvol pinned))

(defun %btrfs-create-pair (provider id description source-subvol pinned &optional prepare)
  (unless (%valid-snapshot-id-p id)
    (error "Invalid OS snapshot id ~S (must match [A-Za-z0-9._-]+, max 64, no '..' or '/')" id))
  (unless (typep description '(or null string))
    (error "Invalid OS snapshot :description ~S" description))
  (when (and source-subvol (not (%valid-snapshot-subvol-p source-subvol)))
    (error "Invalid OS snapshot :source-subvol ~S" source-subvol))
  (let* ((path (%btrfs-descriptor-path provider id))
         (state (%btrfs-read-state provider))
         (active (getf state :active))
         (src (or source-subvol (%btrfs-running-subvol)
                  (and active (getf (%btrfs-read-descriptor provider active) :subvol))
                  "@root"))
         (bin (or (%find-executable '("btrfs")) (error "Missing btrfs utility")))
         (restore (%btrfs-restore-subvol id))
         (boot (format nil "@snapshots/~A" id))
         (desc (list :id id :subvol boot :description (or description "")
                     :created-at (get-universal-time) :pinned (not (null pinned))
                     :metadata (list :source-subvol src :restore-subvol restore
                                     :restore-id (%world-token)))))
    (when (%exists-p path) (error "OS snapshot ~A already exists" id))
    (%with-btrfs-top
     provider
     (lambda (top)
       (let ((from (format nil "~A/~A" top src))
             (point (format nil "~A/~A" top restore))
             (clone (format nil "~A/~A" top boot))
             (created nil))
         (dolist (name '("@snapshots" "@restore-points"))
           (let ((root (format nil "~A/~A" top name)))
             (unless (%exists-p root) (%btrfs-subvolume bin "create" root))
             (unless (%world-subvolume-p root)
               (error "Invalid snapshot namespace ~A" root))))
         (when (or (%exists-p clone) (%exists-p point))
           (error "Boot clone or restore point already exists for ~A" id))
         ;; Keep a pristine recovery point even after the bootable clone
         ;; acquires logs, package updates and configuration changes.
         (unwind-protect
              (progn
                (if prepare
                    (progn
                      ;; Populate only a private snapshot, then seal it before
                      ;; creating the separate writable boot clone.
                      (%btrfs-subvolume bin "snapshot" from point)
                      (push point created)
                      (funcall prepare point)
                      (%world-btrfs "property" "set" "-ts" point "ro" "true"))
                    (progn
                      (%btrfs-subvolume bin "snapshot" "-r" from point)
                      (push point created)))
                (%btrfs-subvolume bin "snapshot" point clone)
                (push clone created)
                (%btrfs-write-sexp-atomic path desc)
                (setf created nil))
           (dolist (tree created)
             (ignore-errors (%btrfs-subvolume bin "delete" tree)))))))
    (%btrfs-hydrate-snapshot id desc state)))

(defmethod provider-activate-snapshot ((provider btrfs-snapshot-provider) id
                                       &key (trial t) (max-trial-boots 2))
  (%btrfs-activate provider id trial max-trial-boots))

(defun %btrfs-activate (provider id trial max-trial-boots &optional host-trial)
  (unless (%valid-snapshot-id-p id)
    (error "Invalid OS snapshot id ~S" id))
  (let ((desc (%btrfs-read-descriptor provider id)))
    (unless desc
      (error "OS snapshot ~A not found" id))
    (let* ((state (%btrfs-read-state provider))
           (max-boots (max 1 (if (integerp max-trial-boots) max-trial-boots 2)))
           (unhealthy (remove id (getf state :unhealthy) :test #'string=))
           (new-state (list :slot :os
                            :active id
                            :known-good (if trial (getf state :known-good) id)
                            :trial (if trial id nil)
                            :trial-boot-attempts 0
                            :max-trial-boots (if trial max-boots (or (getf state :max-trial-boots) 2))
                            :unhealthy unhealthy
                            :last-rollback (getf state :last-rollback))))
      (when host-trial (setf (getf new-state :host-trial) host-trial))
      (%btrfs-write-sexp-atomic (%btrfs-state-path provider) new-state)
      (%btrfs-hydrate-snapshot id desc new-state))))

(defmethod provider-confirm-snapshot ((provider btrfs-snapshot-provider))
  (let* ((state (%btrfs-read-state provider))
         (active (getf state :active))
         (desc (and active (%btrfs-read-descriptor provider active))))
    (unless (and active desc)
      (error "No active OS snapshot found to confirm"))
    (let ((new-state (list :slot :os
                           :active active
                           :known-good active
                           :trial nil
                           :trial-boot-attempts 0
                           :max-trial-boots (or (getf state :max-trial-boots) 2)
                           :unhealthy (remove active (getf state :unhealthy) :test #'string=)
                           :last-rollback (getf state :last-rollback))))
      (%btrfs-write-sexp-atomic (%btrfs-state-path provider) new-state)
      (%btrfs-hydrate-snapshot active desc new-state))))

(defmethod provider-rollback-snapshot ((provider btrfs-snapshot-provider) &key id)
  (when (and id (not (%valid-snapshot-id-p id)))
    (error "Invalid rollback OS snapshot id ~S" id))
  (let* ((state (%btrfs-read-state provider))
         (old-active (getf state :active))
         (target (or id (getf state :known-good))))
    (unless target
      (error "No known-good OS snapshot available for rollback"))
    (unless (%btrfs-read-descriptor provider target)
      (error "Target rollback OS snapshot ~A not found" target))
    (let ((new-state (list :slot :os
                           :active target
                           :known-good (getf state :known-good)
                           :trial nil
                           :trial-boot-attempts 0
                           :max-trial-boots (or (getf state :max-trial-boots) 2)
                           :unhealthy (getf state :unhealthy)
                           :last-rollback (list :from old-active :to target :reason :manual-rollback))))
      (%btrfs-write-sexp-atomic (%btrfs-state-path provider) new-state)
      (list :slot :os :from old-active :to target :rolled-back t))))

(defmethod provider-delete-snapshot ((provider btrfs-snapshot-provider) id)
  (unless (%valid-snapshot-id-p id)
    (error "Invalid OS snapshot id ~S" id))
  (let* ((state (%btrfs-read-state provider))
         (desc (%btrfs-read-descriptor provider id)))
    (unless desc
      (error "OS snapshot ~A not found" id))
    (when (equal id (%btrfs-running-id provider))
      (error "Refusing to delete running OS snapshot ~A" id))
    (when (and (stringp (getf state :active)) (string= id (getf state :active)))
      (error "Refusing to delete active OS snapshot ~A" id))
    (when (and (stringp (getf state :known-good)) (string= id (getf state :known-good)))
      (error "Refusing to delete known-good OS snapshot ~A" id))
    (when (and (stringp (getf state :trial)) (string= id (getf state :trial)))
      (error "Refusing to delete trial OS snapshot ~A" id))
    (when (getf desc :pinned)
      (error "Refusing to delete pinned OS snapshot ~A" id))
    (let ((subvol (getf desc :subvol)))
      (when (string= subvol "@root")
        (error "Refusing to delete baseline @root subvolume for snapshot ~A" id))
      (let ((btrfs-bin (%find-executable '("btrfs"))))
        (unless btrfs-bin
          (error "Cannot delete OS snapshot ~A: btrfs binary not found" id))
        (%with-btrfs-top
         provider
         (lambda (top)
           ;; Derive the paired path from the checked ID. Metadata alone
           ;; never authorizes deletion of another subvolume.
           (let* ((point (%btrfs-restore-subvol id))
                  (paired (equal point (getf (getf desc :metadata) :restore-subvol))))
             (dolist (tree (if paired (list subvol point) (list subvol)))
               (let ((path (format nil "~A/~A" top tree)))
                 (when (%exists-p path) (%btrfs-subvolume btrfs-bin "delete" path)))))))))
    (let ((dir (%btrfs-descriptor-dir provider id)))
      (when (%exists-p dir)
        (%delete-tree dir)))
    (when (member id (getf state :unhealthy) :test #'string=)
      (let ((new-state (copy-list state)))
        (setf (getf new-state :unhealthy) (remove id (getf state :unhealthy) :test #'string=))
        (%btrfs-write-sexp-atomic (%btrfs-state-path provider) new-state)))
    (list :deleted t :id id)))

(defun %snapshot-protected-p (snap)
  (or (os-snapshot-active-p snap)
      (os-snapshot-known-good-p snap)
      (os-snapshot-trial-p snap)
      (os-snapshot-pinned-p snap)
      (string= (os-snapshot-subvol snap) "@root")))

(defmethod provider-prune-snapshots ((provider btrfs-snapshot-provider) &key (keep 5))
  (unless (and (integerp keep) (>= keep 0))
    (error "Invalid :keep ~S (expected non-negative integer)" keep))
  (let* ((all (provider-list-snapshots provider))
         (candidates (remove (%btrfs-running-id provider) (remove-if #'%snapshot-protected-p all)
                             :key #'os-snapshot-id :test #'equal))
         (to-delete (reverse (nthcdr keep (sort candidates #'%snapshot-newer-p))))
         (deleted nil))
    (when to-delete
      (unless (%find-executable '("btrfs"))
        (error "Cannot prune OS snapshots: btrfs binary not found"))
      (%with-btrfs-top
       provider
       (lambda (top)
         (declare (ignore top))
         (dolist (snap to-delete)
           (let ((id (os-snapshot-id snap)))
             (provider-delete-snapshot provider id)
             (push id deleted))))))
    (nreverse deleted)))
