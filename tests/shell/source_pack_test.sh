#!/bin/sh
# source_pack_test.sh
#
# tools/build/source-bundle.py pack: the source of a small made-up image, from servers on this
# computer that stand in for Debian's, becomes one tar file; the same one each time; and with one
# file missing, changed or too much there is none (tests/fixtures/source_pack/cases.py). Writes
# only to a temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
python3 -B tests/fixtures/source_pack/cases.py "$work"
echo 'source_pack_test: ok'
