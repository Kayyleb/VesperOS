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
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./conffiles ./control ./md5sums ' ] ||
	fail 'maintainer scripts, or no conffiles'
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

# KDE's real wallet service: after an automatic login a program gets the wallet at once.
# Without wallet-open the service would wait for an answer to its questions.
install kwallet6 dbus
cat >"$work/wallet.sh" <<'SH'
set -eu
opens() {
	timeout 10 busctl --user --timeout=8 call org.kde.kwalletd6 /modules/kwalletd6 org.kde.KWallet open sxs kdewallet 0 test
}
# It keeps its name on the bus until it is gone.
stop() { pkill -x kwalletd6; while pgrep -x kwalletd6 >/dev/null; do sleep 0.2; done; }
! opens >/dev/null 2>&1 || { echo 'the wallet opened without wallet-open: is it still needed?' >&2; exit 1; }
stop
/usr/lib/vesper/wallet-open
opens | grep -qE '^i [1-9][0-9]*$'
# The next login: another service, the same wallet.
stop
/usr/lib/vesper/wallet-open
opens | grep -qE '^i [1-9][0-9]*$'
stop
SH
install procps
# The container has no login. Say it was an automatic one.
mkdir "$work/bin"
printf '#!/bin/sh\necho sddm-autologin\n' >"$work/bin/loginctl"
chmod 755 "$work/bin/loginctl"
mkdir -m 700 "$work/person" "$work/run"
PATH=$work/bin:$PATH HOME=$work/person XDG_RUNTIME_DIR=$work/run QT_QPA_PLATFORM=offscreen \
	dbus-run-session -- sh "$work/wallet.sh" >"$work/log" 2>&1 || { cat "$work/log" >&2; fail "the wallet doesn't open by itself"; }

sh "$(dirname "$0")/upgrade.sh" "$deb"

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
install desktop-base
install "$deb"
both before

apt-get purge -y -qq vesper-defaults </dev/null >/dev/null 2>&1
[ ! -e /etc/xdg/plasmarc ] && [ ! -e /etc/xdg/dolphinrc ] || fail 'left behind after purging'
grep -qx 'BrowserApplication=other.desktop' "$work/config/kdeglobals" || fail "purging changed a person's settings"
rm -r "$work"
echo 'vesper-defaults: ok'
