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
  ((dir                :initarg :dir               :reader   log-store-dir)
   (max-segment-bytes  :initarg :max-segment-bytes :reader   log-store-max-segment-bytes
                       :initform (* 1024 1024))
   (max-segments       :initarg :max-segments      :reader   log-store-max-segments
                       :initform 8)
   (memory-capacity    :initarg :memory-capacity   :reader   log-store-memory-capacity
                       :initform 2048)
   (next-seq           :initarg :next-seq          :accessor %log-store-next-seq          :initform 1)
   (total-entries      :initarg :total-entries     :accessor log-store-total-entries      :initform 0)
   (current-seg-index  :initarg :current-seg-index :accessor %log-store-current-seg-index :initform 1)
   (current-seg-bytes  :initarg :current-seg-bytes :accessor %log-store-current-seg-bytes :initform 0)
   (current-seg-stream :accessor %log-store-current-seg-stream :initform nil)
   (recent-buffer      :accessor %log-store-recent-buffer)
   (recent-head        :accessor %log-store-recent-head  :initform 0)
   (recent-count       :accessor %log-store-recent-count :initform 0)
   (disk-query-reads   :accessor %log-store-disk-query-reads :initform 0)
   (prune-count        :accessor %log-store-prune-count      :initform 0))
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

(defun %map-segment-entries (path fn)
  "Stream valid s-expression entry plists from PATH (*READ-EVAL* NIL), calling FN on each.
Ignores blank, corrupt, or truncated lines without retaining the full file in RAM."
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
                        (funcall fn form)))))))
    (error () nil))
  nil)

(defun %read-segment-entries (path)
  "Read all valid s-expression plists from PATH (*READ-EVAL* NIL), ignoring corrupt/truncated lines."
  (let ((entries '()))
    (%map-segment-entries path (lambda (form) (push form entries)))
    (nreverse entries)))

(defun close-log-store (store)
  "Flush and close any open active segment output stream on STORE."
  (when store
    (let ((out (%log-store-current-seg-stream store)))
      (when out
        (setf (%log-store-current-seg-stream store) nil)
        (ignore-errors (finish-output out))
        (ignore-errors (close out)))))
  store)

(defun %ensure-segment-stream (store)
  "Return STORE's persistent active segment output stream, opening it on demand."
  (let ((out (%log-store-current-seg-stream store)))
    (if (and out (open-stream-p out))
        out
        (let ((path (%segment-path (log-store-dir store)
                                   (%log-store-current-seg-index store))))
          (ensure-directories-exist path)
          (setf (%log-store-current-seg-stream store)
                (open path
                      :direction :output
                      :element-type '(unsigned-byte 8)
                      :if-exists :append
                      :if-does-not-exist :create))))))

(defun %prune-old-segments (store)
  (incf (%log-store-prune-count store))
  (let* ((segs (%list-segment-files (log-store-dir store)))
         (excess (- (length segs) (log-store-max-segments store))))
    (when (> excess 0)
      (dolist (pair (subseq segs 0 excess))
        (ignore-errors (delete-file (cdr pair)))))))

(defun %hydrate-log-store (store)
  "Reload existing segments from disk into the in-memory ring and recover next sequence number."
  (let ((segs (%list-segment-files (log-store-dir store)))
        (max-seq 0)
        (count 0))
    (dolist (pair segs)
      (%map-segment-entries
       (cdr pair)
       (lambda (entry)
         (let ((seq (getf entry :seq)))
           (when (and (integerp seq) (> seq max-seq))
             (setf max-seq seq)))
         (%ring-push-entry store entry)
         (incf count))))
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
    (%prune-old-segments store)
    store))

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
         (nbytes (length octets))
         (rotated nil))
    (incf (%log-store-next-seq store))
    (incf (log-store-total-entries store))
    (%ring-push-entry store entry)
    ;; Rotate before appending if current segment would exceed max-segment-bytes
    (when (and (> (%log-store-current-seg-bytes store) 0)
               (> (+ (%log-store-current-seg-bytes store) nbytes)
                  (log-store-max-segment-bytes store)))
      (close-log-store store)
      (incf (%log-store-current-seg-index store))
      (setf (%log-store-current-seg-bytes store) 0
            rotated t))
    (handler-case
        (let ((out (%ensure-segment-stream store)))
          (write-sequence octets out)
          (finish-output out))
      (error ()
        (close-log-store store)))
    (incf (%log-store-current-seg-bytes store) nbytes)
    (when rotated
      (%prune-old-segments store))
    entry))

(defun %make-entry-matcher (&key source min-level subsystem since until
                               contains data-key data-value after-seq)
  "Compile normalized filter criteria into a closure matching a log entry plist."
  (let ((norm-source (and source (%normalize-log-keyword source source)))
        (min-rank (and min-level (%level-rank (%normalize-log-level min-level))))
        (norm-sub (and subsystem (%normalize-log-keyword subsystem subsystem)))
        (needle (and contains (string-downcase contains)))
        (norm-dk (and data-key (%normalize-log-keyword data-key data-key)))
        (has-dv (not (null data-value)))
        (norm-dv (and data-key data-value (%sanitize-log-value data-value))))
    (lambda (entry)
      (and (or (null after-seq)
               (and (integerp (getf entry :seq)) (> (getf entry :seq) after-seq)))
           (or (null norm-source)
               (eq (getf entry :source) norm-source))
           (or (null min-rank)
               (>= (%level-rank (getf entry :level)) min-rank))
           (or (null norm-sub)
               (eq (getf entry :subsystem) norm-sub))
           (or (null since)
               (and (integerp (getf entry :timestamp)) (>= (getf entry :timestamp) since)))
           (or (null until)
               (and (integerp (getf entry :timestamp)) (<= (getf entry :timestamp) until)))
           (or (null needle)
               (and (stringp (getf entry :message))
                    (search needle (string-downcase (getf entry :message)))))
           (or (null norm-dk)
               (let ((d (getf entry :data)))
                 (and (%plist-p d)
                      (if has-dv
                          (equal (getf d norm-dk) norm-dv)
                          (not (eq (getf d norm-dk :%absent%) :%absent%))))))))))

(defun %entry-matches-p (entry &key source min-level subsystem since until
                                 contains data-key data-value after-seq)
  (funcall (%make-entry-matcher :source source
                                :min-level min-level
                                :subsystem subsystem
                                :since since
                                :until until
                                :contains contains
                                :data-key data-key
                                :data-value data-value
                                :after-seq after-seq)
           entry))

(defun %all-disk-entries (store)
  (let ((acc '()))
    (dolist (pair (%list-segment-files (log-store-dir store)))
      (%map-segment-entries (cdr pair) (lambda (e) (push e acc))))
    (nreverse acc)))

(defun %recent-matches (store pred limit)
  "Walk backwards from the newest entry. PUSH restores chronological order."
  (let* ((buf (%log-store-recent-buffer store))
         (cap (length buf))
         (head (%log-store-recent-head store))
         (matches nil)
         (found 0))
    (loop for offset from 1 to (%log-store-recent-count store)
          for entry = (aref buf (mod (- head offset) cap))
          when (funcall pred entry)
            do (push entry matches)
               (incf found)
               (when (and limit (>= found limit)) (return)))
    matches))

(defun %oldest-recent-entry (store)
  (let ((count (%log-store-recent-count store))
        (buf (%log-store-recent-buffer store)))
    (when (plusp count)
      (aref buf (mod (- (%log-store-recent-head store) count) (length buf))))))

(defun query-log-store (store &key (limit 100) source min-level subsystem
                                since until contains data-key data-value after-seq)
  "Query STORE returning up to LIMIT matching entry plists in chronological order.
Serves from the in-memory hot ring whenever sufficient without touching disk; when
older entries are genuinely required, streams disk segments newest-to-oldest and
retains only matching entries up to LIMIT."
  (when (and limit (<= limit 0))
    (return-from query-log-store nil))
  (let* ((pred (%make-entry-matcher :source source
                                    :min-level min-level
                                    :subsystem subsystem
                                    :since since
                                    :until until
                                    :contains contains
                                    :data-key data-key
                                    :data-value data-value
                                    :after-seq after-seq))
         (ring-matched (%recent-matches store pred limit))
         (ring-len (length ring-matched))
         (has-older-on-disk (> (log-store-total-entries store) (%log-store-recent-count store)))
         (oldest-ring (%oldest-recent-entry store))
         (oldest-seq (and oldest-ring (getf oldest-ring :seq)))
         (oldest-ts (and oldest-ring (getf oldest-ring :timestamp))))
    ;; Fast path: hot ring is complete for this query — zero disk I/O.
    (when (or (not has-older-on-disk)
              (and limit (>= ring-len limit))
              (and (integerp after-seq) (integerp oldest-seq) (>= after-seq (1- oldest-seq)))
              (and (integerp since) (integerp oldest-ts) (> since oldest-ts)))
      (return-from query-log-store ring-matched))
    ;; Slow path: stream older disk segments newest-to-oldest, stopping once LIMIT is filled.
    (incf (%log-store-disk-query-reads store))
    (let ((remaining (when limit (- limit ring-len)))
          (older-chunks '()))
      (dolist (pair (nreverse (%list-segment-files (log-store-dir store))))
        (let ((seg-matches '())
              (seg-match-count 0)
              (seg-max-seq nil))
          (%map-segment-entries
           (cdr pair)
           (lambda (entry)
             (let ((seq (getf entry :seq)))
               (when (and (integerp seq) (or (null seg-max-seq) (> seq seg-max-seq)))
                 (setf seg-max-seq seq))
               (unless (and (integerp oldest-seq) (integerp seq) (>= seq oldest-seq))
                 (when (funcall pred entry)
                   (push entry seg-matches)
                   (incf seg-match-count)
                   (when (and remaining (> seg-match-count (* 2 remaining)))
                     (setf (cdr (nthcdr (1- remaining) seg-matches)) nil
                           seg-match-count remaining)))))))
          (when (and remaining (> seg-match-count remaining))
            (setf (cdr (nthcdr (1- remaining) seg-matches)) nil
                  seg-match-count remaining))
          (when seg-matches
            (push (nreverse seg-matches) older-chunks)
            (when remaining
              (decf remaining seg-match-count)))
          (when (or (and remaining (<= remaining 0))
                    (and (integerp after-seq) (integerp seg-max-seq) (<= seg-max-seq after-seq)))
            (return))))
      (let ((result (nconc (loop for chunk in older-chunks nconc chunk) ring-matched)))
        (if (and limit (> (length result) limit))
            (nthcdr (- (length result) limit) result)
            result)))))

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
