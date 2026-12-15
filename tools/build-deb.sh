#!/bin/sh
# build-deb.sh: build vesper-search and package it as a .deb in OUTDIR (default: .).
# Runs in a Debian 13 container (make deb) or in CI; needs cargo, rustc,
# libsqlite3-dev, pkg-config and dpkg-dev. Uses Cargo.lock as committed (--locked).
set -eu

out=${1:-.}
root=$(cd "$(dirname "$0")/.." && pwd)
crate=$root/src/vesper-search
mkdir -p "$out"
out=$(cd "$out" && pwd)

version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -n 1)
[ -n "$version" ] || { echo "build-deb: no version in Cargo.toml" >&2; exit 1; }
arch=$(dpkg --print-architecture)

cargo build --release --locked --manifest-path "$crate/Cargo.toml"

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
printf 'vesper-search %s, part of Vesper.\n' "$version" >"$stage/usr/share/doc/vesper-search/README"

deb=$out/vesper-search_${version}_$arch.deb
dpkg-deb --root-owner-group --build "$stage" "$deb" >/dev/null
echo "$deb"
