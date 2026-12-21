#!/usr/bin/env bash
# Guest only, dispatched by scripts/smoke-qemu-world.py.
set -Eeuo pipefail
grep -qw lilac.world_smoke=1 /proc/cmdline || exit 2
[[ $(id -u) == 0 && "$(cat /sys/block/vd$([[ $1 == install ]] && echo b || echo a)/serial)" == world-target ]] || exit 2
trap 'echo "FAILED on guest line $LINENO: $BASH_COMMAND"; tail -15 /run/world-hostd.log 2>/dev/null || true' ERR
export PATH=/usr/local/bin:/usr/bin:/usr/sbin LANG=C.UTF-8
fixtures=/run/world
desktop=/var/lib/lilac/generations/desktop
seed="$desktop/gen-001"
if [[ $1 == install ]]; then
    mount -o ro /dev/vda1 /efi
    modprobe btrfs || grep -qw btrfs /proc/filesystems
    install -m 755 "$fixtures"/{lilac-install,lilac-ctl,lilac-hostd,lilac-build,cl-init} /usr/local/bin/
    install -Dm755 "$fixtures/lilac-auth" /usr/local/libexec/lilac-auth
    install -Dm755 "$fixtures/lilac-approve" /usr/local/libexec/lilac-approve
    if [[ -x $fixtures/age ]]; then install -m755 "$fixtures"/{age,age-keygen} /usr/bin/; fi
    install -Dm755 "$fixtures/lilac-spawn" /usr/local/libexec/lilac-spawn
    install -m644 "$fixtures/policy.sexp" /etc/lilac/policy.sexp
    # Only modify the copy-on-write live VM. Keep the seed and its descriptor in sync.
    if [[ -d $seed ]]; then mv "$seed" /tmp/original-seed; fi
    mkdir -p "$desktop"
    tar --zstd --no-same-owner -xf "$fixtures/gen-001.tar.zst" -C "$desktop"
    install -m644 "$fixtures/generation.sexp" "$seed/"
    lilac-install --print-default-spec --profile hardware --disk /dev/vdb >/tmp/spec
    lilac-install --plan /tmp/spec >/dev/null
    lilac-install --apply /tmp/spec --yes-wipe-target
    exit 0
fi
ip link set lo up
mkdir -p /dev/shm
mount -t tmpfs -o nosuid,nodev,mode=1777 tmpfs /dev/shm
mount /home
mount /var/lib/lilac
btrfs property get -ts "$seed" ro | grep -Fx ro=true
grep -q '@snapshots/os-001' /var/lib/lilac/os-generations/os-001/generation.sexp
echo "PASS cold Btrfs boot, sealed seed and OS baseline"

if [[ $1 == save ]]; then
    # Exercise the production Btrfs and per-UID ACL branches in the installed
    # package using only the compiler and sources shipped in that package.
    (cd "$seed/sources/lilac-os"
     HOME=/tmp/isolated-test-root SBCL_HOME="$seed/toolchain/lib/sbcl" \
     LILAC_WORLD_TEST_ROOT=/var/lib/lilac "$seed/toolchain/bin/sbcl" \
        --noinform --no-sysinit --no-userinit --non-interactive \
        --eval '(require :asdf)' --eval '(asdf:load-asd (truename "cl-lblm.asd"))' \
        --eval '(asdf:load-system :cl-lblm)' --load "$fixtures/test-world-storage.lisp") \
        >/run/world-suite.log 2>&1 || { tail -35 /run/world-suite.log; exit 1; }
    tail -1 /run/world-suite.log
fi

home=/home/lilac
personal="$desktop/~users/1000"
export HOME=/root
# Do not evaluate personal startup files that may be present on the live medium.
if [[ $1 == save || $1 == pair || $1 == host-stage ]]; then
    if [[ -d $home ]]; then mv "$home" /home/unused-live-home; fi
    install -d -m700 -o lilac -g "$(id -g lilac)" "$home"
fi
mkdir -p /run/lilac /run/user
install -d -m700 -o lilac -g "$(id -g lilac)" /run/user/1000 "$home/.world-test" "$home/.world-test/tmp"
user() {
    setpriv --reuid=lilac --regid="$(id -g lilac)" --init-groups \
        env -i PATH="$PATH" HOME="$home" USER=lilac LOGNAME=lilac LANG=C.UTF-8 \
        XDG_RUNTIME_DIR=/run/user/1000 TMPDIR="$home/.world-test/tmp" "$@"
}
world() { user lilac-ctl world "$@"; }
world_selection_is() {
    # Human status occupies several lines and can also list package overlays.
    local state trial=NIL
    if [[ -n ${4:-} ]]; then trial="\"$4\""; fi
    state=$(world status --sexp) || return 1
    [[ $state == *":RUNNING \"$1\" "*":SLOT :DESKTOP :ACTIVE \"$2\" :KNOWN-GOOD \"$3\" :TRIAL $trial "* ]]
}
hostd() {
    cat >/run/lilac/vm-session.sexp <<EOF
(:version 1 :mode :$1 :seat "seat0" :vt 1 :autologin-user "lilac"
 :manage-compositor t :generation-slot :desktop :runtime-dir-root "/run/user"
 :user-supervisor nil :compositor ("$seed/generix-desktop")
 :working-dir "$seed" :compositor-env ("WLR_BACKENDS=headless" "WLR_RENDERER=pixman"
 "WLR_HEADLESS_OUTPUTS=1" "WLR_LIBINPUT_NO_DEVICES=1" "XDG_SESSION_TYPE=wayland"))
EOF
    if [[ ${2:-} == config-only ]]; then return; fi
    lilac-hostd --serve --no-auto-dhcp --session-config /run/lilac/vm-session.sexp >>/run/world-hostd.log 2>&1 &
    daemon=$!
    for i in {1..100}; do
        if [[ -S /run/lilac/hostd.sock ]] && world status; then return 0; fi
        kill -0 "$daemon"
        sleep .1
    done
    return 1
}
stop_hostd() {
    lilac-hostd --ctl /run/lilac/hostd.sock shutdown >/dev/null
    wait "$daemon"
}
await_known_good() {
    for i in {1..65}; do
        if world_selection_is "$1" "$1" "$1"; then
            echo "PASS stable desktop after fresh login: $1"
            return 0
        fi
        sleep .5
    done
    echo "Expected running and confirmed $1. Current desktop state follows."
    world status --sexp || true
    lilac-ctl session list || true
    if [[ -d /run/user/1000 ]]; then tail -25 /run/user/1000/*.log || true; fi
    return 1
}
if [[ -e $fixtures/pin ]]; then
    [[ $(cat /sys/block/vdc/serial) == world-exchange ]]
    mkdir -p /run/transfer
    mount /dev/vdc /run/transfer
    source "$fixtures/epoch.sh"
    epoch_setup "$1"
fi

# One framed request to a real executable, using the Workbench transport.
probe() {
    local source body result
    source=$(sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <"$fixtures/$2.lisp")
    body="(:EVAL 7 \"$source\" \"CL-USER\" NIL)"
    result=$(printf '%06X%s' "${#body}" "$body" | user "$1/generix-desktop" --worker)
    if [[ $result != *'(:READY)'*'(:OK 7 "T" '* ]]; then
        echo "Unexpected response to $2: $result"
        return 1
    fi
    echo "PASS $2"
}
if [[ $1 == host-* ]]; then
    source "$fixtures/host.sh"
    if [[ $1 != host-stage ]]; then host_boot "$1"; exit 0; fi
fi
if [[ $1 == save || $1 == host-stage ]]; then
    # Fixture registry with a distinct ID alongside the live media's seed.
    # Only trust a throwaway Ed25519 key generated inside this offline guest.
    signing=()
    if [[ -x $fixtures/herbariumd ]]; then
        registry=/run/fixture
        token="$home/.world-test/publish"
        # Only the disposable guest receives this credential. Never log it.
        install -m600 -o lilac /dev/null "$token"
        "$fixtures/herbariumd" init --root "$registry" --bind 127.0.0.1 --registry fixture |
            awk '/Admin token:/ {print $3}' >"$token"
        test -s "$token"
        "$fixtures/herbariumd" serve --config "$registry/herbarium.sexp" >/run/registry.log 2>&1 &
        for i in {1..50}; do
            if curl -fs http://127.0.0.1:8740/v1/health >/dev/null; then break; fi
            sleep .1
        done
        curl -fs http://127.0.0.1:8740/v1/health >/dev/null
        printf '(:version 1 :registries ((:name "fixture" :kind :herbarium :url "http://127.0.0.1:8740" :token-file "%s" :trusted-keys ("%s") :enabled t :priority 1)))\n' "$token" "$(cat "$registry/signing_ed25519.pub")" >/etc/lilac/registries.sexp
        echo 'PASS Herbarium server online on guest loopback'
    else
        user ssh-keygen -q -t ed25519 -N '' -C world-vm -f "$home/.world-test/sign"
        pub=$(cat "$home/.world-test/sign.pub")
        registry="$home/.world-test/registry"
        user mkdir "$registry"
        signing=(--signing-key "$home/.world-test/sign")
        printf '(:version 1 :registries ((:name "fixture" :kind :local-dir :url "%s" :trusted-keys ("%s") :enabled t :priority 1)))\n' "$registry" "$pub" >/etc/lilac/registries.sexp
    fi
    mkdir -p /tmp/publish
    tar --zstd --no-same-owner -C /tmp/publish -xf "$fixtures/gen-001.tar.zst"
    mv /tmp/publish/gen-001 /tmp/publish/gen-010
    sed -i 's/:ID "gen-001"/:ID "gen-010"/' /tmp/publish/gen-010/bundle-manifest.sexp
    tar --zstd -C /tmp/publish -cf /tmp/parent.tar.zst gen-010
    user lilac-build publish /tmp/parent.tar.zst --push fixture --id gen-010 --slot desktop \
        --channel desktop/x86_64 --arch x86_64 "${signing[@]}"
    if [[ $1 == host-stage ]]; then host_stage; exit 0; fi
    hostd autologin
    await_known_good gen-001
    world verify gen-001
    world inventory --sexp | grep -qi ':restore-mode :read-only'
    if [[ -e $fixtures/pin ]]; then epoch_console_test; fi
    # The writable boot target must never mutate the pristine recovery point.
    world epoch gen-001 | grep -F 'Restore point matched  @snapshots/os-001'
    lilac-ctl os create os-world-test --description "Test OS restore pair"
    mkdir -p /run/world-top
    mount -t btrfs -o subvolid=5 /dev/vda2 /run/world-top
    point=/run/world-top/@restore-points/os-world-test
    clone=/run/world-top/@snapshots/os-world-test
    btrfs property get -ts "$point" ro | grep -Fx ro=true
    btrfs property get -ts "$clone" ro | grep -Fx ro=false
    touch "$clone/etc/clone-only"
    test ! -e "$point/etc/clone-only"
    lilac-ctl os create os-from-point --source @restore-points/os-world-test
    test ! -e /run/world-top/@snapshots/os-from-point/etc/clone-only
    lilac-ctl os delete os-from-point
    lilac-ctl os delete os-world-test
    test ! -d "$point"
    test ! -d "$clone"
    umount /run/world-top
    echo "PASS OS recovery from a pristine restore point and paired cleanup"
    if [[ -e $fixtures/pin ]]; then
        epoch_pull
    else
        world pull --registry fixture --channel desktop/x86_64 --id gen-010
    fi
    world list
    world list --sexp | grep -q ':ORIGIN :VERIFIED'
    world verify gen-010
    btrfs property get -ts "$personal/gen-010" ro | grep -Fx ro=true
    world trial gen-010
    stop_hostd
    hostd autologin
    await_known_good gen-010
    fork=$(world fork)
    [[ $fork == /var/lib/lilac/worlds/1000/gen-010 ]]
    user test -w "$fork/lisp/protocol.lisp"
    user test ! -w "$personal/gen-010/lisp/protocol.lisp"
    user sed -i 's/(#xFFFF "Del")/(#xFFFF "Del") (#xFFBE "F1")/' "$fork/lisp/protocol.lisp"
    user sh -c 'echo lilac-save-asset >"$1/assets/saved.txt"' sh "$fork"
    user bash "$fixtures/live.sh"
    user grep -q 'saved-world-probe' "$fork/.lilac/changes.lisp"
    world verify gen-011
    world verify gen-010
    world epoch gen-011 | grep -F 'Restore point matched  @snapshots/os-001'
    world list
    btrfs property get -ts "$personal/gen-011" ro | grep -Fx ro=true
    grep -q 'os-001' "$personal/gen-011/generation.sexp"
    probe "$personal/gen-011" saved
    probe "$personal/gen-010" original
    if [[ -e $fixtures/pin ]]; then epoch_export; fi
    world publish gen-011 --registry fixture --channel local/vm --no-latest "${signing[@]}"
    grep -qi ':world' "$registry/index.sexp"
    # A valid signature authenticates the publisher. It cannot guarantee a
    # working desktop. Install a separately signed, deliberately failing trial.
    mkdir -p /tmp/publish/gen-012
    printf '#!/bin/sh\nexit 23\n' >/tmp/publish/gen-012/generix-desktop
    chmod 755 /tmp/publish/gen-012/generix-desktop
    printf '(:format 1 :id "gen-012" :slot :desktop :arch :x86_64 :executable "generix-desktop")\n' \
        >/tmp/publish/gen-012/bundle-manifest.sexp
    tar --zstd -C /tmp/publish -cf /tmp/bad.tar.zst gen-012
    user lilac-build publish /tmp/bad.tar.zst --push fixture --id gen-012 --slot desktop \
        --channel local/crash --arch x86_64 "${signing[@]}"
    world pull --registry fixture --channel local/crash --id gen-012
    world trial gen-011
    user sh -c 'echo survives >"$HOME/.world-test/keep"'
    stop_hostd
elif [[ $1 == receive ]]; then
    epoch_receive
elif [[ $1 == clone ]]; then
    epoch_clone
elif [[ $1 == restore ]]; then
    hostd autologin
    await_known_good gen-011
    probe "$personal/gen-011" saved
    world rollback
    stop_hostd
    hostd autologin
    await_known_good gen-010
    probe "$personal/gen-010" original
    user grep -q survives "$home/.world-test/keep"
    world verify gen-011
    world discard --id gen-010 --yes
    echo "PASS user rollback, preserved home and previous desktop"
    world trial gen-012
    stop_hostd
    hostd autologin
    await_known_good gen-010
    world list | grep -E '^gen-012 +user +unhealthy'
    echo "PASS early desktop exits exhaust the trial budget and relaunch the known-good"
    stop_hostd
fi
