(in-package #:cl-lblm)

;;; ---------------------------------------------------------------------------
;;; Milestone 4: Headless 5.5" Pixel-Crisp Framebuffer (/dev/fb0) & ANSI
;;; Status Display (`lilac-ctl status-display`)
;;;
;;; Zero Wayland, zero X11, zero Mesa, zero external font dependencies.
;;; - LILAC Chroma Lithograph dark slate + soft lilac visual language
;;; - 32bpp direct /dev/fb0 renderer with hardware rotation (0/1/2/3/auto)
;;; - Pure-Lisp 8x8 geometric bitmap font with crisp integer scaling (1x..4x)
;;; - 3 touch-cyclable pages: Overview, Containers & Services, Live Logs
;;; - Idle backlight dimming (75% -> 15% after 120s) + Goodix touch wake/cycle
;;; - VT-active guard (/sys/class/tty/tty0/active) so Alt+F2 rescue shell is
;;;   never overwritten
;;; - --ansi mode for SSH preview and --dump-ppm PATH for offline visual QA
;;; ---------------------------------------------------------------------------

;;; ---------------------------------------------------------------------------
;;; Embedded crisp 8x8 ASCII bitmap font (codes 32..126, MSB = leftmost pixel)
;;; ---------------------------------------------------------------------------

(defparameter *sd-font-8x8*
  (let ((tbl (make-array 95 :initial-element #(0 0 0 0 0 0 0 0))))
    (flet ((defg (ch rows)
             (let ((idx (- (char-code ch) 32)))
               (when (<= 0 idx 94)
                 (setf (aref tbl idx) (coerce rows 'vector))))))
      (defg #\Space '(#x00 #x00 #x00 #x00 #x00 #x00 #x00 #x00))
      (defg #\! '(#x18 #x18 #x18 #x18 #x18 #x00 #x18 #x00))
      (defg #\" '(#x66 #x66 #x24 #x00 #x00 #x00 #x00 #x00))
      (defg #\# '(#x36 #x36 #x7F #x36 #x7F #x36 #x36 #x00))
      (defg #\$ '(#x18 #x3E #x60 #x3C #x06 #x7C #x18 #x00))
      (defg #\% '(#x62 #x64 #x08 #x10 #x26 #x46 #x00 #x00))
      (defg #\& '(#x38 #x64 #x38 #x72 #xCC #xCC #x76 #x00))
      (defg #\' '(#x18 #x18 #x30 #x00 #x00 #x00 #x00 #x00))
      (defg #\( '(#x0C #x18 #x30 #x30 #x30 #x18 #x0C #x00))
      (defg #\) '(#x30 #x18 #x0C #x0C #x0C #x18 #x30 #x00))
      (defg #\* '(#x00 #x66 #x3C #xFF #x3C #x66 #x00 #x00))
      (defg #\+ '(#x00 #x18 #x18 #x7E #x18 #x18 #x00 #x00))
      (defg #\, '(#x00 #x00 #x00 #x00 #x00 #x18 #x18 #x30))
      (defg #\- '(#x00 #x00 #x00 #x7E #x00 #x00 #x00 #x00))
      (defg #\. '(#x00 #x00 #x00 #x00 #x00 #x18 #x18 #x00))
      (defg #\/ '(#x02 #x06 #x0C #x18 #x30 #x60 #x40 #x00))
      (defg #\0 '(#x3C #x66 #x6E #x76 #x66 #x66 #x3C #x00))
      (defg #\1 '(#x18 #x38 #x18 #x18 #x18 #x18 #x7E #x00))
      (defg #\2 '(#x3C #x66 #x06 #x1C #x30 #x60 #x7E #x00))
      (defg #\3 '(#x3C #x66 #x06 #x1C #x06 #x66 #x3C #x00))
      (defg #\4 '(#x0C #x1C #x3C #x6C #x7E #x0C #x0C #x00))
      (defg #\5 '(#x7E #x60 #x7C #x06 #x06 #x66 #x3C #x00))
      (defg #\6 '(#x3C #x60 #x7C #x66 #x66 #x66 #x3C #x00))
      (defg #\7 '(#x7E #x66 #x0C #x18 #x18 #x18 #x18 #x00))
      (defg #\8 '(#x3C #x66 #x66 #x3C #x66 #x66 #x3C #x00))
      (defg #\9 '(#x3C #x66 #x66 #x3E #x06 #x0C #x38 #x00))
      (defg #\: '(#x00 #x18 #x18 #x00 #x18 #x18 #x00 #x00))
      (defg #\; '(#x00 #x18 #x18 #x00 #x18 #x18 #x30 #x00))
      (defg #\< '(#x0C #x18 #x30 #x60 #x30 #x18 #x0C #x00))
      (defg #\= '(#x00 #x00 #x7E #x00 #x7E #x00 #x00 #x00))
      (defg #\> '(#x30 #x18 #x0C #x06 #x0C #x18 #x30 #x00))
      (defg #\? '(#x3C #x66 #x0C #x18 #x18 #x00 #x18 #x00))
      (defg #\@ '(#x3C #x66 #x6E #x6E #x60 #x62 #x3C #x00))
      (defg #\A '(#x18 #x3C #x66 #x66 #x7E #x66 #x66 #x00))
      (defg #\B '(#x7C #x66 #x66 #x7C #x66 #x66 #x7C #x00))
      (defg #\C '(#x3C #x66 #x60 #x60 #x60 #x66 #x3C #x00))
      (defg #\D '(#x78 #x6C #x66 #x66 #x66 #x6C #x78 #x00))
      (defg #\E '(#x7E #x60 #x60 #x78 #x60 #x60 #x7E #x00))
      (defg #\F '(#x7E #x60 #x60 #x78 #x60 #x60 #x60 #x00))
      (defg #\G '(#x3C #x66 #x60 #x6E #x66 #x66 #x3E #x00))
      (defg #\H '(#x66 #x66 #x66 #x7E #x66 #x66 #x66 #x00))
      (defg #\I '(#x3C #x18 #x18 #x18 #x18 #x18 #x3C #x00))
      (defg #\J '(#x1E #x0C #x0C #x0C #x6C #x6C #x38 #x00))
      (defg #\K '(#x66 #x6C #x78 #x70 #x78 #x6C #x66 #x00))
      (defg #\L '(#x60 #x60 #x60 #x60 #x60 #x60 #x7E #x00))
      (defg #\M '(#x63 #x77 #x7F #x6B #x63 #x63 #x63 #x00))
      (defg #\N '(#x66 #x76 #x7E #x7E #x6E #x66 #x66 #x00))
      (defg #\O '(#x3C #x66 #x66 #x66 #x66 #x66 #x3C #x00))
      (defg #\P '(#x7C #x66 #x66 #x7C #x60 #x60 #x60 #x00))
      (defg #\Q '(#x3C #x66 #x66 #x66 #x6A #x6C #x36 #x00))
      (defg #\R '(#x7C #x66 #x66 #x7C #x6C #x66 #x66 #x00))
      (defg #\S '(#x3C #x66 #x60 #x3C #x06 #x66 #x3C #x00))
      (defg #\T '(#x7E #x18 #x18 #x18 #x18 #x18 #x18 #x00))
      (defg #\U '(#x66 #x66 #x66 #x66 #x66 #x66 #x3C #x00))
      (defg #\V '(#x66 #x66 #x66 #x66 #x66 #x3C #x18 #x00))
      (defg #\W '(#x63 #x63 #x63 #x6B #x7F #x77 #x63 #x00))
      (defg #\X '(#x66 #x66 #x3C #x18 #x3C #x66 #x66 #x00))
      (defg #\Y '(#x66 #x66 #x66 #x3C #x18 #x18 #x18 #x00))
      (defg #\Z '(#x7E #x06 #x0C #x18 #x30 #x60 #x7E #x00))
      (defg #\[ '(#x3C #x30 #x30 #x30 #x30 #x30 #x3C #x00))
      (defg #\\ '(#x40 #x60 #x30 #x18 #x0C #x06 #x02 #x00))
      (defg #\] '(#x3C #x0C #x0C #x0C #x0C #x0C #x3C #x00))
      (defg #\^ '(#x18 #x3C #x66 #x00 #x00 #x00 #x00 #x00))
      (defg #\_ '(#x00 #x00 #x00 #x00 #x00 #x00 #x7E #x00))
      (defg #\` '(#x30 #x18 #x0C #x00 #x00 #x00 #x00 #x00))
      (defg #\a '(#x00 #x00 #x3C #x06 #x3E #x66 #x3E #x00))
      (defg #\b '(#x60 #x60 #x7C #x66 #x66 #x66 #x7C #x00))
      (defg #\c '(#x00 #x00 #x3C #x66 #x60 #x66 #x3C #x00))
      (defg #\d '(#x06 #x06 #x3E #x66 #x66 #x66 #x3E #x00))
      (defg #\e '(#x00 #x00 #x3C #x66 #x7E #x60 #x3C #x00))
      (defg #\f '(#x1C #x30 #x7C #x30 #x30 #x30 #x30 #x00))
      (defg #\g '(#x00 #x00 #x3E #x66 #x66 #x3E #x06 #x3C))
      (defg #\h '(#x60 #x60 #x7C #x66 #x66 #x66 #x66 #x00))
      (defg #\i '(#x18 #x00 #x38 #x18 #x18 #x18 #x3C #x00))
      (defg #\j '(#x0C #x00 #x1C #x0C #x0C #x0C #x6C #x38))
      (defg #\k '(#x60 #x60 #x66 #x6C #x78 #x6C #x66 #x00))
      (defg #\l '(#x38 #x18 #x18 #x18 #x18 #x18 #x3C #x00))
      (defg #\m '(#x00 #x00 #x66 #x7F #x7F #x6B #x63 #x00))
      (defg #\n '(#x00 #x00 #x7C #x66 #x66 #x66 #x66 #x00))
      (defg #\o '(#x00 #x00 #x3C #x66 #x66 #x66 #x3C #x00))
      (defg #\p '(#x00 #x00 #x7C #x66 #x66 #x7C #x60 #x60))
      (defg #\q '(#x00 #x00 #x3E #x66 #x66 #x3E #x06 #x06))
      (defg #\r '(#x00 #x00 #x7C #x66 #x60 #x60 #x60 #x00))
      (defg #\s '(#x00 #x00 #x3E #x60 #x3C #x06 #x7C #x00))
      (defg #\t '(#x30 #x30 #x7C #x30 #x30 #x30 #x1C #x00))
      (defg #\u '(#x00 #x00 #x66 #x66 #x66 #x66 #x3E #x00))
      (defg #\v '(#x00 #x00 #x66 #x66 #x66 #x3C #x18 #x00))
      (defg #\w '(#x00 #x00 #x63 #x6B #x7F #x7F #x36 #x00))
      (defg #\x '(#x00 #x00 #x66 #x3C #x18 #x3C #x66 #x00))
      (defg #\y '(#x00 #x00 #x66 #x66 #x66 #x3E #x06 #x3C))
      (defg #\z '(#x00 #x00 #x7E #x0C #x18 #x30 #x7E #x00))
      (defg #\{ '(#x0E #x18 #x18 #x70 #x18 #x18 #x0E #x00))
      (defg #\| '(#x18 #x18 #x18 #x18 #x18 #x18 #x18 #x00))
      (defg #\} '(#x70 #x18 #x18 #x0E #x18 #x18 #x70 #x00))
      (defg #\~ '(#x32 #x4C #x00 #x00 #x00 #x00 #x00 #x00)))
    tbl))

;;; ---------------------------------------------------------------------------
;;; LILAC Chroma Lithograph Palette (0xRRGGBB)
;;; ---------------------------------------------------------------------------

(defconstant +sd-bg+          #x121118)
(defconstant +sd-header-bg+   #x191724)
(defconstant +sd-card-bg+     #x1C1A26)
(defconstant +sd-card-head+   #x232031)
(defconstant +sd-border+      #x332E47)
(defconstant +sd-track+       #x282438)
(defconstant +sd-lilac+       #xA78BFA)
(defconstant +sd-lilac-soft+  #xC4B5FD)
(defconstant +sd-lilac-dim+   #x2D234A)
(defconstant +sd-ink+         #xF5F3FA)
(defconstant +sd-muted+       #x9B94B2)
(defconstant +sd-dim+         #x6E6785)
(defconstant +sd-emerald+     #x34D399)
(defconstant +sd-emerald-bg+  #x113328)
(defconstant +sd-sky+         #x38BDF8)
(defconstant +sd-sky-bg+      #x0F2B3B)
(defconstant +sd-amber+       #xFBBF24)
(defconstant +sd-amber-bg+    #x3B2B0E)
(defconstant +sd-rose+        #xFB7185)
(defconstant +sd-rose-bg+     #x3C1420)

;;; ---------------------------------------------------------------------------
;;; Software 32bpp RGB Canvas & Primitives
;;; ---------------------------------------------------------------------------

(defstruct (sd-canvas (:constructor %make-sd-canvas))
  (width  1280 :type fixnum)
  (height 720  :type fixnum)
  ;; Packed 0xRRGGBB per pixel for fast drawing and rotation blitting
  (pixels (make-array 0 :element-type '(unsigned-byte 32))
          :type (simple-array (unsigned-byte 32) (*))))

(defun make-sd-canvas (&optional (width 1280) (height 720))
  (%make-sd-canvas :width width
                   :height height
                   :pixels (make-array (* width height)
                                       :element-type '(unsigned-byte 32)
                                       :initial-element +sd-bg+)))

(defun sd-clear (canvas color)
  (fill (sd-canvas-pixels canvas) color))

(defun sd-put-pixel (canvas x y color)
  (declare (type fixnum x y) (type (unsigned-byte 32) color))
  (let ((w (sd-canvas-width canvas))
        (h (sd-canvas-height canvas)))
    (when (and (<= 0 x) (< x w) (<= 0 y) (< y h))
      (setf (aref (sd-canvas-pixels canvas) (+ x (* y w))) color))))

(defun sd-fill-rect (canvas x y w h color)
  (declare (type fixnum x y w h) (type (unsigned-byte 32) color))
  (let* ((cw (sd-canvas-width canvas))
         (ch (sd-canvas-height canvas))
         (x0 (max 0 x))
         (y0 (max 0 y))
         (x1 (min cw (+ x w)))
         (y1 (min ch (+ y h)))
         (buf (sd-canvas-pixels canvas)))
    (when (and (< x0 x1) (< y0 y1))
      (loop for row from y0 below y1
            for base = (* row cw)
            do (fill buf color :start (+ base x0) :end (+ base x1))))))

(defun sd-draw-rect (canvas x y w h color &optional (thickness 1))
  (sd-fill-rect canvas x y w thickness color)
  (sd-fill-rect canvas x (+ y (- h thickness)) w thickness color)
  (sd-fill-rect canvas x y thickness h color)
  (sd-fill-rect canvas (+ x (- w thickness)) y thickness h color))

(defun sd-fill-rounded-rect (canvas x y w h color &optional (r 6))
  "Draw a crisp pixel-beveled rounded card/pill without anti-aliasing artifacts."
  (let ((rad (min r (floor w 2) (floor h 2))))
    (cond
      ((<= rad 1) (sd-fill-rect canvas x y w h color))
      (t
       (sd-fill-rect canvas (+ x rad) y (- w (* 2 rad)) h color)
       (sd-fill-rect canvas x (+ y rad) w (- h (* 2 rad)) color)
       (loop for dy from 0 below rad
             for dx = (max 0 (- rad (isqrt (- (* rad rad) (* (- rad dy) (- rad dy))))))
             do (sd-fill-rect canvas (+ x dx) (+ y dy) (- w (* 2 dx)) 1 color)
                (sd-fill-rect canvas (+ x dx) (+ y h -1 (- dy)) (- w (* 2 dx)) 1 color))))))

(defun sd-draw-card (canvas x y w h title &key badge-text badge-fg badge-bg)
  (sd-fill-rect canvas x y w h +sd-card-bg+)
  (sd-fill-rect canvas x y w 36 +sd-card-head+)
  (sd-draw-rect canvas x y w h +sd-border+ 1)
  (sd-fill-rect canvas x (+ y 36) w 1 +sd-border+)
  ;; Left accent pip on card header
  (sd-fill-rect canvas (+ x 12) (+ y 11) 4 14 +sd-lilac+)
  (sd-draw-text canvas (+ x 24) (+ y 11) title +sd-lilac-soft+ :scale 2)
  (when badge-text
    (let* ((tw (* (length badge-text) 16))
           (pw (+ tw 18))
           (px (+ x w (- pw) -10)))
      (sd-fill-rounded-rect canvas px (+ y 6) pw 24 (or badge-bg +sd-lilac-dim+) 5)
      (sd-draw-text canvas (+ px 9) (+ y 10) badge-text (or badge-fg +sd-lilac-soft+) :scale 2))))

(defun sd-draw-pill (canvas x y text fg bg &key (scale 2))
  (let* ((cw (* 8 scale))
         (ch (* 8 scale))
         (pad-x (* 5 scale))
         (pad-y (* 2 scale))
         (pw (+ (* (length text) cw) (* 2 pad-x)))
         (ph (+ ch (* 2 pad-y))))
    (sd-fill-rounded-rect canvas x y pw ph bg 5)
    (sd-draw-text canvas (+ x pad-x) (+ y pad-y) text fg :scale scale)
    pw))

(defun sd-draw-dot (canvas cx cy r color)
  (loop for dy from (- r) to r
        do (loop for dx from (- r) to r
                 when (<= (+ (* dx dx) (* dy dy)) (* r r))
                   do (sd-put-pixel canvas (+ cx dx) (+ cy dy) color))))

(defun sd-draw-line (canvas x0 y0 x1 y1 color &optional (thickness 1))
  (let* ((dx (abs (- x1 x0)))
         (dy (abs (- y1 y0)))
         (sx (if (< x0 x1) 1 -1))
         (sy (if (< y0 y1) 1 -1))
         (err (- dx dy))
         (cx x0)
         (cy y0))
    (loop
      (if (<= thickness 1)
          (sd-put-pixel canvas cx cy color)
          (sd-fill-rect canvas (- cx (floor thickness 2)) (- cy (floor thickness 2))
                        thickness thickness color))
      (when (and (= cx x1) (= cy y1)) (return))
      (let ((e2 (* 2 err)))
        (when (> e2 (- dy)) (decf err dy) (incf cx sx))
        (when (< e2 dx) (incf err dx) (incf cy sy))))))

(defun sd-draw-char (canvas x y ch color &key (scale 2))
  (let* ((code (char-code ch))
         (idx (if (<= 32 code 126) (- code 32) (- (char-code #\?) 32)))
         (glyph (aref *sd-font-8x8* idx)))
    (loop for row from 0 below 8
          for bits = (aref glyph row)
          when (plusp bits)
            do (loop for col from 0 below 8
                     when (logbitp (- 7 col) bits)
                       do (if (= scale 1)
                              (sd-put-pixel canvas (+ x col) (+ y row) color)
                              (sd-fill-rect canvas (+ x (* col scale)) (+ y (* row scale))
                                            scale scale color))))))

(defun sd-truncate (text max-chars)
  (let ((s (or text "")))
    (if (<= (length s) max-chars)
        s
        (if (<= max-chars 3)
            (subseq s 0 max-chars)
            (concatenate 'string (subseq s 0 (- max-chars 2)) "..")))))

(defun sd-draw-text (canvas x y text color &key (scale 2) max-chars)
  (let* ((s (if max-chars (sd-truncate text max-chars) (or text "")))
         (step (* 8 scale)))
    (loop for i from 0 below (length s)
          do (sd-draw-char canvas (+ x (* i step)) y (char s i) color :scale scale))))

(defun sd-draw-progress-bar (canvas x y w h pct fill-color)
  (let* ((clamped (max 0.0 (min 100.0 (float (or pct 0.0) 1.0))))
         (fw (round (* w (/ clamped 100.0)))))
    (sd-fill-rounded-rect canvas x y w h +sd-track+ 4)
    (when (plusp fw)
      (sd-fill-rounded-rect canvas x y (max 4 fw) h fill-color 4))))

(defun sd-draw-sparkline (canvas x y w h samples &key (line-color +sd-lilac-soft+) (fill-color +sd-lilac-dim+))
  (sd-fill-rect canvas x y w h +sd-track+)
  (sd-draw-rect canvas x y w h +sd-border+ 1)
  ;; Subtle 50% horizontal guide line
  (sd-fill-rect canvas (+ x 2) (+ y (floor h 2)) (- w 4) 1 #x35304A)
  (let* ((vals (coerce (or samples #()) 'vector))
         (n (length vals)))
    (when (>= n 2)
      (let* ((inner-w (- w 6))
             (inner-h (- h 6))
             (base-y (+ y h -3))
             (pts (loop for i from 0 below n
                        for v = (max 0.0 (min 100.0 (float (aref vals i) 1.0)))
                        for px = (+ x 3 (round (* inner-w (/ i (max 1 (1- n))))))
                        for py = (- base-y (round (* inner-h (/ v 100.0))))
                        collect (cons px py))))
        ;; Fill under curve
        (loop for (p1 p2) on pts while p2
              do (let ((x0 (car p1)) (y0 (cdr p1)) (x1 (car p2)) (y1 (cdr p2)))
                   (loop for px from x0 to x1
                         for frac = (if (= x1 x0) 0.0 (/ (- px x0) (float (- x1 x0))))
                         for py = (round (+ y0 (* frac (- y1 y0))))
                         do (sd-fill-rect canvas px py 1 (max 0 (- base-y py)) fill-color))))
        ;; Crisp 2px polyline on top
        (loop for (p1 p2) on pts while p2
              do (sd-draw-line canvas (car p1) (cdr p1) (car p2) (cdr p2) line-color 2))))))

(defun sd-draw-lilac-mark (canvas x y)
  "Draw a crisp 4-petal LILAC blossom monogram inside a 28x28 box."
  (sd-fill-rounded-rect canvas x y 28 28 +sd-lilac-dim+ 6)
  (sd-draw-rect canvas x y 28 28 +sd-lilac+ 1)
  (sd-draw-dot canvas (+ x 14) (+ y 8) 4 +sd-lilac-soft+)
  (sd-draw-dot canvas (+ x 14) (+ y 20) 4 +sd-lilac-soft+)
  (sd-draw-dot canvas (+ x 8) (+ y 14) 4 +sd-lilac+)
  (sd-draw-dot canvas (+ x 20) (+ y 14) 4 +sd-lilac+)
  (sd-draw-dot canvas (+ x 14) (+ y 14) 2 +sd-ink+))

;;; ---------------------------------------------------------------------------
;;; Framebuffer (/dev/fb0) Inspection, Rotation Blit, and PPM Export
;;; ---------------------------------------------------------------------------

(defun sd-read-first-line (path)
  (handler-case
      (with-open-file (in (sb-ext:parse-native-namestring path)
                          :direction :input :external-format :utf-8)
        (let ((line (read-line in nil nil)))
          (when line (string-trim '(#\Space #\Tab #\Return #\Newline) line))))
    (error () nil)))

(defun sd-detect-fb-info (&optional (fb-name "fb0"))
  "Read /sys/class/graphics/<fb-name>/{virtual_size,bits_per_pixel,stride} and fbcon rotate."
  (let* ((base (format nil "/sys/class/graphics/~A" fb-name))
         (vsize (sd-read-first-line (format nil "~A/virtual_size" base)))
         (bpp-str (sd-read-first-line (format nil "~A/bits_per_pixel" base)))
         (stride-str (sd-read-first-line (format nil "~A/stride" base)))
         (rot-str (sd-read-first-line "/sys/class/graphics/fbcon/rotate"))
         (parts (and vsize (%split-char vsize #\,)))
         (pw (and (= (length parts) 2) (ignore-errors (parse-integer (first parts)))))
         (ph (and (= (length parts) 2) (ignore-errors (parse-integer (second parts)))))
         (bpp (or (and bpp-str (ignore-errors (parse-integer bpp-str))) 32))
         (stride (or (and stride-str (ignore-errors (parse-integer stride-str)))
                     (and pw (* pw (floor bpp 8)))))
         (fbcon-rot (and rot-str (ignore-errors (parse-integer rot-str))))
         (rot (cond
                ((and fbcon-rot (plusp (mod fbcon-rot 4))) (mod fbcon-rot 4))
                ((and pw ph (< pw ph)) 1)
                (t 0))))
    (when (and pw ph (plusp pw) (plusp ph) (= bpp 32) stride)
      (list :phys-width pw :phys-height ph :bpp bpp :stride stride :rotate (mod rot 4)))))

(defun sd-logical-dimensions (phys-w phys-h rotate)
  (if (or (= rotate 1) (= rotate 3))
      (values phys-h phys-w)
      (values phys-w phys-h)))

(defun sd-pack-fb-bytes (canvas phys-w phys-h stride rotate &optional existing-buf)
  "Rotate CANVAS (0xRRGGBB) into a flat 32bpp BGRA/XRGB8888 physical framebuffer byte array."
  (let* ((total (* phys-h stride))
         (out (if (and existing-buf (= (length existing-buf) total))
                  existing-buf
                  (make-array total :element-type '(unsigned-byte 8) :initial-element 0)))
         (src (sd-canvas-pixels canvas))
         (lw (sd-canvas-width canvas))
         (lh (sd-canvas-height canvas)))
    (declare (type fixnum phys-w phys-h stride rotate lw lh)
             (type (simple-array (unsigned-byte 8) (*)) out)
             (type (simple-array (unsigned-byte 32) (*)) src))
    (case rotate
      (0
       (let ((mw (min lw phys-w)) (mh (min lh phys-h)))
         (loop for ly fixnum from 0 below mh
               for srow fixnum = (* ly lw)
               for drow fixnum = (* ly stride)
               do (loop for lx fixnum from 0 below mw
                        for c of-type (unsigned-byte 32) = (aref src (+ srow lx))
                        for di fixnum = (+ drow (ash lx 2))
                        do (setf (aref out di)       (logand c #xFF)
                                 (aref out (+ di 1)) (logand (ash c -8) #xFF)
                                 (aref out (+ di 2)) (logand (ash c -16) #xFF)
                                 (aref out (+ di 3)) #xFF)))))
      (1
       ;; 90 deg CW (matches Linux fbcon=rotate:1): px = phys-w - 1 - ly, py = lx
       (let ((mw (min lw phys-h)) (mh (min lh phys-w)))
         (loop for ly fixnum from 0 below mh
               for srow fixnum = (* ly lw)
               for px fixnum = (- phys-w 1 ly)
               for px4 fixnum = (ash px 2)
               do (loop for lx fixnum from 0 below mw
                        for c of-type (unsigned-byte 32) = (aref src (+ srow lx))
                        for di fixnum = (+ (* lx stride) px4)
                        do (setf (aref out di)       (logand c #xFF)
                                 (aref out (+ di 1)) (logand (ash c -8) #xFF)
                                 (aref out (+ di 2)) (logand (ash c -16) #xFF)
                                 (aref out (+ di 3)) #xFF)))))
      (2
       (let ((mw (min lw phys-w)) (mh (min lh phys-h)))
         (loop for ly fixnum from 0 below mh
               for srow fixnum = (* ly lw)
               for drow fixnum = (* (- phys-h 1 ly) stride)
               do (loop for lx fixnum from 0 below mw
                        for c of-type (unsigned-byte 32) = (aref src (+ srow lx))
                        for di fixnum = (+ drow (ash (- phys-w 1 lx) 2))
                        do (setf (aref out di)       (logand c #xFF)
                                 (aref out (+ di 1)) (logand (ash c -8) #xFF)
                                 (aref out (+ di 2)) (logand (ash c -16) #xFF)
                                 (aref out (+ di 3)) #xFF)))))
      (3
       ;; 270 deg CW: px = ly, py = phys-h - 1 - lx
       (let ((mw (min lw phys-h)) (mh (min lh phys-w)))
         (loop for ly fixnum from 0 below mh
               for srow fixnum = (* ly lw)
               for px4 fixnum = (ash ly 2)
               do (loop for lx fixnum from 0 below mw
                        for c of-type (unsigned-byte 32) = (aref src (+ srow lx))
                        for di fixnum = (+ (* (- phys-h 1 lx) stride) px4)
                        do (setf (aref out di)       (logand c #xFF)
                                 (aref out (+ di 1)) (logand (ash c -8) #xFF)
                                 (aref out (+ di 2)) (logand (ash c -16) #xFF)
                                 (aref out (+ di 3)) #xFF))))))
    out))

(defun sd-blit-to-fb (fb-path byte-buf)
  (let ((fd (sb-posix:open fb-path sb-posix:o-wronly)))
    (unwind-protect
         (let ((total (length byte-buf))
               (written 0))
           (sb-sys:with-pinned-objects (byte-buf)
             (let ((sap (sb-sys:vector-sap byte-buf)))
               (loop while (< written total) do
                 (let ((n (sb-posix:write fd (sb-sys:sap+ sap written) (- total written))))
                   (when (<= n 0) (return))
                   (incf written n))))))
      (ignore-errors (sb-posix:close fd)))))

(defun sd-write-ppm (canvas path)
  "Write CANVAS as binary P6 PPM to PATH for offline visual verification."
  (let* ((w (sd-canvas-width canvas))
         (h (sd-canvas-height canvas))
         (src (sd-canvas-pixels canvas))
         (header (sb-ext:string-to-octets (format nil "P6~%~D ~D~%255~%" w h) :external-format :ascii))
         (rgb (make-array (* w h 3) :element-type '(unsigned-byte 8))))
    (loop for i fixnum from 0 below (* w h)
          for c of-type (unsigned-byte 32) = (aref src i)
          for o fixnum = (* i 3)
          do (setf (aref rgb o)       (logand (ash c -16) #xFF)
                   (aref rgb (+ o 1)) (logand (ash c -8) #xFF)
                   (aref rgb (+ o 2)) (logand c #xFF)))
    (with-open-file (out (sb-ext:parse-native-namestring path)
                         :direction :output :if-exists :supersede
                         :element-type '(unsigned-byte 8))
      (write-sequence header out)
      (write-sequence rgb out))
    path))

;;; ---------------------------------------------------------------------------
;;; Backlight & Goodix Touchscreen Input (Zero Wayland)
;;; ---------------------------------------------------------------------------

(defun sd-find-backlight-dir ()
  (when (%exists-p "/sys/class/backlight")
    (dolist (name (sort (copy-list (%directory-entries "/sys/class/backlight")) #'string<))
      (let* ((dir (format nil "/sys/class/backlight/~A" name))
             (max-s (sd-read-first-line (format nil "~A/max_brightness" dir)))
             (max-v (and max-s (ignore-errors (parse-integer max-s)))))
        (when (and max-v (plusp max-v))
          (return-from sd-find-backlight-dir (values dir max-v))))))
  (values nil nil))

(defun sd-set-backlight-pct (dir max-val pct)
  (when (and dir max-val (plusp max-val))
    (ignore-errors
      (let ((val (max 1 (min max-val (round (* max-val (/ (max 0 (min 100 pct)) 100.0)))))))
        (with-open-file (out (sb-ext:parse-native-namestring (format nil "~A/brightness" dir))
                             :direction :output :if-exists :overwrite
                             :external-format :ascii)
          (format out "~D~%" val))))))

(defun sd-find-touch-device ()
  "Find the first Linux evdev touchscreen (/dev/input/eventN) by sysfs device name."
  (when (%exists-p "/sys/class/input")
    (dolist (entry (sort (copy-list (%directory-entries "/sys/class/input")) #'string<))
      (when (uiop:string-prefix-p "event" entry)
        (let ((name (sd-read-first-line (format nil "/sys/class/input/~A/device/name" entry))))
          (when (and name
                     (let ((low (string-downcase name)))
                       (or (search "touch" low) (search "goodix" low))))
            (let ((dev (format nil "/dev/input/~A" entry)))
              (when (%exists-p dev)
                (return-from sd-find-touch-device (values dev name)))))))))
  (values nil nil))

(defun sd-poll-touch-tap (fd)
  "Drain non-blocking 24-byte Linux input_event structs from FD. Return T if a touch-down occurred."
  (when (and fd (>= fd 0))
    (let ((buf (make-array 240 :element-type '(unsigned-byte 8)))
          (tapped nil))
      (loop
        (let ((n (handler-case
                     (sb-sys:with-pinned-objects (buf)
                       (sb-posix:read fd (sb-sys:vector-sap buf) 240))
                   (sb-posix:syscall-error () 0))))
          (when (<= n 0) (return))
          ;; struct input_event on 64-bit Linux: 16-byte timeval, u16 type @16, u16 code @18, s32 value @20
          (loop for off from 0 below (* 24 (floor n 24)) by 24
                for ev-type = (+ (aref buf (+ off 16)) (ash (aref buf (+ off 17)) 8))
                for ev-code = (+ (aref buf (+ off 18)) (ash (aref buf (+ off 19)) 8))
                for raw-val = (+ (aref buf (+ off 20))
                                 (ash (aref buf (+ off 21)) 8)
                                 (ash (aref buf (+ off 22)) 16)
                                 (ash (aref buf (+ off 23)) 24))
                for ev-val = (if (>= raw-val #x80000000) (- raw-val #x100000000) raw-val)
                when (or (and (= ev-type 1) (= ev-code 330) (= ev-val 1))       ; EV_KEY BTN_TOUCH down
                         (and (= ev-type 3) (= ev-code 57) (>= ev-val 0)))     ; EV_ABS ABS_MT_TRACKING_ID >= 0
                  do (setf tapped t))))
      tapped)))

(defun sd-vt-active-p (&optional (expected "tty1"))
  (let ((act (sd-read-first-line "/sys/class/tty/tty0/active")))
    (or (null act) (string= act expected))))

;;; ---------------------------------------------------------------------------
;;; Live Telemetry Collectors (Pure Lisp + Direct Daemon RPCs)
;;; ---------------------------------------------------------------------------

(defstruct (sd-collector-state (:constructor make-sd-collector-state))
  (prev-cpu-total nil)
  (prev-cpu-idle  nil)
  (cpu-history    nil)
  (last-slow-ts   -1000.0d0)
  (wifi-ssid      nil)
  (ntp-summary    "SYNCING")
  (containers     nil)
  (container-err  nil))

(defun %sd-read-cpu-totals ()
  (let ((line (sd-read-first-line "/proc/stat")))
    (when (and line (uiop:string-prefix-p "cpu " line))
      (let* ((nums (loop for tok in (rest (%split-whitespace line))
                         for v = (ignore-errors (parse-integer tok))
                         when v collect v)))
        (when (>= (length nums) 4)
          (values (reduce #'+ nums)
                  (+ (fourth nums) (or (fifth nums) 0))))))))

(defun %sd-sample-cpu (st)
  (multiple-value-bind (total idle) (%sd-read-cpu-totals)
    (let ((pct 0.0))
      (when (and total idle (sd-collector-state-prev-cpu-total st))
        (let ((dt (- total (sd-collector-state-prev-cpu-total st)))
              (di (- idle (sd-collector-state-prev-cpu-idle st))))
          (when (plusp dt)
            (setf pct (max 0.0 (min 100.0 (* 100.0 (/ (- dt di) (float dt)))))))))
      (when (and total idle)
        (setf (sd-collector-state-prev-cpu-total st) total
              (sd-collector-state-prev-cpu-idle st) idle))
      (let ((hist (append (sd-collector-state-cpu-history st) (list pct))))
        (when (> (length hist) 48)
          (setf hist (nthcdr (- (length hist) 48) hist)))
        (setf (sd-collector-state-cpu-history st) hist))
      pct)))

(defun %sd-read-meminfo ()
  (let ((total-kb nil) (avail-kb nil))
    (ignore-errors
      (with-open-file (in "/proc/meminfo" :direction :input)
        (loop for line = (read-line in nil nil) while line do
          (let ((parts (%split-whitespace line)))
            (cond
              ((string= (first parts) "MemTotal:")
               (setf total-kb (ignore-errors (parse-integer (second parts)))))
              ((string= (first parts) "MemAvailable:")
               (setf avail-kb (ignore-errors (parse-integer (second parts))))))))))
    (if (and total-kb avail-kb (plusp total-kb))
        (let* ((used-kb (max 0 (- total-kb avail-kb)))
               (pct (* 100.0 (/ used-kb (float total-kb)))))
          (list :used-mib (round used-kb 1024)
                :total-mib (round total-kb 1024)
                :pct pct))
        (list :used-mib 0 :total-mib 0 :pct 0.0))))

(defun %sd-read-uptime-seconds ()
  (let* ((line (sd-read-first-line "/proc/uptime"))
         (tok (and line (first (%split-whitespace line)))))
    (or (and tok (ignore-errors (parse-integer tok :junk-allowed t))) 0)))

(defun sd-format-uptime (secs)
  (let* ((s (max 0 (or secs 0)))
         (days (floor s 86400))
         (rem1 (mod s 86400))
         (hrs (floor rem1 3600))
         (mins (floor (mod rem1 3600) 60)))
    (cond
      ((plusp days) (format nil "~Dd ~Dh ~Dm" days hrs mins))
      ((plusp hrs)  (format nil "~Dh ~Dm" hrs mins))
      (t            (format nil "~Dm ~Ds" mins (mod s 60))))))

(defun %sd-read-thermal-c ()
  (let ((best nil) (fallback nil))
    (when (%exists-p "/sys/class/thermal")
      (dolist (z (%directory-entries "/sys/class/thermal"))
        (when (uiop:string-prefix-p "thermal_zone" z)
          (let* ((zdir (format nil "/sys/class/thermal/~A" z))
                 (ztype (sd-read-first-line (format nil "~A/type" zdir)))
                 (tstr (sd-read-first-line (format nil "~A/temp" zdir)))
                 (tval (and tstr (ignore-errors (parse-integer tstr)))))
            (when (and tval (> tval 1000))
              (let ((c (round tval 1000)))
                (if (and ztype (or (string= ztype "x86_pkg_temp") (string= ztype "TCPU")))
                    (setf best c)
                    (unless fallback (setf fallback c)))))))))
    (or best fallback)))

(defun %sd-read-power-ups ()
  (let ((ac-online nil) (bat-cap nil) (bat-status nil))
    (when (%exists-p "/sys/class/power_supply")
      (dolist (ps (sort (copy-list (%directory-entries "/sys/class/power_supply")) #'string<))
        (let* ((pdir (format nil "/sys/class/power_supply/~A" ps))
               (ptype (sd-read-first-line (format nil "~A/type" pdir))))
          (cond
            ((equal ptype "Mains")
             (let ((on (sd-read-first-line (format nil "~A/online" pdir))))
               (when (equal on "1") (setf ac-online t))))
            ((equal ptype "Battery")
             (let ((cap (sd-read-first-line (format nil "~A/capacity" pdir)))
                   (st (sd-read-first-line (format nil "~A/status" pdir))))
               (when cap (setf bat-cap (ignore-errors (parse-integer cap))))
               (when st (setf bat-status st))))))))
    (list :ac-online ac-online :battery-pct bat-cap :battery-status bat-status)))

(defun %sd-read-wifi-rssi ()
  (ignore-errors
    (with-open-file (in "/proc/net/wireless" :direction :input)
      (read-line in nil nil)
      (read-line in nil nil)
      (let ((line (read-line in nil nil)))
        (when line
          (let ((parts (%split-whitespace line)))
            (when (>= (length parts) 4)
              (let ((dbm (ignore-errors (parse-integer (fourth parts) :junk-allowed t))))
                (when dbm dbm)))))))))

(defun %sd-read-disk-usage (path)
  "Read used/total GiB and percent for PATH using df -B1 -P."
  (handler-case
      (multiple-value-bind (rc out)
          (%reg-run "df" (list "-B1" "-P" path) :check nil)
        (when (zerop rc)
          (let* ((lines (remove "" (%split-char out #\Newline) :test #'string=))
                 (row (and (>= (length lines) 2) (%split-whitespace (second lines)))))
            (when (>= (length row) 5)
              (let ((total (ignore-errors (parse-integer (second row))))
                    (used (ignore-errors (parse-integer (third row)))))
                (when (and total used (plusp total))
                  (list :used-gib (/ used 1073741824.0)
                        :total-gib (/ total 1073741824.0)
                        :pct (* 100.0 (/ used (float total))))))))))
    (error () nil)))

(defun %sd-run-bounded (prog args &key (timeout-secs 3))
  "Run PROG with ARGS under coreutils `timeout` (when available) so a stalled daemon can never freeze the display or HTTP loop."
  (if (%build-find-program "timeout")
      (%reg-run "timeout"
                (append (list "-k" "1" (format nil "~D" timeout-secs) prog) args)
                :check nil)
      (%reg-run prog args :check nil)))

(defun %sd-run-slow-probes (st)
  (let ((now (monotonic-seconds)))
    (when (>= (- now (sd-collector-state-last-slow-ts st)) 8.0d0)
      (setf (sd-collector-state-last-slow-ts st) now)
      ;; 1. Wi-Fi SSID via iwctl (best-effort, bounded so early boot never blocks)
      (ignore-errors
        (when (and (%build-find-program "iwctl")
                   (%exists-p "/run/dbus/system_bus_socket"))
          (multiple-value-bind (rc out)
              (%sd-run-bounded "iwctl" '("station" "wlan0" "show") :timeout-secs 2)
            (when (zerop rc)
              (let ((found nil))
                (dolist (line (%split-char out #\Newline))
                  (when (search "Connected network" line)
                    (let* ((pos (+ (search "Connected network" line) 17))
                           (val (string-trim '(#\Space #\Tab #\Return) (subseq line pos))))
                      (when (plusp (length val))
                        (setf found val)))))
                (setf (sd-collector-state-wifi-ssid st) found))))))
      ;; 2. NTP tracking via chronyc
      (ignore-errors
        (when (%build-find-program "chronyc")
          (multiple-value-bind (rc out)
              (%sd-run-bounded "chronyc" '("tracking") :timeout-secs 2)
            (when (zerop rc)
              (let ((stratum nil) (offset nil))
                (dolist (line (%split-char out #\Newline))
                  (cond
                    ((uiop:string-prefix-p "Stratum" line)
                     (setf stratum (string-trim '(#\Space #\Tab #\Return)
                                                (subseq line (1+ (or (position #\: line) 0))))))
                    ((uiop:string-prefix-p "Last offset" line)
                     (let ((val (string-trim '(#\Space #\Tab #\Return)
                                             (subseq line (1+ (or (position #\: line) 0))))))
                       (setf offset (first (%split-whitespace val)))))))
                (setf (sd-collector-state-ntp-summary st)
                      (if (and stratum (string/= stratum "0"))
                          (format nil "STRATUM ~A~@[ (~As)~]" stratum offset)
                          "UNSYNCED")))))))
      ;; 3. Podman containers (rootful)
      (ignore-errors
        (when (%build-find-program "podman")
          (multiple-value-bind (rc out)
              (%sd-run-bounded "podman"
                               '("ps" "-a" "--format" "{{.Names}}|{{.State}}|{{.Image}}|{{.Status}}")
                               :timeout-secs 3)
            (if (zerop rc)
                (let ((rows nil))
                  (dolist (line (%split-char out #\Newline))
                    (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
                      (when (plusp (length trimmed))
                        (let ((parts (%split-char trimmed #\|)))
                          (when (>= (length parts) 4)
                            (push (list :name (first parts)
                                        :state (second parts)
                                        :image (third parts)
                                        :status (fourth parts))
                                  rows))))))
                  (setf (sd-collector-state-containers st) (nreverse rows)
                        (sd-collector-state-container-err st) nil))
                (setf (sd-collector-state-container-err st) "unavailable"))))))))

(defun sd-collect-snapshot (backend st)
  "Collect a pure-data live telemetry snapshot from BACKEND + Linux sysfs/procfs."
  (%sd-run-slow-probes st)
  (let* ((cpu-pct (%sd-sample-cpu st))
         (mem (%sd-read-meminfo))
         (disk (%sd-read-disk-usage "/"))
         (temp (%sd-read-thermal-c))
         (ups (%sd-read-power-ups))
         (rssi (%sd-read-wifi-rssi))
         (uptime (%sd-read-uptime-seconds))
         (hostname (or (sd-read-first-line "/etc/hostname") "lilac-headless"))
         (host-st (ignore-errors (%world-rpc backend :host-status nil)))
         (services (ignore-errors (list-os-services backend)))
         (links (ignore-errors (list-os-network-links backend)))
         (logs (ignore-errors (query-os-logs backend :limit 22)))
         (lan-ip nil) (lan-if nil) (ts-ip nil))
    (dolist (link links)
      (let ((name (os-network-link-name link))
            (v4s (os-network-link-ipv4-addresses link)))
        (cond
          ((equal name "tailscale0")
           (when v4s (setf ts-ip (first v4s))))
          ((and (not (equal name "lo")) (null lan-ip) v4s)
           (setf lan-ip (first v4s) lan-if name)))))
    (multiple-value-bind (sec min hour day month year) (decode-universal-time (get-universal-time))
      (list :hostname hostname
            :clock (format nil "~2,'0D:~2,'0D:~2,'0D" hour min sec)
            :date (format nil "~4,'0D-~2,'0D-~2,'0D" year month day)
            :uptime-seconds uptime
            :uptime-text (sd-format-uptime uptime)
            :running-os (or (getf host-st :running) "os-001")
            :active-os (or (getf host-st :active) (getf host-st :running) "os-001")
            :known-good-os (getf host-st :known-good)
            :host-profile (or (getf host-st :profile) :headless)
            :baseline-id (getf host-st :baseline-id)
            :baseline-format (getf host-st :baseline-format)
            :host-trial (getf host-st :host-trial)
            :host-notice (getf host-st :notice)
            :lan-ip (or lan-ip "NO IP")
            :lan-if (or lan-if "-")
            :wifi-ssid (sd-collector-state-wifi-ssid st)
            :wifi-rssi rssi
            :tailscale-ip ts-ip
            :ntp (sd-collector-state-ntp-summary st)
            :cpu-pct cpu-pct
            :cpu-history (copy-list (sd-collector-state-cpu-history st))
            :temp-c temp
            :mem mem
            :disk disk
            :ups ups
            :services (mapcar (lambda (s)
                                (list :name (string-downcase (symbol-name (os-service-name s)))
                                      :state (os-service-state s)
                                      :pid (os-service-pid s)
                                      :restarts (or (os-service-restart-count s) 0)))
                              (or services nil))
            :containers (sd-collector-state-containers st)
            :logs (mapcar (lambda (entry)
                            (list :timestamp (os-log-timestamp entry)
                                  :level (os-log-level entry)
                                  :source (os-log-source entry)
                                  :subsystem (os-log-subsystem entry)
                                  :message (os-log-message entry)))
                          (or logs nil))))))

;;; ---------------------------------------------------------------------------
;;; LILAC Chroma Lithograph 1280x720 Page Renderers
;;; ---------------------------------------------------------------------------

(defun %sd-format-log-time (ts)
  (if (and (integerp ts) (>= ts 3000000000))
      (multiple-value-bind (s m h) (decode-universal-time ts)
        (format nil "~2,'0D:~2,'0D:~2,'0D" h m s))
      "--:--:--"))

(defun %sd-level-color (level)
  (case level
    ((:error :fatal :critical) +sd-rose+)
    ((:warn :warning) +sd-amber+)
    (otherwise +sd-muted+)))

(defun %sd-render-header (canvas snap page)
  ;; Top 4px signature lilac accent bar
  (sd-fill-rect canvas 0 0 (sd-canvas-width canvas) 4 +sd-lilac+)
  (sd-fill-rect canvas 0 4 (sd-canvas-width canvas) 68 +sd-header-bg+)
  (sd-fill-rect canvas 0 72 (sd-canvas-width canvas) 1 +sd-border+)
  ;; Monogram + Hostname
  (sd-draw-lilac-mark canvas 16 24)
  (let* ((host (getf snap :hostname))
         (host-w (* (length host) 24)))
    (sd-draw-text canvas 54 26 host +sd-ink+ :scale 3 :max-chars 16)
    ;; OS Generation or Active OTA Trial Pill
    (let* ((trial (getf snap :host-trial))
           (pill-x (+ 54 (min host-w (* 16 24)) 18)))
      (if trial
          (sd-draw-pill canvas pill-x 24
                        (format nil "TRIAL ~D/~Ds"
                                (or (getf trial :elapsed-seconds) 0)
                                (or (getf trial :required-seconds) 30))
                        +sd-amber+ +sd-amber-bg+ :scale 2)
          (sd-draw-pill canvas pill-x 24
                        (sd-truncate (getf snap :running-os) 22)
                        +sd-emerald+ +sd-emerald-bg+ :scale 2))))
  ;; Page tabs (right-center)
  (let ((tab-x 724))
    (dolist (spec '((0 "1:OVR") (1 "2:SVC") (2 "3:LOG")))
      (let* ((idx (first spec))
             (lbl (second spec))
             (active (= idx page))
             (pw (sd-draw-pill canvas tab-x 24 lbl
                               (if active +sd-bg+ +sd-muted+)
                               (if active +sd-lilac+ +sd-track+)
                               :scale 2)))
        (incf tab-x (+ pw 8)))))
  ;; Clock + Uptime (far right)
  (sd-draw-text canvas 1072 16 (or (getf snap :clock) "--:--:--") +sd-ink+ :scale 2)
  (sd-draw-text canvas 1072 42 (format nil "UP ~A" (sd-truncate (getf snap :uptime-text) 12)) +sd-muted+ :scale 2))

(defun %sd-render-overview (canvas snap)
  ;; Card 1 (Top-Left): Network & Mesh
  (let* ((lan-ip (getf snap :lan-ip))
         (lan-bare (let ((p (position #\/ lan-ip))) (if p (subseq lan-ip 0 p) lan-ip)))
         (lan-ok (not (equal lan-ip "NO IP")))
         (ts-ip (getf snap :tailscale-ip))
         (ts-bare (and ts-ip (let ((p (position #\/ ts-ip))) (if p (subseq ts-ip 0 p) ts-ip))))
         (ssid (getf snap :wifi-ssid))
         (rssi (getf snap :wifi-rssi)))
    (sd-draw-card canvas 16 86 616 222 "NETWORK & MESH"
                  :badge-text (if lan-ok (format nil "~A UP" (string-upcase (getf snap :lan-if))) "OFFLINE")
                  :badge-fg (if lan-ok +sd-emerald+ +sd-rose+)
                  :badge-bg (if lan-ok +sd-emerald-bg+ +sd-rose-bg+))
    (sd-draw-text canvas 32 138 "LAN IP" +sd-muted+ :scale 2)
    (sd-draw-text canvas 32 162 lan-bare (if lan-ok +sd-ink+ +sd-rose+) :scale 3 :max-chars 22)
    (sd-draw-text canvas 32 204 "TAILSCALE" +sd-muted+ :scale 2)
    (sd-draw-text canvas 196 204 (or ts-bare "NOT CONNECTED") (if ts-bare +sd-sky+ +sd-dim+) :scale 2 :max-chars 24)
    (sd-draw-text canvas 32 236 "WI-FI" +sd-muted+ :scale 2)
    (sd-draw-text canvas 196 236
                  (format nil "~A~@[ (~D dBm)~]" (sd-truncate (or ssid "-") 16) rssi)
                  +sd-ink+ :scale 2 :max-chars 26)
    (sd-draw-text canvas 32 268 "NTP SYNC" +sd-muted+ :scale 2)
    (sd-draw-text canvas 196 268 (sd-truncate (or (getf snap :ntp) "SYNCING") 26) +sd-lilac-soft+ :scale 2))

  ;; Card 2 (Top-Right): System Gauges, Battery UPS & Sparklines
  (let* ((cpu (or (getf snap :cpu-pct) 0.0))
         (temp (getf snap :temp-c))
         (mem (getf snap :mem))
         (disk (getf snap :disk))
         (ups (getf snap :ups))
         (ac (getf ups :ac-online))
         (bat (getf ups :battery-pct))
         (temp-col (cond ((null temp) +sd-muted+)
                         ((>= temp 80) +sd-rose+)
                         ((>= temp 68) +sd-amber+)
                         (t +sd-emerald+))))
    (sd-draw-card canvas 648 86 616 222 "SYSTEM & UPS"
                  :badge-text (if temp (format nil "~D C" temp) "TEMP N/A")
                  :badge-fg temp-col
                  :badge-bg (cond ((and temp (>= temp 80)) +sd-rose-bg+)
                                  ((and temp (>= temp 68)) +sd-amber-bg+)
                                  (t +sd-emerald-bg+)))
    ;; CPU + Sparkline
    (sd-draw-text canvas 664 138 (format nil "CPU ~4,1F%" cpu) +sd-ink+ :scale 2)
    (sd-draw-sparkline canvas 832 134 416 44 (getf snap :cpu-history))
    ;; RAM bar
    (let ((mpct (or (getf mem :pct) 0.0)))
      (sd-draw-text canvas 664 192
                    (format nil "RAM ~,1F/~,1FG"
                            (/ (or (getf mem :used-mib) 0) 1024.0)
                            (/ (or (getf mem :total-mib) 0) 1024.0))
                    +sd-ink+ :scale 2)
      (sd-draw-progress-bar canvas 916 193 332 16 mpct
                            (if (>= mpct 85.0) +sd-rose+ +sd-lilac+)))
    ;; eMMC disk bar
    (let ((dpct (or (getf disk :pct) 0.0)))
      (sd-draw-text canvas 664 228
                    (format nil "MMC ~,1F/~DG"
                            (or (getf disk :used-gib) 0.0)
                            (round (or (getf disk :total-gib) 0.0)))
                    +sd-ink+ :scale 2)
      (sd-draw-progress-bar canvas 916 229 332 16 dpct
                            (if (>= dpct 85.0) +sd-amber+ +sd-sky+)))
    ;; Mini-UPS Battery bar
    (sd-draw-text canvas 664 266
                  (cond
                    ((and ac bat) (format nil "UPS AC ~D%" bat))
                    (bat          (format nil "UPS BAT ~D%" bat))
                    (ac           "UPS AC ONLY")
                    (t            "UPS N/A"))
                  (if ac +sd-emerald+ +sd-amber+) :scale 2)
    (sd-draw-progress-bar canvas 916 267 332 16 (or bat (if ac 100.0 0.0))
                          (if ac +sd-emerald+ +sd-amber+)))

  ;; Card 3 (Mid-Left): LILAC Services
  (let* ((svcs (remove "console-shell" (getf snap :services)
                       :key (lambda (s) (getf s :name)) :test #'string=))
         (total (length svcs))
         (running (count :running svcs :key (lambda (s) (getf s :state))))
         (all-ok (and (plusp total) (= running total))))
    (sd-draw-card canvas 16 322 616 240 "LILAC SERVICES"
                  :badge-text (format nil "~D/~D UP" running total)
                  :badge-fg (if all-ok +sd-emerald+ +sd-amber+)
                  :badge-bg (if all-ok +sd-emerald-bg+ +sd-amber-bg+))
    (loop for svc in svcs
          for idx from 0 below 12
          for col = (mod idx 2)
          for row = (floor idx 2)
          for sx = (+ 32 (* col 296))
          for sy = (+ 372 (* row 30))
          for st = (getf svc :state)
          for dot-col = (case st
                          (:running +sd-emerald+)
                          (:starting +sd-sky+)
                          ((:failed :crashed) +sd-rose+)
                          (otherwise +sd-amber+))
          do (sd-draw-dot canvas (+ sx 6) (+ sy 8) 5 dot-col)
             (sd-draw-text canvas (+ sx 20) sy (sd-truncate (getf svc :name) 17) +sd-ink+ :scale 2)))

  ;; Card 4 (Mid-Right): Podman Containers
  (let* ((conts (getf snap :containers))
         (total (length conts))
         (up (count-if (lambda (c) (string-equal (or (getf c :state) "") "running")) conts)))
    (sd-draw-card canvas 648 322 616 240 "PODMAN CONTAINERS"
                  :badge-text (if (plusp total) (format nil "~D/~D RUN" up total) "READY")
                  :badge-fg (if (plusp up) +sd-emerald+ +sd-sky+)
                  :badge-bg (if (plusp up) +sd-emerald-bg+ +sd-sky-bg+))
    (if (null conts)
        (progn
          (sd-draw-text canvas 668 404 "0 ACTIVE CONTAINERS" +sd-muted+ :scale 2)
          (sd-draw-text canvas 668 440 "HYBRID PODMAN READY" +sd-lilac-soft+ :scale 2)
          (sd-draw-text canvas 668 470 "CGROUPFS V2 | OVERLAY | @CONTAINERS" +sd-dim+ :scale 2))
        (loop for c in conts
              for idx from 0 below 6
              for sy = (+ 374 (* idx 30))
              for running-p = (string-equal (or (getf c :state) "") "running")
              do (sd-draw-dot canvas 670 (+ sy 8) 5 (if running-p +sd-emerald+ +sd-amber+))
                 (sd-draw-text canvas 684 sy (sd-truncate (getf c :name) 14) +sd-ink+ :scale 2)
                 (sd-draw-text canvas 920 sy (sd-truncate (getf c :status) 20)
                               (if running-p +sd-muted+ +sd-amber+) :scale 2))))

  ;; Card 5 (Bottom Strip): Live lilac-logd Ticker
  (sd-draw-card canvas 16 576 1248 130 "LIVE LOGS (LILAC-LOGD)"
                :badge-text "TAP: WAKE/PAGE | ALT+F2: SHELL"
                :badge-fg +sd-muted+
                :badge-bg +sd-track+)
  (let* ((logs (getf snap :logs))
         (recent (last logs 3)))
    (if (null recent)
        (sd-draw-text canvas 32 634 "WAITING FOR LILAC-LOGD EVENTS..." +sd-dim+ :scale 2)
        (loop for entry in recent
              for idx from 0 below 3
              for ly = (+ 622 (* idx 26))
              for ts = (%sd-format-log-time (getf entry :timestamp))
              for src = (string-upcase (sd-truncate (format nil "~A" (or (getf entry :source) "sys")) 8))
              for msg = (sd-truncate (or (getf entry :message) "") 54)
              do (sd-draw-text canvas 32 ly ts +sd-dim+ :scale 2)
                 (sd-draw-text canvas 176 ly src (%sd-level-color (getf entry :level)) :scale 2)
                 (sd-draw-text canvas 324 ly msg +sd-ink+ :scale 2)))))

(defun %sd-render-containers-page (canvas snap)
  (let ((svcs (getf snap :services))
        (conts (getf snap :containers)))
    (sd-draw-card canvas 16 86 616 620 "ALL LILAC SERVICES"
                  :badge-text (format nil "~D TOTAL" (length svcs))
                  :badge-fg +sd-lilac-soft+ :badge-bg +sd-lilac-dim+)
    (sd-draw-text canvas 32 134 "SERVICE" +sd-muted+ :scale 2)
    (sd-draw-text canvas 356 134 "STATE" +sd-muted+ :scale 2)
    (sd-draw-text canvas 500 134 "PID" +sd-muted+ :scale 2)
    (loop for s in svcs
          for idx from 0 below 18
          for sy = (+ 166 (* idx 29))
          for st = (getf s :state)
          do (sd-draw-text canvas 32 sy (sd-truncate (getf s :name) 19) +sd-ink+ :scale 2)
             (sd-draw-text canvas 356 sy (string-upcase (symbol-name (or st :unknown)))
                           (if (eq st :running) +sd-emerald+ +sd-amber+) :scale 2 :max-chars 8)
             (sd-draw-text canvas 500 sy (if (getf s :pid) (format nil "~D" (getf s :pid)) "-")
                           +sd-muted+ :scale 2 :max-chars 7))

    (sd-draw-card canvas 648 86 616 620 "PODMAN CONTAINERS & OS"
                  :badge-text (format nil "~D CONTAINERS" (length conts))
                  :badge-fg +sd-sky+ :badge-bg +sd-sky-bg+)
    (sd-draw-text canvas 664 134 (format nil "OS: ~A" (sd-truncate (getf snap :running-os) 30)) +sd-emerald+ :scale 2)
    (when (getf snap :host-notice)
      (sd-draw-text canvas 664 162 (sd-truncate (getf snap :host-notice) 36) +sd-amber+ :scale 2))
    (if (null conts)
        (sd-draw-text canvas 664 220 "NO CONTAINERS PRESENT | PODMAN READY" +sd-muted+ :scale 2)
        (loop for c in conts
              for idx from 0 below 16
              for sy = (+ 200 (* idx 30))
              for up = (string-equal (or (getf c :state) "") "running")
              do (sd-draw-dot canvas 670 (+ sy 8) 5 (if up +sd-emerald+ +sd-amber+))
                 (sd-draw-text canvas 684 sy (sd-truncate (getf c :name) 15) +sd-ink+ :scale 2)
                 (sd-draw-text canvas 936 sy (sd-truncate (getf c :image) 19) +sd-muted+ :scale 2)))))

(defun %sd-render-logs-page (canvas snap)
  (let ((logs (getf snap :logs)))
    (sd-draw-card canvas 16 86 1248 620 "LIVE LILAC-LOGD STREAM"
                  :badge-text (format nil "~D RECENT" (length logs))
                  :badge-fg +sd-lilac-soft+ :badge-bg +sd-lilac-dim+)
    (if (null logs)
        (sd-draw-text canvas 32 150 "NO LOG ENTRIES AVAILABLE." +sd-muted+ :scale 2)
        (loop for entry in (last logs 19)
              for idx from 0 below 19
              for ly = (+ 136 (* idx 29))
              for ts = (%sd-format-log-time (getf entry :timestamp))
              for lvl = (string-upcase (sd-truncate (symbol-name (or (getf entry :level) :info)) 4))
              for src = (sd-truncate (format nil "~A" (or (getf entry :source) "sys")) 10)
              for msg = (sd-truncate (or (getf entry :message) "") 47)
              do (sd-draw-text canvas 32 ly ts +sd-dim+ :scale 2)
                 (sd-draw-text canvas 176 ly lvl (%sd-level-color (getf entry :level)) :scale 2)
                 (sd-draw-text canvas 260 ly src +sd-lilac-soft+ :scale 2)
                 (sd-draw-text canvas 440 ly msg +sd-ink+ :scale 2)))))

(defun sd-render-frame (canvas snap &optional (page 0))
  "Render SNAP onto CANVAS for PAGE (0=Overview, 1=Services/Containers, 2=Logs)."
  (sd-clear canvas +sd-bg+)
  (%sd-render-header canvas snap page)
  (case page
    (1 (%sd-render-containers-page canvas snap))
    (2 (%sd-render-logs-page canvas snap))
    (otherwise (%sd-render-overview canvas snap)))
  canvas)

;;; ---------------------------------------------------------------------------
;;; ANSI 24-bit Terminal Renderer (for SSH Preview: `lilac-ctl status-display --ansi`)
;;; ---------------------------------------------------------------------------

(defun sd-render-ansi (snap &key (stream *standard-output*) (clear nil))
  (let ((esc (code-char 27))
        (mem (getf snap :mem))
        (disk (getf snap :disk))
        (ups (getf snap :ups))
        (svcs (remove "console-shell" (getf snap :services)
                      :key (lambda (s) (getf s :name)) :test #'string=))
        (conts (getf snap :containers)))
    (when clear
      (format stream "~C[2J~C[H" esc esc))
    (format stream "~C[1;38;2;196;181;253m=== LILAC HEADLESS :: ~A ===~C[0m  [~A]  ~A  UP ~A~%"
            esc (getf snap :hostname) esc
            (getf snap :running-os) (getf snap :clock) (getf snap :uptime-text))
    (when (getf snap :host-trial)
      (let ((tr (getf snap :host-trial)))
        (format stream "~C[1;38;2;251;191;36m  OTA TRIAL: ~A (~D/~Ds healthy=~A)~C[0m~%"
                esc (getf tr :id) (or (getf tr :elapsed-seconds) 0)
                (or (getf tr :required-seconds) 30) (getf tr :healthy-p) esc)))
    (format stream "  LAN: ~A (~A)  |  Tailscale: ~A  |  Wi-Fi: ~A~@[ (~D dBm)~]  |  NTP: ~A~%"
            (getf snap :lan-ip) (getf snap :lan-if)
            (or (getf snap :tailscale-ip) "-")
            (or (getf snap :wifi-ssid) "-")
            (getf snap :wifi-rssi)
            (getf snap :ntp))
    (format stream "  CPU: ~4,1F%  |  Temp: ~A  |  RAM: ~,1F/~,1F GiB (~D%)  |  eMMC: ~,1F/~D GiB (~D%)  |  UPS: ~A~@[ ~D%~]~%"
            (or (getf snap :cpu-pct) 0.0)
            (if (getf snap :temp-c) (format nil "~DC" (getf snap :temp-c)) "n/a")
            (/ (or (getf mem :used-mib) 0) 1024.0)
            (/ (or (getf mem :total-mib) 0) 1024.0)
            (round (or (getf mem :pct) 0.0))
            (or (getf disk :used-gib) 0.0)
            (round (or (getf disk :total-gib) 0.0))
            (round (or (getf disk :pct) 0.0))
            (if (getf ups :ac-online) "AC" "BAT")
            (getf ups :battery-pct))
    (format stream "  Services: ~D/~D running  |  Podman: ~D containers~%"
            (count :running svcs :key (lambda (s) (getf s :state)))
            (length svcs)
            (length conts))
    (dolist (entry (last (getf snap :logs) 4))
      (format stream "    ~A [~A] ~A~%"
              (%sd-format-log-time (getf entry :timestamp))
              (or (getf entry :source) "sys")
              (sd-truncate (or (getf entry :message) "") 90)))
    (finish-output stream)))

;;; ---------------------------------------------------------------------------
;;; Read-Only JSON & HTML Status Renderers (Zero External Dependencies)
;;; ---------------------------------------------------------------------------

(defun %sd-json-escape (str stream)
  (write-char #\" stream)
  (when str
    (loop for ch across (if (stringp str) str (format nil "~A" str))
          for code = (char-code ch) do
            (cond
              ((char= ch #\") (write-string "\\\"" stream))
              ((char= ch #\\) (write-string "\\\\" stream))
              ((char= ch #\Newline) (write-string "\\n" stream))
              ((char= ch #\Return) (write-string "\\r" stream))
              ((char= ch #\Tab) (write-string "\\t" stream))
              ((< code 32) (format stream "\\u~4,'0X" code))
              (t (write-char ch stream)))))
  (write-char #\" stream))

(defun %sd-json-val (val stream)
  (cond
    ((null val) (write-string "null" stream))
    ((eq val t) (write-string "true" stream))
    ((eq val :false) (write-string "false" stream))
    ((integerp val) (format stream "~D" val))
    ((realp val)
     (if (and (floatp val)
              (or (sb-ext:float-nan-p val) (sb-ext:float-infinity-p val)))
         (write-string "null" stream)
         (format stream "~,2F" (float val 0.0d0))))
    ((stringp val) (%sd-json-escape val stream))
    ((symbolp val) (%sd-json-escape (string-downcase (symbol-name val)) stream))
    (t (%sd-json-escape (format nil "~A" val) stream))))

(defun %sd-json-bool (val)
  (if val t :false))

(defun %sd-json-fields (pairs stream)
  (write-char #\{ stream)
  (loop for (k v) on pairs by #'cddr
        for first = t then nil do
          (unless first (write-char #\, stream))
          (%sd-json-escape k stream)
          (write-char #\: stream)
          (if (functionp v)
              (funcall v stream)
              (%sd-json-val v stream)))
  (write-char #\} stream))

(defun sd-snapshot-to-json (snap)
  "Serialize live telemetry SNAP into strict RFC 8259 JSON (schema_version 1)."
  (let* ((mem (getf snap :mem))
         (disk (getf snap :disk))
         (ups (getf snap :ups))
         (trial (getf snap :host-trial))
         (svcs (remove "console-shell" (getf snap :services)
                       :key (lambda (s) (getf s :name)) :test #'string=))
         (conts (getf snap :containers))
         (logs (last (getf snap :logs) 20)))
    (with-output-to-string (out)
      (%sd-json-fields
       (list
        "schema_version" 1
        "hostname" (getf snap :hostname)
        "date" (getf snap :date)
        "clock" (getf snap :clock)
        "uptime_seconds" (or (getf snap :uptime-seconds) 0)
        "uptime" (getf snap :uptime-text)
        "os" (lambda (s)
               (%sd-json-fields
                (list
                 "profile" (or (getf snap :host-profile) :headless)
                 "running" (getf snap :running-os)
                 "active" (or (getf snap :active-os) (getf snap :running-os))
                 "known_good" (getf snap :known-good-os)
                 "baseline_id" (getf snap :baseline-id)
                 "baseline_format" (getf snap :baseline-format)
                 "notice" (getf snap :host-notice)
                 "trial" (if trial
                             (lambda (ts)
                               (%sd-json-fields
                                (list "id" (getf trial :id)
                                      "release_id" (getf trial :release-id)
                                      "previous" (getf trial :previous)
                                      "healthy" (%sd-json-bool (getf trial :healthy-p))
                                      "elapsed_seconds" (or (getf trial :elapsed-seconds) 0)
                                      "required_seconds" (or (getf trial :required-seconds) 30))
                                ts))
                             nil))
                s))
        "network" (lambda (s)
                    (%sd-json-fields
                     (list "lan_ip" (getf snap :lan-ip)
                           "lan_if" (getf snap :lan-if)
                           "tailscale_ip" (getf snap :tailscale-ip)
                           "wifi_ssid" (getf snap :wifi-ssid)
                           "wifi_rssi_dbm" (getf snap :wifi-rssi)
                           "ntp" (getf snap :ntp))
                     s))
        "system" (lambda (s)
                   (%sd-json-fields
                    (list "cpu_percent" (or (getf snap :cpu-pct) 0.0)
                          "temp_c" (getf snap :temp-c)
                          "memory" (lambda (ms)
                                     (%sd-json-fields
                                      (list "used_mib" (or (getf mem :used-mib) 0)
                                            "total_mib" (or (getf mem :total-mib) 0)
                                            "percent" (or (getf mem :pct) 0.0))
                                      ms))
                          "disk" (lambda (ds)
                                   (%sd-json-fields
                                    (list "used_gib" (or (getf disk :used-gib) 0.0)
                                          "total_gib" (or (getf disk :total-gib) 0.0)
                                          "percent" (or (getf disk :pct) 0.0))
                                    ds))
                          "ups" (lambda (us)
                                  (%sd-json-fields
                                   (list "ac_online" (%sd-json-bool (getf ups :ac-online))
                                         "battery_percent" (getf ups :battery-pct)
                                         "status" (getf ups :battery-status))
                                   us)))
                    s))
        "services" (lambda (s)
                     (write-char #\[ s)
                     (loop for svc in svcs
                           for first = t then nil do
                             (unless first (write-char #\, s))
                             (%sd-json-fields
                              (list "name" (getf svc :name)
                                    "state" (getf svc :state)
                                    "pid" (getf svc :pid)
                                    "restarts" (or (getf svc :restarts) 0))
                              s))
                     (write-char #\] s))
        "containers" (lambda (s)
                       (write-char #\[ s)
                       (loop for c in conts
                             for first = t then nil do
                               (unless first (write-char #\, s))
                               (%sd-json-fields
                                (list "name" (getf c :name)
                                      "state" (getf c :state)
                                      "image" (getf c :image)
                                      "status" (getf c :status))
                                s))
                       (write-char #\] s))
        "logs" (lambda (s)
                 (write-char #\[ s)
                 (loop for entry in logs
                       for first = t then nil do
                         (unless first (write-char #\, s))
                         (%sd-json-fields
                          (list "time" (%sd-format-log-time (getf entry :timestamp))
                                "level" (or (getf entry :level) :info)
                                "source" (format nil "~A" (or (getf entry :source) "sys"))
                                "message" (or (getf entry :message) ""))
                          s))
                 (write-char #\] s)))
       out))))

(defun sd-snapshot-to-health-json (snap)
  "Compact JSON health summary for /healthz probes."
  (let* ((svcs (remove "console-shell" (getf snap :services)
                       :key (lambda (s) (getf s :name)) :test #'string=))
         (total (length svcs))
         (up (count :running svcs :key (lambda (s) (getf s :state)))))
    (with-output-to-string (out)
      (%sd-json-fields
       (list "ok" (%sd-json-bool (and (plusp total) (= up total)))
             "hostname" (getf snap :hostname)
             "running_os" (getf snap :running-os)
             "trial" (if (getf snap :host-trial) t :false)
             "services_running" up
             "services_total" total
             "containers_total" (length (getf snap :containers)))
       out))))

(defun %sd-html-escape (str)
  (if (null str)
      ""
      (with-output-to-string (out)
        (loop for ch across (if (stringp str) str (format nil "~A" str)) do
          (case ch
            (#\& (write-string "&amp;" out))
            (#\< (write-string "&lt;" out))
            (#\> (write-string "&gt;" out))
            (#\" (write-string "&quot;" out))
            (#\' (write-string "&#39;" out))
            (otherwise (write-char ch out)))))))

(defun sd-snapshot-to-html (snap)
  "Render a zero-JS, read-only LILAC Chroma Lithograph status HTML page."
  (let* ((mem (getf snap :mem))
         (disk (getf snap :disk))
         (ups (getf snap :ups))
         (trial (getf snap :host-trial))
         (svcs (remove "console-shell" (getf snap :services)
                       :key (lambda (s) (getf s :name)) :test #'string=))
         (svc-total (length svcs))
         (svc-up (count :running svcs :key (lambda (s) (getf s :state))))
         (conts (getf snap :containers))
         (cont-up (count-if (lambda (c) (string-equal (or (getf c :state) "") "running")) conts))
         (logs (last (getf snap :logs) 12))
         (ac (getf ups :ac-online))
         (bat (getf ups :battery-pct))
         (ram-pct (min 100 (max 0 (round (or (getf mem :pct) 0.0)))))
         (disk-pct (min 100 (max 0 (round (or (getf disk :pct) 0.0)))))
         (cpu-pct (min 100 (max 0 (round (or (getf snap :cpu-pct) 0.0)))))
         (bat-pct (min 100 (max 0 (or bat (if ac 100 0))))))
    (with-output-to-string (out)
      (format out "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">")
      (format out "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">")
      (format out "<meta http-equiv=\"refresh\" content=\"5\">")
      (format out "<title>LILAC :: ~A</title>" (%sd-html-escape (getf snap :hostname)))
      (format out "<style>
:root{color-scheme:dark;--bg:#121118;--hdr:#191724;--card:#1C1A26;--head:#232031;--bdr:#332E47;--trk:#282438;--lilac:#A78BFA;--soft:#C4B5FD;--ink:#F5F3FA;--mut:#9B94B2;--dim:#6E6785;--ok:#34D399;--okbg:#113328;--sky:#38BDF8;--skybg:#0F2B3B;--warn:#FBBF24;--warnbg:#3B2B0E;--err:#FB7185;--errbg:#3C1420}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.45 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.bar{height:4px;background:var(--lilac)}
header{background:var(--hdr);border-bottom:1px solid var(--bdr);padding:12px 18px;display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between}
.brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:18px;letter-spacing:.03em}
.mark{width:14px;height:14px;border-radius:3px;background:var(--lilac);display:inline-block}
.meta{display:flex;flex-wrap:wrap;gap:8px;align-items:center;color:var(--mut);font-size:12px}
.pill{padding:3px 9px;border-radius:4px;font-weight:700;font-size:12px}
.ok{color:var(--ok);background:var(--okbg)}.warn{color:var(--warn);background:var(--warnbg)}.sky{color:var(--sky);background:var(--skybg)}.lilac{color:var(--soft);background:#2D234A}
main{max-width:1180px;margin:0 auto;padding:16px;display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(320px,1fr))}
.card{background:var(--card);border:1px solid var(--bdr);border-radius:8px;overflow:hidden}
.card.wide{grid-column:1/-1}
.ch{background:var(--head);border-bottom:1px solid var(--bdr);padding:8px 12px;display:flex;align-items:center;justify-content:space-between;font-weight:700;font-size:12px;letter-spacing:.06em;color:var(--soft)}
.cb{padding:12px}
dl{margin:0;display:grid;grid-template-columns:auto 1fr;gap:6px 12px}
dt{color:var(--mut)}dd{margin:0;text-align:right;word-break:break-all}
.meter{margin:8px 0}.ml{display:flex;justify-content:space-between;font-size:13px;margin-bottom:4px}
.trk{height:9px;background:var(--trk);border-radius:4px;overflow:hidden}.fill{height:100%;background:var(--lilac)}.fill.sky{background:var(--sky)}.fill.ok{background:var(--ok)}.fill.warn{background:var(--warn)}
.svcs{display:grid;grid-template-columns:repeat(auto-fill,minmax(165px,1fr));gap:6px 10px}
.svc{display:flex;align-items:center;gap:7px;font-size:13px}.dot{width:8px;height:8px;border-radius:50%;flex:none}.dot.ok{background:var(--ok)}.dot.warn{background:var(--warn)}.dot.err{background:var(--err)}
table{width:100%;border-collapse:collapse;font-size:13px}th,td{text-align:left;padding:5px 6px;border-bottom:1px solid var(--trk)}th{color:var(--mut);font-weight:600}
.logs{font-size:12px;display:flex;flex-direction:column;gap:4px}.log{display:flex;gap:8px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.lt{color:var(--dim)}.ls{color:var(--soft);min-width:74px}
footer{max-width:1180px;margin:0 auto 18px;padding:0 16px;color:var(--dim);font-size:12px;display:flex;justify-content:space-between;flex-wrap:wrap;gap:8px}
a{color:var(--soft);text-decoration:none}a:hover{text-decoration:underline}
</style></head><body><div class=\"bar\"></div>")
      (format out "<header><div class=\"brand\"><span class=\"mark\"></span>~A <span class=\"pill ~A\">~A</span></div>"
              (%sd-html-escape (getf snap :hostname))
              (if trial "warn" "ok")
              (%sd-html-escape (getf snap :running-os)))
      (format out "<div class=\"meta\"><span>UP ~A</span><span>~A ~A</span><span class=\"pill lilac\">READ-ONLY</span></div></header><main>"
              (%sd-html-escape (getf snap :uptime-text))
              (%sd-html-escape (getf snap :date))
              (%sd-html-escape (getf snap :clock)))
      ;; Network card
      (format out "<section class=\"card\"><div class=\"ch\"><span>NETWORK &amp; MESH</span><span class=\"pill ~A\">~A</span></div><div class=\"cb\"><dl>"
              (if (getf snap :tailscale-ip) "ok" "warn")
              (if (getf snap :tailscale-ip) "TAILSCALE UP" "LAN ONLY"))
      (format out "<dt>LAN (~A)</dt><dd>~A</dd>" (%sd-html-escape (getf snap :lan-if)) (%sd-html-escape (getf snap :lan-ip)))
      (format out "<dt>Tailscale</dt><dd>~A</dd>" (%sd-html-escape (or (getf snap :tailscale-ip) "-")))
      (format out "<dt>Wi-Fi</dt><dd>~A~@[ (~D dBm)~]</dd>" (%sd-html-escape (or (getf snap :wifi-ssid) "-")) (getf snap :wifi-rssi))
      (format out "<dt>NTP</dt><dd>~A</dd>" (%sd-html-escape (getf snap :ntp)))
      (format out "</dl></div></section>")
      ;; System & UPS card
      (format out "<section class=\"card\"><div class=\"ch\"><span>SYSTEM &amp; UPS</span><span class=\"pill ~A\">~A</span></div><div class=\"cb\">"
              (if (and (getf snap :temp-c) (>= (getf snap :temp-c) 75)) "warn" "ok")
              (if (getf snap :temp-c) (format nil "~D &deg;C" (getf snap :temp-c)) "TEMP N/A"))
      (format out "<div class=\"meter\"><div class=\"ml\"><span>CPU</span><span>~,1F%</span></div><div class=\"trk\"><div class=\"fill\" style=\"width:~D%\"></div></div></div>"
              (or (getf snap :cpu-pct) 0.0) cpu-pct)
      (format out "<div class=\"meter\"><div class=\"ml\"><span>RAM</span><span>~,1F / ~,1F GiB (~D%)</span></div><div class=\"trk\"><div class=\"fill\" style=\"width:~D%\"></div></div></div>"
              (/ (or (getf mem :used-mib) 0) 1024.0) (/ (or (getf mem :total-mib) 0) 1024.0) ram-pct ram-pct)
      (format out "<div class=\"meter\"><div class=\"ml\"><span>Storage (/)</span><span>~,1F / ~D GiB (~D%)</span></div><div class=\"trk\"><div class=\"fill sky\" style=\"width:~D%\"></div></div></div>"
              (or (getf disk :used-gib) 0.0) (round (or (getf disk :total-gib) 0.0)) disk-pct disk-pct)
      (format out "<div class=\"meter\"><div class=\"ml\"><span>Mini-UPS</span><span>~A~@[ ~D%~]</span></div><div class=\"trk\"><div class=\"fill ~A\" style=\"width:~D%\"></div></div></div>"
              (if ac "AC" "BAT") bat (if ac "ok" "warn") bat-pct)
      (format out "</div></section>")
      ;; Services card
      (format out "<section class=\"card\"><div class=\"ch\"><span>LILAC SERVICES</span><span class=\"pill ~A\">~D/~D UP</span></div><div class=\"cb\"><div class=\"svcs\">"
              (if (and (plusp svc-total) (= svc-up svc-total)) "ok" "warn") svc-up svc-total)
      (dolist (s svcs)
        (let ((st (getf s :state)))
          (format out "<div class=\"svc\"><span class=\"dot ~A\"></span><span>~A</span></div>"
                  (cond ((eq st :running) "ok")
                        ((member st '(:failed :crashed)) "err")
                        (t "warn"))
                  (%sd-html-escape (getf s :name)))))
      (format out "</div></div></section>")
      ;; Containers card
      (format out "<section class=\"card\"><div class=\"ch\"><span>PODMAN CONTAINERS</span><span class=\"pill ~A\">~A</span></div><div class=\"cb\">"
              (if (plusp cont-up) "ok" "sky")
              (if (plusp (length conts)) (format nil "~D/~D RUN" cont-up (length conts)) "READY"))
      (if (null conts)
          (format out "<div style=\"color:var(--mut)\">0 active containers &mdash; Hybrid Podman ready (cgroupfs v2, @containers)</div>")
          (progn
            (format out "<table><thead><tr><th>Name</th><th>State</th><th>Status</th></tr></thead><tbody>")
            (dolist (c conts)
              (format out "<tr><td>~A</td><td>~A</td><td>~A</td></tr>"
                      (%sd-html-escape (getf c :name))
                      (%sd-html-escape (getf c :state))
                      (%sd-html-escape (getf c :status))))
            (format out "</tbody></table>")))
      (format out "</div></section>")
      ;; Logs card
      (format out "<section class=\"card wide\"><div class=\"ch\"><span>LIVE LOGS (LILAC-LOGD)</span><span class=\"pill lilac\">~D RECENT</span></div><div class=\"cb\"><div class=\"logs\">"
              (length logs))
      (dolist (entry logs)
        (format out "<div class=\"log\"><span class=\"lt\">~A</span><span class=\"ls\">~A</span><span>~A</span></div>"
                (%sd-html-escape (%sd-format-log-time (getf entry :timestamp)))
                (%sd-html-escape (string-upcase (format nil "~A" (or (getf entry :source) "sys"))))
                (%sd-html-escape (getf entry :message))))
      (format out "</div></div></section></main><footer><span>LILAC Headless Status (auto-refresh 5s)</span><span>Endpoints: <a href=\"/status.json\">/status.json</a> &middot; <a href=\"/healthz\">/healthz</a></span></footer></body></html>"))))

;;; ---------------------------------------------------------------------------
;;; Non-Blocking Read-Only HTTP/1.1 Server (sb-bsd-sockets)
;;; ---------------------------------------------------------------------------

(defun sd-parse-ipv4-vector (addr)
  "Parse dotted-quad IPv4 string ADDR into a 4-element vector, or NIL if invalid."
  (when (stringp addr)
    (let ((parts (%split-char addr #\.)))
      (when (= (length parts) 4)
        (let ((octs (loop for p in parts
                          for v = (and (plusp (length p))
                                       (every #'digit-char-p p)
                                       (ignore-errors (parse-integer p)))
                          collect v)))
          (when (every (lambda (n) (and (integerp n) (<= 0 n 255))) octs)
            (coerce octs 'vector)))))))

(defun sd-http-open-listener (bind-addr port)
  "Open a non-blocking TCP listening socket on BIND-ADDR:PORT. Returns (VALUES sock actual-port)."
  (let ((vec (sd-parse-ipv4-vector bind-addr)))
    (unless vec
      (%generation-error "Invalid --http-bind IPv4 address: ~S" bind-addr))
    (let ((sock (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
      (handler-case
          (progn
            (setf (sb-bsd-sockets:sockopt-reuse-address sock) t)
            (sb-bsd-sockets:socket-bind sock vec port)
            (sb-bsd-sockets:socket-listen sock 16)
            (setf (sb-bsd-sockets:non-blocking-mode sock) t)
            (multiple-value-bind (_addr actual-port) (sb-bsd-sockets:socket-name sock)
              (declare (ignore _addr))
              (values sock actual-port)))
        (error (e)
          (ignore-errors (sb-bsd-sockets:socket-close sock))
          (error e))))))

(defun sd-http-parse-request (raw)
  "Parse first HTTP request line from RAW string. Returns (VALUES method path) or (VALUES nil nil)."
  (when (and (stringp raw) (plusp (length raw)))
    (let* ((nl (or (position #\Newline raw) (length raw)))
           (line (string-trim '(#\Return #\Space #\Tab) (subseq raw 0 nl)))
           (parts (%split-whitespace line)))
      (when (>= (length parts) 2)
        (let* ((method (string-upcase (first parts)))
               (target (second parts))
               (qpos (position #\? target))
               (path (if qpos (subseq target 0 qpos) target)))
          (values method path))))))

(defun sd-http-route-response (method path json-body html-body health-body)
  "Pure read-only HTTP router. Returns complete HTTP/1.1 response string."
  (let ((crlf (format nil "~C~C" #\Return #\Newline)))
    (flet ((resp (status content-type body &key extra-headers (head-only nil))
             (let* ((bytes (sb-ext:string-to-octets (or body "") :external-format :utf-8))
                    (hdr (with-output-to-string (s)
                           (format s "HTTP/1.1 ~A~A" status crlf)
                           (format s "Content-Type: ~A~A" content-type crlf)
                           (format s "Content-Length: ~D~A" (length bytes) crlf)
                           (format s "Cache-Control: no-store~A" crlf)
                           (format s "X-Content-Type-Options: nosniff~A" crlf)
                           (dolist (eh extra-headers)
                             (format s "~A~A" eh crlf))
                           (format s "Connection: close~A~A" crlf crlf))))
               (if head-only hdr (concatenate 'string hdr (or body ""))))))
      (cond
        ((null method)
         (resp "400 Bad Request" "text/plain; charset=utf-8" "Bad Request"))
        ((not (member method '("GET" "HEAD") :test #'string=))
         (resp "405 Method Not Allowed" "text/plain; charset=utf-8" "Method Not Allowed (read-only)"
               :extra-headers '("Allow: GET, HEAD")))
        ((or (string= path "/") (string= path "/index.html"))
         (resp "200 OK" "text/html; charset=utf-8" html-body
               :extra-headers '("Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'")
               :head-only (string= method "HEAD")))
        ((or (string= path "/status.json") (string= path "/api/status"))
         (resp "200 OK" "application/json; charset=utf-8" json-body
               :head-only (string= method "HEAD")))
        ((string= path "/healthz")
         (resp "200 OK" "application/json; charset=utf-8" health-body
               :head-only (string= method "HEAD")))
        (t
         (resp "404 Not Found" "text/plain; charset=utf-8" "Not Found"
               :head-only (string= method "HEAD")))))))

(defun sd-http-poll-accept (listener json-body html-body health-body &key (max-per-tick 8))
  "Accept and serve up to MAX-PER-TICK pending non-blocking read-only HTTP connections."
  (when listener
    (loop repeat max-per-tick do
      (let ((client (handler-case
                        (sb-bsd-sockets:socket-accept listener)
                      (sb-bsd-sockets:interrupted-error () nil)
                      (error () nil))))
        (unless client (return))
        (unwind-protect
             (ignore-errors
               (setf (sb-bsd-sockets:non-blocking-mode client) nil)
               (let ((stream (sb-bsd-sockets:socket-make-stream
                              client :input t :output t
                                     :element-type '(unsigned-byte 8)
                                     :timeout 0.5
                                     :buffering :full)))
                 (let* ((buf (make-array 4096 :element-type '(unsigned-byte 8)))
                        (n (handler-case
                               (let ((count 0))
                                 (loop while (< count 4096) do
                                   (let ((b (read-byte stream nil nil)))
                                     (unless b (return))
                                     (setf (aref buf count) b)
                                     (incf count)
                                     (when (and (>= count 4)
                                                (= (aref buf (- count 4)) 13)
                                                (= (aref buf (- count 3)) 10)
                                                (= (aref buf (- count 2)) 13)
                                                (= (aref buf (- count 1)) 10))
                                       (return))))
                                 count)
                             (error () 0)))
                        (raw (if (plusp n)
                                 (sb-ext:octets-to-string buf :end n :external-format :latin-1)
                                 "")))
                   (multiple-value-bind (method path) (sd-http-parse-request raw)
                     (let* ((resp (sd-http-route-response method path json-body html-body health-body))
                            (out-bytes (sb-ext:string-to-octets resp :external-format :utf-8)))
                       (write-sequence out-bytes stream)
                       (finish-output stream))))))
          (ignore-errors (sb-bsd-sockets:socket-close client)))))))

;;; ---------------------------------------------------------------------------
;;; Main Event Loop (`lilac-ctl status-display`)
;;; ---------------------------------------------------------------------------

(defun run-status-display (backend &key (fb-path "/dev/fb0")
                                        (rotate :auto)
                                        (interval 2.0)
                                        (idle-dim-seconds 120.0)
                                        (active-brightness 75)
                                        (dim-brightness 15)
                                        (page 0)
                                        (ansi nil)
                                        (json nil)
                                        (http-bind "127.0.0.1")
                                        (http-port nil)
                                        (http-only nil)
                                        (once nil)
                                        (dump-ppm nil)
                                        (stream *standard-output*))
  "Run the headless LILAC Chroma Lithograph status display on /dev/fb0, ANSI/JSON stdout, PPM export, and/or read-only HTTP."
  (let* ((st (make-sd-collector-state))
         (cur-page (mod (or page 0) 3))
         (fb-name (subseq fb-path (1+ (or (position #\/ fb-path :from-end t) -1))))
         (use-fb (not (or ansi json dump-ppm http-only)))
         (fb-info (when use-fb (sd-detect-fb-info fb-name)))
         (eff-rot (cond
                    ((integerp rotate) (mod rotate 4))
                    (fb-info (getf fb-info :rotate))
                    (t 0)))
         (phys-w (or (getf fb-info :phys-width) 1280))
         (phys-h (or (getf fb-info :phys-height) 720))
         (stride (or (getf fb-info :stride) (* phys-w 4))))
    (multiple-value-bind (lw lh)
        (if dump-ppm
            (values 1280 720)
            (sd-logical-dimensions phys-w phys-h eff-rot))
      (let* ((canvas (when (or use-fb dump-ppm) (make-sd-canvas lw lh)))
             (fb-buf nil)
             (bl-dir nil) (bl-max nil)
             (touch-fd nil)
             (listener nil)
             (dimmed nil)
             (last-touch (monotonic-seconds))
             (last-tap-ts -10.0d0)
             (cached-json "{}")
             (cached-html "<html><body>Starting...</body></html>")
             (cached-health "{\"ok\":false}"))
        ;; Single-shot PPM export
        (when dump-ppm
          (let ((snap (sd-collect-snapshot backend st)))
            (sd-render-frame canvas snap cur-page)
            (sd-write-ppm canvas dump-ppm)
            (return-from run-status-display (list :ok t :ppm dump-ppm :width lw :height lh :page cur-page))))
        ;; JSON stdout mode
        (when json
          (loop
            (let ((snap (sd-collect-snapshot backend st)))
              (write-line (sd-snapshot-to-json snap) stream)
              (finish-output stream))
            (when once (return-from run-status-display (list :ok t :mode :json)))
            (sleep interval)))
        ;; ANSI mode
        (when ansi
          (loop
            (let ((snap (sd-collect-snapshot backend st)))
              (sd-render-ansi snap :stream stream :clear (not once)))
            (when once (return-from run-status-display (list :ok t :mode :ansi)))
            (sleep interval)))
        ;; Framebuffer or HTTP-only daemon mode
        (when (and use-fb (not fb-info))
          (%generation-error "Unable to detect 32bpp framebuffer at ~A" fb-path))
        (when (and http-only (null http-port))
          (setf http-port 8089))
        (when http-port
          (setf listener (nth-value 0 (ignore-errors (sd-http-open-listener (or http-bind "127.0.0.1") http-port)))))
        (when use-fb
          ;; Hide cursor on tty1 when running directly as VT1 service
          (ignore-errors
            (with-open-file (tty "/dev/tty1" :direction :output :if-exists :overwrite)
              (format tty "~C[?25l~C[2J" (code-char 27) (code-char 27))))
          (multiple-value-setq (bl-dir bl-max) (sd-find-backlight-dir))
          (when bl-dir (sd-set-backlight-pct bl-dir bl-max active-brightness))
          (multiple-value-bind (tdev _tname) (sd-find-touch-device)
            (declare (ignore _tname))
            (when tdev
              (setf touch-fd (ignore-errors
                               (sb-posix:open tdev (logior sb-posix:o-rdonly sb-posix:o-nonblock)))))))
        ;; Notify cl-init readiness if supervised
        (let ((nfd-str (sb-ext:posix-getenv "LILAC_NOTIFY_FD")))
          (when (and nfd-str (plusp (length nfd-str)))
            (let ((nfd (ignore-errors (parse-integer nfd-str))))
              (when (and nfd (>= nfd 0))
                (ignore-errors
                  (let ((msg (sb-ext:string-to-octets (format nil "ready~%") :external-format :ascii)))
                    (sb-sys:with-pinned-objects (msg)
                      (sb-posix:write nfd (sb-sys:vector-sap msg) (length msg)))))))))
        (unwind-protect
             (let ((next-draw 0.0d0))
               (loop
                 (let ((now (monotonic-seconds)))
                   ;; Check touch tap
                   (when (and touch-fd (sd-poll-touch-tap touch-fd))
                     (when (>= (- now last-tap-ts) 0.35d0)
                       (setf last-tap-ts now
                             last-touch now)
                       (if dimmed
                           (progn
                             (setf dimmed nil)
                             (when bl-dir (sd-set-backlight-pct bl-dir bl-max active-brightness)))
                           (progn
                             (setf cur-page (mod (1+ cur-page) 3)
                                   next-draw 0.0d0)))))
                   ;; Idle backlight dim
                   (when (and bl-dir (not dimmed) (>= (- now last-touch) idle-dim-seconds))
                     (setf dimmed t)
                     (sd-set-backlight-pct bl-dir bl-max dim-brightness))
                   ;; Collect snapshot & update caches (+ blit to /dev/fb0 when VT1 active)
                   (when (>= now next-draw)
                     (setf next-draw (+ now interval))
                     (let ((snap (sd-collect-snapshot backend st)))
                       (when listener
                         (setf cached-json (sd-snapshot-to-json snap)
                               cached-html (sd-snapshot-to-html snap)
                               cached-health (sd-snapshot-to-health-json snap)))
                       (when (and use-fb (sd-vt-active-p "tty1"))
                         (sd-render-frame canvas snap cur-page)
                         (setf fb-buf (sd-pack-fb-bytes canvas phys-w phys-h stride eff-rot fb-buf))
                         (ignore-errors (sd-blit-to-fb fb-path fb-buf)))))
                   ;; Serve any pending read-only HTTP requests from cached snapshot
                   (when listener
                     (sd-http-poll-accept listener cached-json cached-html cached-health))
                   (when once
                     (return-from run-status-display (list :ok t :mode (if use-fb :fb :http) :width lw :height lh)))
                   (sleep 0.1))))
          (when touch-fd (ignore-errors (sb-posix:close touch-fd)))
          (when listener (ignore-errors (sb-bsd-sockets:socket-close listener))))))))
