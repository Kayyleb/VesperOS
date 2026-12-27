#!/bin/sh
# stage-debs.sh FOLDER: puts Vesper's own packages where the image build installs them from,
# config/packages.chroot. Exactly one .deb for each src/PACKAGE/debian, in the version its
# changelog says, taken from FOLDER: a missing or older one stops the build, so an image never
# ships another package than the checkout's. `make iso` runs it. FOLDER may be
# config/packages.chroot itself (the packages of the last build again): all are found and
# copied before the old ones there go.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu

die() {
	printf 'stage-debs: %s\n' "$*" >&2
	exit 1
}

[ $# = 1 ] || { echo "usage: stage-debs.sh FOLDER" >&2; exit 2; }
from=$(cd "$1" && pwd)
cd "$(dirname "$0")/../.."
new=$(mktemp -d)
trap 'rm -rf "$new"' 0
trap 'exit 1' HUP INT TERM
# Older builds put the icon archive and the wallpapers here; leftovers would go into the image.
rm -f config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz \
	config/includes.chroot/usr/src/vesper/fluent-icon-theme.sha256
rm -rf config/includes.chroot/usr/src/vesper/wallpapers
for changelog in src/*/debian/changelog; do
	package=${changelog#src/}
	package=${package%%/*}
	version=$(sed -n "1s/^$package (\(.*\)) .*/\1/p" "$changelog")
	set --
	for deb in "$from/${package}_${version}_amd64.deb" "$from/${package}_${version}_all.deb"; do
		if [ -f "$deb" ]; then set -- "$@" "$deb"; fi
	done
	[ $# = 1 ] || die "$from has $# .debs of $package $version, not one (make deb builds it)"
	cp "$1" "$new/"
	echo "stage-debs: ${1##*/}"
done
mkdir -p config/packages.chroot
rm -f config/packages.chroot/vesper-*.deb config/packages.chroot/calamares_*.deb
cp "$new"/*.deb config/packages.chroot/
