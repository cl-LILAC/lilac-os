# RFC · LILAC Boot

**Proposed for x86-64 UEFI · 2026-12-18 · QEMU prototype only**

Keep existing images and the installed systemd-boot path unchanged. The
proposed change moves the choice of **kernel, initramfs and writable OS
clone together** to a small EFI application. A trial must spend an attempt
before starting its kernel. This covers failures too early for the current
initramfs to see. Epoch retains authority to schedule, confirm and cancel.
The loader has no Btrfs driver, shell, network stack or Lisp runtime.

The [prototype](../bootloader/) implements the menu, manifest, persistent
counter and Linux handoff. The [Common Lisp model](../bootloader/manifest.lisp)
also implements confirmation. Integration with the real initramfs, the
recovery tools, signed publication and hardware rollout are proposals.
**Do not install this build or sign it with a trusted key.**

## Current boot path at `80b7f3f`

| Stage | Existing contract | Consequence for LILAC Boot |
| --- | --- | --- |
| Live media | [Minimal](../image/minimal/mkosi.conf), [desktop](../image/desktop/mkosi.conf) and [hardware](../image/hardware/mkosi.conf) request bootable Arch disks with `UnifiedKernelImages=no`, `linux`, the LILAC cpio and profile-specific module sets. They leave loader selection to mkosi. Minimal uses ttyS0 and control on ttyS1. Desktop adds tty0 and graphics. [Hardware repart](../image/hardware/mkosi.repart/) makes a 512 MiB FAT ESP and an ext4 live root with a fixed PARTUUID. | Preserve live-media discovery, consoles and module lists. Live ext4 media need a separate fixed-root profile before switching. |
| Early userspace | [build-initrd.sh](../scripts/build-initrd.sh) packs `/init` pointing to `cl-init`, an initrd marker, libraries, mount points and `lilac-switch-root`. The matching modules archive comes separately. | Keep this ABI and pin all archives with the exact kernel. |
| Persistent install | [install-spec.lisp](../lisp/install-spec.lisp) plans UEFI, a default 512 MiB ESP at `/efi`, Btrfs, fstab and the loader entry. [install.lisp](../lisp/install.lisp) discovers live files via `loader/entries/*.conf` and fallbacks, copies systemd-boot to both `EFI/systemd/systemd-bootx64.efi` and `EFI/BOOT/BOOTX64.EFI` on x64 and tries to register the former via efibootmgr. | Preserve both paths and the live installer's input format during coexistence. |
| Installed entry | `loader/loader.conf` defaults to `lilac.conf` with timeout 3. `loader/entries/lilac.conf` orders `/lilac/<kver>/vmlinuz`, available AMD then Intel microcode, `/lilac/lilac-initrd.cpio.zst` and `/lilac/<kver>/kernel-modules.initrd`. Options include root PARTUUID, Btrfs, `rootflags=subvol=@root,compress=zstd:1,noatime` by default, `rw`, init, hostname and profile options. | The static entry provides the initial root. The initramfs already implements OS trial selection. |
| Package updates | The [hardware hooks](../image/hardware/mkosi.extra/etc/pacman.d/hooks/) run [pre-transaction snapshot and prune](../scripts/lilac-pre-upgrade-snapshot) and [post-transaction kernel sync](../scripts/lilac-sync-kernel). Sync skips an absent `lilac.conf`, selects an explicit version or newest vmlinuz by mtime, resolves module dependencies, packs a zstd newc, stages files with temporary names, preserves title/options and saves `lilac-previous.conf` on version change. | Previous entries share mutable microcode and base initrd. A previous kernel alone cannot guarantee a matched rollback. Keep the existing hook working until a replacement publisher owns the complete set. |

### Two independent rollback mechanisms

* [generations.lisp](../lisp/generations.lisp) tracks desktop/service slots
  under `/var/lib/lilac/generations`. Trial tokens, grace periods and
  `:trial-failures` apply to login or process recovery. EFI must never spend
  those counters or enumerate personal desktops.
* [hostd-providers.lisp](../lisp/hostd-providers.lisp) owns the OS provider,
  `/var/lib/lilac/os-generations/state.sexp` and per-ID `generation.sexp`.
  Under the default split, `@lilac-generations`, `@home` and `@var-log`
  survive root rollback. The installed `os-001` runs from `@root`. Its
  `@snapshots/os-001` is a **read-only baseline**. Later IDs such as
  [os-world-test](../tests/world-guest/main.sh) pair a sealed
  `@restore-points/<id>` with a writable `@snapshots/<id>`. Use the
  descriptor, restore identity and actual subvolume properties. Never infer
  writability from a name.
* Activation sets `:active` and `:trial`, keeps `:known-good`, resets
  `:trial-boot-attempts` and records `:max-trial-boots` (provider default
  two). [Epoch inventory](../lisp/epoch-inventory.lisp) distinguishes
  running, selected and known-good. [Epoch approval](../lisp/epoch-approval.lisp)
  requires a stable running OS, excludes pending desktop changes, rechecks
  identity and schedules **one** attempt. Confirmation requires running,
  active and trial IDs to agree. Manual rollback cancels the trial.
  [Direct hostd RPCs](../lisp/hostd.lisp) also reach the provider, so the
  integration guard must live below the UI.
* [ADR-005](design-log.md) and [install smoke phases B–D](../scripts/smoke-qemu-install.sh)
  specify the current initrd behavior. One unconfirmed boot into
  `@snapshots/os-002` is followed by a return to `@root`, marking the
  failed clone unhealthy while retaining home and logs. This is the existing
  acceptance contract. The separate [World smoke](../scripts/smoke-qemu-world.py)
  extracts boot files and passes an explicit root via QEMU direct kernel boot.
  It cannot verify EFI selection.

## Manifest v1

[boot.sexp](../bootloader/boot.sexp) is the executable example. On the
loader's own ESP the file is `/EFI/lilac/boot.sexp`. This abbreviated
deployment example uses a dedicated recovery kernel and a single trial.

```lisp
(:lilac-boot 1 :timeout 3 :known-good "os-001"
 :trial ("os-world-002" "c0ffee001234abcd" 1)
 :entries (
  (:os "os-001" :subvol "@root"
   :kernel "/EFI/lilac/images/a/linux.efi" :initrd "/EFI/lilac/images/a/boot.img"
   :cmdline "root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee rootfstype=btrfs rw init=/usr/local/bin/cl-init")
  (:os "os-world-002" :subvol "@snapshots/os-world-002"
   :kernel "/EFI/lilac/images/b/linux.efi" :initrd "/EFI/lilac/images/b/boot.img"
   :cmdline "root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee rootfstype=btrfs rw init=/usr/local/bin/cl-init")
  (:recovery
   :kernel "/EFI/lilac/images/rescue/linux.efi" :initrd "/EFI/lilac/images/rescue/boot.img"
   :cmdline "console=tty0 lilac.recovery=1")))
```

The [C parser](../bootloader/manifest.c) and Lisp codec accept the ordered
form above. `:trial ()` means stable. No fields are optional.

| Field | Constraint |
| --- | --- |
| File | One form up to 16,384 bytes. Case-sensitive keywords. ASCII space, tab, CR or LF between tokens. Nonempty printable ASCII strings without backslash or embedded double quote. No comments, escapes, reader macros, extensions or trailing forms. |
| Timeout and trial | Seconds and attempt limit are single digits 1–9. Trial tuple is ID, fresh 16-character lowercase hex activation nonce, limit. Known-good must resolve to one OS. A trial must resolve to a different OS. |
| Entries | One to eight OS entries followed by exactly one recovery entry. Unique IDs of 1–40 ASCII letters, digits, underscores or hyphens. Unique roots of `@root` or `@snapshots/<same-id>`, excluding the installer baseline. No root field on recovery. |
| Files | At most 192 characters, under `/EFI/lilac/images/`. The suffix consists of nonempty runs of ID characters separated by single dots or slashes. No traversal, drive prefixes or alternate devices. |
| Options | Up to 1,024 characters. Tokens starting with `rootflags=` or `initrd=` and a bare `--` are rejected. EFI appends the selected rootflags for OS entries and one absolute initrd argument for every entry. |

The prototype intentionally covers a subset of provider IDs and mount
options. A publisher must reject unsupported input and keep the last good
manifest. Never truncate IDs or silently drop mount options. Before
deployment extend the schema for validated mount flags, restore identity,
architecture, immutable artifact digests and publication sequence. Validate
the complete command line against the installation profile, including
exactly one intended root and init, and exclude bypasses such as
`noinitrd` and `rdinit=`. Structural validation alone gives no trust.

## Selection, handoff and confirmation

The [EFI application](../bootloader/main.c) uses the Microsoft x64 ABI and
a small [protocol header](../bootloader/efi.h) with offset assertions.
There is no C runtime. Keep the firmware portion below roughly 2,000
reviewable lines. Keep policy, package management and recovery tooling in
userspace.

1. Resolve Loaded Image on the loader handle, then Simple File System
   and Device Path on its device handle. Read a bounded manifest. Display the
   `ConOut` menu with active (scheduled by Epoch), trial budget,
   known-good and effective default labels. The highlight indicates the
   current cursor. A periodic EFI event drives the countdown. Up/Down
   wrap, stop the timer's effect and skip an exhausted trial. Enter accepts,
   R selects Recovery immediately. With no usable input or timer, select
   the automatic target. Command-line editing stays disabled.
2. If a trial is eligible, default to it. Otherwise default to known-good.
   Apply the same budget guard to keyboard selection. Selecting another OS
   or Recovery is a one-boot override that leaves the budget unchanged.
3. Before attempting a trial, reread its record and durably consume one
   attempt as described below. On error, boot known-good. A failed launch
   spends the attempt too.
4. Probe the initrd, append a file path node to the volume device path
   and call [LoadImage](https://uefi.org/specs/UEFI/2.10/07_Services_Boot_Services.html?highlight=bootservices)
   with boot policy false. Set the child's [Loaded Image options](https://uefi.org/specs/UEFI/2.10_A/09_Protocols_EFI_Loaded_Image.html)
   to a NUL-terminated UTF-16 buffer, size in bytes including the terminator.
   Pass `rootflags=subvol=@snapshots/os-world-002` and, for example,
   `initrd=\EFI\lilac\images\system.img`. Call `StartImage`. The
   [Linux EFI stub](https://docs.kernel.org/admin-guide/efi-stub.html)
   loads the archive and handles the transition out of boot services.
   No x86 handover offsets or private kernel entry protocol are needed.
5. A kernel should never return. A failed or returning OS other than
   known-good gets one immediate known-good attempt. Failure of known-good
   or explicit Recovery returns an EFI error to firmware. Never enter an
   administrative shell automatically.

### One counter owner per boot

The prototype uses a preallocated `/EFI/lilac/trial.dat` to avoid firmware
variable wear and quota dependencies. Its 18 ASCII bytes are the activation
nonce, remaining digit and nine's complement, without a newline. For the
sample, `c0ffee001234abcd18` becomes `c0ffee001234abcd09`. Missing,
malformed, stale, excessive or zero budgets disable the trial. EFI never
creates or replenishes the file. It checks the exact write size,
[flushes](https://uefi.org/specs/UEFI/2.10_A/13_Protocols_Media_Access.html),
closes, reopens and compares all bytes before launching. This detects
common torn writes. It cannot authenticate the record or guarantee that
a controller honored a power-loss barrier.

The production transition must be coordinated with `lilac-init` before
switching the boot path.

| Event | Proposed owner and action |
| --- | --- |
| Approved activation | Hostd rechecks running root, known-good, descriptor and restore UUIDs, absence of competing trials, space, kernel/module match and rollback assets. Serialize with sync, prune and confirmation. Journal the intent and mint a new nonce. Only this operation initializes the budget. |
| Trial launch | EFI spends one attempt and passes a boot receipt containing manifest sequence, ID, nonce, reason and remaining count. Use a volatile vendor EFI variable as a hint. The initramfs independently verifies the signed publication, selected image identity, PARTUUID, descriptor, writable clone and record. |
| Initramfs reached | In EFI-managed mode mirror `max - remaining` into the OS ledger once, keyed by activation and attempt. Mount the verified selected clone. **Do not run legacy trial selection or increment again.** Zero remaining on the last admitted attempt is valid for that boot. Never turn a stale receipt into a new attempt. |
| Healthy boot | `lilac-init` reports mount and required-service readiness. Hostd checks live mountinfo, boot identity and restore UUID again. After a successful login and explicit Epoch approval, promote the running trial, publish a stable manifest, clear trial state and retire its record. Ignore late confirmations. The Lisp model checks ID and nonce only. |
| Budget exhausted on a later boot | EFI picks known-good. The initramfs reconciles the matching trial as unhealthy, restores active to known-good, clears trial and records a rollback reason. Hostd republishes stable state. Distinguish an explicit one-boot override from automatic rollback. |
| Cancel or repair | An approved cancellation retires the nonce before publishing known-good. A sync or republish may only preserve or lower the current budget. Unknown state disables trials until reconciled. |

A legacy rescue boot must use a dedicated pinned known-good entry and a
stable ledger during coexistence. Never let two selectors independently
act on one pending trial. Until the initramfs supports the new mode, use
only isolated images for EFI-managed trials.

## Recovery Environment

Give Recovery its own menu row and R hotkey. No GRUB dependency is
required. The test entry runs a separate rescue cpio with a diagnostic
PID 1. The production environment must work with a missing root disk,
an unusable desktop or a broken normal initrd.

* Pin an independently tested kernel and minimal initramfs with matching
  storage, USB, keyboard, console, FAT and Btrfs modules. Include Glish
  or Cadrlet, a small offline Epoch helper, `btrfs-progs`, mount, blkid,
  signature verification, log inspection and reboot. Avoid dependencies
  on binaries from the damaged root.
* Start on the local console with diagnostics. Disable networking, remote
  control and automatic writable mounts. Require an authorized physical
  recovery flow before a privileged shell, unlock or repair. Keep keys off
  the ESP. For an unencrypted disk, physical access remains a trust boundary.
* Identify the installation by device and filesystem identity. Inspect the
  ESP and top-level Btrfs tree read-only, including shared logs, the OS
  ledger, clone properties, sealed points and remaining budget. Show
  running, pending and fallback IDs separately.
* Preview a rollback to the verified good pair or a **new** writable clone
  from a sealed point. Require confirmation of the exact target before
  mounting writable and using the same journaled publisher as hostd.
  Preserve home, logs, ledger, previous root and all pinned generations.
  Never repair by flipping a sealed point writable or pruning in place.
* Retain a separately selectable signed recovery image and external rescue
  medium if both manifest copies are unreadable. A menu embedded in the
  damaged publication cannot be the sole recovery mechanism.

## Publication and crash consistency

The prototype reads one manifest. Deployment needs recoverable publication
on a FAT32 ESP with an independent Btrfs ledger. A rename alone cannot
make both filesystems commit atomically.

1. Under one OS update lock, validate the mounted ESP's expected PARTUUID,
   the filesystem and available bytes. Journal a new monotonic sequence,
   previous sequence and target identities on the shared ledger. Keep the
   running, known-good, pending, recovery and legacy files pinned. Refuse
   publication if there is insufficient staging space on a 512 MiB ESP.
2. Factor artifact creation out of `lilac-sync-kernel`. Select the target
   clone's exact kernel release and module tree. Stage immutable
   digest-named files under `EFI/lilac/images/`. For split EFI-stub boots,
   concatenate the microcode archives, LILAC cpio and matching modules
   archive in existing order with the required cpio alignment. Confirm
   that the selected kernel supports this loading path. Validate sizes,
   hashes, boot options and signed metadata before publication.
3. Write same-directory temporary files, fsync, close and rename each
   immutable payload. Flush the volume, reopen and verify. For a new trial,
   stage a fresh record bound to this activation before exposing its
   manifest. A nonce mismatch always suppresses an older trial. Preserve
   spent counts when updating an existing activation.
4. Publish a self-contained signed manifest envelope into the inactive
   A/B slot last, using the same write, flush, rename and verification
   sequence. Keep the other slot intact. At boot choose the highest
   complete verified sequence, with a deterministic tie rule rejecting
   conflicting equal sequences. If one slot is damaged, allow only a
   verified known-good target from the survivor. Never resurrect a trial
   from an older publication. Keep the secure rollback floor independent
   of the writable ESP.
5. Record completion in the ledger after rereading the publication.
   Following an interruption, reconcile the journal against verified
   sequences and actual counters. Resume idempotently or stay on the
   last good set. A ledger/ESP mismatch must never replenish an attempt.
   Defer collection until both slots, the running OS, protected restore
   pairs and fallback entries no longer reference the artifacts.

Test interrupted writes at every barrier, including cancellation and
confirmation. Test FAT damage, short writes, full media and loss of power
after decrement but before handoff. A lost attempt is acceptable. An
unbounded retry loop is not.

## Security and hardware

**Prototype trust boundary.** The loader, manifest, kernel and external
initrd are unsigned test inputs. Anyone able to change the ESP could
change boot policy, reset a counter or supply privileged kernel options.
The nonce prevents accidental reuse. It cannot stop replay. The prototype
has no authenticated root filesystem, disk unlock or Secure Boot policy.

**Production gate.** Use [sbsign](https://manpages.debian.org/bookworm/sbsigntool/sbsign.1.en.html)
in an isolated signer to sign the loader and each bootable PE image.
Verify signatures against the intended certificate and test firmware
trust, revocation and key rotation with disposable OVMF keys first.
Keep private keys outside images, the ESP and the source tree. Respect
[firmware image policy](https://uefi.org/specs/UEFI/2.10/32_Secure_Boot_and_Driver_Signing.html)
on every LoadImage call. Reject signature failures without attempting
a raw memory jump. Require a trusted alternative during key rotation.

For Secure Boot, prefer a signed UKI per root identity and a separate
signed recovery UKI. Embed microcode, kernel, initramfs and the complete
root-specific command line. Add a new, explicit UKI entry type and pass
no mutable external options. [systemd-stub](https://www.freedesktop.org/software/systemd/man/latest/systemd-stub.html)
ignores externally supplied options under Secure Boot with an embedded
`.cmdline`. A UKI stub is independent of the systemd-boot menu. Include
a signed manifest or equivalent authenticated allowlist so a substituted
signed application cannot inherit trust just by occupying a filename.
Reject untrusted addons. Disable command editing and unsigned split
images in this mode.

A writable ESP counter handles accidental failures only. For adversarial
replay protection, bind the minimum accepted signed sequence and trial
spend to protected platform state, with explicit authorized rollback,
wear limits and recovery after TPM or firmware replacement. Fail to
known-good if the budget cannot be trusted. A signed UKI still needs an
independent integrity policy for mutable root data.

**Other hardware.** Test slow firmware, reduced-memory machines, multiple
ESPs, serial-only consoles and physical keyboards. The prototype disables
the firmware watchdog during interaction. A stalled kernel needs a reset
before the next attempt. Qualify watchdog ownership separately. The
[Reform 2 image](../scripts/build-reform2-image.sh) uses i.MX8MQ U-Boot,
ext2 boot files, a DTB, `boot.scr` and `booti`. Keep that route intact.
A future AArch64 port needs a separate ABI and `BOOTAA64.EFI`, a compatible
EFI-stub Image, U-Boot EFI filesystem and variable support, DTB handoff,
serial input and independent power-loss testing. Share the grammar and
policy tests across architectures.

## Failure matrix

| Fault | Prototype response | Required before cutover |
| --- | --- | --- |
| ESP unavailable, malformed, oversized or missing manifest | Return an EFI error, no trial write or launch | Verify alternate slot, then independent recovery or legacy firmware entry |
| Missing, mismatched, corrupt or spent counter | Disable the trial, skip it during navigation and default to known-good | Reconcile ledger and explain reason in Epoch |
| Write, flush or readback failure | Suppress trial launch even if the write might have landed | Retain conservative budget, diagnose media |
| Missing kernel, empty or absent initrd, LoadImage failure or returning child | Charge a selected trial and try known-good once | Verify all artifacts, record precise failure, reject unauthorized fallback |
| Kernel hangs or panics after handoff | Attempt already spent, use remaining budget on reset | Qualify watchdog, crash logging and reprovisioning |
| Known-good fails or selected Recovery cannot load | Return error to firmware, no automatic shell | Offer independently bootable signed rescue media |
| Wrong PARTUUID, missing clone, mismatched modules or stale confirmation | Outside test PID 1, Lisp model rejects wrong ID or nonce | Initramfs must fail closed, hostd must check live identity and health |
| Interrupted publication or full FAT | No production publisher in prototype | Use signed A/B sequence, journal and pinning protocol above |

## Migration gates

1. **Today, isolated only.** Build the removable-path binary only under
   `bootloader/build/`. No image recipe, installer, hook, firmware boot
   order or installed entry changes. Keep the repository regression suite
   and separate prototype tests green.
2. **Shadow publication in disposable images.** Add an opt-in generator
   to install, Epoch operations and kernel sync. Compare the effective
   mount, kernel, microcode, initrd order and options to known-good
   systemd-boot installs. Retain Boot Loader Specification files for
   installer discovery. Implement the journal, secure mode, independent
   recovery image and coordinated initramfs protocol first.
3. **Parallel VM paths.** Keep systemd-boot as default and at the removable
   path. Put LILAC Boot at a separate vendor path, for example
   `EFI/lilac/lilac-bootx64.efi`. Exercise one-shot firmware selection
   with disposable variables. Repeat the real install smoke, upgrade and
   rollback with two kernel ABIs, explicit confirmation, wrong-root
   rejection, recovery repair, power cuts and Secure Boot negative tests.
   Verify both paths still recover the same known-good installation.
4. **Separate hardware approval.** Only after those gates, test a one-shot
   vendor entry on authorized hardware with verified external rescue
   media, a saved ESP and boot order, a stable OS ledger and no desktop
   trial. Leave default and removable paths alone. On failure, reset into
   the original default, cancel any trial through recovery, verify the
   running root and disable new publication.
5. **Default change requires another explicit decision.** First change
   only the vendor boot preference. Retain the original firmware entry,
   files, hook compatibility and a documented reversal through upgrades.
   Replacing the removable fallback or retiring systemd-boot is a later
   independent decision. Never remove the last tested fallback.

## Reproduce the prototype

Run from the repository root. The build uses Clang's x64 COFF target,
`lld-link`, Make, a host C compiler with static libc and SBCL. Smoke adds
Python 3, cpio, dosfstools, mtools, QEMU x86-64 and matching non-Secure-Boot
OVMF code and variable templates. It uses a readable EFI-stub kernel under
`/usr/lib/modules/*/vmlinuz` by default. Set `LILAC_TEST_KERNEL` to choose
another kernel. Set `OVMF_CODE` and `OVMF_VARS` together for other firmware
layouts. The kernel needs initramfs, EFI initrd loading, procfs, ttyS0
and guest poweroff support.

```sh
make -C bootloader -j1 test
scripts/smoke-qemu-bootloader.sh
make -j1 test
```

On workstations using the shared build guard, prefix each command with
`AGENT_MEM_MAX=2G AGENT_BUILD_JOBS=1 ~/.local/bin/agent-heavy`. The
prototype targets are intentionally separate from the main Makefile.
The generated binary is `bootloader/build/BOOTX64.EFI`. No root, mounting,
live ESP, network or firmware registration is needed.

The [smoke script](../scripts/smoke-qemu-bootloader.sh) creates a temporary
128 MiB FAT32 volume, stages the application at `EFI/BOOT/BOOTX64.EFI`
and uses [CL-generated fixtures](../bootloader/tests/stage.lisp). Each
[VM](../bootloader/tests/qemu.py) has 512 MiB RAM, one CPU, KVM if
available or TCG otherwise, and fresh writable OVMF variables. It boots
through firmware without QEMU kernel injection. Each case requires a
serial menu, the expected handoff, output from [Linux PID 1](../bootloader/tests/init.c),
clean VM exit and an exact counter read from the powered-off FAT image.
Logs stay in `bootloader/build/<case>.log`.

| Case | Expected evidence |
| --- | --- |
| trial | Countdown selects os-world-002, remaining 1 → 0, Linux sees that clone |
| fallback | Same ESP and fresh variables select os-world-001 |
| skip-exhausted | Down and Enter skip the spent trial and load the rescue cpio |
| recovery | R loads the rescue cpio with `lilac.recovery=1`, budget untouched |
| manual | Up and Enter select known-good, budget untouched |
| read-only | Write refusal prevents trial handoff and preserves the record |
| missing-kernel | Trial is charged, LoadImage fails, known-good starts in the same VM |
| confirmed | Lisp-promoted os-world-002 starts with a stale exhausted record |

Verified in QEMU/OVMF with Linux `6.18.67-1-cachyos-lts`. The small test
initramfs reads `/proc/cmdline`, identifies its archive and powers off. The
PARTUUID is synthetic. These boots prove firmware selection and real Linux
handoff. Mounting Btrfs, running LILAC services, confirming through a live
Epoch session and executing a recovery shell remain integration gates.
