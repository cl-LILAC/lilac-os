#!/usr/bin/env bash
set -euo pipefail

# Build a complete, zero-systemd, bootable LILAC OS ARM64 SD-card image
# for the Classic MNT Reform 2 (NXP i.MX8MQ, aarch64).
#
# Runs inside localhost/lilac-arm64-builder:latest (no host root required).
#
# Inputs (mounted into container):
#   /out/lilac-init/build/{cl-init,lilac-spawn,lilac-switch-root}
#   /out/lilac-os/build/{lilac-auth,lilac-approve,lilac-logd,lilac-hostd,lilac-ctl,lilac-install,lilac-build}
#   /out/glish/build/{glish,libglish_spawn.so}
#   /out/cadrlet/build/{cadrlet,libcadrlet_tty.so} (optional, recommended for :minimal default session)
#   /out/gen-001-aarch64.tar.zst
#   /out/reform-boot/flash.bin
#   /src/generix-font/dist/TTF (optional)
#   /src-lilac-os/plugins/lilac-os-bridge/plugin.lisp
#   /src-lilac-os/image/hardware/mkosi.extra/etc/lilac/policy.sexp
#   /host-ssh/authorized_keys (optional)
#   /host-ca/watson-lan-caddy-ca.crt (optional)
#
# Output:
#   /out/lilac-reform2-imx8mq-arm64.img
#   /out/reform-boot/vmlinuz-7.3.8-mnt-reform-arm64
#   /out/reform-boot/initrd.img-7.3.8-mnt-reform-arm64

OUT_DIR="${OUT_DIR:-/out}"
WORK="/tmp/reform-img-work"
ROOTFS="$WORK/rootfs"
BOOTFS="$WORK/bootfs"
BTRFS_STAGE="$WORK/btrfs-stage"
IMG_OUT="$OUT_DIR/lilac-reform2-imx8mq-arm64.img"

KVER="${KVER:-7.3.8-mnt-reform-arm64}"
BOOT_MB=512
ROOT_MB=3584
# Layout (1 MiB = 2048 sectors of 512 bytes):
#   0..4 MiB:      MBR + U-Boot flash.bin at 33 KiB (seek=33 bs=1024)
#   4..516 MiB:    part1 ext2 LABEL=reformsdboot (/boot)
#   516..4100 MiB: part2 btrfs LABEL=reformsdroot (@root, @home, @var-log, @var-lib-lilac)
BOOT_START_MB=4
ROOT_START_MB=$((BOOT_START_MB + BOOT_MB))
TOTAL_MB=$((ROOT_START_MB + ROOT_MB))

rm -rf "$WORK"
mkdir -p "$ROOTFS" "$BOOTFS" "$BTRFS_STAGE"

echo "=== [1/7] Bootstrapping clean zero-systemd Debian arm64 + MNT Reform $KVER kernel ==="
cat > "$WORK/sources.list" << 'EOF'
deb http://deb.debian.org/debian unstable main non-free-firmware
deb [arch=arm64 trusted=yes] https://mntre.com/reform-debian-repo reform main
EOF

BASE_CACHE="$OUT_DIR/reform-boot/debian-arm64-base-world-v1.tar"
if [[ $KVER != 7.3.8-mnt-reform-arm64 ]]; then
  BASE_CACHE="$OUT_DIR/reform-boot/debian-arm64-base-world-v1-$KVER.tar"
fi
if [ -f "$BASE_CACHE" ] && [ "${REBUILD_BASE:-0}" != "1" ]; then
  echo "Reusing cached Debian arm64 base rootfs ($BASE_CACHE)..."
  tar -xf "$BASE_CACHE" -C "$ROOTFS"
else
  PKGS=(
    # Kernel + DTB + modules (split packages -> zero dracut, zero systemd-sysv!)
    "linux-base-${KVER}"
    "linux-binary-${KVER}"
    "linux-modules-${KVER}"
    # Firmware (Intel AX200/AX210 Wi-Fi, Realtek, Atheros, free firmware)
    firmware-linux-free firmware-iwlwifi firmware-realtek firmware-atheros
    # Wayland / wlroots 0.20 / Mesa etnaviv / Generix runtime
    libwlroots-0.20 libegl-mesa0 libgl1-mesa-dri libgles2 libgbm1
    libfreetype6 libxkbcommon0 libpixman-1-0 libdrm2 libdrm-etnaviv1
    libinput10 libseat1 seatd xwayland foot fontconfig fonts-dejavu-core
    # Core Linux userspace (zero systemd PID 1)
    udev dbus dbus-user-session iwd dhcpcd-base iproute2 iputils-ping
    openssh-server age diffutils chrony opendoas btrfs-progs kmod util-linux
    passwd login locales tzdata ca-certificates curl zstd tar coreutils acl libarchive13t64 git vim-tiny
    procps psmisc pciutils usbutils rfkill
    libzstd1 libpam0g libpam-modules libpam-runtime
    # PipeWire audio stack + generix-stream (QUIC/LZ4/Opus/FFmpeg) runtime
    pipewire wireplumber pipewire-pulse pipewire-alsa alsa-utils
    libngtcp2-16 libngtcp2-crypto-gnutls8 libgnutls30t64 liblz4-1 libopus0 ffmpeg
    # Voyager out-of-process WPE WebKit 2.54+ & generix-mpv GXBR v2 runtimes
    libwpewebkit-2.0-1 libmpv2 gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
  )

  PKGS_CSV="$(IFS=,; echo "${PKGS[*]}")"

  mmdebstrap \
    --arch=arm64 \
    --variant=minbase \
    --mode=root \
    --aptopt='Acquire::Languages "none"' \
    --aptopt='Apt::Install-Recommends "false"' \
    --include="$PKGS_CSV" \
    unstable "$ROOTFS" "$WORK/sources.list"

  tar -cf "${BASE_CACHE}.tmp" -C "$ROOTFS" .
  mv -f "${BASE_CACHE}.tmp" "$BASE_CACHE"
fi

# The split kernel packages omit the LPC battery driver. Always check
# the exact target kernel, even when reusing a previously cached base.
/src-lilac-os/scripts/stage-reform-lpc "$ROOTFS" "$WORK" "$KVER"

# Keep MNT repo configured for apt inside the booted system
cp "$WORK/sources.list" "$ROOTFS/etc/apt/sources.list"

echo "=== [2/7] Installing native aarch64 LILAC OS binaries, glish, and gen-001 desktop ==="
install -Dm755 "$OUT_DIR/lilac-init/build/cl-init"           "$ROOTFS/usr/local/bin/cl-init"
install -Dm755 "$OUT_DIR/lilac-init/build/lilac-spawn"       "$ROOTFS/usr/local/libexec/lilac-spawn"
install -Dm755 "$OUT_DIR/lilac-init/build/lilac-switch-root" "$ROOTFS/usr/local/libexec/lilac-switch-root"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-auth"          "$ROOTFS/usr/local/libexec/lilac-auth"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-approve"       "$ROOTFS/usr/local/libexec/lilac-approve"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-logd"          "$ROOTFS/usr/local/bin/lilac-logd"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-hostd"         "$ROOTFS/usr/local/bin/lilac-hostd"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-ctl"           "$ROOTFS/usr/local/bin/lilac-ctl"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-install"       "$ROOTFS/usr/local/bin/lilac-install"
install -Dm755 "$OUT_DIR/lilac-os/build/lilac-build"         "$ROOTFS/usr/local/bin/lilac-build"
install -Dm755 "$OUT_DIR/glish/build/glish"                  "$ROOTFS/usr/local/bin/glish"
install -Dm755 "$OUT_DIR/glish/build/libglish_spawn.so"      "$ROOTFS/usr/local/lib/libglish_spawn.so"
if [ -x "$OUT_DIR/cadrlet/build/cadrlet" ] && [ -f "$OUT_DIR/cadrlet/build/libcadrlet_tty.so" ]; then
  install -Dm755 "$OUT_DIR/cadrlet/build/cadrlet"            "$ROOTFS/usr/local/bin/cadrlet"
  install -Dm755 "$OUT_DIR/cadrlet/build/libcadrlet_tty.so"  "$ROOTFS/usr/local/lib/cadrlet/libcadrlet_tty.so"
fi

for cmd in poweroff reboot halt shutdown; do
  ln -sf lilac-ctl "$ROOTFS/usr/local/bin/$cmd"
done

# Unpack self-contained desktop/aarch64 generation gen-001
mkdir -p "$ROOTFS/var/lib/lilac/generations/desktop" "$ROOTFS/opt"
tar --zstd -xf "$OUT_DIR/gen-001-aarch64.tar.zst" -C "$ROOTFS/var/lib/lilac/generations/desktop/"
# Use the same pinned development bundle as the mkosi profiles. No cross-arch
# SBCL reconstruction or implicit reliance on a checkout in the target home.
gen="$ROOTFS/var/lib/lilac/generations/desktop/gen-001"
for file in bundle-manifest.sexp generix.asd build/libgenerix_side2_grid.so \
            sources/cl-side2/cl-side2.asd sources/lilac-os/scripts/build-generix-core.lisp \
            toolchain/bin/sbcl toolchain/lib/sbcl/sbcl.core; do
  test -f "$gen/$file" || { echo "Rebuild gen-001 using lilac-build desktop (missing $file)" >&2; exit 1; }
done
cat > "$ROOTFS/var/lib/lilac/generations/desktop/state.sexp" << 'EOF'
(:slot :desktop :active "gen-001" :known-good "gen-001" :trial nil :trial-failures 0 :max-trial-failures 2 :grace-seconds 10.0 :unhealthy nil)
EOF
cat > "$ROOTFS/var/lib/lilac/generations/desktop/gen-001/generation.sexp" << 'EOF'
(:id "gen-001" :slot :desktop :description "Generix desktop + Herbarium Browser (aarch64, 512 MiB heap)" :command ("/var/lib/lilac/generations/desktop/gen-001/generix-desktop") :created-at 4006459129 :metadata (:arch :aarch64))
EOF
ln -sfn /var/lib/lilac/generations/desktop/gen-001 "$ROOTFS/opt/generix"

# Bundle Generix CADR fonts if available
if [ -d /src/generix-font/dist/TTF ]; then
  mkdir -p "$ROOTFS/usr/local/share/fonts/generix-font"
  cp -a /src/generix-font/dist/TTF/*.ttf "$ROOTFS/usr/local/share/fonts/generix-font/"
fi

echo "=== [3/7] Configuring LILAC OS (/etc/lilac, PAM, doas, fstab, users, SSH) ==="
mkdir -p "$ROOTFS/etc/lilac/services.d" "$ROOTFS/etc/lilac/guests.d" \
         "$ROOTFS/etc/pam.d" "$ROOTFS/etc/profile.d" "$ROOTFS/etc/iwd" \
         "$ROOTFS/var/log/lilac" "$ROOTFS/var/lib/iwd" "$ROOTFS/var/lib/chrony" \
         "$ROOTFS/var/lib/dbus" "$ROOTFS/run/sshd"
chmod 0700 "$ROOTFS/var/lib/iwd"

echo "reform-lilac" > "$ROOTFS/etc/hostname"
cat > "$ROOTFS/etc/hosts" << 'EOF'
127.0.0.1   localhost
127.0.1.1   reform-lilac
::1         localhost ip6-localhost ip6-loopback
EOF

# Btrfs subvolume mounts (cl-init mounts /etc/fstab during early boot)
cat > "$ROOTFS/etc/fstab" << 'EOF'
# LILAC OS MNT Reform 2 (imx8mq) Btrfs subvolumes + /boot
LABEL=reformsdroot /              btrfs defaults,noatime,compress=zstd:3,subvol=@root          0 0
LABEL=reformsdroot /home          btrfs defaults,noatime,compress=zstd:3,subvol=@home          0 0
LABEL=reformsdroot /var/log       btrfs defaults,noatime,compress=zstd:3,subvol=@var-log       0 0
LABEL=reformsdroot /var/lib/lilac btrfs defaults,noatime,compress=zstd:3,subvol=@var-lib-lilac 0 0
LABEL=reformsdboot /boot          ext2  defaults,noatime                                       0 2
EOF

# Debian PAM config for lilac-auth
cat > "$ROOTFS/etc/pam.d/lilac-auth" << 'EOF'
#%PAM-1.0
@include common-auth
@include common-account
EOF

# opendoas config
cat > "$ROOTFS/etc/doas.conf" << 'EOF'
permit persist :wheel
permit persist :sudo
EOF
chmod 0400 "$ROOTFS/etc/doas.conf"

# Export XDG_RUNTIME_DIR on SSH/login shells too
cat > "$ROOTFS/etc/profile.d/lilac-runtime-dir.sh" << 'EOF'
if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
  _uid="$(id -u)"
  if [ -d "/run/user/$_uid" ] && [ -w "/run/user/$_uid" ]; then
    export XDG_RUNTIME_DIR="/run/user/$_uid"
  fi
  unset _uid
fi
EOF
chmod 0644 "$ROOTFS/etc/profile.d/lilac-runtime-dir.sh"

# iwd config (built-in DHCP for Wi-Fi once AX200/AX210 is installed)
cat > "$ROOTFS/etc/iwd/main.conf" << 'EOF'
[General]
EnableNetworkConfiguration=true
EOF

# Herbarium LAN registry + pinned Caddy CA
if [ -f /host-ca/watson-lan-caddy-ca.crt ]; then
  install -Dm644 /host-ca/watson-lan-caddy-ca.crt "$ROOTFS/etc/lilac/watson-lan-caddy-ca.crt"
fi
cat > "$ROOTFS/etc/lilac/registries.sexp" << 'EOF'
;; LILAC OS Generation Registry client configuration (read-only HTTPS pull)
(:version 1
 :registries
 ((:name "herbarium"
   :kind :herbarium
   :url "https://herb.watson.lan"
   :ca-cert "/etc/lilac/watson-lan-caddy-ca.crt"
   :trusted-keys ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMZhoEQQS56g8OZQqwE/tEzuuFLbK96ieh91fJPZAKU herbarium@herbarium")
   :priority 5
   :enabled t)))
EOF

# Use the same hostd world policy as the hardware mkosi image.
install -Dm644 /src-lilac-os/image/hardware/mkosi.extra/etc/lilac/policy.sexp \
  "$ROOTFS/etc/lilac/policy.sexp"

# Session config (defaults to :minimal cadrlet WM; offers :minimal-pixman & full :generix at greeter)
install -Dm644 /src-lilac-os/image/reform/etc/lilac/session.sexp \
  "$ROOTFS/etc/lilac/session.sexp"

# System services manifest tailored for Debian arm64 + MNT Reform 2
cat > "$ROOTFS/etc/lilac/services.lisp" << 'EOF'
;; Declarative boot manifest for LILAC OS on MNT Reform 2 (i.MX8MQ, Debian arm64)
;; Boot chain: mount-local -> (lilac-logd, udevd -> udev-trigger -> (zram-swap, dbus -> iwd, dhcpcd, chronyd, lilac-hostd, seatd, sshd) -> VT1 :greeter + VT2 rescue)

(:name :mount-local
 :command ("/bin/sh" "-c" "mount -a || true; mkdir -p /var/log/lilac /var/lib/iwd /var/lib/chrony /run/sshd && chmod 0700 /var/lib/iwd; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies ()
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Mounts /etc/fstab LABEL= Btrfs subvolumes (@home, @var-log, @var-lib-lilac) and /boot via libblkid")

(:name :lilac-local-swap
 :command ("/usr/local/bin/lilac-ctl" "swap" "activate")
 :dependencies (:mount-local)
 :readiness :immediate
 :restart-policy :never
 :autostart t
 :description "Activate explicitly enabled swap on the shared LILAC volume")

(:name :lilac-logd
 :command ("/usr/local/bin/lilac-logd" "--serve" "--socket" "/run/lilac/logd.sock" "--store-dir" "/var/log/lilac")
 :dependencies (:mount-local)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Holistic structured logging daemon")

(:name :udevd
 :command ("/usr/lib/systemd/systemd-udevd")
 :dependencies ()
 :readiness (:path "/run/udev/control")
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Device coldplug/hotplug daemon (loads imx-dcss, etnaviv, fec, Wi-Fi, input)")

(:name :udev-trigger
 :command ("/bin/sh" "-c" "udevadm trigger --type=subsystems --action=add && udevadm trigger --type=devices --action=add && udevadm settle --timeout=20; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:udevd)
 :readiness :notify-fd
 :readiness-timeout 30.0
 :restart-policy :on-failure
 :max-restarts 3
 :backoff-seconds 0.5
 :autostart t
 :description "Coldplugs i.MX8MQ platform, DRM, Ethernet, USB, and PCIe devices")

(:name :zram-swap
 :command ("/bin/sh" "-c" "modprobe zram num_devices=1 2>/dev/null || true; if [ -e /sys/block/zram0 ]; then echo zstd > /sys/block/zram0/comp_algorithm 2>/dev/null || true; echo 1073741824 > /sys/block/zram0/disksize && mkswap /dev/zram0 >/dev/null && swapon -p 100 /dev/zram0; fi; printf 'ready\\n' >&\"$LILAC_NOTIFY_FD\"; exec sleep 86400")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :never
 :autostart t
 :description "1 GiB compressed zstd zram swap for 2 GiB RAM MNT Reform")

(:name :dbus
 :command ("/bin/sh" "-c" "mkdir -p /run/dbus && exec /usr/bin/dbus-daemon --system --nofork --nopidfile --print-address=\"$LILAC_NOTIFY_FD\"")
 :dependencies (:udev-trigger)
 :readiness :notify-fd
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "System D-Bus message bus")

(:name :iwd
 :command ("/bin/sh" "-c" "mkdir -p /var/lib/iwd && chmod 0700 /var/lib/iwd && exec /usr/libexec/iwd")
 :env ("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
 :dependencies (:dbus :udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "Wireless daemon (manage Wi-Fi with iwctl)")

(:name :dhcpcd
 :command ("/usr/sbin/dhcpcd" "-B" "--nobackground" "--denyinterfaces" "wlan* wl*")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 2.0
 :autostart t
 :description "Wired Ethernet DHCP client (auto-manages end0/eth0/enp*, ignores Wi-Fi)")

(:name :chronyd
 :command ("/bin/sh" "-c" "mkdir -p /run/chrony /var/lib/chrony && (chown _chrony:_chrony /run/chrony /var/lib/chrony 2>/dev/null || true) && exec /usr/sbin/chronyd -d -u _chrony")
 :dependencies (:udev-trigger)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "NTP time synchronization daemon")

(:name :lilac-hostd
 :command ("/usr/local/bin/lilac-hostd" "--serve" "--socket" "/run/lilac/hostd.sock")
 :dependencies (:mount-local :udev-trigger)
 :wants (:lilac-logd)
 :readiness :notify-fd
 :readiness-timeout 30.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Consolidated host daemon (networking, snapshots, power, audio, auth/policy, session manager)")

(:name :lilac-power-input
 :command ("/usr/local/bin/lilac-hostd" "--power-input" "--socket" "/run/lilac/hostd.sock")
 :dependencies (:lilac-hostd :udev-trigger)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 2.0
 :autostart t
 :description "Forward lid and sleep button edges to hostd policy")

(:name :seatd
 :command ("/usr/sbin/seatd" "-g" "seat")
 :dependencies (:udev-trigger)
 :readiness (:path "/run/seatd.sock")
 :readiness-timeout 15.0
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 0.5
 :autostart t
 :description "Lightweight DRM/input seat daemon (no systemd-logind)")

(:name :sshd
 :command ("/bin/sh" "-c" "mkdir -p /run/sshd && chmod 0755 /run/sshd && ssh-keygen -A && exec /usr/sbin/sshd -D")
 :dependencies (:mount-local :udev-trigger :lilac-hostd)
 :wants (:lilac-logd)
 :readiness :immediate
 :restart-policy :always
 :max-restarts 5
 :backoff-seconds 1.0
 :autostart t
 :description "OpenSSH server (autostart enabled for Reform bring-up)")

(:name :greeter
 :command ("/usr/local/bin/lilac-ctl" "greeter" "--seat" "seat0" "--vt" "1" "--loop")
 :dependencies (:mount-local :lilac-hostd :seatd)
 :wants (:lilac-logd)
 :user "greeter"
 :stdio (:tty "/dev/tty1")
 :setsid t
 :env ("PATH=/usr/local/bin:/usr/bin:/bin"
       "LANG=en_US.UTF-8"
       "TERM=linux")
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 0.5
 :autostart t
 :description "Unprivileged CL VT1 login greeter")

(:name :tty2-rescue
 :command ("/sbin/agetty" "--noclear" "tty2" "linux")
 :dependencies (:udev-trigger)
 :setsid t
 :readiness :immediate
 :restart-policy :always
 :max-restarts 10
 :backoff-seconds 1.0
 :autostart t
 :description "VT2 text login console (Ctrl+Alt+F2 rescue)")

(:name :console-shell
 :command ("/bin/sh" "-i")
 :stdio (:tty "/dev/ttyAMA0")
 :setsid t
 :dependencies ()
 :restart-policy :never
 :autostart nil
 :description "On-demand serial shell")
EOF

# Configure users, groups, shells, locales, machine-id, ldconfig, fc-cache inside rootfs
chroot "$ROOTFS" /bin/bash -euo pipefail << 'CHROOT_EOF'
groupadd -f wheel
groupadd -f seat
groupadd -f video
groupadd -f render
groupadd -f audio
groupadd -f input
groupadd -f dialout
groupadd -f sudo
groupadd -f netdev

if ! id -u greeter >/dev/null 2>&1; then
  useradd -r -M -s /usr/sbin/nologin -G seat,video,render,input greeter
fi
if ! id -u swatson >/dev/null 2>&1; then
  useradd -m -u 1000 -s /usr/local/bin/glish -G wheel,sudo,netdev,seat,video,render,audio,input,dialout swatson
fi
echo "swatson:lilac" | chpasswd
echo "root:lilac" | chpasswd

grep -qx '/usr/local/bin/glish' /etc/shells || printf '/usr/local/bin/glish\n' >> /etc/shells

sed -i 's/^#[[:space:]]*en_US\.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
grep -q '^en_US\.UTF-8 UTF-8' /etc/locale.gen || printf 'en_US.UTF-8 UTF-8\n' >> /etc/locale.gen
locale-gen || true
printf 'LANG=en_US.UTF-8\n' > /etc/default/locale

printf '4c494c41430040008000000000000002\n' > /etc/machine-id
ln -sf /etc/machine-id /var/lib/dbus/machine-id

# Ensure sshd allows pubkey + password for bring-up
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/10-lilac.conf << 'SSHEOF'
PubkeyAuthentication yes
PasswordAuthentication yes
PermitRootLogin no
SSHEOF

ldconfig
fc-cache -f >/dev/null 2>&1 || true
doas -C /etc/doas.conf
CHROOT_EOF

# Seed user home: SSH keys, Generix bridge plugin, PipeWire per-user services
mkdir -p "$ROOTFS/home/swatson/.ssh" \
         "$ROOTFS/home/swatson/.cache" \
         "$ROOTFS/home/swatson/.local/state" \
         "$ROOTFS/home/swatson/.config/lilac/services.d" \
         "$ROOTFS/home/swatson/.config/generix/plugins/lilac-os-bridge"

if [ -f /host-ssh/authorized_keys ]; then
  install -Dm600 /host-ssh/authorized_keys "$ROOTFS/home/swatson/.ssh/authorized_keys"
fi
chmod 0700 "$ROOTFS/home/swatson/.ssh"

install -Dm644 /src-lilac-os/plugins/lilac-os-bridge/plugin.lisp \
  "$ROOTFS/home/swatson/.config/generix/plugins/lilac-os-bridge/plugin.lisp"

for svc in 10-dbus-session.lisp 20-pipewire.lisp 30-pipewire-pulse.lisp 40-wireplumber.lisp; do
  if [ -f "/src-lilac-os/image/hardware/mkosi.extra/etc/skel/.config/lilac/services.d/$svc" ]; then
    install -Dm644 "/src-lilac-os/image/hardware/mkosi.extra/etc/skel/.config/lilac/services.d/$svc" \
      "$ROOTFS/home/swatson/.config/lilac/services.d/$svc"
  fi
done

chown -R 1000:1000 "$ROOTFS/home/swatson"

echo "=== [4/7] Building aarch64 LILAC initramfs (cl-init + decompressed i.MX8MQ/Btrfs/virtio modules) ==="
INITRD_STAGE="$WORK/initrd-stage"
mkdir -p \
  "$INITRD_STAGE/dev" "$INITRD_STAGE/proc" "$INITRD_STAGE/sys" \
  "$INITRD_STAGE/run" "$INITRD_STAGE/sysroot" "$INITRD_STAGE/tmp" \
  "$INITRD_STAGE/etc/lilac" "$INITRD_STAGE/usr/bin" \
  "$INITRD_STAGE/usr/lib/aarch64-linux-gnu" \
  "$INITRD_STAGE/usr/local/bin" "$INITRD_STAGE/usr/local/libexec"
chmod 1777 "$INITRD_STAGE/tmp"
ln -s usr/lib "$INITRD_STAGE/lib"
ln -s usr/lib "$INITRD_STAGE/lib64"
ln -s lib     "$INITRD_STAGE/usr/lib64"
ln -s usr/bin "$INITRD_STAGE/bin"
ln -s usr/bin "$INITRD_STAGE/sbin"

install -Dm755 "$OUT_DIR/lilac-init/build/cl-init"           "$INITRD_STAGE/usr/local/bin/cl-init"
install -Dm755 "$OUT_DIR/lilac-init/build/lilac-switch-root" "$INITRD_STAGE/usr/local/libexec/lilac-switch-root"
ln -s usr/local/bin/cl-init "$INITRD_STAGE/init"
printf 'lilac-initrd v1\n' > "$INITRD_STAGE/etc/lilac/initrd-mode"

# Copy shared libraries needed by cl-init + lilac-switch-root (plus libzstd.so.1) preserving Debian multiarch layout
copy_initrd_lib() {
  local libpath="$1"
  [ -e "$libpath" ] || return 0
  local real base real_base dir rel_dir
  real="$(readlink -f "$libpath")"
  base="$(basename "$libpath")"
  real_base="$(basename "$real")"
  # Install into both /usr/lib and /usr/lib/aarch64-linux-gnu so ld-linux-aarch64 finds it everywhere
  if [ ! -f "$INITRD_STAGE/usr/lib/$real_base" ]; then
    install -Dm755 "$real" "$INITRD_STAGE/usr/lib/$real_base"
  fi
  if [ "$base" != "$real_base" ] && [ ! -e "$INITRD_STAGE/usr/lib/$base" ]; then
    ln -s "$real_base" "$INITRD_STAGE/usr/lib/$base"
  fi
  if [ ! -e "$INITRD_STAGE/usr/lib/aarch64-linux-gnu/$base" ]; then
    ln -s "../$base" "$INITRD_STAGE/usr/lib/aarch64-linux-gnu/$base"
  fi
  if [ ! -e "$INITRD_STAGE/usr/lib/aarch64-linux-gnu/$real_base" ]; then
    ln -s "../$real_base" "$INITRD_STAGE/usr/lib/aarch64-linux-gnu/$real_base"
  fi
}

{
  ldd "$OUT_DIR/lilac-init/build/cl-init"
  ldd "$OUT_DIR/lilac-init/build/lilac-switch-root"
} | awk '{for(i=1;i<=NF;i++) if($i ~ /^\//) {print $i; break}}' | sort -u | while IFS= read -r lib; do
  copy_initrd_lib "$lib"
done
# Also include libzstd.so.1 (loaded via dlopen if any .ko.zst exists)
for z in /lib/aarch64-linux-gnu/libzstd.so.1 /usr/lib/aarch64-linux-gnu/libzstd.so.1; do
  [ -e "$z" ] && copy_initrd_lib "$z"
done

# Collect transitive module closure for MNT Reform 2 i.MX8MQ SD/eMMC + Btrfs + ext4 + QEMU virtio-blk
MOD_SRC="$ROOTFS/usr/lib/modules/$KVER"
MOD_DST="$INITRD_STAGE/usr/lib/modules/$KVER"
mkdir -p "$MOD_DST"

python3 - "$MOD_SRC" "$MOD_DST" << 'PYEOF'
import os, sys, lzma, shutil

mod_src, mod_dst = sys.argv[1], sys.argv[2]
dep_file = os.path.join(mod_src, "modules.dep")

deps = {}
with open(dep_file, "r") as f:
    for line in f:
        line = line.strip()
        if not line or ":" not in line:
            continue
        k, rest = line.split(":", 1)
        deps[k.strip()] = [d for d in rest.strip().split() if d]

seed_prefixes = (
    "kernel/fs/btrfs/",
    "kernel/fs/ext4/",
    "kernel/fs/jbd2/",
    "kernel/fs/mbcache",
    "kernel/drivers/mmc/",
    "kernel/drivers/clk/imx/",
    "kernel/drivers/pinctrl/freescale/",
    "kernel/drivers/regulator/",
    "kernel/drivers/gpio/",
    "kernel/drivers/soc/imx/",
    "kernel/drivers/reset/",
    "kernel/drivers/i2c/busses/i2c-imx",
    "kernel/drivers/mfd/",
    "kernel/drivers/nvmem/",
    "kernel/drivers/dma/imx-",
    "kernel/drivers/phy/freescale/",
    "kernel/drivers/virtio/",
    "kernel/drivers/block/virtio_blk",
    "kernel/drivers/pci/controller/pci-host-",
)

wanted = set()
queue = []
for k in deps:
    if any(k.startswith(p) for p in seed_prefixes):
        if k not in wanted:
            wanted.add(k)
            queue.append(k)

while queue:
    cur = queue.pop()
    for d in deps.get(cur, []):
        if d not in wanted:
            wanted.add(d)
            queue.append(d)

def strip_xz(path):
    return path[:-3] if path.endswith(".xz") else path

count = 0
for rel in sorted(wanted):
    src_path = os.path.join(mod_src, rel)
    if not os.path.exists(src_path):
        continue
    out_rel = strip_xz(rel)
    dst_path = os.path.join(mod_dst, out_rel)
    os.makedirs(os.path.dirname(dst_path), exist_ok=True)
    if rel.endswith(".xz"):
        with lzma.open(src_path, "rb") as fin, open(dst_path, "wb") as fout:
            shutil.copyfileobj(fin, fout)
    else:
        shutil.copy2(src_path, dst_path)
    count += 1

# Write modules.dep with .xz stripped so cl-init loads raw .ko natively via SYS_init_module
with open(os.path.join(mod_dst, "modules.dep"), "w") as out:
    for rel in sorted(wanted):
        dlist = [strip_xz(d) for d in deps.get(rel, [])]
        out.write(f"{strip_xz(rel)}: {' '.join(dlist)}\n")

for meta in ("modules.alias", "modules.builtin", "modules.builtin.modinfo", "modules.order"):
    p = os.path.join(mod_src, meta)
    if os.path.exists(p):
        shutil.copy2(p, os.path.join(mod_dst, meta))

print(f"[initrd] Packed {count} decompressed kernel modules for {os.path.basename(mod_src)}")
PYEOF

INITRD_OUT="$BOOTFS/initrd.img-${KVER}"
(
  cd "$INITRD_STAGE"
  find . -mindepth 1 -printf '%P\0' \
    | LC_ALL=C sort -z \
    | cpio --null -o -H newc --owner=0:0 --quiet \
    | zstd -T0 -9 -q -f -o "$INITRD_OUT"
)
cp "$INITRD_OUT" "$OUT_DIR/reform-boot/initrd.img-${KVER}"
ls -lh "$INITRD_OUT"

echo "=== [5/7] Populating /boot (vmlinuz, DTB, initrd, U-Boot boot.scr, flash.bin) ==="
VMLINUZ_SRC="$ROOTFS/usr/lib/modules/$KVER/vmlinuz"
DTB_SRC="$ROOTFS/usr/lib/modules/$KVER/dtb/freescale/imx8mq-mnt-reform2.dtb"
cp "$VMLINUZ_SRC" "$BOOTFS/vmlinuz-${KVER}"
cp "$VMLINUZ_SRC" "$OUT_DIR/reform-boot/vmlinuz-${KVER}"
mkdir -p "$BOOTFS/dtbs/${KVER}/freescale"
cp "$DTB_SRC" "$BOOTFS/dtbs/${KVER}/freescale/imx8mq-mnt-reform2.dtb"
ln -s "dtbs/${KVER}/freescale/imx8mq-mnt-reform2.dtb" "$BOOTFS/dtb-${KVER}"
ln -s "dtbs/${KVER}/freescale/imx8mq-mnt-reform2.dtb" "$BOOTFS/dtb"
ln -s "vmlinuz-${KVER}" "$BOOTFS/vmlinuz"
ln -s "initrd.img-${KVER}" "$BOOTFS/initrd.img"
cp "$OUT_DIR/reform-boot/flash.bin" "$BOOTFS/flash.bin"

cat > "$BOOTFS/boot.cmd" << EOF
# LILAC OS U-Boot boot script for MNT Reform 2 (i.MX8MQ, aarch64)
if test "\${console}" = "ttymxc0" && test -n "\${baudrate}"; then
  setenv console "\${console},\${baudrate}"
fi

# Auto-select SD (mmcblk1p2) vs eMMC (mmcblk0p2) root partition based on U-Boot devnum
if test "\${devnum}" = "0"; then
  setenv lilac_root "/dev/mmcblk0p2"
else
  setenv lilac_root "/dev/mmcblk1p2"
fi

setenv bootargs "root=\${lilac_root} rootfstype=btrfs rootflags=subvol=@root rw init=/usr/local/bin/cl-init lilac.initrd_modules=sdhci-esdhc-imx,btrfs no_console_suspend cma=512M pci=nomsi,pcie_bus_perf libata.force=noncq nvme_core.default_ps_max_latency_us=0 cryptomgr.notests console=ttymxc0,115200 console=tty1"

setenv fk_kvers '${KVER}'
setenv fdtpath "dtb-\${fk_kvers}"

if test -z "\${distro_bootpart}"; then
  setenv partition \${bootpart}
else
  setenv partition \${distro_bootpart}
fi

if test -z "\${fk_image_locations}"; then
  setenv fk_image_locations \${prefix}
fi

for pathprefix in \${fk_image_locations}
do
  if test -e \${devtype} \${devnum}:\${partition} \${pathprefix}vmlinuz-\${fk_kvers}
  then
    load \${devtype} \${devnum}:\${partition} \${kernel_addr_r} \${pathprefix}vmlinuz-\${fk_kvers} \\
    && load \${devtype} \${devnum}:\${partition} \${fdt_addr_r} \${pathprefix}\${fdtpath} \\
    && load \${devtype} \${devnum}:\${partition} \${ramdisk_addr_r} \${pathprefix}initrd.img-\${fk_kvers} \\
    && echo "Booting LILAC OS \${fk_kvers} (\${lilac_root}) from \${devtype} \${devnum}:\${partition}..." \\
    && booti \${kernel_addr_r} \${ramdisk_addr_r}:\${filesize} \${fdt_addr_r}
  fi
done
EOF

mkimage -A arm64 -O linux -T script -C none -n "LILAC OS Reform2 Boot" -d "$BOOTFS/boot.cmd" "$BOOTFS/boot.scr"

echo "=== [6/7] Building ext2 /boot and multi-subvolume Btrfs / partition images (rootless) ==="
# Arrange Btrfs subvolume tree: @root, @home, @var-log, @var-lib-lilac
mkdir -p "$BTRFS_STAGE/@root" "$BTRFS_STAGE/@home" "$BTRFS_STAGE/@var-log" "$BTRFS_STAGE/@var-lib-lilac"
mv "$ROOTFS"/* "$BTRFS_STAGE/@root/"
# Move mountpoint contents into their dedicated subvolumes and leave empty mountpoints in @root
if [ -d "$BTRFS_STAGE/@root/home" ]; then
  shopt -s dotglob nullglob
  mv "$BTRFS_STAGE/@root/home/"* "$BTRFS_STAGE/@home/" || true
  shopt -u dotglob nullglob
fi
if [ -d "$BTRFS_STAGE/@root/var/log" ]; then
  shopt -s dotglob nullglob
  mv "$BTRFS_STAGE/@root/var/log/"* "$BTRFS_STAGE/@var-log/" || true
  shopt -u dotglob nullglob
fi
if [ -d "$BTRFS_STAGE/@root/var/lib/lilac" ]; then
  shopt -s dotglob nullglob
  mv "$BTRFS_STAGE/@root/var/lib/lilac/"* "$BTRFS_STAGE/@var-lib-lilac/" || true
  shopt -u dotglob nullglob
fi
mkdir -p "$BTRFS_STAGE/@root/boot" "$BTRFS_STAGE/@root/home" \
         "$BTRFS_STAGE/@root/var/log" "$BTRFS_STAGE/@root/var/lib/lilac"

# Create ext2 /boot image (512 MiB)
BOOT_IMG="$WORK/boot.ext2"
truncate -s "${BOOT_MB}M" "$BOOT_IMG"
mke2fs -q -t ext2 -L reformsdboot -d "$BOOTFS" "$BOOT_IMG"

# Create multi-subvolume Btrfs / image (3.5 GiB)
ROOT_IMG="$WORK/root.btrfs"
truncate -s "${ROOT_MB}M" "$ROOT_IMG"
mkfs.btrfs -q -f -L reformsdroot \
  --rootdir "$BTRFS_STAGE" \
  --subvol default:@root \
  --subvol rw:@home \
  --subvol rw:@var-log \
  --subvol rw:@var-lib-lilac \
  "$ROOT_IMG"

echo "=== [7/7] Assembling final SD-card image with MBR + U-Boot flash.bin @ 33 KiB ==="
TMP_IMG="${IMG_OUT}.tmp"
rm -f "$TMP_IMG"
truncate -s "${TOTAL_MB}M" "$TMP_IMG"

# MBR partition table starting at 4 MiB (sector 8192) so 33 KiB flash.bin is untouched
sfdisk -q "$TMP_IMG" << EOF
label: dos
unit: sectors
start=$((BOOT_START_MB * 2048)), size=$((BOOT_MB * 2048)), type=83, bootable
start=$((ROOT_START_MB * 2048)), size=$((ROOT_MB * 2048)), type=83
EOF

# Write U-Boot flash.bin at exact i.MX8MQ ROM offset (33 KiB)
dd if="$OUT_DIR/reform-boot/flash.bin" of="$TMP_IMG" bs=1024 seek=33 conv=notrunc status=none
# Write /boot ext2 partition at 4 MiB
dd if="$BOOT_IMG" of="$TMP_IMG" bs=1M seek="$BOOT_START_MB" conv=notrunc status=none
# Write / btrfs partition at 516 MiB
dd if="$ROOT_IMG" of="$TMP_IMG" bs=1M seek="$ROOT_START_MB" conv=notrunc status=none

mv -f "$TMP_IMG" "$IMG_OUT"
sfdisk -l "$IMG_OUT"
ls -lh "$IMG_OUT"
echo "=== DONE: $IMG_OUT ==="
