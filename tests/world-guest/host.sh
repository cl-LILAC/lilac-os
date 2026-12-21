#!/usr/bin/env bash
# Exercise the installed client, daemon, registry, VT12 and Btrfs boot ledger.
grep -qw lilac.world_smoke=1 /proc/cmdline && [[ $(cat /sys/block/vdc/serial) == world-exchange ]] || exit 2
os_state=/var/lib/lilac/os-generations/state.sexp
swap_dir=/var/lib/lilac/local-swap
swap_active() {
    awk -v path="$swap_dir/swapfile" '$1 == path && $2 == "file" { found=1 } END { exit !found }' /proc/swaps
}
enable_after_stage() {
    # The boot clone already exists. A drop-in added now cannot be in it.
    [[ ! -e $swap_dir ]]
    lilac-ctl swap activate
    btrfs subvolume create "$swap_dir"
    chmod 700 "$swap_dir"
    printf 'unformatted' >"$swap_dir/swapfile"
    chmod 600 "$swap_dir/swapfile"
    if lilac-ctl swap enable; then exit 24; fi
    [[ ! -e $swap_dir/boot-enabled && $(cat "$swap_dir/swapfile") == unformatted ]]
    rm "$swap_dir/swapfile"
    btrfs filesystem mkswapfile --size 64M "$swap_dir/swapfile"
    lilac-ctl swap activate
    if swap_active || user lilac-ctl swap enable; then exit 25; fi
    lilac-ctl swap enable
    swap_active
    lilac-ctl swap enable
    [[ -f $swap_dir/boot-enabled ]]
    echo "PASS opted into existing swap only after host staging"
}

host_stage() {
    local d=/tmp/host-smoke hash
    tar --zstd -xf "$fixtures/host.tar.zst" -C /tmp
    # Simulate an older hardware image with a distinct, recorded stock script.
    install -m755 "$d"/lilac-{logd,splash,pre-upgrade-snapshot,sync-kernel} /usr/local/bin/
    install -Dm644 -t /etc/pacman.d/hooks "$d"/*.hook
    install -m644 "$d/services.lisp" /etc/lilac/
    echo '# old stock' >>/usr/local/bin/lilac-pre-upgrade-snapshot
    mkdir -p /etc/lilac/services.d
    echo ';; untouched local override' >/etc/lilac/services.d/local.lisp
    mkdir /tmp/stock
    cp -a --parents /etc/lilac/{policy.sexp,services.lisp} /usr/local/bin/lilac-* /usr/local/libexec/lilac-{approve,auth} /etc/pacman.d/hooks/*.hook /tmp/stock/
    lilac-build host-baseline /tmp/stock
    mkdir -p /usr/local/share/lilac
    cp -a /tmp/stock/usr/local/share/lilac/stock /usr/local/share/lilac/
    hash=$(sha256sum /tmp/parent.tar.zst | cut -d' ' -f1)
    user lilac-build publish "$fixtures/host.tar.zst" --push fixture --id host-smoke --slot host \
        --desktop-id gen-010 --desktop-sha256 "$hash" --no-latest
    user lilac-ctl gen remote-list desktop --registry fixture --sexp | grep -iq ':hosts'
    hostd autologin
    await_known_good gen-001
    source "$fixtures/repl.sh"
    epoch_open
    expect '(progn (epoch-click :herbarium) :pass)'
    epoch_settle
    expect '(progn (assert (epoch-node :pull)) (epoch-click :update-host) :pass)'
    epoch_console cancel
    [[ ! -e /var/lib/lilac/os-generations/os-host-smoke ]]
    echo 'PASS host-only approval cancellation'
    echo ';; local edit' >>/etc/lilac/services.lisp
    echo '# second edit' >>/etc/pacman.d/hooks/90-lilac-kernel-sync.hook
    expect '(progn (epoch-click :update-pair) :pass)'
    epoch_apply
    await '(let ((text (generix.epoch::message (epoch-app))))
              (when (and (not generix.world::*pending-job*)
                         (search "/etc/lilac/services.lisp" text)
                         (search "/etc/pacman.d/hooks/90-lilac-kernel-sync.hook" text)
                         (search "+;; local edit" text) (search "+# second edit" text)) :pass))' 160
    [[ ! -e /var/lib/lilac/os-generations/os-host-smoke ]]
    cp "$d/services.lisp" /etc/lilac/services.lisp
    cp "$d/90-lilac-kernel-sync.hook" /etc/pacman.d/hooks/
    echo 'PASS edited stock stopped with both paths and diffs in Epoch'
    # Retrying before the local inventory arrives must reuse the inert pull.
    expect '(progn (epoch-click :update-pair) :pass)'
    epoch_console
    grep -iq ':trial "os-host-smoke"' "$os_state"
    grep -q 'old stock' /usr/local/bin/lilac-pre-upgrade-snapshot
    await_known_good gen-001
    stop_hostd
    enable_after_stage
    echo 'PASS paired release scheduled without changing running host or login'
}

host_boot() {
    local root owner other
    root=$(findmnt -no FSROOT -M /)
    if [[ $1 == host-fallback ]]; then
        [[ $root == /@snapshots/os-001 || $root == /@root ]]
        lilac-ctl swap activate
        [[ -f $swap_dir/swapfile && ! -e $swap_dir/boot-enabled ]]
        if swap_active; then exit 26; fi
        echo 'PASS disabled swap stays off on fallback, file preserved'
        grep -iq ':trial nil' "$os_state"
        grep -iq ':boot-trial-exhausted' "$os_state"
        hostd autologin
        await_known_good gen-001
        echo 'PASS unattended fallback and original desktop'
        return
    fi
    [[ $root == /@snapshots/os-host-smoke ]]
    grep -q 'untouched local override' /etc/lilac/services.d/local.lisp
    if grep -q 'old stock' /usr/local/bin/lilac-pre-upgrade-snapshot; then exit 22; fi
    if [[ $1 == host-desktop ]]; then
        hostd autologin
        await_known_good gen-010
        world inventory --sexp | grep -iq ':host-update nil'
        echo 'PASS independent desktop trial confirmed without a stale notice'
        return
    fi
    grep -iq ':trial-boot-attempts 1' "$os_state"
    if [[ $1 == host-abandon ]]; then
        lilac-ctl swap activate
        lilac-ctl swap disable
        swap_active
        echo 'PASS disabling boot activation keeps live swap online'
        hostd autologin
        await_known_good gen-001
        sleep 22
        grep -iq ':trial "os-host-smoke"' "$os_state"
        echo 'PASS no confirmation when core services are absent'
        return
    fi
    hostd autologin config-only
    mkdir -p /run/cl-init
    sed -e '/^(:name :greeter/,$d' -e '/^(:name :iwd/,/^$/d' -e '/^(:name :chronyd/,/^$/d' \
        -e 's|"/run/lilac/hostd.sock")|"/run/lilac/hostd.sock" "--no-auto-dhcp" "--session-config" "/run/lilac/vm-session.sexp")|' \
        /etc/lilac/services.lisp >/run/core.lisp
    cl-init --serve --manifest /run/core.lisp --socket /run/cl-init/control.sock >/run/world-hostd.log 2>&1 &
    for i in {1..70}; do
        if [[ -S /run/lilac/hostd.sock ]] && world_selection_is gen-001 gen-010 gen-001 gen-010; then break; fi
        sleep 1
    done
    world status
    grep -iq ':known-good "os-host-smoke"' "$os_state"
    world_selection_is gen-001 gen-010 gen-001 gen-010
    swap_active
    lilac-ctl swap status --sexp | grep -F '(:ACTIVE T :ENABLED T)'
    echo 'PASS cl-init activated swap enabled after the boot clone was staged'
    echo 'PASS offline host auto-confirmed before scheduling the account trial'
    owner=$(world inventory --sexp)
    other=$(lilac-ctl world inventory --sexp)
    grep -iq ':host-update "Host confirmed. Sign out' <<<"$owner"
    grep -iq ':host-update nil' <<<"$other"
    if grep -iq ':trial-token' <<<"$owner$other"; then exit 23; fi
    echo 'PASS only the approving account sees the sign-out notice, neither sees the token'
    source "$fixtures/repl.sh"
    epoch_open
    expect '(when (and (epoch-node :trial-banner)
                       (or (not (fboundp (quote generix.epoch::host-update-note)))
                           (epoch-node :host-update-banner))) :pass)'
    echo 'PASS pending desktop trial visible on the Epoch overview'
}
