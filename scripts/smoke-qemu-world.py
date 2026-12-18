#!/usr/bin/env python3
"""Test an installed Btrfs system and a personal Save World, entirely in QEMU.

Only a private sparse disk is writable. The supplied hardware image is always
opened with snapshot=on. No network adapter, shared directory or host disk is
passed through. Guest startup uses a serial shell so failures stay observable.
"""
import argparse
import json
import os
from pathlib import Path
import select
import shutil
import subprocess as sp
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
FIXTURES = ROOT / "tests/world-guest"


def run(*cmd):
    sp.run(cmd, check=True, stdin=sp.DEVNULL)


def boot_files(image, tmp):
    """Extract the kernel and the two ordered initrds without mounting the disk."""
    table = json.loads(sp.check_output(["sfdisk", "-J", image]))["partitiontable"]
    offset = table["partitions"][0]["start"] * table.get("sectorsize", 512)
    esp = f"{image}@@{offset}"
    entry = sp.check_output(["mtype", "-i", esp, "::/loader/entries/*.conf"], text=True)
    lines = [line.split() for line in entry.splitlines() if line.strip()]
    kernel = tmp / "vmlinuz"
    run("mcopy", "-i", esp, "::" + next(row[1] for row in lines if row[0] == "linux"), kernel)
    initrd = tmp / "initrd"
    with initrd.open("wb") as out:
        for row in lines:
            if row[0] == "initrd" and "microcode" not in row[1]:
                sp.run(["mtype", "-i", esp, "::" + row[1]], stdout=out, check=True)
    return kernel, initrd


def payload(tmp, init_dir, bundle, herbarium=None):
    src = tmp / "fixtures"
    shutil.copytree(FIXTURES, src)
    shutil.copy2(ROOT / "tests/test-world-storage.lisp", src)
    for name in ("lilac-install", "lilac-ctl", "lilac-hostd", "lilac-auth", "lilac-build"):
        shutil.copy2(BUILD / name, src)
    for name in ("cl-init", "lilac-spawn"):
        shutil.copy2(init_dir / "build" / name, src)
    extra = ROOT / "image/hardware/mkosi.extra"
    shutil.copy2(extra / "etc/lilac/policy.sexp", src)
    shutil.copy2(extra / "var/lib/lilac/generations/desktop/gen-001/generation.sexp", src)
    shutil.copy2(bundle, src / "gen-001.tar.zst")
    if herbarium:
        shutil.copy2(herbarium, src / "herbariumd")
    disk = tmp / "payload.raw"
    with disk.open("wb") as out:
        out.truncate(512 * 1024**2)
    run("mkfs.ext4", "-q", "-d", src, disk)
    return disk


def drive(name, path, flags):
    if not path.is_file() or "," in str(path):
        raise ValueError(f"Expected regular disk image with no comma in its path: {path}")
    return ["-drive", f"if=none,id={name},format=raw,file={path}{flags}",
            "-device", f"virtio-blk-pci,drive={name},serial=world-{name}"]


def phase(name, live, target, data, boot, timeout):
    kernel, initrd = boot
    installing = name == "install"
    disks = drive("live", live, ",snapshot=on") if installing else []
    disks += drive("target", target, "") + drive("fixtures", data, ",readonly=on")
    root = "ext4" if installing else "btrfs rootflags=subvol=@root"
    opts = (f"console=ttyS0,115200n8 root=/dev/vda2 rootfstype={root} rw "
            "lilac.real_init=/bin/bash loglevel=3 lilac.world_smoke=1")
    kvm = ["-enable-kvm", "-cpu", "host"] if os.access("/dev/kvm", os.R_OK | os.W_OK) else []
    cmd = ["qemu-system-x86_64", *kvm, "-machine", "q35", "-m", "2304M", "-smp", "2",
           "-display", "none", "-nic", "none", "-no-reboot", "-serial", "stdio", "-monitor", "none",
           *disks, "-kernel", kernel, "-initrd", initrd, "-append", opts]
    print(f"[world] {name}", flush=True)
    with sp.Popen(cmd, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.STDOUT) as proc:
        started = time.monotonic()
        sent = False
        output = bytearray()
        try:
            while time.monotonic() - started < timeout:
                if select.select([proc.stdout], [], [], 0.5)[0]:
                    chunk = os.read(proc.stdout.fileno(), 32768)
                    if not chunk:
                        break
                    output.extend(chunk)
                    if sent:
                        print(chunk.decode(errors="replace").replace("\r", ""), end="", flush=True)
                if not sent and b"Switching root" in output:
                    time.sleep(0.6)
                    dev = "vdc" if installing else "vdb"
                    line = (f"stty -echo; export PATH=/usr/local/bin:/usr/bin:/usr/sbin; "
                            f"mkdir -p /run/world && mount -o ro /dev/{dev} /run/world && "
                            f"/bin/bash /run/world/main.sh {name}; rc=$?; sync; "
                            "printf '\\nWORLD_DONE=%d\\n' \"$rc\"\n")
                    proc.stdin.write(line.encode())
                    proc.stdin.flush()
                    sent = True
                if b"WORLD_DONE=0\r" in output or b"WORLD_DONE=0\n" in output:
                    return
                if b"WORLD_DONE=" in output and any(
                        b"WORLD_DONE=" + str(n).encode() in output for n in range(1, 10)):
                    break
            raise RuntimeError(f"{name} did not pass:\n{output[-2000:].decode(errors='replace')}")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except sp.TimeoutExpired:
                    proc.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path, nargs="?",
                        default=ROOT / "image/hardware/mkosi.output/lilac-hardware.raw")
    parser.add_argument("--lilac-init", type=Path, default=ROOT.parent / "lilac-init")
    parser.add_argument("--herbarium", type=Path,
                        help="Also exercise the real registry server on guest loopback")
    parser.add_argument("--timeout", type=int, default=360, help="seconds per boot")
    args = parser.parse_args()
    live = args.image.resolve(strict=True)
    if not live.is_file():
        raise ValueError("Pass a regular raw hardware image")
    with tempfile.TemporaryDirectory(dir=BUILD, prefix="world-qemu-") as directory:
        tmp = Path(directory)
        target = tmp / "target.raw"
        with target.open("xb") as out:
            out.truncate(12 * 1024**3)
        boot = boot_files(live, tmp)
        data = payload(tmp, args.lilac_init, BUILD / "gen-001.tar.zst", args.herbarium)
        for name in ("install", "save", "restore"):
            phase(name, live, target, data, boot, args.timeout)
    print("[world] PASS")


if __name__ == "__main__":
    main()
