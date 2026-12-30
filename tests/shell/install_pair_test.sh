#!/bin/sh
# install_pair_test.sh: tests/boot/install-pair.sh with a stand-in for the install test: both
# installations run, at the same time, each into its own folder, a failure of either counts, and
# neither goes on when the script is stopped or takes too long.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/temp"
fail() { echo "FAIL: $*" >&2; exit 1; }

# It notes its arguments, waits up to 20 s until the other one has started, and ends as told.
cat >"$work/stand-in.sh" <<'END'
case $1 in --*) kind=${1#--} ;; *) kind=plain ;; esac
printf '%s\n' "$@" >"$WORK/args.$kind"
case $kind in beside) other=replace ;; replace) other=beside ;; plain) other=bios ;; *) other=plain ;; esac
n=0
until [ -e "$WORK/args.$other" ]; do
	n=$((n + 1))
	[ "$n" -le 200 ] || { echo "$kind ran alone"; exit 9; }
	sleep 0.1
done
echo "words of $kind"
if [ -e "$WORK/forever" ]; then
	trap 'echo "$kind was stopped"; : >"$WORK/stopped.$kind"; exit 1' INT TERM
	: >"$WORK/waits.$kind"
	n=0
	while [ "$n" -lt 200 ]; do n=$((n + 1)); sleep 0.1; done
	: >"$WORK/went-on.$kind"
fi
[ ! -e "$WORK/slow.$kind" ] || sleep 1
: >"$WORK/done.$kind"
exit "$(cat "$WORK/exit.$kind")"
END

# run BESIDE REPLACE WANTED: the two end with these codes, the script with WANTED.
run() {
	rm -f "$work"/args.* "$work"/done.*
	echo "$1" >"$work/exit.beside"
	echo "$2" >"$work/exit.replace"
	code=0
	WORK=$work INSTALL_TEST=$work/stand-in.sh INSTALL_LIMIT=2417 TMPDIR=$work/temp \
		sh tests/boot/install-pair.sh 'a vesper.iso' 'one shots' two-shots >"$work/said" 2>"$work/errors" || code=$?
	[ "$code" = "$3" ] || fail "$1 and $2 gave $code: $(cat "$work/said" "$work/errors")"
	[ -e "$work/done.beside" ] && [ -e "$work/done.replace" ] || fail "it did not wait for both ($1, $2)"
	[ -z "$(ls -A "$work/temp")" ] || fail 'it left its log behind'
}

: >"$work/slow.replace"
run 0 0 0
[ ! -s "$work/errors" ] || fail "a good run complains: $(cat "$work/errors")"
[ "$(cat "$work/args.beside")" = '--beside
a vesper.iso
one shots' ] || fail "beside got: $(cat "$work/args.beside")"
[ "$(cat "$work/args.replace")" = '--replace
a vesper.iso
two-shots' ] || fail "replace got: $(cat "$work/args.replace")"
[ "$(cat "$work/said")" = 'words of beside
--- in the place of an old Linux:
words of replace' ] || fail "it said: $(cat "$work/said")"

run 3 0 3
grep -q 'beside another system: exit 3' "$work/errors" || fail 'which one failed (beside)?'
run 0 4 4
grep -q 'in the place of an old Linux: exit 4' "$work/errors" || fail 'which one failed (replace)?'
grep -q '^words of replace$' "$work/said" || fail 'the failed one has no words'
run 3 4 4
rm "$work/slow.replace"
: >"$work/slow.beside"
run 0 4 4

# The other two: on an empty disk, with UEFI and without.
rm "$work/slow.beside"
echo 0 >"$work/exit.plain"
echo 5 >"$work/exit.bios"
code=0
WORK=$work INSTALL_TEST=$work/stand-in.sh INSTALL_LIMIT=2417 TMPDIR=$work/temp \
	sh tests/boot/install-pair.sh --bios 'a vesper.iso' 'one shots' two-shots >"$work/said" 2>"$work/errors" || code=$?
[ "$code" = 5 ] && grep -q 'without UEFI: exit 5' "$work/errors" || fail "without UEFI: $code"
[ "$(cat "$work/args.plain")" = 'a vesper.iso
one shots' ] && [ "$(cat "$work/args.bios")" = '--bios
a vesper.iso
two-shots' ] || fail 'the two on an empty disk got something else'

# Stopped: by a signal for it alone, by Ctrl+C, which its whole group gets, and by its limit.
: >"$work/forever"
for signal in TERM INT limit; do
	rm -f "$work"/args.* "$work"/waits.* "$work"/stopped.*
	code=0
	limit=2417
	[ "$signal" != limit ] || limit=3
	WORK=$work INSTALL_TEST=$work/stand-in.sh INSTALL_LIMIT=$limit TMPDIR=$work/temp python3 -I - "$signal" "$work" <<'END' >"$work/said" 2>&1 || code=$?
import os, signal, subprocess, sys, time
from pathlib import Path
name, work = sys.argv[1], Path(sys.argv[2])
pair = subprocess.Popen(["sh", "tests/boot/install-pair.sh", "iso", "one", "two"], start_new_session=True)
end = time.monotonic() + 20
while not all((work / f"waits.{kind}").exists() for kind in ("beside", "replace")):
    if time.monotonic() > end:
        os.killpg(pair.pid, signal.SIGKILL)
        sys.exit("they did not start")
    time.sleep(0.05)
if name == "INT":
    os.killpg(pair.pid, signal.SIGINT)
elif name == "TERM":
    pair.send_signal(signal.SIGTERM)
code = pair.wait(timeout=30)
# Its clock ends a moment later. Nothing else is in this group.
end = time.monotonic() + 10
while time.monotonic() < end:
    try:
        os.killpg(pair.pid, 0)
    except ProcessLookupError:
        sys.exit(code)
    except PermissionError: # macOS: they have ended, and nobody has collected them yet
        pass
    time.sleep(0.05)
os.killpg(pair.pid, signal.SIGKILL)
sys.exit("its clock goes on")
END
	[ "$code" = 143 ] || fail "$signal gave $code: $(cat "$work/said")"
	for kind in beside replace; do
		[ -e "$work/stopped.$kind" ] && [ ! -e "$work/went-on.$kind" ] || fail "$signal: $kind went on"
		grep -q "^$kind was stopped" "$work/said" || fail "$signal: the last words of $kind are lost"
	done
	[ -z "$(ls -A "$work/temp")" ] || fail "$signal: it left its log behind"
done

# After the ordinary runs the clock is gone too; it may take a moment. Nobody else sleeps 2417 s.
n=0
while ps -A -o args= >"$work/programs" && grep -qx 'sleep 2417' "$work/programs"; do
	n=$((n + 1))
	[ "$n" -le 50 ] || fail 'a clock goes on after an ordinary run'
	sleep 0.1
done

code=0
sh tests/boot/install-pair.sh one two >/dev/null 2>&1 || code=$?
[ "$code" = 2 ] || fail 'two arguments are not enough'
code=0
sh tests/boot/install-pair.sh --bios one two >/dev/null 2>&1 || code=$?
[ "$code" = 2 ] || fail '--bios and two arguments are not enough'
echo 'install_pair_test: ok'
