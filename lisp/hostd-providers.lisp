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

(defclass linux-network-provider (network-provider)
  ((sys-net-dir       :initarg :sys-net-dir       :reader linux-net-sys-dir
                      :initform "/sys/class/net")
   (resolv-conf-path  :initarg :resolv-conf-path  :reader linux-net-resolv-conf-path
                      :initform "/etc/resolv.conf")
   (auto-dhcp-p       :initarg :auto-dhcp-p       :reader linux-net-auto-dhcp-p
                      :initform t)
   (dhcp-timeout      :initarg :dhcp-timeout      :reader linux-net-dhcp-timeout
                      :initform 15)
   (last-dhcp-results :accessor %linux-net-last-dhcp-results :initform nil))
  (:default-initargs :name :linux-network :domain :network)
  (:documentation "Privileged Linux networking provider backed by /sys/class/net, iproute2, and dhcpcd."))

(defun make-linux-network-provider (&key (sys-net-dir "/sys/class/net")
                                      (resolv-conf-path "/etc/resolv.conf")
                                      (auto-dhcp t)
                                      (dhcp-timeout 15))
  (check-type sys-net-dir string)
  (check-type resolv-conf-path string)
  (check-type dhcp-timeout (integer 1 300))
  (make-instance 'linux-network-provider
                 :sys-net-dir sys-net-dir
                 :resolv-conf-path resolv-conf-path
                 :auto-dhcp-p (and auto-dhcp t)
                 :dhcp-timeout dhcp-timeout))

(defmethod provider-capabilities ((provider linux-network-provider))
  '(:network-links :network-routes :network-dns :network-control :network-dhcp))

(defmethod provider-health ((provider linux-network-provider))
  (let ((sys-ok (not (null (probe-file (linux-net-sys-dir provider)))))
        (ip-bin (%find-executable '("ip")))
        (dhcp-bin (%find-executable '("dhcpcd" "dhclient" "udhcpc"))))
    (list :healthy-p (and sys-ok t)
          :details (list :sys-net-dir (linux-net-sys-dir provider)
                         :sys-net-present-p sys-ok
                         :ip-binary ip-bin
                         :dhcp-binary dhcp-bin
                         :resolv-conf (linux-net-resolv-conf-path provider)
                         :auto-dhcp-p (linux-net-auto-dhcp-p provider)
                         :auto-dhcp-results (%linux-net-last-dhcp-results provider)))))

(defmethod provider-list-links ((provider linux-network-provider))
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
    (sort links #'string< :key #'os-network-link-name)))

(defmethod provider-list-routes ((provider linux-network-provider))
  (declare (ignore provider))
  (let ((ip-bin (%find-executable '("ip"))))
    (unless ip-bin
      (return-from provider-list-routes nil))
    (handler-case
        (multiple-value-bind (code out)
            (%run-program-capture ip-bin '("-o" "route" "show"))
          (if (zerop code)
              (parse-ip-route-output out)
              nil))
      (error () nil))))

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
    (provider-get-dns provider)))

(defun %ethernet-link-p (link)
  (let ((name (os-network-link-name link))
        (flags (os-network-link-flags link)))
    (and (not (member :loopback flags))
         (stringp name)
         (or (and (>= (length name) 3) (string= (subseq name 0 3) "eth"))
             (and (>= (length name) 2) (string= (subseq name 0 2) "en"))))))

(defmethod provider-start ((provider linux-network-provider))
  (when (linux-net-auto-dhcp-p provider)
    (let ((results '()))
      (handler-case
          (dolist (link (provider-list-links provider))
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
      (setf (%linux-net-last-dhcp-results provider) (nreverse results))))
  t)

(defmethod provider-stop ((provider linux-network-provider))
  (declare (ignore provider))
  t)
