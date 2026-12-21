# lilac-os (`cl-lblm`)

> Part of the **[LILAC](https://github.com/cl-LILAC)** (*Lisp-Integrated Linux Architecture & Core*) project alongside [lilac-init](https://github.com/cl-LILAC/lilac-init) and [generix](https://github.com/cl-LILAC/generix).

A modern, daily-drivable **Linux-Based Lisp Machine** built on top of the Linux kernel (hardware/driver HAL) with an Arch-assembled minimal host rootfs, Common Lisp PID 1 (`lilac-init`), a Genera × Motif/CDE live desktop (`generix`), and a Common Lisp userspace object layer.

## Project Objectives (The 4 Pillars)

1. **Unified Live Object Graph All the Way Down**
   Services, cgroups, block devices, hotplug events, network links, mounts, and structured logs are first-class CLOS objects & Presentations with interactive Conditions and Restarts—no config-file DSL sprawl or text-log scraping.
2. **Persistent, Rollbackable World**
   Versioned Lisp core snapshots (`save-lisp-and-die` generations + definition/transaction log paired with filesystem snapshots) with automatic rollback to the last-known-good generation on boot or compositor fault.
3. **Radical Simplicity & Total Inspectability**
   A small, readable Common Lisp boot-to-desktop stack that you completely understand and can `M-.` jump into live from the desktop's Document Examiner, free of traditional Linux desktop plumbing sprawl.
4. **Clean Host / Foreign-App Boundary**
   The Linux kernel acts as the hardware/driver HAL; a minimal Arch-assembled rootfs provides only kernel, firmware, glibc, Mesa/Vulkan, `wlroots`, PipeWire, `iwd`, and SBCL; browsers and native Linux apps run at full GPU speed as explicitly contained, Lisp-managed foreign guests (Flatpak / container namespaces).

## Repository Constellation

```text
                cl-lblm  (this repo)
    (Lisp userspace wrappers, OS-protocol adapters,
     persistent-world tooling, Arch/mkosi image builder)
               /       \
              v         v
          cl-init      lisp-de
       (Lean PID 1    (Desktop, Presentations,
        supervisor +   apps + generic OS-object
        control sock)  presentation hooks)
```

All three repos move independently:
- **`~/Repos/cl-init`** — Lean PID 1 & service supervisor (zero UI/GPU FFI).
- **`~/Repos/lisp-de`** — Graphical desktop environment & compositor (runs standalone on any Linux distro).
- **`~/Repos/cl-lblm`** — Userspace CLOS wrappers (loadable inside `lisp-de` on a normal workstation *today*) + Arch `mkosi` bootable image and QEMU harness.

## Why Arch + `mkosi`?

Arch gives fast access to current kernels, `linux-firmware`, Mesa/Vulkan, `wlroots 0.20+`, and SBCL—without maintaining a distro from scratch. Because the host rootfs surface area is tiny and OS/Lisp generations are immutable and rollbackable, bleeding-edge package velocity becomes an asset rather than a liability.

## Documents

- [Sleep and resume](docs/hostd-protocol.md#sleep-and-resume) covers power commands, inhibitors, the Generix lock and AC/battery policy.
- [Console splash and login](splash/README.md) covers the terminal demo, VT1, greetd and session selection.
- [Host releases](docs/host-releases.md) covers paired Herbarium delivery, local approval and automatic host confirmation.
- [Generix Epoch](docs/epoch.md) covers desktop and OS selection, system approval and encrypted machine transfers.
- [Save World](docs/save-world.md) covers editing an installed desktop, saving Lisp and files together, trying a child, and returning to a known-good session.
- [Desktop runtime](docs/world-runtime.md) describes the SBCL toolchain, source layout, workers and clean rebuild.
- [docs/objectives-and-architecture.md](docs/objectives-and-architecture.md) — Detailed design of the 4 Pillars, the "wrap first, rewrite selectively" userspace strategy, `os-protocol` seam, and Arch/`mkosi` image model.

## Building & Testing

The integration suite launches a private supervisor. Keep a lilac-init checkout
beside this repository or pass `LILAC_INIT=/path/to/lilac-init` to Make.
The test target builds the helper in that checkout if it is missing.

```bash
make test               # Run Lisp OS-protocol, live linux-host wrapper, and guest-app tests
make check-image-tools  # Check whether mkosi, qemu-system-x86_64, and OVMF are installed
```

To build and boot the Arch QEMU image (Milestone 1), install on Arch/CachyOS:
```bash
sudo pacman -S mkosi qemu-desktop edk2-ovmf
```

## Roadmap

- [x] **Milestone 0 (Scaffold):** Project pillars & architecture spec, `os-protocol` CLOS model, read-only `linux-host` backend (`/proc/mounts`, `/sys/class/net`), `cl-init` client stub, `foreign-guest-app` model, starter Arch `image/mkosi.conf`, unit tests.
- [ ] **Milestone 1 (QEMU Bootable Spike):** Build minimal Arch rootfs via `mkosi` containing `cl-init` + `lisp-de`, boot in QEMU/KVM (`virtio-gpu`) straight into `lisp-de` with live `control.sock` inspection.
- [ ] **Milestone 2 (Live Userspace Wrappers):** CLOS wrappers over `iwd` (Wi-Fi), `pipewire` (audio), netlink/DHCP, block/mount management, and Flatpak/Podman browser guests—usable both on standard Linux hosts and inside `cl-lblm`.
- [ ] **Milestone 3 (Persistent World & Real Hardware):** Versioned SBCL core generations + Btrfs snapshot integration + automatic boot rollback, tested on real hardware.
