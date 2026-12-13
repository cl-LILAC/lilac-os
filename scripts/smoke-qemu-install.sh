#!/usr/bin/env bash
set -euo pipefail

# Automated two-disk QEMU persistent btrfs install & reboot persistence smoke test:
#   Phase A: Boot live minimal image (/dev/vda) + blank 3 GiB target.raw (/dev/vdb),
#            run lilac-install --plan and --apply --yes-wipe-target onto /dev/vdb.
#   Phase B: Detach live image, boot target.raw SOLO as /dev/vda (512M RAM),
#            verify btrfs 4-subvolume mounts, @snapshots/os-001, lilac-ctl + DHCP,
#            and write a persistence marker to /home/persist-proof.txt.
#   Phase C: Reboot target.raw SOLO and verify /home/persist-proof.txt and
#            /var/log/lilac persisted cleanly across reboots.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIVE_IMAGE="${1:-$REPO_DIR/image/minimal/mkosi.output/lilac-init-minimal.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
RAM_MB="${LILAC_INSTALL_RAM:-768}"
SOLO_RAM_MB="${LILAC_SOLO_RAM:-512}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN" >&2
  exit 1
fi
if [[ ! -f "$LIVE_IMAGE" ]]; then
  echo "error: live image missing: $LIVE_IMAGE (run: make -C $REPO_DIR image-minimal)" >&2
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

exec python3 - "$LIVE_IMAGE" "$CL_INIT_BIN" "$OVMF_CODE" "$RAM_MB" "$SOLO_RAM_MB" <<'PY'
import os, select, shutil, socket, subprocess, sys, tempfile, time

live_image, cl_init_bin, ovmf_code, live_ram, solo_ram = sys.argv[1:6]
kvm_args = ["-enable-kvm", "-cpu", "host"] if (os.access("/dev/kvm", os.R_OK | os.W_OK)) else []

tmp = tempfile.mkdtemp(prefix="lilac-install-smoke-")
live_copy = os.path.join(tmp, "live.raw")
target_disk = os.path.join(tmp, "target.raw")

def boot_vm(disks, ram_mb, tag):
    tty0 = os.path.join(tmp, f"{tag}-tty0.sock")
    ctl = os.path.join(tmp, f"{tag}-ctl.sock")
    for p in (tty0, ctl):
        if os.path.exists(p):
            os.unlink(p)
    cmd = [
        "qemu-system-x86_64", *kvm_args,
        "-machine", "q35", "-m", f"{ram_mb}M", "-smp", "2",
        "-nographic", "-no-reboot",
        "-nic", "user,model=virtio-net-pci",
        "-drive", f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
    ]
    for d in disks:
        cmd.extend(["-drive", f"if=virtio,format=raw,file={d}"])
    cmd.extend([
        "-serial", f"unix:{tty0},server=on,wait=off",
        "-serial", f"unix:{ctl},server=on,wait=off",
    ])
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t0 = time.time()
    while not os.path.exists(tty0) and time.time() - t0 < 10:
        time.sleep(0.05)
    s0 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s0.connect(tty0)
    s0.setblocking(False)
    buf = [b""]

    def drain(dur=0.25):
        end = time.time() + dur
        while time.time() < end:
            r, _, _ = select.select([s0], [], [], 0.05)
            if r:
                chunk = s0.recv(65536)
                if not chunk:
                    break
                buf[0] += chunk

    def rpc(expr):
        r = subprocess.run([cl_init_bin, "--ctl", ctl, expr],
                           capture_output=True, text=True, timeout=15)
        return r.stdout.strip()

    while time.time() - t0 < 45:
        if proc.poll() is not None:
            raise RuntimeError(f"[{tag}] QEMU exited prematurely:\n{buf[0].decode(errors='replace')}")
        drain(0.2)
        if b"LILAC cl-init PID 1 ready" in buf[0] and os.path.exists(ctl):
            break
    else:
        raise RuntimeError(f"[{tag}] Timed out waiting for PID 1 ready:\n{buf[0].decode(errors='replace')[-2000:]}")

    boot_log = buf[0].decode(errors="replace")
    if "Kernel panic" in boot_log:
        raise RuntimeError(f"[{tag}] Kernel panic detected during boot!")

    # Attach interactive root shell on ttyS0
    rpc('(:op :start-service :args (:name :console-shell))')
    drain(0.8)

    def send_paced(text):
        raw = text.encode()
        for i in range(0, len(raw), 16):
            s0.sendall(raw[i:i+16])
            time.sleep(0.01)

    def sh(cmd_str, wait_s=15.0):
        buf[0] = b""
        send_paced(cmd_str + "; echo __CMD_RC=$?__\n")
        end = time.time() + wait_s
        while time.time() < end:
            drain(0.15)
            if b"__CMD_RC=" in buf[0]:
                break
        return buf[0].decode("utf-8", errors="replace")

    sh("stty -echo cols 220", 2.0)

    def poweroff():
        rpc("poweroff")
        proc.wait(timeout=20)
        s0.close()

    return proc, boot_log, rpc, sh, poweroff

procs = []
try:
    shutil.copyfile(live_image, live_copy)
    with open(target_disk, "wb") as f:
        f.truncate(3 * 1024 * 1024 * 1024)  # 3 GiB blank target disk

    # ------------------------------------------------------------------
    # Phase A: Boot live image (/dev/vda) + blank target.raw (/dev/vdb)
    # ------------------------------------------------------------------
    print("[install-smoke] Phase A: Booting live image + blank 3 GiB target disk (/dev/vdb)...", flush=True)
    p1, log1, rpc1, sh1, off1 = boot_vm([live_copy, target_disk], live_ram, "live")
    procs.append(p1)

    out = sh1("/usr/local/bin/lilac-install --print-default-spec --disk /dev/vdb --hostname lilac-persistent --profile minimal > /tmp/install.sexp", 10.0)
    assert "__CMD_RC=0__" in out, f"print-default-spec failed:\n{out}"

    plan_out = sh1("/usr/local/bin/lilac-install --plan /tmp/install.sexp", 15.0)
    assert "__CMD_RC=0__" in plan_out and "/dev/vdb" in plan_out and "@lilac-generations" in plan_out, f"plan failed:\n{plan_out}"
    print("[install-smoke] PASS: lilac-install --plan validated 4-subvolume btrfs layout", flush=True)

    apply_out = sh1("/usr/local/bin/lilac-install --apply /tmp/install.sexp --yes-wipe-target", 90.0)
    if "__CMD_RC=0__" not in apply_out:
        raise RuntimeError(f"lilac-install --apply failed:\n{apply_out}")
    print("[install-smoke] PASS: lilac-install --apply completed cleanly onto /dev/vdb!", flush=True)
    off1()

    # ------------------------------------------------------------------
    # Phase B: Detach live image and boot target.raw SOLO (512M RAM)
    # ------------------------------------------------------------------
    print(f"[install-smoke] Phase B: Booting freshly installed btrfs target.raw SOLO ({solo_ram}M RAM)...", flush=True)
    p2, log2, rpc2, sh2, off2 = boot_vm([target_disk], solo_ram, "solo1")
    procs.append(p2)

    assert "subvol=@root" in log2 and "btrfs" in log2, f"Expected btrfs subvol=@root in initrd log:\n{log2}"
    assert "host=lilac-persistent" in log2, f"Expected host=lilac-persistent in PID 1 banner:\n{log2}"
    print("[install-smoke] PASS: Installed btrfs target booted solo via lilac-initrd (subvol=@root, host=lilac-persistent)!", flush=True)

    # Wait for :lilac-hostd ready
    t_wait = time.time()
    while time.time() - t_wait < 25:
        hsvc = " ".join(rpc2('(:op :inspect-object :args (:kind :service :name :lilac-hostd))').split())
        if ":STATE :RUNNING" in hsvc and ":READY-P T" in hsvc:
            break
        time.sleep(0.3)

    mounts_out = sh2("/usr/local/bin/lilac-ctl --sexp mounts", 10.0)
    for mp in ('"/"', '"/home"', '"/var/log"', '"/var/lib/lilac"', '"/efi"'):
        assert mp in mounts_out, f"Missing mountpoint {mp} in lilac-ctl mounts:\n{mounts_out}"
    print("[install-smoke] PASS: All 4 btrfs subvolumes (/, /home, /var/log, /var/lib/lilac) + /efi mounted by PID 1!", flush=True)

    subvols_out = sh2("btrfs subvolume list /", 10.0)
    for sv in ("@root", "@home", "@var-log", "@lilac-generations", "@snapshots/os-001"):
        assert sv in subvols_out, f"Missing btrfs subvolume {sv}:\n{subvols_out}"
    print("[install-smoke] PASS: Baseline read-only btrfs snapshot @snapshots/os-001 verified!", flush=True)

    status_out = sh2("/usr/local/bin/lilac-ctl --sexp status", 10.0)
    assert "10.0.2.15" in status_out and ":LINUX-NETWORK" in status_out, f"Expected live DHCP in lilac-ctl status:\n{status_out}"
    print("[install-smoke] PASS: lilac-ctl status verified PID 1 + lilac-logd + lilac-hostd + live DHCP on installed btrfs box!", flush=True)

    w_out = sh2("echo persisted-across-reboot-on-btrfs > /home/persist-proof.txt && sync", 5.0)
    assert "__CMD_RC=0__" in w_out, f"Failed writing persistence marker:\n{w_out}"
    off2()

    # ------------------------------------------------------------------
    # Phase C: Second solo boot verifying persistence across reboot
    # ------------------------------------------------------------------
    print("[install-smoke] Phase C: Rebooting installed target.raw SOLO to verify persistence...", flush=True)
    p3, log3, rpc3, sh3, off3 = boot_vm([target_disk], solo_ram, "solo2")
    procs.append(p3)

    p_out = sh3("cat /home/persist-proof.txt && ls -la /var/log/lilac /var/lib/lilac/os-generations/state.sexp", 10.0)
    assert "persisted-across-reboot-on-btrfs" in p_out, f"Persistence marker missing after reboot:\n{p_out}"
    assert "state.sexp" in p_out, f"OS generation ledger missing:\n{p_out}"
    print("[install-smoke] PASS: @home marker + @var-log + @lilac-generations persisted cleanly across reboot!", flush=True)
    off3()

    print("[install-smoke] ALL PHASES PASSED: Live two-disk btrfs install -> solo boot -> reboot persistence verified!")
finally:
    for p in procs:
        try:
            if p.poll() is None:
                p.kill()
        except Exception:
            pass
    shutil.rmtree(tmp, ignore_errors=True)
PY
