(and (equal "0xFFBE" (generix.protocol:format-key-chord 0 #xffbe))
     (not (fboundp 'cl-user::saved-world-probe))
     (not (probe-file (asdf:system-relative-pathname :generix "assets/saved.txt"))))
