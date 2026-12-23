#!/bin/sh
# vesper-settings.sh FOLDER: install the Settings package in FOLDER with only what it depends
# on, run the image's check of Settings (the 0420 hook: every tile's page, programs, QML
# modules, and that the window loads), use vesper-appearance, then remove the package. As root
# in a throwaway trixie container; CI's deb job runs it. Installs much of Plasma.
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

# The image's check. The command that switches the file search isn't in a package yet.
mkdir -p /usr/local/bin
cp "$repo/config/includes.chroot/usr/local/bin/vesper-file-search" /usr/local/bin/
sh "$repo/config/hooks/live/0420-vesper-settings.hook.chroot" || fail 'the package does not bring what Settings uses'

# The command, with KDE's real tools and the repository's color schemes.
appearance() {
	HOME=$work XDG_CONFIG_HOME=$work/config QT_QPA_PLATFORM=offscreen \
		VESPER_SCHEMES_DIR=/usr/share/color-schemes VESPER_LNF_DIR=$repo/src/vesper-theme/usr/share/plasma/look-and-feel \
		timeout 60 vesper-appearance "$@"
}
mkdir -p "$work/config" /usr/share/color-schemes
cp "$repo"/src/vesper-theme/usr/share/color-schemes/Vesper*.colors /usr/share/color-schemes/
[ "$(command -v vesper-appearance)" = /usr/bin/vesper-appearance ] || fail 'vesper-appearance is not in /usr/bin'
[ "$(appearance)" = 'mode=light accent=neutral' ] || fail "vesper-appearance says $(appearance)"
appearance --mode dark --accent sage >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'vesper-appearance --mode dark'; }
[ "$(appearance)" = 'mode=dark accent=sage' ] || fail "vesper-appearance says $(appearance) after a change"

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-settings </dev/null >/dev/null 2>&1
left=$(find /usr/bin /usr/share/vesper /usr/share/applications -iname '*vesper*' 2>/dev/null || :)
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-settings: ok'
