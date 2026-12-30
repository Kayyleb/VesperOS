#!/bin/sh
# vesper-updates.sh FOLDER: install the package that has security updates install by themselves in
# FOLDER, and let it update two packages of the test's own: one from a repository that says what
# Debian's security repository says, one from one like Debian's other updates. Only the first may
# change. Then turn it off and on. As root in a throwaway trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-updates_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
install "$deb" apt-utils systemd grub-common
[ -z "$(dpkg --verify vesper-updates)" ] || fail "files differ from the package's"

command=/usr/bin/vesper-security-updates
[ "$($command)" = 'security-updates: on
last-done: never
restart-needed: no' ] || fail "after the installation: $($command)"
# What Debian's part uses to see that the computer is on battery or on a metered connection.
command -v on_ac_power >/dev/null || fail 'no on_ac_power'
python3 -c 'from gi.repository.Gio import NetworkMonitor; NetworkMonitor.get_default()' || fail 'no NetworkMonitor'

# Two repositories, each with a newer version of a package that is installed.
mkdir "$work/repos"
make() { # NAME VERSION FOLDER
	mkdir -p "$work/p/DEBIAN" "$3"
	printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: test\n' "$1" "$2" \
		>"$work/p/DEBIAN/control"
	dpkg-deb -b --root-owner-group "$work/p" "$3/$1_$2_all.deb" >/dev/null
}
repository() { # NAME CODENAME LABEL
	make "from-$1" 1 "$work/old"
	make "from-$1" 2 "$work/repos/$1"
	(cd "$work/repos/$1" && apt-ftparchive packages . >Packages &&
		apt-ftparchive -o APT::FTPArchive::Release::Origin=Debian -o "APT::FTPArchive::Release::Codename=$2" \
			-o "APT::FTPArchive::Release::Label=$3" release . >../Release && mv ../Release Release)
	echo "deb [trusted=yes] file:$work/repos/$1 ./" >>/etc/apt/sources.list.d/test.list
}
repository security trixie-security Debian-Security
repository point trixie Debian
repository elsewhere forky-security Debian-Security
chmod -R a+rX "$work"
dpkg -i "$work"/old/*.deb >/dev/null
# Not Debian's own, which may have updates today.
mv /etc/apt/sources.list.d/debian.sources "$work/" 2>/dev/null || mv /etc/apt/sources.list "$work/"
versions() { dpkg-query -W -f '${Package} ${Version}, ' from-security from-point from-elsewhere; }

# As the two services do it.
daily() { /usr/lib/apt/apt.systemd.daily update && /usr/lib/apt/apt.systemd.daily install; }
$command off
[ "$($command status | head -n 1)" = 'security-updates: off' ] || fail 'not off'
daily
[ "$(versions)" = 'from-elsewhere 1, from-point 1, from-security 1, ' ] || fail "updated while off: $(versions)"
$command on
daily
[ "$(versions)" = 'from-elsewhere 1, from-point 1, from-security 2, ' ] ||
	{ cat /var/log/unattended-upgrades/unattended-upgrades.log >&2; fail "updated: $(versions)"; }
[ "$($command | sed -n 2p)" = "last-done: $(date +%Y-%m-%d)" ] || fail "it says $($command)"

# Another file of apt's settings that says no is not overruled, and that is told.
echo 'APT::Periodic::Unattended-Upgrade "0";' >/etc/apt/apt.conf.d/99local
[ "$($command | head -n 1)" = 'security-updates: off' ] || fail 'on, though 99local says no'
! $command on 2>"$work/log" || fail 'says it is on, though 99local says no'
grep -q 'says otherwise' "$work/log" || fail "it says: $(cat "$work/log")"
rm /etc/apt/apt.conf.d/99local

# Off stays off when Debian's package is configured again, as in an update of it.
$command off
dpkg-reconfigure unattended-upgrades >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'dpkg-reconfigure'; }
[ "$($command | head -n 1)" = 'security-updates: off' ] || fail "on again after an update of unattended-upgrades"
$command on

# systemd takes the additions to Debian's units.
for unit in apt-daily.service apt-daily-upgrade.service apt-daily-upgrade.timer; do
	systemd-analyze cat-config "systemd/system/$unit" 2>/dev/null | grep -q '^# .*10-vesper.conf$' || fail "$unit: 10-vesper.conf isn't read"
	systemd-analyze --man=no verify "/usr/lib/systemd/system/$unit" >"$work/log" 2>&1 || { cat "$work/log" >&2; fail "$unit"; }
	! grep -i vesper "$work/log" || fail "$unit"
done

# An update that was cut off: one package half done, and dpkg's list of triggers full of zeros, with
# which dpkg itself refuses everything.
[ -L /etc/systemd/system/graphical.target.wants/vesper-finish-updates.service ] || fail "nothing finishes an update that was cut off"
[ ! -e /run/vesper-finish-updates ] || fail 'the installation started vesper-finish-updates.service'
systemd-analyze --man=no verify /usr/lib/systemd/system/vesper-finish-updates.service >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'vesper-finish-updates.service'; }
finish=/usr/lib/vesper/finish-updates
! $finish check || fail "something to finish in a whole system: $(dpkg --audit)"
make cut-off 1 "$work/cut"
dpkg --unpack "$work"/cut/*.deb >/dev/null
printf '\0\0\0\0\0\0\0\0' >/var/lib/dpkg/triggers/Unincorp
if dpkg --configure -a >"$work/log" 2>&1; then fail 'dpkg can do that by itself now'; fi
$finish check || fail 'nothing to finish'
$finish >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'not finished'; }
[ -z "$(dpkg --audit)" ] && [ "$(dpkg-query -W -f '${db:Status-Status}' cut-off)" = installed ] || fail "still open: $(dpkg --audit)"
! $finish check || fail 'it would be done again'
grep -q 'libc-bin' "$work/log" || fail "the lost triggers weren't run: $(cat "$work/log")"
dpkg -P cut-off >/dev/null
# How the startup files find out whether the system can start (it runs that in the system's folder).
/usr/lib/systemd/systemd --version >/dev/null || fail 'systemd --version fails'
grep -q ' /usr/lib/systemd/systemd --version ' /usr/share/initramfs-tools/scripts/init-bottom/vesper-finish-updates || fail 'it asks something else'
# The boot menu, as Debian's own scripts make it, for a new kernel without its startup file: the entry
# that is chosen instead has to exist. Not with grub-mkconfig, which wants to know the container's disk.
mkdir -p /boot
for file in vmlinuz-6.1-new vmlinuz-6.0-old initrd.img-6.0-old; do echo x >"/boot/$file"; done
printf '#!/bin/sh\necho disk-id\n' >"$work/probe"
chmod +x "$work/probe"
for part in 10_linux 11_vesper_startable; do
	env pkgdatadir=/usr/share/grub grub_probe="$work/probe" GRUB_DEVICE=/dev/x GRUB_DEVICE_BOOT=/dev/x GRUB_DISTRIBUTOR=Vesper "/etc/grub.d/$part" >>"$work/menu" 2>>"$work/log" ||
		{ cat "$work/log" >&2; fail "$part"; }
done
entry=$(sed -n "s/^  set default='\(.*\)'$/\1/p" "$work/menu")
[ "$entry" = 'gnulinux-advanced-disk-id>gnulinux-6.0-old-advanced-disk-id' ] || { cat "$work/menu" "$work/log" >&2; fail "the menu starts '$entry'"; }
for id in "${entry%>*}" "${entry#*>}"; do grep -q "menuentry_id_option '$id' {" "$work/menu" || fail "the menu has no $id"; done
rm /boot/*6.[01]-*
# The startup files are made again, with the part for a system that can't start.
grep -qx 'activate-noawait update-initramfs' /var/lib/dpkg/info/vesper-updates.triggers || fail "the startup files aren't made again"

# The notice that a restart is needed: on for everybody, and systemd takes it, together with the
# session it belongs to (units that wait for each other only show then).
[ -L /etc/systemd/user/graphical-session.target.wants/vesper-restart-notice.path ] || fail "the restart notice isn't on"
XDG_RUNTIME_DIR=$work systemd-analyze --man=no --user verify graphical-session.target \
	/usr/lib/systemd/user/vesper-restart-notice.path /usr/lib/systemd/user/vesper-restart-notice.service >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'the restart notice'; }
! grep -i vesper "$work/log" || fail 'the restart notice'
for program in notify-send busctl; do command -v "$program" >/dev/null || fail "no $program"; done

sh "$(dirname "$0")/upgrade.sh" "$deb"
apt-get purge -y -qq vesper-updates </dev/null >/dev/null 2>&1
[ ! -e /etc/apt/apt.conf.d/51vesper-security-updates ] || fail 'left behind after purging'
[ ! -L /etc/systemd/user/graphical-session.target.wants/vesper-restart-notice.path ] || fail 'the restart notice is on after purging'
rm -r "$work"
echo 'vesper-updates: ok'
