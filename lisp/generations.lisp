(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Pillar 2: On-Disk Generation Authoring
;;;
;;; The layout cl-init reads, under a root (default /var/lib/lilac/generations):
;;;   <root>/<slot>/<id>/generation.sexp  one immutable descriptor per generation
;;;   <root>/<slot>/state.sexp            which ids are active, known-good, trial
;;;
;;; cl-init owns service slot transitions. Hostd keeps independent per-user
;;; desktop selections in <root>/desktop/~users/<uid>/state.sexp, outside
;;; all generation snapshots. Pruning never writes any ledger.
;;; ---------------------------------------------------------------------------

(defvar *default-generations-root* "/var/lib/lilac/generations"
  "Directory holding one subdirectory per generation slot.")

(define-condition os-generation-error (simple-error) ()
  (:documentation "A slot, id, descriptor or generation file cannot be used."))

(defun %generation-error (control &rest arguments)
  (error 'os-generation-error :format-control control :format-arguments arguments))

(defmacro %with-file-errors (&body body)
  `(handler-case (progn ,@body)
     ((or file-error stream-error sb-posix:syscall-error) (cause)
       (%generation-error "~A" cause))))

;;; Slots and ids become path components here and inside PID 1, so they are
;;; limited to [A-Za-z0-9._-] with no ".." anywhere.

(defun %slug-p (value)
  (and (stringp value) (<= 1 (length value) 128)
       (string/= value ".") (not (search ".." value))
       (every (lambda (ch)
                (or (char<= #\a ch #\z) (char<= #\A ch #\Z) (char<= #\0 ch #\9) (find ch "._-")))
              value)))

(defun %slot-keyword (slot)
  "Return SLOT's keyword and its directory name, or NIL unless SLOT is a
non-NIL symbol or a string naming a safe slug. Case is not significant: cl-init
upcases the keyword and downcases the directory."
  (let ((name (typecase slot
                (null nil)
                (symbol (symbol-name slot))
                (string slot))))
    (when (%slug-p name)
      (values (intern (string-upcase name) :keyword) (string-downcase name)))))

(defun %slot-directory (root slot)
  "Return SLOT's directory under ROOT as an absolute native namestring, and its keyword."
  (multiple-value-bind (keyword name) (%slot-keyword slot)
    (unless keyword
      (%generation-error "Invalid generation slot ~S" slot))
    (let ((root (merge-pathnames
                 (if (pathnamep root)
                     root
                     (sb-ext:parse-native-namestring root nil *default-pathname-defaults*
                                                     :as-directory t)))))
      (values (format nil "~A/~A" (string-right-trim "/" (sb-ext:native-namestring root)) name)
              keyword))))

;;; Files. Paths are native namestrings handed to the kernel as they are, so a
;;; root containing * or [ is not mistaken for a wild pathname.

(defun %exists-p (path)
  (handler-case (progn (sb-posix:lstat path) t)
    (sb-posix:syscall-error (failure)
      (unless (member (sb-posix:syscall-errno failure) (list sb-posix:enoent sb-posix:enotdir))
        (error failure)))))

(defun %directory-entries (path)
  "Names in directory PATH, or NIL when it does not exist."
  (when (%exists-p path)
    (let ((directory (sb-posix:opendir path)))
      (unwind-protect
           (loop for entry = (sb-posix:readdir directory)
                 until (sb-alien:null-alien entry)
                 for name = (sb-posix:dirent-name entry)
                 unless (member name '("." "..") :test #'string=)
                   collect name)
        (sb-posix:closedir directory)))))

(defun %delete-tree (path)
  "Remove PATH and everything below it. Symbolic links are removed, never followed."
  (cond ((sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
         (dolist (name (%directory-entries path))
           (%delete-tree (format nil "~A/~A" path name)))
         (sb-posix:rmdir path))
        (t (sb-posix:unlink path))))

(sb-alien:define-alien-routine ("flock" %generation-flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defun %call-with-generation-lock (directory function)
  "Serialize publication, selection, fork and prune against the same slot.
Use the directory fd so locking does not create a visible generation."
  (let ((fd (sb-posix:open directory (logior sb-posix:o-directory sb-posix:o-nofollow))))
    (unwind-protect
         (progn
           (unless (zerop (%generation-flock fd 6)) ; LOCK_EX | LOCK_NB
             (%generation-error "Generation slot busy: ~A" directory))
           (funcall function))
      (sb-posix:close fd))))

(defun %generation-sync-directory (directory)
  (let ((fd (sb-posix:open directory (logior sb-posix:o-directory sb-posix:o-nofollow))))
    (unwind-protect (sb-posix:fsync fd)
      (sb-posix:close fd))))

(defvar *data-readtable*
  (let ((readtable (copy-readtable nil)))
    (set-macro-character #\# (lambda (stream char)
                               (declare (ignore stream char))
                               (error "# syntax is not data"))
                         t readtable)
    readtable)
  "The standard readtable without # syntax: no #., #S, #n= or #n(...).")

(defun %read-data-file (path)
  "Return the first form in PATH and T, or NIL and NIL when PATH is absent.
Nothing is evaluated. Unreadable contents signal OS-GENERATION-ERROR."
  (with-open-file (in (sb-ext:parse-native-namestring path)
                      :external-format :utf-8 :if-does-not-exist nil)
    (when in
      (handler-case
          (with-standard-io-syntax
            (let ((*read-eval* nil)
                  (*readtable* *data-readtable*)
                  (*package* (find-package :cl-lblm)))
              (values (read in) t)))
        (error (cause)
          (%generation-error "~A is not readable data: ~A" path cause))))))

(defun %write-data-file (path form)
  "Replace PATH with FORM in one step: a reader sees the old file or the new one."
  (let ((temporary (format nil "~A.tmp.~D" path (sb-posix:getpid))))
    (ensure-directories-exist (sb-ext:parse-native-namestring path))
    (unwind-protect
         (progn
           (with-open-file (out (sb-ext:parse-native-namestring temporary)
                                :direction :output :if-exists :supersede
                                :external-format :utf-8)
             (with-standard-io-syntax
               (let ((*print-readably* nil)
                     (*package* (find-package :cl-lblm)))
                 (format out "~S~%" form)))
             (finish-output out)
             (sb-posix:fsync (sb-sys:fd-stream-fd out)))
           (sb-posix:rename temporary path))
      (when (%exists-p temporary)
        (sb-posix:unlink temporary)))))

;;; Descriptors and state

(defun %portable-data-p (value)
  "True when VALUE reads back unchanged here and in cl-init, whatever packages
either side has: keywords, T, NIL, strings, finite reals, and conses of those."
  (let ((budget 4096))                  ; also ends the walk of a circular list
    (labels ((walk (value)
               (typecase value
                 ((or keyword boolean string rational) t)
                 (float (not (or (sb-ext:float-infinity-p value) (sb-ext:float-nan-p value))))
                 (cons (and (plusp (decf budget)) (walk (car value)) (walk (cdr value)))))))
      (walk value))))

(defun %command-p (value)
  (and (consp value) (%string-list-p value) (plusp (length (first value)))
       (notany (lambda (argument) (find (code-char 0) argument)) value)))

(defun %read-descriptor (directory id)
  "Return the descriptor plist of generation ID, or NIL when it has none that
cl-init would accept. Such directories are not generations and are left alone."
  (unless (and (%slug-p id)
               (ignore-errors
                 (and (sb-posix:s-isdir
                       (sb-posix:stat-mode (sb-posix:lstat (format nil "~A/~A" directory id))))
                      (sb-posix:s-isreg
                       (sb-posix:stat-mode
                        (sb-posix:lstat (format nil "~A/~A/generation.sexp" directory id)))))))
    (return-from %read-descriptor nil))
  (let ((descriptor (handler-case (%read-data-file
                                   (format nil "~A/~A/generation.sexp" directory id))
                      (os-generation-error () nil))))
    (and (consp descriptor) (%proper-list-p descriptor) (%plist-p descriptor)
         (or (null (getf descriptor :id)) (equal id (getf descriptor :id)))
         (%command-p (getf descriptor :command))
         (typep (getf descriptor :description) '(or null string))
         (typep (getf descriptor :created-at) '(or null (integer 0 *)))
         (%proper-list-p (getf descriptor :metadata)) (%plist-p (getf descriptor :metadata))
         descriptor)))

(defun %read-state (directory slot)
  "Return SLOT's state with cl-init's defaults filled in, or NIL when it has
no state.sexp yet. A state that cannot be trusted signals OS-GENERATION-ERROR."
  (multiple-value-bind (state present) (%read-data-file (format nil "~A/state.sexp" directory))
    (when present
      (unless (and (%proper-list-p state) (%plist-p state)
                   (every (lambda (key) (or (null (getf state key)) (%slug-p (getf state key))))
                          '(:active :known-good :trial :previous-good :trial-token))
                   (typep (getf state :trial-failures) '(or null (integer 0 *)))
                   (typep (getf state :max-trial-failures) '(or null (integer 1 *)))
                   (typep (getf state :grace-seconds) '(or null (real (0))))
                   (%string-list-p (getf state :unhealthy)))
        (%generation-error "Malformed state.sexp for slot ~S" slot))
      (list :slot slot :active (getf state :active) :known-good (getf state :known-good)
            :trial (getf state :trial) :trial-failures (or (getf state :trial-failures) 0)
            :max-trial-failures (or (getf state :max-trial-failures) 2)
            :grace-seconds (or (getf state :grace-seconds) 15.0)
            :unhealthy (getf state :unhealthy)
            :previous-good (getf state :previous-good)
            :trial-token (getf state :trial-token)))))

(defun %staged-generation (slot id descriptor state)
  "The OS-GENERATION cl-init would report for this descriptor under STATE."
  (flet ((named-by (key) (equal id (getf state key))))
    (let ((trial (named-by :trial))
          (known-good (named-by :known-good))
          (unhealthy (and (member id (getf state :unhealthy) :test #'string=) t)))
      (make-instance 'os-generation
                     :slot slot :id id :command (getf descriptor :command)
                     :description (or (getf descriptor :description) "")
                     :status (cond (trial :trial) (unhealthy :unhealthy)
                                   (known-good :known-good) (t :available))
                     :active-p (named-by :active) :known-good-p known-good
                     :trial-p trial :unhealthy-p unhealthy
                     :created-at (getf descriptor :created-at)
                     :metadata (getf descriptor :metadata)))))

;;; Public authoring operations

(defun stage-os-generation (slot id command
                            &key (root *default-generations-root*) description metadata
                              (set-known-good nil) (created-at (get-universal-time)))
  "Write generation ID of SLOT under ROOT and return it as an OS-GENERATION.
COMMAND is the argv cl-init will run. DESCRIPTION is a string, METADATA a plist
of keywords, booleans, strings, numbers and lists of those.

The descriptor appears in one step and is never overwritten: staging an id
that exists signals OS-GENERATION-ERROR. The first generation staged in a slot
becomes its active and known-good one. Later ones are only made available,
unless SET-KNOWN-GOOD, which replaces the slot's state with a fresh one naming
ID as active and known-good. Do that while cl-init is not running, and use
ACTIVATE-OS-GENERATION on a live system."
  (check-type description (or null string))
  (check-type created-at (integer 0 *))
  (%with-file-errors
    (multiple-value-bind (directory slot) (%slot-directory root slot)
      (unless (%slug-p id)
        (%generation-error "Invalid generation id ~S" id))
      (unless (%command-p command)
        (%generation-error "Generation command must be a list of strings naming a program: ~S"
                           command))
      (unless (and (%portable-data-p metadata) (%plist-p metadata))
        (%generation-error "Generation metadata must be a plist of plain data"))
      (let ((descriptor (list :id id :command command :description description
                              :created-at created-at :metadata metadata))
            (state (unless set-known-good (%read-state directory slot)))
            (path (format nil "~A/~A/generation.sexp" directory id)))
        (when (%exists-p path)
          (%generation-error "Generation ~A is already staged in slot ~S" id slot))
        (%write-data-file path descriptor)
        (unless state
          (setf state (list :slot slot :active id :known-good id :trial nil
                            :trial-failures 0 :max-trial-failures 2 :grace-seconds 15.0
                            :unhealthy nil))
          (%write-data-file (format nil "~A/state.sexp" directory) state))
        (%staged-generation slot id descriptor state)))))

(defun read-staged-generations (slot &key (root *default-generations-root*))
  "Return the generations staged for SLOT under ROOT as OS-GENERATION objects
ordered by id, as cl-init lists them, and SLOT's state plist as a second value
(NIL when the slot has no state.sexp). Files are read as data: nothing in them
is evaluated. Directories without a valid descriptor are skipped, as cl-init
skips them. A malformed state.sexp signals OS-GENERATION-ERROR."
  (%with-file-errors
    (multiple-value-bind (directory slot) (%slot-directory root slot)
      (let ((state (%read-state directory slot)))
        (values (loop for id in (sort (remove-if-not #'%slug-p (%directory-entries directory))
                                      #'string<)
                      for descriptor = (%read-descriptor directory id)
                      when descriptor
                        collect (%staged-generation slot id descriptor state))
                state)))))

(defun %pinned-ids (directory slot)
  "The ids SLOT's state names as active, known-good or trial, read afresh."
  (let ((state (or (%read-state directory slot)
                   (%generation-error "Slot ~S has no state.sexp, so its active generation ~
                                       is unknown: refusing to prune" slot))))
    (remove nil (list (getf state :active) (getf state :known-good) (getf state :trial)
                      (getf state :previous-good)))))

(defun %newer-p (a b)
  (let ((created-a (or (os-generation-created-at a) 0))
        (created-b (or (os-generation-created-at b) 0)))
    (or (> created-a created-b)
        (and (= created-a created-b) (string> (os-generation-id a) (os-generation-id b))))))

(defun %prune-slot (directory slot root keep)
  (let ((generations (read-staged-generations slot :root root)))
    (when generations (%pinned-ids directory slot))
    (let ((protected (when (eq slot :desktop) (%world-extra-pins root directory))))
      ;; Preserve every existing edge. A parent of a newly pruned leaf may
      ;; become eligible on the next invocation, never before that leaf.
      (dolist (gen generations)
        (let ((parent (getf (os-generation-metadata gen) :parent)))
          (when (%slug-p parent) (pushnew parent protected :test #'equal))))
      ;; "~" is not a slug character, so tombstones are invisible to readers.
      (dolist (name (%directory-entries directory))
        (when (and (> (length name) 8) (string= "~pruning" name :start2 (- (length name) 8))
                   (%slug-p (subseq name 0 (- (length name) 8))))
          (%world-delete-tree (format nil "~A/~A" directory name))))
      (loop for gen in (reverse (nthcdr keep (sort generations #'%newer-p)))
            for id = (os-generation-id gen)
            for path = (format nil "~A/~A" directory id)
            for tombstone = (format nil "~A~~pruning" path)
            unless (or (member id protected :test #'equal)
                       (member id (%pinned-ids directory slot) :test #'equal))
              do (if (%world-subvolume-p path)
                     ;; Btrfs removes the name in one operation, including for
                     ;; read-only snapshots that the kernel refuses to rename.
                     (%world-delete-tree path)
                     (progn
                       (sb-posix:rename path tombstone)
                       (%world-delete-tree tombstone)))
              and collect id))))

(defun prune-os-generations (slot &key (root *default-generations-root*) (keep 3))
  "Remove old unreferenced generations, oldest first. Preserve the KEEP newest,
all active, known-good and trial selections, ancestors, and desktop workspaces.
A missing or malformed ledger prevents pruning. Never follow symbolic links."
  (check-type keep (integer 0 *))
  (%with-file-errors
    (multiple-value-bind (directory slot) (%slot-directory root slot)
      (when (%exists-p directory)
        (%call-with-generation-lock directory
          (lambda () (%prune-slot directory slot root keep)))))))
