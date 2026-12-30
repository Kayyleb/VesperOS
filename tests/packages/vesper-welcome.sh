#!/bin/sh
# vesper-welcome.sh FOLDER: install the Welcome package in FOLDER with only what it depends on,
# and run the image's check of Welcome (the 0450 hook: files, programs, QML modules, and the
# window opens in both modes). Then upgrade it, with the login entry changed by hand, remove it
# and install it again. As root in a throwaway trixie container; CI's deb job runs it. Installs
# much of Plasma.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
repo=$(cd "$(dirname "$0")/../.." && pwd)
deb=$(ls "$dir"/vesper-welcome_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }

# Another job's package, tried there. One with only its commands stands in for it.
if ! dpkg-query -W -f '${db:Status-Status}' vesper-settings 2>/dev/null | grep -qx installed; then
	mkdir -p "$work/stand-in/DEBIAN" "$work/stand-in/usr/bin"
	printf 'Package: vesper-settings\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
		>"$work/stand-in/DEBIAN/control"
	printf '#!/bin/sh\n' >"$work/stand-in/usr/bin/vesper-settings"
	cp "$work/stand-in/usr/bin/vesper-settings" "$work/stand-in/usr/bin/vesper-appearance"
	chmod 755 "$work/stand-in/usr/bin/"*
	dpkg-deb -b --root-owner-group "$work/stand-in" "$work/stand-in.deb" >/dev/null
	install "$work/stand-in.deb"
fi

# What earlier images had in place without a package. dpkg takes it over without a question.
mkdir -p /usr/share/vesper/welcome
echo old >/usr/share/vesper/welcome/Main.qml
install "$deb"
[ -z "$(dpkg --verify vesper-welcome)" ] || fail "files differ from the package's"
# No maintainer scripts, and one conffile: programs that start at login are read from /etc only.
entry=/etc/xdg/autostart/org.vesper.welcome.qml.desktop
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./conffiles ./control ./md5sums ' ] ||
	fail 'maintainer scripts, or no conffiles'
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -xO ./conffiles)" = "$entry" ] || fail 'other conffiles than the login entry'
bad=$(dpkg-query -L vesper-welcome | grep -v -e '^/usr' -e '^/\.$' -e '^/etc$' -e '^/etc/xdg$' -e '^/etc/xdg/autostart$' -e "^$entry\$" || :)
bad=$bad$(dpkg-query -L vesper-welcome | grep '^/usr/local' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

# The image's check, which also opens the window. The installer isn't this package's.
mkdir -p /usr/local/bin
printf '[Desktop Entry]\nType=Application\nName=Install Vesper\nExec=vesper-install\n' >/usr/share/applications/calamares-install-debian.desktop
printf '#!/bin/sh\n' >/usr/local/bin/vesper-install
chmod 755 /usr/local/bin/vesper-install
sh "$repo/config/hooks/live/0450-vesper-welcome.hook.chroot" || fail "the image's check of Welcome"

# No Flathub here, so there is nothing to install LibreOffice from; the page leaves it out.
[ "$(XDG_RUNTIME_DIR=$work /usr/lib/vesper/welcome-libreoffice state)" = unavailable ] || fail 'welcome-libreoffice state'

# The command itself, with KDE's real tools: --shown records, and then a login doesn't open the
# window.
welcome() { HOME=$work XDG_CONFIG_HOME=$work/config XDG_RUNTIME_DIR=$work/run VESPER_CMDLINE='quiet' vesper-welcome "$@"; }
mkdir -m 700 "$work/run"
mkdir "$work/config"
[ "$(command -v vesper-welcome)" = /usr/bin/vesper-welcome ] || fail 'vesper-welcome is not in /usr/bin'
status=0
welcome --help >/dev/null 2>&1 || status=$?
[ "$status" -eq 2 ] || fail "vesper-welcome with an unknown option: exit status $status, not 2"
# The first login would open the window: here there is none to open, which is an error.
if VESPER_QML=/nowhere welcome --autostart >/dev/null 2>&1; then fail 'the first login does not open Welcome'; fi
grep -qx 'Tried=1' "$work/config/vesper-welcomerc" || fail 'the first try was not recorded'
welcome --shown || fail 'vesper-welcome --shown'
grep -qx 'Shown=1' "$work/config/vesper-welcomerc" || fail 'vesper-welcome --shown recorded nothing'
VESPER_QML=/nowhere welcome --autostart || fail 'Welcome opens again, though it was shown'

sh "$(dirname "$0")/upgrade.sh" "$deb"

# Somebody turned the login entry off by hand: an update keeps that, and asks nothing as long as
# the entry it brings is the same (dpkg asks when both have changed).
echo 'Hidden=true' >>"$entry"
dpkg-deb -R "$deb" "$work/next"
sed -i 's/^Version: .*/&+next/' "$work/next/DEBIAN/control"
dpkg-deb -b --root-owner-group "$work/next" "$work/next.deb" >/dev/null
install "$work/next.deb"
grep -qx 'Hidden=true' "$entry" || fail 'an update undid a change to the login entry'

# Removed, purged, and installed again.
apt-get purge -y -qq vesper-welcome </dev/null >/dev/null 2>&1
left=$(find /usr/bin /usr/lib/vesper /usr/share /etc -iname '*welcome*' -ipath '*vesper*' 2>/dev/null || :)
[ -z "$left" ] || fail "left behind after removal: $left"
install "$deb"
[ -z "$(dpkg --verify vesper-welcome)" ] || fail 'files differ after installing it again'
rm -r "$work"
echo 'vesper-welcome: ok'
