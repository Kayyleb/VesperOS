#!/bin/sh
# install_pair_test.sh: tests/boot/install-pair.sh with a stand-in for the install test: both
# installations run, at the same time, each into its own folder, and a failure of either counts.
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
kind=${1#--}
printf '%s\n' "$@" >"$WORK/args.$kind"
case $kind in beside) other=replace ;; *) other=beside ;; esac
n=0
until [ -e "$WORK/args.$other" ]; do
	n=$((n + 1))
	[ "$n" -le 200 ] || { echo "$kind ran alone"; exit 9; }
	sleep 0.1
done
echo "words of $kind"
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
	WORK=$work INSTALL_TEST=$work/stand-in.sh TMPDIR=$work/temp \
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
grep -q 'in the place of another system: exit 4' "$work/errors" || fail 'which one failed (replace)?'
grep -q '^words of replace$' "$work/said" || fail 'the failed one has no words'
run 3 4 4
rm "$work/slow.replace"
: >"$work/slow.beside"
run 0 4 4

code=0
sh tests/boot/install-pair.sh one two >/dev/null 2>&1 || code=$?
[ "$code" = 2 ] || fail 'two arguments are not enough'
echo 'install_pair_test: ok'
