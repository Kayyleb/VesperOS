#!/bin/sh
# search_bench_test.sh
#
# tools/bench/search-bench.sh with stand-ins for the search programs.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later

set -eu

bench=$(cd "$(dirname "$0")/../../tools/bench" && pwd)/search-bench.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
bin=$work/bin
state=$work/state
mkdir "$bin" "$state" "$work/home" "$work/cwd" "$work/tmp"
export state
cd "$work/cwd"

# An allowlisted PATH makes missing gdbus reproducible on a Plasma desktop too.
for tool in awk find grep rm sed sort tr wc; do
    ln -s "$(command -v "$tool")" "$bin/$tool"
done
real_mktemp=$(command -v mktemp)
export real_mktemp
cat >"$bin/mktemp" <<'STUB'
#!/bin/sh
dir=$("$real_mktemp" "$@") || exit 1
printf '%s\n' "$dir" >>"$state/dirs"
printf '%s\n' "$dir"
STUB
cat >"$bin/date" <<'STUB'
#!/bin/sh
[ "$1" = '+%s%N' ] || exit 1
# Inspect the working tree while samples are being collected, before cleanup.
read -r dir <"$state/dirs" || exit 1
if [ -n "$(find "$HOME" "$PWD" "$TMPDIR" -path "$dir" -prune -o ! -path "$HOME" ! -path "$PWD" ! -path "$TMPDIR" -print)" ]; then
    : >"$state/stray-write"
fi
read -r ms <"$state/clock"
printf '%s000000\n' "$ms"
STUB
cat >"$bin/pkill" <<'STUB'
#!/bin/sh
[ "$*" = '-x baloorunner' ] || exit 1
: >"$state/restarted"
STUB
cat >"$bin/pgrep" <<'STUB'
#!/bin/sh
[ "$*" = '-x baloorunner' ] && [ -f "$state/stuck" ] || exit 1
echo 123
STUB
cat >"$bin/balooctl6" <<'STUB'
#!/bin/sh
[ "$1" = status ] || exit 1
printf '%s\n' 'private-file.odt' 'Total files indexed: 200'
echo 'Current file: /home/user/indexed/private-file.odt'
STUB
printf '#!/bin/sh\nexit 0\n' >"$bin/sleep"
chmod +x "$bin/mktemp" "$bin/date" "$bin/pkill" "$bin/pgrep" "$bin/balooctl6" "$bin/sleep"

fail() { echo "FAIL: $*" >&2; exit 1; }
run() {
    : >"$state/dirs"
    status=0
    HOME="$work/home" TMPDIR="$work/tmp" PATH="$bin" /bin/sh "$bench" "$@" \
        >"$work/out" 2>"$work/err" || status=$?
}
run 1
[ "$status" = 1 ] && grep -qi gdbus "$work/err" || fail "missing gdbus (exit $status)"

cat >"$bin/gdbus" <<'STUB'
#!/bin/sh
[ "$#" = 9 ] && [ "$1 $2 $3 $4 $5 $6 $7 $8" = \
    'call --session --dest org.kde.runners.baloo --object-path /runner --method org.kde.krunner1.Match' ] || exit 1
echo '/home/user/private-file.odt'
echo "query: $9" >&2
[ ! -f "$state/offline" ] || exit 1
[ "$9" != warmup ] || exit 0
if [ -f "$state/signal" ]; then
    rm "$state/signal"
    kill -TERM "$PPID" || exit 1
fi
[ ! -f "$state/drop-connection" ] || exit 1
# Deliberately unsorted, with distinct middle samples and disjoint cold/warm ranges.
case $9 in
    doc) ms=10 ;; pdf) ms=3 ;; note) ms=22 ;; photo) ms=7 ;;
    readme) ms=9 ;; screenshot) ms=5 ;; invoice) ms=16 ;; config) ms=1 ;;
    *) exit 1 ;;
esac
if [ -f "$state/restarted" ]; then
    rm "$state/restarted"
    ms=$((ms + 50))
    phase=cold
else
    phase=warm
fi
echo "$phase $9" >>"$state/queries"
read -r clock <"$state/clock"
echo "$((clock + ms))" >"$state/clock"
STUB
chmod +x "$bin/gdbus"
: >"$state/offline"
run 1
[ "$status" = 1 ] && grep -Fq "Baloo's runner did not answer on D-Bus" "$work/err" ||
    fail "unresponsive Baloo (exit $status)"
rm "$state/offline"

echo 1000 >"$state/clock"
run 2
[ "$status" = 0 ] && [ ! -s "$work/err" ] || fail "normal run (exit $status)"
# Normalize alignment only. Comparing all output also catches leaked queries and paths.
# A numeric Baloo status summary is optional.
awk '{$1=$1} $0 != "Total files indexed: 200" {print}' "$work/out" >"$work/summary"
cat >"$work/expected" <<'EXPECTED'
Baloo file search, 2 rounds x 8 queries (ms: min / median / max)
cold (runner restarted): 51 / 58 / 72
warm: 1 / 8 / 22
EXPECTED
errors=0
if ! diff -u "$work/expected" "$work/summary"; then
    echo 'FAIL: expected only the timing and index summaries' >&2
    errors=1
fi
sort "$state/queries" | uniq -c | awk '$1 != 2 {bad=1} END {exit (bad || NR != 16)}' ||
    fail 'expected two cold and two warm samples per query'
[ ! -f "$state/stray-write" ] || fail 'found files outside the temporary directory during sampling'
[ -s "$state/dirs" ] || fail 'no temporary directory created'
while IFS= read -r dir; do
    case $dir in "$work/tmp/"*) ;; *) fail "unexpected temporary directory $dir" ;; esac
    [ ! -e "$dir" ] || fail "left temporary directory $dir"
done <"$state/dirs"
[ -z "$(find "$work/cwd" "$work/home" "$work/tmp" ! -path "$work/cwd" ! -path "$work/home" ! -path "$work/tmp" -print)" ] ||
    fail 'benchmark left files in cwd, HOME or TMPDIR'
echo 'PASS: search benchmark dependency checks, sample counts and temporary directory cleanup'

: >"$state/drop-connection"
run 1
if [ "$status" != 1 ] || ! grep -Fq "Baloo's runner did not answer" "$work/err" || [ -s "$work/out" ]; then
    echo "FAIL: Baloo stopped answering after warmup, expected exit 1 and a diagnostic (got $status)" >&2
    errors=1
fi
rm "$state/drop-connection"
[ -z "$(ls -A "$work/tmp")" ] || fail 'benchmark left samples after losing Baloo'

for tool in pkill pgrep; do
    mv "$bin/$tool" "$work/$tool"
    run 1
    [ "$status" = 1 ] && grep -Fq "$tool" "$work/err" || fail "missing $tool (exit $status)"
    mv "$work/$tool" "$bin/$tool"
done

: >"$state/stuck"
run 1
[ "$status" = 1 ] && [ ! -s "$work/out" ] && grep -qi 'runner did not stop' "$work/err" ||
    fail "runner still running (exit $status)"
rm "$state/stuck"

: >"$state/signal"
run 1
[ ! -e "$state/signal" ] && [ "$status" != 0 ] && [ -s "$state/dirs" ] &&
    [ -z "$(ls -A "$work/tmp")" ] || fail "SIGTERM during sampling (exit $status)"
echo 'PASS: restart verification and cleanup on SIGTERM'

for rounds in '2x' 0 ''; do
    run "$rounds"
    if [ "$status" != 2 ] || ! grep -qi usage "$work/err"; then
        echo "FAIL: rounds='$rounds' should print usage and exit 2 (got $status)" >&2
        errors=1
    fi
done
[ "$errors" = 0 ] || exit 1
echo 'PASS: search benchmark rejects invalid round counts'
