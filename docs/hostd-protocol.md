# lilac-hostd Consolidated Host Daemon Protocol (v0)

`lilac-hostd` is an ordinary supervised `lilac-os` daemon running **above** PID 1 (`lilac-init`). Instead of giving PID 1 or unprivileged desktop sessions direct root capabilities for hardware/subsystem plumbing, `lilac-hostd` consolidates privileged host operations behind pluggable domain providers (`linux-network-provider` and `btrfs-snapshot-provider` by default, extensible to audio, Bluetooth, and input without changing the wire transport).

- **Default socket:** `/run/lilac/hostd.sock` (mode `0666` so unprivileged desktop users and `lilac-ctl` can reach the daemon)
- **Readiness:** Writes `ready\n` to `$LILAC_NOTIFY_FD` (`s6`-style via `lilac-spawn --notify-fifo`) after binding `/run/lilac/hostd.sock` and running `provider-start` on registered providers.
- **Safety invariants:**
  - Newline-delimited pure-data s-expressions (`*read-eval*` strictly `NIL`).
  - Both server and client reject reader macros (`#`, `#1=` cyclic/shared data, `#.`, `#S`, `#()`, `'`, `` ` ``, `,`, `;`), package-qualified symbols (`pkg:sym`), nesting deeper than 64, tokens longer than 1024 characters, and trailing data.
  - 64 KiB maximum request line length; 64 maximum concurrent clients; 1 MiB default client response cap.
  - Strict interface name validation (`1..15` ASCII `[A-Za-z0-9._:-]`, no `..`, no `/`, no whitespace, no leading `-`), strict IPv4/IPv6/CIDR/domain validation, and strict OS snapshot ID validation (`1..64` ASCII `[A-Za-z0-9._-]`, not `.`, no `..`, no `/`) before any syscall or subprocess.
  - Zero shell execution (`/bin/sh` is never invoked; `ip`, `dhcpcd`/`dhclient`/`udhcpc`, `mount`/`umount`, and `btrfs` are executed directly with argument vectors).

## Framing & Envelopes

Request (one UTF-8 line terminated by `\n`):

```lisp
(:id 1 :op :net-links :args nil)
```

Success reply:

```lisp
(:id 1 :ok t :result (...))
```

Error reply:

```lisp
(:id 1 :ok nil :error (:type :invalid-args :message "..."))
```

Standard error `:type` keywords: `:invalid-args`, `:provider-not-found`, `:unknown-op`, `:malformed-request`, `:parse-error`, `:line-too-long`, `:too-many-clients`, `:operation-failed`.

## Canonical Domain Shapes

### Host Provider (`os-host-provider-info`)

```lisp
(:name :linux-network
 :domain :network
 :capabilities (:network-links :network-routes :network-dns :network-control :network-dhcp)
 :healthy-p t
 :details (:sys-net-dir "/sys/class/net" :sys-net-present-p t :ip-binary "/usr/bin/ip" ...))
```

### Network Link (`os-network-link`)

```lisp
(:name "eth0"
 :operstate :up
 :mac "52:54:00:12:34:56"
 :mtu 1500
 :ipv4-addresses ("10.0.2.15/24")
 :ipv6-addresses ("fe80::5054:ff:fe12:3456/64")
 :flags (:up :broadcast :running :multicast))
```

### Network Route (`os-network-route`)

```lisp
(:destination "default"
 :gateway "10.0.2.2"
 :device "eth0"
 :protocol "dhcp"
 :metric 100
 :scope nil)
```

### DNS Configuration (`os-dns-config`)

```lisp
(:nameservers ("1.1.1.1" "8.8.8.8")
 :search-domains ("lilac.lan")
 :source "/etc/resolv.conf")
```

### DHCP Result

```lisp
(:interface "eth0"
 :ok t
 :client "dhcpcd"
 :ipv4-addresses ("10.0.2.15/24")
 :nameservers ("10.0.2.3"))
```

### OS Snapshot (`os-snapshot`)

```lisp
(:id "os-002"
 :subvol "@snapshots/os-002"
 :status :trial
 :active-p t
 :known-good-p nil
 :trial-p t
 :unhealthy-p nil
 :pinned-p nil
 :description "Kernel upgrade candidate"
 :created-at 3985000000
 :metadata (:source-subvol "@root"
            :restore-subvol "@restore-points/os-002"
            :restore-id "6CFDFD363AA94777B53BCD0AB72DA730"))
```

`status` is `:trial`, `:unhealthy`, `:known-good`, or `:available` (in that order of precedence) and must agree with the boolean flags.

### OS Rollback Result

```lisp
(:slot :os
 :from "os-002"
 :to "os-001"
 :rolled-back t)
```

## Wire Operations

| Op | Args | Result |
| :--- | :--- | :--- |
| `:ping` | `nil` | `(:pong t :protocol-version 0 :pid N :uptime-seconds S :providers (:linux-network ...))` |
| `:list-providers` | `nil` | List of host provider plists with live health status. |
| `:net-links` | `nil` | List of network link plists sorted by interface name. |
| `:net-routes` | `nil` | List of network route plists from the kernel routing table. |
| `:net-dns` | `nil` | Active DNS configuration plist. |
| `:net-up` | `(:name "eth0")` | Updated network link plist after bringing interface up. |
| `:net-down` | `(:name "eth0")` | Updated network link plist after bringing interface down. |
| `:net-dhcp` | `(:name "eth0")` | DHCP result plist after bringing link up and acquiring a lease. |
| `:net-set-dns` | `(:nameservers ("1.1.1.1") :search-domains ("lan"))` | Updated DNS configuration plist after atomic `resolv.conf` replacement. |
| `:net-status` | `nil` | Combined snapshot `(:links (...) :routes (...) :dns (...))`. |
| `:os-list` | `nil` | List of `os-snapshot` plists sorted by creation time and ID. |
| `:os-create` | `(:id "os-002" :description "..." :source-subvol nil :pinned nil)` | Read-only `@restore-points/<id>` and writable boot clone `@snapshots/<id>`. Returns the `os-snapshot` plist. |
| `:os-delete` | `(:id "os-002")` | `(:deleted t :id "os-002")` after deleting subvolume & descriptor (refuses active, known-good, trial, pinned, or `@root`). |
| `:os-activate` | `(:id "os-002" :trial t :max-trial-boots 2)` | Updated `os-snapshot` plist after staging next-boot activation in `state.sexp`. |
| `:os-confirm` | `nil` | Updated `os-snapshot` plist after promoting the active OS snapshot to `:known-good`. |
| `:os-rollback` | `(:id nil)` | `(:slot :os :from "..." :to "..." :rolled-back t)` staging rollback to known-good (or explicit `:id`). |
| `:os-prune` | `(:keep 5)` | List of deleted snapshot ID strings (always keeps active, known-good, trial, pinned, `@root`, plus newest `keep` remaining). |
| `:shutdown` | `nil` | `(:accepted t :action :shutdown)` |

## CLI Usage

```sh
lilac-hostd --serve [--socket /run/lilac/hostd.sock] [--no-auto-dhcp] [--resolv-conf /etc/resolv.conf] [--network-config /etc/lilac/network.sexp] [--os-generations-dir /var/lib/lilac/os-generations]
lilac-hostd --power-input [--socket /run/lilac/hostd.sock]
lilac-hostd --ctl /run/lilac/hostd.sock ping
lilac-hostd --ctl /run/lilac/hostd.sock links
lilac-hostd --ctl /run/lilac/hostd.sock snapshots
lilac-hostd --ctl /run/lilac/hostd.sock '(:op :net-up :args (:name "eth0"))'
lilac-hostd --ctl /run/lilac/hostd.sock '(:op :os-create :args (:id "os-002" :description "Pre-upgrade"))'
```

## Save World

Desktop users in `seat` or `wheel` can manage their own worlds. Hostd obtains the UID, GID and PID from `SO_PEERCRED`. It rejects a client-supplied `:uid` or `:root`. The administrative `:gen-install` operation still requires root or the configured authorization ticket. It installs into a system slot. Personal installs can only target the caller’s desktop.

| Op | Args | Result |
| --- | --- | --- |
| `:world-status` | `nil` | Ledger fields plus `:running`, `:ready-p`, `:ids`, `:user-ids`, `:work-root`, `:user-generation-dir`, `:generations-root` and the running `:os-snapshot` and `:os-restore-id` when known. |
| `:world-fork` | `(:id "gen-001")` | `:path` to a writable clone, its parent `:digest`, `:storage` and `:resumed-p`. Repeating the call preserves edits. |
| `:world-freeze` | `(:id "gen-001")` | A frozen `:path`, `:digest`, `:storage` and a unique `:token` for releasing it. |
| `:world-thaw` | `(:id "gen-001" :token "...")` | `(:id "gen-001" :released t)`. Release the frozen copy on either success or failure. |
| `:world-install` | `(:id "gen-002" :bundle-path "/absolute/path.tar.zst" :proof (...))` | Staged generation with verified provenance. The current selection stays unchanged. |
| `:world-trial` | `(:id "gen-002")` | Updated status. The selected desktop starts on the next login. |
| `:world-ready` | `(:id "gen-002" :session-id "sess-2")` | `:ready-p t` and `:grace-seconds`. Only the running trial compositor may send this. |
| `:world-confirm` | `nil` | Updated status after immediate promotion of the caller’s ready trial. |
| `:world-rollback` | `nil` or `(:id "gen-001")` | Updated status. Defaults to the known-good during a trial or the previous known-good after promotion. Applies on the next login. |
| `:world-discard` | `(:id "gen-001" :confirm t)` | `:discarded t` and the recovery `:path`. Hostd renames the workspace and keeps its contents. |

### Files and ownership

The default system slot is `/var/lib/lilac/generations/desktop`. Each generation contains its own `generation.sexp`. The system ledger is the sibling `state.sexp`. Personal selections and sealed generations live under `desktop/~users/<uid>/`, which PID 1 skips when scanning system generations. Hostd grants that UID read and traverse access through a POSIX ACL. The editable clone is `/var/lib/lilac/worlds/<uid>/<base>`. The user owns this clone, while hostd retains control over its parent directory. Desktop rollback leaves the OS boot selection and `@home` alone.

Each Btrfs generation is a read-only subvolume. A fork from a legacy plain directory copies the source into a new subvolume and preserves the original. A freeze takes an independent snapshot before compilation. On an ordinary filesystem, hostd copies the files and compares inode, size and nanosecond change stamps against a second inventory. A concurrent change aborts the save. The builder always runs as the requesting user.

Hostd verifies the exact bytes in a private staging directory. A local proof binds the child ID and SHA-256 digest to the installed parent ID and digest. A registry proof uses the accompanying `.index.sexp` and `.index.sexp.sig` files. The archive must have a single matching top-level ID and a `bundle-manifest.sexp`. Hostd accepts regular files, directories and the two relative `bin/side2` and `bin/side2ctl` links to `side2d`. It rejects hard links, devices, duplicate entries and path traversal. Hostd publishes the complete tree with a read-only snapshot at the final name on Btrfs or a same-filesystem rename on other filesystems.

The [Save World guide](save-world.md) describes origin labels, retained archives and how the client matches a desktop epoch to a local OS restore point.

### Trial lifecycle

Hostd supplies `LILAC_GENERATION_DIR`, `LILAC_DESKTOP_GENERATION` and `XDG_SESSION_ID` to the managed desktop, adding `LILAC_WORLD_TRIAL=1` during probation. The compositor sends `:world-ready` after the first frame. The ledger’s `:grace-seconds` bounds startup and starts a fresh stability interval at readiness. Surviving that interval promotes the generation automatically. The owner can also confirm a personal trial as soon as it is ready.

A failed launch, readiness timeout or unexpected death during probation charges the matching trial. A normal exit after readiness, explicit logout and hostd shutdown leave the failure count alone. The default limit is two failures. At the limit hostd marks the child unhealthy and selects the previous known-good. Greeter users log in again. Autologin retries only while failures advance this trial’s budget, then attempts the recovered generation once. The host ABI is checked at selection and again at login to catch an intervening OS change.

## Epoch inventory and single-use approval

The desktop uses the ordinary hostd socket. The reader sends
`:epoch-inventory` with no arguments. Its payload contains `:status`,
`:forks`, `:snapshots`, `:os-state`, `:volumes`, `:approval` and `:replication`.
The client adds its own session and checkout details. Inventory is a point
in time. Preserve the entire `:os-state` value for the next review. An absent
or unreadable source is never evidence that a pair is safe to remove.

For a machine action the managed compositor sends `:epoch-request` with
exactly `:session` (the login session ID), `:operation`, `:parameters` and
`:expected` (the reviewed `:os-state`). Each row lists all required
parameter keys. Unknown or repeated keys are errors.

| Operation | Parameters | Effect |
| --- | --- | --- |
| `:os-create` | `:id :from :identity` | Capture `:running` or clone a named restore point. |
| `:os-activate` | `:id :identity` | Schedule a one-attempt boot trial. |
| `:os-confirm` | `:id` | Keep the booted trial. |
| `:os-rollback` | `:id` | Select the known-good fallback. |
| `:os-delete` | `:id :identity` | Remove an unprotected pair after a second check under the generation lock. |
| `:slot-activate`, `:slot-confirm`, `:slot-rollback` | `:slot :id :active :known-good :trial` | Change one non-desktop supervisor slot after verifying its selections. |
| `:replica-export` | `:desktop :digest :peer :from :home :identity` | Encrypt the retained archive and selected volumes for a pinned peer. `:from :current` takes a new root capture with `:identity nil`. |
| `:replica-import` | `:file :peer` | Authenticate and receive an inbox file into the sealed store. |
| `:replica-prepare` | `:replica :peer :id :desktop :digest` | Derive a local boot clone and verify or install the inactive desktop. |

The reply contains `:request`, an eight-character display `:code`, `:state`
and `:message`. Only the same peer UID and PID may send `:epoch-result`
or `:epoch-cancel` with `(:request "<full-id>")`. The display code is for
comparison on the OS console. It does not authorize an action. Hostd
allows one pending approval or running operation at a time. It checks
the active session, process, account, group policy, target and reviewed
state before opening the console and again before executing.

`:pending` expires after 90 seconds and may be cancelled. Approval is
consumed before provider dispatch. `:running` cannot be cancelled by a
client. Terminal states are `:done`, `:cancelled`, `:expired`, `:denied`
and `:failed`. Results are kept in memory for up to ten minutes and
bounded to the 64 most recent requests. Reconnect and poll the same ID
if possible. If the ID or outcome is unavailable, refresh inventory and
verify the result before starting a new review. Never resend a mutation
automatically. This path never creates a UID-wide ticket or accepts a
password on the wire.

See the [operator guide](epoch.md) for policy, console and pairing setup.

## Sleep and resume

Use `lilac-ctl power status` first. Add `--sexp` to any power command for
the wire data. The default policy lets everyone inspect status, policy and
inhibitors or watch events. Root may request sleep. Wheel members need a
current `lilac-ctl auth login` ticket. Deploy the updated policy, hostd,
desktop core and bridge together. Upgrade existing users' copies of the
bridge as well as the skeleton.

| Command after `lilac-ctl power` | Effect |
| --- | --- |
| `suspend` | Write `mem` with the current kernel choice |
| `suspend --state s2idle` or `suspend --state deep` | Select the requested `mem_sleep` mode for this transition |
| `freeze` | Write `freeze` directly |
| `hibernate` | Write `disk` using platform or shutdown |
| `hybrid-sleep` | Select suspend in `disk`, then write `disk` to `state` |
| `inhibit "local build" --seconds 900` | Print a temporary inhibitor ID |
| `inhibitors` or `release ID` | Inspect active inhibitors or release one |
| `policy` | Show lid, button and idle settings |

`:power-status` retains `:sleep-states` and `:sleep-mode`. Use
`:sleep-capabilities` for the backend, kernel states, memory and disk
choices, current selections, resume device and usable `:targets`. See
[Linux system sleep states](https://docs.kernel.org/admin-guide/pm/sleep-states.html)
for the selector semantics. Disk operations require a configured resume
device and [verified persistent swap](#persistent-resume-storage).
The stock installer leaves this disabled.

Send `:power-suspend` with `(:state :mem)` or another advertised target.
The Linux provider uses sysfs directly under lilac-init. It never calls
loginctl or retries through PID 1. Hostd checks inhibitors, re-probes the
kernel, requests screen locks, calls sync and performs the blocking write.
It restores any temporary selector even on a failed state write, clears the
power cache and sends a terminal event. A successful reply includes
`:accepted t`, `:state` and `:wake-time`. Both that time and the latest
`:last-wake` in status use Common Lisp universal time. Check status after a
transport timeout before issuing another request.

### Inhibitors and event policy

Seat and wheel clients can use `:power-inhibit` with
`(:reason "media playback" :seconds 300)`. Use a public reason of 1–160
printable characters. The default lifetime is 300 monotonic seconds,
with a range of 1–86400. Hostd keeps at most 16 per UID and 128 total in
memory. Use `:power-release` with `(:id "…")` from the owner UID or root.
Clients should release in cleanup and acquire a replacement before expiry
for longer operations. Restarting hostd clears these inhibitors.

`:power-inhibitors` also shows hard blockers. Hostd serializes synchronous
Btrfs mutations with sleep. Pending Epoch approval and running operations,
including replica workers, block sleep even with `--force`. That flag uses
the separate `:power-suspend-force` operation, root-only by default. It
overrides application inhibitors only. Other programs writing outside
hostd need to acquire their own inhibitors.

Wheel with a ticket or root can apply partial changes via
`:power-set-policy`. The daemon saves the validated plist atomically in
`/etc/lilac/power.sexp`. Missing or malformed configuration disables
automatic sleep. Read the full policy with `:power-policy`.

```sh
lilac-ctl power policy set lid-battery mem lid-ac ignore button-battery freeze
lilac-ctl power policy set idle-battery 600 idle-action-battery s2idle idle-ac 0
```

Each of `lid`, `button` and `idle-action` takes a suffix of `-ac` or
`-battery` and a target or `ignore`. Idle thresholds are in seconds
(0 disables, maximum 86400). A trusted input service must report edges to
`:power-event` with `(:event :lid-close)`, `(:event :power-button)` or
`(:event :idle :idle-seconds 600)`. The CLI equivalent is
`power event lid-close`, `power event power-button` or `power event idle 600`.
**These commands can put the host to sleep.** They use the same default
permissions as sleep. Hostd samples AC itself, ignores unknown power
sources and applies the normal inhibitor and lock checks. The event source
owns input monitoring, debouncing and resetting idle time on resume.
The hostd server does not open input devices. See the
[lid and button service](#lid-and-button-service).

PID 1 rejects suspend and hibernate with `:invalid-power-action`.
Both Settings and Service Manager on LILAC need the session bridge.
Older supervisors could power off when sent a suspend request.
Upgrade the supervisor separately and keep direct sleep controls
disabled until the corrected clients and bridge are installed.

### Session and service notifications

`watch-os-power` uses a dedicated connection. Send `:power-watch` with
no arguments for passive events. After the `(:watching t)` result, each
event is a success envelope with ID 0 and a result containing `:event`
(`:prepare-sleep`, `:resume` or `:sleep-failed`), `:state` and `:time`.
Reconnect after a disconnect. The stream has no replay.

A managed compositor supplies `(:session "sess-1")` using its
`XDG_SESSION_ID`. Hostd checks both UID and PID against the session. On
prepare, only this connection receives the additional `:lock-token`.
Reply on the same connection with a single line `(:locked "TOKEN")` after
locking, or `(:locked nil)` to veto. Hostd waits up to three seconds total.
Every managed compositor must acknowledge, including when the session
record already says locked. A missing bridge or failed lock aborts sleep.
Avoid any synchronous hostd calls from the callback.

The LILAC bridge routes Settings sleep actions through a worker, engages
the Generix lock on the desktop thread, checks the lock texture and requests
a redraw on resume. It leaves unlocking to the user. **Configure a Generix
lock passphrase** if authentication is required. The stock empty passphrase
allows Return to unlock. The compositor lock is independent of hostd's PAM
session state.

### Lid and button service

Graphical manifests run `:lilac-power-input` as a separate supervised
process using `lilac-hostd --power-input [--socket PATH]`. It rescans
evdev capabilities every five seconds on x86-64 and ARM64. It applies
per-descriptor filters without grabbing keyboards. A new SW_LID closure
reports `:lid-close`. Both KEY_POWER and KEY_SLEEP presses report
`:power-button`. Releases, repeats, opens and incomplete event batches
cannot request sleep. It drops old descriptors and suppresses edges for
two seconds after a request or detected wake. A rejected or timed-out
request is never replayed. This service does not track user inactivity.

The hostd server alone chooses the target. It skips lid sleep with an
enabled external DRM connector, even on battery. The button policy still
applies. Stock lid and button actions are `ignore`. To opt in on battery,
first check `power status`, `power policy` and `power inhibitors`. Record
the current values, then set `lid-battery mem` or `button-battery mem`
using `lilac-ctl power policy set`. Set the same keys back to `ignore`
to disable them. Save work before testing and check the wake method.
The Z13 ACPI lid reports SW_LID and its kernel offers s2idle. On a
Classic Reform 2 with only keyboard and trackball inputs there is no
lid edge. An input device or firmware exposing SW_LID is required.
A declared key capability does not prove that a physical key emits it.

### Battery telemetry and the Reform image

Hostd ignores absent and device-scoped supplies. It accepts a reported
percentage in 0–100, including zero. Otherwise it tries matching energy,
then charge counters, subtracting the advertised empty point. Pack voltage
alone cannot establish charge. Explicit online readings win. Without one,
unanimous Charging or Discharging identifies the source. Full and Not
charging alone leave the source unknown, disabling automatic actions.

On the Classic Reform 2, inspect the SPI modalias `spi:lpc11u24` and
its driver symlink. An empty power-supply class with no bound driver
cannot yield a battery reading. The
[Debian Reform driver](https://packages.debian.org/sid/reform2-lpc-dkms)
provides BAT0. Its gauge can have a low-end floor. Do not use the
displayed percentage to calibrate a critical cut-off. The captured fixture
contains no battery attributes. Tests of bound-driver readings use models.

`scripts/build-reform2-image.sh` stages `reform2_lpc` after restoring the
base cache, using `scripts/stage-reform-lpc`. The compiler and DKMS stay
in a temporary ARM64 build root. If the configured archive has rolled
past the pinned headers, supply a trusted matching module through
`REFORM_LPC_MODULE` inside the builder or explicitly pin `KVER` to an
available kernel with matching headers and rebuild the image. Verify
the kernel release and SPI alias before coldplug. The helper checks
both without inserting a module. Existing installations require a
separate board-support update with the same checks. A v1 host bundle
cannot add kernel modules.

### Persistent resume storage

This implementation supports a dedicated Linux swap partition on the
same fixed GPT disk as the root partition. It never partitions, formats
or resizes a disk. Keep a trusted boot chain and physical storage. Swap
can expose the entire running session. Anyone able to replace a resume
image could compromise the restored kernel. Do not start a different
system or mount the filesystems of a hibernated session.

1. Use an existing, trusted partition initialized as Linux swap with a
   unique GPT partition GUID and enough space for RAM plus swap in use.
   Check the **PARTUUID**, partition type and root disk with `lsblk`.
   Keep a recovery boot entry. Update cl-init and rebuild its initrd
   separately from the v1 host release.
2. Add only `lilac.resume=PARTUUID=<GUID>` to the intended boot entry.
   Do not combine with `resume`, `resume_offset`, `noresume`,
   `nohibernate` or `hibernate` options. Boot that entry normally.
   Before the first filesystem mount the initrd checks for a zero
   page offset and a swap or hibernation signature. A returning image
   restore or an ambiguous device enters recovery. Only clean swap is
   activated. The initrd records its path and device number in
   `/run/lilac-resume`.
3. Read `lilac-ctl power status --sexp`. Check `:resume-offset 0`,
   `:resume-storage :ready` and the actual `:targets`. Hostd verifies
   the handoff against the kernel, block device, active partition in
   `/proc/swaps` and at least MemTotal KiB of free space in that partition.
   It checks again after lock and sync. Zram and swap files cannot
   qualify. Unconfigured, unverified, inactive, insufficient-space or
   invalid-offset states disable disk and hybrid sleep.
4. To disable the feature after a successful resume, remove the argument
   and reboot normally. If abandoning a failed restore, invalidate the
   saved image offline before a clean boot. Never retry a stale image
   after mounting its filesystems.

To exercise early boot offline, run `make smoke-qemu-resume` with
`LILAC_INIT` pointing at the matching checkout. Set `RESUME_MODULES`
to an x86-64 kernel directory containing vmlinuz, modules.dep and the
matching virtio and Btrfs modules. The test requires QEMU, a static C
toolchain, util-linux and btrfs-progs with `mkfs.btrfs --subvol`.
It creates a disposable GPT disk, verifies the cold handoff after
switch-root, and checks that conflicting options and a damaged swap
header enter recovery. It never requests sleep or restores a real image.

For future swap-file support, a Btrfs swap file must be preallocated,
uncompressed, NOCOW, on one device with a single data profile and outside
snapshotted subvolumes. Its physical **page** offset must be revalidated
with `btrfs inspect-internal map-swapfile -r` after changes. A logical
`filefrag` offset is unsafe. See [Btrfs swap files](https://btrfs.readthedocs.io/en/latest/Swapfile.html)
and [Linux software suspend](https://docs.kernel.org/power/swsusp.html).
