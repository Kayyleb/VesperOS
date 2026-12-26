#!/bin/sh
# image_excludes_test.sh
#
# The app store's pictures of programs that aren't in the image stay out of it
# (config/rootfs/excludes; docs/plans/sources.md says why). Where mksquashfs is installed, it makes
# an image the way live-build does.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

excludes=$PWD/config/rootfs/excludes
for line in 'var/lib/swcatalog/icons/*' 'var/lib/apt/lists/*_dep11_icons-*'; do
	grep -qxF "$line" "$excludes" || { echo "FAIL: config/rootfs/excludes lacks $line" >&2; exit 1; }
done

if command -v mksquashfs >/dev/null 2>&1 && command -v unsquashfs >/dev/null 2>&1; then
	lists=var/lib/apt/lists/deb.debian.org_debian_dists_trixie_main
	mkdir -p "$work/root/var/lib/swcatalog/icons/debian-trixie-main/64x64" "$work/root/var/lib/swcatalog/yaml" \
		"$work/root/var/lib/apt/lists" "$work/root/usr/share/icons"
	for file in var/lib/swcatalog/icons/debian-trixie-main/64x64/x.png "${lists}_dep11_icons-64x64.tar.gz" \
		"${lists}_dep11_Components-amd64.yml.gz" "${lists}_source_Sources" var/lib/swcatalog/yaml/x.yml.gz usr/share/icons/x.png; do
		echo x >"$work/root/$file"
	done
	mksquashfs "$work/root" "$work/image" -no-progress -wildcards -ef "$excludes" -comp xz >/dev/null
	unsquashfs -d '' -ll "$work/image" | sed -n 's/^-.* \/\{0,1\}\([a-z].*\)$/\1/p' | sort >"$work/has"
	printf '%s\n' usr/share/icons/x.png "${lists}_dep11_Components-amd64.yml.gz" "${lists}_source_Sources" \
		var/lib/swcatalog/yaml/x.yml.gz | sort >"$work/want"
	diff "$work/want" "$work/has" >&2 || { echo 'FAIL: the image has other files than it should (want, has)' >&2; exit 1; }
	unsquashfs -d '' -ll "$work/image" | grep -q 'var/lib/swcatalog/icons$' ||
		{ echo 'FAIL: the folder for the pictures must stay' >&2; exit 1; }
else
	echo 'note: squashfs-tools is not installed; only the lines were checked'
fi
echo 'image_excludes_test: ok'
