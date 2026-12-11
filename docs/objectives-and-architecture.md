# cl-lblm Objectives & Architecture

## 1. The 4 Pillars

### Pillar 1 — Unified Live Object Graph All the Way Down
Every OS-level entity—services, cgroups, block devices, hotplug events, network links, mounts, scheduled timers, and log entries—is represented as a first-class CLOS object participating in `lisp-de`'s Presentation system.
- Faults raise structured Common Lisp Conditions with interactive Restarts rather than burying failure states in text logs.
- Configuration is live Common Lisp definitions and inspectable objects, eliminating scattered INI/YAML/shell-script DSLs.

### Pillar 2 — Persistent, Rollbackable World
Rebooting should not erase your live Lisp machine state—and hacking your live OS should never brick your machine.
- Desktop and userspace worlds checkpoint into versioned **core generations** (`save-lisp-and-die` + definition/transaction log) paired with filesystem snapshots (e.g., Btrfs subvolumes).
- `cl-init` supervises boot stability: if a newly activated generation fails to stay healthy for a grace window, `cl-init` automatically rolls back to the last-known-good generation.

### Pillar 3 — Radical Simplicity & Total Inspectability
Traditional Linux desktops accumulate layers of implicit plumbing (`systemd-logind`, multiple D-Bus brokers, XDG portals, polkit, display managers, PAM/login shell scripts).
- `cl-lblm` keeps the entire boot-to-desktop path small enough that one person can read, understand, and jump directly to its source (`M-.`) live from the Document Examiner.

### Pillar 4 — Clean Host / Foreign-App Boundary
We do not rewrite web browsers, GPU drivers, WPA3, Bluetooth, or audio DSP in Lisp.
- **Linux kernel** = hardware & driver HAL (DRM/KMS, NVMe, USB, Wi-Fi, networking, cgroups, namespaces).
- **Minimal Arch host rootfs** (`mkosi`) = kernel, firmware, glibc, Mesa/Vulkan, `wlroots`, PipeWire, `iwd`, SBCL, `cl-init`, `lisp-de`.
- **Foreign Linux apps** (browsers, games, creative tools) = explicitly contained guests (Flatpak / Podman / namespaces) wrapped as `foreign-guest-app` CLOS objects speaking Wayland to `lisp-de`.

---

## 2. "Wrap First, Rewrite Selectively"

Rather than trying to replace all of Linux userspace at once:
1. Define clean CLOS protocols in `cl-lblm` (`os-backend`, `os-service`, `os-network-link`, `os-mount`, `os-device`, `os-guest-app`, `os-log-record`).
2. Wrap battle-tested Linux subsystems first (`iwd` for WPA3, `pipewire` for audio, kernel `/proc` + `/sys` + netlink, Flatpak/Podman for browsers) so the system is genuinely useful on real hardware early.
3. Because everything sits behind CLOS protocols, any wrapped subsystem (DHCP client, uevent automounter, timer scheduler, firewall wrapper, service manager) can later be rewritten in pure Common Lisp *if and only if* doing so makes the system simpler or more dynamic—with zero disruption to the rest of the stack.

---

## 3. Dual-Mode Usability (Works Today on Normal Linux)

`cl-lblm`'s `os-protocol` supports multiple backends:
- **`linux-host-backend`:** Runs unprivileged on any normal Linux workstation today (reading `/proc`, `/sys`, and optionally D-Bus/systemd) so `lisp-de` can present live OS objects immediately without requiring a custom boot image.
- **`cl-init-backend`:** Connects to `/run/cl-init/control.sock` when booted under `cl-init` inside the `cl-lblm` OS image, unlocking live service restarts, hotplug hooks, structured PID 1 logs, and core-generation rollback.

---

## 4. Arch + `mkosi` Image Strategy

- **Host package feed:** Arch Linux via `mkosi` (`image/mkosi.conf`) gives up-to-date kernels, GPU drivers, `wlroots`, and SBCL.
- **Exposure control:** Because the host installs only a tiny explicit package set and boots immutable/snapshot-backed generations, upstream updates are tested in QEMU (`make boot-qemu`) or a new bootable generation before promotion—and instantaneously rolled back if anything regresses.
- **Initrd stance:** Use a standard minimal initrd (for storage/LUKS/early GPU firmware) that hands off to `init=/usr/local/bin/cl-init`. Replacing initrd itself with an SBCL image remains an optional future experiment rather than a prerequisite.
