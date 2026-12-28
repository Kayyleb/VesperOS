#!/bin/sh
# dualboot_test.sh
#
# Installing beside another system: vesper-install and vesper-espcheck with made-up disks.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later

set -eu

work=$(mktemp -d)
work=$(CDPATH='' cd "$work" && pwd -P)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
cd "$(dirname "$0")/../.."
includes=$PWD/config/includes.chroot
launcher=$includes/usr/local/bin/vesper-install
job=$includes/usr/lib/calamares/modules/vesper-espcheck/main.py
startup=$PWD/src/vesper-startup
fallback=$startup/usr/lib/vesper/efi-fallback

cd "$work"
unset XDG_RUNTIME_DIR VESPER_INSTALL_LOCKED flock_held contending_launcher
export LC_ALL=C PYTHONDONTWRITEBYTECODE=1
export PATH="$work/bin:$PATH" TMPDIR="$work/tmp" VESPER_LIVE_MEDIUM="$work/live medium"
export VESPER_ROOT="$work/installed root"
export calls="$work/calls" disks="$work/disks"
export VESPER_LOCALE_CONF="$work/locale.conf" VESPER_ZONE_TAB="$work/zone.tab" live_zone=Etc/UTC tee_status=0
shipped_locale=$includes/etc/calamares/modules/locale.conf
cp "$shipped_locale" "$VESPER_LOCALE_CONF"
printf '# tz database timezones\nSH\t-1555-00542\tAtlantic/St_Helena\nDE\t+5230+01322\tEurope/Berlin\tmost of Germany\nAR\t-3436-05827\tAmerica/Argentina/Buenos_Aires\tBuenos Aires (BA, CF)\n' >"$VESPER_ZONE_TAB"
mkdir bin "$TMPDIR" "$VESPER_LIVE_MEDIUM"

# Record argument boundaries, including the launcher's multi-line dialog and
# arguments containing spaces. No stub accesses a host device.
cat >bin/stub <<'SH'
#!/bin/sh
set -eu
tool=${0##*/}
echo "$tool" >>"$calls/tools"
for arg do printf '<%s>\n' "$arg"; done >>"$calls/$tool"
bad_call() {
    printf 'unexpected %s call: %s\n' "$tool" "$*" >>"$calls/errors"
    exit 1
}
case $tool in
    flock)
        printf '%s\n' "${VESPER_INSTALL_LOCKED-unset}" >"$calls/flock.env"
        [ "$#" -ge 5 ] && [ "$1" = -n ] && [ "$2" = -E ] && [ "$3" = 0 ] || bad_call "$@"
        shift 4
        [ "${flock_held:-0}" = 0 ] || exit 0
        exec "$@" ;;
    lsblk)
        if [ "$#" = 2 ] && [ "$1" = -rnpo ] && [ "$2" = NAME,PKNAME,PARTTYPE ]; then
            cat "$disks/rows"
            exit "$lsblk_status"
        elif [ "$#" = 3 ] && [ "$1" = -rnpo ] && [ "$2" = PKNAME ] && [ "$3" = "$medium_source" ]; then
            awk -v source="$3" '$1 == source {print $2}' "$disks/rows"
        elif [ "$*" = '-rnpo NAME,PKNAME,FSTYPE' ]; then
            # Whole disks have only a name; Windows' partitions are in this file.
            printf '/dev/sda  \n/dev/sda1 /dev/sda vfat\n'
            cat "$disks/ntfs" 2>/dev/null || :
        elif [ "$#" = 3 ] && [ "$1" = -dnro ] && [ "$2" = PTTYPE ]; then
            printf %s "$3" >"$calls/asked"
            [ -s "$calls/table" ] || exit 1
            cat "$calls/table"
        else
            bad_call "$@"
        fi ;;
    findmnt)
        if [ "$#" = 3 ] && [ "$1" = -rno ] && [ "$2" = SOURCE ] && [ "$3" = "$VESPER_LIVE_MEDIUM" ]; then
            printf '%s\n' "$medium_source"
        elif [ "$#" = 4 ] && [ "$1" = -rno ] && [ "$2" = SOURCE ] && [ "$3" = --mountpoint ] &&
            [ "${4#"$TMPDIR"/}" != "$4" ]; then
            # The launcher asks whether its probe is still mounted (a link, here).
            [ -L "$4" ] || exit 1
            echo /dev/probe
        elif [ "$*" = '-rno TARGET,SOURCE -t vfat' ]; then
            # Mounts there already: someone's stick, and what earlier checks left.
            echo '/media/user/stick /dev/sdq1'
            cat "$calls/left" 2>/dev/null || :
        elif [ "$#" = 4 ] && [ "$1" = -rno ] && [ "$2" = SOURCE ] && [ "$3" = --mountpoint ]; then
            cat "$calls/sources"
            exit "$findmnt_status"
        elif [ "$#" = 4 ] && [ "$1" = -rno ] && [ "$2" = TARGET ] && [ "$3" = --source ]; then
            # Where a partition is mounted already, if it is.
            [ -s "$calls/targets" ] || exit 1
            cat "$calls/targets"
        else
            bad_call "$@"
        fi ;;
    sudo)
        [ "${1:-}" = -n ] || bad_call "$@"
        shift
        # Besides mounts, only locale.conf and its copy are written, whole and then moved
        # into place.
        case $1:$# in
            mount:*|umount:*) exec "$@" ;;
            ntfs-3g.probe:3) exec "$@" ;;
            tee:2)
                case $2 in "$VESPER_LOCALE_CONF.new"|"$VESPER_LOCALE_CONF.shipped.new") ;; *) bad_call "$@" ;; esac
                [ "$tee_status" = 0 ] || exit 1
                exec "$@" ;;
            mv:3)
                case "$2 $3" in
                    "$VESPER_LOCALE_CONF.new $VESPER_LOCALE_CONF") ;;
                    "$VESPER_LOCALE_CONF.shipped.new $VESPER_LOCALE_CONF.shipped") ;;
                    *) bad_call "$@" ;;
                esac
                exec "$@" ;;
            *) bad_call "$@" ;;
        esac ;;
    ntfs-3g.probe)
        # Its exit code: what the case says about this partition.
        [ "$#" = 2 ] && [ "$1" = --readwrite ] || bad_call "$@"
        exit "$(cat "$disks/${2##*/}.state")" ;;
    timeout)
        [ "$1 $2" = '10 busctl' ] || bad_call "$@"
        shift
        exec "$@" ;;
    busctl)
        [ "$*" = '--user call org.a11y.Bus /org/a11y/bus org.a11y.Bus GetAddress' ] || bad_call "$@"
        [ -n "${a11y_answer:-}" ] || exit 1
        printf '%s\n' "$a11y_answer" ;;
    timedatectl)
        [ "$*" = 'show --property=Timezone --value' ] || bad_call "$@"
        [ -n "$live_zone" ] || exit 1
        printf '%s\n' "$live_zone" ;;
    mount)
        opts= fs=
        while getopts 'o:t:' flag; do
            case $flag in o) opts=$OPTARG ;; t) fs=$OPTARG ;; *) bad_call "$@" ;; esac
        done
        shift "$((OPTIND - 1))"
        [ "$#" = 2 ] && [ "$fs" = vfat ] || bad_call "$@"
        case ,$opts, in *,rw,*) bad_call "$opts" ;; *,ro,*) ;; *) bad_call "$opts" ;; esac
        case $2 in "$TMPDIR"/*) ;; *) bad_call "$@" ;; esac
        printf '%s\n' "$1" >>"$calls/devices"
        fixture=$disks/${1##*/}
        [ -d "$fixture" ] || exit 1
        rmdir "$2"
        ln -s "$fixture" "$2"
        printf '%s\n' "$2" >>"$calls/mounted"
        # Someone logs out just now: the launcher gets the signal while it waits for mount.
        [ -z "${signal_in_mount:-}" ] || kill -TERM "$(cat "$calls/launcher.pid")" ;;
    umount)
        [ "$#" = 1 ] || bad_call "$@"  # Not umount -l: the partition stays in use.
        case $1 in "$TMPDIR"/*) ;; *) bad_call "$@" ;; esac
        [ -L "$1" ] || bad_call "$@"
        # Busy the first umount_busy times.
        echo x >>"$calls/umounts"
        [ "$(wc -l <"$calls/umounts" | tr -d ' ')" -gt "$umount_busy" ] || exit 32
        rm "$1"
        mkdir "$1"
        printf '%s\n' "$1" >>"$calls/unmounted" ;;
    kdialog)
        while [ "$#" -gt 0 ]; do
            if [ "$1" = --warningcontinuecancel ] || [ "$1" = --error ]; then
                printf '%s\n' "$1" >"$calls/kind"
                printf '%s\n' "$2" >"$calls/message"
                break
            fi
            shift
        done
        exit "$dialog_status" ;;
    calamares-install-debian)
        cp "$VESPER_LOCALE_CONF" "$calls/locale.seen" 2>/dev/null || :  # What the installer would read.
        printf '%s\n' "${VESPER_INSTALL_LOCKED-unset}" >"$calls/calamares.env"
        printf '%s\n' "${VESPER_A11Y_BUS-unset}" >"$calls/a11y.seen"
        if [ -n "${contending_launcher:-}" ]; then
            # Start a second copy while this installer is still running.
            mkdir "$calls/contender"
            : >"$calls/contender/tools"
            launcher=$contending_launcher
            unset contending_launcher VESPER_INSTALL_LOCKED
            calls="$calls/contender" "$launcher" "$@"
        fi ;;
    sleep) ;;
    debconf-set-selections) cat >>"$calls/$tool.stdin" ;;
esac
SH
chmod +x bin/stub
for tool in lsblk findmnt sudo ntfs-3g.probe timedatectl timeout busctl mount umount sleep kdialog calamares-install-debian grub-install debconf-set-selections; do
    ln -s stub "bin/$tool"
done

fail() { printf 'FAIL: %s: %s\n' "$label" "$*" >&2; exit 1; }

new_case() {
    label=$1
    rm -rf "$calls"
    mkdir "$calls"
    : >"$calls/tools"
}

# Set up whole-disk rows (both remaining fields empty) and a partition
# containing the live medium. Each case supplies the other partitions.
gpt=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
linux_type=0fc63daf-8483-4772-8e79-3d69d8477de4
new_launcher_case() {
    new_case "$1"
    rm -rf "$disks"
    mkdir "$disks"
    medium_source=/dev/sdz1
    dialog_status=0
    lsblk_status=0
    umount_busy=0
    export medium_source dialog_status lsblk_status umount_busy
    printf '%s  \n' /dev/sda /dev/sdz >"$disks/rows"
    printf '%s\n' "/dev/sdz1 /dev/sdz $linux_type" >>"$disks/rows"
    for log in devices mounted unmounted; do : >"$calls/$log"; done
}

# An unreadable partition has a real lsblk row but no mountable fixture.
partition() {
    dev=$1 type=$2 content=$3
    printf '%s %s %s\n' "$dev" "${dev%?}" "$type" >>"$disks/rows"
    dir=$disks/${dev##*/}
    case $content in
        unreadable) return ;;
        empty) mkdir "$dir" ;;
        *) mkdir -p "$dir/EFI/$content"
           touch "$dir/EFI/$content/grub.cfg" ;;
    esac
}

run_launcher() {
    "$launcher" '--debug' 'argument with spaces' ''
}

# The remaining arguments name exactly the devices we expect to try mounting.
launch() {
    choice=$1
    shift
    run_launcher || fail 'launcher returned non-zero'
    [ ! -e "$calls/errors" ] || fail "$(cat "$calls/errors")"
    grep -Fxq findmnt "$calls/tools" || fail 'never located the live medium'
    : >expected
    mounts=0
    for dev do
        printf '%s\n' "$dev" >>expected
        if [ -d "$disks/${dev##*/}" ]; then mounts=$((mounts + 1)); fi
    done
    sort expected >expected.sorted
    sort "$calls/devices" >actual.sorted
    diff -u expected.sorted actual.sorted || fail 'wrong devices probed'
    [ "$(awk 'END {print NR}' "$calls/mounted")" = "$mounts" ] || fail 'wrong number of successful mounts'
    sort "$calls/mounted" >expected.sorted
    sort "$calls/unmounted" >actual.sorted
    diff -u expected.sorted actual.sorted || fail 'successful mounts and unmounts differ'
    [ -z "$(cd "$TMPDIR" && find . ! -name . -print)" ] || fail 'temporary mount directory leaked'
    if [ "$choice" = silent ]; then
        [ ! -e "$calls/kdialog" ] || fail 'unexpected dialog'
    else
        [ "$(grep -cx kdialog "$calls/tools")" = 1 ] || fail 'expected one dialog'
        [ -s "$calls/message" ] && [ "$(cat "$calls/kind")" = --warningcontinuecancel ] ||
            fail 'expected --warningcontinuecancel with a message'
    fi
    if [ "$choice" = cancel ]; then
        [ ! -e "$calls/calamares-install-debian" ] || fail 'started Calamares after Cancel'
    else
        [ "$(grep -cx calamares-install-debian "$calls/tools")" = 1 ] || fail 'expected one Calamares launch'
        printf '<%s>\n' '--debug' 'argument with spaces' '' >expected
        diff -u expected "$calls/calamares-install-debian" || fail 'installer arguments changed'
    fi
}

message_has() { grep -Fq "$1" "$calls/message" || fail "dialog missing $1"; }
found_debian() {
    message_has 'Debian boot loader'
    message_has "$1"
    message_has 'Manual partitioning'
    message_has '/boot/efi'
}

for type in "$gpt" C12A7328-F81F-11D2-BA4B-00A0C93EC93B 0xef; do
    new_launcher_case "Debian ESP ($type)"
    partition /dev/sda1 "$type" debian
    launch continue /dev/sda1
    found_debian /dev/sda1
done
new_launcher_case 'Cancel after Debian warning'
partition /dev/sda1 "$gpt" debian
dialog_status=2
launch cancel /dev/sda1
found_debian /dev/sda1

for layout in ubuntu Microsoft BOOT empty; do
    new_launcher_case "clean ESP ($layout)"
    partition /dev/sda1 "$gpt" "$layout"
    launch silent /dev/sda1
done
# The screen reader's bus: its address goes along, and anything else doesn't.
bus='unix:path=/run/user/1000/at-spi/bus_0,guid=0123abcd'
export a11y_answer
for answer in "$bus" '' 'tcp:host=elsewhere' none; do
    a11y_answer=$(printf 's "%s"' "$answer")
    if [ "$answer" = none ]; then a11y_answer=; fi
    new_launcher_case "accessibility bus ($answer)"
    launch silent
    grep -qx timeout "$calls/tools" || fail 'asks the bus without a time limit'
    case $answer in unix:*) expected=$bus ;; *) expected= ;; esac
    [ "$(cat "$calls/a11y.seen")" = "$expected" ] || fail "the installer got $(cat "$calls/a11y.seen")"
done
unset a11y_answer
new_launcher_case 'no ESP'
launch silent

for choice in continue cancel; do
    new_launcher_case "lsblk fails ($choice)"
    # Even if lsblk prints a usable row before failing, the launcher must not probe it.
    partition /dev/sda1 "$gpt" debian
    lsblk_status=1
    if [ "$choice" = cancel ]; then dialog_status=2; fi
    launch "$choice"
    [ ! -e "$calls/mount" ] || fail 'mounted a partition after lsblk failed'
    case $(head -n 1 "$calls/message") in
        "Vesper couldn't list this computer's disks"*) ;;
        *) fail 'wrong disk enumeration warning' ;;
    esac
    message_has 'choose "Manual partitioning"'
    message_has 'Create a 512 MiB FAT32 partition, set its mount point to /boot/efi and give it the "boot" flag'
    message_has 'Leave the existing EFI partition as it is: no mount point, not formatted'
done

new_launcher_case 'Debian files on a Linux partition'
partition /dev/sda1 "$linux_type" debian
launch silent

for source in /dev/sdz1 /dev/sdz; do
    new_launcher_case "ESP on the live disk ($source)"
    medium_source=$source
    partition /dev/sdz2 "$gpt" debian
    partition /dev/sda1 "$gpt" empty
    launch silent /dev/sda1
done

new_launcher_case 'unreadable ESP'
partition /dev/sda1 "$gpt" unreadable
launch continue /dev/sda1
message_has "couldn't check"
message_has /dev/sda1

# Something looked at the new mount for a moment.
new_launcher_case 'busy at first'
partition /dev/sda1 "$gpt" empty
partition /dev/sda2 "$gpt" empty
umount_busy=3
launch silent /dev/sda1 /dev/sda2
[ "$(grep -c '^<umount>$' "$calls/sudo")" = 5 ] || fail 'expected three unmounts that fail and two that work'

# The probe can't be let go: Calamares must not start on a partition in use. The mount stays
# where it can be seen: umount -l would only hide that the partition is in use.
new_launcher_case 'the unmount never works'
partition /dev/sda1 "$gpt" debian
partition /dev/sda2 "$gpt" empty
umount_busy=99
if run_launcher; then fail 'the launcher succeeded'; fi
[ ! -e "$calls/errors" ] || fail "$(cat "$calls/errors")"
[ ! -e "$calls/calamares-install-debian" ] || fail 'started Calamares with the probe still mounted'
[ "$(cat "$calls/devices")" = /dev/sda1 ] || fail 'went on to the next partition'
[ "$(cat "$calls/kind")" = --error ] || fail 'the dialog offers to continue'
message_has /dev/sda1
message_has 'Nothing on this computer was changed'
message_has 'Restart'
mount_dir=$(cat "$calls/mounted")
[ -L "$mount_dir" ] || fail 'the probe mount is gone, so this tests nothing'

# Opened again, it doesn't mistake the partition for free: the kernel would let it mount and
# unmount the same one a second time.
for left in "$mount_dir" "$TMPDIR/vesper-espcheck.abc123"; do
    new_launcher_case "still in use from before (${left##*/})"
    [ -L "$left" ] || ln -s "$mount_dir" "$left"
    echo "$left /dev/sda1" >"$calls/left"
    partition /dev/sda1 "$gpt" empty
    umount_busy=99
    if run_launcher; then fail 'the launcher succeeded'; fi
    [ ! -e "$calls/errors" ] || fail "$(cat "$calls/errors")"
    [ ! -e "$calls/calamares-install-debian" ] || fail 'started Calamares'
    [ ! -s "$calls/devices" ] || fail 'mounted it again'
    [ "$(cat "$calls/kind")" = --error ] || fail 'the dialog offers to continue'
    message_has /dev/sda1
done
new_launcher_case 'in use before, free now'
echo "$mount_dir /dev/sda1" >"$calls/left"
partition /dev/sda1 "$gpt" empty
run_launcher || fail 'launcher returned non-zero'
[ ! -e "$calls/errors" ] || fail "$(cat "$calls/errors")"
[ -e "$calls/calamares-install-debian" ] || fail 'did not start Calamares'
[ ! -L "$mount_dir" ] || fail 'did not unmount what was left'
[ "$(cat "$calls/devices")" = /dev/sda1 ] || fail 'did not check the partition again'
rmdir "$mount_dir" "${mount_dir%/*}"
unlink "$TMPDIR/vesper-espcheck.abc123"

# Windows' partitions, and what ntfs-3g.probe says of each: 14, it is only asleep.
windows_is() {
    for state do
        name=${state%:*}
        printf '/dev/%s /dev/%s ntfs\n' "$name" "${name%?}" >>"$disks/ntfs"
        echo "${state#*:}" >"$disks/${state%:*}.state"
    done
}
# sdz is the live medium's disk.
for states in '' 'sda3:0 sda4:0' 'sda3:15' 'sda3:13 sda4:12' 'sda3:19' 'sdz2:14'; do
    new_launcher_case "Windows is not asleep ($states)"
    # shellcheck disable=SC2086 # words
    windows_is $states
    launch silent
done
for choice in continue cancel; do
    new_launcher_case "Windows is asleep ($choice)"
    windows_is sda3:14 sda4:0 sdb1:14
    [ "$choice" = continue ] || dialog_status=2
    launch "$choice"
    message_has "Windows wasn't shut down completely: /dev/sda3 /dev/sdb1"
    message_has 'Click Restart in its Start menu, not Shut down'
    ! grep -q sda4 "$calls/message" || fail 'names a partition that is fine'
done
new_launcher_case 'Windows is asleep, and cancelled: no more questions'
windows_is sda3:14
partition /dev/sda1 "$gpt" debian
dialog_status=2
launch cancel /dev/sda1
message_has 'only asleep'
echo 'PASS: the launcher says that Windows is only asleep'

new_launcher_case 'a signal while the probe is being mounted'
partition /dev/sda1 "$gpt" debian
status=0
signal_in_mount=1 sh -c 'echo $$ >"$calls/launcher.pid"; exec "$0"' "$launcher" || status=$?
[ "$status" = 130 ] || fail "the signal did not stop the launcher: $status"
[ -s "$calls/mounted" ] || fail 'nothing was mounted, so this tests nothing'
diff "$calls/mounted" "$calls/unmounted" || fail 'left the probe mounted'
[ -z "$(cd "$TMPDIR" && find . ! -name . -print)" ] || fail 'temporary mount directory leaked'
[ ! -e "$calls/calamares-install-debian" ] || fail 'started Calamares'

# umount fails because the mount is gone already (here: before the launcher asks).
new_launcher_case 'already unmounted by something else'
partition /dev/sda1 "$gpt" empty
cat >bin/umount-gone <<'SH'
#!/bin/sh
for dir do :; done
[ ! -L "$dir" ] || { unlink "$dir"; mkdir "$dir"; }
exit 32
SH
chmod +x bin/umount-gone
ln -sf umount-gone bin/umount
run_launcher || fail 'launcher returned non-zero'
[ -e "$calls/calamares-install-debian" ] || fail 'did not start Calamares although nothing is mounted'
[ -z "$(cd "$TMPDIR" && find . ! -name . -print)" ] || fail 'temporary mount directory leaked'
ln -sf stub bin/umount

new_launcher_case 'unreadable and Debian ESPs'
partition /dev/sda1 "$gpt" unreadable
partition /dev/sda2 "$gpt" debian
launch continue /dev/sda1 /dev/sda2
found_debian /dev/sda2
grep -F "couldn't check" "$calls/message" | grep -Fq /dev/sda1 || fail 'wrong unreadable device'
grep -F 'Debian boot loader' "$calls/message" | grep -Fq /dev/sda2 || fail 'wrong Debian device'

new_launcher_case 'one of two ESPs has Debian'
partition /dev/sda1 "$gpt" debian
partition /dev/sda2 "$gpt" ubuntu
launch continue /dev/sda1 /dev/sda2
found_debian /dev/sda1
if grep -Fq /dev/sda2 "$calls/message"; then fail 'dialog named clean ESP'; fi
echo 'PASS: launcher disk selection, read-only mounts, warning, Continue, Cancel and cleanup'

cmp -s "$shipped_locale" "$VESPER_LOCALE_CONF" || fail 'locale.conf changed although the live session is on UTC'

# A time zone set in the live session: the installer starts on it.
zone_case() {  # LIVE-ZONE REGION ZONE: what the installer reads.
    new_launcher_case "live time zone [$1]"
    live_zone=$1
    launch silent
    [ "$(sed -n 's/^region: //p; s/^zone: //p' "$calls/locale.seen" | tr '\n' ' ')" = "\"$2\" \"$3\" " ] ||
        fail "the installer reads $(sed -n '/^region:/p; /^zone:/p' "$calls/locale.seen")"
    # Nothing else in the file changes.
    grep -vE '^(region|zone):' "$shipped_locale" >expected
    grep -vE '^(region|zone):' "$calls/locale.seen" | diff -u expected - || fail 'other lines of locale.conf changed'
    [ ! -e "$VESPER_LOCALE_CONF.new" ] || fail 'left locale.conf.new behind'
}
zone_case Europe/Berlin Europe Berlin
# Opened again after the zone was taken back, the page starts as shipped.
zone_case Etc/UTC Atlantic St_Helena
cmp -s "$shipped_locale" "$VESPER_LOCALE_CONF" || fail 'locale.conf is not as shipped'
zone_case Europe/Berlin Europe Berlin
zone_case '' Atlantic St_Helena
zone_case Europe/Berlin Europe Berlin
zone_case America/Argentina/Buenos_Aires America Argentina/Buenos_Aires
zone_case Atlantic/St_Helena Atlantic St_Helena
if grep -q tee "$calls/sudo" 2>/dev/null; then
    zone_case Atlantic/St_Helena Atlantic St_Helena
    ! grep -q tee "$calls/sudo" 2>/dev/null || fail 'wrote a locale.conf that was already right'
fi
# Not a zone Calamares knows: it stays where it was.
for zone in Etc/UTC UTC Europe Europe/Atlantis timezones 'Europe/Berlin"' '' '$(touch hacked)/x'; do
    zone_case "$zone" Atlantic St_Helena
done
[ ! -e hacked ] || fail 'ran the zone as a command'
tee_status=1
zone_case Europe/Berlin Atlantic St_Helena
tee_status=0
mv "$VESPER_ZONE_TAB" "$VESPER_ZONE_TAB.away"
zone_case Europe/Berlin Atlantic St_Helena
mv "$VESPER_ZONE_TAB.away" "$VESPER_ZONE_TAB"
live_zone=Etc/UTC
echo "PASS: the live session's time zone is where the installer starts, if Calamares knows it"

runtime_dir="$work/runtime dir"
mkdir "$runtime_dir"
ln -s stub bin/flock

check_flock() {
    printf '<%s>\n' -n -E 0 "$runtime_dir/vesper-install.lock" "$launcher" \
        '--debug' 'argument with spaces' '' >expected
    diff -u expected "$calls/flock" || fail 'wrong flock arguments'
    [ "$(cat "$calls/flock.env")" = 1 ] || fail 'flock did not inherit VESPER_INSTALL_LOCKED=1'
    [ "$(head -n 1 "$calls/tools")" = flock ] || fail 'launcher ran a tool before flock'
    [ "$(grep -cx flock "$calls/tools")" = 1 ] || fail 'expected one flock call'
}

for guard in unset empty; do
    (
        new_launcher_case "take lock with $guard guard"
        export XDG_RUNTIME_DIR="$runtime_dir"
        if [ "$guard" = empty ]; then export VESPER_INSTALL_LOCKED=; fi
        partition /dev/sda1 "$gpt" debian
        launch continue /dev/sda1
        check_flock
        [ "$(cat "$calls/calamares.env")" = 1 ] || fail 're-run did not inherit VESPER_INSTALL_LOCKED=1'
    )
done

for bypass in 'unset runtime directory' 'empty runtime directory' 'guard already set'; do
    (
        new_launcher_case "skip lock with $bypass"
        case $bypass in
            'empty runtime directory') export XDG_RUNTIME_DIR= ;;
            'guard already set') export XDG_RUNTIME_DIR="$runtime_dir" VESPER_INSTALL_LOCKED=already-set ;;
        esac
        partition /dev/sda1 "$gpt" debian
        launch continue /dev/sda1
        [ ! -e "$calls/flock" ] || fail 'unexpected flock call'
    )
done

(
    new_launcher_case 'held lock'
    export XDG_RUNTIME_DIR="$runtime_dir" flock_held=1
    partition /dev/sda1 "$gpt" debian
    run_launcher || fail 'launcher returned non-zero for a held lock'
    check_flock
    [ "$(cat "$calls/tools")" = flock ] || fail 'held lock ran another tool'
)
rm bin/flock

(
    new_launcher_case 'skip lock when flock is absent'
    partition /dev/sda1 "$gpt" debian
    # Allow the fixture and launcher commands without borrowing the host PATH.
    mkdir no-flock
    for tool in awk cat diff find grep head ln mkdir mktemp rm rmdir sed sort tr wc; do
        ln -s "$(command -v "$tool")" "no-flock/$tool"
    done
    export XDG_RUNTIME_DIR="$runtime_dir" PATH="$work/bin:$work/no-flock"
    if command -v flock >/dev/null 2>&1; then fail 'flock is still on PATH'; fi
    launch continue /dev/sda1
    [ ! -e "$runtime_dir/vesper-install.lock" ] || fail 'unexpected lock file'
)
echo 'PASS: launcher lock order, arguments, environment, bypasses and contention'

case $(flock --version 2>/dev/null || :) in
    *util-linux*)
        (
            new_launcher_case 'real flock while Calamares runs'
            export XDG_RUNTIME_DIR="$runtime_dir" contending_launcher="$launcher"
            partition /dev/sda1 "$gpt" debian
            launch continue /dev/sda1
            [ -f "$calls/contender/tools" ] && [ ! -s "$calls/contender/tools" ] ||
                fail 'competing launcher ran a tool while Calamares held the lock'

            unset contending_launcher
            new_launcher_case 'real flock after Calamares exits'
            partition /dev/sda1 "$gpt" debian
            launch continue /dev/sda1
        )
        echo 'PASS: util-linux flock excludes a second launcher until Calamares exits' ;;
    *) echo 'SKIP: real launcher lock test requires util-linux flock' ;;
esac

new_case 'Calamares ESP check'
mkdir python
cat >python/libcalamares.py <<'PY'
from types import SimpleNamespace

values = {}
debug = []
warnings = []
globalstorage = SimpleNamespace(value=values.get)
job = SimpleNamespace(configuration={})
utils = SimpleNamespace(debug=debug.append, warning=warnings.append)
PY

# Isolate the job from system Python packages and suppress bytecode beside main.py.
python3 -IB - "$job" "$work" <<'PY'
import errno
import importlib.util
import os
import shutil
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

job, work = map(Path, sys.argv[1:])
sys.path.insert(0, str(work / "python"))
import libcalamares as cal

spec = importlib.util.spec_from_file_location("espcheck", job)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
calls = work / "calls"
root = work / "job target"
device = "/dev/sda1"
esp = "/boot/efi"
target = root / esp.lstrip("/")
target.mkdir(parents=True)
row = {"mountPoint": esp, "device": device}
settings = dict(firmwareType="efi", efiSystemPartition=esp, rootMountPoint=str(root), partitions=[row])
findmnt_args = ["-rno", "SOURCE", "--mountpoint", str(target)]


real_check_mounts = module.check_mounts
module.check_mounts = lambda partitions, root: None  # / and /boot have their own cases below


def check(label, values, *, success=False, findmnt=False, sources=(device,), status=0):
    cal.values.clear()
    cal.values.update(values)
    cal.debug.clear()
    cal.warnings.clear()
    (calls / "tools").write_text("")
    (calls / "findmnt").write_text("")
    (calls / "sources").write_text("".join(source + "\n" for source in sources))
    os.environ["findmnt_status"] = str(status)
    result = module.run()
    tools = (calls / "tools").read_text().splitlines()
    assert tools == (["findmnt"] if findmnt else []), (label, tools)
    if findmnt:
        args = (calls / "findmnt").read_text().splitlines()
        assert args == ["<" + arg + ">" for arg in findmnt_args], (label, args)
    if success:
        assert result is None, (label, result)
    else:
        assert isinstance(result, tuple) and len(result) == 2, (label, result)
        assert all(isinstance(t, str) and t.strip() for t in result), (label, result)
        return result[1]


check("BIOS", {"firmwareType": "bios", "rootMountPoint": str(root)}, success=True)
check("BIOS, not mounted", {"firmwareType": "bios"})
check("unknown firmware", dict(settings, firmwareType="other"))
for key in ("firmwareType", "rootMountPoint", "efiSystemPartition"):
    check("missing " + key, {k: v for k, v in settings.items() if k != key})
other = dict(row, mountPoint="/boot")
slash = dict(row, mountPoint="/boot/efi/")
check("no matching row", dict(settings, partitions=[other]))
check("two matching rows", dict(settings, partitions=[row, dict(slash, device="/dev/sdb1")]))
check("no output", settings, findmnt=True, sources=())
check("findmnt failed", settings, findmnt=True, sources=(), status=1)
check("findmnt failed with selected device on stdout", settings, findmnt=True, sources=(device,), status=1)
check("ambiguous source", settings, findmnt=True, sources=(device, "/dev/sdb1"))
check("wrong device", settings, findmnt=True, sources=("/dev/sdb1",))
check("same device, empty ESP", settings, findmnt=True, success=True)
check("normalised mount point", dict(settings, partitions=[other, slash]), findmnt=True, success=True)

for layout in ("EFI/debian", "EFI/ubuntu", "EFI/Microsoft"):
    directory = target / layout
    directory.mkdir(parents=True)
    if layout != "EFI/debian":
        (directory / "grub.cfg").touch()
    check(layout, settings, findmnt=True, success=True)

# Use a fresh EFI tree so the second spelling really exists on case-insensitive hosts.
for layout in ("EFI/debian/grub.cfg", "efi/Debian/GRUB.CFG"):
    shutil.rmtree(target)
    config = target / layout
    config.parent.mkdir(parents=True)
    config.touch()
    message = check(layout, settings, findmnt=True)
    for fragment in (device, "restart", "live system", "manual partitioning"):
        assert fragment in message.lower(), (layout, message)

# Simulate errors walking an ESP that would otherwise fail the Debian check.
listdir = module.os.listdir
for directory in (target, config.parent.parent):
    for error in (PermissionError, FileNotFoundError):
        label = f"{error.__name__} reading {directory}"

        def listdir_with_error(path):
            if Path(path) == directory:
                raise error(label)
            return listdir(path)

        with patch.object(module.os, "listdir", side_effect=listdir_with_error):
            message = check(label, settings, findmnt=True, success=error is FileNotFoundError)
        if error is PermissionError:
            assert "Couldn't read" in message and device in message, (label, message)

# Break stat after the case-insensitive lookup finds the mixed-case config.
real_stat = module.os.stat
for error in (FileNotFoundError(errno.ENOENT, "file disappeared"), OSError(errno.EIO, "I/O error")):
    label = f"{type(error).__name__} stating {config}"

    def stat_with_error(path, *args, **kwargs):
        if os.fspath(path) == str(config):
            raise error
        return real_stat(path, *args, **kwargs)

    missing = isinstance(error, FileNotFoundError)
    with patch.object(module.os, "stat", side_effect=stat_with_error) as mocked_stat:
        message = check(label, settings, findmnt=True, success=missing)
    mocked_stat.assert_any_call(str(config))
    if not missing:
        assert message.startswith(f"Couldn't read the EFI partition {device} at {target}:"), (label, message)

config.unlink()
config.mkdir()
check("directory named grub.cfg", settings, findmnt=True, success=True)

# / and /boot: what findmnt says is mounted where, on UEFI and BIOS alike.
module.check_mounts = real_check_mounts
plain = [{"mountPoint": "/", "device": "/dev/sda3"}, {"mountPoint": "/boot", "device": "/dev/sda2"}]
secret = [{"mountPoint": "/", "device": "/dev/sda3", "luksMapperName": "luks-1", "luksPassphrase": "s3cret"}, plain[1]]
unused = {"mountPoint": "", "device": "/dev/sdb1"}
opened = {"": "/dev/mapper/luks-1", "/boot": "/dev/sda2"}


def mounts(label, partitions, mounted, wrong=None):
    """mounted: {place below the target: what findmnt prints for it}; wrong: part of the reason."""
    def findmnt(args, **kwargs):
        assert args[:4] == ["findmnt", *findmnt_args[:3]] and args[4].startswith(str(root)), (label, args)
        source = mounted.get(args[4][len(str(root)):], "")
        return SimpleNamespace(returncode=0 if source else 1, stdout=source + "\n")

    cal.values.clear()
    cal.values.update(firmwareType="bios", rootMountPoint=str(root), partitions=partitions)
    cal.warnings.clear()
    with patch.object(module.subprocess, "run", side_effect=findmnt):
        result = module.run()
        cal.values.update(firmwareType="efi", efiSystemPartition=esp, partitions=[*partitions, row])
        mounted[esp] = device
        same = module.run()
    if wrong is None:
        assert result is None and same is None, (label, result, same)
        return
    assert result == same and wrong in result[1], (label, result, same)
    assert result[0] == module.MOUNT_TITLE and "Restart the computer" in result[1], (label, result)
    assert "s3cret" not in "".join(result) + "".join(cal.warnings), label


mounts("plain", [unused, *plain], {"": "/dev/sda3", "/boot": "/dev/sda2"})
mounts("no /boot of its own", [plain[0]], {"": "/dev/sda3"})
mounts("Btrfs", plain, {"": "/dev/sda3[/@]", "/boot": "/dev/sda2"})
mounts("encrypted", secret, dict(opened))
mounts("/boot was not mounted", secret, {"": "/dev/mapper/luks-1"}, "/dev/sda2 isn't mounted at")
mounts("/ was not mounted", secret, {"/boot": "/dev/sda2"}, "/dev/mapper/luks-1 isn't mounted at")
mounts("another /boot", secret, dict(opened, **{"/boot": "/dev/sdb2"}), "/dev/sdb2 is mounted at")
mounts("the encrypted partition itself", secret, dict(opened, **{"": "/dev/sda3"}), "/dev/sda3 is mounted at")
mounts("two on /boot", secret, dict(opened, **{"/boot": "/dev/sda2\n/dev/sdb2"}), "More than one file system")
mounts("two for /boot", [*secret, plain[1]], dict(opened), "mount point /boot, not 2")
mounts("nothing for /", [plain[1]], dict(opened), "mount point /, not 0")
PY
echo 'PASS: Calamares validates firmware, selected device, mount and Debian GRUB paths'

# The same job before the partition step, on the installer's plan. The log is Calamares
# 3.3.14's own (a real run on trixie, manual partitioning with an existing ESP), so a parser
# that only understands made-up lines fails.
new_case 'Calamares ESP check on the plan'
new_launcher_case 'Calamares ESP check on the plan'
cat >"$work/real.log" <<'LOG'
=== START CALAMARES 3.3.14
2026-12-24 - 00:29:50 [6]: QVariantList FillGlobalStorageJob::createPartitionList() const
2026-12-24 - 00:29:50 [6]:     Building partition information map 
2026-12-24 - 00:29:50 [6]:     .. partitions on "/dev/nbd0" 
2026-12-24 - 00:29:50 [6]:     ..  mapping for "/dev/nbd0p1" "/dev/nbd0p1" 
     partlabel :   "" 
     partition-uuid (partuuid) :   "PartUUID$a9c76673" 
     parttype :   "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" 
     partattrs :   "0" 
     mountPoint: :   "/boot/efi" 
     fs: :   "fat32" 
     fsName :   "fat32" 
     filesystem-uuid (uuid) :   "FSUUID$a36efaa4" 
     claimed :   "false" 
2026-12-24 - 00:29:50 [6]:     ..  mapping for "/dev/nbd0p2" "/dev/nbd0p2" 
     partlabel :   "" 
     partition-uuid (partuuid) :   "PartUUID$cf95e1a8" 
     parttype :   "0FC63DAF-8483-4772-8E79-3D69D8477DE4" 
     partattrs :   "0" 
     mountPoint: :   "" 
     fs: :   "ext4" 
     fsName :   "ext4" 
     filesystem-uuid (uuid) :   "FSUUID$8983d4b5" 
     claimed :   "false" 
2026-12-24 - 00:29:50 [6]:     ..  mapping for "" "New Partition" 
     partlabel :   "" 
     partition-uuid (partuuid) :   "PartUUID$5e412875" 
     parttype :   "" 
     partattrs :   "0" 
     mountPoint: :   "/" 
     fs: :   "ext4" 
     fsName :   "ext4" 
     filesystem-uuid (uuid) :   "FSUUID$651dd2ea" 
     claimed :   "true" 
2026-12-24 - 00:29:50 [2]: WARNING (Qt): QLayout: Attempting to add QLayout "" to QWidget "", which already has a layout
2026-12-24 - 00:29:55 [6]:     .. Job 5 "Create new 55806MiB partition on /dev/nbd0 (nbd0)" +wt 0.166667 tot.wt 1.66667 
2026-12-24 - 00:29:55 [6]:     Starting job "vesper-espcheck" ( 1 / 8 ) 
LOG
# And one of Vesper's own package on a computer without UEFI: two disks, and by hand on the second
# one a partition for / and a new one with the bios-grub flag.
cat >"$work/bios.log" <<'LOG'
=== START CALAMARES 3.3.14
2026-12-28 - 23:05:15 [6]:     PCM::setBootLoaderInstallPath "/dev/nullb1" 
2026-12-28 - 23:05:42 [6]:     Building partition information map 
2026-12-28 - 23:05:42 [6]:     .. partitions on "/dev/nullb0" 
2026-12-28 - 23:05:42 [6]:     .. partition table type "gpt" on "/dev/nullb0" 
2026-12-28 - 23:05:42 [6]:     .. partitions on "/dev/nullb1" 
2026-12-28 - 23:05:42 [6]:     .. partition table type "gpt" on "/dev/nullb1" 
2026-12-28 - 23:05:42 [6]:     ..  mapping for "/dev/nullb1p4" "/dev/nullb1p4" 
     partlabel :   "" 
     partition-uuid (partuuid) :   "PartUUID$c911ba10" 
     parttype :   "0FC63DAF-8483-4772-8E79-3D69D8477DE4" 
     partattrs :   "0" 
     mountPoint: :   "/" 
     fs: :   "ext4" 
     fsName :   "ext4" 
     filesystem-uuid (uuid) :   "FSUUID$d2b2e70e" 
     claimed :   "true" 
     biosGrub: :   "false" 
2026-12-28 - 23:05:42 [6]:     ..  mapping for "" "New Partition" 
     partlabel :   "" 
     partition-uuid (partuuid) :   "PartUUID$fa980069" 
     parttype :   "" 
     partattrs :   "0" 
     mountPoint: :   "" 
     fs: :   "unformatted" 
     fsName :   "unformatted" 
     filesystem-uuid (uuid) :   "FSUUID$d2b2e70e" 
     claimed :   "true" 
     biosGrub: :   "true" 
LOG
python3 -IB - "$job" "$work" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path
from unittest.mock import patch

job, work = map(Path, sys.argv[1:])
sys.path.insert(0, str(work / "python"))
import libcalamares as cal

spec = importlib.util.spec_from_file_location("espcheck", job)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
calls, disks, tmp = work / "calls", work / "disks", work / "tmp"
real = (work / "real.log").read_text()
log = work / "session.log"
start = "=== START CALAMARES 3.3.14\n"
for name, config in (("sda1", "EFI/debian/grub.cfg"), ("sda3", "EFI/Microsoft/x"), ("nbd0p1", "efi/Debian/GRUB.CFG")):
    path = disks / name / config
    path.parent.mkdir(parents=True)
    path.touch()
# What ntfs-3g.probe says of Windows' partition, unless a case has something else in mind: fine.
(disks / "sda3.state").write_text("0")


def plan(*rows, loader="/dev/sda", gpt=()):
    """A partition list as Calamares logs it: (device, mount point, will be formatted), and
    "secret" for an encrypted one, "grub" for one with the bios-grub flag; "fs=..." and
    "type=..." set those. A text starts another disk. loader: where GRUB goes without UEFI; gpt: the disks with that kind of table."""
    text = "" if loader is None else '2026-12-24 - 00:29:49 [6]:     PCM::setBootLoaderInstallPath "%s" \n' % loader
    text += "2026-12-24 - 00:29:50 [6]:     Building partition information map \n"
    if not isinstance(rows[0], str):
        rows = ("/dev/sda", *rows)
    for row in rows:
        if isinstance(row, str):
            text += '2026-12-24 - 00:29:50 [6]:     .. partitions on "%s" \n' % row
            text += '2026-12-24 - 00:29:50 [6]:     .. partition table type "%s" on "%s" \n' % ("gpt" if row in gpt else "msdos", row)
            continue
        device, mount_point, claimed, *more = row
        given = dict(word.split("=") for word in more if "=" in word)
        fs = given.get("fs", "unformatted" if "grub" in more else "fat32")
        text += ('2026-12-24 - 00:29:50 [6]:     ..  mapping for "%s" "%s" \n     partlabel :   "" \n'
                 '     parttype :   "%s" \n     mountPoint: :   "%s" \n     fs: :   "%s" \n     claimed :   "%s" \n     biosGrub: :   "%s" \n'
                 % (device, device or "New Partition", given.get("type", ""), mount_point, fs, str(claimed).lower(), str("grub" in more).lower()))
        if "secret" in more:
            text += '     luksMapperName: :   "" \n'
    return text + "2026-12-24 - 00:29:50 [6]:     Something else \n"


def check(label, text, *, choice="manual", looked=(), targets="", busy=0, table="gpt", **values):
    """Run the job on this log. looked: the devices it may mount; busy: how many times
    unmounting fails."""
    os.environ["umount_busy"] = str(busy)
    (calls / "table").write_text(table)
    (calls / "umounts").write_text("")
    cal.job.configuration = {"when": "plan"}
    cal.values.clear()
    cal.values.update({"firmwareType": "efi", "efiSystemPartition": "/boot/efi",
                       "partitionChoices": {"install": choice, "swap": "none"}, **values})
    for name in ("devices", "mounted", "unmounted", "tools"):
        (calls / name).write_text("")
    (calls / "targets").write_text(targets)
    if text is None:
        log.unlink(missing_ok=True)
    else:
        log.write_text(text)
    with patch.object(module, "log_file", return_value=str(log)), patch.object(module.time, "sleep"):
        result = module.run()
    assert not (calls / "errors").exists(), (label, (calls / "errors").read_text())
    assert (calls / "devices").read_text().split() == list(looked), (label, (calls / "devices").read_text())
    if busy > 9:  # Left where it can be seen, and where vesper-install looks for it.
        mounted = Path((calls / "mounted").read_text().strip())
        assert mounted.is_symlink() and mounted.name.startswith("vesper-espcheck."), (label, mounted)
        mounted.unlink()
        return result
    assert (calls / "mounted").read_text() == (calls / "unmounted").read_text(), (label, "left a mount")
    assert not list(tmp.iterdir()), (label, "left a directory")
    return result


def passes(label, *args, **kwargs):
    result = check(label, *args, **kwargs)
    assert result is None, (label, result)


def refused(label, *args, restart=False, **kwargs):
    title, message = check(label, *args, **kwargs)
    assert "Nothing on your disks was changed" in title, (label, title)
    assert "Manual partitioning" in message and "Install Vesper" in message, (label, message)
    # The later check's words, true only once the disks may have changed.
    assert "may already have" not in message and ("estart" in message) == restart, (label, message)
    return message


debian, windows, root = ("/dev/sda1", "/boot/efi", False), ("/dev/sda3", "/boot/efi", False), ("", "/", True)
idle = ("/dev/sda1", "", False)

message = refused("a real log, reusing Debian's ESP", real, looked=["/dev/nbd0p1"])
assert "/dev/nbd0p1" in message and "Debian" in message, message
passes("a real log, that ESP formatted", real.replace('claimed :   "false"', 'claimed :   "true"', 1))
for choice in ("manual", "replace", "alongside"):
    refused(choice + ", Debian's ESP", start + plan(debian, root), choice=choice, looked=["/dev/sda1"])
    passes(choice + ", Windows' ESP", start + plan(idle, windows, root), choice=choice, looked=["/dev/sda3"])
passes("a new ESP beside Debian's", start + plan(idle, ("", "/boot/efi", True), root))
passes("Debian's ESP, to be formatted", start + plan(("/dev/sda1", "/boot/efi", True), root))
passes("erase", start + plan(("", "/boot/efi", True), root), choice="erase")
passes("erase, no list", start, choice="erase")
passes("erase, no log", None, choice="erase")
# Manual on one disk, then back and "Erase disk" on another: the first disk's mount point and
# changes are still in the plan (Calamares only reverts the disk that is erased).
both = start + plan(debian, ("", "/boot/efi", True), root)
message = refused("erase, with an ESP chosen on another disk before", both, choice="erase")
assert "another disk" in message and "/dev/sda1" in message, message
refused("erase, but the plan reuses Debian's ESP", start + plan(debian, root), choice="erase", looked=["/dev/sda1"])
refused("erase, but the plan has no ESP", start + plan(idle, root), choice="erase")
passes("BIOS, erase, no log", None, choice="erase", firmwareType="bios")
refused("BIOS, no log", None, firmwareType="bios")
passes("BIOS, no ESP", start + plan(root), firmwareType="bios", efiSystemPartition=None)

# Encryption, on UEFI and BIOS: GRUB must not have to open the disk.
efi, boot, closed = ("", "/boot/efi", True), ("", "/boot", True), ("", "/", True, "secret")
for firmware in ("efi", "bios"):
    for choice in ("erase", "manual", "replace", "alongside"):
        label = firmware + ", " + choice
        passes(label + ", encrypted", start + plan(efi, boot, closed), choice=choice, firmwareType=firmware)
        passes(label + ", not encrypted", start + plan(efi, boot, root), choice=choice, firmwareType=firmware)
        for rows in ((efi, closed), (efi, ("", "/boot", True, "secret"), closed), (efi, ("", "/boot", True, "secret"), root)):
            message = refused(label + ", encrypted without /boot", start + plan(*rows), choice=choice, firmwareType=firmware)
            assert "mount point /boot" in message and "not encrypted" in message, message
    passes("an encrypted /home as well", start + plan(efi, boot, closed, ("", "/home", True, "secret")), firmwareType=firmware)
    # What an earlier system left on / or /boot must go. Other partitions may keep theirs.
    for rows in ((("/dev/sda2", "/boot", False), closed), (("/dev/sda2", "/boot/", False), root),
                 (boot, ("/dev/sda3", "/", False, "secret")), (("/dev/sda3", "/", False),)):
        message = refused("keeps what is there", start + plan(efi, *rows), firmwareType=firmware)
        assert "would keep what is on it" in message and "/dev/sda" in message and "Format" in message, message
    passes("formats what is there", start + plan(efi, ("/dev/sda2", "/boot", True), ("/dev/sda3", "/", True, "secret")),
           firmwareType=firmware)
    passes("keeps /home", start + plan(efi, boot, closed, ("/dev/sda4", "/home", False)), firmwareType=firmware)
    message = refused("two /boot", start + plan("/dev/sda", efi, boot, closed, "/dev/sdb", ("/dev/sdb1", "/boot", True)),
                      choice="erase", firmwareType=firmware)
    assert "/dev/sdb1" in message and "another disk" in message, message
    refused("two /", start + plan(efi, boot, closed, root), firmwareType=firmware)
    refused("no /", start + plan(efi, boot), firmwareType=firmware)
    # An old partition table, or none that can be read, has no sure room for two more.
    for table in ("dos", ""):
        for choice in ("replace", "alongside"):
            message = refused("an old table", start + plan("/dev/sdb", idle, "/dev/sda", efi, boot, closed),
                              choice=choice, table=table, firmwareType=firmware)
            assert "/dev/sda" in message and "primary" in message, message
            assert (calls / "asked").read_text() == "/dev/sda", "asked about another disk"
        for choice in ("erase", "manual"):
            passes("an old table, " + choice, start + plan(efi, boot, closed), choice=choice, table=table, firmwareType=firmware)

# Without UEFI, GRUB on a GPT disk needs a partition with the bios-grub flag, on that disk.
bios = {"firmwareType": "bios", "efiSystemPartition": None}
grub, sda, sdb = ("", "", True, "grub"), "/dev/sda", "/dev/sdb"
real_bios = (work / "bios.log").read_text()
passes("a real log, with the flag", real_bios, **bios)
message = refused("a real log, without the flag", real_bios.replace('biosGrub: :   "true"', 'biosGrub: :   "false"'), **bios)
assert message.count("/dev/nullb1") == 2 and "bios-grub" in message and "8 MiB" in message, message
for choice in ("manual", "replace", "alongside", "erase"):
    refused(choice + ", GPT", start + plan(boot, closed, gpt=[sda]), choice=choice, **bios)
    passes(choice + ", GPT with the flag", start + plan(grub, boot, closed, gpt=[sda]), choice=choice, **bios)
    passes(choice + ", an old table", start + plan(boot, closed), choice=choice, **bios)
theirs = "type=21686148-6449-6E6F-744E-656564454649"
passes("a partition for GRUB from before", start + plan(("/dev/sda1", "", False, "grub", "fs=unknown", theirs), boot, root, gpt=[sda]), **bios)
# GRUB writes over the beginning of a partition with the flag, whatever is in it.
for label, wrong in {
    "/": ("", "/", True, "grub", "fs=ext4"), "/boot": ("/dev/sda2", "/boot", True, "grub", "fs=ext4"),
    "a place without a file system": ("", "/data", True, "grub"),
    "another system's disk": ("/dev/sda3", "", False, "grub", "fs=ntfs"),
    "something Calamares doesn't know": ("/dev/sda3", "", False, "grub", "fs=unknown", "type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B"),
}.items():
    others = [p for p in (boot, root) if p[1] != wrong[1]]
    for more in ([], [grub]):
        message = refused("the flag on " + label, start + plan(*more, wrong, *others, gpt=[sda]), **bios)
        assert "may hold something else" in message and (wrong[0] or wrong[1]) in message, message
    passes("the flag on %s, on another disk" % label, start + plan(sda, grub, sdb, wrong, *others, gpt=[sda, sdb]), **bios)
passes("GRUB on another disk, with an old table", start + plan(sda, idle, sdb, boot, root, gpt=[sdb]), **bios)
passes("GRUB on another disk, which has the flag", start + plan(sda, grub, sdb, boot, root, gpt=[sda, sdb]), **bios)
refused("the flag on the wrong disk", start + plan(sda, idle, sdb, grub, boot, root, gpt=[sda, sdb]), **bios)
refused("GRUB's disk is empty", start + plan(sda, sdb, boot, root, gpt=[sda]), **bios)
# Somebody may start it in another way.
passes("no boot loader", start + plan(boot, root, gpt=[sda], loader=""), **bios)
passes("in a partition", start + plan(boot, root, gpt=[sda], loader="/boot"), **bios)
refused("the installer doesn't say where", start + plan(boot, root, loader=None), **bios)
for kind in ("", "none"):
    message = refused("GRUB's disk has no table: '%s'" % kind, start + plan(boot, root, loader=sdb).replace("Something else",
        '.. partition table type "%s" on "/dev/sdb"' % kind), **bios)
    assert "/dev/sdb, which has no partition table" in message, message
refused("a disk that isn't in the list", start + plan(boot, root, loader="/dev/sdx"), **bios)
refused("only said in an earlier run", start + plan(boot, root) + start + plan(boot, root, loader=None), **bios)
passes("the last choice counts", start + plan(boot, root, gpt=[sda]) + plan(sda, idle, sdb, boot, root, loader=sdb, gpt=[sda]), **bios)
refused("the last table counts", start + plan(boot, root) + plan(boot, root, gpt=[sda]), **bios)
passes("with UEFI it doesn't matter", start + plan(efi, boot, root, gpt=[sda]))
refused("unknown firmware", start + plan(windows, root), firmwareType="other")

# Windows' partitions, and what ntfs-3g.probe says of them: 14, it is only asleep.
def todo(*jobs):
    """The installer's list of what it is about to do, as Calamares logs it (a real run)."""
    jobs = ("vesper-espcheck", "Managing auto-mount settings…", "Clearing all temporary mounts…", *jobs)
    return "2026-12-29 - 10:06:34 [6]: void Calamares::JobThread::finalize()\n" + "".join(
        ["2026-12-29 - 10:06:34 [6]:     There are %d jobs, total weight 2 \n" % len(jobs)] +
        ['2026-12-29 - 10:06:34 [6]:     .. Job %d "%s" +wt 0.125 tot.wt 1.5 \n' % (n, job) for n, job in enumerate(jobs, 1)] +
        ['2026-12-29 - 10:06:34 [6]:     Starting job "vesper-espcheck" ( 1 / %d ) \n' % len(jobs)])


def sleeping(label, *rows, states, jobs, wrong=None, **kwargs):
    """jobs: what the installer is about to do, or None if it doesn't say; wrong: part of the
    reason, or None if it goes on."""
    for name, state in states.items():
        (disks / (name + ".state")).write_text(str(state))
    text = start + todo("Clear /dev/sdb") + start + plan(*rows)  # Not the last run's.
    result = check(label, text + ("" if jobs is None else todo(*jobs)), looked=["/dev/sda3"] if wrong is None and "targets" not in kwargs else [], **kwargs)
    if wrong is None:
        assert result is None, (label, result)
        return
    assert "Nothing on your disks was changed" in result[0] and wrong in result[1], (label, result)
    assert ("Unmount" if "couldn't check" in wrong else "start Windows") in result[1], (label, result)


c, rest, free = ("/dev/sda5", "", False, "fs=ntfs"), ("/dev/sda6", "", False, "fs=ntfs"), ("", "", False)
beside = (windows, c, boot, closed, rest)
clear, shrink = "Clear mounts for partitioning operations on /dev/sda", "Resize partition /dev/sda5"
make = "Create new 2048MiB partition on /dev/sda (sda) with entries boot"
other = ("Clear mounts for partitioning operations on /dev/sdb", "Create new 2048MiB partition on /dev/sdb (sdb)")
sleep, message = "wasn't shut down completely (/dev/sda5)", "couldn't check"
for choice in ("manual", "replace", "alongside"):
    sleeping("awake, " + choice, *beside, states={"sda5": 0, "sda6": 0}, jobs=(clear, shrink, make), choice=choice)
    sleeping("asleep, " + choice, *beside, states={"sda5": 14, "sda6": 0}, jobs=(clear, make), wrong=sleep, choice=choice)
    sleeping("asleep, BIOS, " + choice, *beside, states={"sda5": 14, "sda6": 0}, jobs=(clear, make), wrong=sleep,
             choice=choice, firmwareType="bios")
    sleeping("the second one, " + choice, *beside, states={"sda5": 0, "sda6": 14}, jobs=(clear, make), wrong="/dev/sda6",
             choice=choice)
    sleeping("formatted, " + choice, windows, ("/dev/sda5", "", True, "fs=ntfs"), boot, closed, states={"sda5": 14},
             jobs=(clear, make), choice=choice)
# Windows on a disk where nothing changes, with free space there. Not even sdaa is sda.
away = ("/dev/sda", c, free, "/dev/sdb", windows, boot, closed)
for choice in ("erase", "manual", "replace", "alongside"):
    sleeping("on another disk, " + choice, *away, states={"sda5": 14}, jobs=other, choice=choice)
    sleeping("faults on another disk, " + choice, *away, states={"sda5": 13}, jobs=other, choice=choice)
sleeping("a disk with a longer name", *away, states={"sda5": 14}, jobs=(*other, clear + "a", shrink + "0"))
# Its disk changes too: only something deleted there, or only Windows made smaller.
sleeping("deleted beside it", *away, states={"sda5": 14}, jobs=(*other, clear, "Delete partition /dev/sda7"), wrong=sleep)
sleeping("made smaller", *away, states={"sda5": 14}, jobs=(*other, clear, shrink), wrong=sleep)
for name in ("„/dev/sda“ aushängen", "파티셔닝 작업을 위해 /dev/sda의 마운트를 모두 해제합니다"):
    sleeping("in another language", *beside, states={"sda5": 14, "sda6": 0}, jobs=(name,), wrong=sleep)
sleeping("no list of jobs", *away, states={"sda5": 14}, jobs=None, wrong=sleep)
assert module.planned_jobs(start + todo(clear)) == ["vesper-espcheck", "Managing auto-mount settings…",
                                                    "Clearing all temporary mounts…", clear]
for text in ("", start, start + todo(clear).replace("+wt", "weight"), start + todo(clear).split("Job 1")[0]):
    assert not module.planned_jobs(text) and module.planned_jobs(text) != [], text
# Only what changes itself must be without faults.
for state, wrong in ((13, "faults"), (15, "faults"), (12, message), (16, message), (19, message)):
    sleeping("state %d, beside it" % state, *beside, states={"sda5": state, "sda6": 0}, jobs=(clear, make))
    for choice in ("alongside", "manual"):
        sleeping("state %d, %s" % (state, choice), *beside, states={"sda5": state, "sda6": 0}, jobs=(clear, shrink, make),
                 wrong=wrong, choice=choice)
        # Open for writing, a fine one looks faulty.
        sleeping("state %d, mounted" % state, *beside, states={"sda5": state, "sda6": 0}, jobs=(clear, make), wrong=message,
                 choice=choice, targets="/media/user/Windows\n")
sleeping("asleep, mounted", *beside, states={"sda5": 14, "sda6": 0}, jobs=(clear, make), wrong=sleep,
         targets="/media/user/Windows\n")
sleeping("fine, mounted", *beside, states={"sda5": 0, "sda6": 0}, jobs=(clear, shrink), targets=str(disks / "sda3") + "\n")
with patch.dict(os.environ, PATH=str(work / "nothing here")):
    assert module.ntfs_state("/dev/sda5") is None

# Going back to choose again leaves the earlier lists in the log.
refused("chose Debian's last", start + plan(windows, root) + plan(debian, root), looked=["/dev/sda1"])
passes("chose Debian's first", start + plan(debian, root) + plan(windows, root), looked=["/dev/sda3"])
# Nor does a list from an earlier run of the installer count.
refused("only an earlier run's list", start + plan(windows, root) + start)

refused("no list", start)
refused("no log", None)
refused("a list cut short", start + plan(windows, root).split("     claimed")[0])
refused("no choice recorded", start, partitionChoices=None)
refused("an unknown mount point for the ESP", start + plan(windows, root), efiSystemPartition=None)
refused("no ESP", start + plan(idle, root))
refused("two ESPs", start + plan(debian, windows, root))
refused("an ESP that can't be read", start + plan(("/dev/sdb9", "/boot/efi", False), root), looked=["/dev/sdb9"])

# The check itself must let go of the partition before the disk changes.
passes("busy for a moment", start + plan(windows, root), looked=["/dev/sda3"], busy=3)
for rows in (windows, debian):
    message = refused("busy for good", start + plan(rows, root), looked=[rows[0]], busy=99, restart=True)
    assert "let go" in message and "Restart the computer" in message, message

# A partition that is already mounted is read where it is.
mounted = work / "already mounted"
mounted.symlink_to(disks / "sda1")
target = str(mounted).replace(" ", "\\x20") + "\n"
refused("Debian's ESP, already mounted", start + plan(debian, root), targets=target)
passes("Windows' ESP, already mounted", start + plan(windows, root), targets=str(disks / "sda3") + "\n")

# Without its config the job is the later check, which wants a mounted target.
cal.job.configuration = {}
assert module.run()[0] == module.MOUNT_TITLE

if os.path.isdir("/proc/self/fd"):
    with open(log, "w"):
        assert module.log_file() == str(log)
PY
echo 'PASS: Calamares refuses a planned ESP with a Debian boot loader before a disk changes'
echo 'PASS: Calamares refuses to change the disk of a Windows that is only asleep'

# The real tools: a partition with the file that a hibernated Windows leaves.
if (PATH=${PATH#"$work/bin:"}:/usr/sbin:/sbin; command -v mkntfs && command -v ntfscp && command -v ntfs-3g.probe) >/dev/null; then
    label='a real NTFS partition'
    (
        PATH=${PATH#"$work/bin:"}:/usr/sbin:/sbin
        truncate -s 20M "$work/awake.img"
        mkntfs -q -Q -F "$work/awake.img" >/dev/null 2>&1 || fail mkntfs
        cp "$work/awake.img" "$work/asleep.img"
        { printf hibr; head -c 100000 /dev/zero; } >"$work/hiberfil.sys"
        ntfscp -q "$work/asleep.img" "$work/hiberfil.sys" /hiberfil.sys || fail ntfscp
        PYTHONPATH="$work/python" python3 -B - "$job" "$work" <<'PY'
import importlib.util
import sys
spec = importlib.util.spec_from_file_location("espcheck", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
states = [module.ntfs_state(f"{sys.argv[2]}/{name}.img") for name in ("awake", "asleep")]
assert states == [module.NTFS_FINE, module.NTFS_ASLEEP], states
PY
    ) || exit 1
    echo 'PASS: the real ntfs-3g.probe tells a hibernated partition from another'
else
    echo 'SKIP: a real NTFS partition (ntfs-3g is not installed)'
fi

esp=$VESPER_ROOT/boot/efi
packages=$VESPER_ROOT/usr/lib
record=$esp/EFI/vesper/fallback.sha256
run_fallback() { # With the stubs in $work/cut, if there are any, first on the PATH.
    status=0
    PATH="$work/cut:$PATH" "$fallback" "$@" </dev/null >"$work/fallback.log" 2>&1 || status=$?
}
expect_status() {
    [ "$status" = "$1" ] || fail "expected status $1, got $status: $(cat "$work/fallback.log")"
}
no_calls() { [ ! -s "$calls/tools" ] || fail "unexpected calls: $(cat "$calls/tools")"; }

new_case 'fallback arguments'
for arguments in '' install 'install efi' 'install efi /boot/efi extra' 'efi /boot/efi' 'refresh /boot/efi extra'; do
    # shellcheck disable=SC2086  # one word per argument
    run_fallback $arguments
    expect_status 2
done
no_calls
new_case 'BIOS fallback'
run_fallback install bios /boot/efi
expect_status 0
no_calls

# The signed files the GRUB and shim packages bring; grub-install copies them to EFI/vesper.
new_loaders() {
    mkdir -p "$packages/shim" "$packages/grub/x86_64-efi-signed"
    printf 'shim\000%s' "$1" >"$packages/shim/shimx64.efi.signed"
    printf 'grub\000%s' "$1" >"$packages/grub/x86_64-efi-signed/grubx64.efi.signed"
    printf 'mok\000%s' "$1" >"$packages/shim/mmx64.efi.signed"
    printf 'fallback\000%s' "$1" >"$packages/shim/fbx64.efi.signed"
}
own_entry() { # In the folder that is there, as on FAT: this disk may tell efi from EFI.
    own=$esp/EFI/vesper
    [ ! -d "$esp/efi" ] || own=$esp/efi/vesper
    mkdir -p "$own"
    cp "$packages/shim/shimx64.efi.signed" "$own/shimx64.efi"
    cp "$packages/grub/x86_64-efi-signed/grubx64.efi.signed" "$own/grubx64.efi"
    entry_list debian >"$own/BOOTX64.CSV"
}
# What shim's fallback program reads to make a lost entry again, as in Debian's shim-unsigned.
entry_list() {
    python3 -c 'import sys; sys.stdout.buffer.write(f"shimx64.efi,{sys.argv[1]},,This is the boot entry for {sys.argv[1]}\n".encode("utf-16-le"))' "$1"
}
installed_with_debians_name() {
    expect_status 0
    grep -q 'name of a restored boot entry could not be written' "$work/fallback.log" || fail "the install's log doesn't say so"
    entry_list debian | cmp - "$own/BOOTX64.CSV" || fail 'the install spoiled the list'
    [ "$(boot_set)" = "$before" ] && [ -f "$record" ] || fail 'the install left something out, or behind'
}
named_vesper() {
    entry_list vesper | cmp - "$own/BOOTX64.CSV" || fail 'a restored entry would not be called vesper'
    [ "$(find "$own" -iname '*.csv' | wc -l | tr -d ' ')" = 1 ] || fail 'more than one list of entries'
}
update() { new_loaders "$1"; own_entry; } # New packages, and their grub-install.
new_esp() {
    [ ! -e "$esp" ] || rm -r "$esp"
    mkdir -p "$esp"
}
# Every file under EFI/BOOT, by name in capitals, with its contents.
boot_set() { (cd "$esp" && find . -ipath './efi/boot/*' -type f -exec cksum {} + | LC_ALL=C sort); }
is_vespers() { # The whole set, and nothing else.
    [ "$(ls "$esp/EFI/BOOT" | wc -l | tr -d ' ')" = 4 ] || fail "not four files in EFI/BOOT: $(ls "$esp/EFI/BOOT")"
    cmp "$packages/shim/shimx64.efi.signed" "$esp/EFI/BOOT/BOOTX64.EFI" &&
        cmp "$packages/grub/x86_64-efi-signed/grubx64.efi.signed" "$esp/EFI/BOOT/grubx64.efi" &&
        cmp "$packages/shim/mmx64.efi.signed" "$esp/EFI/BOOT/mmx64.efi" &&
        cmp "$packages/shim/fbx64.efi.signed" "$esp/EFI/BOOT/fbx64.efi" || fail 'EFI/BOOT is not up to date'
    [ -f "$record" ] || fail 'no record of what Vesper wrote'
    named_vesper
    [ -z "$(find "$esp" -name 'vesper-new*')" ] || fail 'left temporary files on the EFI partition'
}
installed() { # The install step worked and kept GRUB's packages away from EFI/BOOT.
    expect_status 0
    echo debconf-set-selections >expected
    diff -u expected "$calls/tools" || fail 'wrong fallback calls'
    echo 'grub-efi-amd64 grub2/force_efi_extra_removable boolean false' >expected
    cmp expected "$calls/debconf-set-selections.stdin" || fail 'GRUB updates may write EFI/BOOT unasked'
}

new_case 'missing signed shim'
mkdir -p "$esp"
run_fallback install efi /boot/efi
expect_status 1
no_calls
new_loaders 1
new_case 'missing ESP directory'
rmdir "$esp"
run_fallback install efi /boot/efi
expect_status 1
no_calls
new_case "nothing of Vesper's own to start from"
new_esp
run_fallback install efi /boot/efi
expect_status 1
no_calls
[ ! -e "$esp/EFI" ] || fail 'wrote to an ESP without a Vesper entry'

for file in shimx64.efi grubx64.efi; do
    new_case "an older $file in the entry of Vesper"
    own_entry
    echo old >"$own/$file"
    run_fallback install efi /boot/efi
    expect_status 1
    [ ! -e "$esp/EFI/BOOT" ] || fail 'set up a fallback for an entry that is not this Vesper'
done

for state in absent empty; do
    new_case "fallback is $state"
    new_esp
    own_entry
    [ "$state" = absent ] || mkdir "$esp/EFI/BOOT"
    run_fallback install efi /boot/efi
    installed
    is_vespers
done

new_case 'nothing new to refresh'
before=$(boot_set; cat "$record")
touch -t 202001010000 "$own/BOOTX64.CSV"
touch -t 202001020000 later
run_fallback refresh
expect_status 0
no_calls
[ ! "$own/BOOTX64.CSV" -nt later ] || fail "wrote the entry's name again without need"
[ ! -s "$work/fallback.log" ] || fail 'not quiet when there is nothing to do'
[ "$(boot_set; cat "$record")" = "$before" ] || fail 'changed files without need'

new_case "a restored entry's name: the list is missing, in small letters, or cannot be written"
rm "$own/BOOTX64.CSV"
run_fallback refresh
expect_status 0
is_vespers
rm "$own/BOOTX64.CSV"
entry_list debian >"$own/bootx64.csv"
run_fallback refresh
[ ! -s "$work/fallback.log" ] || fail "not quiet: $(cat "$work/fallback.log")"
[ "$(find "$own" -iname '*.csv' | wc -l | tr -d ' ')" = 1 ] || fail 'a second list of entries'
entry_list vesper | cmp - "$own/"[Bb][Oo][Oo][Tt][Xx]64.[Cc][Ss][Vv] || fail 'a list in small letters is not changed'
rm "$own/"[Bb][Oo][Oo][Tt][Xx]64.[Cc][Ss][Vv]
mkdir -p cut
printf '%s\n' '#!/bin/sh' 'exit 1' >cut/iconv
chmod +x cut/iconv
entry_list debian >"$own/BOOTX64.CSV"
before=$(boot_set)
run_fallback refresh
expect_status 0
grep -q 'name of a restored boot entry could not be written' "$work/fallback.log" || fail "the log doesn't say so"
entry_list debian | cmp - "$own/BOOTX64.CSV" || fail 'spoiled the list'
[ "$(boot_set)" = "$before" ] && [ -z "$(find "$esp" -name 'vesper-new*')" ] || fail 'left something behind'
run_fallback install efi /boot/efi
installed_with_debians_name
rm cut/iconv
: >"$calls/tools"

new_case "refresh Vesper's own set after a GRUB and shim update"
update 2
run_fallback refresh
expect_status 0
no_calls
is_vespers

# unchanged: the refresh leaves everything on the ESP as it is, without a word.
unchanged() {
    before=$(cd "$esp" && find . -type f -exec cksum {} + | sort)
    run_fallback refresh
    expect_status 0
    [ ! -s "$work/fallback.log" ] || fail "not quiet: $(cat "$work/fallback.log")"
    [ "$(cd "$esp" && find . -type f -exec cksum {} + | sort)" = "$before" ] || fail 'the refresh changed something'
}
# Two Vespers on one ESP share EFI/vesper and the record. The other one updated last.
for file in shimx64.efi grubx64.efi; do
    new_case "the $file in EFI/vesper is another Vesper's"
    update 1
    cp "$own/$file" other-loader
    update 2
    cp other-loader "$own/$file"
    unchanged
done
new_case 'an older Vesper on the ESP of a newer one'
update 3
run_fallback refresh
is_vespers
new_loaders 2
unchanged
new_loaders 3
is_vespers

for file in grub/x86_64-efi-signed/grubx64.efi.signed shim/shimx64.efi.signed; do
    new_case "refresh without ${file##*/}"
    update 2
    mv "$packages/$file" "$work/away"
    unchanged
    mv "$work/away" "$packages/$file"
done

new_case 'Vesper reinstalled over Vesper'
new_loaders 3
own_entry
run_fallback install efi /boot/efi
installed
is_vespers

new_case 'a file of the set was lost'
rm "$esp/EFI/BOOT/BOOTX64.EFI"
run_fallback install efi /boot/efi
installed
is_vespers

new_case 'power cut between two files of a refresh'
cp "$esp/EFI/BOOT/BOOTX64.EFI" old-shim
cp "$esp/EFI/BOOT/grubx64.efi" old-grub
update 4
mkdir -p cut
cat >cut/mv <<'SH'
#!/bin/sh
# The name, the record and two files move, and then the script dies.
echo x >>"$calls/moves"
[ "$(wc -l <"$calls/moves" | tr -d ' ')" -lt 5 ] || { kill -9 "$PPID"; exit 1; }
exec /bin/mv "$@"
SH
chmod +x cut/mv
run_fallback refresh 2>/dev/null  # The shell's own word on the kill.
rm cut/mv
[ "$status" != 0 ] || fail 'the power cut did not happen'
if cmp -s old-grub "$esp/EFI/BOOT/grubx64.efi"; then fail 'the cut came before the first file'; fi
cmp -s old-shim "$esp/EFI/BOOT/BOOTX64.EFI" || fail 'the file the firmware starts must be the last one'
run_fallback refresh
expect_status 0
is_vespers

new_case 'an EFI partition without room'
update 5
before=$(boot_set)
cat >cut/cp <<'SH'
#!/bin/sh
for to do :; done
case $to in *GRUBX64*) echo partial >"$to"; echo 'cp: No space left on device' >&2; exit 1 ;; esac
exec /bin/cp "$@"
SH
chmod +x cut/cp
run_fallback refresh
rm cut/cp
[ "$status" != 0 ] || fail 'a full EFI partition passes for success'
[ "$(boot_set)" = "$before" ] || fail 'half a set was written'
[ -z "$(find "$esp" -name 'vesper-new*')" ] || fail 'left temporary files on a full EFI partition'
run_fallback refresh
expect_status 0
is_vespers

# At the end of an install the fallback is left out; Vesper's entry is in place.
for state in none ours; do
    new_case "no room at install, fallback: $state"
    update 5
    if [ "$state" = none ]; then new_esp; own_entry; else run_fallback install efi /boot/efi; update 6; fi
    before=$(boot_set)
    new_case "no room at install, fallback: $state"
    printf '%s\n' '#!/bin/sh' 'for to do :; done' 'echo partial >"$to"' 'exit 1' >cut/cp
    chmod +x cut/cp
    run_fallback install efi /boot/efi
    rm cut/cp
    installed
    grep -q 'left out' "$work/fallback.log" || fail "the log doesn't say so"
    [ "$(boot_set)" = "$before" ] || fail 'half a set was written'
    [ -z "$(find "$esp" -name 'vesper-new*')" ] || fail 'left temporary files on the EFI partition'
    if [ "$state" = none ]; then
        [ ! -e "$esp/EFI/BOOT" ] && [ ! -e "$record" ] || fail 'left an empty fallback behind'
    else
        run_fallback refresh
        is_vespers
    fi
done

# left_alone: installing and later GRUB updates change nothing in this EFI/BOOT, and Vesper
# keeps its own entry.
left_alone() {
    own_entry
    before=$(boot_set)
    run_fallback install efi /boot/efi
    installed
    grep -q 'left as it is' "$work/fallback.log" || fail "the log doesn't say so"
    [ "$(boot_set)" = "$before" ] || fail 'the install changed EFI/BOOT'
    named_vesper
    update 6
    run_fallback refresh
    expect_status 0
    [ "$(boot_set)" = "$before" ] || fail 'a GRUB update changed EFI/BOOT'
    named_vesper
    [ ! -e "$own/${record##*/}" ] || fail "a record claims another system's files"
    [ -s "$own/shimx64.efi" ] || fail "Vesper's own boot loader is gone"
}
foreign() { mkdir -p "$esp/$(dirname "$1")"; printf 'foreign\000%s\377' "$1" >"$esp/$1"; }

for path in EFI/BOOT/BOOTX64.EFI efi/boot/bootx64.efi EFI/Boot/bootx64.efi; do
    new_case "preserve foreign loader at $path"
    new_loaders 5
    new_esp
    foreign "$path"
    left_alone
done

# Codex's case: the same signed shim, another system's GRUB beside it.
new_case 'the same shim with another GRUB'
new_loaders 5
new_esp
foreign EFI/BOOT/grubx64.efi
foreign EFI/BOOT/fbx64.efi
cp "$packages/shim/shimx64.efi.signed" "$esp/EFI/BOOT/BOOTX64.EFI"
left_alone

new_case 'the same shim, alone'
new_loaders 5
new_esp
mkdir -p "$esp/EFI/BOOT"
cp "$packages/shim/shimx64.efi.signed" "$esp/EFI/BOOT/BOOTX64.EFI"
left_alone

for path in EFI/BOOT/grubx64.efi EFI/BOOT/BOOTIA32.EFI EFI/BOOT/.hidden EFI/BOOT/sub/file; do
    new_case "no BOOTX64.EFI, but $path"
    new_loaders 5
    new_esp
    foreign "$path"
    left_alone
done

new_case 'a file beside our own set'
new_loaders 5
new_esp
own_entry
run_fallback install efi /boot/efi
is_vespers
new_case 'a file beside our own set'
foreign EFI/BOOT/other.efi
left_alone

# One of our own files, but where we didn't put it.
new_case 'our GRUB under another name'
new_loaders 5
new_esp
own_entry
run_fallback install efi /boot/efi
is_vespers
cp "$esp/EFI/BOOT/grubx64.efi" "$esp/EFI/BOOT/BOOTIA32.EFI"
new_case 'our GRUB under another name'
left_alone

new_case 'Windows installed later'
new_loaders 5
new_esp
own_entry
run_fallback install efi /boot/efi
is_vespers
foreign EFI/BOOT/BOOTX64.EFI
before=$(boot_set)
update 6
run_fallback refresh
expect_status 0
[ "$(boot_set)" = "$before" ] || fail "a GRUB update replaced Windows' fallback"
[ ! -e "$record" ] || fail 'the record outlived the set'
run_fallback refresh
[ ! -s "$work/fallback.log" ] || fail 'says it again after every apt run'

new_case 'refresh where there is nothing of ours'
new_esp
run_fallback refresh
expect_status 0
rm -r "$esp"
run_fallback refresh
expect_status 0
[ ! -s "$work/fallback.log" ] || fail 'not quiet without an EFI partition'
no_calls

# apt runs the refresh after every change, and never fails because of it.
new_case 'apt hook'
hook=$(sed -n 's/^DPkg::Post-Invoke { "\(.*\)"; };$/\1/p' "$startup/etc/apt/apt.conf.d/91vesper-efi-fallback")
printf '#!/bin/sh\necho "$*" >>"%s"\nexit 1\n' "$calls/hook" >bin/fallback-stub
chmod +x bin/fallback-stub
sh -c "$(printf '%s\n' "$hook" | sed "s,/usr/lib/vesper/efi-fallback,'$work/bin/fallback-stub',g")" ||
    fail 'the hook fails apt'
[ "$(cat "$calls/hook")" = refresh ] || fail 'apt does not run the refresh'
sh -c "$hook" || fail 'the hook fails apt where the script is missing'
echo 'PASS: EFI/BOOT is written only when all of it is Vesper'"'"'s, at install, on updates and after a power cut'
