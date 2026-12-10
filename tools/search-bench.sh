#!/bin/sh
# search-bench.sh: time Vesper's file search (Baloo's KRunner runner, the one the launcher
# uses) on this computer, cold and warm. Run it in a Vesper session as the user whose
# files are indexed:   sh tools/search-bench.sh [rounds]
#
# Prints timings only (minimum, median, maximum in ms), never file names or the results,
# so the output can be shared. "Cold" restarts the runner process before each query;
# "warm" repeats the query with the runner running. Queries shorter than 3 characters
# are not sent to Baloo by KRunner, so the list starts at 3.
set -u

rounds=${1:-5}
case $rounds in '' | *[!0123456789]*) echo "usage: $0 [rounds]" >&2; exit 2 ;; esac
[ "$rounds" -ge 1 ] || { echo "usage: $0 [rounds]" >&2; exit 2; }

command -v gdbus >/dev/null 2>&1 || { echo "search-bench: needs gdbus (libglib2.0-bin)" >&2; exit 1; }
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

match warmup || { echo "search-bench: Baloo's runner did not answer on D-Bus (is file indexing on?)" >&2; exit 1; }

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT INT TERM

for q in $queries; do
	i=0
	while [ "$i" -lt "$rounds" ]; do
		pkill -x baloorunner 2>/dev/null
		sleep 1
		t=$(now_ms); match "$q"; echo $(($(now_ms) - t)) >>"$tmp/cold"
		t=$(now_ms); match "$q"; echo $(($(now_ms) - t)) >>"$tmp/warm"
		i=$((i + 1))
	done
done

echo "Baloo file search, $rounds rounds x $(echo $queries | wc -w | tr -d ' ') queries (ms: min / median / max)"
printf '  cold (runner restarted): %s\n' "$(stats <"$tmp/cold")"
printf '  warm:                    %s\n' "$(stats <"$tmp/warm")"
if command -v balooctl6 >/dev/null 2>&1; then
	balooctl6 status 2>/dev/null | grep -iE 'indexed|total' | sed 's/^/  /'
fi
