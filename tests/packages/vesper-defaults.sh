#!/bin/sh
# vesper-defaults.sh FOLDER: install the package with Vesper's default settings in FOLDER, read
# them with KDE's own command, and see that a person's settings win. Then change some by hand,
# as an administrator might, and upgrade: the changes stay. As root in a throwaway trixie
# container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-defaults_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8 # Else KDE's commands complain about the container's.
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
install "$deb" libkf6config-bin systemd
[ -z "$(dpkg --verify vesper-defaults)" ] || fail "files differ from the package's"
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./conffiles ./control ./md5sums ./postrm ./preinst ' ] ||
	fail 'other maintainer scripts, or no conffiles'
# Everything of it in /etc is a conffile, and it leaves other packages' files alone.
dpkg-query -L vesper-defaults | while IFS= read -r path; do
	[ -d "$path" ] || case $path in /etc/*) printf '%s\n' "$path" ;; esac
done | sort >"$work/etc"
dpkg-deb --ctrl-tarfile "$deb" | tar -xO ./conffiles | sort | cmp - "$work/etc" || fail 'files in /etc that are no conffiles'

# read FILE GROUP KEY: as a KDE program reads it for a user with their own settings in $work/config.
mkdir "$work/config"
read_() { HOME=$work XDG_CONFIG_HOME=$work/config kreadconfig6 --file "$1" --group "$2" --key "$3"; }
is() { [ "$(read_ "$1" "$2" "$3")" = "$4" ] || fail "$1 $2/$3 is '$(read_ "$1" "$2" "$3")', not '$4'"; }
is kdeglobals KDE LookAndFeelPackage org.vesper.desktop.light
is kdeglobals General BrowserApplication brave-origin.desktop
is baloofilerc 'Basic Settings' Indexing-Enabled true
is baloofilerc General 'only basic indexing' true
is dolphinrc General GlobalViewProps false
is plasmarc Theme name Vesper
printf '[General]\nBrowserApplication=other.desktop\n' >"$work/config/kdeglobals"
is kdeglobals General BrowserApplication other.desktop
is kdeglobals KDE LookAndFeelPackage org.vesper.desktop.light

# The screen reader, as the shortcut left it (dconf) and as KDE reads it at login (kaccessrc).
# login: what Plasma does with the file before it starts a session.
login() {
	HOME=$work XDG_CONFIG_HOME=$work/config PATH=${1:-$PATH} /bin/sh -ec '. "$0" >/dev/null; echo on' \
		/etc/xdg/plasma-workspace/env/vesper-screen-reader.sh >"$work/log" 2>&1 || :
	[ "$(cat "$work/log")" = on ] || fail "the session would not start: $(cat "$work/log")"
}
left() {
	mkdir -p "$work/config/dconf" "$work/keys"
	printf '[org/gnome/desktop/a11y/applications]\nscreen-reader-enabled=%s\n' "$1" >"$work/keys/reader"
	dconf compile "$work/config/dconf/user" "$work/keys"
}
reader() { is kaccessrc ScreenReader Enabled "$1"; }
login
[ ! -e "$work/config/kaccessrc" ] || fail 'a new account gets a setting for the screen reader'
# Turned on by the installer (keep-screen-reader), before any session.
printf '[ScreenReader]\nEnabled=true\n' >"$work/config/kaccessrc"
login
reader true
left false
login
reader false
touch -d '2001-01-01' "$work/config/kaccessrc"
login
[ -z "$(find "$work/config/kaccessrc" -newermt 2002-01-01)" ] || fail 'written again without a change'
left true
login
reader true
rm -r "$work/config/dconf"
echo broken >"$work/config/dconf"
login
reader true
# Without dconf, and with a kwriteconfig6 that can't write.
login /nowhere
rm "$work/config/dconf"
left false
mkdir "$work/broken"
printf '#!/bin/sh\necho false\n' >"$work/broken/dconf"
printf '#!/bin/sh\necho tried >>"%s/tried"\nexit 1\n' "$work" >"$work/broken/kwriteconfig6"
chmod 755 "$work/broken/dconf" "$work/broken/kwriteconfig6"
login "$work/broken"
[ -s "$work/tried" ] || fail 'the setting was not even tried'
reader true
rm -r "$work/config/dconf" "$work/config/kaccessrc"

# KDE's helper for accessibility: Vesper's stands in its place, and it is beside, wherever a new
# version of it comes from. plasma-desktop itself is too large for here.
# plasma VERSION: install a stand-in for it.
plasma() {
	mkdir -p "$work/plasma/DEBIAN" "$work/plasma/usr/bin" "$work/plasma/usr/lib/systemd/user"
	printf 'Package: plasma-desktop\nVersion: %s\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' "$1" \
		>"$work/plasma/DEBIAN/control"
	printf '#!/bin/sh\necho %s\n' "$1" >"$work/plasma/usr/bin/kaccess"
	chmod 755 "$work/plasma/usr/bin/kaccess"
	printf '[Service]\nExecStart=/usr/bin/kaccess\n' >"$work/plasma/usr/lib/systemd/user/plasma-kaccess.service"
	dpkg-deb -b --root-owner-group "$work/plasma" "$work/plasma.deb" >/dev/null
	install "$work/plasma.deb"
}
# helpers VERSION: KDE's is that one, and Vesper's stands in front. No service here, so it starts KDE's.
helpers() {
	[ "$(readlink -f /usr/bin/kaccess)" = /usr/lib/vesper/kaccess-again ] || fail "KDE $1: /usr/bin/kaccess is $(readlink -f /usr/bin/kaccess)"
	[ "$(/usr/lib/vesper/kaccess/kaccess) $(kaccess)" = "$1 $1" ] || fail "KDE $1: not the helper that starts"
}
if kaccess; then fail 'without Plasma there is a helper'; fi
plasma 1
helpers 1
plasma 2
helpers 2
unit=/usr/lib/systemd/user/plasma-kaccess.service
HOME=$work XDG_RUNTIME_DIR=$work systemd-analyze --user --man=no verify $unit >"$work/log" 2>&1 && [ ! -s "$work/log" ] ||
	{ cat "$work/log" >&2; fail "systemd doesn't accept the helper's service"; }
printf '%s\n' '[Service]' 'ExecStart=' 'ExecStart=/usr/lib/vesper/kaccess/kaccess' 'KillMode=mixed' >"$work/want"
grep -v '^#' $unit.d/10-vesper.conf | cmp - "$work/want" || fail "$unit.d/10-vesper.conf changed"

systemd-analyze cat-config systemd/sleep.conf | grep -qx 'AllowHibernation=no' || fail 'hibernation is on'

# The entry of Discover's notifier, made into a unit as at login, runs with Vesper's delay.
mkdir -p /etc/xdg/autostart "$work/units" /usr/lib/test-linux-gnu/libexec
printf '[Desktop Entry]\nType=Application\nName=Discover\nExec=/usr/lib/test-linux-gnu/libexec/DiscoverNotifier --check-delay 20\n' \
	>/etc/xdg/autostart/org.kde.discover.notifier.desktop
printf '#!/bin/sh\necho "$*" >"%s/ran"\n' "$work" >/usr/lib/test-linux-gnu/libexec/DiscoverNotifier
chmod 755 /usr/lib/test-linux-gnu/libexec/DiscoverNotifier
/usr/lib/systemd/user-generators/systemd-xdg-autostart-generator "$work/units" "$work/units" "$work/units"
unit=app-org.kde.discover.notifier@autostart.service
[ -f "$work/units/$unit" ] || fail "systemd makes other units from login entries now: $(ls "$work/units")"
[ -f "/usr/lib/systemd/user/$unit.d/10-vesper.conf" ] || fail "nothing of ours beside $unit"
# As systemd reads the two together.
XDG_RUNTIME_DIR=$work SYSTEMD_UNIT_PATH="$work/units:/usr/lib/systemd/user" \
	systemd-analyze --user --man=no verify "$work/units/$unit" >"$work/log" 2>&1 ||
	{ cat "$work/log" >&2; fail "systemd doesn't accept the notifier's unit"; }
sh -c "$(sed -n "s#^ExecStart=/bin/sh -c '\(.*\)'\$#\1#p" "/usr/lib/systemd/user/$unit.d/10-vesper.conf")"
[ "$(cat "$work/ran")" = '--check-delay 300' ] || fail "Discover's notifier runs with: $(cat "$work/ran")"

sh "$(dirname "$0")/upgrade.sh" "$deb"
helpers 2

# An administrator changed one of the files: an update keeps that, and asks nothing as long as
# the file it brings is the same (dpkg asks when both have changed).
sed -i 's/^GlobalViewProps=.*/GlobalViewProps=true/' /etc/xdg/dolphinrc
dpkg-deb -R "$deb" "$work/next"
sed -i 's/^Version: .*/&+next/' "$work/next/DEBIAN/control"
dpkg-deb -b --root-owner-group "$work/next" "$work/next.deb" >/dev/null
install "$work/next.deb"
is dolphinrc General GlobalViewProps true

# Debian's desktop-base has one of the files too. Vesper's stays, whichever is installed first.
both() {
	is kcm-about-distrorc General ShowBuild true
	[ "$(dpkg-query -W -f '${db:Status-Status}' desktop-base) $(dpkg-query -W -f '${db:Status-Status}' vesper-defaults)" = 'installed installed' ] ||
		fail "with desktop-base $1: not both installed"
	[ -z "$(dpkg --audit)" ] || fail "with desktop-base $1: $(dpkg --audit)"
}
install desktop-base
(cd "$work" && apt-get download desktop-base >/dev/null 2>&1) || fail 'cannot download desktop-base'
dpkg-deb --fsys-tarfile "$work"/desktop-base_*.deb | tar -t | grep -qx ./etc/xdg/kcm-about-distrorc || fail 'desktop-base no longer has the file: drop the Replaces'
both after
apt-get install -y -qq --reinstall desktop-base </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'an update of desktop-base'; }
both updated
apt-get purge -y -qq desktop-base </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'purging desktop-base'; }
is kcm-about-distrorc General ShowBuild true
apt-get purge -y -qq vesper-defaults desktop-base </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'purging both'; }
[ ! -L /usr/bin/kaccess ] && [ "$(kaccess)" = 2 ] && [ ! -e /usr/lib/vesper/kaccess ] || fail "removed, but KDE's helper is not back"
[ -z "$(dpkg-divert --list '*kaccess*')" ] || fail "removed, but still: $(dpkg-divert --list '*kaccess*')"
install desktop-base
install "$deb"
both before
helpers 2

apt-get purge -y -qq vesper-defaults </dev/null >/dev/null 2>&1
[ ! -e /etc/xdg/plasmarc ] && [ ! -e /etc/xdg/dolphinrc ] || fail 'left behind after purging'
[ "$(kaccess)" = 2 ] || fail "purged, but KDE's helper is not back"
grep -qx 'BrowserApplication=other.desktop' "$work/config/kdeglobals" || fail "purging changed a person's settings"
rm -r "$work"
echo 'vesper-defaults: ok'
