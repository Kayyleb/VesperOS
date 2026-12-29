#!/bin/sh
# install-pair.sh ISO BESIDE-SHOTS REPLACE-SHOTS: the two install tests on disks that have
# another system, at the same time, which saves ten minutes. In BESIDE-SHOTS go the pictures and
# logs of the installation in room the other system gives up, in REPLACE-SHOTS those of the one in
# the place of a third system. Fails if either fails; both are always waited for.
#
# INSTALL_TEST (default install-test.sh beside this script) is what runs; tests use it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
[ $# = 3 ] || { echo "usage: $0 ISO BESIDE-SHOTS REPLACE-SHOTS" >&2; exit 2; }
test=${INSTALL_TEST:-$(dirname "$0")/install-test.sh}
log=$(mktemp "${TMPDIR:-/tmp}/install-pair.XXXXXX")
trap 'rm -f "$log"' EXIT

sh "$test" --replace "$1" "$3" >"$log" 2>&1 &
replace=$!
code=0
sh "$test" --beside "$1" "$2" || { code=$?; echo "install-pair: beside another system: exit $code" >&2; }
# Its words come after the other's, not mixed with them.
status=0
wait "$replace" || status=$?
echo '--- in the place of an old Linux:'
cat "$log"
[ "$status" = 0 ] || { code=$status; echo "install-pair: in the place of another system: exit $status" >&2; }
exit "$code"
