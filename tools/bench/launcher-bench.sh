#!/bin/sh
# launcher-bench.sh: how fast the search service answers the launcher with searching inside
# documents on, and how often it shows a document that has what was typed. Writes documents to a
# folder of its own, starts a service of its own (own home folder, own session bus) that reads
# them, then asks it (launcher-bench.py). Your own files, settings and index are left alone.
#
#   sh tools/bench/launcher-bench.sh [documents] [options of launcher-bench.py]   (default 10000)
#
# For Debian, plugged in, with cargo, dbus and python3-dbus. 10,000 documents need about 5 GB
# under $TMPDIR (default /var/tmp) and ten minutes. Give it two slow processors with:
#   systemd-run --user --scope -p AllowedCPUs=0,1 -p CPUQuota=100% -p CPUQuotaPeriodSec=5ms sh ...
# Not part of `make test`.
#
# Author: Kayyleb
# Created: 2026-12-27
# License: GPL-3.0-or-later
set -eu

docs=10000
case ${1:-} in '' | -*) ;; *[!0123456789]*) echo "usage: $0 [documents] [options]" >&2; exit 2 ;; *) docs=$1; shift ;; esac

here=$(cd "$(dirname "$0")/../.." && pwd)
cd "$here/src/vesper-search"
cargo build --release --locked --bin vesper-search --example content-bench >&2
built=${CARGO_TARGET_DIR:-target}/release
bin=$(cd "$built" && pwd)

tmp=$(mktemp -d "${TMPDIR:-/var/tmp}/launcher-bench.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM
mkdir -m 700 "$tmp/home" "$tmp/home/docs" "$tmp/config" "$tmp/config/vesper" "$tmp/state" "$tmp/run"
"$bin/examples/content-bench" "$tmp/home/docs" --docs "$docs" --write
printf 'enabled=true\nhidden=false\nremember_opens=false\ncontent=true\ncontent_max_mb=16384\nroot=%s\n' \
	"$tmp/home/docs" >"$tmp/config/vesper/search.conf"

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_STATE_HOME="$tmp/state" XDG_RUNTIME_DIR="$tmp/run"
# shellcheck disable=SC2016 # expanded by the inner shell
dbus-run-session -- sh -eu -c '
	bin=$1 docs=$2 ask=$3; shift 3
	"$bin/vesper-search" daemon --own-helpers &
	daemon=$!
	trap "kill $daemon; wait $daemon || true" EXIT
	status() { "$bin/vesper-search" ctl status 2>/dev/null; }
	until status | grep -q "^state: current"; do kill -0 "$daemon"; sleep 1; done
	# Known a moment later than the names.
	n=0
	until status | grep -q "^on_ac: true"; do
		n=$((n + 1)); [ "$n" -le 20 ] || { echo "not plugged in, or UPower is not running" >&2; exit 1; }
		sleep 0.5
	done
	"$bin/vesper-search" ctl content now
	until status | grep -q "^content: current" && status | grep -q "^content_docs: $docs\$"; do
		kill -0 "$daemon"; sleep 2
	done
	status | grep "^content_" >&2
	python3 "$ask" "$HOME/docs" "$@"
' sh "$bin" "$docs" "$here/tools/bench/launcher-bench.py" "$@"
