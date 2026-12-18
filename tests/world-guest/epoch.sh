#!/usr/bin/env bash
# Run only from main.sh on disposable, serial-number-checked QEMU targets.
grep -qw lilac.world_smoke=1 /proc/cmdline && [[ $(cat /sys/block/vdc/serial) == world-exchange ]] || exit 2

exchange=/var/lib/lilac/replicas/exchange/1000
pair_setup() {
    lilac-ctl replica init "$1"
    lilac-ctl replica exchange 1000
    cp "/var/lib/lilac/replicas/$1.peer" /run/transfer/
    sha256sum "/var/lib/lilac/replicas/$1.peer" | cut -d' ' -f1 >"/run/transfer/$1.sum"
}
trust_fixture() {
    # Both fingerprints originate on isolated test disks controlled by this harness.
    lilac-ctl replica trust "/run/transfer/$1.peer" "$(cat "/run/transfer/$1.sum")"
}
epoch_setup() {
    case "$1" in
        pair)
            pair_setup z13
            echo receiver >/etc/hostname
            echo receiver-home >"$home/receiver-home"
            echo "PASS separate receiver paired"
            exit 0
            ;;
        save)
            pair_setup steam-machine1
            trust_fixture z13
            echo sender >/etc/hostname
            echo sender-home >"$home/sender-home"
            echo source-root >/etc/epoch-source
            ;;
        receive)
            trust_fixture steam-machine1
            ;;
        restore) return ;;
    esac
    # No production credential is used. Only QEMU's emulated keyboard sees
    # the ephemeral test password after an independent VT has been selected.
    { printf 'lilac:'; cat "$fixtures/pin"; } | chpasswd
    id -nG lilac | grep -qw wheel || usermod -aG wheel lilac
    for mod in i8042 atkbd serio_raw evdev; do modprobe "$mod" 2>/dev/null || :; done
    test -c /dev/tty12
    test -c /dev/vcs1
}

epoch_console() {
    local choice=EPOCH_APPROVE
    if [[ ${1:-} == cancel ]]; then choice=EPOCH_REFUSE; fi
    epoch_apply
    for attempt in {1..160}; do
        if [[ -c /dev/vcs12 ]] && grep -aq 'Check the action' /dev/vcs12; then break; fi
        sleep .1
    done
    if ! grep -aq 'Check the action' /dev/vcs12 2>/dev/null; then
        evaluate '(generix.epoch::message (epoch-app))'
        echo "VT prompt missing, got $reply"
        return 1
    fi
    echo EPOCH_SWITCH
    for attempt in {1..80}; do
        if grep -aq 'Login password' /dev/vcs12; then break; fi
        sleep .1
    done
    grep -aq 'Login password' /dev/vcs12
    echo "$choice"
    if [[ $choice == EPOCH_REFUSE ]]; then
        await '(when (and (not generix.world::*pending-job*) (generix.epoch::problem-p (epoch-app))) :pass)' 100
    else
        epoch_settle
    fi
}

epoch_console_test() {
    source "$fixtures/repl.sh"
    epoch_open
    expect '(progn (epoch-click :os)
              (setf (generix.epoch::field (epoch-app) :new-os) "os-vt")
              (epoch-click :os-create) :pass)'
    epoch_console cancel
    test ! -e /var/lib/lilac/os-generations/os-vt
    expect '(progn (epoch-click :os-create) :pass)'
    epoch_console
    test -f /var/lib/lilac/os-generations/os-vt/generation.sexp
    user lilac-ctl auth status | grep -iv 'authenticated yes' >/dev/null
    if user lilac-ctl os create os-unapproved 2>/dev/null; then return 1; fi
    echo "PASS VT cancellation, real PAM, OS snapshot and no reusable authorization"
    expect '(progn (generix.epoch::show-page (epoch-app) :os :boot "os-001")
                   (assert (null (epoch-node :os-delete)))
                   (generix.epoch::show-page (epoch-app) :os :boot "os-vt")
                   (epoch-click :os-delete) :pass)'
    epoch_console
    test ! -e /var/lib/lilac/os-generations/os-vt
    test -f /var/lib/lilac/os-generations/os-001/generation.sexp
    echo "PASS removed only the throwaway unused pair, baseline protected"
}

epoch_pull() {
    expect '(progn (epoch-click :herbarium) :pass)'
    epoch_settle
    expect '(progn (epoch-click :pull) :pass)'
    epoch_apply
    epoch_settle
    world status | grep 'Running gen-001  Next login gen-001'
    echo "PASS verified GUI pull leaves login alone"
    exec 3>&-
}

epoch_export() {
    source "$fixtures/repl.sh"
    epoch_open
    expect '(progn (generix.epoch::start-transfer (epoch-app) "gen-011") :pass)'
    epoch_settle
    expect '(progn (epoch-click :publish) :pass)'
    epoch_apply
    epoch_settle
    expect '(let ((rows (generix.epoch::releases (epoch-app))))
               (assert (getf (generix.epoch::by-id "gen-010" rows) :latest-p))
               (assert (not (getf (generix.epoch::by-id "gen-011" rows) :latest-p)))
               (assert (equal (getf (generix.epoch::by-id "gen-011" rows) :sha256)
                              (generix.epoch::metadata (generix.epoch::desktop (epoch-app) "gen-011")
                                                      :bundle-sha256))) :pass)'
    echo "PASS Epoch published the exact retained desktop without moving the channel default"
    expect '(let ((app (epoch-app)))
               (generix.epoch::start-transfer app "gen-011")
               (setf (generix.epoch::transfer-kind app) :replica)
               (generix.epoch::select-object app :transfer-kind :replica)
               (assert (not (generix.epoch::include-home-p app)))
               (epoch-click :export) :pass)'
    epoch_console
    install -d -o lilac -m 0700 /run/transfer/media
    local fresh item
    fresh=$(echo "$exchange"/outbox/*.epoch)
    user cp "$fresh" /run/transfer/media/current.epoch
    echo "PASS private export, no home selected"
    # The install baseline predates /etc/epoch-source. Send it alongside
    # a new and separately sealed home capture from this disposable guest.
    expect '(let ((app (epoch-app)))
               (generix.epoch::select-object app :transfer-kind :replica)
               (epoch-click :capture)
               (assert (equal "os-001" (generix.epoch::capture app)))
               (epoch-click :home-choice)
               (assert (generix.epoch::include-home-p app))
               (epoch-click :export) :pass)'
    epoch_console
    for item in "$exchange"/outbox/*.epoch; do
        if [[ $item != "$fresh" ]]; then
            user cp "$item" /run/transfer/media/earlier.epoch
        fi
    done
    test -s /run/transfer/media/earlier.epoch
    echo "PASS separate sealed point and explicit home export"
    exec 3>&-
}

epoch_receive() {
    user cp /run/transfer/media/*.epoch "$exchange/inbox/"
    hostd autologin
    await_known_good gen-001
    source "$fixtures/repl.sh"
    epoch_open
    expect '(let* ((app (epoch-app)) (box (generix.epoch::data app :replication)))
               (generix.epoch::start-transfer app "gen-001")
               (setf (generix.epoch::transfer-kind app) :replica)
               (assert (= 2 (length (getf box :inbox))))
               (generix.epoch::select-object app :incoming "current.epoch")
               (epoch-click :import) :pass)'
    epoch_console
    local store
    store=$(echo /var/lib/lilac/replicas/store/*)
    btrfs property get -ts "$store/volumes/root" ro | grep -Fx ro=true
    grep -Fx sender "$store/volumes/root/etc/hostname"
    test ! -e "$store/volumes/home"
    test ! -e "$personal/gen-011"
    expect '(progn (generix.epoch::select-object (epoch-app) :incoming "earlier.epoch")
                   (epoch-click :import) :pass)'
    epoch_console
    local homes=(/var/lib/lilac/replicas/store/*/volumes/home)
    [[ ${#homes[@]} == 1 && -d ${homes[0]} ]]
    local earlier=${homes[0]%/volumes/home}
    test "$earlier" != "$store"
    btrfs property get -ts "$earlier/volumes/root" ro | grep -Fx ro=true
    btrfs property get -ts "$earlier/volumes/home" ro | grep -Fx ro=true
    test ! -e "$earlier/volumes/root/etc/epoch-source"
    grep -Fx sender-home "$earlier/volumes/home/${home#/home/}/sender-home"
    grep -Fx receiver-home "$home/receiver-home"
    test ! -e "$home/sender-home"
    test ! -e "$personal/gen-011"
    echo "PASS earlier root excludes later edits, additional home sealed alone, local home unchanged"
    expect '(let* ((app (epoch-app)) (box (generix.epoch::data app :replication))
                   (replica (find :current (getf box :stored) :key (lambda (r) (getf r :source)))))
               (assert (and replica (not (getf replica :home)) (= 2 (length (getf box :stored)))))
               (let ((other (find-if (lambda (r) (getf r :home)) (getf box :stored))))
                 (assert (and (getf other :home-captured) (getf other :base-created) (getf other :restore-id)))
                 (generix.epoch::select-object app :stored (getf other :id)))
               (generix.epoch::select-object app :stored (getf replica :id))
               (setf (generix.epoch::field app :replica-os) "os-dogfood")
               (epoch-click :prepare) :pass)'
    epoch_console
    world verify gen-011
    world status | grep 'Running gen-001  Next login gen-001'
    grep -Fx sender "$store/volumes/root/etc/hostname"
    mkdir -p /run/clone
    mount -t btrfs -o subvol=@snapshots/os-dogfood /dev/vda2 /run/clone
    grep -Fx receiver /run/clone/etc/hostname
    grep -Fx source-root /run/clone/etc/epoch-source
    for path in /etc/fstab /etc/passwd /etc/shadow /etc/group; do
        test "$(sha256sum < "$path")" = "$(sha256sum < "/run/clone$path")"
    done
    umount /run/clone
    echo "PASS receiver identity on adapted clone, sealed original unchanged, inert desktop"
    expect '(progn (generix.epoch::show-page (epoch-app) :os :boot "os-dogfood")
                   (epoch-click :os-trial) :pass)'
    epoch_console
    grep -qi ':trial "os-dogfood"' /var/lib/lilac/os-generations/state.sexp
    exec 3>&-
    stop_hostd
}

epoch_clone() {
    grep -Fx receiver /etc/hostname
    grep -Fx source-root /etc/epoch-source
    grep -Fx receiver-home "$home/receiver-home"
    test ! -e "$home/sender-home"
    hostd autologin
    await_known_good gen-001
    source "$fixtures/repl.sh"
    epoch_open
    expect '(progn (epoch-click :os) (epoch-click :os-confirm) :pass)'
    epoch_console
    expect '(progn (generix.epoch::show-page (epoch-app) :local :desktop "gen-011")
                   (epoch-click :world-trial) :pass)'
    epoch_apply
    epoch_settle
    world status | grep 'Running gen-001  Next login gen-011  Known good gen-001  Trial gen-011'
    exec 3>&-
    stop_hostd
    hostd autologin
    await_known_good gen-011
    probe "$personal/gen-011" saved
    echo "PASS booted private clone and confirmed OS before trying the matching saved desktop"
    stop_hostd
}
