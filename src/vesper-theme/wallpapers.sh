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
echo "wallpapers: $(ls -d "$all"/Vesper* | wc -l | tr -d ' ') to choose from, behind the login screen: $dark"
