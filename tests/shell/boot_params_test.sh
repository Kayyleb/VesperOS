#!/bin/sh
# boot_params_test.sh
#
# What is on the kernel's command line, live and installed, and the live user's name.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
repo=$PWD
includes=$repo/config/includes.chroot
work=$(mktemp -d)
case "$work" in
    /*) ;;
    *) work=$PWD/$work ;;
esac
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"
cd "$work"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Capture the arguments after the shell has parsed auto/config.
mkdir bin
cat >bin/lb <<'SH'
#!/bin/sh
printf '%s\n' "$@"
SH
chmod +x bin/lb
PATH="$work/bin" /bin/sh "$repo/auto/config" >lb.args
awk '
    $0 == "--bootappend-live" {
        options++
        if (getline > 0) {
            fields = split($0, args, " ")
            for (i = 1; i <= fields; i++) {
                counts[args[i]]++
                if (args[i] == "quiet") quiet_position = i
                if (args[i] ~ /^loglevel=/) {
                    loglevels++
                    loglevel = args[i]
                    loglevel_position = i
                }
            }
        }
    }
    END {
        if (options != 1) {
            printf "FAIL: expected one --bootappend-live option, found %d\n", options
            exit 1
        }
        required = split("boot=live components hostname=vesper quiet splash", params, " ")
        for (i = 1; i <= required; i++) {
            count = counts[params[i]]
            if (count != 1) {
                printf "FAIL: --bootappend-live must contain %s exactly once, found %d\n", params[i], count
                failed = 1
            }
        }
        if (loglevels != 1) {
            printf "FAIL: --bootappend-live must contain one loglevel= argument, found %d\n", loglevels
            failed = 1
        } else if (loglevel != "loglevel=3" || loglevel_position <= quiet_position) {
            printf "FAIL: --bootappend-live must contain loglevel=3 after quiet\n"
            failed = 1
        }
        exit failed
    }
' lb.args >&2
echo 'PASS: live boot arguments contain each required word once, with loglevel=3 after quiet'

check_grub() (
    GRUB_CMDLINE_LINUX_DEFAULT=$1
    # shellcheck source=src/vesper-branding/etc/default/grub.d/vesper.cfg
    . "$repo/src/vesper-branding/etc/default/grub.d/vesper.cfg"
    [ "$GRUB_CMDLINE_LINUX_DEFAULT" = "$2" ] ||
        fail "GRUB defaults from '$1' produced '$GRUB_CMDLINE_LINUX_DEFAULT', expected '$2'"
    once=$GRUB_CMDLINE_LINUX_DEFAULT
    # shellcheck source=src/vesper-branding/etc/default/grub.d/vesper.cfg
    . "$repo/src/vesper-branding/etc/default/grub.d/vesper.cfg"
    [ "$GRUB_CMDLINE_LINUX_DEFAULT" = "$once" ] ||
        fail "sourcing GRUB defaults twice from '$1' produced '$GRUB_CMDLINE_LINUX_DEFAULT', expected '$once'"
)

check_grub 'quiet splash' 'quiet splash loglevel=3'
check_grub '' 'loglevel=3'
check_grub 'quiet loglevel=3' 'quiet loglevel=3'
check_grub 'loglevel=7 quiet' 'loglevel=7 quiet'
check_grub 'quiet loglevel=7' 'quiet loglevel=7'
check_grub 'xloglevel=2' 'xloglevel=2 loglevel=3'
echo 'PASS: GRUB adds a missing loglevel, preserves existing loglevels and is idempotent'

(
    LIVE_USER_FULLNAME='Debian Live user'
    # shellcheck source=config/includes.chroot/etc/live/config.conf.d/vesper.conf
    . "$includes/etc/live/config.conf.d/vesper.conf"
    [ "$LIVE_USER_FULLNAME" = 'Vesper Live user' ] ||
        fail "live-config full name is '$LIVE_USER_FULLNAME', expected 'Vesper Live user'"
)
echo 'PASS: live-config overrides the Debian live user full name'
