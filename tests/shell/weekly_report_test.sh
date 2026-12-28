#!/bin/sh
# weekly_report_test.sh
#
# The weekly check against the newest Debian: tools/build/weekly-report.sh with a stand-in for
# gh that keeps one issue, and which jobs of build-iso.yml run weekly and count for the report.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir "$work/bin"
cat >"$work/bin/gh" <<'FAKE'
#!/bin/sh
# Its answers: the open issue's number, if there is one, and an error while there is "down".
[ ! -e "$WORK/down" ] || exit 1
printf '%s|' "$@" | tr '\n' ' ' >>"$WORK/calls"
echo >>"$WORK/calls"
case "$1 $2" in
'issue list') cat "$WORK/open" 2>/dev/null || : ;;
'issue create') echo 42 >"$WORK/open" ;;
'issue comment') [ "$3" = "$(cat "$WORK/open")" ] ;;
'issue close') [ "$3" = "$(cat "$WORK/open")" ] && rm "$WORK/open" ;;
*) exit 1 ;;
esac
FAKE
chmod +x "$work/bin/gh"
run=https://example.invalid/runs/7
report() { : >"$work/calls"; env WORK="$work" PATH="$work/bin:$PATH" sh tools/build/weekly-report.sh "$@" >"$work/out" 2>&1; }
# did WHAT: the one thing it did besides looking for the issue; it names the run.
did() {
	[ "$(sed 1d "$work/calls" | cut -d'|' -f1-2)" = "issue|$1" ] || fail "$2: $(cat "$work/calls")"
	grep "^issue|$1|" "$work/calls" | grep -qF "$run" || fail "$2: it doesn't name the run"
}

report good "$run" || fail 'all well'
[ "$(wc -l <"$work/calls")" -eq 1 ] || fail "all well, and it did more than look: $(cat "$work/calls")"
report bad "$run" || fail 'a failure'
did create 'the first failure opens an issue'
report bad "$run" || fail 'a second failure'
did comment 'the second adds to it'
report good "$run" || fail 'good again'
did close 'a good run closes it'
# Anybody can open an issue of that name, so only this workflow's own counts.
grep -q '^issue|list|.*--state|open|.*--app|github-actions|' "$work/calls" || fail 'it takes issues of others for its own'
# Without an answer from GitHub it must not look as if all went well.
: >"$work/down"
for result in good bad; do
	if report "$result" "$run"; then fail "$result, and GitHub doesn't answer"; fi
done
rm "$work/down"
for wrong in '' 'good' "perfect $run" "bad $run more"; do
	# shellcheck disable=SC2086  # several words
	if report $wrong; then fail "takes: $wrong"; fi
	[ ! -s "$work/calls" ] || fail "asks GitHub with: $wrong"
done

# The workflow: weekly, no image, and the report hears of every job that the image waits for.
flow=.github/workflows/build-iso.yml
grep -Eq '^    - cron: "[0-9]+ [0-9]+ \* \* [0-6]"$' "$flow" || fail 'no weekly run'
job() { awk -v name="  $1:" '/^  [a-z-]+:$/ { on = ($0 == name) } on' "$flow"; }
job build | grep -qx "    if: github.event_name != 'schedule'" || fail 'the weekly run builds an image'
job weekly-report | grep -q "github.event_name == 'schedule'" || fail 'pushes report too'
job weekly-report | grep -q '!cancelled()' || fail 'no report after a failure'
job weekly-report | grep -qx '      issues: write' || fail 'the report may not open issues'
needs=$(job build | grep '^    needs:')
[ -n "$needs" ] && [ "$(job weekly-report | grep '^    needs:')" = "$needs" ] || fail 'the report misses a job'
for result in failure cancelled skipped; do
	job weekly-report | grep 'RESULT:' | grep -q "contains(needs.\*.result, '$result')" || fail "$result counts as good"
done
echo 'weekly_report_test: ok'
