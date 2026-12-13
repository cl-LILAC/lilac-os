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
- **Status:** Agreed (2026-12-13); next implementation target.
- **Decision:**
  1. Compose `cl-init`, `lilac-logd`, `linux-host`, and future userspace providers behind a single CLOS `os-protocol` (`lilac-system-backend`).
  2. Build `lilac-ctl` in `lilac-os` on top of the exact same `os-protocol` so CLI, serial, SSH, and desktop share one contract.
  3. Integrate `lilac-os` into `generix` strictly via an optional adapter/app seam — `generix` remains 100% standalone on standard Linux distros with zero hard dependency on `lilac-init` or `lilac-os`.
- **Guardrail (Future-Kernel Abstraction Trap):** Design `os-protocol` around crisp domain semantics and capability discovery (`backend-capabilities`) rather than leaking Linux paths as mandatory slots — *and* avoid speculative lowest-common-denominator abstractions for a hypothetical custom Lisp kernel until a second concrete backend exists (Rule of Two). Linux-specific details (PIDs, cgroup2 paths) belong in optional metadata/mixins.

### ADR-004: Pluggable Subsystem Providers (Networking, Audio, Power, Snapshots)
- **Status:** Agreed in principle (2026-12-13); process topology under discussion (see Proposal P-001).
- **Decision:** Every core userspace subsystem exposes a narrow CLOS domain protocol backed by pluggable providers. Ship pragmatic Linux-backed providers first (`iwd`/`dhcpcd`, PipeWire/WirePlumber, sysfs/evdev power, `btrfs` snapshots) so the OS is daily-drivable early, allowing surgical pure-Lisp rewrites or backend swaps later without breaking callers.

### ADR-005: Two-Gear Rollback & Bounded Generation History (Pillar 2)
- **Status:** Gear 1 implemented; Gear 2 + `btrfs` layout agreed in principle (2026-12-13).
- **Decision:**
  - **Gear 1 (in-place, <1s, no reboot):** Service/compositor core generations (`save-lisp-and-die` + `state.sexp` grace-window promotion & autonomous rollback via `cl-init`).
  - **Gear 2 (OS-level, reboot):** Snapshot-capable filesystem (`btrfs` first, behind a pluggable `os-snapshot-provider` protocol) paired with core generations so broken system/library/kernel updates can "rewind time" via our own `lilac-init` initrd.
  - **Bounded retention:** Tunable retention policy (`keep-last N`, always preserving active, known-good, and explicitly user-pinned generations/snapshots).
  - **Mandatory subvolume split (prevents rollback data loss):**
    - `@root` — snapshotted & rolled back with OS generations (`/usr`, `/etc`, system state)
    - `@home` — user data; snapshotted on its own cadence, **never** silently reverted on OS rollback
    - `@var-log` — preserves crash logs across rollbacks
    - `@lilac-generations` — holds `state.sexp`, descriptors, and core images so the rollback ledger itself survives rollback

### ADR-006: Per-User Session Supervision
- **Status:** Agreed (2026-12-13).
- **Decision:** Separate system-level services from per-user session services (`generix`, PipeWire/WirePlumber, portals, user daemons) by spawning an unprivileged per-user `cl-init --serve` instance per seat/login rather than putting every user daemon into PID 1's root manifest.

### ADR-007: Consolidated `lilac-hostd` With Pluggable In-Process Providers
- **Status:** Agreed (2026-12-13); implementing Slice 2 now.
- **Problem:** Each standalone SBCL executable costs ~11 MiB disk and ~30–50 MiB resident RAM idle. Spawning 6–7 separate SBCL daemons (`netd`, `powerd`, `snapd`, `audiod`, `guestd`, ...) would burn 250–350 MiB idle RAM and break our low-RAM (384–512 MiB) budget.
- **Decision:** Separate **process isolation boundaries** from **code/module boundaries**:
  - `cl-init` (PID 1 — root, unkillable)
  - `lilac-logd` (root — survives crashes of everything else to preserve logs)
  - **`lilac-hostd`** — ONE privileged Lisp host daemon hosting pluggable CLOS providers (`network`, `power`, `snapshot`, ...) in-process behind clean domain protocols on `/run/lilac/hostd.sock`. Any provider that later proves it needs hard process isolation can move out behind its own socket with zero API changes to `os-protocol` callers.
  - Per-user `cl-init --serve` + `generix` + user audio/guests (unprivileged seat user).

### ADR-008: Tiered Foreign-Guest Containment (Games & DAWs vs. Sandboxed Apps)
- **Status:** Agreed (2026-12-13).
- **Problem:** Strict `bwrap` sandboxing is great for browsers/untrusted apps, but breaks or fights games (Steam/Proton's `pressure-vessel` uses `bwrap`, needs XWayland, `/dev/input`/`hidraw`, Vulkan + 32-bit `lib32`) and DAWs (need `RLIMIT_RTPRIO`/`RLIMIT_MEMLOCK`, raw USB MIDI/ALSA, PipeWire/JACK graph routing, VST3/CLAP/LV2 paths).
- **Decision:** Keep **cgroup2 resource/lifecycle tracking** orthogonal to **`bwrap` namespace sandboxing** via explicit trust tiers on `foreign-guest-app`:
  - `:strict` — default `bwrap` sandbox (browsers, chat, untrusted GUI apps)
  - `:workspace` — `bwrap` with explicit project/media/GPU/audio grants
  - `:passthrough` — **no `bwrap` namespace cage**; runs directly with cgroup2 tracking, structured log capture, and optional RT scheduling grants (`:rt-audio t`) for Steam/Proton, DAWs, and trusted heavy native tools.

### ADR-009: Pure-Data `install-spec.sexp` & Deterministic Two-Phase Installer (`lilac-install`)
- **Status:** Agreed (2026-12-13); implementing v1 now.
- **Decision:**
  - Installation is driven by a **strictly pure-data** `install-spec.sexp` (`:version 1`, parsed with `*read-eval* nil`, never `eval`'d as root before disk ops) covering `:target`, `:storage` (`btrfs` + 4-way subvolume split `@root`, `@home`, `@var-log`, `@lilac-generations` at `/var/lib/lilac`), `:boot` (`:uefi` + `lilac-initrd`), `:source` (`:live-rootfs` offline clone in v1), `:system`, `:users` (no plaintext passwords), and `:network`.
  - **Two-phase engine (`plan-install` → `apply-install-plan`):** Planning is 100% pure, dry-runnable, and unit-testable with hard safety guards (refuses disks holding `/` or any mounted partition). Interactive CLI/TUI or future Generix wizards only edit & preview the spec.
  - **v1 scope discipline:** Dedicated-disk `:gpt-fresh` + unencrypted `btrfs` first; defer LUKS2 and dual-boot partition resizing until persistent `btrfs` install + Gear-2 rollback are proven in two-disk QEMU tests.
  - **Persistent boot support in `lilac-init`:** `parse-mount-options` (separating VFS flags like `noatime` from fs-specific `subvol=@root,compress=zstd:1`) and `mount-fstab` run in PID 1 before supervised daemons start.

### ADR-010: Import-Time `.service` → S-Expression Translator & `services.d/` Drop-Ins
- **Status:** Agreed (2026-12-13); implementing now.
- **Problem:** Using Arch Linux gives fast kernels and a massive package ecosystem, but upstream packages ship `/usr/lib/systemd/system/*.service` units. Implementing runtime systemd compatibility in PID 1 would ruin LILAC's simplicity; hand-maintaining 500 init scripts turns LILAC into Artix.
- **Decision:**
  - Keep PID 1 (`lilac-init`) 100% pure S-expression manifests — zero `.ini` parsing, zero D-Bus. Add only `/etc/lilac/services.d/*.lisp` drop-in loading and a non-disruptive `(:op :reload-manifests)` RPC.
  - Keep the host OS surface tiny (~8–12 native core services) and push user/app workloads into Pillar 4 guests.
  - For upstream Arch host daemons installed via `pacman`, provide an explicit **import-time** translator in `lilac-os` (`lilac-ctl import-unit <unit> [--enable] [--write] [--reload]`) that translates the common `.service` subset into auditable `/etc/lilac/services.d/<name>.lisp` files while loudly reporting unsupported directives (never failing silently).

---

## Active Proposals & Open Design Topics

- **Installation Wizard:** Disk partitioning, `btrfs` subvolume layout (`@root`, `@home`, `@var-log`, `@lilac-generations`), ESP setup, user creation, initial hardware/GPU profile, and network bootstrap. (Come back once `btrfs` image boot + `lilac-hostd` + networking are proven in QEMU.)
- **ARM64 / MNT Reform Hardware Bring-Up:** Deferred until MNT Reform / Pocket Reform / Reform Next hardware arrives.
- **Replacing `systemd-udevd`:** Currently the sole remaining systemd binary in userspace (running as a supervised worker for `/run/udev` metadata). Keep for now; swap cleanly for `eudev` or a minimal Lisp helper later if desired.
