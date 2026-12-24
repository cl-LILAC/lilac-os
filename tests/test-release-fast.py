#!/usr/bin/env python3
"""Unit tests for scripts/lilac-release-fast (artifact cache + FASL cache invalidation)."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

LILAC_OS = Path(__file__).resolve().parent.parent
SCRIPT = LILAC_OS / "scripts/lilac-release-fast"


def load_mod():
    loader = importlib.machinery.SourceFileLoader("lilac_release_fast", str(SCRIPT))
    spec = importlib.util.spec_from_loader("lilac_release_fast", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def test_component_cache_roundtrip_and_corruption() -> None:
    mod = load_mod()
    with tempfile.TemporaryDirectory(prefix="test-rel-fast-cache-") as td:
        root = Path(td)
        src = root / "src"
        src.mkdir()
        # Minimal valid ELF64 header for x86_64 (e_machine = 62)
        elf_x86 = b"\x7fELF" + b"\x00" * 14 + (62).to_bytes(2, "little") + b"\x00" * 44
        (src / "glish").write_bytes(elf_x86)
        (src / "libglish_spawn.so").write_bytes(elf_x86)

        cache_root = root / "cache"
        mod.cache_put(cache_root, "x86_64", "glish", "abc123456789", src, ["glish", "libglish_spawn.so"])
        hit = mod.cache_get(cache_root, "x86_64", "glish", "abc123456789", ["glish", "libglish_spawn.so"])
        assert hit is not None, "Expected cache hit"

        # Wrong architecture must raise on cache_put
        try:
            mod.cache_put(cache_root, "aarch64", "glish", "abc123456789", src, ["glish"])
            raise AssertionError("Expected ELF machine mismatch error")
        except RuntimeError as e:
            assert "ELF machine" in str(e)

        # Corrupt cached file must invalidate cache_get
        (hit / "glish").write_bytes(elf_x86 + b"X")
        miss = mod.cache_get(cache_root, "x86_64", "glish", "abc123456789", ["glish", "libglish_spawn.so"])
        assert miss is None, "Expected cache miss on corrupted digest"
    print("  [PASS] Component artifact cache validates SHA-256 and ELF arch")


def test_fasl_prep_content_hash_invalidation() -> None:
    mod = load_mod()
    with tempfile.TemporaryDirectory(prefix="test-rel-fast-fasl-") as td:
        root = Path(td)
        repo = root / "generix"
        (repo / "lisp").mkdir(parents=True)
        cache = root / "fasl"
        impl = cache / "sbcl-2.6.4-linux-arm64" / "generix" / "lisp"
        impl.mkdir(parents=True)
        prep = root / "fasl_prep.py"
        prep.write_text(mod.FASL_PREP_PY)

        # Create a small git repo with two Lisp files
        subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "test"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@e"], check=True)
        (repo / "lisp/a.lisp").write_text("(defparameter *a* 1)\n")
        (repo / "lisp/b.lisp").write_text("(defparameter *b* 2)\n")
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)

        # First run seeds hashes (2 invalidated)
        out1 = subprocess.check_output([sys.executable, str(prep), str(cache), f"generix={repo}"], text=True)
        assert "invalidated=2" in out1, out1

        # Simulate compiled FASLs
        (impl / "a.fasl").write_text("FASL-A")
        (impl / "b.fasl").write_text("FASL-B")

        # Second run with no changes keeps both FASLs and pins mtimes to past epoch
        out2 = subprocess.check_output([sys.executable, str(prep), str(cache), f"generix={repo}"], text=True)
        assert "kept=2 invalidated=0" in out2, out2
        assert (impl / "a.fasl").is_file() and (impl / "b.fasl").is_file()
        assert (repo / "lisp/a.lisp").stat().st_mtime <= 1700000000.0
        assert (repo / "lisp/b.lisp").stat().st_mtime <= 1700000000.0

        # Modify b.lisp -> only b.fasl must be removed and b.lisp mtime bumped to now
        (repo / "lisp/b.lisp").write_text("(defparameter *b* 99)\n")
        out3 = subprocess.check_output([sys.executable, str(prep), str(cache), f"generix={repo}"], text=True)
        assert "kept=1 invalidated=1" in out3, out3
        assert (impl / "a.fasl").is_file(), "Unchanged a.fasl should be preserved"
        assert not (impl / "b.fasl").exists(), "Changed b.fasl must be invalidated"
        assert (repo / "lisp/a.lisp").stat().st_mtime <= 1700000000.0
        assert (repo / "lisp/b.lisp").stat().st_mtime > 1700000000.0
    print("  [PASS] Content-hash FASL prep preserves untouched FASLs and invalidates changed files")


def main() -> None:
    print("Running lilac-release-fast unit tests...")
    test_component_cache_roundtrip_and_corruption()
    test_fasl_prep_content_hash_invalidation()
    print("Fast release tests: 2 passed, 0 failed")


if __name__ == "__main__":
    main()
