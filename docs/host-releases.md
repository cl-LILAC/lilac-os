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

### Stock conflicts

The payload owns `lilac-hostd`, `lilac-ctl`, `lilac-build`, `lilac-install`,
`lilac-logd`, `lilac-splash`, the two authentication helpers, the pre-upgrade
and kernel-sync scripts and their hook definitions, `services.lisp` and
`policy.sexp`. The receiver controls the paths and modes. No hook runs during
staging. Package transactions, PID 1, kernel, firmware and EFI are separate.

Hostd compares each owned file with the installed baseline, including before
writing the new snapshot. An edit blocks the update. Review the bounded diff
in Epoch and compare with the full text under `/usr/local/share/lilac/stock/`.
Binary changes show hashes. Restore the original after preserving local
changes. Move local services to `/etc/lilac/services.d/`. A custom stock
policy requires explicit reconciliation. Registry pins, PAM configuration,
local service definitions, home and desktop forks stay on the machine.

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
