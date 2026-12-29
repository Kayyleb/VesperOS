#!/bin/sh
# vesper-search.sh FOLDER: install the vesper-search .deb in FOLDER and search a folder with
# it. The build's .buildinfo must be there too. As root in a throwaway trixie container; CI's
# deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-search_*_"$(dpkg --print-architecture)".deb)
apt-get update -qq
# The launcher's stand-in for this search, in a package like the launcher's.
runners=/usr/share/krunner/dbusplugins
standin=$runners/vesper-search-missing.desktop
work=$(mktemp -d)
mkdir -p "$work/launcher/DEBIAN" "$work/launcher$runners"
printf 'Package: vesper-launcher\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
	>"$work/launcher/DEBIAN/control"
cp "$(dirname "$0")/../../src/vesper-launcher$standin" "$work/launcher$runners/"
dpkg-deb -b --root-owner-group "$work/launcher" "$work/launcher.deb" >/dev/null
dpkg -i "$work/launcher.deb" >/dev/null
# This package as it was before it had scripts.
dpkg-deb -R "$deb" "$work/old"
rm "$work/old/DEBIAN/preinst" "$work/old/DEBIAN/postrm"
sed -i 's/^Version: .*/Version: 0.1.19-1+deb13/' "$work/old/DEBIAN/control"
dpkg-deb -b --root-owner-group "$work/old" "$work/old.deb" >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$work/old.deb" >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$deb" >/dev/null

dpkg-deb -f "$deb" Depends | grep -F "libsqlite3-0 (>= 3.42.0)"
dpkg-deb -f "$deb" Depends | grep -F libdbus-1-3
# What vesper-file-search runs: KConfig's commands, systemctl and busctl.
for needs in libkf6config-bin systemd; do
	dpkg-deb -f "$deb" Depends | tr ',' '\n' | grep -Eqx " *$needs"
done
# Rust's standard library is in the program. Its source must be named, in the version that
# dpkg's own record of the build says was installed there.
std=$(sed -n 's/^ libstd-rust-dev (= \([^)]*\)),*$/\1/p' "${deb%.deb}.buildinfo" | sed 's/+b[0-9]*$//')
test -n "$std"
dpkg-deb -f "$deb" Static-Built-Using | grep -Fx "rustc (= $std)"
grep -Fx X-KDE-PluginInfo-EnabledByDefault=false /usr/share/krunner/dbusplugins/vesper-search.desktop
test -f /usr/lib/systemd/user/vesper-search.service
# Newer than the 0.1.0 of earlier images; no conffiles, only the scripts that put the stand-in
# aside and back, and the service is not turned on for anyone.
dpkg --compare-versions "$(dpkg-deb -f "$deb" Version)" gt 0.1.0
test "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = "./ ./control ./md5sums ./postrm ./preinst "
test -z "$(find /etc/systemd/user -name 'vesper-search*')"
grep -Fx SystemdService=vesper-search.service /usr/share/dbus-1/services/org.vesper.Search.service
grep -q '^License: GPL-3.0-or-later' /usr/share/doc/vesper-search/copyright
grep -q '^Files: vendor/rusqlite-' /usr/share/doc/vesper-search/copyright

# Exactly one entry has the name that people's settings hold: this package's while it is
# installed, whichever of the two came first, and KDE's search under that name without it.
chosen() {
	entry=$(grep -lx X-KDE-PluginInfo-Name=vesper-search $runners/*.desktop) || entry=none
	asks=$(sed -n 's/^X-Plasma-DBusRunner-Service=//p' "$entry" 2>/dev/null) || :
	[ "$entry $asks" = "$1" ] || { echo "FAIL: $2: KRunner finds $entry $asks" >&2; exit 1; }
	audit=$(dpkg --verify vesper-launcher)
	[ -z "$audit" ] || { echo "FAIL: $2: $audit" >&2; exit 1; }
}
# Without both packages nothing of either is left.
nothing_left() {
	left=$(find $runners -name 'vesper-search*' 2>/dev/null; dpkg-divert --list '*vesper-search*')
	[ -z "$left" ] || { echo "FAIL: $1: left behind: $left" >&2; exit 1; }
}
ours="$runners/vesper-search.desktop org.vesper.Search"
kdes="$standin org.kde.runners.baloo"
chosen "$ours" 'updated from a version without scripts'

# An update from that version that fails after it put the stand-in aside: the old one stays, and
# can be removed.
dpkg -r vesper-search >/dev/null
dpkg -i "$work/old.deb" >/dev/null
dpkg-deb -R "$deb" "$work/broken"
echo 'exit 1' >>"$work/broken/DEBIAN/preinst"
dpkg-deb -b --root-owner-group "$work/broken" "$work/broken.deb" >/dev/null
if dpkg -i "$work/broken.deb" >"$work/log" 2>&1; then echo 'FAIL: the update did not fail' >&2; exit 1; fi
[ "$(dpkg-query -W -f '${Version} ${db:Status-Status}' vesper-search)" = '0.1.19-1+deb13 installed' ] ||
	{ cat "$work/log" >&2; echo 'FAIL: the old version did not stay' >&2; exit 1; }
dpkg -r vesper-search >/dev/null
chosen "$kdes" 'the update failed, and the old version was removed'
dpkg -i "$deb" >/dev/null

sh "$(dirname "$0")/upgrade.sh" "$deb"

home=$(mktemp -d)
mkdir "$home/Docs"
touch "$home/Docs/Smoke Test.txt"
HOME=$home vesper-search index "$home"
HOME=$home vesper-search query smoke | grep -Fx "$home/Docs/Smoke Test.txt"

# The installed switch, with KDE's real commands: Baloo until somebody chooses, then Vesper's. No
# session's systemd runs here, so it can't start the service, and says so (3).
[ "$(command -v vesper-file-search)" = /usr/bin/vesper-file-search ]
mkdir -m 700 "$home/run"
switch() { HOME=$home XDG_CONFIG_HOME=$home/.config XDG_RUNTIME_DIR=$home/run dbus-run-session vesper-file-search "$@"; }
[ "$(switch)" = baloo ]
code=0
switch vesper || code=$?
[ "$code" -eq 3 ]
[ "$(switch)" = vesper ]

# Whoever chose this search finds files without it too, and has it again after installing it.
before=$(cksum "$home/.config/krunnerrc")
chosen "$ours" 'both installed'
dpkg -i "$work/launcher.deb" >/dev/null
chosen "$ours" 'the launcher updated'
dpkg -r vesper-search >/dev/null
chosen "$kdes" 'removed'
dpkg -i "$deb" >/dev/null
chosen "$ours" 'installed again'
[ "$(switch)" = vesper ]
dpkg -r vesper-launcher vesper-search >/dev/null
nothing_left 'both removed'
dpkg -i "$deb" >/dev/null
dpkg -i "$work/launcher.deb" >/dev/null
chosen "$ours" 'the launcher installed after it'
dpkg -P vesper-search >/dev/null
chosen "$kdes" 'purged'
[ "$(cksum "$home/.config/krunnerrc")" = "$before" ]
dpkg -P vesper-launcher >/dev/null
nothing_left 'both purged'
rm -r "$home" "$work"
