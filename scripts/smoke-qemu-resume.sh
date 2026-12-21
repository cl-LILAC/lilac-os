#!/usr/bin/env bash
# Boot the real cl-init initrd with a throwaway x86-64 Btrfs root and
# Linux swap partition. No KVM, root privileges, mounts or host devices.
# Usage: scripts/smoke-qemu-resume.sh /usr/lib/modules/KERNEL-RELEASE
# The directory must include vmlinuz and modules.dep. Requires a built
# lilac-init (CL_INIT_DIR), btrfs-progs with --subvol, cpio and zstd.
set -euo pipefail
cd "$(dirname "$0")/.."
kernel=$(realpath "${1:?supply kernel module directory}")
release=$(basename "$kernel")
[[ -s "$kernel/vmlinuz" && -f "$kernel/modules.dep" ]]
tmp=$(mktemp -d)
tmp=$(realpath "$tmp")
vm=
stop_guest() {
    if [[ -n $vm ]]; then
        kill "$vm" 2>/dev/null || :
        wait "$vm" 2>/dev/null || :
        vm=
    fi
}
trap 'stop_guest; rm -rf -- "$tmp"' EXIT
root="$tmp/fs/@root"
modules="$tmp/extra/usr/lib/modules/$release"
mkdir -p "$root"/{proc,sys,dev,run} "$modules"
cc -O2 -static -Wall -Wextra -Werror -o "$root/check" tests/test-resume-guest.c
scripts/build-initrd.sh "$tmp/initrd.zst"
# Include the dependency closure of the boot devices and filesystem.
awk '
  function add(path,    parts, i, n) {
      if (seen[path]++) return
      print path
      n = split(deps[path], parts, " ")
      for (i=1; i<=n; i++) add(parts[i])
  }
  { path=$1; sub(/:$/, "", path); $1=""; deps[path]=$0 }
  END { for (p in deps) if (p ~ /\/(virtio_pci|virtio_blk|btrfs)\.ko(\.zst)?$/) add(p) }
' "$kernel/modules.dep" > "$tmp/files"
while read -r file; do install -Dm644 "$kernel/$file" "$modules/$file"; done < "$tmp/files"
cp "$kernel/modules.dep" "$modules/"
(cd "$tmp/extra"; find usr -print0 | cpio -o --null -H newc --owner=0:0 --quiet | zstd -T1 -q) >> "$tmp/initrd.zst"
# sfdisk and mkswap operate solely on new regular files in the private dir.
guid=01234567-89ab-4cde-8f01-23456789abcd
truncate -s 194M "$tmp/disk"
sfdisk --quiet --no-reread "$tmp/disk" <<PARTS
label: gpt
start=2048, size=327680, type=linux
start=329728, size=65536, type=swap, uuid=$guid
PARTS
truncate -s 160M "$tmp/root"
mkfs.btrfs -q --rootdir "$tmp/fs" --subvol rw:@root "$tmp/root"
truncate -s 32M "$tmp/swap"
chmod 600 "$tmp/swap"
mkswap "$tmp/swap"
dd if="$tmp/root" of="$tmp/disk" bs=1M seek=1 conv=notrunc,sparse status=none
dd if="$tmp/swap" of="$tmp/disk" bs=1M seek=161 conv=notrunc,sparse status=none

boot() {
    local label=$1 expect=$2 args=$3 log="$tmp/$1.log"
    qemu-system-x86_64 -accel tcg -cpu max -m 512M -smp 1 -no-reboot \
        -nodefaults -display none -serial stdio -nic none -monitor none \
        -drive "file=$tmp/disk,format=raw,if=virtio,snapshot=on" \
        -kernel "$kernel/vmlinuz" -initrd "$tmp/initrd.zst" \
        -append "console=ttyS0 quiet root=/dev/vda1 rootfstype=btrfs rootflags=subvol=@root rw lilac.real_init=/check $args" \
        > "$log" 2>&1 </dev/null &
    vm=$!
    for ((i=0; i<450; i++)); do
        if grep -Eq 'RESUME-TEST|initrd recovery active|Kernel panic' "$log" || ! kill -0 "$vm" 2>/dev/null; then break; fi
        sleep 0.1
    done
    stop_guest
    cat "$log"
    grep -Fq "$expect" "$log"
    if [[ $label == conflict || $label == damaged ]]; then
        grep -Fq 'initrd recovery active' "$log"
        if grep -Eq 'Mounting root|btrfs-top|Switching root|RESUME-TEST' "$log"; then return 1; fi
    fi
    echo "[PASS] QEMU resume partition $label"
}
boot disabled 'RESUME-TEST PASS disabled' ''
boot enabled 'RESUME-TEST PASS enabled' "lilac.resume=PARTUUID=$guid"
boot conflict 'Expected only lilac.resume=PARTUUID=' "lilac.resume=PARTUUID=$guid noresume"
# Damage only the disposable partition signature. A missing header must
# stop boot, even when the device number and GPT type are valid.
printf 'BAD-HEADER' | dd of="$tmp/disk" bs=1 seek=$((161*1024*1024+4096-10)) conv=notrunc status=none
boot damaged 'Unrecognized swap header' "lilac.resume=PARTUUID=$guid"
