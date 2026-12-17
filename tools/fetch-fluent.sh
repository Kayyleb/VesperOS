#!/bin/sh
# fetch-fluent.sh: puts the pinned Fluent icon theme source (vinceliuice/Fluent-icon-theme,
# GPL-3.0) where the 0155-icons hook installs it from. `make iso` runs it on the build host,
# before the image build. Debian doesn't package Fluent, so Vesper pins one upstream commit
# and its archive's SHA-256; updating Fluent means changing both here, on purpose.
#
#   sh tools/fetch-fluent.sh [destination]   (default: the includes.chroot path below)
#
# Downloads only when the file is missing or doesn't match; exits non-zero on any mismatch.
set -eu

# Release tag 2026-07-27.
COMMIT=c70c2441bcf2ab8bbc267e55635c76d69f659a8b
SHA256=86f2a9b5cb8c0f56c2f8ed00710651d257f6711360360c81e48bca6bea7cfe9f
URL=https://codeload.github.com/vinceliuice/Fluent-icon-theme/tar.gz/$COMMIT

dest=${1:-config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz}

sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

dir=$(dirname "$dest")
if [ ! -f "$dest" ] || [ "$(sha256 "$dest")" != "$SHA256" ]; then
	mkdir -p "$dir"
	part="$dest.part"
	curl -fsSL --retry 3 -o "$part" "$URL"
	got=$(sha256 "$part")
	if [ "$got" != "$SHA256" ]; then
		rm -f "$part"
		echo "fetch-fluent: $URL has SHA-256 $got, expected $SHA256" >&2
		exit 1
	fi
	mv "$part" "$dest"
fi
# The hook checks the archive again inside the image against this file. Written every
# time, also for a cached archive, so a run cut short before it can't break later builds.
printf '%s\n' "$SHA256" >"$dir/fluent-icon-theme.sha256.part"
mv "$dir/fluent-icon-theme.sha256.part" "$dir/fluent-icon-theme.sha256"
