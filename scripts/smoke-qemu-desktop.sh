#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/desktop/mkosi.output/lilac-desktop.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
SCREENSHOT_OUT="${LILAC_DESKTOP_SCREENSHOT:-$REPO_DIR/build/qemu-generix-boot.png}"
TIMEOUT_SECS="${LILAC_DESKTOP_TIMEOUT:-90}"
RAM_MB="${LILAC_DESKTOP_RAM:-2048}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN" >&2
  exit 1
fi
if [[ ! -f "$IMAGE_RAW" ]]; then
  echo "error: desktop image missing: $IMAGE_RAW (run: make -C $REPO_DIR image-desktop)" >&2
  exit 1
fi

TMPDIR="$(mktemp -d)"
CTL_SOCK="$TMPDIR/ctl.sock"
MON_SOCK="$TMPDIR/mon.sock"
SERIAL_LOG="$TMPDIR/serial.log"
DISK_COPY="$TMPDIR/disk.raw"
PPM_FILE="$TMPDIR/screen.ppm"
QEMU_PID=""

cleanup() {
  if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

cp --reflink=auto "$IMAGE_RAW" "$DISK_COPY"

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

if qemu-system-x86_64 -device help 2>&1 | grep -q 'name "virtio-gpu-pci"'; then
  GPU_ARGS=(-device virtio-gpu-pci,xres=1280,yres=720)
else
  GPU_ARGS=(-device bochs-display,xres=1280,yres=720)
fi

echo "[desktop-smoke] Booting QEMU desktop image (ram=${RAM_MB}M timeout=${TIMEOUT_SECS}s)..."
qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m "${RAM_MB}M" \
  -smp 2 \
  -display none \
  -vga none \
  "${GPU_ARGS[@]}" \
  -device qemu-xhci \
  -device usb-kbd \
  -device usb-tablet \
  -nic user,model=virtio-net-pci \
  -no-reboot \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=virtio,format=raw,file=$DISK_COPY" \
  -serial "file:$SERIAL_LOG" \
  -serial "unix:${CTL_SOCK},server=on,wait=off" \
  -monitor "unix:${MON_SOCK},server=on,wait=off" \
  >/dev/null 2>&1 &
QEMU_PID=$!

# 1. Wait for PID 1 ready banner
READY=0
for _ in $(seq 1 $((TIMEOUT_SECS * 5))); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    echo "[desktop-smoke] FAIL: QEMU exited prematurely. Serial tail:" >&2
    tail -n 40 "$SERIAL_LOG" >&2 || true
    exit 1
  fi
  if grep -q "LILAC cl-init PID 1 ready" "$SERIAL_LOG" 2>/dev/null && [[ -S "$CTL_SOCK" ]]; then
    READY=1
    break
  fi
  sleep 0.2
done
if [[ "$READY" -ne 1 ]]; then
  echo "[desktop-smoke] FAIL: Timed out waiting for PID 1 ready banner" >&2
  tail -n 40 "$SERIAL_LOG" >&2 || true
  exit 1
fi
echo "[desktop-smoke] PASS: PID 1 ready banner observed on ttyS0"

# 2. Wait for :SEATD, :LILAC-LOGD, and :GENERIX to reach :RUNNING (:READY-P T -> wayland-0 bound!)
GEN_OK=0
for _ in $(seq 1 $((TIMEOUT_SECS * 2))); do
  GEN_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :generix))' 2>/dev/null | tr '\n' ' ' || true)"
  if grep -q ':STATE :RUNNING' <<<"$GEN_SVC" && grep -q ':READY-P T' <<<"$GEN_SVC"; then
    GEN_OK=1
    break
  fi
  if grep -q ':STATE :FAILED' <<<"$GEN_SVC"; then
    echo "[desktop-smoke] FAIL: :GENERIX entered :FAILED state!" >&2
    echo "$GEN_SVC" >&2
    "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :generix))' >&2 || true
    "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :seatd))' >&2 || true
    exit 1
  fi
  sleep 0.5
done

if [[ "$GEN_OK" -ne 1 ]]; then
  echo "[desktop-smoke] FAIL: Timed out waiting for :GENERIX to bind /run/user/1000/wayland-0" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" list >&2 || true
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :generix))' >&2 || true
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 20 :subsystem :seatd))' >&2 || true
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 20 :subsystem :udev-trigger))' >&2 || true
  exit 1
fi
echo "[desktop-smoke] PASS: :GENERIX running on real DRM/KMS via seatd and bound /run/user/1000/wayland-0!"
echo "[desktop-smoke] generix -> $GEN_SVC"

LOGD_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :lilac-logd))' 2>/dev/null | tr '\n' ' ' || true)"
if ! grep -q ':STATE :RUNNING' <<<"$LOGD_SVC"; then
  echo "[desktop-smoke] FAIL: :LILAC-LOGD not running: $LOGD_SVC" >&2
  exit 1
fi
echo "[desktop-smoke] PASS: :LILAC-LOGD running alongside graphical desktop"

HOSTD_OK=0
for _ in $(seq 1 60); do
  HOSTD_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :lilac-hostd))' 2>/dev/null | tr '\n' ' ' || true)"
  if grep -q ':STATE :RUNNING' <<<"$HOSTD_SVC" && grep -q ':READY-P T' <<<"$HOSTD_SVC"; then
    HOSTD_OK=1
    break
  fi
  sleep 0.25
done
if [[ "$HOSTD_OK" -ne 1 ]]; then
  echo "[desktop-smoke] FAIL: :LILAC-HOSTD did not reach :RUNNING + :READY-P T!" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 30 :subsystem :lilac-hostd))' >&2 || true
  exit 1
fi
echo "[desktop-smoke] PASS: :LILAC-HOSTD running alongside graphical desktop (auto-DHCP active)"

# 3. Capture live QEMU framebuffer screenshot via monitor screendump
sleep 3
GEN_LOGS="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 15 :subsystem :generix))' 2>/dev/null || true)"
echo "[desktop-smoke] generix logs (tail):"
echo "$GEN_LOGS" | tail -n 15
if [[ -S "$MON_SOCK" ]]; then
  python3 - "$MON_SOCK" "$PPM_FILE" <<'PY' || true
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(sys.argv[1])
time.sleep(0.1)
try:
    s.recv(4096)
except Exception:
    pass
s.sendall(f"screendump {sys.argv[2]}\n".encode())
time.sleep(0.5)
try:
    s.recv(4096)
except Exception:
    pass
s.close()
PY
  if [[ -s "$PPM_FILE" ]]; then
    mkdir -p "$(dirname "$SCREENSHOT_OUT")"
    python3 - "$PPM_FILE" "$SCREENSHOT_OUT" <<'PY'
import struct, sys, zlib

with open(sys.argv[1], "rb") as f:
    data = f.read()

# Parse binary PPM (P6) header
idx = 0
tokens = []
while len(tokens) < 4:
    while idx < len(data) and data[idx] in b" \t\r\n":
        idx += 1
    if data[idx:idx+1] == b"#":
        while idx < len(data) and data[idx] != 10:
            idx += 1
        continue
    start = idx
    while idx < len(data) and data[idx] not in b" \t\r\n#":
        idx += 1
    tokens.append(data[start:idx])
# Skip single whitespace byte after maxval
idx += 1
magic, w_b, h_b, maxval_b = tokens
assert magic == b"P6", f"unexpected PPM magic: {magic!r}"
w, h, maxval = int(w_b), int(h_b), int(maxval_b)
assert maxval == 255, f"unexpected maxval: {maxval}"
rgb = data[idx:idx + w * h * 3]
assert len(rgb) == w * h * 3, f"short PPM payload: {len(rgb)} != {w*h*3}"

# Sample pixel diversity
sample_colors = set()
step = max(1, (w * h) // 20000)
for p in range(0, w * h, step):
    o = p * 3
    sample_colors.add((rgb[o], rgb[o+1], rgb[o+2]))
non_black = any(c != (0, 0, 0) for c in sample_colors)

# Encode RGB PNG with pure stdlib zlib + struct
def png_chunk(ctype, payload):
    c = ctype + payload
    return struct.pack(">I", len(payload)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)

stride = w * 3
raw = bytearray()
for y in range(h):
    raw.append(0)  # filter type 0 (None)
    raw.extend(rgb[y * stride:(y + 1) * stride])

ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
png = (
    b"\x89PNG\r\n\x1a\n"
    + png_chunk(b"IHDR", ihdr)
    + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
    + png_chunk(b"IEND", b"")
)
with open(sys.argv[2], "wb") as out:
    out.write(png)

print(f"[desktop-smoke] Screenshot saved: {sys.argv[2]} ({w}x{h}, non_black={non_black}, sampled_colors={len(sample_colors)})")
if not non_black or len(sample_colors) < 2:
    print("[desktop-smoke] WARN: Framebuffer appears blank or single-color!", file=sys.stderr)
PY
  fi
fi

# 4. Clean poweroff via ttyS1
"$CL_INIT_BIN" --ctl "$CTL_SOCK" poweroff >/dev/null
for _ in $(seq 1 50); do
  kill -0 "$QEMU_PID" 2>/dev/null || break
  sleep 0.2
done
wait "$QEMU_PID" || true
QEMU_PID=""

if grep -qi "Kernel panic" "$SERIAL_LOG"; then
  echo "[desktop-smoke] FAIL: Kernel panic detected!" >&2
  tail -n 40 "$SERIAL_LOG" >&2
  exit 1
fi
echo "[desktop-smoke] PASS: Clean graphical QEMU desktop boot & poweroff with zero kernel panics!"
