#!/bin/sh
# Usage: scripts/smoke-generix-worker.sh build/generix-desktop
# The outer worker drives the same spawn/eval transport as a desktop.
set -eu
exec python3 - "${1:-build/generix-desktop}" <<'PY'
import json
import subprocess
import sys
import tempfile
import os


def frame(body):
    return f"{len(body):06X}{body}".encode()


with tempfile.TemporaryDirectory() as home:
    env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home, XDG_CACHE_HOME=home)
    env.pop("WAYLAND_DISPLAY", None)
    env.pop("DISPLAY", None)
    for mode, heap, check in [
        ("generix", 256, """(and generix.worker::*generation-executable*
             (find-package :generix.session)
             (generix.side2:define-side2-hook packaged-test
                 (:on-agent-state-change agent previous) (list agent previous))
             (generix.side2:list-side2-hooks :on-agent-state-change))""".replace("\n", " ")),
        ("bare", 128, "(not (find-package :generix.session))"),
    ]:
        expr = f'(progn (print :noise) (and {check} (= (sb-ext:dynamic-space-size) (* {heap} 1024 1024)) (+ 20 22)))'
        source = f"""
        (let ((w (generix.worker:spawn-worker "smoke" :mode :{mode})))
          (unwind-protect
              (let ((r (generix.worker:worker-eval-sync w {json.dumps(expr)})))
                (and (generix.worker:worker-eval-result-ok-p r)
                     (string= "42" (generix.worker:worker-eval-result-value-str r))))
            (generix.worker:destroy-worker w)))
        """.replace("\n", " ")
        result = subprocess.run([sys.argv[1], "--generix-worker"],
                                input=frame(f"(:EVAL 1 {json.dumps(source)} NIL NIL)"),
                                env=env, stdout=subprocess.PIPE, timeout=30, check=True)
        greeting = frame("(:READY)")
        reply = result.stdout[len(greeting) + 6:].decode()
        if (result.stdout != greeting + frame(reply)
                or not reply.startswith('(:OK 1 "T" ')):
            raise SystemExit(f"{mode} worker failed: {result.stdout!r}")
        print(f"{mode} worker passed ({heap} MiB)")
PY
