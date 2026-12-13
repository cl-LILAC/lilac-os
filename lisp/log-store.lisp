(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Phase 3: Persistent Rotating Structured Log Store & /dev/kmsg Parser
;;;
;;; Pure, socket-free storage engine used by lilac-logd (and directly unit-
;;; testable). Stores canonical pure-data s-expression lines in bounded rotating
;;; segments under STORE-DIR (default /var/log/lilac) with *READ-EVAL* strictly
;;; NIL and crash-tolerant partial-line recovery on load.
;;; ---------------------------------------------------------------------------

(defparameter *default-log-store-dir* "/var/log/lilac")

(defun %level-rank (level)
  (case level
    (:debug 10)
    (:info  20)
    (:warn  30)
    (:error 40)
    (otherwise 20)))

(defun %normalize-log-level (level)
  (cond
    ((member level '(:debug :info :warn :error)) level)
    ((eq level :warning) :warn)
    ((symbolp level)
     (let ((k (intern (string-upcase (symbol-name level)) :keyword)))
       (if (member k '(:debug :info :warn :error)) k :info)))
    (t :info)))

(defun %normalize-log-keyword (val default)
  (cond
    ((keywordp val) val)
    ((and (symbolp val) (not (null val)))
     (intern (string-upcase (symbol-name val)) :keyword))
    ((and (stringp val) (> (length val) 0))
     (intern (string-upcase val) :keyword))
    (t default)))

(defun %strip-wire-newlines (str)
  "Replace CR/LF inside strings with spaces so newline-delimited s-expr segments and wire frames never split."
  (substitute-if #\Space (lambda (ch) (or (char= ch #\Newline) (char= ch #\Return))) str))

(defun %sanitize-log-value (value &optional (depth 0))
  "Ensure VALUE prints cleanly as pure single-line *READ-EVAL* NIL data without package qualifiers."
  (cond
    ((>= depth 6) nil)
    ((or (null value) (eq value t) (keywordp value) (numberp value))
     value)
    ((stringp value)
     (%strip-wire-newlines value))
    ((symbolp value)
     (intern (symbol-name value) :keyword))
    ((consp value)
     (cons (%sanitize-log-value (car value) (1+ depth))
           (%sanitize-log-value (cdr value) (1+ depth))))
    (t
     (%strip-wire-newlines (princ-to-string value)))))

(defclass log-store ()
  ((dir               :initarg :dir               :reader   log-store-dir)
   (max-segment-bytes :initarg :max-segment-bytes :reader   log-store-max-segment-bytes
                      :initform (* 1024 1024))
   (max-segments      :initarg :max-segments      :reader   log-store-max-segments
                      :initform 8)
   (memory-capacity   :initarg :memory-capacity   :reader   log-store-memory-capacity
                      :initform 2048)
   (next-seq          :initarg :next-seq          :accessor %log-store-next-seq          :initform 1)
   (total-entries     :initarg :total-entries     :accessor log-store-total-entries      :initform 0)
   (current-seg-index :initarg :current-seg-index :accessor %log-store-current-seg-index :initform 1)
   (current-seg-bytes :initarg :current-seg-bytes :accessor %log-store-current-seg-bytes :initform 0)
   (recent-buffer     :accessor %log-store-recent-buffer)
   (recent-head       :accessor %log-store-recent-head  :initform 0)
   (recent-count      :accessor %log-store-recent-count :initform 0))
  (:documentation "Bounded rotating persistent structured s-expression log store."))

(defun %segment-path (dir index)
  (format nil "~A/seg-~6,'0D.sexp" (string-right-trim "/" dir) index))

(defun %parse-segment-index (pathname)
  (let* ((name (pathname-name pathname))
         (type (pathname-type pathname)))
    (when (and (stringp name)
               (stringp type)
               (string= type "sexp")
               (>= (length name) 5)
               (string= (subseq name 0 4) "seg-"))
      (let ((digits (subseq name 4)))
        (when (and (> (length digits) 0)
                   (every #'digit-char-p digits))
          (parse-integer digits))))))

(defun %list-segment-files (dir)
  "Return sorted list of (INDEX . PATHNAME) for existing seg-*.sexp files under DIR."
  (let ((clean (string-right-trim "/" dir))
        (acc '()))
    (when (probe-file clean)
      (dolist (p (directory (make-pathname :directory (pathname-directory
                                                       (pathname (format nil "~A/" clean)))
                                           :name :wild :type "sexp")))
        (let ((idx (%parse-segment-index p)))
          (when idx
            (push (cons idx p) acc)))))
    (sort acc #'< :key #'car)))

(defun %ring-push-entry (store entry)
  (let* ((buf (%log-store-recent-buffer store))
         (cap (length buf))
         (idx (%log-store-recent-head store)))
    (setf (aref buf idx) entry
          (%log-store-recent-head store) (mod (1+ idx) cap)
          (%log-store-recent-count store) (min cap (1+ (%log-store-recent-count store))))))

(defun %read-segment-entries (path)
  "Read all valid s-expression plists from PATH (*READ-EVAL* NIL), ignoring corrupt/truncated lines."
  (let ((entries '()))
    (handler-case
        (with-open-file (in path :direction :input :external-format :utf-8)
          (loop for line = (read-line in nil nil)
                while line do
                  (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
                    (when (> (length trimmed) 0)
                      (let ((form (handler-case
                                      (let ((*read-eval* nil)
                                            (*package* (find-package :keyword)))
                                        (read-from-string trimmed))
                                    (error () nil))))
                        (when (and (%plist-p form)
                                   (stringp (getf form :message)))
                          (push form entries)))))))
      (error () nil))
    (nreverse entries)))

(defun %hydrate-log-store (store)
  "Reload existing segments from disk into the in-memory ring and recover next sequence number."
  (let ((segs (%list-segment-files (log-store-dir store)))
        (max-seq 0)
        (count 0))
    (dolist (pair segs)
      (dolist (entry (%read-segment-entries (cdr pair)))
        (let ((seq (getf entry :seq)))
          (when (and (integerp seq) (> seq max-seq))
            (setf max-seq seq)))
        (%ring-push-entry store entry)
        (incf count)))
    (setf (%log-store-next-seq store) (1+ max-seq)
          (log-store-total-entries store) count)
    (if segs
        (let* ((last-pair (car (last segs)))
               (size (handler-case
                         (with-open-file (in (cdr last-pair) :element-type '(unsigned-byte 8))
                           (file-length in))
                       (error () 0))))
          (setf (%log-store-current-seg-index store) (car last-pair)
                (%log-store-current-seg-bytes store) size))
        (setf (%log-store-current-seg-index store) 1
              (%log-store-current-seg-bytes store) 0))))

(defun make-log-store (&key (dir *default-log-store-dir*)
                         (max-segment-bytes (* 1024 1024))
                         (max-segments 8)
                         (memory-capacity 2048))
  "Create or open a persistent rotating LOG-STORE at DIR."
  (let ((store (make-instance 'log-store
                              :dir (string-right-trim "/" dir)
                              :max-segment-bytes (max 256 max-segment-bytes)
                              :max-segments (max 1 max-segments)
                              :memory-capacity (max 16 memory-capacity))))
    (setf (%log-store-recent-buffer store)
          (make-array (log-store-memory-capacity store) :initial-element nil))
    (ensure-directories-exist (format nil "~A/." (log-store-dir store)))
    (%hydrate-log-store store)
    store))

(defun %prune-old-segments (store)
  (let* ((segs (%list-segment-files (log-store-dir store)))
         (excess (- (length segs) (log-store-max-segments store))))
    (when (> excess 0)
      (dolist (pair (subseq segs 0 excess))
        (ignore-errors (delete-file (cdr pair)))))))

(defun %serialize-log-entry-line (entry)
  (let* ((*print-pretty* nil)
         (*print-circle* nil)
         (*print-readably* nil)
         (*package* (find-package :keyword)))
    (format nil "~S~%" entry)))

(defun append-log-entry (store &key (source :app) (level :info) (subsystem :system)
                                 (message "") data (timestamp (get-universal-time)))
  "Append one structured log entry to STORE (rotating segments if needed) and return its plist."
  (let* ((seq (%log-store-next-seq store))
         (entry (list :seq seq
                      :timestamp (if (integerp timestamp) timestamp (get-universal-time))
                      :source (%normalize-log-keyword source :app)
                      :level (%normalize-log-level level)
                      :subsystem (%normalize-log-keyword subsystem :system)
                      :message (%strip-wire-newlines
                                (if (stringp message) message (princ-to-string message)))
                      :data (%sanitize-log-value data)))
         (line (%serialize-log-entry-line entry))
         (octets (sb-ext:string-to-octets line :external-format :utf-8))
         (nbytes (length octets)))
    (incf (%log-store-next-seq store))
    (incf (log-store-total-entries store))
    (%ring-push-entry store entry)
    ;; Rotate before appending if current segment would exceed max-segment-bytes
    (when (and (> (%log-store-current-seg-bytes store) 0)
               (> (+ (%log-store-current-seg-bytes store) nbytes)
                  (log-store-max-segment-bytes store)))
      (incf (%log-store-current-seg-index store))
      (setf (%log-store-current-seg-bytes store) 0))
    (let ((path (%segment-path (log-store-dir store) (%log-store-current-seg-index store))))
      (ensure-directories-exist path)
      (handler-case
          (with-open-file (out path
                               :direction :output
                               :element-type '(unsigned-byte 8)
                               :if-exists :append
                               :if-does-not-exist :create)
            (write-sequence octets out)
            (finish-output out))
        (error () nil))
      (incf (%log-store-current-seg-bytes store) nbytes)
      (%prune-old-segments store))
    entry))

(defun %entry-matches-p (entry &key source min-level subsystem since until
                                 contains data-key data-value after-seq)
  (and (or (null after-seq)
           (and (integerp (getf entry :seq)) (> (getf entry :seq) after-seq)))
       (or (null source)
           (eq (getf entry :source) (%normalize-log-keyword source source)))
       (or (null min-level)
           (>= (%level-rank (getf entry :level))
               (%level-rank (%normalize-log-level min-level))))
       (or (null subsystem)
           (eq (getf entry :subsystem) (%normalize-log-keyword subsystem subsystem)))
       (or (null since)
           (and (integerp (getf entry :timestamp)) (>= (getf entry :timestamp) since)))
       (or (null until)
           (and (integerp (getf entry :timestamp)) (<= (getf entry :timestamp) until)))
       (or (null contains)
           (and (stringp (getf entry :message))
                (search (string-downcase contains)
                        (string-downcase (getf entry :message)))))
       (or (null data-key)
           (let ((d (getf entry :data)))
             (and (%plist-p d)
                  (let ((k (%normalize-log-keyword data-key data-key)))
                    (if data-value
                        (equal (getf d k) (%sanitize-log-value data-value))
                        (not (eq (getf d k :%absent%) :%absent%)))))))))

(defun %all-disk-entries (store)
  (let ((acc '()))
    (dolist (pair (%list-segment-files (log-store-dir store)))
      (dolist (e (%read-segment-entries (cdr pair)))
        (push e acc)))
    (nreverse acc)))

(defun %ring-entries (store)
  (let* ((buf (%log-store-recent-buffer store))
         (cap (length buf))
         (cnt (%log-store-recent-count store))
         (start (mod (- (%log-store-recent-head store) cnt) cap))
         (acc '()))
    (dotimes (i cnt)
      (let ((e (aref buf (mod (+ start i) cap))))
        (when e (push e acc))))
    (nreverse acc)))

(defun query-log-store (store &key (limit 100) source min-level subsystem
                                since until contains data-key data-value after-seq)
  "Query STORE returning up to LIMIT matching entry plists in chronological order.
Scans in-memory ring when sufficient; falls back to disk segments when older entries
may exist outside the hot ring."
  (let* ((need-disk (> (log-store-total-entries store) (%log-store-recent-count store)))
         (entries (if need-disk (%all-disk-entries store) (%ring-entries store)))
         (matched (remove-if-not
                   (lambda (e)
                     (%entry-matches-p e
                                       :source source
                                       :min-level min-level
                                       :subsystem subsystem
                                       :since since
                                       :until until
                                       :contains contains
                                       :data-key data-key
                                       :data-value data-value
                                       :after-seq after-seq))
                   entries)))
    (if (and limit (> (length matched) limit))
        (nthcdr (- (length matched) limit) matched)
        matched)))

(defun log-store-stats (store)
  "Return summary plist of STORE's entry counts, segments, and disk usage."
  (let* ((segs (%list-segment-files (log-store-dir store)))
         (disk-bytes 0))
    (dolist (pair segs)
      (incf disk-bytes
            (handler-case
                (with-open-file (in (cdr pair) :element-type '(unsigned-byte 8))
                  (file-length in))
              (error () 0))))
    (list :store-dir (log-store-dir store)
          :total-entries (log-store-total-entries store)
          :in-memory (%log-store-recent-count store)
          :next-seq (%log-store-next-seq store)
          :segments (length segs)
          :disk-bytes disk-bytes)))

;;; ---------------------------------------------------------------------------
;;; Linux /dev/kmsg Line Parser (pure & unit-testable)
;;; Format: "<priority>,<seq>,<usec>,<flags>;<message>\n" (optional " KEY=VAL" lines)
;;; ---------------------------------------------------------------------------

(defun parse-kmsg-line (line)
  "Parse a Linux /dev/kmsg record string into a structured plist, or NIL if malformed."
  (when (stringp line)
    (let* ((first-nl (position #\Newline line))
           (head (if first-nl (subseq line 0 first-nl) line))
           (semi (position #\; head)))
      (when (and semi (> semi 0))
        (let* ((meta (subseq head 0 semi))
               (msg (string-trim '(#\Return #\Newline) (subseq head (1+ semi))))
               (c1 (position #\, meta))
               (c2 (and c1 (position #\, meta :start (1+ c1))))
               (c3 (and c2 (position #\, meta :start (1+ c2))))
               (pri (ignore-errors (parse-integer meta :end (or c1 (length meta)))))
               (kseq (and c1 (ignore-errors (parse-integer meta :start (1+ c1) :end c2))))
               (usec (and c2 (ignore-errors (parse-integer meta :start (1+ c2) :end c3)))))
          (when (integerp pri)
            (let* ((severity (logand pri 7))
                   (facility (ash pri -3))
                   (level (cond
                            ((<= severity 3) :error)
                            ((= severity 4)  :warn)
                            ((<= severity 6) :info)
                            (t               :debug))))
              (list :source :kernel
                    :level level
                    :subsystem :kernel
                    :message msg
                    :data (list :kmsg-seq kseq
                                :kmsg-usec usec
                                :facility facility
                                :severity severity)))))))))
