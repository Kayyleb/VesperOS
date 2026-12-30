#!/bin/sh
# keep_screen_reader_test.sh
#
# usr/lib/vesper/keep-screen-reader, the installer's step that leaves the screen reader on for
# the new account, on made-up systems. The step itself: installer_test.sh. A real installation
# with it: tests/boot/install-test.sh --beside.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
script=$PWD/config/includes.chroot/usr/lib/vesper/keep-screen-reader
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/new system/etc"
# The login screen's real helper, which only writes its file here.
helper=$PWD/src/vesper-theme/usr/lib/vesper/login-screen-reader
cat >"$work/new system/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/bash
kim2:x:1001:1001::/home/other:/bin/bash
kim:x:1000:1000:Kim:/home/kim:/bin/bash
sddm:x:105:107::/var/lib/sddm:/bin/false
EOF
# chroot and runuser note who and where, then run the rest; kwriteconfig6 notes what it is told.
cat >"$work/bin/stand-in" <<'SH'
#!/bin/sh
case ${0##*/} in
	pgrep) [ "$*" = '-x orca' ] && [ -n "${ORCA:-}" ] ;;
	chroot) echo "in $1" >>"$WORK/calls"; shift; exec "$@" ;;
	runuser)
		[ "$1 $3" = '-u --' ] || exit 9
		echo "as $2" >>"$WORK/calls"
		shift 3
		# What is run as the login screen: the new system's helper, with that account's folder.
		if [ "$*" = 'env -u XDG_STATE_HOME HOME=/var/lib/sddm /usr/lib/vesper/login-screen-reader remember' ]; then
			[ -z "${NO_LOGIN:-}" ] || exit 1
			exec env -u XDG_STATE_HOME HOME="$WORK/sddm" sh "$HELPER" remember
		fi
		exec "$@"
		;;
	kwriteconfig6) echo "$HOME $XDG_CONFIG_HOME $*" >>"$WORK/calls"; [ -z "${BROKEN:-}" ] ;;
esac
SH
chmod +x "$work/bin/stand-in"
for tool in pgrep chroot runuser kwriteconfig6; do ln -s stand-in "$work/bin/$tool"; done
run() {
	: >"$work/calls"
	rm -rf "$work/sddm"
	env WORK="$work" HELPER="$helper" XDG_STATE_HOME="$work/nobody" PATH="$work/bin:$PATH" "$@" >"$work/out" 2>&1
}

run ORCA=yes sh "$script" "$work/new system" kim || fail "$(cat "$work/out")"
diff - "$work/calls" <<EOF || fail 'not saved for the new account'
in $work/new system
as kim
/home/kim /home/kim/.config --file kaccessrc --group ScreenReader --key Enabled true
in $work/new system
as sddm
EOF
[ -e "$work/sddm/.local/state/vesper/login-screen-reader" ] || fail 'not remembered for the login screen'
[ ! -e "$work/nobody" ] || fail "written to the installer's own folder"
echo 'PASS: on during the installation: on for the new account and the login screen, written as each'

run ORCA= sh "$script" "$work/new system" kim || fail "$(cat "$work/out")"
[ ! -s "$work/calls" ] && [ ! -e "$work/sddm" ] || fail "off, and yet: $(cat "$work/calls")"
echo 'PASS: off during the installation: nothing is touched'

refused() {
	if run ORCA=yes "$@"; then fail "content: $*"; fi
	grep -q '^keep-screen-reader: ' "$work/out" || fail "no reason: $*"
}
refused sh "$script" "$work/new system" nobody
refused sh "$script" "$work/new system" ''
refused sh "$script" "$work/nowhere" kim
refused BROKEN=yes sh "$script" "$work/new system" kim
refused NO_LOGIN=yes sh "$script" "$work/new system" kim
mkdir -p "$work/no login/etc"
grep -v '^sddm:' "$work/new system/etc/passwd" >"$work/no login/etc/passwd"
refused sh "$script" "$work/no login" kim
grep -q 'no account of the login screen' "$work/out" || fail "another reason: $(cat "$work/out")"
echo 'PASS: an account there is not, a setting that cannot be saved: it says so'
