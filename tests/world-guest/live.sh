#!/usr/bin/env bash
# Exercise the live compositor's main-thread mailbox on guest loopback only.
set -euo pipefail
grep -qw lilac.world_smoke=1 /proc/cmdline
exec 3<>/dev/tcp/127.0.0.1/4005
read -rt 10 -u 3 greeting
[[ $greeting == *'generix live SBCL REPL'* ]]
evaluate() {
    printf '%s\n' "$1" >&3
    IFS= read -rt 20 -u 3 reply
    if [[ $reply != 'GENERIX> '* || $reply == *'ERROR:'* ]]; then
        echo "REPL error in ${1:0:60}: $reply" >&2
        exit 1
    fi
}
expect() {
    evaluate "$1"
    [[ $reply == 'GENERIX> :PASS' ]] || { echo "Unexpected REPL response: $reply"; exit 1; }
}
await() {
    for attempt in $(seq 1 "$2"); do
        evaluate "$1"
        if [[ $reply == 'GENERIX> :PASS' ]]; then return 0; fi
        sleep .25
    done
    evaluate 'generix.world::*world-message*'
    echo "Timed out in the live desktop: $reply"
    exit 1
}
expect '(let* ((path (sb-introspect:definition-source-pathname
                        (first (sb-introspect:find-definition-sources-by-name
                                (quote generix.session::reload-generix) :function))))
               (mapped (generix.world:resolve-source path))
               (backend (generix.session:session-backend generix.session:*active-session*)))
          (assert (uiop:subpathp mapped (generix.world:working-root)))
          (assert (equal "0xFFBE" (generix.protocol:format-key-chord 0 #xffbe)))
          (generix.hal:hal-inject-key backend 0 #x72 #x41 1)
          (generix.hal:hal-inject-key backend 0 #x72 #x41 0)
          :pass)'
await '(when (and (not generix.world::*pending-job*)
                  (equal "F1" (generix.protocol:format-key-chord 0 #xffbe))) :pass)' 60
echo "PASS live source mapping and Super+Shift+R in the compositor"
expect '(let ((backend (generix.session:session-backend generix.session:*active-session*)))
          (generix.hal:hal-inject-key backend 0 #x65 #x40 1)
          (generix.hal:hal-inject-key backend 0 #x65 #x40 0)
          :pass)'
await '(when (generix.session:session-workbench-win generix.session:*active-session*) :pass)' 40
expect '(let ((app (generix.windows:native-window-app
                     (generix.session:session-workbench-win generix.session:*active-session*))))
          (generix.workbench:open-workbench-shell app)
          :pass)'
expect '(let ((app (generix.windows:native-window-app
                     (generix.session:session-workbench-win generix.session:*active-session*))))
          (setf (generix.ui:ui-value
                 (generix.shell::shell-field (generix.workbench::shell-model app)))
                "(defun cl-user::saved-world-probe () :from-live)")
          (generix.workbench::submit-shell app)
          :pass)'
await '(when (and generix.world::*latest-definition*
                  (eq :from-live (cl-user::saved-world-probe))) :pass)' 40
expect '(progn
          (generix.world:review-world-definition nil)
          (assert generix.world::*pending-review*)
          (generix.world:record-world-definition nil)
          (assert (not generix.world::*pending-review*))
          :pass)'
echo "PASS live Workbench REPL, review and Record"
expect '(progn
          (generix.world:save-world nil)
          (assert generix.world::*pending-job*)
          :pass)'
await '(when (and (not generix.world::*pending-job*)
                  (equal "gen-011" generix.world::*saved-id*)) :pass)' 640
echo "PASS Save World from the running Workbench"
