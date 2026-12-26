#!/bin/sh
# check-build-id.sh
#
# Check that the booted image says which commit it was built from, from the guest's boot report
# (/usr/lib/vesper/boot-profile, which the CI boot test saves as boot-shots/boot-profile.txt):
# its image section holds os-release's BUILD_ID and image.json, once each.
# Usage: check-build-id.sh REPORT COMMIT
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu

[ "$#" -eq 2 ] || { echo 'usage: check-build-id.sh REPORT COMMIT' >&2; exit 2; }
[ -f "$1" ] || { echo "check-build-id: no report at $1" >&2; exit 1; }

# The report came over a UART, with carriage returns.
image=$(tr -d '\r' <"$1" | awk '$0 == "== image" { inside = 1; next } /^== / { inside = 0 } inside')
fail() {
	printf 'check-build-id: %s\nthe image says:\n%s\n' "$1" "$image" >&2
	exit 1
}
short=$(printf '%s' "$2" | cut -c1-12)
[ "${#2}" -eq 40 ] || fail "not a full commit: $2"
[ "$(printf '%s\n' "$image" | grep -c '^BUILD_ID=')" -eq 1 ] || fail 'os-release must have one BUILD_ID'
id=$(printf '%s\n' "$image" | sed -n 's/^BUILD_ID="\(.*\)"$/\1/p')
printf '%s\n' "$id" | grep -Eqx "[0-9][0-9A-Za-z.~+]*-[0-9]{8}-g$short" ||
	fail "os-release has no BUILD_ID for $short (or the checkout had changes)"
printf '%s\n' "$image" | grep -v '^BUILD_ID=' | python3 -I -c '
import json, sys

def once(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("a key is there twice")
    return dict(pairs)

try:
    image = json.loads(sys.stdin.read(), object_pairs_hook=once)
except ValueError as error:
    sys.exit(f"check-build-id: image.json: {error}")
sys.exit(not (isinstance(image, dict) and [image.get("build_id"), image.get("commit")] == sys.argv[1:]))
' "$id" "$2" || fail "image.json does not match os-release and commit $2"
echo "check-build-id: $id"
