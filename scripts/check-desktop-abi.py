#!/usr/bin/env python3
"""Verify ELF DT_NEEDED host-ABI contracts, forbidden-linkage invariants, and
LILAC OS rootfs image package manifests for Generix desktop generations.

Used both:
  1. In-process by `scripts/lilac-release audit` while streaming .tar.zst bundles.
  2. Standalone against a local build/ or generation directory, a .tar.zst bundle,
     or `--check-manifests` in `make test`.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import re
import struct
import sys
import tarfile
from pathlib import Path, PurePosixPath
from typing import Iterable

SCRIPT_DIR = Path(__file__).resolve().parent
LILAC_OS_ROOT = SCRIPT_DIR.parent

ELF_MACHINES = {"x86_64": 62, "aarch64": 183}

# Single source of truth for host runtime libraries that bundled Generix desktop
# ELFs are permitted to link dynamically (DT_NEEDED).
#
# Each entry maps:
#   patterns:   fnmatch patterns matched against DT_NEEDED sonames
#   arches:     architectures where the soname is valid (defaults to both)
#   arch_pkg:   Arch Linux package name expected in image/{hardware,desktop}/mkosi.conf
#               (None for base/glibc/libstdc++ covered by Arch `base` + `glibc`)
#   debian_rt:  Debian arm64 runtime package name expected in scripts/build-reform2-image.sh
#               (None for essential/base packages installed by mmdebstrap minbase)
#   debian_dev: Debian arm64 -dev package expected in containers/Containerfile.arm64-builder
#               (None when no C shim compiles against headers for it directly)
#   desktop_mkosi: whether image/desktop/mkosi.conf must also list arch_pkg (default True)
HOST_ABI_CONTRACT: list[dict[str, object]] = [
    # Core C / C++ / dynamic loader runtime (always present in base rootfs)
    {"patterns": ["libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2", "librt.so.1", "libutil.so.1"],
     "arch_pkg": "glibc", "debian_rt": None, "debian_dev": None},
    {"patterns": ["ld-linux-x86-64.so.2"], "arches": ("x86_64",),
     "arch_pkg": "glibc", "debian_rt": None, "debian_dev": None},
    {"patterns": ["ld-linux-aarch64.so.1"], "arches": ("aarch64",),
     "arch_pkg": "glibc", "debian_rt": None, "debian_dev": None},
    {"patterns": ["libgcc_s.so.1", "libstdc++.so.6"],
     "arch_pkg": "base", "debian_rt": None, "debian_dev": None},
    {"patterns": ["libzstd.so.1"],
     "arch_pkg": "zstd", "debian_rt": "libzstd1", "debian_dev": "zstd"},
    {"patterns": ["libz.so.1"],
     "arch_pkg": "base", "debian_rt": None, "debian_dev": None},
    {"patterns": ["libpam.so.0"],
     "arch_pkg": "base", "debian_rt": "libpam0g", "debian_dev": "libpam0g-dev"},

    # Display, KMS, EGL/GLES, Wayland, Input, Fonts
    {"patterns": ["libdrm.so.2"],
     "arch_pkg": "libdrm", "debian_rt": "libdrm2", "debian_dev": "libdrm-dev"},
    {"patterns": ["libgbm.so.1", "libEGL.so.1", "libGLESv2.so.2"],
     "arch_pkg": "mesa", "debian_rt": "libgbm1", "debian_dev": "libegl-dev"},
    {"patterns": ["libseat.so.1"],
     "arch_pkg": "seatd", "debian_rt": "libseat1", "debian_dev": "libseat-dev"},
    {"patterns": ["libinput.so.10"],
     "arch_pkg": "libinput", "debian_rt": "libinput10", "debian_dev": "libinput-dev"},
    {"patterns": ["libudev.so.1"],
     "arch_pkg": "base", "debian_rt": "udev", "debian_dev": "libudev-dev"},
    {"patterns": ["libxkbcommon.so.0"],
     "arch_pkg": "libxkbcommon", "debian_rt": "libxkbcommon0", "debian_dev": "libxkbcommon-dev"},
    {"patterns": ["libpixman-1.so.0"],
     "arch_pkg": "pixman", "debian_rt": "libpixman-1-0", "debian_dev": "libpixman-1-dev"},
    {"patterns": ["libwlroots-0.20.so"],
     "arch_pkg": "wlroots0.20", "debian_rt": "libwlroots-0.20", "debian_dev": "libwlroots-0.20-dev"},
    {"patterns": ["libwayland-server.so.0", "libwayland-client.so.0"],
     "arch_pkg": "wayland", "debian_rt": "libwlroots-0.20", "debian_dev": "libwayland-dev"},
    {"patterns": ["libfreetype.so.6"],
     "arch_pkg": "freetype2", "debian_rt": "libfreetype6", "debian_dev": "libfreetype-dev"},

    # Optional / companion Generix shims
    {"patterns": ["libtree-sitter.so.*"],
     "arch_pkg": "tree-sitter", "debian_rt": None, "debian_dev": None, "desktop_mkosi": False},
    {"patterns": ["libssl.so.3", "libcrypto.so.3", "libssl.so.4", "libcrypto.so.4"],
     "arch_pkg": "base", "debian_rt": None, "debian_dev": "libssl-dev"},

    # generix-stream (GXBR v2 over QUIC + LZ4 + VA-API/FFmpeg + Opus)
    {"patterns": ["libngtcp2.so.*"],
     "arch_pkg": "libngtcp2", "debian_rt": "libngtcp2-16", "debian_dev": "libngtcp2-dev"},
    {"patterns": ["libngtcp2_crypto_gnutls.so.*"],
     "arch_pkg": "libngtcp2", "debian_rt": "libngtcp2-crypto-gnutls8", "debian_dev": "libngtcp2-crypto-gnutls-dev"},
    {"patterns": ["libgnutls.so.30"],
     "arch_pkg": "gnutls", "debian_rt": "libgnutls30t64", "debian_dev": "libgnutls28-dev"},
    {"patterns": ["liblz4.so.1"],
     "arch_pkg": "lz4", "debian_rt": "liblz4-1", "debian_dev": "liblz4-dev"},
    {"patterns": ["libopus.so.0"],
     "arch_pkg": "opus", "debian_rt": "libopus0", "debian_dev": "libopus-dev"},
    {"patterns": ["libavcodec.so.*", "libavutil.so.*", "libswscale.so.*"],
     "arch_pkg": "ffmpeg", "debian_rt": "ffmpeg", "debian_dev": "libavcodec-dev"},

    # Optional out-of-process Voyager WPE WebKit 2.54+ daemon (bin/voyager-wpe, build/voyager-wpe)
    {"patterns": ["libWPEWebKit-2.0.so.*", "libwpe-1.0.so.*", "libsoup-3.0.so.*",
                  "libgio-2.0.so.*", "libgobject-2.0.so.*", "libgmodule-2.0.so.*", "libglib-2.0.so.*"],
     "arch_pkg": "wpewebkit", "debian_rt": "libwpewebkit-2.0-1", "debian_dev": "libwpewebkit-2.0-dev",
     "desktop_mkosi": False},

    # Optional out-of-process libmpv -> GXBR v2 video daemon (bin/generix-mpv, build/generix-mpv)
    {"patterns": ["libmpv.so.*"],
     "arch_pkg": "mpv", "debian_rt": "libmpv2", "debian_dev": "libmpv-dev",
     "desktop_mkosi": False},
]

# Architectural zero-Wayland & zero-WebKit/libmpv isolation invariants (enforced on every release).
FORBIDDEN_LINKAGE: dict[str, tuple[str, ...]] = {
    "build/libhal_kms.so": ("libwayland-*", "libwlroots-*", "libWPEWebKit-*", "libwpe-*", "libglib-*", "libmpv*"),
    "build/libgenerix_quic.so": ("libwayland-*", "libwlroots-*"),
    "build/libgenerix_gxbr_client.so": ("libwayland-*", "libwlroots-*"),
    "build/voyager-wpe": ("libgtk-*", "libhal_*"),
    "bin/voyager-wpe": ("libgtk-*", "libhal_*"),
    "build/generix-mpv": ("libwayland-*", "libwlroots-*", "libgtk-*", "libglib-*", "libhal_*"),
    "bin/generix-mpv": ("libwayland-*", "libwlroots-*", "libgtk-*", "libglib-*", "libhal_*"),
}

# Relative directories inside a desktop generation whose ELFs may satisfy sibling DT_NEEDED entries.
BUNDLED_LIB_DIRS = ("build", "lib", "lib/cadrlet")


def _read_cstr(blob: bytes, offset: int) -> str:
    if offset < 0 or offset >= len(blob):
        return ""
    end = blob.find(b"\x00", offset)
    if end == -1:
        end = len(blob)
    return blob[offset:end].decode("utf-8", errors="replace")


def parse_elf64_dynamic(data: bytes) -> dict[str, object]:
    """Parse an ELF64 little-endian binary from raw bytes.

    Returns {"machine": int, "needed": list[str], "rpaths": list[str]}.
    """
    if len(data) < 64 or data[:4] != b"\x7fELF":
        raise ValueError("Not an ELF binary")
    ei_class = data[4]
    ei_data = data[5]
    if ei_class != 2 or ei_data != 1:
        raise ValueError(f"Unsupported ELF class/endianness: class={ei_class}, data={ei_data}")

    e_machine = struct.unpack_from("<H", data, 18)[0]
    e_phoff, e_shoff = struct.unpack_from("<QQ", data, 32)
    e_phentsize, e_phnum, e_shentsize, e_shnum = struct.unpack_from("<HHHH", data, 54)

    needed_offsets: list[int] = []
    rpath_offsets: list[int] = []
    dynstr: bytes | None = None

    # Prefer section headers (SHT_DYNAMIC = 6) because sh_link points directly to .dynstr.
    if e_shoff and e_shnum and e_shentsize >= 64:
        sections: list[tuple[int, int, int, int]] = []
        for i in range(e_shnum):
            off = e_shoff + i * e_shentsize
            if off + 64 > len(data):
                break
            sh_type = struct.unpack_from("<I", data, off + 4)[0]
            sh_offset, sh_size = struct.unpack_from("<QQ", data, off + 24)
            sh_link = struct.unpack_from("<I", data, off + 40)[0]
            sections.append((sh_type, sh_offset, sh_size, sh_link))

        for sh_type, sh_offset, sh_size, sh_link in sections:
            if sh_type == 6:  # SHT_DYNAMIC
                if 0 <= sh_link < len(sections):
                    _, str_off, str_sz, _ = sections[sh_link]
                    dynstr = data[str_off:str_off + str_sz]
                pos = sh_offset
                limit = min(len(data), sh_offset + sh_size)
                while pos + 16 <= limit:
                    d_tag, d_val = struct.unpack_from("<qQ", data, pos)
                    pos += 16
                    if d_tag == 0:  # DT_NULL
                        break
                    elif d_tag == 1:  # DT_NEEDED
                        needed_offsets.append(d_val)
                    elif d_tag in (15, 29):  # DT_RPATH, DT_RUNPATH
                        rpath_offsets.append(d_val)
                break

    # Fallback for section-stripped ELFs: walk PT_DYNAMIC (2) and map DT_STRTAB via PT_LOAD (1).
    if dynstr is None and e_phoff and e_phnum and e_phentsize >= 56:
        loads: list[tuple[int, int, int]] = []
        pt_dyn: tuple[int, int] | None = None
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            if off + 56 > len(data):
                break
            p_type = struct.unpack_from("<I", data, off)[0]
            p_offset, p_vaddr, _p_paddr, p_filesz = struct.unpack_from("<QQQQ", data, off + 8)
            if p_type == 1:
                loads.append((p_vaddr, p_offset, p_filesz))
            elif p_type == 2:
                pt_dyn = (p_offset, p_filesz)
        if pt_dyn is not None:
            needed_offsets.clear()
            rpath_offsets.clear()
            strtab_va = None
            strsz = 0
            pos, sz = pt_dyn
            limit = min(len(data), pos + sz)
            while pos + 16 <= limit:
                d_tag, d_val = struct.unpack_from("<qQ", data, pos)
                pos += 16
                if d_tag == 0:
                    break
                elif d_tag == 1:
                    needed_offsets.append(d_val)
                elif d_tag in (15, 29):
                    rpath_offsets.append(d_val)
                elif d_tag == 5:  # DT_STRTAB
                    strtab_va = d_val
                elif d_tag == 10:  # DT_STRSZ
                    strsz = d_val
            if strtab_va is not None:
                for p_vaddr, p_offset, p_filesz in loads:
                    if p_vaddr <= strtab_va < p_vaddr + p_filesz:
                        file_off = p_offset + (strtab_va - p_vaddr)
                        end_off = file_off + strsz if strsz else p_offset + p_filesz
                        dynstr = data[file_off:min(len(data), end_off)]
                        break

    needed: list[str] = []
    rpaths: list[str] = []
    if dynstr is not None:
        needed = [_read_cstr(dynstr, o) for o in needed_offsets]
        needed = [s for s in needed if s]
        for o in rpath_offsets:
            val = _read_cstr(dynstr, o)
            if val:
                rpaths.extend(p for p in val.split(":") if p)

    return {"machine": e_machine, "needed": needed, "rpaths": rpaths}


def _soname_allowed(soname: str, arch: str) -> bool:
    for entry in HOST_ABI_CONTRACT:
        arches = entry.get("arches", ("x86_64", "aarch64"))
        if arch not in arches:  # type: ignore[operator]
            continue
        for pat in entry["patterns"]:  # type: ignore[index]
            if fnmatch.fnmatchcase(soname, pat):
                return True
    return False


def audit_desktop_elfs(
    elf_records: dict[str, dict[str, object]],
    arch: str,
) -> list[str]:
    """Validate all ELF records {rel_path: parse_elf64_dynamic(bytes)} for a desktop bundle.

    Returns a list of human-readable error strings (empty list means PASS).
    """
    if arch not in ELF_MACHINES:
        return [f"Unsupported architecture: {arch}"]

    errors: list[str] = []
    want_machine = ELF_MACHINES[arch]

    # Collect bundled sibling libraries (e.g. lib/libsameboy.so, build/libgenerix_quic.so).
    bundled_libs: dict[str, set[str]] = {}
    for rel in elf_records:
        parent = str(PurePosixPath(rel).parent)
        name = PurePosixPath(rel).name
        if parent in BUNDLED_LIB_DIRS and ".so" in name:
            bundled_libs.setdefault(name, set()).add(parent)

    for rel, info in sorted(elf_records.items()):
        machine = info["machine"]
        needed: list[str] = info["needed"]  # type: ignore[assignment]
        rpaths: list[str] = info["rpaths"]  # type: ignore[assignment]

        if machine != want_machine:
            errors.append(f"{rel}: ELF machine {machine} != expected {want_machine} for {arch}")

        # 1. Check forbidden linkage invariants
        for target_rel, bad_pats in FORBIDDEN_LINKAGE.items():
            if rel == target_rel or rel.endswith("/" + target_rel) or PurePosixPath(rel).name == PurePosixPath(target_rel).name:
                if rel == target_rel or PurePosixPath(rel).name == PurePosixPath(target_rel).name:
                    for soname in needed:
                        for pat in bad_pats:
                            if fnmatch.fnmatchcase(soname, pat):
                                errors.append(
                                    f"{rel}: forbidden linkage to {soname!r} (matches {pat!r})"
                                )

        # 2. Check every DT_NEEDED soname
        for soname in needed:
            if soname in bundled_libs:
                # Sibling bundled library: verify $ORIGIN rpath is present so runtime finds it.
                if not any("$ORIGIN" in rp for rp in rpaths):
                    errors.append(
                        f"{rel}: links bundled library {soname!r} without a $ORIGIN RPATH/RUNPATH (got {rpaths!r})"
                    )
                continue
            if not _soname_allowed(soname, arch):
                errors.append(
                    f"{rel}: undeclared host DT_NEEDED {soname!r} for {arch}. "
                    "Add it to HOST_ABI_CONTRACT in scripts/check-desktop-abi.py "
                    "(and the matching Arch/Debian packages to image/hardware/mkosi.conf, "
                    "image/desktop/mkosi.conf, scripts/build-reform2-image.sh, and "
                    "containers/Containerfile.arm64-builder), bundle it with $ORIGIN rpath, "
                    "or dlopen it optionally."
                )

    return errors


def _parse_mkosi_packages(path: Path) -> set[str]:
    pkgs: set[str] = set()
    in_pkgs = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if line.startswith("["):
            in_pkgs = False
            continue
        if re.match(r"^Packages\s*=", line):
            in_pkgs = True
            rhs = line.split("=", 1)[1].strip()
            if rhs:
                pkgs.update(rhs.split())
            continue
        if in_pkgs:
            if raw[0].isspace():
                pkgs.update(line.strip().split())
            else:
                in_pkgs = False
    return pkgs


def _parse_reform_packages(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    m = re.search(r"PKGS=\((.*?)\n\s*\)", text, re.DOTALL)
    if not m:
        raise ValueError(f"Could not find PKGS=(...) array in {path}")
    pkgs: set[str] = set()
    for raw in m.group(1).splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        for tok in line.split():
            tok = tok.strip('"').strip("'")
            if tok:
                pkgs.add(tok)
    return pkgs


def _parse_containerfile_packages(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    # Collapse backslash continuations
    collapsed = re.sub(r"\\\n\s*", " ", text)
    pkgs: set[str] = set()
    for m in re.finditer(r"apt-get\s+install\b[^&\n;]*", collapsed):
        for tok in m.group(0).split()[2:]:
            if tok.startswith("-"):
                continue
            pkgs.add(tok)
    return pkgs


def check_manifests(lilac_os_root: Path = LILAC_OS_ROOT) -> list[str]:
    """Ensure every package in HOST_ABI_CONTRACT is declared in the matching LILAC OS manifests."""
    errors: list[str] = []
    hw_mkosi = lilac_os_root / "image/hardware/mkosi.conf"
    desk_mkosi = lilac_os_root / "image/desktop/mkosi.conf"
    reform_sh = lilac_os_root / "scripts/build-reform2-image.sh"
    arm_cf = lilac_os_root / "containers/Containerfile.arm64-builder"

    hw_pkgs = _parse_mkosi_packages(hw_mkosi)
    desk_pkgs = _parse_mkosi_packages(desk_mkosi)
    reform_pkgs = _parse_reform_packages(reform_sh)
    arm_dev_pkgs = _parse_containerfile_packages(arm_cf)

    for entry in HOST_ABI_CONTRACT:
        pats = ", ".join(entry["patterns"])  # type: ignore[arg-type]
        arch_pkg = entry.get("arch_pkg")
        debian_rt = entry.get("debian_rt")
        debian_dev = entry.get("debian_dev")
        desktop_mkosi_req = entry.get("desktop_mkosi", True)

        if arch_pkg:
            if arch_pkg not in hw_pkgs:
                errors.append(
                    f"image/hardware/mkosi.conf missing Arch package {arch_pkg!r} required by [{pats}]"
                )
            if desktop_mkosi_req and arch_pkg not in desk_pkgs:
                errors.append(
                    f"image/desktop/mkosi.conf missing Arch package {arch_pkg!r} required by [{pats}]"
                )
        if debian_rt and debian_rt not in reform_pkgs:
            errors.append(
                f"scripts/build-reform2-image.sh missing Debian arm64 runtime package {debian_rt!r} required by [{pats}]"
            )
        if debian_dev and debian_dev not in arm_dev_pkgs:
            errors.append(
                f"containers/Containerfile.arm64-builder missing Debian arm64 build package {debian_dev!r} required by [{pats}]"
            )

    return errors


def scan_bundle(bundle_path: Path) -> dict[str, dict[str, object]]:
    records: dict[str, dict[str, object]] = {}
    with tarfile.open(bundle_path, "r|zst") as tf:
        for entry in tf:
            if not entry.isfile():
                continue
            fobj = tf.extractfile(entry)
            if fobj is None:
                continue
            data = fobj.read()
            if data.startswith(b"\x7fELF"):
                p = PurePosixPath(entry.name)
                rel = str(PurePosixPath(*p.parts[1:])) if len(p.parts) > 1 else entry.name
                records[rel] = parse_elf64_dynamic(data)
    return records


def scan_directory(root: Path) -> dict[str, dict[str, object]]:
    records: dict[str, dict[str, object]] = {}
    for path in sorted(root.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        try:
            with path.open("rb") as f:
                head = f.read(4)
            if head != b"\x7fELF":
                continue
            data = path.read_bytes()
        except OSError:
            continue
        rel = str(path.relative_to(root).as_posix())
        # If scanning a bare generix/build directory, normalize paths to build/<name>
        if root.name == "build" and not rel.startswith("build/"):
            rel = f"build/{rel}"
        records[rel] = parse_elf64_dynamic(data)
    return records


def main(argv: Iterable[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Audit Generix desktop ELF DT_NEEDED dependencies and LILAC OS image manifests."
    )
    ap.add_argument("--bundle", type=Path, help="Path to desktop generation .tar.zst archive")
    ap.add_argument("--dir", type=Path, help="Path to extracted generation or Generix build/ directory")
    ap.add_argument("--arch", choices=sorted(ELF_MACHINES), default="x86_64",
                    help="Target ELF architecture (default: x86_64)")
    ap.add_argument("--check-manifests", action="store_true",
                    help="Verify image manifests and ARM64 builder Containerfile match HOST_ABI_CONTRACT")
    ap.add_argument("--lilac-os-root", type=Path, default=LILAC_OS_ROOT,
                    help="Override lilac-os root directory for --check-manifests")
    ap.add_argument("--json", action="store_true", help="Emit JSON report")
    args = ap.parse_args(list(argv) if argv is not None else None)

    if not args.bundle and not args.dir and not args.check_manifests:
        ap.error("Specify at least one of --bundle, --dir, or --check-manifests")

    all_errors: list[str] = []
    elf_records: dict[str, dict[str, object]] = {}

    if args.check_manifests:
        all_errors.extend(check_manifests(args.lilac_os_root))
    if args.bundle:
        elf_records = scan_bundle(args.bundle)
        all_errors.extend(audit_desktop_elfs(elf_records, args.arch))
    elif args.dir:
        elf_records = scan_directory(args.dir)
        all_errors.extend(audit_desktop_elfs(elf_records, args.arch))

    if args.json:
        print(json.dumps({
            "ok": not all_errors,
            "arch": args.arch,
            "elf_count": len(elf_records),
            "errors": all_errors,
        }, indent=2))
    else:
        if all_errors:
            for err in all_errors:
                print(f"FAIL: {err}", file=sys.stderr)
        else:
            parts = []
            if args.check_manifests:
                parts.append(f"manifests OK ({len(HOST_ABI_CONTRACT)} host-ABI entries)")
            if args.bundle or args.dir:
                parts.append(f"{len(elf_records)} {args.arch} ELFs OK")
            print("PASS desktop-abi: " + ", ".join(parts))

    return 1 if all_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
