#!/bin/sh
# build-deb.sh [--vendor-only] OUTDIR: build vesper-search and package it as a .deb in
# OUTDIR (default: .). Runs in a Debian 13 container (make deb); needs cargo, rustc,
# libsqlite3-dev, libdbus-1-dev, pkg-config and dpkg-dev.
#
# The crates are vendored into OUTDIR/vendor from Cargo.lock (checksums checked) unless
# already there; --vendor-only stops after that, so the build itself can run with the
# network off (make deb does). The build is --frozen --offline: exactly the pinned
# sources, nothing fetched. VESPER_COMMIT, if set, is noted in the package.
set -eu

vendor_only=false
if [ "${1:-}" = --vendor-only ]; then
	vendor_only=true
	shift
fi
out=${1:-.}
root=$(cd "$(dirname "$0")/.." && pwd)
crate=$root/src/vesper-search
mkdir -p "$out"
out=$(cd "$out" && pwd)

version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -n 1)
[ -n "$version" ] || { echo "build-deb: no version in Cargo.toml" >&2; exit 1; }
# Vendored again whenever Cargo.lock changes (a copy of it marks what is there).
vendor=$out/vendor
if ! cmp -s "$crate/Cargo.lock" "$vendor/.Cargo.lock" 2>/dev/null; then
	rm -rf "$vendor" "$vendor.tmp"
	cargo vendor --locked --versioned-dirs --manifest-path "$crate/Cargo.toml" "$vendor.tmp" >/dev/null
	cp "$crate/Cargo.lock" "$vendor.tmp/.Cargo.lock"
	mv "$vendor.tmp" "$vendor"
fi
$vendor_only && exit 0

arch=$(dpkg --print-architecture)
# Cargo reads the vendored crates in place of crates.io.
set -- --frozen --offline --manifest-path "$crate/Cargo.toml" \
	--config "source.crates-io.replace-with='vendored'" \
	--config "source.vendored.directory='$vendor'"
cargo build --release "$@"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/DEBIAN" "$stage/usr/bin" "$stage/usr/share/doc/vesper-search"
install -m 0755 "${CARGO_TARGET_DIR:-$crate/target}/release/vesper-search" "$stage/usr/bin/vesper-search"
# The KRunner runner, off by default until the launcher switches to it (M3 step 3).
mkdir -p "$stage/usr/share/krunner/dbusplugins"
install -m 0644 "$crate/data/vesper-search.desktop" "$stage/usr/share/krunner/dbusplugins/vesper-search.desktop"
# The user service (enabled for all users by an image hook) and its D-Bus activation.
mkdir -p "$stage/usr/lib/systemd/user" "$stage/usr/share/dbus-1/services"
install -m 0644 "$crate/data/vesper-search.service" "$stage/usr/lib/systemd/user/vesper-search.service"
install -m 0644 "$crate/data/org.vesper.Search.service" "$stage/usr/share/dbus-1/services/org.vesper.Search.service"

# Library dependencies from the binary itself (libc6, libsqlite3-0).
mkdir -p "$stage/debian"
printf 'Source: vesper-search\n\nPackage: vesper-search\nArchitecture: any\n' >"$stage/debian/control"
depends=$(cd "$stage" && dpkg-shlibdeps -O usr/bin/vesper-search | sed -n 's/^shlibs:Depends=//p')
rm -rf "$stage/debian"
[ -n "$depends" ] || { echo "build-deb: dpkg-shlibdeps found no dependencies" >&2; exit 1; }
# dpkg-shlibdeps sees C symbols only. The index needs FTS5's secure-delete, which
# SQLite has from 3.42 (trixie: 3.46), so say so.
depends="$depends, libsqlite3-0 (>= 3.42.0)"
# Opening a result runs kde-open (over D-Bus, so dpkg-shlibdeps can't see it).
depends="$depends, kde-cli-tools"

cat >"$stage/DEBIAN/control" <<CONTROL
Package: vesper-search
Version: $version
Architecture: $arch
Maintainer: Vesper <vesper@example.invalid>
Depends: $depends
Section: utils
Priority: optional
Description: Vesper's file-name index
 Indexes file and folder names in the user's home folder for the Vesper launcher.
 Names and paths only, never file contents; nothing leaves the computer.
CONTROL
# The commit it is built from, which the image's must be too (tools/source-bundle.py list).
[ -z "${VESPER_COMMIT:-}" ] || printf 'Vesper-Commit: %s\n' "$VESPER_COMMIT" >>"$stage/DEBIAN/control"
printf 'vesper-search %s, part of Vesper.\n' "$version" >"$stage/usr/share/doc/vesper-search/README"

# vesper-search's own license, then notices of the crates built into the binary (normal
# dependencies for this machine's target), with each crate's own license files.
target=$(rustc -vV | sed -n 's/^host: //p')
copyright=$stage/usr/share/doc/vesper-search/copyright
{
	echo "vesper-search is part of Vesper, Copyright (C) 2026 Kayyleb and Vesper contributors."
	echo "License: GPL-3.0-or-later, with no warranty. Debian systems carry the full text in"
	echo "/usr/share/common-licenses/GPL-3. Source: https://github.com/Kayyleb/VesperOS"
	echo
	echo "It includes the Rust standard library, Copyright (c) The Rust Project Contributors,"
	echo "used here under the Apache License 2.0 (/usr/share/common-licenses/Apache-2.0)."
	echo
	echo "It includes these Rust crates, under their own licenses:"
	echo
	cargo tree "$@" --target "$target" -e normal --prefix none --format '{p}|{l}' |
		sed 's/ (\*)$//' | sort -u | while IFS='|' read -r pkg license; do
		name=${pkg%% *}
		ver=${pkg#* v}
		ver=${ver%% *}
		[ "$name" = vesper-search ] && continue
		echo "== $name $ver ($license)"
		found=false
		for f in "$vendor/$name-$ver"/LICENSE* "$vendor/$name-$ver"/LICENCE* \
			"$vendor/$name-$ver"/COPYING* "$vendor/$name-$ver"/NOTICE*; do
			[ -f "$f" ] || continue
			found=true
			echo
			echo "-- ${f##*/}"
			cat "$f"
		done
		$found || echo "(no license file in the crate; its license is $license)"
		echo
	done
} >"$copyright"
grep -q '^== rusqlite ' "$copyright" || { echo "build-deb: no crate notices written" >&2; exit 1; }

deb=$out/vesper-search_${version}_$arch.deb
dpkg-deb --root-owner-group --build "$stage" "$deb" >/dev/null
echo "$deb"
