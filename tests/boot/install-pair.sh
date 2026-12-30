#!/bin/sh
# install-pair.sh [--bios] ISO SHOTS OTHER-SHOTS: two install tests at the same time, which saves
# ten minutes. In SHOTS go the pictures and logs of the first one, in OTHER-SHOTS the other's.
#   --bios     on an empty disk: the first with UEFI, the other without it
#   otherwise  on disks that have another system: the first in room that it gives up, the other in
#              the place of a third system
# Fails if either fails; both are always waited for, and stopped if this is stopped. After 40 minutes each is told to end, while there is still time for its pictures.
#
# INSTALL_TEST (default install-test.sh beside this script) is what runs, and INSTALL_LIMIT
# (default 2400) its seconds; the tests use both.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -u
one=--beside other=--replace one_is='beside another system' other_is='in the place of an old Linux'
if [ "${1:-}" = --bios ]; then
	one='' other=--bios one_is='with UEFI' other_is='without UEFI'
	shift
fi
[ $# = 3 ] || { echo "usage: $0 [--bios] ISO SHOTS OTHER-SHOTS" >&2; exit 2; }
test=${INSTALL_TEST:-$(dirname "$0")/install-test.sh}
log=$(mktemp "${TMPDIR:-/tmp}/install-pair.XXXXXX") || exit 1
first='' second='' guard=''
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
	if [ -n "$first$second" ]; then
		# shellcheck disable=SC2086 # one or two numbers
		kill -TERM $first $second 2>/dev/null
		# shellcheck disable=SC2086
		after 60 KILL $first $second &
		guard=$!
		trap '' HUP INT TERM # not before: what is started then can't be ended by TERM
		# shellcheck disable=SC2086
		wait $first $second
	fi
	cat "$log"
	echo 'install-pair: interrupted, or not done in time' >&2
	exit 143
}
trap stop HUP INT TERM

sh "$test" "$other" "$1" "$3" >"$log" 2>&1 &
second=$!
sh "$test" ${one:+"$one"} "$1" "$2" &
first=$!
after "${INSTALL_LIMIT:-2400}" TERM $$ &
guard=$!
code=0
wait "$first" || { code=$?; echo "install-pair: $one_is: exit $code" >&2; }
# Its words come after the other's, not mixed with them.
status=0
wait "$second" || status=$?
echo "--- $other_is:"
cat "$log"
[ "$status" = 0 ] || { code=$status; echo "install-pair: $other_is: exit $status" >&2; }
exit "$code"
