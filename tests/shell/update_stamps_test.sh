#!/bin/sh
# update_stamps_test.sh
#
# 0990-update-stamps: the image ships /etc/.updated and /var/.updated newer than /usr,
# so systemd's ConditionNeedsUpdate= units (ldconfig.service) skip on a live boot.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/config/hooks/live/0990-update-stamps.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[ -x "$hook" ] || fail "$hook is not executable"
# The last hook, so no other hook changes /usr after the stamps.
last=$(ls config/hooks/live | sort | tail -n 1)
[ "$last" = 0990-update-stamps.hook.chroot ] || fail "the stamps hook must run last, not before $last"

root=$work/root
mkdir -p "$root/usr" "$root/etc" "$root/var"
touch -t 202001010000 "$root/usr"
VESPER_ROOT=$root sh "$hook" || fail 'hook failed'
for dir in etc var; do
    [ -s "$root/$dir/.updated" ] || fail "no /$dir/.updated"
    [ -z "$(find "$root/usr" -prune -newer "$root/$dir/.updated")" ] || fail "/usr is newer than /$dir/.updated"
    [ -n "$(find "$root/$dir/.updated" -newer "$root/usr")" ] || fail "/$dir/.updated is not newer than /usr"
done
cp "$root/etc/.updated" "$work/first"
VESPER_ROOT=$root sh "$hook" || fail 'second run failed'
cmp -s "$work/first" "$root/etc/.updated" || fail 'second run changed the stamp contents'
echo 'PASS: stamps newer than /usr in /etc and /var; a second run is the same'

# /usr changed after the stamps could be written (a clock in the future): fail the build.
root=$work/future
mkdir -p "$root/usr" "$root/etc" "$root/var"
touch -t 203801010000 "$root/usr"
if VESPER_ROOT=$root sh "$hook" 2>"$work/stderr"; then fail 'accepted a /usr newer than the stamps'; fi
grep -Fq 'update-stamps: /usr is newer than /etc/.updated' "$work/stderr" || fail 'no message for a newer /usr'
echo 'PASS: fails the build when /usr would still count as updated'
