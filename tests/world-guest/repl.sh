#!/usr/bin/env bash
# Exercise the live compositor's main-thread mailbox on guest loopback only.
set -euo pipefail
grep -qw lilac.world_smoke=1 /proc/cmdline
# A known-good desktop can appear in the ledger before its first frame.
for attempt in {1..120}; do
    if { exec 3<>/dev/tcp/127.0.0.1/4005; } 2>/dev/null; then break; fi
    sleep .1
done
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

expect '(progn
          (defun epoch-app ()
            (when generix.epoch::*epoch-window*
              (generix.windows:native-window-app generix.epoch::*epoch-window*)))
          (defun epoch-node (id)
            (generix.ui:ui-find-node (generix.ui:ui-app-root (epoch-app)) id))
          (defun epoch-click (id)
            (let ((button (epoch-node id)))
              (unless (and button (generix.ui:ui-enabled-p button))
                (error "Missing or disabled ~A, ~A" id (generix.epoch::message (epoch-app))))
              (generix.ui::activate button)))
          :pass)'
epoch_open() {
    expect '(progn (generix.epoch:open-epoch) :pass)'
    await '(when (and (epoch-app) (not (generix.epoch::loading (epoch-app)))
                  (generix.epoch::data (epoch-app) :status)) :pass)' 60
}
epoch_settle() {
    await '(when (and (not generix.world::*pending-job*)
                      (not (generix.epoch::loading (epoch-app)))
                      (not (generix.epoch::pending-local (epoch-app)))) :pass)' 1200
    evaluate '(generix.epoch::message (epoch-app))'
    echo "$reply"
    expect '(when (not (generix.epoch::problem-p (epoch-app))) :pass)'
}
epoch_apply() {
    expect '(progn (assert (generix.epoch::pending-plan (epoch-app))) (epoch-click :apply)
                    (assert generix.world::*pending-job*) :pass)'
}
