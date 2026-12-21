# LILAC Userspace Design Log & Architectural Decisions

Living design document for `lilac-os` (`cl-lblm`) and its boundaries with `lilac-init` and `generix`.
Records settled decisions, active proposals with explicit trade-offs, known traps to avoid, and deferred topics.

---

## Core Collaboration Rule (Pinned)

**Pursue excellence, not agreement.** All contributors (human and AI) are expected to push back directly on weak designs, premature abstractions, hidden complexity, or better alternatives. Explain *why* a design will hurt later, propose concrete alternatives, and never validate an idea just to be agreeable.

---

## Settled Decisions

### ADR-001: Ruthlessly Minimal PID 1 (`lilac-init`) + Folded Zero-Systemd Initrd
- **Status:** Implemented & verified (`lilac-init` `4f9fc43`, `lilac-os` `fbb2942`).
- **Decision:** Keep PID 1 single-threaded, zero-UI, zero-D-Bus, and free of disk logging or high-level policy. Fold early-boot initrd directly into `lilac-init` (`lisp/initrd.lisp` + C11 `lilac-switch-root`), replacing `mkosi`'s systemd `default-initrd`.
- **Rationale:** Cuts base initrd from 60.8 MiB (189 MiB unpacked) to 13.0 MiB (15.9 MiB unpacked), cuts cold UEFI → PID 1 boot time from ~5.8s to ~2.0s, boots cleanly in 384 MB RAM, and keeps `ttyS1` recovery available even on root-mount failure.

### ADR-002: Holistic Logging Lives Above PID 1 (`lilac-logd`)
- **Status:** Implemented & verified (`lilac-os` `4dbc410`).
- **Decision:** Structured persistent logging (ingesting PID 1 streams, `/dev/kmsg`, and app logs with bounded rotation and composable queries) runs as a supervised `lilac-os` daemon (`lilac-logd`), never inside PID 1.

### ADR-003: Composite `lilac-system-backend`, `lilac-ctl`, and Decoupled Generix Bridge
- **Status:** Implemented & verified (2026-12-13).
- **Decision:**
  1. Compose `cl-init`, `lilac-logd`, `linux-host`, and future userspace providers behind a single CLOS `os-protocol` (`lilac-system-backend`).
  2. Build `lilac-ctl` in `lilac-os` on top of the exact same `os-protocol` so CLI, serial, SSH, and desktop share one contract.
  3. Integrate `lilac-os` into `generix` strictly via an optional external Generix plugin (`plugins/lilac-os-bridge/plugin.lisp`) — `generix` remains 100% standalone on standard Linux distros with zero hard dependency on `lilac-init` or `lilac-os`, while LILAC desktop ships a pre-dumped compressed `generix-desktop` core (<1s start/rollback) loading the bridge automatically.
- **Guardrail (Future-Kernel Abstraction Trap):** Design `os-protocol` around crisp domain semantics and capability discovery (`backend-capabilities`) rather than leaking Linux paths as mandatory slots — *and* avoid speculative lowest-common-denominator abstractions for a hypothetical custom Lisp kernel until a second concrete backend exists (Rule of Two). Linux-specific details (PIDs, cgroup2 paths) belong in optional metadata/mixins.

### ADR-004: Pluggable Subsystem Providers (Networking, Audio, Power, Snapshots)
- **Status:** Implemented & verified (2026-12-13) — `linux-network-provider`, `btrfs-snapshot-provider`, `linux-power-provider`, and `linux-audio-provider` (`wpctl` PipeWire + ALSA fallback) all active in `lilac-hostd`.
- **Decision:** Every core userspace subsystem exposes a narrow CLOS domain protocol backed by pluggable providers. Ship pragmatic Linux-backed providers first (`iwd`/`dhcpcd`, PipeWire/WirePlumber, sysfs/evdev power, `btrfs` snapshots) so the OS is daily-drivable early, allowing surgical pure-Lisp rewrites or backend swaps later without breaking callers.

**Sleep and resume, 2026-12-18.** Hostd coordinates inhibitors and compositor
lock acknowledgements before a blocking sysfs transition. This preserves
PID 1's service tree and works without logind. Sleep shares the dispatch
loop with snapshot mutations, so clients should use a worker and avoid
reentrant calls during preparation. Input services supply lid, button and
idle events. See the [power protocol](hostd-protocol.md#sleep-and-resume)
for defaults, deployment requirements and companion changes.

### ADR-005: Two-Gear Rollback & Bounded Generation History (Pillar 2)
- **Status:** Gear 1 & Gear 2 (`btrfs` snapshots + initrd autonomous trial-boot rollback) implemented & live-verified in QEMU (2026-12-13).
- **Decision:**
  - **Gear 1 (in-place, <1s, no reboot):** Service/compositor core generations (`save-lisp-and-die` + `state.sexp` grace-window promotion & autonomous rollback via `cl-init`).
  - **Gear 2 (OS-level, reboot)** selects a Btrfs root via the `lilac-init` initrd. The boot loader has already loaded the kernel from the separate EFI system partition. After a kernel update, [check that the selected root contains matching modules](z13-wifi.md).
  - **Bounded retention:** Tunable retention policy (`keep-last N`, always preserving active, known-good, and explicitly user-pinned generations/snapshots).
  - **Mandatory subvolume split (prevents rollback data loss):**
    - `@root` — snapshotted & rolled back with OS generations (`/usr`, `/etc`, system state)
    - `@home` — user data; snapshotted on its own cadence, **never** silently reverted on OS rollback
    - `@var-log` — preserves crash logs across rollbacks
    - `@lilac-generations` — holds `state.sexp`, descriptors, and core images so the rollback ledger itself survives rollback

### ADR-006: Per-User Session Supervision
- **Status:** Implemented & verified (2026-12-13) — `cl-init --serve` hardened with `LILAC_NOTIFY_FD` readiness, graceful missing-manifest/drop-in isolation, and `stop-all-services` teardown; runs as `:user-session` (`lilac:seat` on `/run/user/1000/cl-init.sock`) alongside `lilac-ctl --user` and the Generix bridge scope toggle.
- **Decision:** Separate system-level services from per-user session services (`generix`, PipeWire/WirePlumber, portals, user daemons) by spawning an unprivileged per-user `cl-init --serve` instance per seat/login rather than putting every user daemon into PID 1's root manifest.

### ADR-007: Consolidated `lilac-hostd` With Pluggable In-Process Providers
- **Status:** Implemented & verified (2026-12-13) — hosting `:network`, `:snapshot`, `:power`, and `:audio` providers on `/run/lilac/hostd.sock`.
- **Problem:** Each standalone SBCL executable costs ~11 MiB disk and ~30–50 MiB resident RAM idle. Spawning 6–7 separate SBCL daemons (`netd`, `powerd`, `snapd`, `audiod`, `guestd`, ...) would burn 250–350 MiB idle RAM and break our low-RAM (384–512 MiB) budget.
- **Decision:** Separate **process isolation boundaries** from **code/module boundaries**:
  - `cl-init` (PID 1 — root, unkillable)
  - `lilac-logd` (root — survives crashes of everything else to preserve logs)
  - **`lilac-hostd`** — ONE privileged Lisp host daemon hosting pluggable CLOS providers (`network`, `power`, `snapshot`, ...) in-process behind clean domain protocols on `/run/lilac/hostd.sock`. Any provider that later proves it needs hard process isolation can move out behind its own socket with zero API changes to `os-protocol` callers.
  - Per-user `cl-init --serve` + `generix` + user audio/guests (unprivileged seat user).

### ADR-008: Tiered Foreign-Guest Containment (Games & DAWs vs. Sandboxed Apps)
- **Status:** Implemented & verified (2026-12-13) — `lisp/guests.lisp` pure planner (`:strict` / `:workspace` / `:passthrough`), `*read-eval* nil` `guests.d/` loader, orthogonal cgroup2 + `lilac-logd` tracking, `lilac-ctl guest <list|plan|run|tiers>`, and `bubblewrap` in desktop image.
- **Problem:** Strict `bwrap` sandboxing is great for browsers/untrusted apps, but breaks or fights games (Steam/Proton's `pressure-vessel` uses `bwrap`, needs XWayland, `/dev/input`/`hidraw`, Vulkan + 32-bit `lib32`) and DAWs (need `RLIMIT_RTPRIO`/`RLIMIT_MEMLOCK`, raw USB MIDI/ALSA, PipeWire/JACK graph routing, VST3/CLAP/LV2 paths).
- **Decision:** Keep **cgroup2 resource/lifecycle tracking** orthogonal to **`bwrap` namespace sandboxing** via explicit trust tiers on `foreign-guest-app`:
  - `:strict` — default `bwrap` sandbox (browsers, chat, untrusted GUI apps)
  - `:workspace` — `bwrap` with explicit project/media/GPU/audio grants
  - `:passthrough` — **no `bwrap` namespace cage**; runs directly with cgroup2 tracking, structured log capture, and optional RT scheduling grants (`:rt-audio t`) for Steam/Proton, DAWs, and trusted heavy native tools.

### ADR-009: Pure-Data `install-spec.sexp` & Deterministic Two-Phase Installer (`lilac-install`)
- **Status:** Implemented & live-verified in 4-phase two-disk QEMU smoke (2026-12-13).
- **Decision:**
  - Installation is driven by a **strictly pure-data** `install-spec.sexp` (`:version 1`, parsed with `*read-eval* nil`, never `eval`'d as root before disk ops) covering `:target`, `:storage` (`btrfs` + 4-way subvolume split `@root`, `@home`, `@var-log`, `@lilac-generations` at `/var/lib/lilac`), `:boot` (`:uefi` + `lilac-initrd`), `:source` (`:live-rootfs` offline clone in v1), `:system`, `:users` (no plaintext passwords), and `:network`.
  - **Two-phase engine (`plan-install` → `apply-install-plan`):** Planning is 100% pure, dry-runnable, and unit-testable with hard safety guards (refuses disks holding `/` or any mounted partition). Interactive CLI/TUI or future Generix wizards only edit & preview the spec.
  - **v1 scope discipline:** Dedicated-disk `:gpt-fresh` + unencrypted `btrfs` first; defer LUKS2 and dual-boot partition resizing until persistent `btrfs` install + Gear-2 rollback are proven in two-disk QEMU tests.
  - **Persistent boot support in `lilac-init`:** `parse-mount-options` (separating VFS flags like `noatime` from fs-specific `subvol=@root,compress=zstd:1`) and `mount-fstab` run in PID 1 before supervised daemons start.

### ADR-010: Import-Time `.service` → S-Expression Translator & `services.d/` Drop-Ins
- **Status:** Implemented & live-verified with real `pacman -Sy chrony` → `lilac-ctl import-unit chronyd --enable --write --reload` in QEMU (2026-12-13).
- **Problem:** Using Arch Linux gives fast kernels and a massive package ecosystem, but upstream packages ship `/usr/lib/systemd/system/*.service` units. Implementing runtime systemd compatibility in PID 1 would ruin LILAC's simplicity; hand-maintaining 500 init scripts turns LILAC into Artix.
- **Decision:**
  - Keep PID 1 (`lilac-init`) 100% pure S-expression manifests — zero `.ini` parsing, zero D-Bus. Add only `/etc/lilac/services.d/*.lisp` drop-in loading and a non-disruptive `(:op :reload-manifests)` RPC.
  - Keep the host OS surface tiny (~8–12 native core services) and push user/app workloads into Pillar 4 guests.
  - For upstream Arch host daemons installed via `pacman`, provide an explicit **import-time** translator in `lilac-os` (`lilac-ctl import-unit <unit> [--enable] [--write] [--reload]`) that translates the common `.service` subset into auditable `/etc/lilac/services.d/<name>.lisp` files while loudly reporting unsupported directives (never failing silently).

### ADR-011: Default User Split, `opendoas`, Zero-Setuid `SO_PEERCRED` Policy (`lilac-auth`), and CL Session Manager
- **Status:** Implemented & live-verified in QEMU across all 3 worktree slices (2026-12-14).
- **Decision:**
  1. **Default user split:** Live/QEMU dev images ship `lilac` (UID 1000, `wheel` + `seat`/`video`/`input`, `/bin/bash`, dev password `lilac`); persistent installs (`lilac-install`) never hardcode default users/passwords and require explicit `:users` in `install-spec.sexp`.
  2. **Privilege escalation (two complementary layers, never setuid SBCL):**
     - Ship audited `opendoas` (`/etc/doas.conf`: `permit persist :wheel`) for immediate standard POSIX CLI elevation (`doas pacman -S ...`).
     - Lock down `/run/cl-init/control.sock` and `/run/lilac/hostd.sock` with kernel-verified **`SO_PEERCRED`** credentials. Keep PID 1 (`lilac-init`) minimal (read-only ops open to all; mutations require `uid == 0` or own `euid` in `--serve` mode). Host the pure-data `/etc/lilac/policy.sexp` authorization engine, short-lived monotonic auth tickets, structured `lilac-logd` audit logging, and zero-setuid privileged execution (`lilac-ctl do`, spawned cleanly via `lilac-spawn`) inside `lilac-hostd`, delegating PAM password verification to a tiny ~100-line C11 `lilac-auth` helper (never pulling `libpam` into SBCL or making SBCL setuid).
  3. **CL Session / Login Manager:** Keep `seatd` for DRM/input/VT handoff. Add a pluggable `session-provider` inside `lilac-hostd` (per ADR-007) driven by `/etc/lilac/session.sexp` (`:autologin` and `:greeter` modes), exposing `os-session` CLOS objects over `os-protocol`, managing `/run/user/<uid>` lifecycle, per-user `cl-init --serve` + desktop compositor spawn via `lilac-spawn`, clean logout teardown, and a minimal CL TUI greeter (extensible to a future Generix Wayland greeter on the same protocol).

### ADR-012: Two-Gear Rollback Boundary, Self-Contained `:desktop` Generations, `lilac-build`, and GUI-Ready Tooling APIs
- **Status:** Accepted & Slice 1 implemented (2026-12-15).
- **Problem:** On real hardware (ASUS ROG Flow Z13), upgrading Generix/apps via bare `git pull` doesn't rebuild the pre-dumped SBCL core or C `.so` shims, and keeping `lib*.so`/`assets/` in one shared mutable `/opt/generix` breaks Gear-1 rebootless rollback whenever a C FFI ABI changes. Meanwhile, `Makefile` + 3 duplicated `image/*` trees don't scale cleanly to bare-metal `x86_64` + ARM64 MNT Reform profiles.
- **Decision:**
  1. **Crisp Gear-1 vs Gear-2 rollback split (zero overlap):**
     - **Gear 1 (rebootless, ~1s rollback at `lilac-hostd`/greeter):** Every `:desktop` generation directory (`/var/lib/lilac/generations/desktop/gen-NNN/`) is **self-contained** — holding `generix-desktop`, its exact ABI-matched `build/lib*.so` + `bootroms/`, `assets/`, `generix.asd`/sources, optional `lib/libsameboy.so`, and optional version-matched `bin/side2d`. Live hacking happens in a user's own git checkout (`~/Repos/lilac/generix`) via live eval without mutating immutable `gen-NNN/` directories.
     - **Gear 2 (reboot boundary via Btrfs and `lilac-initrd`)** covers kernel modules, firmware, system libraries, `lilac-init`, `lilac-os` and `/etc`. The `lilac-sync-kernel` ALPM hook updates [boot files on the ESP independently](BOOTLOADER_RFC.md#two-independent-rollback-mechanisms).
  2. **Three-tool lifecycle split (retaining `lilac-install`):**
     - **`lilac-build`** *(build-time)*: Declarative pure-data `build-spec.sexp` producing (a) portable self-contained `:desktop` generation bundles (`gen-NNN.tar.zst`, usable locally or pushed from a fast workstation to Z13/Reform) and (b) bootable OS/live/flash images from shared overlays + thin target profiles.
     - **`lilac-install`** *(install-time)*: Reads per-machine `install-spec.sexp`, partitions/formats the target disk (4-subvol Btrfs + `@snapshots/os-001`), extracts/clones the clean OS rootfs, and writes per-machine `/etc/*` + bootloader.
     - **`lilac-ctl`** *(runtime)*: Operates both rollback gears over `os-protocol`, including `lilac-ctl gen install <slot> <bundle.tar.zst> [--activate] [--trial]`.
  3. **GUI-ready API contract across all LILAC tooling:**
     - Every build/install/upgrade workflow is first a **pure CLOS library** in `cl-lblm` with (a) pure dry-run `plan-*` functions returning structured plists, (b) structured `:on-progress` event callbacks (`(:stage ... :step ... :total ... :status ... :message ...)`), (c) structured CLOS conditions, (d) `--sexp` machine-readable CLI mode, and (e) `os-protocol` + `lilac-hostd` RPCs (`:gen-install` gated by `policy.sexp`) so unprivileged Generix GUIs can drive upgrades and installs with zero stdout scraping or direct root writes.
  4. **Bare-metal console separation:** `lilac-init` supports `lilac.log_dev=/dev/tty3` (or `none`) so PID 1 / service logs route to a dedicated VT3 log console without overwriting the VT1 login greeter.

### ADR-013: Three-Layer CoW Update Architecture, Pre-`pacman` Auto-Snapshots, and Hosted Signed Generation Registry
- **Status:** Accepted & planned (2026-12-16).
- **Context:** Live bare-metal validation of `lilac-build desktop` → `lilac-ctl gen install desktop --activate` (`gen-001` → `gen-002` on `z13-lilac`) proved atomic, self-contained Lisp/shim generation upgrades in seconds. Scaling this across a multi-architecture LILAC fleet (`x86_64` Z13 + `aarch64` MNT Reform / Pocket Reform / Reform Next) requires push/pull distribution and safe OS-level updates without turning LILAC into an immutable-store wall or attempting unsafe 3-way merges of mutated rootfs snapshots.
- **Decision (Strict 3-Layer Split — Zero Binary Tree Merging):**
  1. **Layer 1 — Lisp & Self-Contained Generations (`@lilac-generations`):**
     - Distributed via a **Hosted Signed Generation Registry**: a content-addressed blob store (`blobs/<sha256>.tar.zst`) plus a pure-data, Ed25519-signed channel index (`index.sexp` + `index.sexp.sig`) keyed by `(slot arch)` (e.g. `(:desktop :x86_64)`, `(:desktop :aarch64)`).
     - Each entry records `:id`, `:slot`, `:arch`, `:sha256`, `:size`, `:created-at`, `:description`, `:git-revs`, and `:abi-requires` (e.g. `glibc` / `wlroots` major/minor compatibility) so clients fail fast before extraction if the base OS is incompatible.
     - Backed by a pluggable CLOS **`generation-registry-provider`** protocol (`local-dir`, `ssh`, `http(s)`), configured in `/etc/lilac/registries.sexp` (`*read-eval* nil`, pinned Ed25519 trusted public keys).
     - CLI + GUI-ready library API: `lilac-build desktop --push <registry>` publishes a signed bundle; `lilac-ctl gen remote-list <slot>` / `lilac-ctl gen pull <slot> [--id ID] [--activate] [--no-trial]` downloads, verifies Ed25519 signature + SHA-256, and hands the verified archive to the existing `lilac-hostd` `:gen-install` RPC.
  2. **Layer 2 — Base OS (`@root` + `@snapshots/os-NNN`):**
     - Retain `pacman` for upstream Linux kernel, Mesa/Vulkan, firmware, and glibc updates, protected by a **Pre-Transaction ALPM Hook** (`05-lilac-pre-upgrade-snapshot.hook`) that automatically calls `lilac-ctl os create` before package upgrades so every `pacman -Syu` has an instant Gear-2 btrfs rollback point (paired with existing `90-lilac-kernel-sync.hook` and bounded `os prune`).
     - Future fleet base-OS sync (optional, when desired) uses read-only **`btrfs send -p <parent> <child> | zstd` → `btrfs receive`** incremental CoW block streams — never merging divergent mutable rootfs trees.
  3. **Layer 3 — Declarative Configuration & User State (`@home` + `/etc/lilac/*.d/*.sexp`):**
     - User data in `@home` is never reverted by OS or desktop rollbacks.
     - Composable machine configuration lives in pure-data S-expressions (`/etc/lilac/services.d/*.lisp`, `guests.d/*.sexp`, `registries.sexp`, `install-spec.sexp`) which can be cleanly diffed, layered, and synced across hosts.
- **Sequenced Attack Plan:**
  - **Slice 1 — Pre-`pacman` Auto-Snapshot ALPM Hook:** Script (`scripts/lilac-pre-upgrade-snapshot`) + `05-lilac-pre-upgrade-snapshot.hook` (with bounded retention & dry-run tests) staged in `image/hardware` and deployed to `z13-lilac`.
  - **Slice 2 — Registry Schema, Ed25519 Signing & `generation-registry-provider`:** Pure-data `index.sexp` reader/validator (`*read-eval* nil`), Ed25519 sign/verify helper (using `openssl pkeyutl` or `ssh-keygen -Y sign/verify` — zero new crypto deps!), `:abi-requires` preflight checker, and `local-dir` + `http(s)` + `ssh` providers in `cl-lblm`.
  - **Slice 3 — `lilac-build --push` + `lilac-ctl gen pull` + `lilac-hostd` RPC:** End-to-end signed push from `steam-machine1` to a LAN registry (e.g. Chungus2 / Switchyard static endpoint) and 1-command `lilac-ctl gen pull desktop --activate` on `z13-lilac`.
  - **Slice 4 — Multi-Arch Metadata & Generix UI Integration:** Surface remote generations + 1-click "Pull & Trial" / "Confirm" / "Rollback" in Generix's Service Manager Generations tab, and prepare `(:desktop :aarch64)` channel entries for MNT Reform bring-up.

---

### ADR-014 — Save World and personal desktop trials

Accepted on 2026-12-17. This extends ADR-012 and ADR-013.

Keep each installed generation as a recovery target. Give the desktop user a
writable fork with the same sources, toolchain and assets. Explicit reload
uses the fork while ASDF continues to satisfy plugin dependencies from the
running core. Save World freezes the files and compiles a new executable in
a clean user process. Reviewed LIVE definitions enter the build through a
source journal. This allows clean startup after edits and deletions without
serializing the compositor's live threads, clients, handles or credentials.

Hostd owns protected metadata, personal selections and the readiness deadline.
The logged-in user can trial and recover their own desktop without gaining
PID 1 privileges. Record both origin and installed integrity. A saved child
has its own digest and links to its parent. Publishing is a separate action.

Each OS restore point has a separate writable boot target. The desktop epoch
names the OS lineage when known. An OS switch remains an explicit operation
because it affects the whole machine. Home survives either rollback.
See [Save World](save-world.md) for the operator workflow.

### ADR-015 — Signed host releases on local Btrfs pairs

Herbarium signs the hardware host archive and its recommended desktop pin
in the existing v1 index. The administrative authority stays on the receiver.
Only the managed compositor can request VT12 approval, and the receiver
verifies the host against system keys and its fixed path list. A local
snapshot preserves machine configuration and the previous boot root. Stock
drift stops installation for review. Kernel and package changes retain
their separate recovery paths.

A one-boot host trial carries a one-use health check request, bound to the
restore identity, account and original login. Only a stable login with
healthy core services promotes the host. Then hostd can schedule the approved
personal desktop trial. The two ledgers have separate rollback boundaries.
See [Host releases](host-releases.md) for publication, migration and recovery.

On 2026-12-19 we chose a [two-boot bridge to v2](host-releases.md#migration-from-v1-to-v2).
Keep the 14-file v1 bootstrap and ship a dual-format receiver in a normal
v1 release first. After it boots and confirms, a second approved release
can expand ownership by explicit relative path. On 2026-12-21 the bridge
and `:format 2` payload/receiver implementation shipped and was verified
through the full two-boot migration on both `x86_64` and `aarch64`
hardware (`host-016` v1 bridge → `host-017` v2 with matched
`/usr/local/bin/glish` + `/usr/local/lib/libglish_spawn.so`). The same
allowlisted optional-group mechanism can cover `/usr/local/bin/cl-init`
and `/usr/local/libexec/lilac-spawn` once PID 1 handoff and fallback are
rehearsed together. Retain a working rollback pair at each step and keep
local overrides and registry trust machine-specific.

### ADR-016 — Hardware sleep requests and early restore

Use one sleep authority in hostd. A separate supervised evdev process
sends edges through the same policy and inhibitor path as other clients.
Reusing the hostd binary preserves the fixed v1 payload. PID 1 rejects
sleep requests because its shutdown path tears down services. Only its
initramfs mode can restore a hibernation image safely before Btrfs mounts.
Require a dedicated GPT swap partition, explicit opt-in, and a fresh
boot handoff. Defer swap files until their physical mappings and
snapshot exclusions can be verified throughout the boot lifecycle.

Keep Reform battery access behind Linux power_supply. The ARM64 image
needs the LPC module, which remains board support outside the host
bundle. See [sleep and resume](hostd-protocol.md#sleep-and-resume).

### ADR-017 — Local paging across host updates

On 2026-12-21 we separated the [local swap choice](host-releases.md#swap-across-boot-targets)
from the OS clone. A host trial can already be staged when swap is enabled.
The signed service runs once after the generation volume mounts. A root-only
marker on the dedicated swap subvolume controls activation of one existing
file. This keeps provisioning local, preserves snapshot isolation for other
services and avoids loading executable drop-ins from shared storage.
This file is for paging only. Resume still requires the dedicated partition
described in ADR-016.

## Active Proposals & Open Design Topics

- **Installation Wizard:** Disk partitioning, `btrfs` subvolume layout (`@root`, `@home`, `@var-log`, `@lilac-generations`), ESP setup, user creation, initial hardware/GPU profile, and network bootstrap. (Come back once `btrfs` image boot + `lilac-hostd` + networking are proven in QEMU.)
- **ARM64 / MNT Reform Hardware Bring-Up:** Deferred until MNT Reform / Pocket Reform / Reform Next hardware arrives.
- **Replacing `systemd-udevd`:** Currently the sole remaining systemd binary in userspace (running as a supervised worker for `/run/udev` metadata). Keep for now; swap cleanly for `eudev` or a minimal Lisp helper later if desired.
