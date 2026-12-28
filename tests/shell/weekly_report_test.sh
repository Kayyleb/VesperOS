#!/bin/sh
# weekly_report_test.sh
#
# The weekly check against the newest Debian: tools/build/weekly-report.sh with a stand-in for
# gh that keeps the issues in a file, and which jobs of build-iso.yml run weekly and count for the report.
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
# $WORK/issues: the open issues, a line each, NUMBER|AUTHOR|TITLE. An error while there is "down".
[ ! -e "$WORK/down" ] || exit 1
printf '%s|' "$@" | tr '\n' ' ' >>"$WORK/calls"
echo >>"$WORK/calls"
what="$1 $2"
shift 2
case $what in
'issue comment') grep -q "^$1|" "$WORK/issues"; exit ;;
'issue close')
	grep -q "^$1|" "$WORK/issues" || exit 1
	sed "/^$1|/d" "$WORK/issues" >"$WORK/rest"
	mv "$WORK/rest" "$WORK/issues"
	exit
	;;
esac
author='' title='' filter=''
while [ $# -gt 0 ]; do
	case $1 in
	--author) author=$2 ;;
	--title) title=$2 ;;
	--jq) filter=$2 ;;
	--label) case $2 in bug | 'area: updates') ;; *) exit 1 ;; esac ;; # the repository has these
	esac
	shift 2
done
case $what in
'issue create') echo "42|github-actions[bot]|$title" >>"$WORK/issues" ;;
'issue list')
	WANTED=$author python3 - "$WORK/issues" >"$WORK/json" <<'PY'
import json, os, sys
rows = [line.rstrip("\n").split("|") for line in open(sys.argv[1])]
wanted = os.environ["WANTED"]
print(json.dumps([{"number": int(n), "title": t} for n, a, t in rows if wanted in ("", a)]))
PY
	jq -r "$filter" "$WORK/json"
	;;
*) exit 1 ;;
esac
FAKE
chmod +x "$work/bin/gh"
command -v jq >/dev/null 2>&1 || { echo 'weekly_report_test: skipped, no jq'; exit 0; }
# Not ours: somebody else's of that name, and another one of the workflow's.
title='The weekly check against the newest Debian fails'
printf '%s\n' "7|somebody|$title" '8|github-actions[bot]|Something else' >"$work/others"
cp "$work/others" "$work/issues"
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
cmp -s "$work/others" "$work/issues" || fail "left over: $(cat "$work/issues")"
grep -q '^issue|list|.*--state|open|' "$work/calls" || fail 'it looks at closed issues too'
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
	job weekly-report | grep 'RESULT:' | grep -q "contains(needs.\*.result, '$result').*) && 'bad' || 'good' }}$" || fail "$result counts as good"
done
job weekly-report | grep -qxF '        run: sh tools/build/weekly-report.sh "$RESULT" "$RUN"' || fail 'the report is not told the result'
job weekly-report | grep -qxF '          GH_TOKEN: ${{ github.token }}' || fail 'the report has no token'
grep '^  group:' "$flow" | grep -q "github.event_name == 'schedule' && '-weekly'" || fail 'a push to main cancels the weekly run'
echo 'weekly_report_test: ok'
