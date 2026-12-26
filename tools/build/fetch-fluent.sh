#!/bin/sh
# fetch-fluent.sh FILE: downloads the pinned Fluent icon theme source (vinceliuice/
# Fluent-icon-theme, GPL-3.0) to FILE, unless it is there already. It is the .orig archive of
# the vesper-icons-fluent package (tools/build/build-deb.sh, make deb). Debian doesn't package
# Fluent, so Vesper pins one upstream commit and its archive's SHA-256; updating Fluent means
# changing all three lines here, on purpose, and a new version in
# src/vesper-icons-fluent/debian/changelog. Exits non-zero on any mismatch.
#
# Author: Kayyleb
# Created: 2026-12-16
# License: GPL-3.0-or-later
set -eu

# TAG is the release COMMIT is from, and the package's version.
TAG=2026-07-27
COMMIT=c70c2441bcf2ab8bbc267e55635c76d69f659a8b
SHA256=86f2a9b5cb8c0f56c2f8ed00710651d257f6711360360c81e48bca6bea7cfe9f
URL=https://codeload.github.com/vinceliuice/Fluent-icon-theme/tar.gz/$COMMIT

dest=${1:?usage: fetch-fluent.sh FILE}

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
		echo "fetch-fluent: $URL (release $TAG) has SHA-256 $got, expected $SHA256" >&2
		exit 1
	fi
	mv "$part" "$dest"
fi
