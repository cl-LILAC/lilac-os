# Save World

Use a LILAC desktop with a source-complete generation and matching versions of
`lilac-hostd` and `lilac-ctl`. Log in as the desktop user. The commands below
operate on that user's selection. On an existing installation, update the host
tools, policy and desktop together. Upgrading only the desktop leaves the old
host daemon unable to fork or save it.

## Try a change

Open [Generix Epoch](epoch.md) from the desktop menu. Choose **Fork World** and reopen the source buffer.
Use **M-.** to visit the definition of `generix.protocol:format-key-chord`.
Add `(#xFFBE "F1")` to its keysym case and save the file. Press
**Super+Shift+R**. Evaluating `(generix.protocol:format-key-chord 0 #xffbe)`
should now return `"F1"` in the live desktop.

For an interactive definition, evaluate one `DEFUN` or `DEFMACRO` in the
Workbench REPL or Editor LIVE target. Choose **EPOCH**, check the code and
package, then **Record** before evaluating another definition. This appends
the source to `.lilac/changes.lisp`. Review the journal before sharing it.
Other evaluations are transient. Use ordinary source files for larger edits.

Choose **Save World** to build a child from the saved files. This leaves the
current session and the next login unchanged. Review **Try at next login** and choose **Schedule trial**. Log
out and back in. The new desktop starts fresh. Choose **Confirm running trial**
after its first frame or let the stability timer confirm it. **Return at next login**
selects a previous desktop for the next login.

## Terminal workflow

```sh
lilac-ctl world status
lilac-ctl world list
lilac-ctl world fork
# Edit and save files in the printed directory.
lilac-ctl world save --description "Show F1 in keyboard shortcuts"
```

The last command prints the new ID. If it printed `gen-011`, run

```sh
lilac-ctl world verify gen-011
lilac-ctl world epoch gen-011
lilac-ctl world trial gen-011
# Log out and back in.
lilac-ctl world status
```

- `world fork --id BASE` resumes a specific working copy. Repeating the
  command preserves edits. `world save --base BASE --id CHILD` names both
  generations explicitly. The child ID must be unused.
- `world confirm` promotes a ready personal trial early. Hostd checks the
  process and session that sent readiness. A launch failure, timeout or early
  crash counts against the selected trial. Two failures by default mark it
  unhealthy and select the known-good generation. Autologin attempts recovery
  automatically. With a greeter, log in again.
- `world rollback` cancels a pending trial or selects the previous known-good
  desktop. `world rollback ID` selects a specific intact, compatible recovery
  target. Retry an unhealthy generation through `world trial ID`.
- `world discard --id BASE --yes` sets aside the fork under the recovery path
  it prints. It keeps the files and removes the discovery link. Start a new
  fork or copy back selected edits from that path.
- Append `--sexp` to any command for structured output.

## What survives

| Item | Where it lives |
| --- | --- |
| Installed system generation | `/var/lib/lilac/generations/desktop/<id>` |
| Personal generation and selection | `/var/lib/lilac/generations/desktop/~users/<uid>/` |
| Writable fork | `/var/lib/lilac/worlds/<uid>/<base>` |
| Link used by the editor | `$XDG_DATA_HOME/lilac/worlds/<base>` |
| Exact archive retained for publishing | `$XDG_DATA_HOME/lilac/bundles/<sha256>.tar.zst` |

The data directory defaults to `~/.local/share`. On Btrfs, installed
generations are read-only subvolumes. Fork creates a writable snapshot.
Save freezes the working copy and runs the bundled compiler as the desktop
user. The child contains the matching files and a newly dumped executable.
A failed build keeps the current selection and editable files. Other
filesystems use protected directories and checked copies. Older generations
can lack source or a toolchain. Start from a source-complete bundle if the
builder reports missing inputs.

Reload applies saved edits in build order. Removing a definition or changing
a macro can require a clean build to update callers. Loading Lisp can have
side effects before an error. A fresh login starts with the installed code
even when a fork exists. The ordered journal runs after ordinary source during
a build. Remove old overrides that would supersede new source.

Home, handwritten `config.lisp`, generated `settings.lisp` and personal
plugins are independent. Windows, sockets, threads, unsaved buffers and
arbitrary heap values are outside the archive. SANDBOX uses a separate
process with the user's permissions. Run trusted Lisp only.

## Pull, verify and publish

With a configured registry named `lab`, use an explicit channel and an
unused ID. Pull verifies and installs a candidate. Trial is a separate step.

```sh
lilac-ctl world pull --registry lab --channel desktop/x86_64 --id gen-010
lilac-ctl world verify gen-010
lilac-ctl world trial gen-010
```

An optional `--sha256` pins the reviewed archive. A system registry key
produces `verified`. A signature checked against a personal registry key
produces `user-verified`. A local save is `local`, an installer seed is
`image`, and a direct install without a receipt is `unsigned`. Local edits
never inherit a parent's signature. The [hostd protocol](hostd-protocol.md)
describes the checks and the separation of system and personal installs.

`world verify` checks the installed files, modes and link targets against
the recorded tree digest. It reports `intact`, `modified` or `untracked`
and exits nonzero for the last two. Legacy descriptors can lack a digest.
Hostd checks tracked content again before login, selection and forking.
The digest excludes timestamps, numeric ownership and the host-generated
descriptor. It detects drift and assumes that hostd and its metadata remain
trusted.

Before publishing, review the entire tree, including the journal, assets and
paths. Keep credentials outside the fork. To publish the exact saved archive
to a personal Herbarium channel with a scoped token, run

```sh
lilac-ctl world publish gen-011 --registry lab --channel local/lab
```

Other writable registry types require `--signing-key FILE`. Publication
checks the installed digest, retained archive and signed receipt. The
destination channel must be explicit. Deleting the cached archive prevents
republication from those exact bytes.

## OS restore points and epochs

`world epoch ID` shows the parent, bundle and tree digests, origin, ABI and
OS lineage. A matching name and restore identity link a desktop to a local
OS restore point. This identifies the base of the running OS. Changes made
to the writable root since that point need their own OS snapshot. Saving
a desktop never snapshots home or switches the boot target.

The installer records `@root` as the boot target for `os-001` and
`@snapshots/os-001` as its read-only baseline. Later `os create` calls
make a read-only `@restore-points/<id>` and a separate writable
`@snapshots/<id>` for boot. An OS deletion removes both when eligible.
An epoch is a reference, so retain any required OS points. A pruned point,
an old descriptor without an identity or an unrelated machine's `os-001`
cannot establish a match.

To restore a pristine point, verify `Restore point matched` and use the exact
path shown. For example, an administrator can create and select a new boot
clone of the installer baseline with

```sh
lilac-ctl os create os-recovered --source @snapshots/os-001
lilac-ctl os activate os-recovered
```

Reboot deliberately. Check the running OS and desktop compatibility before
confirming the OS trial with `lilac-ctl os confirm`. The desktop selection
can be rolled back independently. Live ext4 media have no Btrfs OS snapshots.

## Verification

See [Desktop runtime](world-runtime.md) for building and testing a real
executable. To test an installed system, supply a hardware raw image, matching
source checkouts, QEMU, mtools, util-linux and e2fsprogs. From `lilac-os` run

```sh
make -j1 smoke-qemu-world WORLD_LIVE_IMAGE=/path/to/lilac-hardware.raw \
  HERBARIUM_BIN=../herbarium/build/herbariumd
```

The harness opens the live image with copy-on-write enabled, installs to a
private sparse disk, and boots a serial shell with no network adapter. It
exercises the Btrfs installer, a loopback registry, a headless compositor,
live reload, Save World in Epoch, a cold boot, rollback and a crashing trial.
Omit `HERBARIUM_BIN` to use a signed directory registry instead. The harness
uses a direct kernel boot and starts hostd itself. Firmware, physical displays
and a normal PID 1 boot are separate tests.
