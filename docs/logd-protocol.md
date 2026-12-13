# lilac-logd Structured Logging Protocol (v0)

`lilac-logd` is an ordinary supervised `lilac-os` daemon running **above** PID 1 (`lilac-init`). Keeping persistence, rotation, `/dev/kmsg` parsing, and rich queries out of PID 1 keeps `lilac-init` minimal and unkillable while giving the rest of LILAC a holistic, queryable structured log plane.

- **Default socket:** `/run/lilac/logd.sock`
- **Default persistent store:** `/var/log/lilac/seg-NNNNNN.sexp` (bounded rotating newline-delimited pure-data s-expression segments, `*read-eval*` strictly `NIL`)
- **Readiness:** Writes `ready\n` to `$LILAC_NOTIFY_FD` (`s6`-style via `lilac-spawn --notify-fifo`) as soon as `/run/lilac/logd.sock` is bound.

## Canonical Log Record Shape

```lisp
(:seq 42
 :timestamp 4006125868
 :source :cl-init       ; :cl-init | :kernel | :app | :service-event | :uevent | :generation
 :level :info           ; :debug | :info | :warn | :error
 :subsystem :heartbeat
 :message "lilac-heartbeat tick=1"
 :data (:pid 205 :stream :stdout))
```

## Wire Operations

Newline-delimited s-expression envelopes (`*read-eval*` strictly `NIL`, 64 KiB request limit):

| Op | Args | Result |
| :--- | :--- | :--- |
| `:ping` | `nil` | `(:pong t :protocol-version 0 :pid N :kmsg-p bool :init-connected-p bool :total-entries N :segments K :disk-bytes B ...)` |
| `:stats` | `nil` | `(:store-dir "..." :total-entries N :in-memory M :next-seq S :segments K :disk-bytes B)` |
| `:append` | `(:source <kw> :level <kw> :subsystem <kw> :message <str> :data <plist>)` | Stored canonical log record plist (with assigned `:seq`). |
| `:query` | `(:limit N :source <kw> :min-level <kw> :subsystem <kw> :since <int> :until <int> :contains <str> :data-key <kw> :data-value <val> :after-seq <int>)` | List of matching canonical log record plists in chronological order. |
| `:shutdown` | `nil` | `(:accepted t :action :shutdown)` |
