#!/bin/bash
# Exercise the exact USB artifact with a private root and ESP.
set -euo pipefail
cd "$(dirname "$0")/.."
source build/z13-wifi.sh

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
esp=$tmp/esp
entry=$esp/loader/entries/lilac.conf
trial=$esp/loader/entries/lilac-wifi.conf
fallback=$esp/loader/entries/lilac-before-wifi.conf
bootpath=/lilac/wifi-recovery
payload=$esp$bootpath
state=$tmp/backup
modules=$tmp/modules
helper=$tmp/installed
ledger=$tmp/os-generations
root=/@snapshots/os-epoch-008
rootid=test-root
espid=test-esp
k=7.3.8-arch1-1
dir=$modules/$k

# Run failure cases with errexit enabled inside the subshell.
reject() {
    local rc
    set +e
    (set -e; "$@") > "$tmp/refusal" 2>&1
    rc=$?
    set -e
    if [[ $rc == 0 ]] || ! grep -q '^Stopped\.' "$tmp/refusal"; then
        cat "$tmp/refusal" >&2
        echo "Expected a refusal for $*" >&2
        exit 1
    fi
}

mkdir -p "$esp/loader/entries" "$esp/lilac/older" "$dir/kernel/drivers/nvme/host" "$ledger/os-epoch-008"
echo '(:slot :os :active "os-epoch-008" :trial nil)' > "$ledger/state.sexp"
printf '(:ID "os-epoch-008" :SUBVOL\n "@snapshots/os-epoch-008")\n' > "$ledger/os-epoch-008/generation.sexp"
check_selection "$ledger"
root=/@root reject check_selection "$ledger"
echo '(:ACTIVE "os-epoch-008" :TRIAL "os-epoch-008")' > "$ledger/state.sexp"
reject check_selection "$ledger"

for file in modules.dep.bin modules.alias modules.alias.bin vmlinuz; do echo data > "$dir/$file"; done
printf 'kernel/fs/btrfs/btrfs.ko\nkernel/fs/fat/vfat.ko\n' > "$dir/modules.builtin"
echo kernel/drivers/nvme/host/nvme.ko.zst: > "$dir/modules.dep"
echo nvme > "$dir/kernel/drivers/nvme/host/nvme.ko.zst"
choose_kernel
mkdir "$modules/other"
echo kernel > "$modules/other/vmlinuz"
reject choose_kernel
rm "$modules/other/vmlinuz"
emit_helper > "$tmp/helper"
cmp scripts/lilac-sync-kernel "$tmp/helper"
cp "$tmp/helper" "$helper"
for file in amd-ucode.img lilac-initrd.cpio.zst older/kernel-modules.initrd older/vmlinuz; do
    echo original > "$esp/lilac/$file"
done
cat > "$entry" <<'EOF'
title LILAC OS (z13-lilac)
version older
linux /lilac/older/vmlinuz
initrd /lilac/amd-ucode.img
initrd /lilac/lilac-initrd.cpio.zst
initrd /lilac/older/kernel-modules.initrd
options root=PARTUUID=test-root rootflags=subvol=@root rw
EOF
echo previous > "$esp/loader/entries/lilac-previous.conf"
sha256sum "$helper" "$entry" "$esp"/lilac/older/* "$esp/loader/entries/lilac-previous.conf" > "$tmp/baseline"
echo custom > "$helper"
reject stage
cp "$tmp/helper" "$helper"
cp "$entry" "$tmp/safe"
echo 'initrd /unknown' >> "$entry"
reject stage
cp "$tmp/safe" "$entry"
[[ ! -e $trial && ! -e $state && ! -e $payload ]]
stage
undo
[[ ! -e $trial && ! -e $state && ! -e $payload ]]
sha256sum --quiet -c "$tmp/baseline"
stage
sha256sum --quiet -c "$tmp/baseline"
grep -Fxq "version $k" "$trial"
grep -Fxq 'initrd /lilac/amd-ucode.img' "$trial"
grep -Fq 'rootflags=subvol=@root rw lilac.wifi_trial=' "$trial"
reject stage
reject confirm
echo broken >> "$payload/vmlinuz"
reject verify_state
cp "$dir/vmlinuz" "$payload/vmlinuz"
reject_if_tampered() {
    cp "$1" "$tmp/saved"
    echo altered >> "$1"
    reject undo
    cp "$tmp/saved" "$1"
}
reject_if_tampered "$entry"
reject_if_tampered "$esp/lilac/amd-ucode.img"
reject_if_tampered "$helper"

# Supply a simulated successful boot for the confirmation gate.
uname() { echo "$k"; }
cat() {
    if [[ ${1:-} == /proc/cmdline ]]; then echo "lilac.wifi_trial=$(<"$state/token")"
    else command cat "$@"; fi
}
iw() { echo 'type managed'; }
confirm
grep -Fxq "linux $bootpath/vmlinuz" "$entry"
if grep -q 'lilac.wifi_trial' "$entry"; then exit 1; fi
[[ -s $fallback && ! -e $trial ]]
undo
sha256sum --quiet -c "$tmp/baseline"
[[ ! -e $payload && ! -e $fallback && ! -e $state ]]
echo '[test-z13-wifi] PASS'
