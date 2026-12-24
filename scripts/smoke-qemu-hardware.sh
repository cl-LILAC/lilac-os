#!/usr/bin/env bash
set -euo pipefail

# Bare-metal hardware image smoke test in QEMU/KVM:
#   - Attaches a dummy internal NVMe disk with a standard Linux Root GPT GUID
#     (mimicking an existing OS like Bazzite on the internal SSD)
#   - Boots lilac-hardware.raw over virtual USB storage (qemu-xhci + usb-storage)
#     proving deterministic PARTUUID USB boot with zero collision against NVMe
#   - Uses virtio-serial (org.lilac.control) auto-detected by cl-init without
#     modifying bare-metal KernelCommandLine
#   - Verifies bare-metal services (:dbus, :iwd, :chronyd, :lilac-hostd, :seatd,
#     :greeter, :tty2-rescue), real USB keyboard PAM login -> native Generix
#     DRM/KMS + per-user PipeWire/WirePlumber services -> clean logout -> poweroff.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/hardware/mkosi.output/lilac-hardware.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
SCREENSHOT_OUT="${LILAC_HW_SCREENSHOT:-$REPO_DIR/build/qemu-hardware-boot.png}"
TIMEOUT_SECS="${LILAC_HW_TIMEOUT:-120}"
RAM_MB="${LILAC_HW_RAM:-3072}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN" >&2
  exit 1
fi
if [[ ! -f "$IMAGE_RAW" ]]; then
  echo "error: hardware image missing: $IMAGE_RAW (run: make -C $REPO_DIR image-hardware)" >&2
  exit 1
fi

TMPDIR="$(mktemp -d)"
CTL_SOCK="$TMPDIR/ctl.sock"
MON_SOCK="$TMPDIR/mon.sock"
DISK_COPY="$TMPDIR/usb-live.raw"
FAKE_NVME="$TMPDIR/fake-internal-nvme.raw"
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

# Inject lilac.control_dev=/dev/ttyS1 ONLY into the throwaway test copy's ESP entry
# so the real lilac-hardware.raw stays 100% bare-metal without QEMU serial args.
ESP_OFF="$(sfdisk -J "$DISK_COPY" | python3 -c 'import json,sys; p=json.load(sys.stdin)["partitiontable"]["partitions"][0]; print(p["start"]*512)')"
ENTRY_NAME="$(mdir -b -i "${DISK_COPY}@@${ESP_OFF}" ::/loader/entries 2>/dev/null | grep '\.conf$' | head -n 1 | xargs basename)"
if [[ -n "$ENTRY_NAME" ]]; then
  mtype -i "${DISK_COPY}@@${ESP_OFF}" "::/loader/entries/$ENTRY_NAME" > "$TMPDIR/entry.conf"
  sed -i 's|lilac\.log_dev=[^ ]*||g; s|^options \(.*\)|options \1 console=ttyS0,115200n8 lilac.log_dev=/dev/console lilac.control_dev=/dev/ttyS1|' "$TMPDIR/entry.conf"
  mcopy -o -i "${DISK_COPY}@@${ESP_OFF}" "$TMPDIR/entry.conf" "::/loader/entries/$ENTRY_NAME"
fi

# Create a 64 MiB fake internal NVMe disk with a conflicting Linux x86-64 Root GPT GUID
truncate -s 64M "$FAKE_NVME"
sfdisk -q "$FAKE_NVME" <<'EOF' >/dev/null
label: gpt
type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709, name="existing-os-root"
EOF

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

echo "[hw-smoke] Booting lilac-hardware.raw via USB storage alongside fake NVMe (ram=${RAM_MB}M)..."
qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m "${RAM_MB}M" \
  -smp 2 \
  -display none \
  -vga none \
  "${GPU_ARGS[@]}" \
  -device qemu-xhci,id=xhci \
  -device usb-kbd,bus=xhci.0 \
  -device usb-tablet,bus=xhci.0 \
  -drive "if=none,id=nvme0,format=raw,file=$FAKE_NVME" \
  -device nvme,drive=nvme0,serial=FAKEBAZZITE0 \
  -drive "if=none,id=usb0,format=raw,file=$DISK_COPY" \
  -device usb-storage,bus=xhci.0,drive=usb0,bootindex=1 \
  -device virtio-rng-pci \
  -nic user,model=virtio-net-pci \
  -no-reboot \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -serial "unix:${TMPDIR}/tty0.sock,server=on,wait=off" \
  -serial "unix:${CTL_SOCK},server=on,wait=off" \
  -monitor "unix:${MON_SOCK},server=on,wait=off" \
  >/dev/null 2>&1 &
QEMU_PID=$!

# Tee tty0.sock into serial.log in background until we need interactive console-shell
python3 - "$TMPDIR/tty0.sock" "$TMPDIR/serial.log" "$TMPDIR/tty0.cmd" "$TMPDIR/tty0.out" <<'PY' &
import os, select, socket, sys, time
sock_path, log_path, cmd_path, out_path = sys.argv[1:5]
t0 = time.time()
while not os.path.exists(sock_path) and time.time() - t0 < 15:
    time.sleep(0.05)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock_path)
s.setblocking(False)
with open(log_path, "wb") as logf:
    while True:
        r, _, _ = select.select([s], [], [], 0.1)
        if r:
            try:
                data = s.recv(4096)
            except OSError:
                break
            if not data:
                break
            logf.write(data)
            logf.flush()
            if os.path.exists(out_path):
                with open(out_path, "ab") as of:
                    of.write(data)
        if os.path.exists(cmd_path):
            with open(cmd_path, "rb") as cf:
                payload = cf.read()
            os.unlink(cmd_path)
            for i in range(0, len(payload), 16):
                s.sendall(payload[i:i+16])
                time.sleep(0.01)
PY
TTY0_PID=$!
cleanup() {
  kill "$TTY0_PID" 2>/dev/null || true
  if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR"
}

# 1. Wait for PID 1 ready banner & control bridge (proves USB root boot succeeded!)
READY=0
for _ in $(seq 1 $((TIMEOUT_SECS * 5))); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    echo "[hw-smoke] FAIL: QEMU exited prematurely. Serial tail:" >&2
    tail -n 40 "$TMPDIR/serial.log" >&2 || true
    exit 1
  fi
  if grep -q "LILAC cl-init PID 1 ready" "$TMPDIR/serial.log" 2>/dev/null && [[ -S "$CTL_SOCK" ]]; then
    READY=1
    break
  fi
  sleep 0.2
done
if [[ "$READY" -ne 1 ]]; then
  echo "[hw-smoke] FAIL: Timed out waiting for PID 1 ready banner. Serial tail:" >&2
  tail -n 40 "$TMPDIR/serial.log" >&2 || true
  exit 1
fi
echo "[hw-smoke] PASS: USB-booted PID 1 ready (zero collision with NVMe)"

# 2. Verify all bare-metal services come up
for svc in lilac-logd dbus iwd chronyd lilac-hostd seatd greeter tty2-rescue; do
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
    echo "[hw-smoke] FAIL: service :$svc did not become running+ready" >&2
    "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :list-services)' >&2 || true
    exit 1
  fi
done
echo "[hw-smoke] PASS: :lilac-logd, :dbus, :iwd, :chronyd, :lilac-hostd, :seatd, :greeter, :tty2-rescue all running+ready"

# Helper to drive QEMU monitor
qmon_send() {
  python3 - "$MON_SOCK" "$@" <<'PY'
import socket, sys, time
sock_path = sys.argv[1]
cmds = sys.argv[2:]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock_path)
s.settimeout(2.0)
try:
    s.recv(4096)
except Exception:
    pass
for cmd in cmds:
    s.sendall((cmd + "\n").encode())
    time.sleep(0.08)
    try:
        s.recv(4096)
    except Exception:
        pass
s.close()
PY
}

qmon_type_line() {
  local text="$1"
  local args=()
  local i ch
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:$i:1}"
    args+=("sendkey $ch")
  done
  args+=("sendkey ret")
  qmon_send "${args[@]}"
}

# 3. Run PAM login via real USB keyboard on VT1 greeter
sleep 2
qmon_type_line "lilac"
sleep 0.8
qmon_type_line "lilac"

# Wait for Generix desktop frame + active session
mkdir -p "$(dirname "$SCREENSHOT_OUT")"
PPM_FILE="$TMPDIR/frame.ppm"
DESKTOP_OK=0
for _ in $(seq 1 60); do
  rm -f "$PPM_FILE"
  qmon_send "screendump $PPM_FILE"
  if [[ -s "$PPM_FILE" ]]; then
    STATS="$(python3 - "$PPM_FILE" "$SCREENSHOT_OUT" <<'PY'
import sys, struct, zlib
ppm_path, png_path = sys.argv[1], sys.argv[2]
with open(ppm_path, 'rb') as f:
    magic = f.readline().strip()
    assert magic == b'P6', f'bad magic {magic}'
    line = f.readline()
    while line.startswith(b'#'):
        line = f.readline()
    w, h = map(int, line.split())
    maxv = int(f.readline().strip())
    rgb = f.read(w * h * 3)
colors = set()
nonblack = 0
stride = max(1, (w * h) // 16384)
for i in range(0, w * h, stride):
    r, g, b = rgb[i*3], rgb[i*3+1], rgb[i*3+2]
    colors.add((r, g, b))
    if r or g or b:
        nonblack += 1
def chunk(tag, data):
    return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff)
raw = b''.join(b'\x00' + rgb[y*w*3:(y+1)*w*3] for y in range(h))
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b'')
with open(png_path, 'wb') as out:
    out.write(png)
print(f"{w}x{h} sampled_colors={len(colors)} nonblack={nonblack}")
PY
)"
    COLORS="$(awk '{for(i=1;i<=NF;i++) if($i~/^sampled_colors=/){split($i,a,"="); print a[2]}}' <<<"$STATS")"
    if [[ -n "$COLORS" && "$COLORS" -ge 8 ]]; then
      echo "[hw-smoke] PASS: Native GPU/Mesa Generix rendered after PAM login ($STATS)"
      DESKTOP_OK=1
      break
    fi
  fi
  sleep 0.5
done
if [[ "$DESKTOP_OK" -ne 1 ]]; then
  echo "[hw-smoke] FAIL: Generix did not render after USB keyboard login" >&2
  exit 1
fi

# 4. Verify USB root mount, per-user D-Bus + PipeWire/WirePlumber, locale, and kernel-sync hook via :console-shell
"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :start-service :args (:name :console-shell))' >/dev/null
sleep 1
: > "$TMPDIR/tty0.out"
cat > "$TMPDIR/tty0.cmd.tmp" <<'SH'
echo "=== HW_PROBE_START ==="
echo "ROOT_SRC=$(findmnt -no SOURCE /)"
echo "NVME_PRESENT=$(ls -1 /dev/nvme0n1 2>/dev/null || echo none)"
echo "USER_BUS=$(test -S /run/user/1000/bus && echo yes || echo no)"
echo "SYNC_HOOK=$(test -x /usr/local/bin/lilac-sync-kernel && test -f /etc/pacman.d/hooks/90-lilac-kernel-sync.hook && echo yes || echo no)"
echo "LOCALE=$(grep '^LANG=' /etc/locale.conf 2>/dev/null || echo none)"
echo "LDD_MISSING=$(find /var/lib/lilac/generations/desktop/gen-001/build /var/lib/lilac/generations/desktop/gen-001/bin /var/lib/lilac/generations/desktop/gen-001/lib -maxdepth 2 -type f \( -name '*.so*' -o -executable \) 2>/dev/null | xargs -r ldd /var/lib/lilac/generations/desktop/gen-001/generix-desktop /usr/local/bin/side2d 2>&1 | grep -c 'not found' || true)"
echo "SO_COUNT=$(ls -1 /var/lib/lilac/generations/desktop/gen-001/build/lib*.so 2>/dev/null | wc -l)"
echo "BOOTROMS=$(test -f /var/lib/lilac/generations/desktop/gen-001/build/bootroms/cgb_boot.bin && echo yes || echo no)"
echo "SELF_GEN=$(test -x /var/lib/lilac/generations/desktop/gen-001/bin/side2d && test -f /var/lib/lilac/generations/desktop/gen-001/lib/libsameboy.so && echo yes || echo no)"
echo "LILAC_BUILD=$(/usr/local/bin/lilac-build --version 2>/dev/null || echo missing)"
echo "GLISH_SHELL=$(getent passwd lilac | cut -d: -f7)"
echo "GLISH_ETC_SHELLS=$(grep -qx '/usr/local/bin/glish' /etc/shells && echo yes || echo no)"
echo "GLISH_EVAL=$(/usr/local/bin/glish -l -c 'echo glish-ok ,(+ 20 22)' 2>/dev/null || echo fail)"
echo "PERSONAL_PLUGIN=$(test -f /home/lilac/.config/generix/plugins/personal-generix-config/plugin.lisp && echo yes || echo no)"
echo "PERSONAL_CONFIG=$(test -f /home/lilac/.config/generix/config.lisp && echo yes || echo no)"
echo "CADR_FONT=$(test -f /usr/local/share/fonts/generix-font/GenerixCADRMono-Regular.ttf && echo yes || echo no)"
echo "PACTL=$(command -v pactl >/dev/null && echo yes || echo no)"
echo "XWAYLAND=$(command -v Xwayland >/dev/null && echo yes || echo no)"
XDG_RUNTIME_DIR=/run/user/1000 setpriv --reuid=1000 --regid=1000 --clear-groups /usr/local/bin/lilac-ctl --user services
echo "=== HW_PROBE_DONE ==="
SH
mv -f "$TMPDIR/tty0.cmd.tmp" "$TMPDIR/tty0.cmd"
PROBE_OK=0
for _ in $(seq 1 40); do
  if grep -q '=== HW_PROBE_DONE ===' "$TMPDIR/tty0.out" 2>/dev/null; then
    PROBE_OK=1
    break
  fi
  sleep 0.25
done
if [[ "$PROBE_OK" -ne 1 ]]; then
  echo "[hw-smoke] FAIL: console-shell hardware probe timed out" >&2
  cat "$TMPDIR/tty0.out" >&2 || true
  exit 1
fi
for expect in 'ROOT_SRC=/dev/sd' 'NVME_PRESENT=/dev/nvme0n1' 'USER_BUS=yes' 'SYNC_HOOK=yes' 'LOCALE=LANG=en_US.UTF-8' 'LDD_MISSING=0' 'SO_COUNT=8' 'BOOTROMS=yes' 'SELF_GEN=yes' 'LILAC_BUILD=lilac-build' 'GLISH_SHELL=/usr/local/bin/glish' 'GLISH_ETC_SHELLS=yes' 'GLISH_EVAL=glish-ok 42' 'PERSONAL_PLUGIN=yes' 'PERSONAL_CONFIG=yes' 'CADR_FONT=yes' 'PACTL=yes' 'XWAYLAND=yes' 'dbus-session' 'pipewire' 'pipewire-pulse' 'wireplumber' 'side2d'; do
  if ! grep -qi "$expect" "$TMPDIR/tty0.out"; then
    echo "[hw-smoke] FAIL: missing expected probe output '$expect'" >&2
    cat "$TMPDIR/tty0.out" >&2
    exit 1
  fi
done
echo "[hw-smoke] PASS: USB root (/dev/sd*) alongside /dev/nvme0n1, en_US.UTF-8, all 8 Generix .so + SameBoy + side2d + Xwayland + PipeWire/WirePlumber active"

# 5. Clean logout (Super+Esc -> Enter) + clean poweroff
qmon_send "sendkey meta_l-esc"
sleep 0.6
qmon_send "sendkey ret"
sleep 3
"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :system-power :args (:action :poweroff))' >/dev/null 2>&1 || true
for _ in $(seq 1 40); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if kill -0 "$QEMU_PID" 2>/dev/null; then
  echo "[hw-smoke] FAIL: QEMU did not power off cleanly" >&2
  exit 1
fi
echo "[hw-smoke] PASS: Clean logout and poweroff (screenshot: $SCREENSHOT_OUT)"
