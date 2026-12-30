#!/bin/sh
# run.sh
#
# Fuzzes vesper-search's readers of documents: files that anybody may have made are opened by them. Each target
# (targets/) runs for SECONDS, all at the same time.
#
#   sh tests/fuzz/run.sh SECONDS [CORPUS [FOUND]]
#
# CORPUS keeps what the fuzzer has learned, for the next run (default: tests/fuzz/corpus). An input that ends in a
# crash, takes 20 seconds or 1 GiB of memory goes to FOUND (default: tests/fuzz/found), with the fuzzer's log, and
# the result is 1. To try such an input again: tests/fuzz/target/*/release/TARGET FILE.
#
# Such an input may show a hole that isn't closed yet, so what is printed says only which reader it was.
#
# Stable Rust is enough: the compiler's own coverage counters are switched on by hand here, which `cargo fuzz`
# does too, and the checks that need a nightly one (AddressSanitizer) say little about code without `unsafe`.
#
# Author: Kayyleb
# Created: 2026-12-30
# License: GPL-3.0-or-later
set -eu

seconds=${1:?how many seconds for each target?}
here=$(cd "$(dirname "$0")" && pwd)
corpus=${2:-$here/corpus}
found=${3:-$here/found}
targets='archive parts page text'

mkdir -p "$corpus" "$found"
corpus=$(cd "$corpus" && pwd)
found=$(cd "$found" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fuzz.XXXXXX")
pids=
# (Those that are done are no longer there to be stopped.)
trap 'kill $pids 2>/dev/null || :; wait; rm -rf "$work"; rmdir "$found" 2>/dev/null || :' EXIT
trap 'exit 1' HUP INT TERM

host=$(rustc -vV | sed -n 's/^host: //p')
# With --target, what runs while building has no counters. Nor may what writes the first inputs.
flags='-Cpasses=sancov-module -Cllvm-args=-sanitizer-coverage-level=4
	-Cllvm-args=-sanitizer-coverage-inline-8bit-counters -Cllvm-args=-sanitizer-coverage-pc-table
	-Cllvm-args=-sanitizer-coverage-trace-compares -Ccodegen-units=1 --cfg=fuzzing'
# Not --locked: this package's lock file also holds vesper-search's version, which each release changes. That
# the libraries are the ones that Vesper ships is checked by tests/shell/fuzz_test.sh.
(cd "$here" && RUSTFLAGS=$(echo $flags) cargo build --release --target "$host" --bins &&
	cargo run --release --example seeds -- "$work/seeds")
bin=$here/target/$host/release

for t in $targets; do
	mkdir -p "$corpus/$t" "$work/$t"
	(
		cd "$work/$t"
		exec "$bin/$t" -max_total_time="$seconds" -timeout=20 -rss_limit_mb=1024 -max_len=131072 \
			-dict="$work/seeds/words.dict" -artifact_prefix="$work/$t/" -print_final_stats=1 \
			"$corpus/$t" "$work/seeds/$t" >log.txt 2>&1 </dev/null
	) &
	pids="$pids $!"
done

bad=0
set -- $pids
for t in $targets; do
	status=0
	wait "$1" || status=$?
	shift
	runs=$(sed -n 's/^stat::number_of_executed_units: *//p' "$work/$t/log.txt")
	if [ "$status" = 0 ] && [ "${runs:-0}" -gt 0 ]; then
		# Only what adds something is kept, or it grows from run to run.
		mkdir "$work/$t/small"
		if "$bin/$t" -merge=1 -timeout=20 "$work/$t/small" "$corpus/$t" >/dev/null 2>&1 </dev/null; then
			rm -rf "${corpus:?}/$t"
			mv "$work/$t/small" "$corpus/$t"
		fi
		echo "$t: $runs inputs, nothing found. Kept: $(find "$corpus/$t" -type f | wc -l | tr -d ' ')"
	else
		bad=1
		mkdir -p "$found/$t"
		find "$work/$t" -maxdepth 1 -type f -exec cp {} "$found/$t/" \;
		if [ -z "$(find "$work/$t" -maxdepth 1 \( -name 'crash-*' -o -name 'timeout-*' -o -name 'oom-*' \))" ]; then
			echo "$t: failed (exit $status) without an input that did it. See $found/$t/log.txt." >&2
			continue
		fi
		echo "$t: SOMETHING WAS FOUND. It is kept in $found/$t. Don't show it to others before it is fixed (SECURITY.md)." >&2
	fi
done
exit $bad
