#!/bin/sh
# Vesper's default KWin window rules (/etc/xdg/kwinrulesrc): the rule list is consistent,
# and the Vesper Settings rule matches the window its desktop file claims and names a
# desktop file that ships.
set -eu

cd "$(dirname "$0")/.."
export LC_ALL=C

inc=config/includes.chroot
rules=$inc/etc/xdg/kwinrulesrc
desktop=$inc/usr/share/applications/vesper-settings.desktop

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# value FILE GROUP KEY: the key's value in [GROUP]; fails unless the key is there once.
value() {
    out=$(awk -v group="[$2]" -v key="$3" '
        /^\[/ { in_group = ($0 == group); next }
        in_group && index($0, key "=") == 1 { print substr($0, length(key) + 2); n++ }
        END { if (n != 1) exit 1 }' "$1") ||
        fail "$1: expected exactly one $3= in [$2]"
    printf '%s\n' "$out"
}

[ -f "$rules" ] || fail "missing $rules"
[ -f "$desktop" ] || fail "missing $desktop"

# Every rule listed in [General] has a group, and count says how many there are.
names=$(value "$rules" General rules | tr ',' '\n')
count=$(value "$rules" General count)
[ "$count" = "$(printf '%s\n' "$names" | grep -c .)" ] ||
    fail "[General] count=$count does not match rules=$(value "$rules" General rules)"
for name in $names; do
    grep -Fxq "[$name]" "$rules" || fail "rule $name is listed but has no [$name] group"
done
printf '%s\n' "$names" | grep -Fxq vesper-settings || fail 'vesper-settings is not in rules='
echo 'PASS: rule list and groups agree'

# The rule matches exactly the window class the desktop file names, on the class alone.
class=$(value "$desktop" 'Desktop Entry' StartupWMClass)
[ "$(value "$rules" vesper-settings wmclass)" = "$class" ] ||
    fail "wmclass must equal the desktop file's StartupWMClass ($class)"
[ "$(value "$rules" vesper-settings wmclassmatch)" = 1 ] || fail 'wmclassmatch must be 1 (exact)'
[ "$(value "$rules" vesper-settings wmclasscomplete)" = false ] ||
    fail 'wmclasscomplete must be false (the Wayland app id is the class)'
echo 'PASS: the rule matches the window vesper-settings.desktop claims'

# It forces a desktop file that ships (KWin takes the icon from it).
file=$(value "$rules" vesper-settings desktopfile)
[ -f "$inc/usr/share/applications/$file.desktop" ] ||
    fail "desktopfile=$file names no desktop file in $inc/usr/share/applications"
[ "$file" = vesper-settings ] || fail "desktopfile must be vesper-settings, not $file"
[ "$(value "$rules" vesper-settings desktopfilerule)" = 2 ] || fail 'desktopfilerule must be 2 (force)'
echo 'PASS: the rule forces vesper-settings.desktop'
