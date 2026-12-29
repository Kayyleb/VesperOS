#!/bin/sh
# calamares.sh FOLDER: compare the installer's package in FOLDER with Debian's, which it is but
# for a few patches, install it over Debian's and start the program. As root in a throwaway trixie
# container; CI's deb job runs it. That align-alongside.patch does what it should shows in the
# install test (tests/boot/install-test.sh --beside).
#
# Author: Kayyleb
# Created: 2026-12-25
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/calamares_*.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
apt-get update -qq

# Debian's next version must not go unnoticed: it can close a security hole.
version=$(dpkg-deb -f "$deb" Version)
theirs=$(apt-cache policy calamares | awk '$1 == "Candidate:" { print $2 }')
# 3.3.14-1+deb13 and 3.3.14-1+deb13p1 are both based on Debian's 3.3.14-1.
[ "${version%+deb13*}" = "$theirs" ] ||
	fail "Debian has calamares $theirs, and this is $version: base src/calamares on Debian's (tools/build/fetch-calamares.sh)"
# Ours wins over that one, and Debian's next security update wins over ours.
dpkg --compare-versions "$version" gt "$theirs" && dpkg --compare-versions "$version" lt "$theirs+deb13u1" ||
	fail "$version must be above Debian's $theirs and below its next, $theirs+deb13u1"
(cd "$work" && apt-get download -qq "calamares=$theirs" 2>/dev/null)
old=$(ls "$work"/calamares_*.deb)

list() { dpkg-deb --fsys-tarfile "$1" | tar -tv | awk '{ print $1, $2, $6, $7, $8 }' | LC_ALL=C sort; }
list "$old" >"$work/theirs"
list "$deb" >"$work/ours"
diff "$work/theirs" "$work/ours" || fail "other files than in Debian's package"
for part in conffiles preinst postinst prerm postrm triggers; do
	# But for comments, where debhelper leaves its version.
	for one in "$old:theirs" "$deb:ours"; do
		dpkg-deb -I "${one%:*}" $part 2>/dev/null | grep -v '^#' >"$work/${one##*:}" || :
	done
	cmp "$work/theirs" "$work/ours" || fail "another $part than in Debian's package"
done
# Names only: the versions are those of the libraries it was built with.
needs() { dpkg-deb -f "$1" Depends Recommends Breaks Replaces | sed 's/([^)]*)//g'; }
[ "$(needs "$old")" = "$(needs "$deb")" ] || fail "it needs other packages than Debian's: $(needs "$deb")"

sh "$(dirname "$0")/upgrade.sh" "$deb" "$old"
[ -z "$(dpkg --verify calamares)" ] || fail "files differ from the package's"
missing=$(dpkg -L calamares | grep '\.so\|/bin/' | while IFS= read -r file; do ldd "$file" 2>/dev/null | grep 'not found' || :; done)
[ -z "$missing" ] || fail "libraries are missing: $missing"
said=$(QT_QPA_PLATFORM=offscreen calamares --version 2>&1) || fail "it doesn't start: $said"
echo "$said" | grep -q "${version%-*}" || fail "it says it is: $said"
apt-get purge -y -qq calamares </dev/null >/dev/null 2>&1
echo 'calamares: ok'
