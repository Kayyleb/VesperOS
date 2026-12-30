#!/bin/sh
# install-pair.sh ISO BESIDE-SHOTS REPLACE-SHOTS: the two install tests on disks that have
# another system, at the same time, which saves ten minutes. In BESIDE-SHOTS go the pictures and
# logs of the installation in room the other system gives up, in REPLACE-SHOTS those of the one in
# the place of a third system. Fails if either fails; both are always waited for, and stopped if
# this is stopped. After 40 minutes each is told to end, while there is still time for its pictures.
#
# INSTALL_TEST (default install-test.sh beside this script) is what runs, and INSTALL_LIMIT
# (default 2400) its seconds; the tests use both.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -u
[ $# = 3 ] || { echo "usage: $0 ISO BESIDE-SHOTS REPLACE-SHOTS" >&2; exit 2; }
test=${INSTALL_TEST:-$(dirname "$0")/install-test.sh}
log=$(mktemp "${TMPDIR:-/tmp}/install-pair.XXXXXX") || exit 1
beside='' replace='' guard=''
trap 'rm -f "$log"; [ -z "$guard" ] || kill "$guard" 2>/dev/null' EXIT

# after SECONDS SIGNAL PID...: not timeout, which passes signals on in one version and not in
# another (GNU's, and the one in Rust on GitHub's machines). Ends itself and its sleep on TERM.
after() {
	sleep "$1" >/dev/null 2>&1 &
	nap=$!
	trap 'kill "$nap"; exit 0' TERM
	wait "$nap"
	signal=$2
	shift 2
	kill -"$signal" "$@" 2>/dev/null
}

# The tests are told to end, not their machines, or there is no last picture. TERM, whatever
# came: a shell starts these with Ctrl+C ignored.
# shellcheck disable=SC2329 # the trap runs it
stop() {
	[ -z "$guard" ] || kill "$guard" 2>/dev/null
	guard=''
	if [ -n "$beside$replace" ]; then
		# shellcheck disable=SC2086 # one or two numbers
		kill -TERM $beside $replace 2>/dev/null
		# shellcheck disable=SC2086
		after 60 KILL $beside $replace &
		guard=$!
		trap '' HUP INT TERM # not before: what is started then can't be ended by TERM
		# shellcheck disable=SC2086
		wait $beside $replace
	fi
	cat "$log"
	echo 'install-pair: interrupted, or not done in time' >&2
	exit 143
}
trap stop HUP INT TERM

sh "$test" --replace "$1" "$3" >"$log" 2>&1 &
replace=$!
sh "$test" --beside "$1" "$2" &
beside=$!
after "${INSTALL_LIMIT:-2400}" TERM $$ &
guard=$!
code=0
wait "$beside" || { code=$?; echo "install-pair: beside another system: exit $code" >&2; }
# Its words come after the other's, not mixed with them.
status=0
wait "$replace" || status=$?
echo '--- in the place of an old Linux:'
cat "$log"
[ "$status" = 0 ] || { code=$status; echo "install-pair: in the place of another system: exit $status" >&2; }
exit "$code"
