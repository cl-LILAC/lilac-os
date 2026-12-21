(in-package #:cl-lblm)

;;; Standalone supervised evdev reader. The only actuator is hostd's
;;; :power-event RPC. No grabs, no writes to input or sleep attributes.
(defstruct power-input name fd closed-p)

(defun %input-capability-p (bitmap bit)
  ;; sysfs emits native kernel words in descending order, including zero
  ;; words. Both hardware profiles use 64-bit kernels.
  (let* ((words (%pa-split-whitespace bitmap))
         (index (- (length words) 1 (floor bit 64)))
         (word (when (>= index 0) (nth index words))))
    (and word (<= 1 (length word) 16)
         (every (lambda (c) (digit-char-p c 16)) word)
         (logbitp (mod bit 64) (parse-integer word :radix 16)))))

(defun %power-input-names (&optional (base "/sys/class/input"))
  (loop for name in (%pa-list-sysfs-subdirs base)
        when (and (uiop:string-prefix-p "event" name) (> (length name) 5)
                  (every #'%ascii-digit-p (subseq name 5))
                  (flet ((bits (type)
                           (%pa-read-trimmed-file
                            (format nil "~A/~A/device/capabilities/~A" base name type))))
                    (or (%input-capability-p (bits "sw") 0)
                        (let ((keys (bits "key")))
                          (or (%input-capability-p keys 116) (%input-capability-p keys 142))))))
          collect name))

;; Linux input.h, native LP64 layout on x86_64 and aarch64.
(sb-alien:define-alien-routine ("ioctl" %input-ioctl) sb-alien:int
  (fd sb-alien:int) (request sb-alien:unsigned-long) (data sb-alien:system-area-pointer))

(defun %input-mask (fd type codes)
  ;; EVIOCSMASK applies per descriptor. Restrict keyboard delivery in the
  ;; kernel and fail closed if the filter cannot be installed.
  (let ((bits (make-array 24 :element-type '(unsigned-byte 8) :initial-element 0))
        (mask (make-array 16 :element-type '(unsigned-byte 8))))
    (dolist (code codes)
      (let ((i (floor code 8)))
        (setf (aref bits i) (logior (aref bits i) (ash 1 (mod code 8))))))
    (sb-sys:with-pinned-objects (bits mask)
      (let ((ptr (sb-sys:vector-sap mask)))
        (setf (sb-sys:sap-ref-32 ptr 0) type
              (sb-sys:sap-ref-32 ptr 4) (length bits)
              (sb-sys:sap-ref-64 ptr 8) (sb-sys:sap-int (sb-sys:vector-sap bits)))
        (zerop (%input-ioctl fd #x40104593 ptr))))))

(defun %open-power-input (name)
  (let ((fd (ignore-errors
              (sb-posix:open (format nil "/dev/input/~A" name)
                             (logior sb-posix:o-rdonly sb-posix:o-nonblock sb-posix:o-nofollow)))))
    (when fd
      (if (and (%input-mask fd 1 '(116 142)) ; EV_KEY, KEY_POWER / KEY_SLEEP
               (%input-mask fd 5 '(0))       ; EV_SW, SW_LID
               (%input-mask fd 0 '(1 5)))    ; event types
          (make-power-input :fd fd :name name)
          (progn (sb-posix:close fd) nil)))))

(defun %power-edge (input type code value)
  (cond ((and (= type 0) (= code 3)) :dropped) ; SYN_DROPPED
        ((and (= type 5) (= code 0) (member value '(0 1)))
         (let ((was-closed (power-input-closed-p input)))
           (setf (power-input-closed-p input) (= value 1))
           (when (and (not was-closed) (= value 1)) :lid-close)))
        ((and (= type 1) (member code '(116 142)) (= value 1)) :power-button)))

(defun %decode-power-input (input ptr count)
  ;; Never synthesize a close at startup or on resync. Discard an entire
  ;; overrun batch and reopen the descriptor on the next scan.
  (unless (and (plusp count) (zerop (mod count 24))) (return-from %decode-power-input :dropped))
  (loop with edge = nil
        for i from 0 below count by 24
        for event = (%power-edge input (sb-sys:sap-ref-16 ptr (+ i 16))
                                 (sb-sys:sap-ref-16 ptr (+ i 18))
                                 (sb-sys:sap-ref-32 ptr (+ i 20)))
        when (eq event :dropped) return :dropped
        when event do (setf edge event)
        finally (return (unless (and (eq edge :lid-close) (not (power-input-closed-p input))) edge))))

(defun %read-power-input (input buffer)
  (handler-case
      (sb-sys:with-pinned-objects (buffer)
        (let ((ptr (sb-sys:vector-sap buffer)))
          (%decode-power-input input ptr
                               (sb-posix:read (power-input-fd input) ptr (length buffer)))))
    (sb-posix:syscall-error (err)
      (unless (member (sb-posix:syscall-errno err) (list sb-posix:eagain sb-posix:eintr))
        :dropped))))

(defun %time-asleep ()
  ;; CLOCK_BOOTTIME advances in suspend, CLOCK_MONOTONIC does not.
  (sb-alien:with-alien ((ts %linux-timespec))
    (unless (zerop (%c-clock-gettime 7 (sb-alien:addr ts))) (error "CLOCK_BOOTTIME unavailable"))
    (- (+ (sb-alien:slot ts 'tv-sec) (/ (sb-alien:slot ts 'tv-nsec) 1d9))
       (monotonic-seconds))))

(defun %run-power-input (backend)
  (let ((inputs nil) (scan 0) (quiet-until 0) (asleep (%time-asleep))
        (buffer (make-array (* 24 32) :element-type '(unsigned-byte 8))))
    (labels ((drop (input)
               (ignore-errors (sb-posix:close (power-input-fd input)))
               (setf inputs (remove input inputs)))
             (reset ()
               (mapc #'drop inputs)
               (setf quiet-until (+ 2 (monotonic-seconds)) scan 0)))
      (unwind-protect
           (loop
             (when (>= (monotonic-seconds) scan)
               (dolist (name (%power-input-names))
                 (unless (find name inputs :key #'power-input-name :test #'equal)
                   (let ((input (%open-power-input name)))
                     (when input (push input inputs)))))
               (setf scan (+ 5 (monotonic-seconds))))
             (let* ((ready (%daemon-poll-fds (mapcar #'power-input-fd inputs) 2000))
                    (elapsed (%time-asleep)))
               (cond
                 ((> (- elapsed asleep) 0.1d0)
                  (setf asleep elapsed)
                  (reset))
                 ((plusp ready)
                  (dolist (input inputs)
                    (let ((event (%read-power-input input buffer)))
                      (cond ((eq event :dropped) (drop input))
                            ((and event (>= (monotonic-seconds) quiet-until))
                             ;; Never retry an uncertain transition. Clear
                             ;; queued duplicate buttons and wake-up events.
                             (handler-case (handle-os-power-event backend event)
                               (error (err)
                                 (format *error-output* "~&Power event ~S failed: ~A~%" event err)))
                             (reset)
                             (return)))))))))
        (mapc #'drop inputs)))))
