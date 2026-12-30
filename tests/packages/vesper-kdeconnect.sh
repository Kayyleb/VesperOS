#!/bin/sh
# vesper-kdeconnect.sh FOLDER: install the package in FOLDER with Debian's KDE Connect, and see
# that nothing starts its program before a user has allowed it: not by name, not over D-Bus.
# Then allow it, remove KDE Connect and install it again, bring a newer one, and remove the
# package: Debian's files are back. As root in a throwaway trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-kdeconnect_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
chmod 755 "$work"
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
program=/usr/bin/kdeconnectd
entries=/usr/share/applications
aside=/usr/lib/vesper/kdeconnect/kdeconnectd
moved() { dpkg-divert --list | grep -c 'by vesper-kdeconnect$' || :; }
# Debian's three files are in their places, as its package has them.
debian_again() {
	[ "$(moved)" = 0 ] || fail "$1: still moved: $(dpkg-divert --list | grep vesper-kdeconnect)"
	[ -z "$(dpkg --verify kdeconnect)" ] || fail "$1: not Debian's: $(dpkg --verify kdeconnect)"
	[ ! -L $program ] && [ -x $program ] || fail "$1: $program is not the program"
	[ ! -e /usr/lib/vesper/kdeconnect ] && [ ! -e /usr/share/vesper/kdeconnect ] || fail "$1: left a folder"
}
# Vesper's are, and Debian's are kept aside, complete.
guarded() {
	[ "$(moved)" = 3 ] || fail "$1: $(moved) files moved, not 3"
	[ "$(readlink -f $program)" = /usr/lib/vesper/kdeconnect-daemon ] || fail "$1: $program is not the check"
	[ -x $aside ] && [ ! -L $aside ] || fail "$1: the program is not at $aside"
	grep -qx 'Exec=vesper-kdeconnect' $entries/org.kde.kdeconnect.app.desktop || fail "$1: the app's entry doesn't ask"
	grep -qx 'Exec=vesper-kdeconnect --sms' $entries/org.kde.kdeconnect.sms.desktop || fail "$1: the SMS entry doesn't ask"
	[ -z "$(dpkg --verify vesper-kdeconnect)$(dpkg --verify kdeconnect)" ] ||
		fail "$1: changed files: $(dpkg --verify vesper-kdeconnect; dpkg --verify kdeconnect)"
}

# KDE Connect was there first, as in the image.
install kdeconnect desktop-file-utils ufw
debian_again 'before'
cksum <$program >"$work/program"
# Something of KDE Connect's name that runs, for the installation to stop or to leave alone.
cp /bin/sleep "$work/kdeconnectd"
start() { "$work/kdeconnectd" 600 & running=$!; }
runs() { kill -0 $running 2>/dev/null && ! grep -q '^State:.*zombie' /proc/$running/status; }
start
install "$deb"
guarded 'installed'
if runs; then fail 'a running KDE Connect went on, though nobody was asked'; fi
cksum <$aside | cmp - "$work/program" || fail 'the program is another one now'
desktop-file-validate $entries/org.kde.kdeconnect.app.desktop $entries/org.kde.kdeconnect.sms.desktop >"$work/log" ||
	{ cat "$work/log" >&2; fail 'a launcher entry is not valid'; }
sh "$(dirname "$0")/upgrade.sh" "$deb"
guarded 'upgraded'

# Which program would run? Each says so and ends; Debian's own file is put back afterwards.
useradd --create-home somebody
cp -p $aside "$work/kept"
printf '#!/bin/sh\necho "program $*" >>/tmp/ran\nsleep 2\n' >"$work/tells"
cat "$work/tells" >$aside
as() { runuser -u somebody -- env HOME=/home/somebody "$@"; }
ask() { # over D-Bus, as Plasma's system tray does
	as dbus-run-session -- dbus-send --session --print-reply --dest=org.freedesktop.DBus / \
		org.freedesktop.DBus.StartServiceByName string:org.kde.kdeconnect uint32:0 >"$work/log" 2>&1
}
none() { [ ! -e /tmp/ran ] || fail "$1 started KDE Connect: $(cat /tmp/ran)"; }
as $program || fail 'at login the check must not look like a failure'
none 'login'
began=$(date +%s)
if ask; then fail 'D-Bus got KDE Connect'; fi
[ $(($(date +%s) - began)) -lt 10 ] || fail 'whoever asks over D-Bus has to wait'
grep -q 'exited with status 1' "$work/log" || fail "D-Bus says: $(cat "$work/log")"
none 'D-Bus'
# The user's side alone is not enough, and neither is the firewall's.
as mkdir -p /home/somebody/.config/vesper
as touch /home/somebody/.config/vesper/kdeconnect-allowed
as $program
none "the user's file alone"
rm /home/somebody/.config/vesper/kdeconnect-allowed

# Allowed. The firewall is a stand-in: a container has none.
# Its package is a stand-in too, so that dpkg knows the file.
mkdir -p "$work/fw/DEBIAN" "$work/fw/usr/sbin" "$work/fw/etc/ufw"
printf 'Package: ufw\nVersion: 99\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' >"$work/fw/DEBIAN/control"
echo /etc/ufw/user.rules >"$work/fw/DEBIAN/conffiles" # As ufw's, it stays after "remove".
: >"$work/fw/etc/ufw/user.rules"
cat >"$work/fw/usr/sbin/ufw" <<'FAKE'
#!/bin/sh
case $* in
'show added') cat /tmp/rules 2>/dev/null || : ;;
'delete allow from '*) sed -i "\\#from $4 #d" /tmp/rules ;;
'allow from '*) echo "ufw allow from $3 to any app 'KDE Connect'" >>/tmp/rules ;;
esac
FAKE
chmod 755 "$work/fw/usr/sbin/ufw"
dpkg-deb -b --root-owner-group "$work/fw" "$work/fw.deb" >/dev/null
apt-get purge -y -qq ufw </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing ufw'; }
install "$work/fw.deb"
/usr/lib/vesper/kdeconnect-allow somebody
as $program
none "the firewall's side alone"
as touch /home/somebody/.config/vesper/kdeconnect-allowed
as $program --replace
grep -qx 'program --replace' /tmp/ran || fail 'allowed, but it does not start'
rm /tmp/ran
ask || : # the stand-in never takes the name
grep -q '^program' /tmp/ran || fail 'allowed, but D-Bus does not start it'
rm /tmp/ran

# The firewall is removed: the check stays, with what it knows.
rules() { sort -u /tmp/rules | grep -c . || :; }
no_ufw() { apt-get remove -y -qq ufw </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing ufw'; }; }
[ "$(rules)" -ge 4 ] || fail "allowed, but the rules are: $(cat /tmp/rules)"
no_ufw
[ "$(dpkg-query -W -f '${db:Status-Status}' vesper-kdeconnect)" = installed ] || fail 'removing ufw took the check along'
guarded 'without ufw'
/usr/lib/vesper/kdeconnect-allow --remove somebody || fail 'without ufw it can not be turned off'
as $program
none 'without ufw, turned off'
# It is back, with the rules it had. Nobody needs them now.
[ "$(rules)" -ge 4 ] || fail 'the stand-in forgot its rules'
install "$work/fw.deb"
[ "$(rules)" = 0 ] || fail "ufw is back, and still lets KDE Connect in: $(cat /tmp/rules)"
# Allowed without it: it opens when it comes.
no_ufw
/usr/lib/vesper/kdeconnect-allow somebody || fail 'without ufw it can not be allowed'
as $program
grep -q '^program' /tmp/ran || fail 'allowed without ufw, but it does not start'
rm /tmp/ran
install "$work/fw.deb"
[ "$(rules)" -ge 4 ] || fail 'allowed, but the new ufw does not let KDE Connect in'

# Removed, without the check: its entries hide, and nothing complains. Installed again, it still
# needs permission.
apt-get remove -y -qq kdeconnect </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing kdeconnect'; }
[ "$(dpkg-query -W -f '${db:Status-Status}' vesper-kdeconnect)" = installed ] || fail 'removing kdeconnect took the check along'
[ ! -e $aside ] && as $program || fail 'without KDE Connect the check fails at login'
command -v kdeconnect-app kdeconnect-sms && fail 'the entries would still show'
rm /home/somebody/.config/vesper/kdeconnect-allowed
install kdeconnect
guarded 'kdeconnect installed again'
cat "$work/tells" >$aside
as $program
none 'installing KDE Connect again'
mv "$work/kept" $aside
# An update of this package leaves the one alone that somebody has allowed.
start
apt-get install -y -qq --reinstall "$deb" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'installing it over itself'; }
runs || fail 'an update stopped a KDE Connect that somebody has allowed'
kill $running

# A newer KDE Connect: its program goes aside too, the check stays, and nothing is asked.
(cd "$work" && apt-get download kdeconnect >/dev/null 2>&1) || fail 'cannot download kdeconnect'
dpkg-deb -R "$work"/kdeconnect_*.deb "$work/newer"
sed -i 's/^Version: .*/&+newer/' "$work/newer/DEBIAN/control"
printf '#!/bin/sh\necho newer\n' >"$work/newer/usr/bin/kdeconnectd"
echo '# newer' >>"$work/newer/usr/share/applications/org.kde.kdeconnect.app.desktop"
echo '# newer' >>"$work/newer/etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop"
(cd "$work/newer" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | xargs -0 md5sum >DEBIAN/md5sums)
dpkg-deb -b --root-owner-group "$work/newer" "$work/newer.deb" >/dev/null
install "$work/newer.deb"
guarded 'with a newer KDE Connect'
[ "$($aside)" = newer ] || fail 'the newer program is not the one kept aside'
grep -q newer /etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop || fail "the newer login entry didn't get in"

# Removed: the firewall closes, and KDE Connect is Debian's again, in its newest version.
[ "$(wc -l </tmp/rules)" -ge 4 ] || fail 'the firewall was not open'
apt-get remove -y -qq vesper-kdeconnect </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing'; }
[ ! -s /tmp/rules ] || fail "the firewall stayed open: $(cat /tmp/rules)"
debian_again 'removed'
[ "$($program)" = newer ] || fail 'removed: an old program came back'
# Installed again, everyone is asked again, also when KDE Connect ran in between; then purged.
start
install "$deb"
guarded 'again'
if runs; then fail 'installed again: a running KDE Connect went on, though nobody was asked'; fi
if as /usr/lib/vesper/kdeconnect-daemon --allowed; then fail 'still allowed after removing it'; fi
apt-get purge -y -qq vesper-kdeconnect </dev/null >/dev/null 2>&1
debian_again 'purged'
[ ! -e /etc/ufw/applications.d/vesper-kdeconnect ] && [ ! -e /var/lib/vesper/kdeconnect ] || fail 'left behind after purging'

# It goes together with the firewall, which keeps its rules, and comes back after it: they go then.
install "$deb"
/usr/lib/vesper/kdeconnect-allow somebody
[ "$(rules)" -ge 4 ] || fail 'allowed again, but the firewall is not open'
apt-get remove -y -qq ufw vesper-kdeconnect </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing both'; }
if [ "$(rules)" -ge 4 ]; then
	grep -q 'its saved rules let KDE Connect in' "$work/log" || { cat "$work/log" >&2; fail 'both removed: not a word about the rules'; }
else
	printf '%s\n' 'ufw went last, so the rules are out already: this check needs another way' >&2
	exit 1
fi
install "$work/fw.deb"
[ "$(rules)" -ge 4 ] || fail 'the stand-in forgot its rules'
install "$deb"
[ "$(rules)" = 0 ] || fail "both are back, nobody is allowed, and still: $(cat /tmp/rules)"
apt-get purge -y -qq vesper-kdeconnect </dev/null >/dev/null 2>&1
debian_again 'purged again'

# An installation that fails half way changes nothing.
dpkg-deb -R "$deb" "$work/clash"
echo x >"$work/clash/usr/bin/dpkg"
dpkg-deb -b --root-owner-group "$work/clash" "$work/clash.deb" >/dev/null
if dpkg -i "$work/clash.deb" >"$work/log" 2>&1; then fail 'a clash was installed'; fi
grep -q 'trying to overwrite' "$work/log" || { cat "$work/log" >&2; fail 'another failure'; }
debian_again 'a failed installation'
rm -rf "$work" /tmp/rules
echo 'vesper-kdeconnect: ok'
