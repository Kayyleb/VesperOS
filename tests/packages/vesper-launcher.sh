#!/bin/sh
# vesper-launcher.sh FOLDER: install the launcher package in FOLDER with only what it depends
# on, run the image's check of the launcher (the 0430 hook: files, QML modules, search plugins,
# and that the window compiles with the real Plasma), then remove it. As root in a throwaway
# trixie container; CI's deb job runs it. Installs much of Plasma.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
repo=$(cd "$(dirname "$0")/../.." && pwd)
deb=$(ls "$dir"/vesper-launcher_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }

# Another job's package, tried there. An empty one stands in for it.
if ! dpkg-query -W -f '${db:Status-Status}' vesper-branding 2>/dev/null | grep -qx installed; then
	mkdir -p "$work/stand-in/DEBIAN"
	printf 'Package: vesper-branding\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
		>"$work/stand-in/DEBIAN/control"
	dpkg-deb -b "$work/stand-in" "$work/stand-in.deb" >/dev/null
	install "$work/stand-in.deb"
fi

# What earlier images had in place without a package. dpkg takes it over without a question.
applets=/usr/share/plasma/plasmoids
mkdir -p $applets/org.vesper.launcher/contents/ui
echo old >$applets/org.vesper.launcher/contents/ui/main.qml
install "$deb"
[ -z "$(dpkg --verify vesper-launcher)" ] || fail "files differ from the package's"
# No conffiles and no maintainer scripts, and everything below /usr.
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
bad=$(dpkg-query -L vesper-launcher | grep -v -e '^/usr' -e '^/\.$' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

# The image's check. What it finds there that isn't this package's: Vesper's defaults, and the
# file search of vesper-search, which is only recommended.
mkdir -p /etc/xdg/QtProject /usr/share/krunner/dbusplugins
cp "$repo/config/includes.chroot/etc/xdg/baloofilerc" /etc/xdg/
cp "$repo/config/includes.chroot/etc/xdg/QtProject/qtlogging.ini" /etc/xdg/QtProject/
cp "$repo/src/vesper-search/data/vesper-search.desktop" /usr/share/krunner/dbusplugins/
hook=$repo/config/hooks/live/0430-vesper-launcher.hook.chroot
# First without loading the window, which needs qml6: that brings QML modules of its own, and
# would hide one that the package forgot to depend on.
VESPER_ROOT=/. sh "$hook" || fail 'the package does not bring what the launcher uses'
install qml-qt6
sh "$hook" || fail 'the launcher does not load'

# The stand-in for a removed vesper-search asks KDE's search exactly as KDE's own entry does.
runners=/usr/share/krunner/dbusplugins
asks() { grep '^X-Plasma-' "$1" | sort; }
[ "$(asks $runners/vesper-search-missing.desktop)" = "$(asks $runners/plasma-runner-baloosearch.desktop)" ] ||
	fail "KDE's entry for its file search changed: change vesper-search-missing.desktop like it"

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-launcher </dev/null >/dev/null 2>&1
left=$(find /usr/share/plasma -iname '*vesper*')
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-launcher: ok'
