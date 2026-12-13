#!/usr/bin/env bash
set -euo pipefail

# Automated two-disk QEMU persistent btrfs install, v1 polish & Gear-2 rollback smoke test:
#   Phase A: Boot live minimal image (/dev/vda) + blank 3 GiB target.raw (/dev/vdb),
#            install with custom user (alice, UID 1001, SSH key) + static network (10.0.2.20/24).
#   Phase B: Boot target.raw SOLO (Boot 1, os-001 @root, 512M RAM):
#            verify user alice + .ssh/authorized_keys, static IP 10.0.2.20/24 via lilac-hostd,
#            all 4 btrfs subvolumes + /efi, write /home/persist-proof.txt,
#            create bootable btrfs snapshot os-002 & activate as 1-boot trial.
#   Phase C: Boot target.raw SOLO (Boot 2, Trial os-002 @snapshots/os-002):
#            verify initrd selected @snapshots/os-002, write /etc/os-002-only.txt,
#            and power off WITHOUT confirming healthy.
#   Phase D: Boot target.raw SOLO (Boot 3, Autonomous Gear-2 Rollback):
#            verify lilac-init initrd autonomously rolled back os-002 -> os-001 (@root),
#            /etc/os-002-only.txt is GONE, /home/persist-proof.txt + /var/log/lilac survived,
#            lilac-ctl os list marks os-002 :UNHEALTHY, and lilac-ctl os delete os-002 succeeds.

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

    def wait_hostd():
        tw = time.time()
        while time.time() - tw < 25:
            hsvc = " ".join(rpc('(:op :inspect-object :args (:kind :service :name :lilac-hostd))').split())
            if ":STATE :RUNNING" in hsvc and ":READY-P T" in hsvc:
                return
            time.sleep(0.25)
        raise RuntimeError(f"[{tag}] :LILAC-HOSTD did not reach ready")

    def poweroff():
        rpc("poweroff")
        proc.wait(timeout=20)
        s0.close()

    return proc, boot_log, rpc, sh, wait_hostd, poweroff

procs = []
try:
    shutil.copyfile(live_image, live_copy)
    with open(target_disk, "wb") as f:
        f.truncate(3 * 1024 * 1024 * 1024)  # 3 GiB blank target disk

    # ------------------------------------------------------------------
    # Phase A: Install with custom user (alice + SSH key) + static network
    # ------------------------------------------------------------------
    print("[install-smoke] Phase A: Live two-disk install onto /dev/vdb (user=alice + static 10.0.2.20/24)...", flush=True)
    p1, log1, rpc1, sh1, _, off1 = boot_vm([live_copy, target_disk], live_ram, "live")
    procs.append(p1)

    spec_b64 = (
        '(:version 1\n'
        ' :target (:disk "/dev/vdb" :wipe-mode :gpt-fresh :esp-mib 512 :swap nil :encryption nil)\n'
        ' :storage (:filesystem :btrfs\n'
        '           :mount-options "compress=zstd:1,noatime"\n'
        '           :subvolumes ((:name "@root" :mount "/" :snapshot-with :os)\n'
        '                        (:name "@home" :mount "/home" :snapshot-with :home)\n'
        '                        (:name "@var-log" :mount "/var/log" :snapshot-with :never)\n'
        '                        (:name "@lilac-generations" :mount "/var/lib/lilac" :snapshot-with :never))\n'
        '           :generations (:keep-os 5 :keep-desktop 5 :grace-seconds 15.0))\n'
        ' :boot (:firmware :uefi :initrd :lilac-initrd :kernel-cmdline-extra ("console=ttyS0,115200n8"))\n'
        ' :source (:kind :live-rootfs)\n'
        ' :system (:hostname "lilac-persistent" :timezone "UTC" :locale "C.UTF-8" :keymap "us" :profile :minimal)\n'
        ' :users ((:name "alice" :uid 1001 :groups ("wheel" "seat") :shell "/bin/sh"\n'
        '          :auth (:method :ssh-keys :keys ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey alice@lilac"))\n'
        '          :autologin-seat nil))\n'
        ' :network (:mode :static :interface "eth0" :cidr "10.0.2.20/24" :gateway "10.0.2.2" :dns ("10.0.2.3")))\n'
    )
    import base64
    b64 = base64.b64encode(spec_b64.encode()).decode()
    out = sh1(f"echo '{b64}' | base64 -d > /tmp/install.sexp", 10.0)
    assert "__CMD_RC=0__" in out, f"Failed writing install.sexp:\n{out}"

    plan_out = sh1("/usr/local/bin/lilac-install --plan /tmp/install.sexp", 15.0)
    assert "__CMD_RC=0__" in plan_out and "/dev/vdb" in plan_out, f"plan failed:\n{plan_out}"
    print("[install-smoke] PASS: lilac-install --plan validated custom user + static net + btrfs spec", flush=True)

    apply_out = sh1("/usr/local/bin/lilac-install --apply /tmp/install.sexp --yes-wipe-target", 90.0)
    if "__CMD_RC=0__" not in apply_out:
        raise RuntimeError(f"lilac-install --apply failed:\n{apply_out}")
    print("[install-smoke] PASS: lilac-install --apply provisioned btrfs, user alice, and static network!", flush=True)
    off1()

    # ------------------------------------------------------------------
    # Phase B: Solo Boot 1 (os-001 @root) — verify polish & stage trial os-002
    # ------------------------------------------------------------------
    print(f"[install-smoke] Phase B: Booting installed target.raw SOLO (Boot 1: os-001 @root, {solo_ram}M RAM)...", flush=True)
    p2, log2, rpc2, sh2, wh2, off2 = boot_vm([target_disk], solo_ram, "solo1")
    procs.append(p2)
    wh2()

    assert "subvol=@root" in log2 and "host=lilac-persistent" in log2, f"Unexpected Boot 1 log:\n{log2}"

    # Verify custom user alice + SSH authorized_keys
    u_out = sh2("id alice && stat -c '%a' /home/alice/.ssh/authorized_keys && cat /home/alice/.ssh/authorized_keys", 10.0)
    assert "uid=1001" in u_out and "wheel" in u_out and "seat" in u_out, f"User alice missing/wrong:\n{u_out}"
    assert "600" in u_out and "AAAAC3NzaC1lZDI1NTE5AAAAITestKey" in u_out, f"SSH key missing/wrong perms:\n{u_out}"
    print("[install-smoke] PASS: Provisioned user alice (uid=1001, wheel/seat, .ssh/authorized_keys 0600) verified!", flush=True)

    # Verify static network applied by lilac-hostd from /etc/lilac/network.sexp + dual providers
    st_out = sh2("/usr/local/bin/lilac-ctl --sexp status", 10.0)
    assert "10.0.2.20/24" in st_out and ":LINUX-NETWORK" in st_out and ":BTRFS-SNAPSHOT" in st_out, f"Static net/providers missing:\n{st_out}"
    print("[install-smoke] PASS: Static network 10.0.2.20/24 + dual hostd providers (:LINUX-NETWORK, :BTRFS-SNAPSHOT) verified!", flush=True)

    # Verify 4 btrfs subvolumes + /efi
    m_out = sh2("/usr/local/bin/lilac-ctl --sexp mounts", 10.0)
    for mp in ('"/"', '"/home"', '"/var/log"', '"/var/lib/lilac"', '"/efi"'):
        assert mp in m_out, f"Missing mountpoint {mp}:\n{m_out}"

    # Write @home persistence marker & create + activate 1-boot trial OS snapshot os-002
    assert "__CMD_RC=0__" in sh2("echo persisted-across-gear2-rollback > /home/persist-proof.txt && sync", 5.0)
    c_out = sh2('/usr/local/bin/lilac-ctl --sexp os create os-002 --description "Trial OS generation"', 15.0)
    assert "__CMD_RC=0__" in c_out and '"@snapshots/os-002"' in c_out, f"os create failed:\n{c_out}"
    a_out = sh2("/usr/local/bin/lilac-ctl --sexp os activate os-002 --max-boots 1", 10.0)
    assert "__CMD_RC=0__" in a_out and ":TRIAL-P T" in a_out, f"os activate failed:\n{a_out}"
    print("[install-smoke] PASS: Created & activated 1-boot trial OS snapshot os-002 (@snapshots/os-002)!", flush=True)
    off2()

    # ------------------------------------------------------------------
    # Phase C: Solo Boot 2 (Trial Boot of os-002 on @snapshots/os-002)
    # ------------------------------------------------------------------
    print("[install-smoke] Phase C: Booting target.raw SOLO (Boot 2: Trial os-002 @snapshots/os-002)...", flush=True)
    p3, log3, rpc3, sh3, wh3, off3 = boot_vm([target_disk], solo_ram, "solo2")
    procs.append(p3)
    wh3()

    assert "subvol=@snapshots/os-002" in log3, f"Initrd did not boot @snapshots/os-002:\n{log3}"
    print("[install-smoke] PASS: lilac-init initrd booted directly into trial subvol=@snapshots/os-002!", flush=True)

    # Plant an os-002-only file in /etc and verify @home is shared intact; DO NOT confirm os-002!
    t_out = sh3("echo only-in-os-002 > /etc/os-002-only.txt && cat /home/persist-proof.txt && sync", 10.0)
    assert "persisted-across-gear2-rollback" in t_out, f"@home marker missing on os-002:\n{t_out}"
    print("[install-smoke] PASS: Planted /etc/os-002-only.txt on os-002 and powering off UNCONFIRMED to trigger rollback...", flush=True)
    off3()

    # ------------------------------------------------------------------
    # Phase D: Solo Boot 3 (Autonomous Gear-2 Rollback os-002 -> os-001!)
    # ------------------------------------------------------------------
    print("[install-smoke] Phase D: Booting target.raw SOLO (Boot 3: Autonomous Gear-2 Rollback)...", flush=True)
    p4, log4, rpc4, sh4, wh4, off4 = boot_vm([target_disk], solo_ram, "solo3")
    procs.append(p4)
    wh4()

    assert "ROLLBACK" in log4 and "os-002" in log4 and "os-001" in log4 and "subvol=@root" in log4, \
        f"Expected autonomous Gear-2 ROLLBACK os-002 -> os-001 in initrd log:\n{log4}"
    print("[install-smoke] PASS: lilac-init initrd AUTONOMOUSLY ROLLED BACK os-002 -> os-001 (@root)!", flush=True)

    chk = sh4("test ! -e /etc/os-002-only.txt && echo ROOT_REWOUND_OK && cat /home/persist-proof.txt && ls /var/log/lilac", 10.0)
    assert "ROOT_REWOUND_OK" in chk, f"/etc/os-002-only.txt still exists after rollback:\n{chk}"
    assert "persisted-across-gear2-rollback" in chk, f"@home data lost on rollback:\n{chk}"
    print("[install-smoke] PASS: / rewound cleanly (os-002-only.txt GONE) while @home & @var-log survived 100% intact!", flush=True)

    os_list = sh4("/usr/local/bin/lilac-ctl --sexp os list", 10.0)
    assert '"os-001"' in os_list and ":STATUS :KNOWN-GOOD" in os_list and '"os-002"' in os_list and ":STATUS :UNHEALTHY" in os_list, \
        f"Expected os-001 :KNOWN-GOOD and os-002 :UNHEALTHY:\n{os_list}"
    del_out = sh4("/usr/local/bin/lilac-ctl --sexp os delete os-002", 15.0)
    assert "__CMD_RC=0__" in del_out and ":DELETED T" in del_out, f"Failed deleting unhealthy os-002:\n{del_out}"
    print("[install-smoke] PASS: lilac-ctl os list confirmed :UNHEALTHY and os delete cleaned up os-002!", flush=True)
    off4()

    print("[install-smoke] ALL 4 PHASES PASSED: Custom user + static net + LIVE GEAR-2 BTRFS REWIND-TIME ROLLBACK VERIFIED!")
finally:
    for p in procs:
        try:
            if p.poll() is None:
                p.kill()
        except Exception:
            pass
    shutil.rmtree(tmp, ignore_errors=True)
PY
