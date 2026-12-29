#!/bin/sh
# fetch-calamares.sh FILE: downloads the source of Calamares, the installer (GPL-3.0-or-later), as
# Debian has it, to FILE, unless it is there already. It is the .orig archive of Vesper's
# calamares package (src/calamares, tools/build/build-deb.sh, make deb): Debian's own package
# with a few patches. A newer one means changing TAG and SHA256 here (the latter from Debian's
# .dsc), looking at what changed in Debian's debian/ folder, and a new version in
# src/calamares/debian/changelog. Exits non-zero on any mismatch.
#
# Author: Kayyleb
# Created: 2026-12-25
# License: GPL-3.0-or-later
set -eu

# TAG is the release, and the package's version.
TAG=3.3.14
SHA256=fa158d679bb9384beaf4a2f821be6da63500b13631ad14acec9bb446565dad4a
URL=https://deb.debian.org/debian/pool/main/c/calamares/calamares_$TAG.orig.tar.gz

dest=${1:?usage: fetch-calamares.sh FILE}

sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

if [ ! -f "$dest" ] || [ "$(sha256 "$dest")" != "$SHA256" ]; then
	mkdir -p "$(dirname "$dest")"
	part="$dest.part"
	curl -fsSL --retry 3 -o "$part" "$URL"
	got=$(sha256 "$part")
	if [ "$got" != "$SHA256" ]; then
		rm -f "$part"
		echo "fetch-calamares: $URL has SHA-256 $got, expected $SHA256" >&2
		exit 1
	fi
	mv "$part" "$dest"
fi
