#!/usr/bin/env bash
# Exercise offline image staging with fake kmod/DKMS. Never run a real chroot.
set -euo pipefail
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
export KVER=7.3.8-mnt-reform-arm64
root="$temp/root"
mkdir -p "$temp/bin" "$root/usr/lib/modules/$KVER"
export PATH="$temp/bin:$PATH"
cat > "$temp/bin/mmdebstrap" <<'FAKE'
#!/usr/bin/env bash
set -eu
[[ " $* " == *"linux-headers-$KVER,linux-modules-$KVER,reform2-lpc-dkms"* ]]
mkdir -p "${@: -2:1}/usr/lib/modules/$KVER/updates/dkms"
FAKE
cat > "$temp/bin/chroot" <<'FAKE'
#!/usr/bin/env bash
set -eu
ko="$1/usr/lib/modules/$KVER/updates/dkms/reform2_lpc.ko.xz"
case "$2" in
 /usr/sbin/dkms) echo example > "$ko" ;;
 /usr/sbin/depmod) test -s "$ko" ;;
 /usr/sbin/modinfo) echo "${MAGIC:-$KVER} SMP" ;;
 /usr/sbin/modprobe)
    case "${!#}" in
      spi:lpc11u24) echo "${SPI_ALIAS:-reform2_lpc}" ;;
      of:*Cmntre,lpc11u24) echo "${OF_ALIAS:-reform2_lpc}" ;;
      *) exit 1 ;;
    esac ;;
 *) exit 1 ;;
esac
FAKE
chmod +x "$temp/bin/"*
stage() { scripts/stage-reform-lpc "$root" "$temp" "$KVER"; }
stage
export REFORM_LPC_MODULE="$temp/lpc-builder/usr/lib/modules/$KVER/updates/dkms/reform2_lpc.ko.xz"
stage
if MAGIC=wrong stage; then exit 1; fi
if SPI_ALIAS=unrelated stage; then exit 1; fi
if OF_ALIAS=unrelated stage; then exit 1; fi
echo 'Reform module staging, vermagic and alias checks passed'
