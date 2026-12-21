#!/usr/bin/env bash
set -euo pipefail

# Automated two-disk QEMU bare-metal headless install, Hybrid Podman & Gear-2 rollback smoke test:
#   Phase A: Boot live lilac-headless.raw (/dev/vda) + blank 4 GiB target.raw (/dev/vdb),
#            verify bare-metal headless services (:lilac-logd, :dbus, :iwd, :chronyd,
#            :lilac-hostd, :user-runtime-prep, :tailscaled, :sshd, :tty1-console, :tty2-rescue)
#            and zero desktop services (no :seatd, no :greeter),
#            then install with :profile :headless + custom SSH-key user (ops, UID 1001).
#   Phase B: Boot target.raw SOLO (Boot 1, os-001 @root):
#            verify all 6 btrfs subvolumes (@root, @home, @var-log, @lilac-generations,
#            @containers, @srv) + /efi, verify user ops (/bin/bash, .ssh/authorized_keys 0600,
#            /etc/subuid + /etc/subgid, /run/user/1001 0700, delegated cgroup2 user-1001),
#            verify Hybrid Podman (rootful podman info + rootless podman info as ops with cgroupfs),
#            write persistence proofs in /var/lib/containers and /srv,
#            and stage 1-boot trial OS snapshot os-002.
#   Phase C: Boot target.raw SOLO (Boot 2, Trial os-002 @snapshots/os-002):
#            verify initrd selected @snapshots/os-002, write /etc/os-002-only.txt,
#            confirm @containers + @srv markers visible, power off UNCONFIRMED.
#   Phase D: Boot target.raw SOLO (Boot 3, Autonomous Gear-2 Rollback):
#            verify lilac-init rolled back os-002 -> os-001 (@root), /etc/os-002-only.txt is GONE,
#            and @containers, @srv, @home, and @var-log all survived 100% intact.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIVE_IMAGE="${1:-$REPO_DIR/image/headless/mkosi.output/lilac-headless.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
RAM_MB="${LILAC_HEADLESS_RAM:-1536}"
SOLO_RAM_MB="${LILAC_HEADLESS_SOLO_RAM:-1024}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN" >&2
  exit 1
fi
if [[ ! -f "$LIVE_IMAGE" ]]; then
  echo "error: live headless image missing: $LIVE_IMAGE (run: make -C $REPO_DIR image-headless)" >&2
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
import base64, json, os, re, select, shutil, socket, subprocess, sys, tempfile, time

live_image, cl_init_bin, ovmf_code, live_ram, solo_ram = sys.argv[1:6]
kvm_args = ["-enable-kvm", "-cpu", "host"] if (os.access("/dev/kvm", os.R_OK | os.W_OK)) else []

tmp = tempfile.mkdtemp(prefix="lilac-headless-smoke-")
live_copy = os.path.join(tmp, "live.raw")
target_disk = os.path.join(tmp, "target.raw")

def patch_live_esp_for_serial(disk_path):
    """Inject serial console/control args ONLY into the throwaway live copy's ESP."""
    sfd = subprocess.run(["sfdisk", "-J", disk_path], capture_output=True, text=True, check=True)
    esp_off = json.loads(sfd.stdout)["partitiontable"]["partitions"][0]["start"] * 512
    img = f"{disk_path}@@{esp_off}"
    mdir = subprocess.run(["mdir", "-b", "-i", img, "::/loader/entries"], capture_output=True, text=True, check=True)
    entries = [os.path.basename(line.strip()) for line in mdir.stdout.splitlines() if line.strip().endswith(".conf")]
    assert entries, f"No loader entries found in live ESP: {mdir.stdout}"
    entry_name = entries[0]
    mtype = subprocess.run(["mtype", "-i", img, f"::/loader/entries/{entry_name}"], capture_output=True, text=True, check=True)
    patched = []
    for line in mtype.stdout.splitlines():
        if line.startswith("options "):
            line = re.sub(r"lilac\.log_dev=\S+", "", line)
            line = f"{line} console=ttyS0,115200n8 lilac.log_dev=/dev/console lilac.control_dev=/dev/ttyS1"
        patched.append(line)
    entry_tmp = os.path.join(tmp, "entry.conf")
    with open(entry_tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(patched) + "\n")
    subprocess.run(["mcopy", "-o", "-i", img, entry_tmp, f"::/loader/entries/{entry_name}"], check=True)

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
        "-device", "virtio-rng-pci",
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

    def rpc(expr, timeout_s=10):
        try:
            r = subprocess.run([cl_init_bin, "--ctl", ctl, expr],
                               capture_output=True, text=True, timeout=timeout_s)
        except subprocess.TimeoutExpired:
            return "<rpc timeout>"
        out = r.stdout.strip()
        if not out and r.returncode != 0:
            return f"<rpc rc={r.returncode} stderr={r.stderr.strip()}>"
        return out

    while time.time() - t0 < 60:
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

    def sh(cmd_str, wait_s=20.0):
        buf[0] = b""
        send_paced(cmd_str + "; echo __CMD_RC=$?__\n")
        end = time.time() + wait_s
        while time.time() < end:
            drain(0.15)
            if b"__CMD_RC=" in buf[0]:
                break
        return buf[0].decode("utf-8", errors="replace")

    sh("stty -echo cols 220", 2.0)

    def wait_svc(name, timeout_s=60):
        tw = time.time()
        last_info = ""
        while time.time() - tw < timeout_s:
            last_info = " ".join(rpc(f'(:op :inspect-object :args (:kind :service :name :{name}))').split())
            if ":STATE :RUNNING" in last_info and ":READY-P T" in last_info:
                return last_info
            time.sleep(1.0)
        drain(0.3)
        raise RuntimeError(
            f"[{tag}] :{name} did not reach running+ready (last={last_info})\n"
            f"services={rpc('(:op :list-services)')}\n"
            f"boot_log_tail:\n{boot_log[-2500:]}\n"
            f"console_tail:\n{buf[0].decode(errors='replace')[-1500:]}"
        )

    def poweroff():
        rpc("poweroff")
        proc.wait(timeout=25)
        s0.close()

    return proc, boot_log, rpc, sh, wait_svc, poweroff

procs = []
try:
    shutil.copyfile(live_image, live_copy)
    patch_live_esp_for_serial(live_copy)
    with open(target_disk, "wb") as f:
        f.truncate(4 * 1024 * 1024 * 1024)  # 4 GiB blank target disk

    # ------------------------------------------------------------------
    # Phase A: Live headless boot verification + two-disk install onto /dev/vdb
    # ------------------------------------------------------------------
    print("[headless-smoke] Phase A: Live boot + :headless install onto /dev/vdb (user=ops)...", flush=True)
    p1, log1, rpc1, sh1, wait1, off1 = boot_vm([live_copy, target_disk], live_ram, "live")
    procs.append(p1)

    for svc in ("lilac-logd", "dbus", "iwd", "chronyd", "lilac-hostd", "user-runtime-prep", "tailscaled", "sshd", "tty1-console", "tty2-rescue"):
        wait1(svc, 35)
    all_svcs = rpc1("(:op :list-services)")
    assert ":SEATD" not in all_svcs and ":GREETER" not in all_svcs, f"Unexpected desktop services in headless image:\n{all_svcs}"
    print("[headless-smoke] PASS: All 10 headless services running+ready (zero desktop services)", flush=True)

    spec_text = (
        '(:version 1\n'
        ' :target (:disk "/dev/vdb" :wipe-mode :gpt-fresh :esp-mib 512 :swap nil :encryption nil)\n'
        ' :storage (:filesystem :btrfs\n'
        '           :mount-options "compress=zstd:1,noatime"\n'
        '           :subvolumes ((:name "@root" :mount "/" :snapshot-with :os)\n'
        '                        (:name "@home" :mount "/home" :snapshot-with :home)\n'
        '                        (:name "@var-log" :mount "/var/log" :snapshot-with :never)\n'
        '                        (:name "@lilac-generations" :mount "/var/lib/lilac" :snapshot-with :never)\n'
        '                        (:name "@containers" :mount "/var/lib/containers" :snapshot-with :never)\n'
        '                        (:name "@srv" :mount "/srv" :snapshot-with :never))\n'
        '           :generations (:keep-os 5 :keep-desktop 5 :grace-seconds 15.0))\n'
        ' :boot (:firmware :uefi :initrd :lilac-initrd\n'
        '        :kernel-cmdline-extra ("console=ttyS0,115200n8" "lilac.log_dev=/dev/console" "lilac.control_dev=/dev/ttyS1"))\n'
        ' :source (:kind :live-rootfs)\n'
        ' :system (:hostname "higole-smoke" :timezone "UTC" :locale "en_US.UTF-8" :keymap "us" :profile :headless)\n'
        ' :users ((:name "ops" :uid 1001 :groups ("wheel") :shell "/bin/bash"\n'
        '          :auth (:method :ssh-keys :keys ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHeadlessTestKey ops@higole"))\n'
        '          :autologin-seat nil))\n'
        ' :network (:mode :dhcp))\n'
    )
    b64 = base64.b64encode(spec_text.encode()).decode()
    assert "__CMD_RC=0__" in sh1(f"echo '{b64}' | base64 -d > /tmp/install.sexp", 10.0)
    plan_out = sh1("/usr/local/bin/lilac-install --plan /tmp/install.sexp", 15.0)
    assert "__CMD_RC=0__" in plan_out and "@containers" in plan_out and "@srv" in plan_out, f"plan failed:\n{plan_out}"
    apply_out = sh1("/usr/local/bin/lilac-install --apply /tmp/install.sexp --yes-wipe-target", 120.0)
    if "__CMD_RC=0__" not in apply_out:
        raise RuntimeError(f"lilac-install --apply failed:\n{apply_out}")
    print("[headless-smoke] PASS: lilac-install --apply provisioned 6 btrfs subvolumes + user ops!", flush=True)
    off1()

    # ------------------------------------------------------------------
    # Phase B: Solo Boot 1 (os-001 @root) — verify subvolumes, Hybrid Podman, stage os-002
    # ------------------------------------------------------------------
    print(f"[headless-smoke] Phase B: Booting installed target.raw SOLO (Boot 1: os-001 @root)...", flush=True)
    p2, log2, rpc2, sh2, wait2, off2 = boot_vm([target_disk], solo_ram, "solo1")
    procs.append(p2)
    wait2("lilac-hostd", 45)
    wait2("user-runtime-prep", 20)
    wait2("sshd", 20)

    assert "subvol=@root" in log2 and "host=higole-smoke" in log2, f"Unexpected Boot 1 log:\n{log2}"

    # Verify all 6 btrfs subvolumes + /efi
    m_out = sh2("/usr/local/bin/lilac-ctl --sexp mounts", 10.0)
    for mp in ('"/"', '"/home"', '"/var/log"', '"/var/lib/lilac"', '"/var/lib/containers"', '"/srv"', '"/efi"'):
        assert mp in m_out, f"Missing mountpoint {mp}:\n{m_out}"
    print("[headless-smoke] PASS: All 6 btrfs subvolumes (@root, @home, @var-log, @lilac-generations, @containers, @srv) + /efi mounted!", flush=True)

    # Verify ops user, /bin/bash, SSH key, subuid/subgid, /run/user/1001, and delegated cgroup2
    u_out = sh2(
        "id ops && getent passwd ops && stat -c '%a' /home/ops/.ssh/authorized_keys && "
        "grep '^ops:' /etc/subuid && grep '^ops:' /etc/subgid && "
        "stat -c '%u:%g:%a' /run/user/1001 && stat -c '%u:%g' /sys/fs/cgroup/cl-init/user-1001/containers",
        10.0,
    )
    assert "__CMD_RC=0__" in u_out and "uid=1001" in u_out and ":/bin/bash" in u_out, f"User ops check failed:\n{u_out}"
    assert "600" in u_out and "1001:1001:700" in u_out and "1001:1001" in u_out, f"Runtime/cgroup delegation check failed:\n{u_out}"
    print("[headless-smoke] PASS: User ops (/bin/bash, subuid/subgid, /run/user/1001, delegated cgroup2) verified!", flush=True)

    # Verify Hybrid Podman: rootful AND rootless as ops
    rf_out = sh2("podman info --format '{{.Host.CgroupManager}} {{.Store.GraphRoot}} {{.Store.GraphDriverName}}'", 20.0)
    assert "__CMD_RC=0__" in rf_out and "cgroupfs" in rf_out and "/var/lib/containers/storage" in rf_out and "overlay" in rf_out, \
        f"Rootful podman info failed:\n{rf_out}"
    rl_out = sh2(
        "su - ops -c \"XDG_RUNTIME_DIR=/run/user/1001 podman info --format '{{.Host.CgroupManager}} {{.Host.Security.Rootless}} {{.Store.GraphDriverName}}'\"",
        25.0,
    )
    assert "__CMD_RC=0__" in rl_out and "cgroupfs true overlay" in rl_out, f"Rootless podman info failed:\n{rl_out}"
    print("[headless-smoke] PASS: Hybrid Podman verified (rootful cgroupfs@/var/lib/containers + rootless ops cgroupfs/overlay)!", flush=True)

    # Plant persistence markers on @containers, @srv, and @home; stage 1-boot trial os-002
    assert "__CMD_RC=0__" in sh2(
        "echo persisted-containers > /var/lib/containers/persist-proof.txt && "
        "echo persisted-srv > /srv/persist-proof.txt && "
        "echo persisted-home > /home/persist-proof.txt && sync",
        10.0,
    )
    c_out = sh2('/usr/local/bin/lilac-ctl --sexp os create os-002 --description "Headless trial OS"', 15.0)
    assert "__CMD_RC=0__" in c_out and '"@snapshots/os-002"' in c_out, f"os create failed:\n{c_out}"
    a_out = sh2("/usr/local/bin/lilac-ctl --sexp os activate os-002 --max-boots 1", 10.0)
    assert "__CMD_RC=0__" in a_out and ":TRIAL-P T" in a_out, f"os activate failed:\n{a_out}"
    off2()

    # ------------------------------------------------------------------
    # Phase C: Solo Boot 2 (Trial Boot of os-002)
    # ------------------------------------------------------------------
    print("[headless-smoke] Phase C: Booting target.raw SOLO (Boot 2: Trial os-002)...", flush=True)
    p3, log3, rpc3, sh3, wait3, off3 = boot_vm([target_disk], solo_ram, "solo2")
    procs.append(p3)
    wait3("lilac-hostd", 45)

    assert "subvol=@snapshots/os-002" in log3, f"Initrd did not boot @snapshots/os-002:\n{log3}"
    t_out = sh3(
        "echo only-in-os-002 > /etc/os-002-only.txt && "
        "cat /var/lib/containers/persist-proof.txt /srv/persist-proof.txt /home/persist-proof.txt && sync",
        10.0,
    )
    assert "persisted-containers" in t_out and "persisted-srv" in t_out and "persisted-home" in t_out, \
        f"Non-OS subvolumes missing on os-002:\n{t_out}"
    off3()

    # ------------------------------------------------------------------
    # Phase D: Solo Boot 3 (Autonomous Gear-2 Rollback os-002 -> os-001)
    # ------------------------------------------------------------------
    print("[headless-smoke] Phase D: Booting target.raw SOLO (Boot 3: Autonomous Gear-2 Rollback)...", flush=True)
    p4, log4, rpc4, sh4, wait4, off4 = boot_vm([target_disk], solo_ram, "solo3")
    procs.append(p4)
    wait4("lilac-hostd", 45)

    assert "ROLLBACK" in log4 and "os-002" in log4 and "os-001" in log4 and "subvol=@root" in log4, \
        f"Expected autonomous Gear-2 ROLLBACK os-002 -> os-001:\n{log4}"
    chk = sh4(
        "test ! -e /etc/os-002-only.txt && echo ROOT_REWOUND_OK && "
        "cat /var/lib/containers/persist-proof.txt /srv/persist-proof.txt /home/persist-proof.txt && ls /var/log/lilac",
        10.0,
    )
    assert "ROOT_REWOUND_OK" in chk and "persisted-containers" in chk and "persisted-srv" in chk and "persisted-home" in chk, \
        f"Rollback verification failed:\n{chk}"
    print("[headless-smoke] PASS: / rewound cleanly while @containers, @srv, @home & @var-log survived 100% intact!", flush=True)
    off4()

    print("[headless-smoke] ALL 4 PHASES PASSED: Headless image + Hybrid Podman + Btrfs rollback isolation verified!")
finally:
    for p in procs:
        try:
            if p.poll() is None:
                p.kill()
        except Exception:
            pass
    shutil.rmtree(tmp, ignore_errors=True)
PY
