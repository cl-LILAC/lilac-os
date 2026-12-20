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

The payload owns `lilac-hostd`, `lilac-ctl`, `lilac-build`, `lilac-install`,
`lilac-logd`, `lilac-splash`, the two authentication helpers, the pre-upgrade
and kernel-sync scripts and their hook definitions, `services.lisp` and
`policy.sexp`. The receiver controls the paths and modes. No hook runs during
staging. Package transactions, PID 1, kernel, firmware and EFI are separate.

Hostd compares each owned file with the installed baseline, including before
writing the new snapshot. An edit blocks the update. Epoch lists all
conflicting paths first, then shares a 3,072-character preview across them.
A minus marks stock text and a plus marks local text. Compare the full
files with `/usr/local/share/lilac/stock/`. Binary changes show hashes.
Preserve local changes before restoring the original. Move local services
to `/etc/lilac/services.d/`. A custom stock policy requires explicit
reconciliation. Registry pins, PAM configuration, local service
definitions, home and desktop forks stay on the machine.

## Future migration from v1 to v2

The current hardware profile is fixed at 14 destinations. Both the archive
and the saved text copies use unique basenames. The manifest reserves
`bundle-manifest.sexp`. A v1 receiver checks the exact list, so simply adding
a fifteenth file would strand existing receivers.

The approved migration uses two ordinary host releases and two boots. This
is a plan for a future format change. The current bootstrap stays on v1.

1. **Boot the bridge.** Publish a signed v1 release with the same 14 paths,
   flat layout and v1 stock baseline. Its new hostd must read and verify
   both v1 and v2 baselines and bundles. Approve it in Epoch, reboot and
   let the normal health checks confirm it. Keep it discoverable for
   machines that skip releases. Give it a distinct desktop recommendation
   if needed so the newest host for a shared desktop cannot hide the bridge
   in a v1 client.
2. **Boot v2.** Once the running, confirmed receiver supports v2, offer a
   separately signed and locally approved v2 release. Verify the old stock
   against its v1 baseline before migrating the new snapshot. Write and
   verify the v2 baseline there. Reboot and confirm as usual. A failed
   trial must still return to the bridge with its original baseline. Keep
   the earlier v1 rollback pair usable too.

The goal is to cover every installed component the cl-LILAC OS project
supplies. Add `/usr/local/bin/glish` and `/usr/local/lib/libglish_spawn.so`
as a matched pair, including on machines that previously omitted them.
Bring `/usr/local/bin/cl-init` and `/usr/local/libexec/lilac-spawn` under
the same model once their compatibility, PID 1 handoff and fallback have
been rehearsed together. Updating the root's PID 1 binary leaves the early
initramfs and shared ESP untouched. Kernel, firmware, EFI and pacman
maintenance still have separate recovery requirements.

Store v2 payloads and stock by validated relative path. The receiver must
explicitly authorize each destination, type and mode. Reject duplicate or
ambiguous paths, links and traversal. A new destination must be absent
unless its existing contents can be verified against a trusted previous
release. Stop for review on an unknown local build, a partial pair or an
edited file. Retire a managed file only when it still matches its recorded
stock. Keep machine configuration, trust pins and local overrides outside
the managed list. A wildcard such as `etc/lilac/*` would include them.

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
scripts/lilac-release init /tmp/release-013 --id gen-013 --host-id host-013 \
  --description "Generix release description" \
  --preserve-default x86_64:desktop:gen-004 \
  --preserve-default aarch64:desktop:gen-001
scripts/lilac-release build /tmp/release-013 --arch all
scripts/lilac-release audit /tmp/release-013 --arch all
scripts/lilac-release verify-workers /tmp/release-013 --arch all
scripts/lilac-release fixture /tmp/release-013
scripts/lilac-release preflight /tmp/release-013 --registry herbarium
scripts/lilac-release publish /tmp/release-013 --registry herbarium --confirm-publish
scripts/lilac-release verify /tmp/release-013 --registry herbarium
```

`lilac-build release <fixture|preflight|publish|verify> --spec release-spec.sexp`
can also be invoked directly against any pure-data release spec. It enforces
clean git pins (`:DIRTY-P NIL`), exact `SHA256SUMS` and manifest agreement,
preserved channel defaults, exact host-to-desktop digest pairing, and
re-downloaded signature/byte proofs.
