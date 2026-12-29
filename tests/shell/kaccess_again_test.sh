#!/bin/sh
# kaccess_again_test.sh
#
# kaccess-again (vesper-defaults), which stands in the place of KDE's accessibility helper: what it
# does when System Settings starts it, and in which order. With stand-ins for the helper, systemd,
# the bus and the screen reader.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
again=$PWD/src/vesper-defaults/usr/lib/vesper/kaccess-again
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}
[ -x "$again" ] || fail 'not executable'

mkdir "$work/bin" "$work/run"
# stub NAME BODY: a stand-in that writes down what it was asked, then runs BODY.
stub() {
	printf '#!/bin/sh\necho "%s $*" >>"%s/did"\nw=%s\n%s\n' "$1" "$work" "$work" "$2" >"$work/bin/$1"
	chmod 755 "$work/bin/$1"
}
# The helper must not hold the lock: one that stays would hold it until the session ends.
# shellcheck disable=SC2016  # For the stand-ins to expand.
{
	stub helper 'if (true >&9) 2>/dev/null; then echo "helper holds the lock" >>"$w/did"; fi; exit "$(cat "$w/helper")"'
	stub systemctl 'case $2 in is-active) cat "$w/state"; [ "$(cat "$w/state")" = active ] ;; reset-failed) exit 1 ;; show) cat "$w/$4" ;; esac'
	stub flock ''
	stub timeout 'shift; exec "$@"'
	stub kreadconfig6 'cat "$w/reader"'
	stub sleep ''
	# Orca runs for as many more questions as "orca" says; the bus has the helper after "bus" of them.
	stub pgrep 'n=$(cat "$w/orca"); [ "$n" -gt 0 ] || exit 1; echo $((n - 1)) >"$w/orca"; echo 4242'
	stub busctl 'n=$(cat "$w/bus"); [ "$n" -gt 0 ] || exit 0; echo $((n - 1)) >"$w/bus"; exit 1'
}

# fresh: the helper's service runs, the reader is off, and everything answers at once.
fresh() {
	echo active >"$work/state"
	echo false >"$work/reader"
	echo 0 >"$work/helper"
	echo 4242 >"$work/MainPID"
	echo no >"$work/NeedDaemonReload"
	echo 0 >"$work/orca"
	echo 0 >"$work/bus"
	runtime=$work/run
}
run() {
	rm -f "$work/did"
	code=0
	PATH="$work/bin:$PATH" XDG_RUNTIME_DIR="$runtime" VESPER_KACCESS="$work/bin/helper" sh "$again" "$@" >"$work/out" 2>&1 || code=$?
	[ ! -s "$work/out" ] || fail "$name: it said: $(cat "$work/out")"
}
# did LINE...: exactly that, leaving out the questions that change nothing.
did() {
	printf '%s\n' "$@" >"$work/want"
	grep -v '^sleep \|is-active\|--user show\|^kreadconfig6\|^timeout' "$work/did" >"$work/got" || :
	diff "$work/want" "$work/got" >&2 || fail "$name: did something else"
}
is_reader="pgrep -x -u $(id -u) orca"
reset='systemctl --user reset-failed plasma-kaccess.service'
restart='systemctl --user restart plasma-kaccess.service'
bus='busctl --user status org.kde.kaccess'

name='settings saved'
fresh
run
did 'flock -w 30 9' 'helper ' "$is_reader" "$reset" "$restart" "$bus"
grep -qx 'timeout 10 .*/helper' "$work/did" || fail 'the helper may take for ever'
grep -qx 'kreadconfig6 --file kaccessrc --group ScreenReader --key Enabled --default false' "$work/did" ||
	fail 'asked for another setting'

name='the reader was turned off and needs a moment'
fresh
echo 2 >"$work/orca"
run
did 'flock -w 30 9' 'helper ' "$is_reader" "$is_reader" "$is_reader" "$reset" "$restart" "$bus"

name='the reader is on'
fresh
echo true >"$work/reader"
echo 9 >"$work/orca"
run
did 'flock -w 30 9' 'helper ' "$reset" "$restart" "$bus"

name='the running helper did not hear of it'
fresh
echo true >"$work/reader"
echo 7 >"$work/helper"
run
did 'flock -w 30 9' 'helper '
[ $code = 7 ] || fail "$name: ended with $code"

name='the running helper ended just before, and this one stayed'
fresh
echo 124 >"$work/helper"
run
did 'flock -w 30 9' 'helper ' 'systemctl --user start plasma-kaccess.service'
[ $code = 124 ] || fail "$name: ended with $code"

name='the session began before this was installed'
fresh
echo yes >"$work/NeedDaemonReload"
run
did 'flock -w 30 9' 'helper ' "$is_reader" 'systemctl --user daemon-reload' "$reset" "$restart" "$bus"

name='the new helper takes a moment'
fresh
echo 2 >"$work/bus"
run
did 'flock -w 30 9' 'helper ' "$is_reader" "$reset" "$restart" "$bus" "$bus" "$bus"

name='a reader that never ends, and a new helper that never comes'
fresh
echo 1000 >"$work/orca"
echo 1000 >"$work/bus"
run
[ "$(grep -c '^pgrep' "$work/did") $(grep -c '^busctl' "$work/did") $(grep -c ' restart ' "$work/did")" = '25 25 1' ] ||
	fail "$name: $(sort "$work/did" | uniq -c)"

name='no folder for the lock'
fresh
runtime=$work/nowhere
run
did 'helper ' "$is_reader" "$reset" "$restart" "$bus"
echo 'PASS: after "Apply" the helper hears of it, and then starts anew'

# Without the service (another way to start the session, or the helper crashed): just the helper.
for state in inactive activating failed ''; do
	name="the service is ${state:-unknown}"
	fresh
	echo "$state" >"$work/state"
	echo 3 >"$work/helper"
	run --one 'two words'
	did 'flock -w 30 9' 'helper --one two words'
	[ $code = 3 ] || fail "$name: ended with $code, not as the helper"
done
# Or the service starts this file itself, before systemd has read 10-vesper.conf.
name='this is the service'
fresh
echo 5 >"$work/helper"
rm -f "$work/did"
code=0
PATH="$work/bin:$PATH" XDG_RUNTIME_DIR="$runtime" VESPER_KACCESS="$work/bin/helper" \
	sh -c 'echo $$ >"$1/MainPID"; exec sh "$2" --one' sh "$work" "$again" || code=$?
did 'helper --one'
[ $code = 5 ] || fail "$name: ended with $code, not as the helper"

name='no helper'
fresh
rm "$work/bin/helper"
run
[ $code = 1 ] && [ ! -e "$work/did" ] || fail 'without the helper: did something'
echo 'PASS: without its service, the helper runs as it would without Vesper'
