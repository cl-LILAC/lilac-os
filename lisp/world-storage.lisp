(in-package #:cl-lblm)

;;; Hostd owns all parents, descriptors, and selection ledgers. Only
;;; <worlds>/<uid>/<base> is editable. Personal generations under
;;; desktop/~users/<uid> are deliberately invisible to cl-init's slot scanner.

(defun %world-user-directory (slot-dir uid)
  (format nil "~A/~~users/~D" slot-dir uid))

(defun %world-work-root (root uid)
  (let* ((trim (string-right-trim "/" (namestring root)))
         (slash (position #\/ trim :from-end t))
         (base (if (and slash (string= "generations" trim :start2 (1+ slash)))
                   (subseq trim 0 slash)
                   trim)))
    (format nil "~A/worlds/~D" base uid)))

(defun %world-token ()
  (with-open-file (stream "/dev/urandom" :element-type '(unsigned-byte 8))
    (with-output-to-string (s)
      (dotimes (n 16) (format s "~2,'0X" (read-byte stream))))))

(defun %world-safe-directory (path)
  "Create missing directories without accepting a symlink or an untrusted parent."
  (unless (and (%valid-session-abs-path-p path) (string/= path "/"))
    (%generation-error "Invalid world directory ~S" path))
  (let ((current ""))
    (dolist (part (%split-char path #\/))
      (when (plusp (length part))
        (setf current (format nil "~A/~A" current part))
        (handler-case (sb-posix:mkdir current #o755)
          (sb-posix:syscall-error (c)
            (unless (= (sb-posix:syscall-errno c) sb-posix:eexist) (error c))))
        (let* ((st (sb-posix:lstat current))
               (mode (sb-posix:stat-mode st)))
          (unless (and (sb-posix:s-isdir mode)
                       (member (sb-posix:stat-uid st) (list 0 (sb-posix:geteuid)))
                       (or (zerop (logand mode #o022))
                           (and (logtest mode #o1000) (string/= current path))))
            (%generation-error "Unsafe world directory ~A" current))))))
  path)

(defun %world-btrfs-p (directory)
  (string= "btrfs"
           (string-trim '(#\Return #\Newline)
                        (nth-value 1 (%build-run "stat" (list "-f" "-c" "%T" "--" directory)
                                                :stage :world-storage)))))

(defun %world-subvolume-p (path)
  (let ((st (sb-posix:lstat path)))
    ;; Btrfs subvolume roots have inode 256. Verify the filesystem as
    ;; another filesystem may also have an ordinary directory at inode 256.
    (and (sb-posix:s-isdir (sb-posix:stat-mode st))
         (= 256 (sb-posix:stat-ino st)) (%world-btrfs-p path))))

(defun %world-btrfs (&rest args)
  (%build-run "btrfs" args :stage :world-storage))

(defun %world-create-tree (path storage)
  (ecase storage
    (:btrfs (%world-btrfs "subvolume" "create" path))
    (:directory (sb-posix:mkdir path #o755))))

(defun %world-publish-sealed (tree destination storage)
  "Publish under a protected parent. A subvolume already marked read-only
cannot be moved across directories on every supported kernel. Snapshot
directly at the final name so there is no writable publication window."
  (when (%exists-p destination)
    (%generation-error "World destination already exists: ~A" destination))
  (ecase storage
    (:btrfs (%world-btrfs "subvolume" "snapshot" "-r" tree destination))
    (:directory (sb-posix:rename tree destination))))

(defun %world-delete-tree (path)
  (if (%world-subvolume-p path)
      (%world-btrfs "subvolume" "delete" path)
      (%delete-tree path)))

(defmacro %with-world-staging ((dir tree parent) &body body)
  "Keep unpublished bytes under a fresh mode-0700 parent, including when
a nested subvolume has already been chowned for its eventual user."
  `(let* ((,dir (format nil "~A/~~staging-~A" ,parent (%world-token)))
          (,tree (format nil "~A/tree" ,dir)))
     (sb-posix:mkdir ,dir #o700)
     (unwind-protect (progn ,@body)
       (when (%exists-p ,tree) (%world-delete-tree ,tree))
       (%delete-tree ,dir))))

;;; Open with O_PATH first, so a FIFO or device can't cause side effects.
;;; Read only through that fd after checking type and owner. The Linux statx
;;; ABI supplies nanosecond ctime and mtime on every supported target.

(sb-alien:define-alien-routine ("statx" %world-statx) sb-alien:int
  (fd sb-alien:int) (name sb-alien:c-string) (flags sb-alien:int)
  (mask sb-alien:unsigned-int) (buf sb-alien:system-area-pointer))

(defun %world-file-stamp (fd)
  (let ((buf (make-array 256 :element-type '(unsigned-byte 8))))
    (sb-sys:with-pinned-objects (buf)
      (let ((sap (sb-sys:vector-sap buf)))
        (unless (zerop (%world-statx fd "" #x1000 #x7ff sap)) ; AT_EMPTY_PATH, BASIC_STATS
          (%generation-error "Cannot identify world input"))
        (list (sb-sys:sap-ref-64 sap #x20) (sb-sys:sap-ref-64 sap #x28)
              (sb-sys:sap-ref-64 sap #x60) (sb-sys:sap-ref-32 sap #x68)
              (sb-sys:sap-ref-64 sap #x70) (sb-sys:sap-ref-32 sap #x78))))))

(defmacro %with-world-input ((fd st ref path) &body body)
  `(let ((,fd (sb-posix:open ,path (logior #o10000000 sb-posix:o-nofollow)))) ; O_PATH
     (unwind-protect
          (let ((,st (sb-posix:fstat ,fd))
                (,ref (format nil "/proc/self/fd/~D" ,fd)))
            ,@body)
       (sb-posix:close ,fd))))

(defconstant +world-max-expanded+ (* 4 1024 1024 1024))
(defconstant +world-max-entries+ 100000)

(defun %world-copy-regular (source destination size mode)
  (let ((buf (make-array (min 131072 (1+ size)) :element-type '(unsigned-byte 8))))
    (with-open-file (in (sb-ext:parse-native-namestring source)
                        :element-type '(unsigned-byte 8))
      (with-open-file (out (sb-ext:parse-native-namestring destination)
                           :direction :output :element-type '(unsigned-byte 8)
                           :if-exists :error)
        (loop for count = (read-sequence buf in)
              while (plusp count)
              do (when (minusp (decf size count))
                   (%generation-error "Input grew while copying"))
                 (write-sequence buf out :end count))
        (unless (zerop size) (%generation-error "Input changed while copying"))))
    (sb-posix:chmod destination mode)))

(defun %world-copy-delivery (source destination uid limit)
  (unless (and (stringp source) (plusp (length source))
               (not (find #\Nul source))
               (or (null uid) (%valid-session-abs-path-p source)))
    (%generation-error "Invalid generation delivery path"))
  (%with-world-input (fd st ref source)
    (unless (and (sb-posix:s-isreg (sb-posix:stat-mode st))
                 (or (null uid)
                     (and (= uid (sb-posix:stat-uid st))
                          (logtest #o400 (sb-posix:stat-mode st))))
                 (<= 1 (sb-posix:stat-size st) limit))
      (%generation-error "Expected a bounded, peer-owned regular file at ~A" source))
    (let ((stamp (%world-file-stamp fd)))
      (%world-copy-regular ref destination (sb-posix:stat-size st) #o600)
      (unless (equal stamp (%world-file-stamp fd))
        (%generation-error "Delivery changed while copying ~A" source)))))

(defun %world-stage-delivery (source dir proof uid &optional (limit (* 2 1024 1024 1024)))
  (let ((path (format nil "~A/bundle.tar.zst" dir)))
    (%world-copy-delivery source path uid limit)
    (when (eq (getf proof :type) :registry)
      (loop for suffix in '(".index.sexp" ".index.sexp.sig")
            for limit in (list (* 8 1024 1024) 8192)
            do (%world-copy-delivery (concatenate 'string source suffix)
                                     (concatenate 'string path suffix) uid limit)))
    path))

(defun %world-valid-link-p (relative target)
  (and (member relative '("bin/side2" "bin/side2ctl") :test #'equal)
       (equal target "side2d")))

(defun %world-regular-mode (mode)
  (if (logtest mode #o111) #o755 #o644))

(defun %world-walk-tree (root &key copy-to uid)
  "Validate a tree and optionally copy it to a private directory. Each descent
uses an open parent fd and a single O_NOFOLLOW component. Never traverse a
user-controlled link, device or hard link. Return a change inventory."
  (let ((inventory nil) (total 0) (count 0) (device nil))
    (labels ((walk (path relative depth)
               (when (or (> depth 64) (> (incf count) +world-max-entries+))
                 (%generation-error "Too many files or directories in world"))
               (%with-world-input (fd st ref path)
                 (let* ((mode (sb-posix:stat-mode st))
                        (dest (when copy-to (format nil "~A/~A" copy-to relative))))
                   (unless device (setf device (sb-posix:stat-dev st)))
                   (unless (and (= device (sb-posix:stat-dev st))
                                (or (null uid) (= uid (sb-posix:stat-uid st))))
                     (%generation-error "Foreign owner or mount in world at ~A" relative))
                   (push (cons relative (%world-file-stamp fd)) inventory)
                   (cond
                     ((sb-posix:s-isdir mode)
                      (when (and dest (plusp depth)) (sb-posix:mkdir dest #o755))
                      (dolist (name (sort (%directory-entries ref) #'string<))
                        (walk (format nil "~A/~A" ref name)
                              (if (zerop depth) name (format nil "~A/~A" relative name))
                              (1+ depth))))
                     ((and (sb-posix:s-isreg mode) (= 1 (sb-posix:stat-nlink st)))
                      (when (> (incf total (sb-posix:stat-size st)) +world-max-expanded+)
                        (%generation-error "World exceeds expanded size limit"))
                      (when dest
                        (%world-copy-regular ref dest (sb-posix:stat-size st)
                                             (%world-regular-mode mode))))
                     ((and (sb-posix:s-islnk mode)
                           (%world-valid-link-p relative (sb-posix:readlink path)))
                      (when dest (sb-posix:symlink "side2d" dest)))
                     (t (%generation-error "Unsupported file or link in world at ~A" relative)))))))
      (walk root "" 0))
    inventory))

;;; Inspect real archive headers and copy only the data of regular files.
;;; Never let tar metadata restore permissions, owners, capabilities, devices,
;;; or hard links. Delay the two allowed relative links until extraction ends.

(sb-alien:define-alien-routine ("archive_read_new" %ar-new) sb-alien:system-area-pointer)
(sb-alien:define-alien-routine ("archive_read_support_filter_zstd" %ar-zstd) sb-alien:int
  (ar sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_read_support_format_tar" %ar-tar) sb-alien:int
  (ar sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_read_open_filename" %ar-open) sb-alien:int
  (ar sb-alien:system-area-pointer) (path sb-alien:c-string) (size sb-alien:unsigned-long))
(sb-alien:define-alien-routine ("archive_read_next_header" %ar-next) sb-alien:int
  (ar sb-alien:system-area-pointer) (entry (* sb-alien:system-area-pointer)))
(sb-alien:define-alien-routine ("archive_read_data_into_fd" %ar-copy) sb-alien:int
  (ar sb-alien:system-area-pointer) (fd sb-alien:int))
(sb-alien:define-alien-routine ("archive_error_string" %ar-error) sb-alien:c-string
  (ar sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_read_free" %ar-free) sb-alien:int
  (ar sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_entry_pathname" %ar-name) sb-alien:c-string
  (entry sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_entry_mode" %ar-mode) sb-alien:unsigned-int
  (entry sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_entry_size" %ar-size) sb-alien:long-long
  (entry sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_entry_hardlink" %ar-hardlink) sb-alien:c-string
  (entry sb-alien:system-area-pointer))
(sb-alien:define-alien-routine ("archive_entry_symlink" %ar-symlink) sb-alien:c-string
  (entry sb-alien:system-area-pointer))

(defun %world-archive-check (ar status)
  (unless (zerop status)
    (%build-error :verify-archive "Cannot read archive: ~A" (%ar-error ar))))

(defun %world-archive-name (raw)
  (unless (and (stringp raw) (<= 1 (length raw) 4096)
               (not (some (lambda (ch) (< (char-code ch) 32)) raw)))
    (%build-error :verify-archive "Invalid archive pathname"))
  (let* ((name (string-right-trim "/" raw))
         (parts (%split-char name #\/)))
    (unless (and (%slug-p (first parts)) (<= (length parts) 65)
                 (notany (lambda (part) (member part '("" "." "..") :test #'equal)) parts))
      (%build-error :verify-archive "Invalid bundle entry ~S" raw))
    (values (first parts) (and (cdr parts) (subseq name (1+ (length (first parts))))))))

(defun %world-extract-archive (path tree)
  (sb-alien:load-shared-object "libarchive.so.13")
  (let ((ar (%ar-new)) (top nil) (links nil) (total 0)
        (seen (make-hash-table :test #'equal)))
    (when (zerop (sb-sys:sap-int ar)) (%build-error :verify-archive "Cannot allocate tar reader"))
    (unwind-protect
         (progn
           (%world-archive-check ar (%ar-zstd ar))
           (%world-archive-check ar (%ar-tar ar))
           (%world-archive-check ar (%ar-open ar path 131072))
           (sb-alien:with-alien ((entry sb-alien:system-area-pointer))
             (loop for status = (%ar-next ar (sb-alien:addr entry))
                   until (= 1 status) ; ARCHIVE_EOF
                   do (%world-archive-check ar status)
                      (multiple-value-bind (head relative) (%world-archive-name (%ar-name entry))
                        (unless top (setf top head))
                        (let* ((mode (%ar-mode entry))
                               (size (%ar-size entry))
                               (target (and relative (format nil "~A/~A" tree relative))))
                          (unless (and (string= top head)
                                       (not (gethash relative seen))
                                       (< (hash-table-count seen) +world-max-entries+)
                                       (not (%ar-hardlink entry))
                                       (not (member relative '("generation.sexp" ".lilac/base.sexp")
                                                    :test #'equal))
                                       (<= 0 size +world-max-expanded+)
                                       (<= (incf total size) +world-max-expanded+))
                            (%build-error :verify-archive "Invalid or duplicate archive entry ~S"
                                          (%ar-name entry)))
                          (setf (gethash relative seen) t)
                          (cond
                            ((and (sb-posix:s-isdir mode) (zerop size))
                             (when target (%build-ensure-dir target #o755)))
                            ((and target (sb-posix:s-islnk mode) (zerop size)
                                  (%world-valid-link-p relative (%ar-symlink entry)))
                             (push target links))
                            ((and target (sb-posix:s-isreg mode))
                             (ensure-directories-exist (sb-ext:parse-native-namestring target))
                             (let ((fd (sb-posix:open target
                                                      (logior sb-posix:o-wronly sb-posix:o-excl
                                                              sb-posix:o-creat sb-posix:o-nofollow)
                                                      #o600)))
                               (unwind-protect
                                    (progn
                                      (%world-archive-check ar (%ar-copy ar fd))
                                      (unless (= size (sb-posix:stat-size (sb-posix:fstat fd)))
                                        (%build-error :verify-archive "Wrong size for ~A" relative)))
                                 (sb-posix:close fd)))
                             (sb-posix:chmod target (%world-regular-mode mode)))
                            (t (%build-error :verify-archive "Unsupported archive entry ~S"
                                             (%ar-name entry)))))))))
      (%ar-free ar))
    (dolist (path links)
      (unless (and (gethash "bin/side2d" seen)
                   (%build-file-p (format nil "~A/bin/side2d" tree)))
        (%build-error :verify-archive "Missing side2d symlink target"))
      (sb-posix:symlink "side2d" path))
    (or top (%build-error :verify-archive "Empty archive"))))

(defun %world-read-manifest (tree slot top)
  (let* ((path (format nil "~A/bundle-manifest.sexp" tree))
         (exe (format nil "~A/generix-desktop" tree))
         (side2 (format nil "~A/bin/side2d" tree))
         (cadrlet (format nil "~A/bin/cadrlet" tree)))
    (unless (and (%build-file-p exe) (%build-file-p path)
                 (<= 1 (%build-file-size path) 262144))
      (%build-error :install-bundle "Missing desktop executable or invalid bundle manifest"))
    (sb-posix:chmod exe #o755)
    (when (%build-file-p side2) (sb-posix:chmod side2 #o755))
    (when (%build-file-p cadrlet) (sb-posix:chmod cadrlet #o755))
    (with-open-file (in (sb-ext:parse-native-namestring path) :external-format :utf-8)
      (with-standard-io-syntax
        (let* ((*read-eval* nil) (*readtable* (%make-strict-policy-readtable))
               (data (read in)))
          (unless (and (%portable-data-p data) (%proper-list-p data) (%plist-p data)
                       (eq :eof (read in nil :eof))
                       (eql (getf data :format) 1)
                       (eq slot (getf data :slot))
                       (equal top (getf data :id))
                       (equal "generix-desktop" (getf data :executable))
                       (typep (getf data :description) '(or null string))
                       (typep (getf data :created-at) '(or null (integer 0 *))))
            (%build-error :install-bundle "Bundle manifest does not match ~S/~A" slot top))
          data)))))

;;; Immutable publication and personal selection ledgers.

(defun %world-check-id (id)
  (unless (and (%slug-p id) (char/= #\- (char id 0))
               (not (eql 0 (search "state.sexp" id))))
    (%generation-error "Invalid desktop generation id ~S" id))
  id)

(defun %world-private-directory (path uid)
  (%world-safe-directory path)
  (cond ((= uid (sb-posix:geteuid)) (sb-posix:chmod path #o700))
        ((zerop (sb-posix:geteuid))
         ;; Grant traverse/read to this exact uid without handing over the
         ;; parent. A primary group is not necessarily private to its user.
         (%build-run "setfacl" (list "--set" (format nil "u::rwx,u:~D:r-x,g::---,m::r-x,o::---" uid)
                                     "--" path)
                     :stage :world-storage))
        (t (%generation-error "Cannot stage another user's world")))
  path)

(defun %world-lookup (slot-dir uid id &key global)
  "Return a descriptor and its containing slot directory. Never consider a
personal generation when resolving the system ledger, including at root login."
  (%world-check-id id)
  (when (and (not global) uid (plusp uid))
    (let* ((personal (%world-user-directory slot-dir uid))
           (desc (%read-descriptor personal id)))
      (when desc
        (unless (eql uid (getf (getf desc :metadata) :owner-uid))
          (%generation-error "Mismatched generation owner for ~A" id))
        (return-from %world-lookup (values desc personal)))))
  (let ((desc (%read-descriptor slot-dir id)))
    (unless (and desc (null (getf (getf desc :metadata) :owner-uid)))
      (%generation-error "No accessible generation ~A" id))
    (values desc slot-dir)))

(defun %world-checked-tree (descriptor path id)
  "A signed delivery and an intact installation are independent facts.
Check the installed files before launch or deriving a child. Legacy
descriptors without a tree hash remain explicitly untracked."
  (let ((expected (getf (getf descriptor :metadata) :tree-sha256)))
    (when expected
      (unless (and (%reg-hex64-p expected)
                   (equal expected (handler-case (world-tree-sha256 path)
                                     (error () nil))))
        (%generation-error "Desktop ~A has changed since installation or cannot be verified" id)))))

(defun %world-check-launch (slot-dir uid id &key global)
  (multiple-value-bind (descriptor directory) (%world-lookup slot-dir uid id :global global)
    (let* ((metadata (getf descriptor :metadata))
           (arch (getf metadata :arch))
           (requires (getf metadata :abi-requires)))
      (when (or arch requires)
        (multiple-value-bind (ok reasons)
            (check-generation-abi requires :entry-arch arch)
          (unless ok
            (%generation-error "Desktop ~A is incompatible with this host: ~{~A~^, ~}" id reasons))))
      (%world-checked-tree descriptor (format nil "~A/~A" directory id) id)
      id)))

(defun %world-base-identity (slot-dir uid id)
  (multiple-value-bind (desc dir) (%world-lookup slot-dir uid id)
    (let* ((path (format nil "~A/~A" dir id))
           (meta (getf desc :metadata)))
      (%world-checked-tree desc path id)
      (values (or (getf meta :bundle-sha256) (getf meta :tree-sha256)
                  (world-tree-sha256 path))
              path))))

(defun %world-selection (slot-dir uid)
  "Return selection, backing directory and a flag for a personal ledger."
  (let* ((personal (and uid (plusp uid) (%world-user-directory slot-dir uid)))
         (state (and personal (%read-state personal :desktop))))
    (if state (values state personal t)
        (values (%read-state slot-dir :desktop) slot-dir nil))))

(defun %world-write-ledger (directory state)
  (%write-data-file (format nil "~A/state.sexp" directory) state)
  (%generation-sync-directory directory)
  state)

(defun %world-published-state (slot id existing activate trial set-good)
  (cond
    ((or (null existing) set-good)
     (list :slot slot :active id :known-good id :trial nil
           :trial-failures 0 :max-trial-failures 2 :grace-seconds 15.0 :unhealthy nil))
    (activate
     (setf (getf existing :known-good)
           (if trial (or (getf existing :known-good) (getf existing :active)) id)
           (getf existing :active) id
           (getf existing :trial) (and trial id)
           (getf existing :trial-token) (and trial (%world-token))
           (getf existing :trial-failures) 0
           (getf existing :unhealthy) (remove id (getf existing :unhealthy) :test #'equal))
     existing)
    (t existing)))

(defun %world-install-descriptor (manifest verified tree storage final-dir id uid)
  (let* ((provenance (world-manifest-metadata manifest verified))
         (metadata (append
                    (list :compositor :generix :self-contained t :working-dir final-dir
                          :arch (getf manifest :arch) :git-revs (getf manifest :git-revs)
                          :shims (getf manifest :shims)
                          :has-side2-p (and (%build-file-p (format nil "~A/bin/side2d" tree)) t)
                          :has-sameboy-p (and (%build-file-p (format nil "~A/lib/libsameboy.so" tree)) t)
                          :storage storage :owner-uid uid :tree-sha256 (world-tree-sha256 tree))
                    provenance)))
    (unless (and (%portable-data-p metadata) (%plist-p metadata))
      (%build-error :install-bundle "Malformed generation metadata"))
    (list :id id :command (list (format nil "~A/generix-desktop" final-dir))
          :description (or (getf manifest :description) "Installed LILAC generation bundle")
          :created-at (or (getf manifest :created-at) (get-universal-time))
          :metadata metadata)))

(defun %world-install-locked (slot-dir slot archive id uid peer-uid proof
                              activate trial set-good on-progress &key replica)
  (let* ((directory (if uid (%world-private-directory (%world-user-directory slot-dir uid) uid)
                        slot-dir))
         (storage (if (%world-btrfs-p directory) :btrfs :directory)))
    (%with-world-staging (stage tree directory)
      (%emit-build-progress on-progress :verify-archive 1 3 :running "Checking private bundle copy")
      (let* ((path (%world-stage-delivery archive stage proof peer-uid))
             (verified (verify-world-bundle path proof)))
        ;; Only the private receiver supplies REPLICA, after authenticating its
        ;; own sealed input. No public install request accepts this argument.
        (when replica
          (unless (and uid (null proof) (null peer-uid)
                       (equal (getf replica :desktop) id)
                       (equal (getf verified :bundle-sha256) (getf replica :digest)))
            (%build-error :install-bundle "Replica archive does not match the signed manifest"))
          (setf verified (list :origin :replica :slot :desktop :id id
                               :bundle-sha256 (getf replica :digest)
                               :peer (getf replica :sender) :replica-id (getf replica :id))))
        (%emit-build-progress on-progress :extract-bundle 2 3 :running "Extracting desktop bundle")
        (%world-create-tree tree storage)
        (sb-posix:chmod tree #o755)
        (let* ((top (%world-extract-archive path tree))
               (target (%world-check-id (or id top)))
               (final (format nil "~A/~A" directory target))
               (manifest (%world-read-manifest tree slot top))
               (existing (if uid (%world-selection slot-dir uid) (%read-state directory slot))))
          (when (or (%exists-p final)
                    (and uid (%exists-p (format nil "~A/~A" slot-dir target))))
            (%build-error :install-bundle "Generation ~A already exists in slot ~S" target slot))
          (when (and proof (not (equal target top)))
            (%build-error :install-bundle "Cannot rename a verified generation"))
          (when (eq (getf verified :origin) :local)
            (unless (and uid (equal (getf manifest :parent-sha256)
                                    (%world-base-identity slot-dir uid (getf manifest :parent))))
              (%build-error :install-bundle "Local generation does not match its installed parent")))
          (let* ((desc (%world-install-descriptor manifest verified tree storage final target uid))
                 ;; Personal installs are inert until a separate, explicit trial.
                 (state (if uid existing
                            (%world-published-state slot target existing activate trial set-good))))
            (%write-data-file (format nil "~A/generation.sexp" tree) desc)
            (%generation-sync-directory tree)
            (%world-publish-sealed tree final storage)
            (%generation-sync-directory directory)
            (when (and (null uid) (or (null existing) set-good activate))
              (%world-write-ledger directory state))
            (%emit-build-progress on-progress :install-bundle 3 3 :done
                                  (format nil "Installed ~(~A~)/~A" slot target))
            (%staged-generation slot target desc state)))))))

;;; Editable forks and frozen builder inputs.

(defun %world-base-record (id digest)
  (list :format 1 :base id :digest digest))

(defun %world-check-base (directory id digest)
  ;; The editable record is for discovery, never an authority. The caller
  ;; already resolved the parent and digest from protected generation data.
  (let ((meta (format nil "~A/.lilac" directory)))
    (%with-world-input (dir-fd dir-st ref meta)
      (unless (sb-posix:s-isdir (sb-posix:stat-mode dir-st))
        (%generation-error "Invalid working metadata directory"))
      (%with-world-input (fd st file (format nil "~A/base.sexp" ref))
        (unless (and (sb-posix:s-isreg (sb-posix:stat-mode st))
                     (<= 1 (sb-posix:stat-size st) 4096)
                     (equal (%world-base-record id digest) (%read-data-file file)))
          (%generation-error "The working copy is not bound to ~A" id))))))

(defun %world-check-workspace (path uid)
  (let ((st (sb-posix:lstat path)))
    (unless (and (sb-posix:s-isdir (sb-posix:stat-mode st))
                 (= uid (sb-posix:stat-uid st)))
      (%generation-error "Invalid workspace ~A" path))))

(defun %world-fork (slot-dir root uid gid id)
  (multiple-value-bind (digest source) (%world-base-identity slot-dir uid id)
    (let* ((parent (%world-private-directory (%world-work-root root uid) uid))
           (work (format nil "~A/~A" parent id))
           (storage (if (%world-btrfs-p parent) :btrfs :directory))
           (existing (%exists-p work)))
      (if existing
          (progn
            (%world-check-workspace work uid)
            (%world-check-base work id digest))
          (%with-world-staging (stage tree parent)
            ;; Older gen-001 images contain a plain directory even on Btrfs.
            ;; Leave that known-good directory intact and copy into a subvolume.
            (if (and (eq storage :btrfs) (%world-subvolume-p source))
                (progn
                  (%world-btrfs "subvolume" "snapshot" source tree)
                  (%world-walk-tree tree))
                (progn
                  (%world-create-tree tree storage)
                  (%world-walk-tree source :copy-to tree)))
            (%write-data-file (format nil "~A/.lilac/base.sexp" tree)
                              (%world-base-record id digest))
            (when (zerop (sb-posix:geteuid))
              (%build-run "chown" (list "-Rh" "--" (format nil "~D:~D" uid gid) tree)
                          :stage :world-storage))
            (sb-posix:chmod tree #o700)
            (sb-posix:rename tree work)
            (%generation-sync-directory parent)))
      (list :id id :path work :digest digest :storage storage :resumed-p existing))))

(defun %world-frozen-path (parent id token)
  (unless (and (stringp token) (= (length token) 32)
               (every (lambda (ch) (find ch "0123456789ABCDEF")) token))
    (%generation-error "Invalid frozen world token"))
  (format nil "~A/~~frozen-~A-~A" parent (%world-check-id id) token))

(defun %world-freeze (slot-dir root uid id)
  (let* ((digest (%world-base-identity slot-dir uid id))
         (parent (%world-private-directory (%world-work-root root uid) uid))
         (work (format nil "~A/~A" parent id))
         (storage (if (%world-subvolume-p work) :btrfs :directory))
         (token (%world-token))
         (frozen (%world-frozen-path parent id token)))
    (%world-check-workspace work uid)
    (%with-world-staging (stage tree parent)
      (ecase storage
        (:btrfs
         ;; Capture a point-in-time snapshot under the private stage. Transfer
         ;; subvolume ownership to hostd before sealing and publishing it.
         (%world-btrfs "subvolume" "snapshot" work tree)
         (%world-walk-tree tree :uid uid)
         (sb-posix:chown tree (sb-posix:geteuid) (sb-posix:getegid)))
        (:directory
         ;; A plain filesystem cannot take an atomic snapshot. Abort rather
         ;; than build from a changing source tree. The final inventory uses
         ;; inode and nanosecond change stamps, including directory changes.
         (%world-create-tree tree storage)
         (let ((before (%world-walk-tree work :uid uid :copy-to tree)))
           (unless (equal before (%world-walk-tree work :uid uid))
             (%generation-error "Working copy changed during capture. Retry Save World.")))))
      (%world-check-base tree id digest)
      (sb-posix:chmod tree #o755)
      (%world-publish-sealed tree frozen storage)
      (list :id id :path frozen :digest digest :storage storage :token token))))

(defun %world-thaw (root uid id token)
  (let* ((parent (%world-private-directory (%world-work-root root uid) uid))
         (path (%world-frozen-path parent id token)))
    (%world-delete-tree path)
    (list :id id :released t)))

(defun %world-discard (root uid id confirmed)
  (unless (eq t confirmed) (%generation-error "Discard requires explicit confirmation"))
  (let* ((parent (%world-private-directory (%world-work-root root uid) uid))
         (work (format nil "~A/~A" parent (%world-check-id id)))
         (backup (format nil "~A/~~discard-~A-~A" parent id (%world-token))))
    (%world-check-workspace work uid)
    (sb-posix:rename work backup)
    (%generation-sync-directory parent)
    (list :id id :path backup :discarded t)))

(defun %world-extra-pins (root directory)
  "Preserve public generations selected, running, forked or inherited by
a user. Inspect only the hostd-controlled namespace, never the editable tree."
  (let ((pins nil))
    (dolist (name (%directory-entries (format nil "~A/~~users" directory)))
      (when (and (plusp (length name)) (every #'digit-char-p name))
        (let* ((uid (parse-integer name))
               (user-dir (%world-user-directory directory uid)))
          (when (%exists-p (format nil "~A/state.sexp" user-dir))
            (setf pins (append (%pinned-ids user-dir :desktop) pins)))
          (dolist (entry (%directory-entries user-dir))
            (when (%slug-p entry)
              (let ((parent (getf (getf (%read-descriptor user-dir entry) :metadata) :parent)))
                (when (%slug-p parent) (pushnew parent pins :test #'equal))))))))
    (let* ((example (%world-work-root root 0))
           (work-root (subseq example 0 (position #\/ example :from-end t))))
      (dolist (name (%directory-entries work-root))
        (when (and (plusp (length name)) (every #'digit-char-p name))
          (dolist (id (%directory-entries (format nil "~A/~A" work-root name)))
            (when (%slug-p id) (pushnew id pins :test #'equal))))))
    (let ((running (format nil "~A/~~running" directory)))
      (dolist (name (%directory-entries running))
        (let ((record (%read-data-file (format nil "~A/~A" running name))))
          (when (and (%slug-p (getf record :id)) (typep (getf record :pid) '(integer 1 *))
                     (%exists-p (format nil "/proc/~D" (getf record :pid))))
            (pushnew (getf record :id) pins :test #'equal)))))
    pins))

;;; Selection affects the next login. No operation here changes a mount,
;;; switches the OS snapshot, writes @home, or executes a desktop command.

(defun %world-listed-ids (directory owner)
  (loop for id in (%directory-entries directory)
        for desc = (and (%slug-p id) (%read-descriptor directory id))
        when (and desc (eql owner (getf (getf desc :metadata) :owner-uid)))
          collect id))

(defun %world-promote (state id)
  (unless (equal (getf state :known-good) id)
    (setf (getf state :previous-good) (getf state :known-good)))
  (setf (getf state :active) id
        (getf state :known-good) id
        (getf state :trial) nil
        (getf state :trial-token) nil
        (getf state :trial-failures) 0
        (getf state :unhealthy) (remove id (getf state :unhealthy) :test #'equal))
  state)

(defun %world-select (slot-dir uid op id)
  (let* ((state (or (%world-selection slot-dir uid)
                    (%generation-error "No desktop baseline installed")))
         (personal (%world-private-directory (%world-user-directory slot-dir uid) uid))
         (active (getf state :active))
         (trial (getf state :trial))
         (good (getf state :known-good)))
    (ecase op
      (:world-trial
       (%world-check-launch slot-dir uid id)
       (%world-check-launch slot-dir uid good)
       (when (or (equal id good) (equal id trial))
         (%generation-error "Generation ~A is already selected" id))
       (setf (getf state :active) id
             (getf state :trial) id
             (getf state :trial-token) (%world-token)
             (getf state :trial-failures) 0
             (getf state :unhealthy) (remove id (getf state :unhealthy) :test #'equal)))
      (:world-rollback
       (let ((target (or id (and trial good) (getf state :previous-good)
                         (getf (getf (%world-lookup slot-dir uid active) :metadata) :parent))))
         (unless (and target (not (equal target active)))
           (%generation-error "No previous desktop generation selected"))
         (%world-check-launch slot-dir uid target)
         (when (member target (getf state :unhealthy) :test #'equal)
           (%generation-error "Retry unhealthy generation ~A as a trial" target))
         (%world-promote state target))))
    (%world-write-ledger personal state)))

(defun %world-current-trial (ledger id token)
  (let ((state (%read-state ledger :desktop)))
    (and (stringp id) (equal id (getf state :active))
         (equal id (getf state :trial)) (equal token (getf state :trial-token))
         state)))

(defun %world-finish-trial (slot-dir ledger uid id token success)
  "Apply exactly one outcome to the same trial the session started with.
A stale compositor exit, timeout or readiness timer cannot affect a new trial."
  (let ((state (%world-current-trial ledger id token)))
    (when state
      (cond
        (success (%world-promote state id))
        ((>= (incf (getf state :trial-failures)) (getf state :max-trial-failures))
         (let ((good (getf state :known-good)))
           (when (equal good id) (%generation-error "Trial has no distinct rollback target"))
           (%world-lookup slot-dir uid good :global (equal ledger slot-dir))
           (pushnew id (getf state :unhealthy) :test #'equal)
           (setf (getf state :active) good
                 (getf state :trial) nil
                 (getf state :trial-token) nil
                 (getf state :trial-failures) 0))))
      (%world-write-ledger ledger state))))

(defun %world-login-selection (slot-dir uid)
  "Re-check integrity and compatibility at login. OS rollback can change glibc or wlroots
without touching desktop generations. Fall back only to an installed,
compatible known-good and preserve the incompatible tree for inspection."
  (multiple-value-bind (state ledger personal) (%world-selection slot-dir uid)
    (let ((id (getf state :active)))
      (when id
        (handler-case (%world-check-launch slot-dir uid id :global (not personal))
          (os-generation-error (cause)
            (let ((fallback
                    (loop for candidate in (list (getf state :known-good)
                                                 (getf state :previous-good)
                                                 (and personal
                                                      (getf (%read-state slot-dir :desktop) :known-good)))
                          when (and candidate (not (equal candidate id))
                                    (ignore-errors (%world-check-launch slot-dir uid candidate
                                                                     :global (not personal))))
                            return candidate)))
              (unless fallback (error cause))
              (pushnew id (getf state :unhealthy) :test #'equal)
              (%world-write-ledger ledger (%world-promote state fallback)))))))
    (values state ledger personal)))
