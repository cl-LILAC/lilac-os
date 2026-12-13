;;; Default LILAC desktop Generix configuration
;;; Empty :terminal-command enables auto-detection via $TERMINAL (/usr/bin/foot) or $PATH.

(in-package #:generix.session)

(setf (setting-value :terminal-command :by :config) "")
