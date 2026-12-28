#!/bin/sh
# vesper-desktop.sh FOLDER: does the package in FOLDER bring in the desktop, and what goes when a
# person removes a part of it? The desktop itself (1.5 GB) is never downloaded: apt says what it
# would install, and then plans removals on a made-up system that has exactly that. Empty packages
# stand in for Vesper's own, which other jobs build and try. As root in a throwaway trixie
# container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-desktop_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
command -v apt-ftparchive >/dev/null || apt-get install -y -qq --no-install-recommends apt-utils >/dev/null 2>&1

[ "$(dpkg-deb -f "$deb" Section)" = metapackages ] || fail 'not in the section metapackages'
dpkg-deb --fsys-tarfile "$deb" | tar -t | grep -v '/$' | grep -v '^./usr/share/doc/vesper-desktop/' && fail 'it has files of its own'
names() { dpkg-deb -f "$deb" "$1" | tr ',' '\n' | sed 's/[|(].*//' | tr -d ' ' | grep .; }
{ names Depends; names Recommends; } >"$work/wanted"

# A package source with the stand-ins and the real vesper-desktop.
mkdir "$work/source"
cp "$deb" "$work/source"
for package in $(grep '^vesper-' "$work/wanted"); do
	mkdir -p "$work/$package/DEBIAN"
	printf 'Package: %s\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
		"$package" >"$work/$package/DEBIAN/control"
	dpkg-deb -b --root-owner-group "$work/$package" "$work/source" >/dev/null
done
(cd "$work/source" && apt-ftparchive packages . >Packages)
echo "deb [trusted=yes] file:$work/source ./" >/etc/apt/sources.list.d/test-desktop.list
apt-get update -qq

apt-get -s install vesper-desktop >"$work/plan" 2>&1 || { tail -n 20 "$work/plan" >&2; fail 'it cannot be installed'; }
awk '$1 == "Inst" { print $2 }' "$work/plan" | sort -u >"$work/new"
# apt says nothing when it leaves out what is only recommended.
while IFS= read -r package; do
	grep -qx "$package" "$work/new" || dpkg-query -W "$package" >/dev/null 2>&1 || fail "$package doesn't come"
done <"$work/wanted"
if grep -i brave "$work/new"; then fail 'the browser comes from Brave, never in the image'; fi

# The made-up system: what is installed here, and all of that. Only vesper-desktop was asked for.
mkdir -p "$work/system/info" "$work/state"
cp /var/lib/dpkg/status "$work/system/status"
xargs apt-cache show --no-all-versions <"$work/new" | awk '
	/^(Filename|Size|MD5sum|SHA256|SHA1|Description-md5):/ { next }
	{ print }
	/^Package:/ { print "Status: install ok installed" }' >>"$work/system/status"
awk '$0 != "vesper-desktop" { printf "Package: %s\nArchitecture: '"$(dpkg --print-architecture)"'\nAuto-Installed: 1\n\n", $0 }' \
	"$work/new" >"$work/state/extended_states"
ln -s /var/lib/apt/lists "$work/state/lists"
# goes PACKAGE...: what apt removes with them, and what an app store removes, which clears up too.
made_up() { apt-get -s -o Dir::State="$work/state" -o Dir::State::status="$work/system/status" -o Dir::Cache="$work/cache" "$@"; }
goes() { made_up remove --autoremove "$@" >"$work/plan" 2>&1 || { tail "$work/plan" >&2; fail "removing $*"; }; awk '$1 == "Remv" { print $2 }' "$work/plan"; }

[ -z "$(made_up autoremove | awk '$1 == "Remv"')" ] || fail "apt would clear away: $(made_up autoremove | grep ^Remv)"
# An app: vesper-desktop stays, and so does everything else it asks for.
for app in kate elisa vesper-welcome ufw orca; do
	gone=$(goes "$app")
	printf '%s\n' "$gone" | grep -qx "$app" || fail "$app doesn't go"
	left=$(printf '%s\n' "$gone" | grep -vx "$app" | grep -xF -f "$work/wanted" -e vesper-desktop) || continue
	fail "removing $app takes away: $(echo $left)"
done
# A part of the desktop: vesper-desktop goes with it, and nothing else of the desktop does.
gone=$(goes plasma-pa)
printf '%s\n' "$gone" | grep -qx vesper-desktop || fail 'vesper-desktop outlives plasma-pa: is it only recommended now?'
left=$(printf '%s\n' "$gone" | grep -vxE 'plasma-pa|vesper-desktop' | grep -xF -f "$work/wanted" -e plasma-workspace -e kwin-wayland) &&
	fail "removing plasma-pa takes the desktop away: $(echo $left)"

rm -r "$work" /etc/apt/sources.list.d/test-desktop.list
echo 'vesper-desktop: ok'
