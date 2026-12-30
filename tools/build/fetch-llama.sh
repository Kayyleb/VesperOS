#!/bin/sh
# fetch-llama.sh FILE: downloads the source of llama.cpp (MIT), which runs AI models, as Debian has it,
# to FILE, unless it is there already. It is the .orig archive of our package vesper-llama
# (src/vesper-llama, tools/build/build-deb.sh, make deb). Debian 13 has no llama.cpp, only the ggml that it
# uses, in the backports, and this is the newest version that works with that one. "+dfsg" is
# Debian's: ggml, models and prebuilt web pages are taken out. A newer one means changing TAG, SHA256
# (from Debian's .dsc) and the date in URL, and a new version in src/vesper-llama/debian/changelog.
# Exits non-zero on any mismatch.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

# TAG is the release, and the package's version.
TAG=1.1.0
SHA256=87cb77fd756841d039532370ff466dba10261c6968fccc00f2a8f037ee42c90e
# Debian's mirrors only keep the newest version.
URL=https://snapshot.debian.org/archive/debian/20261128T143449Z/pool/main/l/llama.cpp/llama.cpp_$TAG+dfsg.orig.tar.xz

dest=${1:?usage: fetch-llama.sh FILE}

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
		echo "fetch-llama: $URL has SHA-256 $got, expected $SHA256" >&2
		exit 1
	fi
	mv "$part" "$dest"
fi
