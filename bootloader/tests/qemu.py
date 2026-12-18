"""Drive OVMF's serial console and inspect the persisted FAT state between boots."""
import os
from pathlib import Path
import re
import select
import shutil
import subprocess as sp
import sys
from time import monotonic

work = Path(sys.argv[1])
esp = work / "esp.img"
state_path = "::/EFI/lilac/trial.dat"
manifest_path = "::/EFI/lilac/boot.sexp"
armed = (work / "armed.dat").read_bytes()
spent = (work / "spent.dat").read_bytes()
good = "os-world-001"
trial = "os-world-002"
recovery = "Recovery Environment"


def firmware():
    if "OVMF_CODE" in os.environ and "OVMF_VARS" in os.environ:
        return Path(os.environ["OVMF_CODE"]), Path(os.environ["OVMF_VARS"])
    if "OVMF_CODE" in os.environ or "OVMF_VARS" in os.environ:
        sys.exit("Specify OVMF_CODE and OVMF_VARS together")
    for path in ["/usr/share/edk2/x64/OVMF_CODE.4m.fd",
                 "/usr/share/edk2/x64/OVMF_CODE.fd",
                 "/usr/share/OVMF/OVMF_CODE_4M.fd",
                 "/usr/share/OVMF/OVMF_CODE.fd"]:
        code, template = Path(path), Path(path.replace("CODE", "VARS"))
        if code.is_file() and template.is_file():
            return code, template
    sys.exit("Set OVMF_CODE and OVMF_VARS to a matching non-Secure-Boot pair")


def write_esp(path, data):
    sp.run(["mcopy", "-o", "-i", esp, "-", path], input=data, check=True)


code, template = firmware()
accel = ["-accel", "kvm", "-cpu", "host"] if os.access("/dev/kvm", os.R_OK | os.W_OK) \
    else ["-accel", "tcg", "-cpu", "max"]


def run(case, target, expected, keys=b"", marker="", readonly=False):
    # Each boot gets fresh NVRAM. Only the ESP can carry the trial across poweroff.
    nvram = shutil.copyfile(template, work / "vars.fd")
    args = ["qemu-system-x86_64", "-machine", "q35", *accel, "-m", "512", "-smp", "1",
            "-display", "none", "-vga", "none", "-monitor", "none", "-serial", "stdio",
            "-nic", "none", "-no-reboot",
            "-drive", f"if=pflash,format=raw,readonly=on,file={code}",
            "-drive", f"if=pflash,format=raw,file={nvram}",
            "-drive", f"if=virtio,format=raw,file={esp}" + (",readonly=on" if readonly else "")]
    print(f"[{case}] expecting {target}", flush=True)
    deadline = monotonic() + 60
    serial = bytearray()
    with sp.Popen(args, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.STDOUT) as vm:
        try:
            while monotonic() < deadline:
                if not select.select([vm.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(vm.stdout.fileno(), 4096)
                if not chunk:
                    break
                serial.extend(chunk)
                if keys and b"Boot in " in serial:
                    vm.stdin.write(keys)
                    vm.stdin.flush()
                    keys = b""
            else:
                sys.exit("Timed out waiting for guest poweroff")
            if vm.wait(timeout=5):
                sys.exit(f"QEMU exited {vm.returncode}")
        finally:
            if vm.poll() is None:
                vm.kill()
            log = re.sub(rb"\x1b\[[0-9;?=]*[a-zA-Z]", b"", serial).decode(errors="replace")
            (work.parent / f"{case}.log").write_text(log)
            print(log[-1800:], flush=True)
    menu, countdown, handoff = log.partition("Boot in ")
    for needle in ["LILAC Boot", good, trial, recovery, "[default]", "[active]"]:
        if needle not in menu:
            sys.exit(f"{case}: missing menu item {needle!r}")
    if not countdown or marker not in log or keys:
        sys.exit(f"{case}: missing countdown, marker or input")
    starts = re.findall(r"^  Starting ([^\r\n]+)", handoff, re.MULTILINE)
    intended = [trial, good] if case == "missing-kernel" else [target]
    if starts != intended:
        sys.exit(f"{case}: handoffs {starts!r}, expected {intended!r}")
    receipt = "Trial attempt recorded"
    if handoff.count(receipt) != int(case in {"trial", "missing-kernel"}):
        sys.exit(f"{case}: unexpected number of trial attempts")
    if receipt in handoff and handoff.index(receipt) > handoff.index("  Starting "):
        sys.exit(f"{case}: late counter write")
    line = next((s for s in log.splitlines() if "LILAC PID1" in s), "")
    if target == recovery:
        valid = "PID1 [rescue]" in line and "lilac.recovery=1" in line and "rootflags=" not in line
    else:
        valid = "PID1 [system]" in line and f"rootflags=subvol=@snapshots/{target}" in line.split()
    if not valid:
        sys.exit(f"{case}: wrong initramfs or kernel command line: {line!r}")
    state = sp.check_output(["mtype", "-i", esp, state_path])
    if state != expected:
        sys.exit(f"{case}: expected {expected!r}, found {state!r}")


write_esp(state_path, armed)
run("trial", trial, spent, marker="Trial attempt recorded, remaining 0")
run("fallback", good, spent, marker="Falling back to known good")
run("skip-exhausted", recovery, spent, keys=b"\x1b[B\r")
write_esp(state_path, armed)
run("recovery", recovery, armed, keys=b"r")
run("manual", good, armed, keys=b"\x1b[A\r")
run("read-only", good, armed, readonly=True, marker="Trial state write failed")
write_esp(manifest_path, (work / "missing.sexp").read_bytes())
run("missing-kernel", good, spent, marker="Trying known good")
# Model a separate post-confirmation boot with a stale, exhausted counter.
write_esp(manifest_path, (work / "confirmed.sexp").read_bytes())
run("confirmed", trial, spent, marker=f"{trial}  [active]  [known good]")
print("LILAC Boot QEMU/OVMF smoke passed")
