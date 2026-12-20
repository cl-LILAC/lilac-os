# Operating Generix Epoch

Epoch is the desktop application for [Save World](save-world.md), Herbarium,
service slots, Btrfs roots and private replicas. Workbench can send a LIVE
definition for review. Service Manager can open the relevant slot. Neither
window needs to stay open for a session job or a desktop trial to finish.

| Selection | Owner | Effect |
| --- | --- | --- |
| Running desktop | The signed-in session | Current Lisp code, including transient edits |
| Next login | Personal World ledger in hostd | Desktop used at the next login |
| Running OS | Currently mounted root | Files and packages in use by everyone |
| Next boot | OS generation provider | OS clone selected on the next boot |

Use the desktop account to inspect all four. The inventory command also
reports available forks, separate mounts, measured subvolume properties,
approval capabilities and the account's private exchange.

```sh
lilac-ctl world status
lilac-ctl world inventory --sexp
lilac-ctl world verify gen-007
lilac-ctl world epoch gen-007
```

The OS link of a desktop is optional. It can match, be absent, be
untracked, refer to a missing restore point or have a different restore
identity. A matching link records the sealed base of the running root.
Later changes to the writable boot clone require a new capture.

See [Host and desktop releases](host-releases.md) to update the hardware
host and desktop together or independently from Herbarium.

## Install the host support

Build the matching LILAC OS executables with `make build-bins`. New images
stage the binaries and stock policy. On an existing installation, stage a
new OS pair from the running root before changing software. Update its
writable clone, keep the current known-good clone and preserve local rules
when merging the packaged policy. Upgrade the host before trying the new
desktop. Confirm the new OS only after verifying a working login and the
four selections.

| Component | Installed location or purpose |
| --- | --- |
| `lilac-hostd`, `lilac-ctl` and `lilac-build` | `/usr/local/bin/` |
| `lilac-approve` and `lilac-auth` | Root-owned mode 0755 in `/usr/local/libexec/`. Both run without setuid. |
| Host policy | `/etc/lilac/policy.sexp` in each image profile |
| VT 12 and the existing PAM service | Local approval console. Reserve the VT from gettys and other sessions. |
| `diffutils` | Compare desktop files in Epoch |
| `age`, OpenSSH, Btrfs tools, ACL tools, `unshare` and Zstandard | Private replica setup and transport |

A desktop-only upgrade can still read the old World ledger. An old host
cannot provide measured storage, private replication or OS approval. A
directory-backed desktop works without OS snapshots. The ext4 live medium
cannot exercise the installed Btrfs workflow.

## Share saved code through Herbarium

For a development checkout select **Transfer → Send desktop → Development
checkout**. Set the Generix and LILAC OS paths, a new ID and the registry
and channel. Build native dependencies first. A saved child can instead use
its retained archive. A signed release already in the registry needs only
its reference. Inspect any private data in the sources and journal before
publishing. This operation runs as the user and needs a publisher token
for the chosen registry. The UI asks the registry to keep its existing
default and verifies the new signed entry.

```sh
lilac-ctl world publish local-008 --registry herbarium --channel local/desktop --no-latest
```

On the receiver, compare the ID, architecture and digest, then pull and
verify. Only a subsequent trial changes a login. Use the SHA-256 from
the reviewed signed entry. Never substitute the current channel default.

```sh
lilac-ctl world pull --registry herbarium --channel local/desktop --id local-008 --sha256 "$digest"
lilac-ctl world verify local-008
lilac-ctl world trial local-008
```

This transfers the saved executable, sources, toolchain, shims, recorded
definitions and assets. The operating system, account files and local
plugins remain on the receiving machine. See [Save World](save-world.md)
for archive retention and recovery.

## Approve a system change

Epoch requests one specific operation. In stock policy, seat users can
manage personal desktops and wheel users can request system changes.
The host binds approval to the managed compositor PID and UID, the active
session, exact operation, arguments and observed selections. It checks
policy and targets again after authentication. No request accepts a shell
command, a root path, arbitrary environment variables or a caller-supplied
account.

1. Review the target and effect in Epoch. Select **Request OS approval**.
2. Switch with **Ctrl+Alt+F12**. Verify the LILAC console, account, request
   code, target and action. Stop if any of them differ. Enter the password
   only on the OS console. **Esc** cancels and **Ctrl+U** clears the line.
3. Confirm once with **Enter**. The helper uses PAM and returns a decision
   to the host daemon. It never gives the desktop a password or reusable
   ticket. The request expires after 90 seconds. A changed target, revoked
   access or locked session invalidates approval.
4. Check the outcome in **Activity**. If the connection breaks, inspect
   the inventory before repeating an operation. The client retries status
   queries with the same request ID.

The compositor still mediates the keyboard shortcut. The separate Linux
console keeps credentials out of the application, but cannot defend against
a compromised kernel, input stack or a fake screen drawn before the switch.
Use a trusted administrative session if the desktop might be hostile.
See [Linux virtual terminals](https://man7.org/linux/man-pages/man2/ioctl_vt.2.html)
and the [hostd wire protocol](hostd-protocol.md).

## Restore or try an OS

**OS & Btrfs** displays the boot clone and immutable point separately. To
restore an earlier state, select its point and create a **new** clone with
a fresh ID. To keep later edits on a clone, select that clone explicitly.
Try the new boot target once. Reboot, check the root and login, then keep
the running OS in Epoch. A pending OS trial and a new desktop trial should
never be scheduled together. Return to the known-good choice if the OS
is unsatisfactory.

**Remove unused pair** deletes both the writable clone and its sealed
restore point. The guard checks system and personal desktops, including
other accounts, without showing their names. Running, selected, trial,
known-good, pinned, unpaired and linked roots cannot be removed by Epoch.
An old reference with no comparable identity is treated conservatively.
Housekeeping through administrative CLI commands has its own rules.

## Replicate a specific system privately

A raw OS root can contain machine secrets and privileged programs. Pair
only administrators you trust to provide and receive a complete operating
system. A valid signature identifies a peer. It cannot prove the root is
safe to run. Read the [Btrfs receive precautions](https://btrfs.readthedocs.io/en/latest/btrfs-receive.html)
before pairing. Never upload a root stream or a replica to Herbarium.

### Pair once per installation

Both machines need a Btrfs root with independent `/home` and
`/var/lib/lilac` subvolumes on that filesystem. As administrator on each
machine, use its own short name and the intended local user's numeric UID.

```sh
lilac-ctl replica init machine-a
lilac-ctl replica exchange 1000
```

Exchange **only** the public `.peer` cards at
`/var/lib/lilac/replicas/<name>.peer`. Check each SHA-256 independently
on the original console. Treat the private `identity/` directory as
sensitive. On machine A trust B's public card, then reverse the roles.

```sh
lilac-ctl replica trust /media/private/machine-b.peer "$independently_verified_sha256"
lilac-ctl replica list
```

Names and identities are not overwritten. Verify the local UID with
`id -u USER`, since it can differ between machines. The exchange directory
is `/var/lib/lilac/replicas/exchange/<uid>`.

### Capture and receive

Private export reads the original archive in the account’s standard
`~/.local/share/lilac/bundles/` directory or the host's sealed replica
store. A custom `XDG_DATA_HOME` still works for user publication. If it
points elsewhere, copy the unchanged digest-named archive into the standard
directory for private export. Refresh Epoch to check availability. Hostd
checks the actual bytes before encryption.

1. In **Transfer → Replicate system**, choose a desktop with a retained
   archive, a pinned peer and either the current OS root or an existing
   read-only point. Capturing an old point excludes edits made after its
   creation. The desktop archive must match its recorded SHA-256.
2. Leave home off for the normal case. Selecting it includes **every**
   home directory on that subvolume in a separate snapshot. Pause writers
   first. The two captures can have different timestamps. Btrfs snapshots
   [exclude nested subvolumes](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html).
   Other generations, EFI, separately mounted logs and the replica store
   stay separate. Files within the root, including logs stored there,
   travel with it.
3. Approve the export. Transfer the single encrypted `.epoch` from
   `outbox/` to the recipient's `inbox/` as that user. Use a temporary
   filename until copying finishes. The inbox requires a user-owned regular
   file. Leave enough space on both sides for temporary compressed streams,
   encrypted files and received subvolumes. No daemon sends the file across
   the network.
4. On the receiver refresh Epoch, select the file and expected sender and
   approve **Receive**. The received copy stays sealed under the root-owned
   `/var/lib/lilac/replicas/store/`. Nothing is selected. An included home
   is archived separately and is never applied to the receiver's home.
5. **Prepare recovery clone** checks architecture, running kernel release,
   kernel module directory, boot services and desktop ABI. Different
   hardware can still require different firmware, drivers and boot files.
   The received system remains available as an archive if checks fail.
   The adapted clone keeps local mounts, login databases, machine ID,
   hostname, SSH configuration, network and LILAC settings. Preparation
   reuses an intact matching desktop or installs the supplied archive into
   the user's protected generation store. A conflicting ID stops the
   operation. If preparation fails after creating a pair, inspect the
   inactive pair before retrying.
6. Try the OS, confirm a good boot and only then schedule the matching
   desktop trial. A session starts fresh. Open processes, sockets, GPU
   resources and Wayland clients are outside the saved state.

### Transfer format and trust boundary

Version 1 uses full [Btrfs send streams](https://btrfs.readthedocs.io/en/latest/btrfs-send.html).
It rejects parent-dependent manifests. The exact manifest is signed with
the pinned Ed25519 key under `lilac-private-replica-v1`. It records the
sender, recipient, source, timestamps, identity, exclusions, sizes and
digests for each part. [age](https://github.com/FiloSottile/age) encrypts
the whole package to one peer. The worker authenticates the manifest,
checks the recipient, framing and **every** digest before invoking
`btrfs receive`. The receiver runs in a private mount namespace, chrooted
into a fresh root-only staging directory. Only a complete read-only result
is promoted into the store. A stored root and a locally adapted boot clone
are different objects. This is a filesystem-level transfer, not a disk
image or a complete backup of every volume.

## Disposable verification

`make test` covers host policy, approvals, references, malformed deliveries
and recovery. With `age` and `age-keygen` available, `make test-replica`
runs real local cryptographic round trips. `LILAC_TEST_AGE_DIR` can point
at a directory containing both tools.

Build the Generix shims and Herbarium daemon first. Then run the integrated
smoke test with an existing hardware raw image. Optional `AGE_DIR` supplies
the two binaries when testing an older image.

```sh
make -j1 smoke-qemu-epoch WORLD_LIVE_IMAGE=/path/to/lilac-hardware.raw \
  HERBARIUM_BIN=../herbarium/build/herbariumd
```

The harness uses a read-only source image, private sparse test disks,
headless Generix, a loopback registry, temporary peer keys and an ephemeral
guest password entered through QEMU's emulated keyboard. It checks both
a fresh root without home and an older sealed point with a separate home
capture. The receiver keeps its mounted home in both cases. The clone phase
boots the chosen root explicitly so the test can inspect the host and
desktop before confirmation. It does not exercise physical firmware or a
hardware keyboard.
