#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
repo=$PWD
includes=$repo/config/includes.chroot
work=$(mktemp -d)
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
            for (i = 1; i <= fields; i++) counts[args[i]]++
        }
    }
    END {
        if (options != 1) {
            printf "FAIL: expected one --bootappend-live option, found %d\n", options
            exit 1
        }
        required = split("boot=live quiet loglevel=3", params, " ")
        for (i = 1; i <= required; i++) {
            count = counts[params[i]]
            if (count != 1) {
                printf "FAIL: --bootappend-live must contain %s exactly once, found %d\n", params[i], count
                failed = 1
            }
        }
        exit failed
    }
' lb.args >&2
echo 'PASS: live boot arguments contain boot=live, quiet and loglevel=3 once each'

check_grub() (
    GRUB_CMDLINE_LINUX_DEFAULT=$1
    # shellcheck source=config/includes.chroot/etc/default/grub.d/vesper.cfg
    . "$includes/etc/default/grub.d/vesper.cfg"
    [ "$GRUB_CMDLINE_LINUX_DEFAULT" = "$2" ] ||
        fail "GRUB defaults from '$1' produced '$GRUB_CMDLINE_LINUX_DEFAULT', expected '$2'"
)

check_grub 'quiet splash' 'quiet splash loglevel=3'
# The drop-in appends a space even when the initial value is empty.
check_grub '' ' loglevel=3'
echo 'PASS: GRUB appends loglevel=3 to populated and empty defaults'

(
    LIVE_USER_FULLNAME='Debian Live user'
    # shellcheck source=config/includes.chroot/etc/live/config.conf.d/vesper.conf
    . "$includes/etc/live/config.conf.d/vesper.conf"
    [ "$LIVE_USER_FULLNAME" = 'Vesper Live user' ] ||
        fail "live-config full name is '$LIVE_USER_FULLNAME', expected 'Vesper Live user'"
)
echo 'PASS: live-config overrides the Debian live user full name'
