#!/bin/sh
# vesper-branding.sh FOLDER: install the branding package in FOLDER, update it and Debian's
# base-files, whose os-release it takes the place of, then remove it. As root in a throwaway
# trixie container (it gets a made-up base-files and boot menu); CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-branding_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
chmod 755 "$work"
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
os=/usr/lib/os-release
image=/usr/share/vesper/image.json
diverted_by() { dpkg-divert --listpackage $os; }

# again DEB VERSION OUT [COMMAND]: the same package with another version, changed by COMMAND.
again() {
	rm -rf "$work/tree"
	dpkg-deb -R "$1" "$work/tree"
	sed -i "s/^Version: .*/Version: $2/" "$work/tree/DEBIAN/control"
	(cd "$work/tree" && eval "${4:-:}" &&
		find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | xargs -0 md5sum >DEBIAN/md5sums)
	dpkg-deb --root-owner-group -b "$work/tree" "$3" >/dev/null
}
# Debian's os-release is in its place, as a plain system has it.
debian_again() { # WHAT IT SAYS
	grep -qx "$1" $os && grep -qx ID=debian /etc/os-release || fail "Debian's os-release is not back: $(cat $os)"
	[ -z "$(diverted_by)" ] || fail 'the diversion stayed'
	[ "$(ls /usr/lib/os-release*)" = $os ] || fail "left over: $(ls /usr/lib/os-release*)"
	[ -z "$(dpkg --verify base-files)" ] || fail "base-files' files were changed: $(dpkg --verify base-files)"
}

# A boot menu, whose program only counts how often it is written and with which settings.
cat >/usr/sbin/update-grub <<'FAKE'
#!/bin/sh
if [ -e /etc/default/grub.d/vesper.cfg ]; then echo with; else echo without; fi >>/boot/grub/log
[ ! -e /boot/grub/broken ]
FAKE
chmod +x /usr/sbin/update-grub

# An installation that fails half way (another package has one of its files) changes nothing.
again "$deb" 9 "$work/clash.deb" 'mkdir -p usr/bin && echo x >usr/bin/dpkg'
if dpkg -i "$work/clash.deb" >"$work/log" 2>&1; then fail 'a clash was installed'; fi
grep -q 'trying to overwrite' "$work/log" || { cat "$work/log" >&2; fail 'another failure'; }
debian_again ID=debian
[ ! -e /boot/grub/log ] || fail 'wrote a boot menu where there is none'

# As in an image: the package first, then the file that says which commit it is.
install "$deb"
grep -qx ID=vesper /etc/os-release || fail "os-release is not Vesper's"
if grep '^BUILD_ID=' $os; then fail 'a BUILD_ID from nowhere'; fi
[ ! -e /boot/grub/log ] || fail 'wrote a boot menu where there is none'
mkdir -p /usr/share/vesper
echo '{"version": "0.1", "build_id": "0.1-20260101-g0123456789ab", "commit": "x", "date": "20260101"}' >$image
/usr/lib/vesper/write-os-release
grep -qx 'BUILD_ID="0.1-20260101-g0123456789ab"' $os || fail 'no BUILD_ID'
[ "$(diverted_by)" = vesper-branding ] || fail "diverted by $(diverted_by)"
[ "$(readlink /etc/os-release)" = ../usr/lib/os-release ] || fail '/etc/os-release was changed'
grep -qx ID=debian $os.debian || fail "Debian's os-release is lost"
for package in vesper-branding base-files; do
	[ -z "$(dpkg --verify $package)" ] || fail "$package's files were changed: $(dpkg --verify $package)"
done
[ "$(dpkg-query -W -f '${Conffiles}' vesper-branding | awk 'NF { print $1 }')" = /etc/default/grub.d/vesper.cfg ] ||
	fail 'conffiles'
bad=$(dpkg-query -L vesper-branding | grep -v -e '^/usr' -e '^/etc$' -e '^/etc/default' -e '^/\.$' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

sh "$(dirname "$0")/upgrade.sh" "$deb"
grep -qx ID=debian $os.debian || fail "an upgrade overwrote Debian's os-release: $(cat $os.debian)"
grep -qx 'BUILD_ID="0.1-20260101-g0123456789ab"' $os || fail 'an upgrade lost BUILD_ID'

# An update brings Vesper's new version and keeps the commit the image was built from. It
# writes the boot menu, and goes through if GRUB can't.
mkdir -p /boot/grub
touch /boot/grub/grub.cfg
again "$deb" 9 "$work/new.deb" 'sed -i s/0\\.1/0.2/ usr/share/vesper/os-release'
install "$work/new.deb"
grep -qx 'VERSION_ID="0.2"' $os || fail 'an update of Vesper kept the old os-release'
[ "$(tail -n 1 $os)" = 'BUILD_ID="0.1-20260101-g0123456789ab"' ] || fail "an update of Vesper: $(cat $os)"
[ "$(cat /boot/grub/log)" = with ] || fail "the boot menu was written: $(cat /boot/grub/log)"
touch /boot/grub/broken
install --reinstall "$work/new.deb"
grep -q 'the boot menu keeps its old settings' "$work/log" || fail 'says nothing about a failing update-grub'
rm /boot/grub/broken

# An update of Debian's leaves Vesper's in place, and Debian's new one is kept beside it.
(cd "$work" && apt-get download -qq base-files >/dev/null 2>&1)
again "$(ls "$work"/base-files_*.deb)" 99 "$work/point.deb" 'sed -i "s/^VERSION_ID=.*/VERSION_ID=\"13-new\"/" usr/lib/os-release'
cp $os "$work/before"
install "$work/point.deb"
cmp $os "$work/before" || fail "an update of base-files changed Vesper's os-release"
grep -qx 'VERSION_ID="13-new"' $os.debian || fail "the update of base-files was lost"

# Removed, that newest one of Debian's is back; the setting stays until the package is purged.
: >/boot/grub/log
apt-get remove -y -qq vesper-branding </dev/null >/dev/null 2>&1
debian_again 'VERSION_ID="13-new"'
[ -s /etc/default/grub.d/vesper.cfg ] && [ ! -s /boot/grub/log ] || fail 'removing touched the boot menu'
install "$deb"
grep -qx ID=vesper /etc/os-release || fail 'installed again: not Vesper'
grep -q '^BUILD_ID=' $os || fail 'installed again: no BUILD_ID'
: >/boot/grub/log
apt-get purge -y -qq vesper-branding </dev/null >/dev/null 2>&1
debian_again 'VERSION_ID="13-new"'
[ "$(cat /boot/grub/log)" = without ] || fail "purged, the boot menu was written: $(cat /boot/grub/log)"
left=$(find /usr /etc -iname '*vesper*' ! -path /usr/share/vesper)
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-branding: ok'
