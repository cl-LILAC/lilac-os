#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOK_BIN="$REPO_DIR/scripts/lilac-pre-upgrade-snapshot"
HOOK_DEF="$REPO_DIR/image/hardware/mkosi.extra/etc/pacman.d/hooks/05-lilac-pre-upgrade-snapshot.hook"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

LOG="$TMPDIR/ctl.log"
MOCK_CTL="$TMPDIR/lilac-ctl"
MOCK_SOCK="$TMPDIR/hostd.sock"
touch "$MOCK_SOCK"

cat > "$MOCK_CTL" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$LOG"
if [[ "\${MOCK_CTL_FAIL:-0}" == "1" ]]; then
  echo "mock failure" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$MOCK_CTL"

# 1. ALPM hook file structure check
test -f "$HOOK_DEF"
grep -q '^When = PreTransaction$' "$HOOK_DEF"
grep -q '^NeedsTargets$' "$HOOK_DEF"
grep -q '^Exec = /usr/local/bin/lilac-pre-upgrade-snapshot --read-targets$' "$HOOK_DEF"

# 2. Skip cleanly on non-btrfs root (e.g. ext4 live USB)
: > "$LOG"
"$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype ext4 >/dev/null
test ! -s "$LOG"

# 3. Skip cleanly when hostd socket is absent (mkosi / install chroot)
"$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$TMPDIR/no-such.sock" --root-fstype btrfs >/dev/null
test ! -s "$LOG"

# 4. Skip cleanly when LILAC_SKIP_PRE_SNAPSHOT=1
LILAC_SKIP_PRE_SNAPSHOT=1 "$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs >/dev/null
test ! -s "$LOG"

# 5. Dry-run prints planned ID & description without invoking lilac-ctl
DRY_OUT="$(printf 'linux\nmesa\nwlroots0.20\n' | "$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs --id pre-pacman-test1 --keep 6 --read-targets --dry-run)"
grep -q 'id=pre-pacman-test1' <<<"$DRY_OUT"
grep -q 'keep=6' <<<"$DRY_OUT"
grep -q 'Pre-pacman: linux, mesa, wlroots0.20' <<<"$DRY_OUT"
test ! -s "$LOG"

# 6. Live run with >4 targets summarizes cleanly and calls os create + os prune
printf 'linux\nmesa\nwlroots0.20\nsbcl\nglibc\npython\n' \
  | "$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs --id pre-pacman-20261216-051500 --keep 8 --read-targets >/dev/null
grep -qx 'os create pre-pacman-20261216-051500 --description Pre-pacman: linux, mesa, wlroots0.20, sbcl (+2 more)' "$LOG"
grep -qx 'os prune --keep 8' "$LOG"

# 7. --keep 0 skips prune
: > "$LOG"
"$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs --id pre-pacman-noprune --keep 0 >/dev/null
grep -qx 'os create pre-pacman-noprune --description Pre-pacman transaction snapshot' "$LOG"
! grep -q 'os prune' "$LOG"

# 8. Failure policy: non-blocking by default, hard-fail under --strict
MOCK_CTL_FAIL=1 "$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs --id pre-pacman-soft >/dev/null 2>&1
if MOCK_CTL_FAIL=1 "$HOOK_BIN" --ctl "$MOCK_CTL" --hostd-sock "$MOCK_SOCK" --root-fstype btrfs --id pre-pacman-strict --strict >/dev/null 2>&1; then
  echo "FAIL: --strict should have exited non-zero on lilac-ctl error" >&2
  exit 1
fi

echo "[test-pre-upgrade-snapshot] PASS: all 8 pre-pacman snapshot checks succeeded"
