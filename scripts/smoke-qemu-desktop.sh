#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/desktop/mkosi.output/lilac-desktop.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
SCREENSHOT_OUT="${LILAC_DESKTOP_SCREENSHOT:-$REPO_DIR/build/qemu-generix-boot.png}"
GREETER_SCREENSHOT_OUT="${LILAC_GREETER_SCREENSHOT:-$REPO_DIR/build/qemu-greeter.png}"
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
  -device virtio-rng-pci \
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

# 2. Wait for :LILAC-LOGD, :LILAC-HOSTD, :SEATD, and :GREETER to come up
for svc in lilac-logd lilac-hostd seatd greeter; do
  SVC_OK=0
  for _ in $(seq 1 120); do
    INFO="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" "(:op :inspect-object :args (:kind :service :name :$svc))" 2>/dev/null | tr '\n' ' ' || true)"
    if grep -q ':STATE :RUNNING' <<<"$INFO" && grep -q ':READY-P T' <<<"$INFO"; then
      SVC_OK=1
      break
    fi
    sleep 0.25
  done
  if [[ "$SVC_OK" -ne 1 ]]; then
    echo "[desktop-smoke] FAIL: :$svc did not reach :RUNNING + :READY-P T!" >&2
    "$CL_INIT_BIN" --ctl "$CTL_SOCK" list >&2 || true
    exit 1
  fi
done
echo "[desktop-smoke] PASS: :LILAC-LOGD, :LILAC-HOSTD, :SEATD, and unprivileged VT1 :GREETER running!"

# Helper: capture PPM via QEMU monitor -> RGB PNG with pixel diversity check
capture_png() {
  local out_png="$1"
  local ppm_file="$TMPDIR/screen-$(basename "$out_png").ppm"
  mkdir -p "$(dirname "$out_png")"
  python3 - "$MON_SOCK" "$ppm_file" "$out_png" <<'PY'
import socket, struct, sys, time, zlib

mon_sock, ppm_path, png_path = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(mon_sock)
time.sleep(0.1)
try:
    s.recv(4096)
except Exception:
    pass
s.sendall(f"screendump {ppm_path}\n".encode())
time.sleep(0.5)
try:
    s.recv(4096)
except Exception:
    pass
s.close()

with open(ppm_path, "rb") as f:
    data = f.read()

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
idx += 1
magic, w_b, h_b, maxval_b = tokens
assert magic == b"P6", f"unexpected PPM magic: {magic!r}"
w, h, maxval = int(w_b), int(h_b), int(maxval_b)
assert maxval == 255
rgb = data[idx:idx + w * h * 3]
assert len(rgb) == w * h * 3

sample_colors = set()
step = max(1, (w * h) // 20000)
for p in range(0, w * h, step):
    o = p * 3
    sample_colors.add((rgb[o], rgb[o+1], rgb[o+2]))
non_black = any(c != (0, 0, 0) for c in sample_colors)

def png_chunk(ctype, payload):
    c = ctype + payload
    return struct.pack(">I", len(payload)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)

stride = w * 3
raw = bytearray()
for y in range(h):
    raw.append(0)
    raw.extend(rgb[y * stride:(y + 1) * stride])

ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
png = (
    b"\x89PNG\r\n\x1a\n"
    + png_chunk(b"IHDR", ihdr)
    + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
    + png_chunk(b"IEND", b"")
)
with open(png_path, "wb") as out:
    out.write(png)

print(f"[desktop-smoke] Screenshot saved: {png_path} ({w}x{h}, non_black={non_black}, sampled_colors={len(sample_colors)})")
if not non_black or len(sample_colors) < 2:
    print("[desktop-smoke] FAIL: Framebuffer appears blank or single-color!", file=sys.stderr)
    sys.exit(2)
PY
}

send_keys() {
  python3 - "$MON_SOCK" "$@" <<'PY'
import socket, sys, time

mon_sock = sys.argv[1]
keys = sys.argv[2:]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(mon_sock)
time.sleep(0.1)
try:
    s.recv(4096)
except Exception:
    pass
for k in keys:
    s.sendall(f"sendkey {k}\n".encode())
    time.sleep(0.08)
    try:
        s.recv(4096)
    except Exception:
        pass
s.close()
PY
}

# 3. Give VT1 greeter 1.5s to render banner, capture greeter screenshot, then log in via real USB keyboard!
sleep 1.5
capture_png "$GREETER_SCREENSHOT_OUT"

echo "[desktop-smoke] Typing 'lilac' + 'lilac' into VT1 CL greeter via USB keyboard..."
send_keys l i l a c ret
sleep 0.6
send_keys l i l a c ret

# 4. Wait for seatd to open a client (Generix DRM/KMS active!) and give Generix 4s to render + spawn foot
SEAT_OK=0
for _ in $(seq 1 60); do
  if grep -q "Opened client 1 on seat0" "$SERIAL_LOG" 2>/dev/null; then
    SEAT_OK=1
    break
  fi
  sleep 0.25
done
if [[ "$SEAT_OK" -ne 1 ]]; then
  echo "[desktop-smoke] FAIL: Generix did not open seat0 after VT1 greeter login!" >&2
  tail -n 50 "$SERIAL_LOG" >&2 || true
  exit 1
fi
sleep 4
echo "[desktop-smoke] PASS: VT1 greeter authenticated 'lilac' via PAM and launched Generix on real DRM/KMS!"
capture_png "$SCREENSHOT_OUT"

# 5. Exit Generix via Super+Esc -> Enter (quit confirmation) and verify seat0 releases cleanly back to greeter!
echo "[desktop-smoke] Sending Super+Esc + Enter to exit Generix and return to VT1 greeter..."
send_keys meta_l-esc
sleep 0.5
send_keys ret
LOGOUT_OK=0
for _ in $(seq 1 40); do
  if grep -q "Removed client 1 from seat0" "$SERIAL_LOG" 2>/dev/null; then
    LOGOUT_OK=1
    break
  fi
  sleep 0.25
done
if [[ "$LOGOUT_OK" -ne 1 ]]; then
  echo "[desktop-smoke] FAIL: Generix did not cleanly disconnect from seat0 on Super+Esc!" >&2
  tail -n 40 "$SERIAL_LOG" >&2 || true
  exit 1
fi
sleep 1.5
capture_png "$REPO_DIR/build/qemu-greeter-after-logout.png"
echo "[desktop-smoke] PASS: Clean logout returned seat0 to VT1 greeter!"

# 6. Clean poweroff via ttyS1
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
echo "[desktop-smoke] PASS: Full boot -> VT1 greeter -> login -> Generix -> Super+Esc logout -> poweroff passed with zero kernel panics!"
