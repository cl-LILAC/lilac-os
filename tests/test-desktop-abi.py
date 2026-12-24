#!/usr/bin/env python3
"""Unit and integration tests for scripts/check-desktop-abi.py."""
from __future__ import annotations

import importlib.util
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

LILAC_OS_ROOT = Path(__file__).resolve().parent.parent
CHECKER_PATH = LILAC_OS_ROOT / "scripts/check-desktop-abi.py"

spec = importlib.util.spec_from_file_location("check_desktop_abi", CHECKER_PATH)
assert spec is not None and spec.loader is not None
abi = importlib.util.module_from_spec(spec)
spec.loader.exec_module(abi)

passed = 0
failed = 0


def check(label: str, cond: bool, detail: str = "") -> None:
    global passed, failed
    if cond:
        passed += 1
        print(f"  [PASS] {label}")
    else:
        failed += 1
        print(f"  [FAIL] {label}" + (f" ({detail})" if detail else ""))


def readelf_needed(path: Path) -> list[str]:
    out = subprocess.check_output(["readelf", "-d", str(path)], text=True)
    res: list[str] = []
    for line in out.splitlines():
        if "(NEEDED)" in line and "[" in line and "]" in line:
            res.append(line.split("[", 1)[1].split("]", 1)[0])
    return res


def main() -> int:
    print("Running desktop ELF DT_NEEDED & image-manifest ABI contract tests...")

    # 1. Real lilac-os manifests must satisfy HOST_ABI_CONTRACT
    manifest_errs = abi.check_manifests(LILAC_OS_ROOT)
    check("Real lilac-os manifests satisfy HOST_ABI_CONTRACT", not manifest_errs, str(manifest_errs))

    # 2. Manifest drift detection catches a missing package in mkosi.conf / reform / Containerfile
    with tempfile.TemporaryDirectory(prefix="lilac-abi-manifest-") as td:
        tmp = Path(td)
        for rel in (
            "image/hardware/mkosi.conf",
            "image/desktop/mkosi.conf",
            "scripts/build-reform2-image.sh",
            "containers/Containerfile.arm64-builder",
        ):
            dst = tmp / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(LILAC_OS_ROOT / rel, dst)
        # Drop libngtcp2 from hardware mkosi.conf and libopus0 from reform script
        hw = tmp / "image/hardware/mkosi.conf"
        hw.write_text(hw.read_text(encoding="utf-8").replace("    libngtcp2\n", ""), encoding="utf-8")
        ref = tmp / "scripts/build-reform2-image.sh"
        ref.write_text(ref.read_text(encoding="utf-8").replace("libopus0", ""), encoding="utf-8")
        drift = abi.check_manifests(tmp)
        check("Manifest drift catches missing libngtcp2 in hardware/mkosi.conf",
              any("image/hardware/mkosi.conf" in e and "libngtcp2" in e for e in drift), str(drift))
        check("Manifest drift catches missing libopus0 in build-reform2-image.sh",
              any("build-reform2-image.sh" in e and "libopus0" in e for e in drift), str(drift))

    # 3. Synthetic ELF audit rules (good, undeclared DT_NEEDED, forbidden Wayland, missing $ORIGIN, wrong arch)
    good_records = {
        "build/libhal_kms.so": {
            "machine": 62,
            "needed": ["libdrm.so.2", "libgbm.so.1", "libseat.so.1", "libEGL.so.1", "libGLESv2.so.2", "libc.so.6"],
            "rpaths": [],
        },
        "build/libgenerix_quic.so": {
            "machine": 62,
            "needed": ["libngtcp2.so.16", "libngtcp2_crypto_gnutls.so.8", "libgnutls.so.30", "libc.so.6"],
            "rpaths": [],
        },
        "build/generix-stream": {
            "machine": 62,
            "needed": ["libgenerix_quic.so", "liblz4.so.1", "libavcodec.so.63", "libavutil.so.61",
                       "libswscale.so.10", "libopus.so.0", "libwayland-client.so.0", "libxkbcommon.so.0",
                       "libm.so.6", "libc.so.6"],
            "rpaths": ["$ORIGIN"],
        },
        "lib/libsameboy.so": {
            "machine": 62,
            "needed": ["libc.so.6", "libm.so.6"],
            "rpaths": [],
        },
        "build/libgenerix_gbc.so": {
            "machine": 62,
            "needed": ["libsameboy.so", "libm.so.6", "libc.so.6"],
            "rpaths": ["$ORIGIN/../lib"],
        },
    }
    errs = abi.audit_desktop_elfs(good_records, "x86_64")
    check("Valid x86_64 desktop ELF set passes DT_NEEDED + $ORIGIN audit", not errs, str(errs))

    bad_dep = dict(good_records)
    bad_dep["build/libmystery.so"] = {"machine": 62, "needed": ["libunexpected_foo.so.9", "libc.so.6"], "rpaths": []}
    errs = abi.audit_desktop_elfs(bad_dep, "x86_64")
    check("Undeclared host DT_NEEDED fails loudly",
          any("libunexpected_foo.so.9" in e for e in errs), str(errs))

    bad_kms = dict(good_records)
    bad_kms["build/libhal_kms.so"] = {
        "machine": 62,
        "needed": ["libdrm.so.2", "libwayland-server.so.0", "libc.so.6"],
        "rpaths": [],
    }
    errs = abi.audit_desktop_elfs(bad_kms, "x86_64")
    check("Forbidden Wayland linkage in libhal_kms.so fails loudly",
          any("forbidden linkage" in e and "libwayland-server.so.0" in e for e in errs), str(errs))

    bad_quic = dict(good_records)
    bad_quic["build/libgenerix_quic.so"] = {
        "machine": 62,
        "needed": ["libngtcp2.so.16", "libwlroots-0.20.so", "libc.so.6"],
        "rpaths": [],
    }
    errs = abi.audit_desktop_elfs(bad_quic, "x86_64")
    check("Forbidden wlroots linkage in libgenerix_quic.so fails loudly",
          any("forbidden linkage" in e and "libwlroots-0.20.so" in e for e in errs), str(errs))

    bad_rpath = dict(good_records)
    bad_rpath["build/generix-stream"] = {
        "machine": 62,
        "needed": ["libgenerix_quic.so", "libc.so.6"],
        "rpaths": [],
    }
    errs = abi.audit_desktop_elfs(bad_rpath, "x86_64")
    check("Bundled sibling library without $ORIGIN RPATH fails loudly",
          any("$ORIGIN" in e and "libgenerix_quic.so" in e for e in errs), str(errs))

    bad_arch = {
        "build/libgenerix_quic.so": {
            "machine": 183,  # aarch64 inside x86_64 audit
            "needed": ["libngtcp2.so.16", "libc.so.6"],
            "rpaths": [],
        }
    }
    errs = abi.audit_desktop_elfs(bad_arch, "x86_64")
    check("Mismatched ELF machine architecture fails loudly",
          any("machine 183" in e for e in errs), str(errs))

    # 4. Cross-check pure-Python ELF64 parser against `readelf -d` on real compiled ELFs
    if shutil.which("readelf"):
        candidates: list[Path] = []
        for search_dir in (
            LILAC_OS_ROOT / "build",
            LILAC_OS_ROOT.parent / "generix/build",
            LILAC_OS_ROOT.parent / "generix-wt-stream-deps/build",
        ):
            if search_dir.is_dir():
                for p in sorted(search_dir.iterdir()):
                    if p.is_file() and not p.is_symlink():
                        try:
                            if p.read_bytes()[:4] == b"\x7fELF":
                                candidates.append(p)
                        except OSError:
                            pass
        if candidates:
            mismatches = []
            for p in candidates[:20]:
                parsed = abi.parse_elf64_dynamic(p.read_bytes())
                expected = readelf_needed(p)
                if parsed["needed"] != expected:
                    mismatches.append((p.name, parsed["needed"], expected))
            check(f"Pure-Python ELF64 DT_NEEDED parser matches readelf -d on {min(len(candidates), 20)} real ELFs",
                  not mismatches, str(mismatches))
        else:
            print("  [SKIP] No local built ELFs found for readelf cross-check")

    # 5. CLI --check-manifests smoke test
    cli_rc = abi.main(["--check-manifests", "--lilac-os-root", str(LILAC_OS_ROOT)])
    check("CLI --check-manifests exits 0 on real lilac-os repo", cli_rc == 0)

    print(f"\nDesktop ABI audit tests: {passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
