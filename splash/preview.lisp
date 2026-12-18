;;;; Reproducible inspection plates of the actual terminal cells.
(in-package #:lilac-splash)
(defun svg-color (index)
  (format nil "#~6,'0X" (second (aref *ink* index))))

(defun plate (path p width height &optional ascii)
  (let ((s (draw (screen width height (if ascii :16 :rgb) ascii) p)))
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (format out "<svg xmlns='http://www.w3.org/2000/svg' width='~D' height='~D' font-family='DejaVu Sans Mono,monospace' font-size='16'>" (* width 10) (* height 20))
      (loop for kind in '(:bg :fg) do
        (loop for cell across (screen-cells s) for i from 0
              for x = (* 10 (mod i width)) for y = (* 20 (floor i width))
              for ch = (code-char (logand cell #xffff)) do
          (flet ((color (index)
                   (if ascii
                       (aref #("#000000" "#aa0000" "#00aa00" "#aa5500" "#0000aa" "#aa00aa"
                               "#00aaaa" "#aaaaaa" "#555555" "#ff5555" "#55ff55" "#ffff55"
                               "#5555ff" "#ff55ff" "#55ffff" "#ffffff")
                             (fourth (aref *ink* index)))
                       (svg-color index))))
            (cond ((eq kind :bg)
                   (format out "<rect x='~D' y='~D' width='10' height='20' fill='~A'/>"
                           x y (color (ash cell -24))))
                  ((char/= ch #\Space)
                   (format out "<text x='~D' y='~D' fill='~A'>&#~D;</text>"
                           x (+ y 15) (color (ldb (byte 8 16) cell)) (char-code ch)))))))
      (write-string "</svg>" out))))

(let ((p (new-panel :demo)))
  (setf (panel-host p) "lilac-z13" (panel-power p) "BAT 86% +" (panel-wifi p) "Wi-Fi up"
        (panel-hardware p) "X86-64  /  32768 MiB" (panel-clock p) "17:26" (panel-tick p) 48)
  (replay p)
  (update-progress p)
  (incf (panel-tick p) 5)
  (plate "build/boot-splash.svg" p 108 30)
  (set-phase p :login)
  (map nil (lambda (ch) (key-action p ch)) "lilac")
  (key-action p :enter)
  (dotimes (i 6) (key-action p #\x))
  (plate "build/login.svg" p 108 30)
  (plate "build/login-vt.svg" p 80 24 t))
