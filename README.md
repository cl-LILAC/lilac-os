# lilac-os

> Part of the **[LILAC](https://github.com/cl-LILAC)** (*Lisp-Integrated Linux Architecture & Core*) stack alongside [lilac-init](https://github.com/cl-LILAC/lilac-init), [generix](https://github.com/cl-LILAC/generix), [herbarium](https://github.com/cl-LILAC/herbarium), and [glish](https://github.com/cl-LILAC/glish).

A daily-drivable **Linux-based Common Lisp operating system** built on an Arch/`mkosi` minimal host rootfs, Common Lisp PID 1 ([lilac-init](https://github.com/cl-LILAC/lilac-init)), the [Generix](https://github.com/cl-LILAC/generix) live desktop and Wayland/KMS compositor, and a Common Lisp userspace object layer (ASDF system `cl-lblm` in `cl-lblm.asd`).

## Project Objectives (The 4 Pillars)

1. **Unified Live Object Graph All the Way Down** — Services, cgroups, block devices, hotplug events, network links, mounts, and structured logs are first-class CLOS objects and Presentations with interactive Conditions and Restarts instead of scattered config DSLs and text-log scraping.
2. **Persistent, Rollbackable World** — Versioned desktop and host generations paired with Btrfs snapshots and signed registry delivery ([Herbarium](https://github.com/cl-LILAC/herbarium)), with automatic rollback to the last-known-good generation on boot or compositor fault.
3. **Radical Simplicity & Total Inspectability** — A small, readable Common Lisp boot-to-desktop stack that you can jump into live (`M-.`) from Generix's Document Examiner without traditional Linux desktop plumbing sprawl.
4. **Clean Host / Foreign-App Boundary** — The Linux kernel provides hardware and driver HAL; a minimal Arch-assembled rootfs provides only kernel, firmware, glibc, Mesa/Vulkan, `wlroots`, PipeWire, `iwd`, and SBCL; browsers and native Linux apps run at full GPU speed as explicitly contained, Lisp-managed foreign guests (Flatpak / container namespaces).

## Repository Constellation

```text
                    lilac-os  (this repo; ASDF: cl-lblm)
    (CLOS os-protocol & host daemons, signed generation/world tooling,
     Arch/mkosi image profiles, UEFI bootloader, QEMU harnesses)
                         /                  \
                        v                    v
                   lilac-init             generix
                (Lean PID 1            (Desktop, Presentations,
                 supervisor +           Super-Workbench, apps +
                 control sock)          OS-object hooks)
```

All repositories move independently and can be checked out side-by-side:
- **[lilac-init](https://github.com/cl-LILAC/lilac-init)** (`cl-init`) — Lean SBCL PID 1 and service supervisor with zero UI/GPU FFI.
- **[generix](https://github.com/cl-LILAC/generix)** — Graphical desktop environment and compositor (also runs standalone on any Linux distro).
- **lilac-os** (`cl-lblm`) — Userspace CLOS wrappers, consolidated host daemons (`lilac-hostd`, `lilac-logd`), CLI tools (`lilac-ctl`, `lilac-build`, `lilac-install`), console splash, UEFI bootloader prototype, and Arch `mkosi` bootable images.

## What's Implemented

- **Userspace `os-protocol` & Host Daemons (`lisp/`):** Pluggable CLOS `os-protocol` with `linux-host` (runs unprivileged on standard Linux hosts today) and `cl-init` / `lilac-hostd` / `lilac-logd` backends; structured log daemon (`lilac-logd`); consolidated privileged host daemon (`lilac-hostd`) for networking, power/sleep/resume inhibitors, audio, and Btrfs snapshots; PAM auth and local approval helpers (`c/lilac_auth.c`, `c/lilac_approve.c`).
- **Generations, Save World & Herbarium (`lisp/`):** Source-complete desktop generations, Ed25519-signed Herbarium registry client, Save World local edits with provenance and rollback, Generix Epoch approval flows, `age`-encrypted machine transfers (`replica`), and Tier 2 live app packages (`pkg-commands.lisp`).
- **Bootable Image Profiles (`image/`, `bootloader/`, `splash/`):** Arch Linux `mkosi` profiles for `minimal`, `desktop`, `hardware`, and `headless` (plus MNT Reform 2 ARM64 image scripts), custom initrd builder, terminal boot splash/greeter (`lilac-splash`), and an experimental x86-64 UEFI bootloader (`bootloader/`).
- **QEMU Verification Harnesses (`scripts/`):** Automated QEMU/KVM smoke tests for serial boot, installation, headless updates, desktop boot, hardware profile, sleep/resume, and Save World cycles.

## Why Arch + `mkosi`?

Arch provides current kernels, `linux-firmware`, Mesa/Vulkan, `wlroots 0.20+`, and SBCL without maintaining a distribution from scratch. Because the host rootfs package set is minimal and OS/desktop generations are versioned and rollbackable, rolling upstream updates can be tested in QEMU or a trial generation before promotion.

## Documentation

- [docs/objectives-and-architecture.md](docs/objectives-and-architecture.md) — The 4 Pillars, "wrap first, rewrite selectively" strategy, `os-protocol` seam, and Arch/`mkosi` image model.
- [docs/design-log.md](docs/design-log.md) — Architectural decisions and boundaries across `lilac-os`, `lilac-init`, and `generix`.
- [docs/hostd-protocol.md](docs/hostd-protocol.md) — Consolidated host daemon protocol, providers, and [sleep and resume](docs/hostd-protocol.md#sleep-and-resume).
- [docs/logd-protocol.md](docs/logd-protocol.md) — Structured logging daemon protocol.
- [docs/epoch.md](docs/epoch.md) — Operating Generix Epoch: desktop/OS selection, system approval, and encrypted machine transfers.
- [docs/save-world.md](docs/save-world.md) — Save World: editing an installed desktop, saving Lisp and files together, trying a child, and rolling back.
- [docs/host-releases.md](docs/host-releases.md) — Paired Herbarium host/desktop releases, local approval, and automatic host confirmation.
- [docs/world-runtime.md](docs/world-runtime.md) — Desktop generation runtime, SBCL toolchain, workers, and clean rebuilds.
- [docs/PACKAGES_RFC.md](docs/PACKAGES_RFC.md) — Tier 2 live Generix packages on Herbarium.
- [docs/BOOTLOADER_RFC.md](docs/BOOTLOADER_RFC.md) — LILAC x86-64 UEFI bootloader RFC.
- [splash/README.md](splash/README.md) — Console splash and login greeter demo.

## Building & Testing

Keep a `lilac-init` checkout beside this repository (`../lilac-init`) or pass `LILAC_INIT=/path/to/lilac-init` to `make`. The test target builds the `cl-init` helpers automatically if missing. For desktop/hardware image builds, also place `generix` (and optional `glish`, `cl-side2`) beside this repo or pass `GENERIX_DIR`, `GLISH_DIR`, and `CL_SIDE2_DIR`.

```bash
make test               # Run Lisp OS-protocol, hostd/logd, registry, Save World, Epoch, and integration tests
make build-bins         # Build lilac-auth, lilac-approve, lilac-logd, lilac-hostd, lilac-ctl, lilac-install, lilac-build
make demo-splash        # Build and run the terminal boot splash demo
make check-image-tools  # Verify mkosi, qemu-system-x86_64, OVMF, and python-pefile are installed
```

To build and boot Arch/`mkosi` QEMU images on Arch-based hosts:

```bash
sudo pacman -S mkosi qemu-desktop edk2-ovmf python-pefile

make image-minimal && make smoke-qemu-serial    # Minimal PID 1 + lilac-hostd/logd serial image
make image-desktop && make qemu-desktop         # Full Generix desktop image in QEMU/KVM
make image-headless && make smoke-qemu-headless # Headless server/host image
```

See `Makefile` for `image-hardware`, `*-fresh` rebuilds, `smoke-qemu-*` suites, and `scripts/lilac-release-fast` multi-arch generation builds.

## Next Milestones

- **Bootloader graduation:** Promote the x86-64 UEFI bootloader (`bootloader/`) from QEMU prototype to real hardware boot paths alongside generation selection.
- **Broader hardware & ARM64 parity:** Continue hardening x86-64 laptop/workstation profiles and MNT Reform 2 (`aarch64`) Pure KMS images.
- **Selective pure-Lisp replacement:** Incrementally replace wrapped userspace plumbing behind `os-protocol` where pure Common Lisp reduces complexity.
