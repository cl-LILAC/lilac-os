#!/usr/bin/env bash
# Exercise the removable-media path on a new FAT image. No mounts or host ESP.
set -euo pipefail
cd "$(dirname "$0")/../bootloader"
for tool in mcopy mmd mtype mkfs.fat cpio qemu-system-x86_64 python3 sbcl; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
make -j1 all build/init
kernel="${LILAC_TEST_KERNEL:-}"
if [[ -z "$kernel" ]]; then
    for candidate in /usr/lib/modules/*/vmlinuz; do
        if [[ -f "$candidate" && -r "$candidate" ]]; then kernel="$candidate"; break; fi
    done
fi
[[ -f "$kernel" && -r "$kernel" ]] || {
    echo "Set LILAC_TEST_KERNEL to a readable x86-64 Linux EFI-stub image" >&2
    exit 1
}
echo "Testing $kernel"
work="$(mktemp -d "$PWD/build/smoke.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
img="$work/esp.img"
truncate -s 128M "$img"
mkfs.fat -F 32 "$img" >/dev/null
mmd -i "$img" ::/EFI ::/EFI/BOOT ::/EFI/lilac ::/EFI/lilac/images
mcopy -i "$img" build/BOOTX64.EFI ::/EFI/BOOT/
mcopy -i "$img" "$kernel" ::/EFI/lilac/images/linux.efi
(cd "$work" && sbcl --noinform --no-sysinit --no-userinit --script ../../tests/stage.lisp)
mcopy -i "$img" "$work/boot.sexp" ::/EFI/lilac/
mkdir -p "$work/initrd/"{dev,proc}
cp build/init "$work/initrd/"
for mode in system rescue; do
    printf %s "$mode" > "$work/initrd/mode"
    (cd "$work/initrd" && printf '%s\n' dev proc mode init |
        cpio --quiet -o -H newc --owner=0:0) > "$work/$mode.img"
    mcopy -i "$img" "$work/$mode.img" ::/EFI/lilac/images/
done
python3 tests/qemu.py "$work"
