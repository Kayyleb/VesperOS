#!/bin/sh
# install-pair.sh ISO BESIDE-SHOTS REPLACE-SHOTS: the two install tests on disks that have
# another system, at the same time, which saves ten minutes. In BESIDE-SHOTS go the pictures and
# logs of the installation in room the other system gives up, in REPLACE-SHOTS those of the one in
# the place of a third system. Fails if either fails; both are always waited for, and stopped if
# this is stopped. After 40 minutes each is told to end, while there is still time for its pictures.
#
# INSTALL_TEST (default install-test.sh beside this script) is what runs; tests use it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -u
[ $# = 3 ] || { echo "usage: $0 ISO BESIDE-SHOTS REPLACE-SHOTS" >&2; exit 2; }
test=${INSTALL_TEST:-$(dirname "$0")/install-test.sh}
# --foreground: only the test itself is told to end, not its machine, or there is no last picture.
limit=
! command -v timeout >/dev/null || limit='timeout --foreground -k 60 2400' # macOS, where the tests run too, has none
log=$(mktemp "${TMPDIR:-/tmp}/install-pair.XXXXXX") || exit 1
trap 'rm -f "$log"' EXIT
beside='' replace=''

# TERM, whatever came: a shell starts these with Ctrl+C ignored.
stop() {
	trap '' HUP INT TERM
	# shellcheck disable=SC2086 # none, one or two numbers
	[ -z "$beside$replace" ] || kill -TERM $beside $replace 2>/dev/null
	wait
	cat "$log"
	echo 'install-pair: interrupted' >&2
	exit 143
}
trap stop HUP INT TERM

# shellcheck disable=SC2086 # no words, or a command with its options
$limit sh "$test" --replace "$1" "$3" >"$log" 2>&1 &
replace=$!
# shellcheck disable=SC2086
$limit sh "$test" --beside "$1" "$2" &
beside=$!
code=0
wait "$beside" || { code=$?; echo "install-pair: beside another system: exit $code" >&2; }
# Its words come after the other's, not mixed with them.
status=0
wait "$replace" || status=$?
echo '--- in the place of an old Linux:'
cat "$log"
[ "$status" = 0 ] || { code=$status; echo "install-pair: in the place of another system: exit $status" >&2; }
exit "$code"
