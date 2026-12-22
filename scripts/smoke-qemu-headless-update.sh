#!/usr/bin/env bash
# End-to-end UEFI QEMU/KVM smoke test for Milestone 2 standalone headless host
# updates (`headless-host/x86_64`, v2 bundle, CLI `lilac-ctl host pull/stage`,
# autonomous 30s 6-service + non-loopback-IP auto-confirm gate, no-IP refusal,
# and Gear-2 Btrfs rollback preserving @containers, @srv, @home, and services.d).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE="${1:-$REPO_DIR/image/headless/mkosi.output/lilac-headless.raw}"
BUILD_BIN="$REPO_DIR/build/lilac-build"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"

for path in "$IMAGE" "$BUILD_BIN" "$CL_INIT_BIN"; do
    if [ ! -e "$path" ]; then
        echo "ERROR: required artifact not found: $path" >&2
        exit 1
    fi
done

for cmd in qemu-system-x86_64 python3 ssh-keygen truncate sfdisk mdir mtype mcopy; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: missing required command: $cmd" >&2
        exit 1
    fi
done

OVMF_CODE=""
for candidate in \
    /usr/share/edk2/x64/OVMF_CODE.4m.fd \
    /usr/share/edk2/x64/OVMF_CODE.fd \
    /usr/share/OVMF/OVMF_CODE_4M.fd \
    /usr/share/OVMF/OVMF_CODE.fd \
    /usr/share/qemu/ovmf-x86_64-code.bin; do
    if [ -f "$candidate" ]; then OVMF_CODE="$candidate"; break; fi
done
if [ -z "$OVMF_CODE" ]; then
    echo "ERROR: OVMF UEFI firmware not found." >&2
    exit 1
fi

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/lilac-headless-m2-smoke.XXXXXX")"
HTTP_PID=""
cleanup() {
    [ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null || true
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

TARGET_DISK="$WORKDIR/target.raw"
truncate -s 8G "$TARGET_DISK"
LIVE_COPY="$WORKDIR/live.raw"
cp --reflink=auto "$IMAGE" "$LIVE_COPY"

# ---------------------------------------------------------------------------
# 1. Build two real signed v2 headless-host bundles and serve over local HTTP
# ---------------------------------------------------------------------------
REG_DIR="$WORKDIR/registry"
mkdir -p "$REG_DIR"
KEY_PATH="$WORKDIR/reg_ed25519"
ssh-keygen -q -t ed25519 -N "" -f "$KEY_PATH"
PUB_KEY="$(cat "${KEY_PATH}.pub")"

echo "[host] Building real v2 headless-host-001 and headless-host-002 bundles..."
(cd "$REPO_DIR" && "$BUILD_BIN" headless-host headless-host-001 "$WORKDIR/headless-host-001.tar.zst")
(cd "$REPO_DIR" && "$BUILD_BIN" headless-host headless-host-002 "$WORKDIR/headless-host-002.tar.zst")

echo "[host] Publishing signed bundles to ephemeral fixture registry..."
"$BUILD_BIN" publish "$WORKDIR/headless-host-001.tar.zst" \
    --push "$REG_DIR" --slot headless-host --id headless-host-001 \
    --signing-key "$KEY_PATH" --abi-glibc 2.35 \
    --description "Smoke v2 headless release 001"
"$BUILD_BIN" publish "$WORKDIR/headless-host-002.tar.zst" \
    --push "$REG_DIR" --slot headless-host --id headless-host-002 \
    --signing-key "$KEY_PATH" --abi-glibc 2.35 --no-latest \
    --description "Smoke v2 headless release 002"

HTTP_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 --directory "$REG_DIR" >"$WORKDIR/http.log" 2>&1 &
HTTP_PID=$!
sleep 0.5
if ! kill -0 "$HTTP_PID" 2>/dev/null; then
    echo "ERROR: fixture HTTP server failed to start" >&2
    cat "$WORKDIR/http.log" >&2
    exit 1
fi
echo "[host] Serving signed fixture registry at http://127.0.0.1:${HTTP_PORT} (VM: http://10.0.2.2:${HTTP_PORT})"

export WORKDIR LIVE_COPY TARGET_DISK OVMF_CODE CL_INIT_BIN HTTP_PORT PUB_KEY

python3 - <<'PY'
import json, os, re, select, socket, subprocess, sys, time

workdir = os.environ["WORKDIR"]
live_copy = os.environ["LIVE_COPY"]
target_disk = os.environ["TARGET_DISK"]
ovmf_code = os.environ["OVMF_CODE"]
cl_init_bin = os.environ["CL_INIT_BIN"]
http_port = os.environ["HTTP_PORT"]
pub_key = os.environ["PUB_KEY"]
kvm_args = ["-enable-kvm", "-cpu", "host"] if os.access("/dev/kvm", os.R_OK | os.W_OK) else []

def patch_live_esp_for_serial(disk_path):
    sfd = subprocess.run(["sfdisk", "-J", disk_path], capture_output=True, text=True, check=True)
    esp_off = json.loads(sfd.stdout)["partitiontable"]["partitions"][0]["start"] * 512
    img = f"{disk_path}@@{esp_off}"
    mdir = subprocess.run(["mdir", "-b", "-i", img, "::/loader/entries"], capture_output=True, text=True, check=True)
    entries = [os.path.basename(l.strip()) for l in mdir.stdout.splitlines() if l.strip().endswith(".conf")]
    assert entries, f"No loader entries found in live ESP: {mdir.stdout}"
    entry_name = entries[0]
    mtype = subprocess.run(["mtype", "-i", img, f"::/loader/entries/{entry_name}"], capture_output=True, text=True, check=True)
    patched = []
    for line in mtype.stdout.splitlines():
        if line.startswith("options "):
            line = re.sub(r"lilac\.log_dev=\S+", "", line)
            line = f"{line} console=ttyS0,115200n8 lilac.log_dev=/dev/console lilac.control_dev=/dev/ttyS1"
        patched.append(line)
    entry_tmp = os.path.join(workdir, "entry.conf")
    with open(entry_tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(patched) + "\n")
    subprocess.run(["mcopy", "-o", "-i", img, entry_tmp, f"::/loader/entries/{entry_name}"], check=True)

patch_live_esp_for_serial(live_copy)

def boot_vm(disks, tag, net_mode="user"):
    tty0 = os.path.join(workdir, f"{tag}-tty0.sock")
    ctl = os.path.join(workdir, f"{tag}-ctl.sock")
    for p in (tty0, ctl):
        if os.path.exists(p):
            os.unlink(p)
    cmd = [
        "qemu-system-x86_64", *kvm_args,
        "-machine", "q35", "-m", "2048M", "-smp", "2",
        "-nographic", "-no-reboot",
        "-device", "virtio-rng-pci",
        "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
    ]
    if net_mode == "user":
        cmd += ["-nic", "user,model=virtio-net-pci"]
    else:
        cmd += ["-nic", "none"]
    for d in disks:
        cmd += ["-drive", f"if=virtio,format=raw,file={d}"]
    cmd += [
        "-serial", f"unix:{tty0},server=on,wait=off",
        "-serial", f"unix:{ctl},server=on,wait=off",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t0 = time.time()
    while not os.path.exists(tty0) and time.time() - t0 < 10:
        time.sleep(0.05)
    s0 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s0.connect(tty0)
    s0.setblocking(False)
    buf = [b""]

    def drain(dur=0.2):
        end = time.time() + dur
        while time.time() < end:
            r, _, _ = select.select([s0], [], [], 0.05)
            if r:
                chunk = s0.recv(65536)
                if not chunk:
                    break
                buf[0] += chunk

    def rpc(expr, timeout_s=10):
        try:
            r = subprocess.run([cl_init_bin, "--ctl", ctl, expr],
                               capture_output=True, text=True, timeout=timeout_s)
        except subprocess.TimeoutExpired:
            return 124, ""
        return r.returncode, (r.stdout + r.stderr).strip()

    def wait_boot(timeout_s=60):
        end = time.time() + timeout_s
        while time.time() < end:
            if proc.poll() is not None:
                raise RuntimeError(f"[{tag}] QEMU exited prematurely:\n{buf[0].decode('utf-8', 'replace')}")
            drain(0.25)
            if b"LILAC cl-init PID 1 ready" in buf[0] and os.path.exists(ctl):
                return "ready"
        raise RuntimeError(f"[{tag}] cl-init did not reach PID 1 ready in {timeout_s}s.\nConsole:\n{buf[0].decode('utf-8', 'replace')[-2000:]}")

    def wait_svc(name, timeout_s=60):
        end = time.time() + timeout_s
        last = ""
        while time.time() < end:
            drain(0.1)
            rc, out = rpc(f'(:op :inspect-object :args (:kind :service :name :{name}))', timeout_s=6)
            last = " ".join(out.split())
            if rc == 0 and ":STATE :RUNNING" in last and ":READY-P T" in last:
                return last
            time.sleep(1.0)
        raise RuntimeError(f"[{tag}] service {name} not running+ready in {timeout_s}s: {last}")

    def send_paced(text):
        raw = text.encode()
        for i in range(0, len(raw), 16):
            s0.sendall(raw[i:i+16])
            time.sleep(0.01)

    def open_shell():
        rc, out = rpc('(:op :start-service :args (:name :console-shell))', timeout_s=10)
        assert rc == 0, f"[{tag}] start console-shell failed: {out}"
        drain(0.8)
        send_paced("stty -echo cols 220\n")
        drain(0.5)

    def run_sh(command, timeout_s=90):
        marker = f"__M2_{int(time.time()*1000)%1000000}__"
        buf[0] = b""
        send_paced(f"({command}); echo {marker}:$?\n")
        pat = re.compile(rf"{marker}:(\d+)".encode())
        end = time.time() + timeout_s
        while time.time() < end:
            drain(0.15)
            m = pat.search(buf[0])
            if m:
                return int(m.group(1)), buf[0][:m.start()].decode("utf-8", "replace")
        raise RuntimeError(f"[{tag}] timed out ({timeout_s}s): {command}\nOutput:\n{buf[0].decode('utf-8', 'replace')[-2000:]}")

    def require_ok(command, timeout_s=90):
        rc, out = run_sh(command, timeout_s=timeout_s)
        if rc != 0:
            raise RuntimeError(f"[{tag}] command failed (rc={rc}): {command}\nOutput:\n{out}")
        return out

    def stop(graceful=False):
        if graceful:
            try:
                rpc('(:op :system-power :args (:action :poweroff))', timeout_s=5)
                proc.wait(timeout=20)
            except Exception:
                pass
        try: s0.close()
        except Exception: pass
        if proc.poll() is None:
            proc.terminate()
            try: proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)

    return wait_boot, wait_svc, open_shell, require_ok, stop

# =========================================================================
# PHASE A: Live Boot -> Install :headless -> Seed HTTP registry + sentinels
# =========================================================================
print("[Phase A] Booting live headless image with blank 8G /dev/vdb...")
wait_boot, wait_svc, open_shell, require_ok, stop = boot_vm([live_copy, target_disk], "live")
try:
    wait_boot(60)
    wait_svc("lilac-hostd", 60)
    open_shell()

    spec_cmd = """cat > /tmp/spec.sexp <<'SPEC'
(:version 1
 :target (:disk "/dev/vdb" :wipe-mode :gpt-fresh :esp-mib 512 :swap nil :encryption nil)
 :storage (:filesystem :btrfs :mount-options "compress=zstd:1,noatime"
           :subvolumes ((:name "@root" :mount "/" :snapshot-with :os)
                        (:name "@home" :mount "/home" :snapshot-with :home)
                        (:name "@var-log" :mount "/var/log" :snapshot-with :never)
                        (:name "@lilac-generations" :mount "/var/lib/lilac" :snapshot-with :never)
                        (:name "@containers" :mount "/var/lib/containers" :snapshot-with :never)
                        (:name "@srv" :mount "/srv" :snapshot-with :never))
           :generations (:keep-os 5 :keep-desktop 5 :grace-seconds 15.0))
 :boot (:firmware :uefi :initrd :lilac-initrd
        :kernel-cmdline-extra ("console=ttyS0,115200n8" "loglevel=3" "lilac.log_dev=/dev/console" "lilac.control_dev=/dev/ttyS1"))
 :source (:kind :live-rootfs)
 :system (:hostname "headless-m2-smoke" :timezone "UTC" :locale "en_US.UTF-8"
          :keymap "us" :profile :headless)
 :users ((:name "ops" :uid 1001 :groups ("wheel") :shell "/bin/bash"
          :auth (:method :dev-autologin) :autologin-seat nil))
 :network (:mode :dhcp))
SPEC
"""
    require_ok(spec_cmd)
    print("[Phase A] Running lilac-install --apply onto /dev/vdb...")
    require_ok("lilac-install --apply /tmp/spec.sexp --yes-wipe-target", timeout_s=180)

    reg_sexp = f"""(:version 1
 :registries
 ((:name "fixture-http"
   :kind :http
   :url "http://10.0.2.2:{http_port}"
   :trusted-keys ("{pub_key}")
   :priority 10
   :enabled t)))
"""
    seed_cmd = f"""
set -e
mkdir -p /mnt/t-root /mnt/t-cont /mnt/t-srv /mnt/t-home
mount -t btrfs -o subvol=@root /dev/vdb2 /mnt/t-root
mount -t btrfs -o subvol=@containers /dev/vdb2 /mnt/t-cont
mount -t btrfs -o subvol=@srv /dev/vdb2 /mnt/t-srv
mount -t btrfs -o subvol=@home /dev/vdb2 /mnt/t-home
cat > /mnt/t-root/etc/lilac/registries.sexp <<'REG'
{reg_sexp}REG
mkdir -p /mnt/t-root/etc/lilac/services.d
printf ';; workload sentinel\\n' > /mnt/t-root/etc/lilac/services.d/workload.lisp
printf 'containers-sentinel-ok\\n' > /mnt/t-cont/sentinel.txt
printf 'srv-sentinel-ok\\n' > /mnt/t-srv/sentinel.txt
printf 'home-sentinel-ok\\n' > /mnt/t-home/ops/sentinel.txt
sync
umount /mnt/t-home /mnt/t-srv /mnt/t-cont /mnt/t-root
"""
    require_ok(seed_cmd)
    print("[Phase A] PASS: installed :headless + seeded HTTP fixture registry & sentinels")
finally:
    stop(graceful=True)

# =========================================================================
# PHASE B: Solo Boot 1 (os-001) -> host status/list/stage headless-host-001
# =========================================================================
print("[Phase B] Solo Boot 1 (os-001): verifying CLI host status, list, dry-run, and stage...")
wait_boot, wait_svc, open_shell, require_ok, stop = boot_vm([target_disk], "solo1")
try:
    wait_boot(60)
    wait_svc("lilac-hostd", 60)
    open_shell()

    require_ok("for i in $(seq 1 25); do ip -4 addr show | grep -q '10\\.0\\.2\\.' && break; sleep 1; done; ip -4 addr show | grep '10\\.0\\.2\\.'")

    st = require_ok("lilac-ctl host status --sexp")
    assert ":PROFILE :HEADLESS" in st, f"Expected :PROFILE :HEADLESS, got: {st}"
    assert ":BASELINE-FORMAT 2" in st, f"Expected :BASELINE-FORMAT 2, got: {st}"
    assert ':RUNNING "os-001"' in st, f"Expected :RUNNING os-001, got: {st}"

    lst = require_ok("lilac-ctl host list --sexp")
    assert '"headless-host-001"' in lst and '"headless-host-002"' in lst, f"Expected both releases in list: {lst}"

    dry = require_ok("lilac-ctl host stage --id headless-host-001 --dry-run --sexp")
    assert ":DRY-RUN T" in dry and '"os-headless-host-001"' in dry, f"Dry-run failed: {dry}"

    stg = require_ok("lilac-ctl host stage --id headless-host-001 --sexp", timeout_s=90)
    assert ":OK T" in stg and '"os-headless-host-001"' in stg and ":TRIAL T" in stg, f"Stage failed: {stg}"
    print("[Phase B] PASS: pulled over HTTP, verified Ed25519 + v2 layout + stock, staged os-headless-host-001")
finally:
    stop(graceful=True)

# =========================================================================
# PHASE C: Solo Boot 2 (os-headless-host-001) -> Autonomous 30s Auto-Confirm!
# =========================================================================
print("[Phase C] Solo Boot 2 (os-headless-host-001): waiting for autonomous 30s auto-confirm...")
wait_boot, wait_svc, open_shell, require_ok, stop = boot_vm([target_disk], "solo2")
try:
    wait_boot(60)
    for svc in ("lilac-logd", "udevd", "dbus", "iwd", "lilac-hostd", "sshd"):
        wait_svc(svc, 60)
    open_shell()

    st0 = require_ok("lilac-ctl host status --sexp")
    assert ':RUNNING "os-headless-host-001"' in st0, f"Did not boot into trial os-headless-host-001: {st0}"

    confirmed = False
    deadline = time.time() + 60
    last_st = st0
    while time.time() < deadline:
        last_st = require_ok("lilac-ctl host status --sexp")
        if ':KNOWN-GOOD "os-headless-host-001"' in last_st and ":TRIAL NIL" in last_st:
            confirmed = True
            break
        time.sleep(3)
    if not confirmed:
        raise RuntimeError(f"Autonomous 30s auto-confirm did NOT fire in 60s!\nLast status: {last_st}")

    require_ok("grep -q 'workload sentinel' /etc/lilac/services.d/workload.lisp")
    require_ok("grep -q 'containers-sentinel-ok' /var/lib/containers/sentinel.txt")
    require_ok("grep -q 'srv-sentinel-ok' /srv/sentinel.txt")
    require_ok("grep -q 'home-sentinel-ok' /home/ops/sentinel.txt")
    print("[Phase C] PASS: autonomous 30s auto-confirm promoted os-headless-host-001 and preserved all state!")

    stg2 = require_ok("lilac-ctl host stage --id headless-host-002 --sexp", timeout_s=90)
    assert ":OK T" in stg2 and '"os-headless-host-002"' in stg2 and ":TRIAL T" in stg2, f"Stage 002 failed: {stg2}"
    print("[Phase C] Staged os-headless-host-002 (1-boot trial) for no-IP rollback test")
finally:
    stop(graceful=True)

# =========================================================================
# PHASE D: Solo Boot 3 (os-headless-host-002) WITHOUT network -> Refuses confirm
# =========================================================================
print("[Phase D] Solo Boot 3 (os-headless-host-002) with -nic none: verifying no-IP refusal...")
wait_boot, wait_svc, open_shell, require_ok, stop = boot_vm([target_disk], "solo3", net_mode="none")
try:
    wait_boot(60)
    wait_svc("lilac-hostd", 60)
    open_shell()
    time.sleep(6)
    st3 = require_ok("lilac-ctl host status --sexp")
    assert ':RUNNING "os-headless-host-002"' in st3, f"Expected trial os-headless-host-002: {st3}"
    assert ':TRIAL "os-headless-host-002"' in st3, f"Expected trial still unconfirmed: {st3}"
    assert ':KNOWN-GOOD "os-headless-host-001"' in st3, f"Expected known-good still os-headless-host-001: {st3}"
    assert ":HEALTHY-P NIL" in st3, f"Expected :HEALTHY-P NIL without non-loopback IP: {st3}"
    print("[Phase D] PASS: trial refused auto-confirm without non-loopback IP; rebooting to trigger Gear-2 rollback")
finally:
    stop(graceful=True)

# =========================================================================
# PHASE E: Solo Boot 4 -> Autonomous Gear-2 Rollback to os-headless-host-001
# =========================================================================
print("[Phase E] Solo Boot 4: verifying Gear-2 autonomous rollback to os-headless-host-001...")
wait_boot, wait_svc, open_shell, require_ok, stop = boot_vm([target_disk], "solo4")
try:
    wait_boot(60)
    wait_svc("lilac-hostd", 60)
    open_shell()
    st4 = require_ok("lilac-ctl host status --sexp")
    assert ':RUNNING "os-headless-host-001"' in st4, f"Expected rollback to os-headless-host-001: {st4}"
    assert ':KNOWN-GOOD "os-headless-host-001"' in st4 and ":TRIAL NIL" in st4, f"Expected clean rolled-back state: {st4}"
    require_ok("grep -q 'workload sentinel' /etc/lilac/services.d/workload.lisp")
    require_ok("grep -q 'containers-sentinel-ok' /var/lib/containers/sentinel.txt")
    require_ok("grep -q 'srv-sentinel-ok' /srv/sentinel.txt")
    require_ok("grep -q 'home-sentinel-ok' /home/ops/sentinel.txt")
    print("[Phase E] PASS: Gear-2 rollback restored os-headless-host-001 while preserving @containers, @srv, @home, and services.d!")
finally:
    stop(graceful=False)

print("ALL 5 MILESTONE-2 HEADLESS UPDATE SMOKE PHASES PASSED!")
PY
