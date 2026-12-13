#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/minimal/mkosi.output/lilac-init-minimal.raw}"
CTL_SOCK="${LILAC_CTL_SOCK:-/tmp/lilac-vm-ctl.sock}"
RAM_MB="${LILAC_VM_RAM:-1024}"
CPUS="${LILAC_VM_CPUS:-2}"

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
  echo "error: qemu-system-x86_64 not found (install: sudo pacman -S mkosi qemu-base edk2-ovmf)" >&2
  exit 1
fi

if [[ ! -f "$IMAGE_RAW" ]]; then
  echo "error: image not found: $IMAGE_RAW" >&2
  echo "hint: build it first with: make -C $REPO_DIR image-minimal" >&2
  exit 1
fi

# Locate UEFI OVMF firmware across Arch and Debian paths
OVMF_CODE=""
for candidate in \
  /usr/share/edk2/x64/OVMF_CODE.4m.fd \
  /usr/share/edk2/x64/OVMF_CODE.fd \
  /usr/share/OVMF/OVMF_CODE_4M.fd \
  /usr/share/OVMF/OVMF_CODE.fd; do
  if [[ -f "$candidate" ]]; then
    OVMF_CODE="$candidate"
    break
  fi
done

if [[ -z "$OVMF_CODE" ]]; then
  echo "error: OVMF UEFI firmware not found (install: sudo pacman -S edk2-ovmf)" >&2
  exit 1
fi

KVM_ARGS=()
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  KVM_ARGS=(-enable-kvm -cpu host)
else
  echo "warn: /dev/kvm not accessible; falling back to TCG software emulation" >&2
fi

rm -f "$CTL_SOCK"

echo "================================================================"
echo " LILAC minimal PID 1 QEMU serial boot"
echo "   Image:    $IMAGE_RAW"
echo "   RAM/CPUs: ${RAM_MB}M / ${CPUS} vCPU"
echo "   ttyS0:    stdio (Ctrl-A X to force-quit QEMU)"
echo "   ttyS1:    $CTL_SOCK"
echo ""
echo " From another terminal, control PID 1 directly:"
echo "   $REPO_DIR/../lilac-init/build/cl-init --ctl $CTL_SOCK ping"
echo "   $REPO_DIR/../lilac-init/build/cl-init --ctl $CTL_SOCK list"
echo "   $REPO_DIR/../lilac-init/build/cl-init --ctl $CTL_SOCK logs"
echo "   $REPO_DIR/../lilac-init/build/cl-init --ctl $CTL_SOCK poweroff"
echo "================================================================"

exec qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m "${RAM_MB}M" \
  -smp "$CPUS" \
  -nographic \
  -device virtio-rng-pci \
  -nic user,model=virtio-net-pci \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=virtio,format=raw,file=$IMAGE_RAW" \
  -serial mon:stdio \
  -serial "unix:${CTL_SOCK},server=on,wait=off"
