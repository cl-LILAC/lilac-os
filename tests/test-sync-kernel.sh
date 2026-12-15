#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SYNC_BIN="$REPO_DIR/scripts/lilac-sync-kernel"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

EFI="$TMPDIR/efi"
MODS="$TMPDIR/modules"
BOOT="$TMPDIR/boot"

mkdir -p "$EFI/loader/entries" "$EFI/lilac/6.12.0-arch1-1" "$BOOT"
printf 'old-vmlinuz' > "$EFI/lilac/6.12.0-arch1-1/vmlinuz"
printf 'old-initrd'  > "$EFI/lilac/lilac-initrd.cpio.zst"
cat > "$EFI/loader/entries/lilac.conf" <<'EOF'
title LILAC OS (z13-lilac)
version 6.12.0-arch1-1
linux /lilac/6.12.0-arch1-1/vmlinuz
initrd /lilac/lilac-initrd.cpio.zst
initrd /lilac/6.12.0-arch1-1/kernel-modules.initrd
options root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee rootfstype=btrfs rootflags=subvol=@root rw init=/usr/local/bin/cl-init console=tty0
EOF

# Mock newly upgraded kernel 7.3.8-arch1-1 with transitive modules.dep dependency
KNEW="7.3.8-arch1-1"
mkdir -p "$MODS/$KNEW/kernel/drivers/nvme/host" "$MODS/$KNEW/kernel/lib" "$MODS/$KNEW/kernel/fs/btrfs"
printf 'new-vmlinuz-bytes' > "$MODS/$KNEW/vmlinuz"
printf 'nvme-ko' > "$MODS/$KNEW/kernel/drivers/nvme/host/nvme.ko.zst"
printf 'nvme-core-ko' > "$MODS/$KNEW/kernel/drivers/nvme/host/nvme-core.ko.zst"
printf 'btrfs-ko' > "$MODS/$KNEW/kernel/fs/btrfs/btrfs.ko.zst"
printf 'crc-helper-ko' > "$MODS/$KNEW/kernel/lib/xxhash.ko.zst"
cat > "$MODS/$KNEW/modules.dep" <<'EOF'
kernel/drivers/nvme/host/nvme.ko.zst: kernel/drivers/nvme/host/nvme-core.ko.zst
kernel/drivers/nvme/host/nvme-core.ko.zst:
kernel/fs/btrfs/btrfs.ko.zst: kernel/lib/xxhash.ko.zst
kernel/lib/xxhash.ko.zst:
EOF
printf 'alias pci:v*d*sv*sd*bc01sc08i02* nvme\n' > "$MODS/$KNEW/modules.alias"
printf 'amd-ucode-bytes' > "$BOOT/amd-ucode.img"

# 1. Dry-run leaves entry untouched
"$SYNC_BIN" --efi-dir "$EFI" --modules-root "$MODS" --boot-dir "$BOOT" --dry-run >/dev/null
grep -q '^version 6\.12\.0-arch1-1$' "$EFI/loader/entries/lilac.conf"

# 2. Real sync updates kernel, microcode, modules initrd, preserves options, and backs up previous entry
"$SYNC_BIN" --efi-dir "$EFI" --modules-root "$MODS" --boot-dir "$BOOT" >/dev/null

test -f "$EFI/lilac/$KNEW/vmlinuz"
test -f "$EFI/lilac/$KNEW/kernel-modules.initrd"
test -f "$EFI/lilac/amd-ucode.img"
test -f "$EFI/loader/entries/lilac-previous.conf"

grep -q "^version $KNEW\$" "$EFI/loader/entries/lilac.conf"
grep -q "^linux /lilac/$KNEW/vmlinuz\$" "$EFI/loader/entries/lilac.conf"
grep -q '^initrd /lilac/amd-ucode\.img$' "$EFI/loader/entries/lilac.conf"
grep -q '^options root=PARTUUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee ' "$EFI/loader/entries/lilac.conf"
grep -q '\[previous\]' "$EFI/loader/entries/lilac-previous.conf"
grep -q '^version 6\.12\.0-arch1-1$' "$EFI/loader/entries/lilac-previous.conf"

# Verify microcode initrd precedes lilac-initrd.cpio.zst
UC_LINE="$(grep -n '^initrd /lilac/amd-ucode\.img$' "$EFI/loader/entries/lilac.conf" | cut -d: -f1)"
IR_LINE="$(grep -n '^initrd /lilac/lilac-initrd\.cpio\.zst$' "$EFI/loader/entries/lilac.conf" | cut -d: -f1)"
test "$UC_LINE" -lt "$IR_LINE"

# Verify cpio.zst contains nvme, btrfs, transitive dependency xxhash, and modules.dep
LIST="$(zstd -dc "$EFI/lilac/$KNEW/kernel-modules.initrd" | cpio -t --quiet)"
grep -q "usr/lib/modules/$KNEW/modules.dep" <<<"$LIST"
grep -q "usr/lib/modules/$KNEW/kernel/drivers/nvme/host/nvme.ko.zst" <<<"$LIST"
grep -q "usr/lib/modules/$KNEW/kernel/fs/btrfs/btrfs.ko.zst" <<<"$LIST"
grep -q "usr/lib/modules/$KNEW/kernel/lib/xxhash.ko.zst" <<<"$LIST"

# 3. Missing lilac.conf exits cleanly (safe inside mkosi chroot / live USB)
"$SYNC_BIN" --efi-dir "$TMPDIR/no-efi" --modules-root "$MODS" --boot-dir "$BOOT" >/dev/null

echo "[test-sync-kernel] PASS: all kernel-sync checks succeeded"
