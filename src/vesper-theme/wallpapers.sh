#!/bin/sh
# wallpapers.sh SHARE PICTURES: finish the wallpapers in SHARE, the package's usr/share, and
# point the login screen at the default one. debian/rules runs it.
#
# 1. The generated "Vesper" wallpaper (the moon and ridges, tools/gen/wallpaper.py) is drawn
#    from its WxH.svg files as WxH.png, and the SVGs go (Plasma's picker would list them too).
# 2. The wallpapers in PICTURES come in (tools/default-wallpapers.py made them from
#    default-wallpapers/). A "Vesper" among them becomes the default, and the generated one
#    moves to "VesperMoon".
# 3. The login theme's login-background links to the default's biggest dark picture.
# 4. The start screen (contents/splash in the global themes) shows the default in the shape
#    Plasma chooses for the desktop. vesper/start-screen links to the nearest picture for wide
#    (16:9) and for higher (16:10) screens, dark and light.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu

fail() {
	echo "wallpapers: $*" >&2
	exit 1
}

[ $# = 2 ] && [ -d "$1" ] && [ -d "$2" ] || fail 'usage: wallpapers.sh SHARE PICTURES'
all=$1/wallpapers
login=$1/sddm/themes/vesper/login-background
start=$1/vesper/start-screen
new=$2

# 1. The generated wallpaper.
dir=$all/Vesper/contents
for svg in "$dir"/images/*.svg "$dir"/images_dark/*.svg; do
	[ -e "$svg" ] || continue
	png=${svg%.svg}.png
	rsvg-convert -o "$png.tmp" "$svg"
	mv "$png.tmp" "$png"
	rm "$svg"
done
# Every PNG must be non-empty, and light and dark must have the same set of sizes.
for folder in images images_dark; do
	set -- "$dir/$folder"/*.png
	[ -e "$1" ] || fail "no PNGs in $dir/$folder"
	for png in "$@"; do
		[ -s "$png" ] || fail "empty $png"
	done
done
for pair in "images images_dark" "images_dark images"; do
	for png in "$dir/${pair% *}"/*.png; do
		[ -e "$dir/${pair#* }/${png##*/}" ] ||
			fail "images and images_dark have different sizes (${png##*/})"
	done
done

# 2. The pictures of default-wallpapers/.
if [ -d "$new/Vesper" ]; then
	mv "$all/Vesper" "$all/VesperMoon"
	sed -e 's/"Id": "Vesper"/"Id": "VesperMoon"/' -e 's/"Name": "Vesper"/"Name": "Vesper Moon"/' \
		"$all/VesperMoon/metadata.json" >"$all/VesperMoon/metadata.json.new"
	mv "$all/VesperMoon/metadata.json.new" "$all/VesperMoon/metadata.json"
	grep -q '"Id": "VesperMoon"' "$all/VesperMoon/metadata.json" || fail 'the generated wallpaper kept its old id'
	grep -q '"Name": "Vesper Moon"' "$all/VesperMoon/metadata.json" || fail 'the generated wallpaper kept its old name'
fi
for wallpaper in "$new"/*/; do
	[ -d "$wallpaper" ] || continue
	name=$(basename "$wallpaper")
	[ ! -e "$all/$name" ] || fail "there is a wallpaper named $name already"
	mv "$wallpaper" "$all/$name"
done

# 3. The login screen: the biggest dark picture (the generated ones come in several sizes).
dark=$(for file in "$all"/Vesper/contents/images_dark/*; do
	basename "$file"
done | sort -t x -k 1,1n | tail -n 1)
[ -n "$dark" ] && [ -s "$all/Vesper/contents/images_dark/$dark" ] || fail 'the default has no dark picture'
[ -d "$(dirname "$login")" ] || fail "no $(dirname "$login")"
ln -sfn "../../../wallpapers/Vesper/contents/images_dark/$dark" "$login"
[ -s "$login" ] || fail "$login leads nowhere"

# 4. The start screen. Of the pictures whose shape is nearest, the biggest.
mkdir -p "$start"
for mode in dark light; do
	case $mode in dark) folder=images_dark ;; *) folder=images ;; esac
	for shape in 16x9 16x10; do
		best=$(for file in "$all/Vesper/contents/$folder"/*; do
			basename "$file"
		done | awk -v shape="$shape" '
			BEGIN { split(shape, s, "x"); wanted = s[1] / s[2] }
			match($0, /^[0-9]+x[0-9]+[.]/) {
				split(substr($0, 1, RLENGTH - 1), p, "x")
				off = p[1] / p[2] - wanted
				if (off < 0) off = -off
				# Whole thousandths, so that rounding decides nothing.
				off = int(off * 1000 + 0.5)
				if (best == "" || off < least || (off == least && p[1] + 0 > width)) {
					best = $0; least = off; width = p[1] + 0
				}
			}
			END { print best }')
		[ -n "$best" ] || fail "the default has no picture for the start screen in $folder"
		ln -sfn "../../wallpapers/Vesper/contents/$folder/$best" "$start/$mode-$shape"
		[ -s "$start/$mode-$shape" ] || fail "$start/$mode-$shape leads nowhere"
	done
done
echo "wallpapers: $(ls -d "$all"/Vesper* | wc -l | tr -d ' ') to choose from, behind the login screen: $dark"
