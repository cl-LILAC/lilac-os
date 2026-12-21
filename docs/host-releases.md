# Host and desktop releases in Epoch

A publisher can recommend one LILAC hardware host with an exact desktop
archive. Open **Epoch → Herbarium** and select a **Host + desktop** row.
The inspector shows both IDs. Choose the scope before downloading.

| Action | Who is affected | When it takes effect |
| --- | --- | --- |
| Update host and desktop | Everyone gets the host. Only your account gets the desktop trial. | Reboot, sign in on your current desktop, wait for confirmation, then sign out and back in. |
| Update host only | Everyone gets the host | Reboot and sign in. The desktop stays selected. |
| Pull desktop only | Your account | The download stays inactive until you request a login trial from Local. |

## Receiver prerequisites

The hardware image must have host release support, a recorded stock baseline,
the independent Btrfs generation volume, a confirmed boot root and a stable
managed login. New hardware images record stock during `make stage-hardware`.
An older install needs a one-time, locally reviewed migration of the host
tools, hardware policy and stock baseline on a new OS pair, plus a desktop
with the new Epoch actions. Check the old files against the original release
before migration. Never label an arbitrary live tree as stock.

Both release components use the existing registry index signature. A host
requires an enabled registry with pinned keys in **/etc/lilac/registries.sexp**.
A personal registry can supply a desktop but cannot establish host trust.
Allowing a publisher to register host archives with a trusted registry gives
that publisher the ability to propose root software. Review the publisher,
ID and digest before approving.

1. Resolve pending trials first. Epoch downloads as the user. Paired updates
   also pull and seal the recommended desktop without selecting it. A cancelled
   request can leave that verified download available for retry.
2. Follow [single-operation approval](epoch.md#approve-a-system-change). The
   managed compositor requests the operation. On VT12 check both digests,
   fallback and scope. Approval expires and cannot be reused. Hostd takes a
   private copy, checks the signed receipt against system pins, rechecks
   selections and stock, and applies the fixed file list to a new snapshot.
   A read-only restore point and separate boot clone appear under OS & Btrfs.
3. Reboot normally. Sign in with the approving account on the original
   desktop. The service supervisor must report running hostd, logd, D-Bus,
   seatd and udevd. The same core processes and active managed compositor
   must stay up for 20 seconds. There is no network check. Inspect **OS &
   Btrfs** or `lilac-ctl world inventory --sexp` for progress.
4. An unconfirmed host gets one boot. Reboot again to return to the previous
   good root. **Manual OS confirmation bypasses the automatic desktop step.**
   Normal OS snapshots never opt into automatic confirmation.
5. After host confirmation, a paired request schedules the pinned personal
   desktop only if policy still permits it, the account selection is unchanged
   and the sealed files verify. A failure between these two ledger writes
   leaves the host confirmed. Use Local to retry the desktop. A failed
   desktop login follows the existing [Save World](save-world.md) fallback.
   The sign-out prompt belongs to the approving login and the exact pending
   desktop trial. If the desktop stays unchanged, check the approving
   account's `:host-update` in `lilac-ctl world inventory --sexp` during
   that login for details. A client that only shows banners for pending
   trials can hide a skipped trial.

### Stock conflicts

The core payload owns `lilac-hostd`, `lilac-ctl`, `lilac-build`, `lilac-install`,
`lilac-logd`, `lilac-splash`, the two authentication helpers, the pre-upgrade
and kernel-sync scripts and their hook definitions (on `x86_64`), `services.lisp`
and `policy.sexp`. Format 2 payloads can also include authorized all-or-nothing
optional pairs such as `/usr/local/bin/glish` + `/usr/local/lib/libglish_spawn.so`.
The receiver controls the paths and modes. No hook runs during staging. Package
transactions, PID 1, kernel, firmware and EFI are separate.

Hostd compares each owned file with the installed baseline, including before
writing the new snapshot. An edit blocks the update. Epoch lists all
conflicting paths first, then shares a 3,072-character preview across them.
A minus marks stock text and a plus marks local text. Compare the full
files with `/usr/local/share/lilac/stock/` (flat basenames on v1 roots, or
`/usr/local/share/lilac/stock/files/<relpath>` on v2 roots). Binary changes
show hashes. Preserve local changes before restoring the original. Move local
services to `/etc/lilac/services.d/`. A custom stock policy requires explicit
reconciliation. Registry pins, PAM configuration, local service definitions,
home and desktop forks stay on the machine.

### Swap across boot targets

Epoch snapshots the running root **at staging time**. A service added to
`/etc/lilac/services.d/` after approval lives on the outgoing root. Booting
the pending clone or restoring an older snapshot can leave that service
behind. Keep the decision to use an existing swap file on the shared
volume when it should follow the machine across supported roots.

On hardware hosts with the `lilac-local-swap` service, an administrator can
opt in to one pre-provisioned Btrfs swap file. Check the mount, the local
storage policy and the contents of `/proc/swaps` first. Paging can put
sensitive data on disk. The tool supplies no encryption or resume setup.

* Use a dedicated root-owned Btrfs subvolume
  `/var/lib/lilac/local-swap` (0700) under the installed generation volume.
  Its `swapfile` must be a root-owned, single-link regular file (0600)
  already prepared for swap. There is no size or drive-type default.
* Run `doas lilac-ctl swap status` to compare current use with the boot
  setting. `doas lilac-ctl swap enable` asks the kernel to activate the file
  if needed. Only then does it record `boot-enabled` alongside it. The
  installer and the boot service never create or format a swap area.
* If migrating an existing service, verify both fields with `status` before
  retiring the old local drop-in on **this** root. Other snapshots retain
  their own local definitions. Avoid two independent services for one file.
* At boot, `lilac-ctl swap activate` honors only the shared opt-in. It
  exits after one attempt. A stopped service can mean success. Check
  `/proc/swaps` after reboot. Additional swap areas, zram and zswap settings
  are independent. Hosts predating this service still need their own setup.
* `doas lilac-ctl swap disable` removes only the opt-in. It leaves the
  running kernel and file alone. Reboot when convenient and check for any
  other activation mechanism before considering storage maintenance.

These are local administrator operations. No service socket, alternate
path, remote request or editable command is involved. The optional service
has no dependents and does not participate in host trial confirmation.

## Migration from v1 to v2

The original v1 hardware profile is fixed at 14 destinations on `x86_64` (10
on `aarch64`). Both the v1 archive and the saved v1 text copies use flat
basenames, reserving `bundle-manifest.sexp`. A v1-only receiver checks the
exact list, so adding new destinations directly would strand existing
receivers.

The migration uses two ordinary host releases and two boots:

1. **Boot the bridge (v1 archive, dual-format receiver).** Build and publish
   a signed `:format 1` release (`lilac-build host host-NNN OUT.tar.zst`, the
   default) with the same 14/10 paths, flat layout and v1 stock baseline. Its
   upgraded `lilac-hostd` reads, verifies and applies **both v1 and v2**
   baselines and bundles. Approve it in Epoch, reboot and let the normal
   health checks confirm it. Keep it discoverable for machines that skip
   releases.
2. **Boot v2 (`:format 2` archive).** Once the running, confirmed receiver
   supports v2, offer a separately signed and locally approved `:format 2`
   release:
   ```sh
   build/lilac-build host host-NNN build/host-NNN.tar.zst --format 2 \
     --glish-bin ../glish/build/glish --glish-shim ../glish/build/libglish_spawn.so
   ```
   The receiver verifies the existing v1 stock against its v1 baseline first,
   verifies every newly added destination is absent (stopping for review on
   an unmanaged local build, a partial pair or a symlink), stages the files
   into the new Btrfs snapshot, and writes and re-verifies the v2 baseline
   there. The previous Btrfs snapshot retains its original v1 baseline for
   rollback.

The v2 format stores payload files under `<id>/files/<relpath>` and stock
text copies under `/usr/local/share/lilac/stock/files/<relpath>` by validated
relative path. The receiver explicitly authorizes every destination, type and
mode in `lisp/host-bundle.lisp` (no wildcards such as `etc/lilac/*`). Optional
components are grouped as all-or-nothing pairs:

- **glish (`:glish`):** `/usr/local/bin/glish` and `/usr/local/lib/libglish_spawn.so`
  must either both be present or both be absent in a v2 payload and baseline.
  `lilac-build host-baseline ROOT --format 2` records both if present on a
  fresh image and rejects a partial pair.
- **PID 1 (`:init`):** `/usr/local/bin/cl-init` and
  `/usr/local/libexec/lilac-spawn` are an all-or-nothing optional group
  (`--cl-init-bin` + `--lilac-spawn-bin`, `--format 2` only). Because PID 1
  already exists on every bootable root, the first `:init`-enabled release
  passes trusted previous stock digests via `--adopt RELPATH=SHA256`; the
  receiver verifies each existing binary's owner, mode and SHA-256 against
  the signed `:adopt` list before replacing it in the new Btrfs snapshot
  (leaving the previous snapshot's PID 1, early initramfs and shared ESP
  untouched). Once adopted, `lilac-hostd` refuses to retire PID 1 binaries
  from a managed root. Rehearse PID 1 handoff and fallback in QEMU before
  enabling `:init` on a production release.

An unmanaged local file at a newly managed destination (for example a local
`/usr/local/bin/glish` installed before v2 migration) stops installation for
review before any write; remove or move the local files aside before retrying.
A previously managed file is retired during a v2 update only when it still
matches its recorded stock. Machine configuration, trust pins and local
overrides (`/etc/lilac/registries.sexp`, `/etc/lilac/services.d/`, PAM
configuration, home and desktop forks) stay outside the managed list.

## Publish a pair

Build from the LILAC OS checkout on the same target architecture. Choose
unused IDs. Publish a tested desktop first, or use an existing signed desktop
and its reviewed digest. Use the configured publisher's normal credentials.

```sh
make host-generation HOST_ID=host-012
build/lilac-build publish gen-012.tar.zst --slot desktop --id gen-012 \
  --push herbarium --no-latest
digest=$(sha256sum gen-012.tar.zst | cut -d' ' -f1)
build/lilac-build publish build/host-012.tar.zst --slot host --id host-012 \
  --desktop-id gen-012 --desktop-sha256 "$digest" --push herbarium --no-latest
lilac-ctl gen remote-list desktop --registry herbarium --sexp
```

Publishing checks the host manifest and the exact desktop in the signed
`desktop/<arch>` channel. The matching `host/<arch>` entry records the
recommendation under its signed `lilac-os` source record. Epoch joins these
entries by channel, ID and digest from one verified index. If multiple host
releases recommend that desktop, the newest is shown. Existing desktop-only
entries remain usable. The first entry in a new channel may be its default.
An existing default is preserved by `--no-latest`. Publication does not
select anything on receivers.

For an isolated integration test run `make smoke-qemu-host` with a built
hardware image, matching Generix checkout and Herbarium binary. The guest
has no network adapter. It uses a temporary registry on loopback, a real
approval console, disposable Btrfs disks and two copies of the scheduled trial.

## Coordinated multi-architecture releases

To cut a coordinated `x86_64` (desktop + hardware host) and `aarch64` (desktop)
release from pinned commits, use `scripts/lilac-release` together with
`lilac-build release`:

```sh
scripts/lilac-release init /tmp/release-018 --id gen-018 --host-id host-018 \
  --host-format 2 --glish-repo ../glish \
  --description "Generix release description" \
  --preserve-default x86_64:desktop:gen-017 \
  --preserve-default aarch64:desktop:gen-017
scripts/lilac-release build /tmp/release-018 --arch all
scripts/lilac-release audit /tmp/release-018 --arch all
scripts/lilac-release verify-workers /tmp/release-018 --arch all
scripts/lilac-release fixture /tmp/release-018
scripts/lilac-release preflight /tmp/release-018 --registry herbarium
scripts/lilac-release publish /tmp/release-018 --registry herbarium \
  --lease-file /tmp/release-018/train-leases.json --confirm-publish
scripts/lilac-release verify /tmp/release-018 --registry herbarium
```

`lilac-build release <fixture|preflight|publish|verify> --spec release-spec.sexp`
can also be invoked directly against any pure-data release spec (accepting
`--desktop-lease-id` / `--host-lease-id` or `LILAC_DESKTOP_LEASE_ID` /
`LILAC_HOST_LEASE_ID` for Herbarium release-train publish fencing; single-slot
`desktop`, `publish`, and `pkg` accept `--lease-id` or `LILAC_REGISTRY_LEASE_ID`).
It enforces clean git pins (`:DIRTY-P NIL`), exact `SHA256SUMS` and manifest
agreement, preserved channel defaults, exact host-to-desktop digest pairing,
and re-downloaded signature/byte proofs.
