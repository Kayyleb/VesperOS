#!/bin/sh
# check-packages.sh
#
# Preflight for the ISO build: simulate installing every package in
# config/package-lists/ on Debian trixie. Fails in about a minute on a missing
# package name or an unresolvable dependency, instead of 30 minutes into lb build.
#
# Runs as root inside a debian:trixie amd64 container (make check-packages does this).
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."

[ "$(id -u)" -eq 0 ] || { echo "run as root inside debian:trixie (make check-packages)" >&2; exit 1; }
. /etc/os-release
[ "${VERSION_CODENAME:-}" = trixie ] || { echo "needs Debian trixie, found ${VERSION_CODENAME:-unknown}" >&2; exit 1; }
[ "$(dpkg --print-architecture)" = amd64 ] || { echo "needs an amd64 container (docker run --platform=linux/amd64)" >&2; exit 1; }

set -- config/package-lists/*.list.chroot
[ -e "$1" ] || { echo "no package lists in config/package-lists/" >&2; exit 1; }
# One awk over the files, so an unreadable list fails the check (set -e) and a
# file without a trailing newline does not run into the next one.
pkgs=$(awk '!/^[[:space:]]*(#|$)/ { for (i = 1; i <= NF; i++) print $i }' "$@")
[ -n "$pkgs" ] || { echo "package lists contain no packages" >&2; exit 1; }

# Same archive areas and suites as auto/config (which enables backports).
sed -i 's/^Components: main$/Components: main contrib non-free-firmware/' /etc/apt/sources.list.d/debian.sources
cat >/etc/apt/sources.list.d/backports.sources <<'SRC'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main contrib non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SRC
apt-get update -qq

# shellcheck disable=SC2086 # one word per package
if apt-get install -s -qq $pkgs >/dev/null; then
	echo "ok: $(echo $pkgs | wc -w | tr -d ' ') packages resolve on trixie"
else
	echo "package check failed; see apt's errors above" >&2
	exit 1
fi
