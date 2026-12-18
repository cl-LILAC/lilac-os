(in-package #:lilac-splash)

;; Each swatch has explicit RGB, xterm cube and Linux VGA values. Keep
;; backgrounds in the first eight VGA colours (no blink / bright-bg tricks).
(defparameter *ink*
  #((:night  #x10121e  233 0)  (:grid   #x282b43  236 4)
    (:slate  #x202337  235 0)  (:well   #x151829  234 0)
    (:rule   #x48506c   60 8)  (:dim    #x9da6c0  146 7)
    (:paper  #xf7f1e6  230 15) (:bloom  #xd9baff  183 13)
    (:iris   #xaa81f6  141 5)  (:plum   #x7551b4   97 5)
    (:amber  #xffc57c  222 11) (:jade   #x78e4c0  121 10)
    (:ember  #xff8273  210 9)  (:select #x383050   60 4)
    (:signal #xff9672  216 3)  (:ice    #x98cef7  117 14)))

(defun ink (color) (position color *ink* :key #'car))

(defun sgr (index background depth)
  (destructuring-bind (name rgb cube vga) (aref *ink* index)
    (declare (ignore name))
    (let ((base (if background 48 38)))
      (format nil "~C[~Am" #\Escape
              (ecase depth
                (:rgb (format nil "~D;2;~D;~D;~D" base (ash rgb -16)
                              (ldb (byte 8 8) rgb) (logand rgb 255)))
                (:256 (format nil "~D;5;~D" base cube))
                (:16 (if background (+ 40 (mod vga 8))
                         (format nil "~D;~D" (if (> vga 7) 1 22) (+ 30 (mod vga 8))))))))))

(defun terminal-mode (&optional (term (uiop:getenv "TERM")) (color (uiop:getenv "COLORTERM")))
  (cond ((or (null term) (member term '("linux" "dumb") :test #'equal)) :16)
        ((member color '("truecolor" "24bit") :test #'equalp) :rgb)
        ((search "256" term) :256)
        (t :16)))

(defstruct (screen (:constructor %screen))
  width height depth ascii cells last foreground background)

(defun screen (width height depth ascii)
  (flet ((codes (bg) (map 'vector (lambda (i) (sgr (ink (car i)) bg depth)) *ink*)))
    (%screen :width width :height height :depth depth :ascii ascii
             :foreground (codes nil) :background (codes t)
             :cells (make-array (* width height) :element-type '(unsigned-byte 32))
             :last (make-array (* width height) :element-type '(unsigned-byte 32)
                                                  :initial-element 0))))

(defun glyph (s ch)
  (cond ((<= 32 (char-code ch) 126) ch)
        ((not (screen-ascii s))
         ;; Limit Linux's built-in font to the VGA box/block repertoire.
         (if (eq :16 (screen-depth s))
             (case ch (#\╱ #\/) (#\╲ #\\) (#\▶ #\>) (#\━ #\─) (t ch))
             ch))
        (t (case ch
             ((#\─ #\━) #\-) (#\│ #\|) ((#\█ #\▓) #\#)
             (#\▀ #\^) (#\▄ #\_) (#\▒ #\=) (#\░ #\.)
             (#\• #\*) (#\· #\.) (#\◀ #\<) (#\▶ #\>)
             (#\╱ #\/) (#\╲ #\\) (otherwise #\+)))))

;; Rendering is cell-based. Filter all strings from outside the artwork to
;; single-column printable ASCII, including log lines and PAM messages.
(defun label (text width)
  (map 'string (lambda (ch) (if (<= 32 (char-code ch) 126) ch #\?))
       (subseq text 0 (min (length text) (max 0 width)))))

(defun paint (s x y text fg &optional (bg :night))
  (when (<= 0 y (1- (screen-height s)))
    (let ((style (+ (ash (ink fg) 16) (ash (ink bg) 24))))
      (loop for i from (max 0 (- x)) below (min (length text) (- (screen-width s) x))
            for index = (+ x i (* y (screen-width s))) do
            (setf (aref (screen-cells s) index)
                  (+ style (char-code (glyph s (char text i)))))))))

(defun rule (s x y width ch fg &optional (bg :night))
  (paint s x y (make-string (max 0 width) :initial-element ch) fg bg))

(defun center (s mid y str fg &optional (bg :night))
  (paint s (- mid (floor (length str) 2)) y str fg bg))

(defun emit-diff (s)
  ;; A cell packs the BMP glyph and two palette indices. Never clear between
  ;; frames. Even the transition from service monitor to login uses this diff.
  (let ((cells (screen-cells s)) (last (screen-last s))
        (width (screen-width s)) (next -1) fg bg)
    (with-output-to-string (out)
      (dotimes (i (length cells))
        (let ((v (aref cells i)))
          (unless (= v (aref last i))
            (setf (aref last i) v)
            (when (or (/= i next) (zerop (mod i width)))
              (format out "~C[~D;~DH" #\Escape (1+ (floor i width)) (1+ (mod i width))))
            (setf next (1+ i))
            (unless (eql fg (ldb (byte 8 16) v))
              (setf fg (ldb (byte 8 16) v))
              (write-string (aref (screen-foreground s) fg) out))
            (unless (eql bg (ash v -24))
              (setf bg (ash v -24))
              (write-string (aref (screen-background s) bg) out))
            (write-char (code-char (logand v #xffff)) out)))))))
