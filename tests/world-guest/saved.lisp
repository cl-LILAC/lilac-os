(and (equal "F1" (generix.protocol:format-key-chord 0 #xffbe))
     (eq :from-live (cl-user::saved-world-probe))
     (equal "lilac-save-asset"
            (uiop:read-file-line (asdf:system-relative-pathname :generix "assets/saved.txt"))))
