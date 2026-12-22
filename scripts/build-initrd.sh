#!/usr/bin/env bash
set -euo pipefail

# Build the standalone zero-systemd LILAC initramfs (lilac-initrd.cpio.zst).
#
# Contents:
#   - /init -> /usr/local/bin/cl-init (enters boot-initrd when /etc/lilac/initrd-mode exists)
#   - /usr/local/libexec/lilac-switch-root (C11 switch_root helper)
#   - Only the 4 shared libraries dynamically linked by cl-init + lilac-switch-root
#   - Minimal usr-merge directory skeleton (/proc, /sys, /dev, /run, /sysroot, /tmp)
#
# mkosi automatically concatenates kernel-modules-<kver>.initrd from the guest
# Arch linux package when Initrds=../../build/lilac-initrd.cpio.zst is configured.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CL_INIT_DIR="${CL_INIT_DIR:-$REPO_DIR/../lilac-init}"
CL_INIT_BIN="${CL_INIT_BIN:-$CL_INIT_DIR/build/cl-init}"
SWITCH_ROOT_BIN="${SWITCH_ROOT_BIN:-$CL_INIT_DIR/build/lilac-switch-root}"
OUT_PATH="${1:-$REPO_DIR/build/lilac-initrd.cpio.zst}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN (run make -C $CL_INIT_DIR all)" >&2
  exit 1
fi
if [[ ! -x "$SWITCH_ROOT_BIN" ]]; then
  echo "error: lilac-switch-root binary missing: $SWITCH_ROOT_BIN (run make -C $CL_INIT_DIR all)" >&2
  exit 1
fi
for tool in cpio zstd ldd readlink; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done

STAGE="$(mktemp -d)"
LIBS_LIST="$(mktemp)"
trap 'rm -rf "$STAGE" "$LIBS_LIST"' EXIT

# 1. Minimal usr-merge directory layout (matches Arch + mkosi kernel-modules cpio)
mkdir -p \
  "$STAGE/dev" \
  "$STAGE/proc" \
  "$STAGE/sys" \
  "$STAGE/run" \
  "$STAGE/sysroot" \
  "$STAGE/tmp" \
  "$STAGE/etc/lilac" \
  "$STAGE/usr/bin" \
  "$STAGE/usr/lib" \
  "$STAGE/usr/local/bin" \
  "$STAGE/usr/local/libexec"

chmod 1777 "$STAGE/tmp"
ln -s usr/lib "$STAGE/lib"
ln -s usr/lib "$STAGE/lib64"
ln -s lib     "$STAGE/usr/lib64"
ln -s usr/bin "$STAGE/bin"
ln -s usr/bin "$STAGE/sbin"

# 2. Install cl-init, lilac-switch-root, /init symlink, and initrd marker
install -Dm755 "$CL_INIT_BIN"     "$STAGE/usr/local/bin/cl-init"
install -Dm755 "$SWITCH_ROOT_BIN" "$STAGE/usr/local/libexec/lilac-switch-root"
ln -s usr/local/bin/cl-init       "$STAGE/init"
printf 'lilac-initrd v1\n' > "$STAGE/etc/lilac/initrd-mode"

# 3. Copy only the exact shared libraries required by cl-init and lilac-switch-root
copy_lib() {
  local libpath="$1"
  [[ -e "$libpath" ]] || return 0
  local base real real_base
  base="$(basename "$libpath")"
  real="$(readlink -f "$libpath")"
  real_base="$(basename "$real")"
  if [[ ! -f "$STAGE/usr/lib/$real_base" ]]; then
    install -Dm755 "$real" "$STAGE/usr/lib/$real_base"
  fi
  if [[ "$base" != "$real_base" && ! -e "$STAGE/usr/lib/$base" ]]; then
    ln -s "$real_base" "$STAGE/usr/lib/$base"
  fi
}

{ ldd "$CL_INIT_BIN"; ldd "$SWITCH_ROOT_BIN"; } \
  | awk '{
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^\//) { print $i; break }
      }
    }' \
  | sort -u > "$LIBS_LIST"

while IFS= read -r lib; do
  [[ -n "$lib" ]] && copy_lib "$lib"
done < "$LIBS_LIST"

# 4. Pack deterministic newc cpio compressed with zstd
mkdir -p "$(dirname "$OUT_PATH")"
OUT_ABS="$(cd "$(dirname "$OUT_PATH")" && pwd)/$(basename "$OUT_PATH")"
TMP_OUT="${OUT_ABS}.tmp"
(
  cd "$STAGE"
  find . -mindepth 1 -printf '%P\0' \
    | LC_ALL=C sort -z \
    | cpio --null -o -H newc --owner=0:0 --quiet \
    | zstd -T0 -9 -q -f -o "$TMP_OUT"
)
mv -f "$TMP_OUT" "$OUT_ABS"
OUT_PATH="$OUT_ABS"

UNPACKED_BYTES="$(du -sb "$STAGE" | awk '{print $1}')"
COMP_BYTES="$(stat -c '%s' "$OUT_PATH")"
printf '[lilac-initrd] Built %s (compressed: %.1f MiB, unpacked: %.1f MiB)\n' \
  "$OUT_PATH" \
  "$(awk -v b="$COMP_BYTES" 'BEGIN{printf "%.1f", b/1048576}')" \
  "$(awk -v b="$UNPACKED_BYTES" 'BEGIN{printf "%.1f", b/1048576}')"
