#!/bin/sh
# Preflight for the ISO build: simulate installing every package in
# config/package-lists/ on Debian trixie. Fails in about a minute on a missing
# package name or an unresolvable dependency, instead of 30 minutes into lb build.
#
# Runs as root inside a debian:trixie container (make check-packages does this).
set -eu
cd "$(dirname "$0")/.."

[ "$(id -u)" -eq 0 ] || { echo "run as root inside debian:trixie (make check-packages)" >&2; exit 1; }
. /etc/os-release
[ "${VERSION_CODENAME:-}" = trixie ] || { echo "needs Debian trixie, found ${VERSION_CODENAME:-unknown}" >&2; exit 1; }

# Same archive areas as auto/config.
sed -i 's/^Components: main$/Components: main contrib non-free-firmware/' /etc/apt/sources.list.d/debian.sources
apt-get update -qq

pkgs=$(grep -hvE '^[[:space:]]*(#|$)' config/package-lists/*.list.chroot | tr '\n' ' ')
# shellcheck disable=SC2086 # one word per package
if apt-get install -s -qq $pkgs >/dev/null; then
	echo "ok: $(echo $pkgs | wc -w | tr -d ' ') packages resolve on trixie"
else
	echo "package check failed; see apt's errors above" >&2
	exit 1
fi
