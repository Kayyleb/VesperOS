#!/bin/sh
# vesper-settings.sh FOLDER: install the Settings package in FOLDER with only what it depends
# on, see that the window opens and shows the tiles it can open, and use vesper-appearance.
# Then with what it recommends: every tile, and the image's check of Settings (the 0420 hook:
# every tile's page, programs and QML modules). Then remove those again, and the package. As
# root in a throwaway trixie container; CI's deb job runs it. Installs much of Plasma.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
repo=$(cd "$(dirname "$0")/../.." && pwd)
deb=$(ls "$dir"/vesper-settings_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }

# Another job's package, tried there. An empty one stands in for it.
if ! dpkg-query -W -f '${db:Status-Status}' vesper-theme 2>/dev/null | grep -qx installed; then
	mkdir -p "$work/stand-in/DEBIAN"
	printf 'Package: vesper-theme\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
		>"$work/stand-in/DEBIAN/control"
	dpkg-deb -b "$work/stand-in" "$work/stand-in.deb" >/dev/null
	install "$work/stand-in.deb"
fi

# What earlier images had in place without a package. dpkg takes it over without a question.
mkdir -p /usr/share/vesper/settings
echo old >/usr/share/vesper/settings/Main.qml
install "$deb"
[ -z "$(dpkg --verify vesper-settings)" ] || fail "files differ from the package's"
# No conffiles and no maintainer scripts, and everything below /usr, but not in /usr/local.
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
bad=$(dpkg-query -L vesper-settings | grep -v -e '^/usr' -e '^/\.$' || :)$(dpkg-query -L vesper-settings | grep '^/usr/local' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

# tiles: opens the window as its desktop file does and prints the tiles it shows, sorted.
mkdir "$work/window"
mkdir -m 700 "$work/run"
cat >"$work/window/Load.qml" <<'QML'
import QtQuick
Main {
    Component.onCompleted: Qt.callLater(function() { console.log("TILES " + shownTiles.map(t => t.id).join(" ")); Qt.quit() })
}
QML
tiles() {
	cp /usr/share/vesper/settings/*.qml "$work/window/"
	HOME=$work XDG_RUNTIME_DIR=$work/run QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_FORCE_STDERR_LOGGING=1 \
		VESPER_QML=$work/window/Load.qml timeout 60 vesper-settings >"$work/log" 2>&1 || :
	grep -q 'TILES ' "$work/log" || { cat "$work/log" >&2; fail 'the window did not open'; }
	sed -n 's/.*TILES //p' "$work/log" | tr ' ' '\n' | sort | tr '\n' ' '
}
all=$(sed -n 's/^[[:space:]]*{ id: "\([^"]*\)".*/\1/p' /usr/share/vesper/settings/Main.qml | sort | tr '\n' ' ')
# Each recommended package has one tile (kinfocenter a button of About), and nothing it depends on brings any of them.
# vesper-search's tile is File Search and vesper-updates' page Updates: these packages are other jobs', so
# their commands stand in for them.
optional='bluedevil kinfocenter kscreen plasma-discover plasma-nm plasma-pa powerdevil'
their_tiles='kcm_bluetooth|kcm_kscreen|kcm_networkmanagement|kcm_powerdevilprofilesconfig|kcm_pulseaudio|filesearch|updates'
without=$(printf '%s' "$all" | tr ' ' '\n' | grep -vxE "$their_tiles" | tr '\n' ' ')
shown=$(tiles)
[ "$shown" = "$without" ] || fail "without the recommended packages it shows [$shown], not [$without]"

# The command, with KDE's real tools and the repository's color schemes.
appearance() {
	HOME=$work XDG_CONFIG_HOME=$work/config QT_QPA_PLATFORM=offscreen \
		VESPER_SCHEMES_DIR=/usr/share/color-schemes VESPER_LNF_DIR=$repo/src/vesper-theme/usr/share/plasma/look-and-feel \
		timeout 60 vesper-appearance "$@"
}
# What About shows, on a real Debian and without pciutils.
vesper-about >"$work/about" || fail 'vesper-about'
cat "$work/about"
for name in Version 'Based on' Kernel Processor Memory; do
	grep -q "^$name: ." "$work/about" || fail "vesper-about says nothing of: $name"
done
! grep -qF "$(uname -n)" "$work/about" || fail "vesper-about says the computer's name"

mkdir -p "$work/config" /usr/share/color-schemes
cp "$repo"/src/vesper-theme/usr/share/color-schemes/Vesper*.colors /usr/share/color-schemes/
[ "$(command -v vesper-appearance)" = /usr/bin/vesper-appearance ] || fail 'vesper-appearance is not in /usr/bin'
[ "$(appearance)" = 'mode=light accent=neutral' ] || fail "vesper-appearance says $(appearance)"
appearance --mode dark --accent sage >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'vesper-appearance --mode dark'; }
[ "$(appearance)" = 'mode=dark accent=sage' ] || fail "vesper-appearance says $(appearance) after a change"
# What it set, as KDE reads it.
is_set() { # GROUP KEY VALUE
	got=$(HOME=$work XDG_CONFIG_HOME=$work/config kreadconfig6 --file kdeglobals --group "$1" --key "$2")
	[ "$got" = "$3" ] || fail "after --mode dark --accent sage, $2 is '$got', not $3"
}
is_set General ColorScheme VesperDarkSage
is_set Icons Theme Fluent-dark
is_set KDE LookAndFeelPackage org.vesper.desktop
# What the Appearance page is told, by KDE's real tools.
looks=$(HOME=$work XDG_CONFIG_HOME=$work/config /usr/lib/vesper/settings-looks)
printf '%s' "$looks" | python3 -I -c 'import json, sys
said = json.load(sys.stdin)
sys.exit(said["accent"] != "sage" or [one["id"] for one in said["accents"]] != ["neutral", "sage", "amber", "rose", "blue"])' ||
	fail "settings-looks says $looks"
appearance --follow # sees dark mode for the first time
is_set Icons Theme Fluent-dark
# A light scheme chosen on KDE's own page changes only the scheme; --follow brings the icons.
HOME=$work XDG_CONFIG_HOME=$work/config QT_QPA_PLATFORM=offscreen plasma-apply-colorscheme VesperLightSage >"$work/log" 2>&1 ||
	{ cat "$work/log" >&2; fail 'plasma-apply-colorscheme'; }
is_set Icons Theme Fluent-dark
appearance --follow
is_set Icons Theme Fluent-light
is_set KDE LookAndFeelPackage org.vesper.desktop.light
[ "$(readlink -f /usr/lib/systemd/user/graphical-session.target.wants/vesper-icons.path)" = /usr/lib/systemd/user/vesper-icons.path ] ||
	fail 'vesper-icons.path is not on'
XDG_RUNTIME_DIR=$work/run systemd-analyze verify --user --man=no /usr/lib/systemd/user/vesper-icons.path 2>"$work/log" && [ ! -s "$work/log" ] ||
	{ cat "$work/log" >&2; fail 'vesper-icons.path'; }

# With them, as in the image, whose own check then finds everything.
# shellcheck disable=SC2086 # one word per package
install $optional
cp "$repo/src/vesper-search/data/vesper-file-search" "$repo/src/vesper-updates/usr/bin/vesper-security-updates" /usr/bin/
shown=$(tiles)
[ "$shown" = "$all" ] || fail "with the recommended packages it shows [$shown], not [$all]"
sh "$repo/config/hooks/live/0420-vesper-settings.hook.chroot" || fail "the image's check of Settings"

# Removing any of them leaves Settings, without that tile.
rm /usr/bin/vesper-file-search /usr/bin/vesper-security-updates
# shellcheck disable=SC2086
apt-get purge -y -qq $optional </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing the recommended packages'; }
dpkg-query -W -f '${db:Status-Status}\n' vesper-settings | grep -qx installed || fail 'Settings went with a package it only recommends'
shown=$(tiles)
[ "$shown" = "$without" ] || fail "after removing the recommended packages it shows [$shown], not [$without]"

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-settings </dev/null >/dev/null 2>&1
left=$(find /usr/bin /usr/share/vesper /usr/share/applications /usr/lib/systemd/user -iname '*vesper*' 2>/dev/null || :)
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-settings: ok'
