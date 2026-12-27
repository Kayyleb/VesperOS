#!/bin/sh
# search-bench.sh: time Vesper's file search (Baloo's KRunner runner, the one the launcher
# uses) on this computer, cold and warm. Run it in a Vesper session as the user whose
# files are indexed:   sh tools/bench/search-bench.sh [rounds]
#
# Prints timings only (minimum, median, maximum in ms), never file names or the results,
# so the output can be shared. "Cold" restarts the runner process before each query;
# "warm" repeats the query with the runner running. Queries shorter than 3 characters
# are not sent to Baloo by KRunner, so the list starts at 3. Vesper (Debian) only: it
# needs GNU date (%N), pkill and pgrep.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later
set -u

if [ "$#" -ge 1 ]; then rounds=$1; else rounds=5; fi
case $rounds in '' | *[!0123456789]*) echo "usage: $0 [rounds]" >&2; exit 2 ;; esac
[ "$rounds" -ge 1 ] || { echo "usage: $0 [rounds]" >&2; exit 2; }

command -v gdbus >/dev/null 2>&1 || { echo "search-bench: needs gdbus (libglib2.0-bin)" >&2; exit 1; }
for tool in pkill pgrep; do
	command -v "$tool" >/dev/null 2>&1 || { echo "search-bench: needs $tool (procps)" >&2; exit 1; }
done
queries="doc pdf note photo readme screenshot invoice config"

now_ms() {
	# GNU date: nanoseconds since the epoch.
	echo $(($(date +%s%N) / 1000000))
}

match() {
	gdbus call --session --dest org.kde.runners.baloo --object-path /runner \
		--method org.kde.krunner1.Match "$1" >/dev/null 2>&1
}

# min median max of the numbers on stdin
stats() {
	sort -n | awk '{ v[NR] = $1 } END {
		if (NR == 0) { print "-"; exit }
		m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
		printf "%d / %d / %d", v[1], m, v[NR] }'
}

# Stop the runner and wait (up to 5 s) until it is gone, so the next query starts a new
# one; a "cold" sample against a runner that is still running would really be warm.
restart_runner() {
	pkill -x baloorunner 2>/dev/null
	n=0
	while pgrep -x baloorunner >/dev/null 2>&1; do
		n=$((n + 1))
		if [ "$n" -gt 50 ]; then
			echo "search-bench: Baloo's runner did not stop, so cold timings would be wrong" >&2
			exit 1
		fi
		sleep 0.1
	done
}

stopped() {
	echo "search-bench: Baloo's runner did not answer on D-Bus during the benchmark" >&2
	exit 1
}

match warmup || { echo "search-bench: Baloo's runner did not answer on D-Bus (is file indexing on?)" >&2; exit 1; }

# An explicit template: macOS's mktemp -d alone ignores TMPDIR.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/search-bench.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

for q in $queries; do
	i=0
	while [ "$i" -lt "$rounds" ]; do
		restart_runner
		# A failed query would time an error, not a search: stop instead.
		t=$(now_ms); match "$q" || stopped
		echo $(($(now_ms) - t)) >>"$tmp/cold"
		t=$(now_ms); match "$q" || stopped
		echo $(($(now_ms) - t)) >>"$tmp/warm"
		i=$((i + 1))
	done
done

echo "Baloo file search, $rounds rounds x $(echo $queries | wc -w | tr -d ' ') queries (ms: min / median / max)"
printf '  cold (runner restarted): %s\n' "$(stats <"$tmp/cold")"
printf '  warm:                    %s\n' "$(stats <"$tmp/warm")"
if command -v balooctl6 >/dev/null 2>&1; then
	# Only these two lines: others (such as "Current file:") can name a file.
	balooctl6 status 2>/dev/null | grep -E '^(Total files indexed|Current size of index)' | sed 's/^/  /'
fi
