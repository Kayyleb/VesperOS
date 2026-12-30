#!/bin/sh
# fuzz_test.sh
#
# Fuzzing (tests/fuzz): the libraries are the ones that Vesper ships, and run.sh says what happened, keeps
# what was found and leaves nothing running. With stand-ins for cargo and the targets.
#
# Author: Kayyleb
# Created: 2026-12-30
# License: GPL-3.0-or-later
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fuzz-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
fail() {
	echo "FAIL: $*" >&2
	[ ! -s "$work/out" ] || sed 's/^/  /' "$work/out" >&2
	exit 1
}

python3 -I -B - "$root" <<'PYEND' || fail "tests/fuzz/Cargo.lock has other libraries than vesper-search. Copy that one's over it and run: cargo metadata --format-version 1 >/dev/null (in tests/fuzz)"
import sys
import tomllib


def packages(path):
    with open(f"{sys.argv[1]}/{path}/Cargo.lock", "rb") as f:
        return {(p["name"], p["version"], p.get("checksum")) for p in tomllib.load(f)["package"]}


shipped = packages("src/vesper-search")
names = {name for name, _, _ in shipped}
other = {p for p in packages("tests/fuzz") if p[0] in names and p[0] != "vesper-search"} - shipped
for name, version, _ in sorted(other):
    print(f"  {name} {version}", file=sys.stderr)
sys.exit(bool(other))
PYEND
echo 'PASS: what is fuzzed is what Vesper ships'

mkdir "$work/bin" "$work/fuzz" "$work/tmp"
cp "$root/tests/fuzz/run.sh" "$work/fuzz/run.sh"
cat >"$work/bin/rustc" <<'E2'
#!/bin/sh
echo 'host: here'
E2
# "build" makes the targets, "run" the first inputs (the folder is the last argument).
cat >"$work/bin/cargo" <<'E2'
#!/bin/sh
if [ "$1" = build ]; then
	mkdir -p target/here/release
	for t in archive parts page text; do cp "$STAND_IN" "target/here/release/$t"; done
else
	for last; do :; done
	for t in archive parts page text; do mkdir -p "$last/$t"; done
fi
E2
cat >"$work/target" <<'E2'
#!/bin/sh
name=${0##*/}
case " $* " in *' -merge=1 '*)
	for last; do case $last in */small) echo learned >"$last/one" ;; esac; done
	exit 0
	;;
esac
did=$(sed -n "s/^$name //p" "$DOES")
case $did in
crash) echo secret >crash-1; echo 'what it said'; exit 77 ;;
dead) exit 3 ;;
idle) echo 'stat::number_of_executed_units: 0'; exit 0 ;;
slow) echo $$ >>"$DOES.pids"; exec sleep 300 ;;
esac
echo 'stat::number_of_executed_units: 12'
E2
chmod +x "$work/bin/rustc" "$work/bin/cargo" "$work/target"

# Runs it with what the targets do; its result is in $code.
run() {
	printf '%s\n' "$@" >"$work/does"
	code=0
	env PATH="$work/bin:$PATH" TMPDIR="$work/tmp" STAND_IN="$work/target" DOES="$work/does" \
		sh "$work/fuzz/run.sh" 1 "$work/corpus" "$work/found" >"$work/out" 2>&1 </dev/null || code=$?
}

run ''
[ "$code" = 0 ] || fail "nothing was found, but the result is $code"
[ "$(grep -c '12 inputs, nothing found' "$work/out")" = 4 ] || fail 'not every target is named'
[ ! -e "$work/found" ] || fail 'an empty folder for finds stays'
[ -f "$work/corpus/page/one" ] || fail 'what was learned is not kept'
echo 'PASS: a run that finds nothing'

run 'page crash'
[ "$code" = 1 ] || fail "something was found, but the result is $code"
grep -q '^page: SOMETHING WAS FOUND' "$work/out" || fail 'it does not say where'
[ "$(grep -c 'nothing found' "$work/out")" = 3 ] || fail 'the others did not finish'
[ "$(cat "$work/found/page/crash-1")" = secret ] || fail 'the input is not kept'
grep -q 'what it said' "$work/found/page/log.txt" || fail 'the log is not kept'
! grep -q 'secret\|what it said' "$work/out" || fail 'it shows what everybody could read'
rm -rf "$work/found"
echo 'PASS: a find is kept, and the output only names the reader'

for does in 'dead 3' 'idle 0'; do
	run "text ${does% *}"
	[ "$code" = 1 ] || fail "a target that did not work: the result is $code"
	grep -q "^text: failed (exit ${does#* })" "$work/out" || fail 'it does not say that it failed'
	! grep -q 'SOMETHING' "$work/out" || fail 'a failure is called a find'
	rm -rf "$work/found"
done
echo 'PASS: a target that does not work is no find'

printf '%s slow\n' archive parts page text >"$work/does"
: >"$work/does.pids"
env PATH="$work/bin:$PATH" TMPDIR="$work/tmp" STAND_IN="$work/target" DOES="$work/does" \
	sh "$work/fuzz/run.sh" 1 "$work/corpus" "$work/found" >"$work/out" 2>&1 </dev/null &
pid=$!
n=0
until [ "$(wc -l <"$work/does.pids")" -eq 4 ]; do
	n=$((n + 1))
	[ "$n" -lt 100 ] || fail 'the targets did not start'
	sleep 0.2
done
kill "$pid"
code=0
wait "$pid" || code=$?
[ "$code" != 0 ] || fail 'stopped, but the result is 0'
while read -r target; do
	! kill -0 "$target" 2>/dev/null || fail 'a target is still running'
done <"$work/does.pids"
[ -z "$(ls "$work/tmp")" ] || fail 'its folder is left'
echo 'PASS: stopping it stops the targets'
