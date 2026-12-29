#!/bin/sh
# pictures.sh THEME: draw the SVGs in THEME, the package's Plymouth theme, as PNGs in each size
# vesper.script asks for, and take the SVGs away. debian/rules runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

fail() {
	echo "pictures: $*" >&2
	exit 1
}

[ $# = 1 ] && [ -f "$1/vesper.script" ] || fail 'usage: pictures.sh THEME'
sizes=$(sed -n 's/.*size = \([0-9.]*\);$/\1/p' "$1/vesper.script")
[ -n "$sizes" ] || fail 'vesper.script names no sizes'
for name in $(sed -n 's/.*picture("\([a-z]*\)").*/\1/p' "$1/vesper.script" | sort -u); do
	[ -f "$1/$name.svg" ] || fail "vesper.script asks for $name, but there is no $name.svg"
	for size in $sizes; do
		rsvg-convert -z "$size" -o "$1/$name-$size.png" "$1/$name.svg"
		[ -s "$1/$name-$size.png" ] || fail "empty $name-$size.png"
	done
	rm "$1/$name.svg"
done
[ -z "$(find "$1" -name '*.svg')" ] || fail "vesper.script doesn't use $(find "$1" -name '*.svg')"
