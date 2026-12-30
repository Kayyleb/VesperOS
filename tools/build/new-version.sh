#!/bin/sh
# new-version.sh PACKAGE "WHAT CHANGED": give one of Vesper's packages its next version, so
# installed systems get the change:
#
#   sh tools/build/new-version.sh vesper-theme "New default wallpapers"
#
# Writes the entry at the top of src/PACKAGE/debian/changelog: 0.1.0-1+deb13 becomes
# 0.1.1-1+deb13. One new version is enough for everything in a pull request. For a bigger step
# (0.2.0), or a change in debian/ alone (0.1.0-2+deb13), edit that line by hand afterwards.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu

die() {
	printf 'new-version: %s\n' "$*" >&2
	exit 1
}

[ $# = 2 ] || { echo 'usage: new-version.sh PACKAGE "WHAT CHANGED"' >&2; exit 2; }
package=$1
cd "$(dirname "$0")/../.."
changelog=src/$package/debian/changelog
[ -n "$package" ] && [ -f "$changelog" ] || die "there is no package named '$package'"
case $package in
vesper-search) die "vesper-search's version is also in Cargo.toml and Cargo.lock: change all three by hand" ;;
calamares) die "calamares has the version of Debian's package that tools/build/fetch-calamares.sh pins: change both by hand" ;;
vesper-llama) die "vesper-llama has the version of llama.cpp that tools/build/fetch-llama.sh pins: change both by hand" ;;
vesper-icons-fluent) die "vesper-icons-fluent has the version of the Fluent release in tools/build/fetch-fluent.sh: change both by hand" ;;
esac
text=$(printf '%s' "$2" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//')
[ -n "$text" ] || die 'say in a few words what changed'

old=$(sed -n "1s/^$package (\(.*\)) .*/\1/p" "$changelog")
new=$(printf '%s\n' "$old" | awk -F '[.-]' '/^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\+deb13$/ { print $1 "." $2 "." $3 + 1 "-1+deb13" }')
[ -n "$new" ] || die "$changelog starts with version '$old', which this script can't count on from"

work=$(mktemp)
trap 'rm -f "$work"' EXIT
{
	printf '%s (%s) trixie; urgency=medium\n\n' "$package" "$new"
	printf '%s\n' "$text" | fold -s -w 74 | sed -e 's/ *$//' -e '1s/^/  * /' -e '2,$s/^/    /'
	printf '\n -- Vesper <vesper@example.invalid>  %s\n\n' "$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
	cat "$changelog"
} >"$work"
cat "$work" >"$changelog"
echo "$package is now version $new. Commit $changelog with your change."
