#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/desktop/mkosi.output/lilac-desktop.raw}"
CTL_SOCK="${LILAC_DESKTOP_CTL_SOCK:-/tmp/lilac-desktop-ctl.sock}"
MON_SOCK="${LILAC_DESKTOP_MON_SOCK:-/tmp/lilac-desktop-mon.sock}"
RAM_MB="${LILAC_DESKTOP_RAM:-2048}"
CPUS="${LILAC_DESKTOP_CPUS:-2}"

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
  echo "error: qemu-system-x86_64 not found" >&2
  exit 1
fi
if [[ ! -f "$IMAGE_RAW" ]]; then
  echo "error: image not found: $IMAGE_RAW (run: make -C $REPO_DIR image-desktop)" >&2
  exit 1
fi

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
  echo "error: OVMF UEFI firmware not found" >&2
  exit 1
fi

KVM_ARGS=()
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  KVM_ARGS=(-enable-kvm -cpu host)
fi

# Prefer virtio-gpu-pci if installed (qemu-desktop), else bochs-display (works in qemu-base)
if qemu-system-x86_64 -device help 2>&1 | grep -q 'name "virtio-gpu-pci"'; then
  GPU_ARGS=(-device virtio-gpu-pci,xres=1280,yres=720)
  GPU_LABEL="virtio-gpu-pci (1280x720)"
else
  GPU_ARGS=(-device bochs-display,xres=1280,yres=720)
  GPU_LABEL="bochs-display (1280x720; install qemu-desktop for virtio-gpu + GTK window)"
fi

# Prefer GTK or SDL display if available, else headless with monitor socket for screendump
DISPLAY_HELP="$(qemu-system-x86_64 -display help 2>&1 || true)"
if grep -qw gtk <<<"$DISPLAY_HELP"; then
  DISP_ARGS=(-display gtk,gl=off)
  DISP_LABEL="gtk"
elif grep -qw sdl <<<"$DISPLAY_HELP"; then
  DISP_ARGS=(-display sdl,gl=off)
  DISP_LABEL="sdl"
else
  DISP_ARGS=(-display none)
  DISP_LABEL="none (headless; use monitor screendump on $MON_SOCK)"
fi

rm -f "$CTL_SOCK" "$MON_SOCK"

echo "================================================================"
echo " LILAC Graphical Desktop QEMU Boot (Phase 4A)"
echo "   Image:    $IMAGE_RAW"
echo "   GPU:      $GPU_LABEL"
echo "   Display:  $DISP_LABEL"
echo "   ttyS0:    stdio (Ctrl-A X to force-quit QEMU)"
echo "   ttyS1:    $CTL_SOCK (cl-init --ctl $CTL_SOCK list | poweroff)"
echo "   monitor:  $MON_SOCK"
echo "   GTK tip:  Ctrl+Alt+G grabs/releases Super keys for Generix"
echo "================================================================"

exec qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m "${RAM_MB}M" \
  -smp "$CPUS" \
  "${DISP_ARGS[@]}" \
  -vga none \
  "${GPU_ARGS[@]}" \
  -device qemu-xhci \
  -device usb-kbd \
  -device usb-tablet \
  -device virtio-rng-pci \
  -nic user,model=virtio-net-pci \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=virtio,format=raw,file=$IMAGE_RAW" \
  -serial mon:stdio \
  -serial "unix:${CTL_SOCK},server=on,wait=off" \
  -monitor "unix:${MON_SOCK},server=on,wait=off"
