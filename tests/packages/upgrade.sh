#!/bin/sh
# upgrade.sh NEW.deb [OLD.deb]: install OLD, upgrade to NEW without anyone to answer a
# question, and compare every file, folder and link with NEW's. As root in a throwaway trixie
# container; the tests of the packages run it.
#
# Without OLD, NEW itself under an older version number stands in, which tries the
# installation scripts. From a package's second version on, give it the published one: dpkg
# never turns a folder into a link or a link into a folder by itself (debian/maintscript has
# to: dir_to_symlink, symlink_to_dir), and only this shows it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
fail() { echo "FAIL: upgrade: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/new"
cp "$1" "$work/new/"
new=$(ls "$work"/new/*.deb)
package=$(dpkg-deb -f "$new" Package)

if [ $# = 2 ]; then
	cp "$2" "$work/old.deb"
else
	dpkg-deb -R "$new" "$work/old"
	sed -i 's/^Version: .*/Version: 0~older/' "$work/old/DEBIAN/control"
	dpkg-deb -b --root-owner-group "$work/old" "$work/old.deb" >/dev/null
fi
[ "$(dpkg-deb -f "$work/old.deb" Package)" = "$package" ] || fail "$2 is another package"
dpkg --compare-versions "$(dpkg-deb -f "$work/old.deb" Version)" lt "$(dpkg-deb -f "$new" Version)" ||
	fail "the old version is not older"

for deb in "$work/old.deb" "$new"; do
	apt-get install -y -qq --no-install-recommends --allow-downgrades "$deb" </dev/null >"$work/log" 2>&1 ||
		{ cat "$work/log" >&2; fail "installing $package $(dpkg-deb -f "$deb" Version)"; }
done
[ "$(dpkg-query -W -f '${Version}' "$package")" = "$(dpkg-deb -f "$new" Version)" ] || fail 'the new version is not installed'
audit=$(dpkg --audit)
[ -z "$audit" ] || fail "dpkg --audit: $audit"
VESPER_PACKAGES=$package VESPER_DEBS=$work/new sh "$root/config/hooks/live/0970-vesper-packages.hook.chroot" ||
	fail 'after the upgrade the package is not as it was built'
echo "upgrade: $package ok"
