#!/bin/sh
# content-bench.sh: measure the content index (search inside documents, step 1a of
# docs/plans/content-search.md) on a generated corpus, without and with FTS5's
# prefix='3' index. Prints Markdown: index size per MiB of text, query times, snippet
# times. Nothing is read from your files; the corpus is generated.
#
#   sh tools/bench/content-bench.sh [documents]      (default 10000)
#
# Needs cargo, about 10 GB free under $TMPDIR (default /tmp; on a tmpfs /tmp, point
# TMPDIR at a disk) and, for 10,000 documents, tens of minutes. Run it on the target
# OS: the numbers depend on its SQLite. Not part of `make test`.
#
# Author: Kayyleb
# Created: 2026-12-21
# License: GPL-3.0-or-later
set -eu

docs=${1:-10000}
case $docs in '' | *[!0123456789]*) echo "usage: $0 [documents]" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")/../.." && pwd)
cd "$here/src/vesper-search"
cargo build --release --locked --example content-bench >&2
bench=$here/src/vesper-search/target/release/examples/content-bench

# An explicit template: macOS's mktemp -d alone ignores TMPDIR.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/content-bench.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM
mkdir -m 700 "$tmp/none" "$tmp/prefix3"

"$bench" "$tmp/none" --docs "$docs"
"$bench" "$tmp/prefix3" --docs "$docs" --prefix 3
