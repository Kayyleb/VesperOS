#!/bin/sh
# Check that the booted image says which commit it was built from, from the guest's boot report
# (/usr/lib/vesper/boot-profile, which the CI boot test saves as boot-shots/boot-profile.txt).
# Usage: check-build-id.sh REPORT COMMIT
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
printf '%s\n' "$image" | grep -Eq "^BUILD_ID=\"[0-9][0-9A-Za-z.~+]*-[0-9]{8}-g$short\"\$" ||
	fail "os-release has no BUILD_ID for $short (or the checkout had changes)"
id=$(printf '%s\n' "$image" | sed -n 's/^BUILD_ID="\(.*\)"$/\1/p')
printf '%s\n' "$image" | grep -qF "\"build_id\": \"$id\", \"commit\": \"$2\"" ||
	fail "image.json does not match os-release and commit $2"
echo "check-build-id: $id"
