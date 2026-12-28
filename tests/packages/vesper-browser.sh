#!/bin/sh
# vesper-browser.sh FOLDER: install the package in FOLDER, and see that there is one launcher
# entry for the browser at every moment: before Brave is there, with it, when its installation
# was cut short, after its removal, and Brave's own when this package is removed. Brave's two
# packages are stand-ins with the files that matter, so nothing is downloaded from Brave. As
# root in a throwaway trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-browser_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
entry=/usr/share/applications/brave-origin.desktop
stand_in=/usr/share/vesper/browser/brave-origin.desktop
key=/usr/share/keyrings/brave-browser-archive-keyring.gpg
source=/etc/apt/sources.list.d/brave-browser-release.sources

# package NAME VERSION [COMMAND]: an empty package, filled by COMMAND.
package() {
	rm -rf "$work/tree"
	mkdir -p "$work/tree/DEBIAN"
	printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' "$1" "$2" \
		>"$work/tree/DEBIAN/control"
	(cd "$work/tree" && eval "${3:-:}")
	dpkg-deb -b --root-owner-group "$work/tree" "$work/$1_$2.deb" >/dev/null
}
package brave-keyring 1 'mkdir -p usr/share/keyrings; echo newer >usr/share/keyrings/brave-browser-archive-keyring.gpg'
brave() { # VERSION [ITS POSTINST'S LAST LINE]
	package brave-origin "$1" '
		mkdir -p usr/bin usr/share/applications opt/brave.com/brave-origin
		echo program >opt/brave.com/brave-origin/brave
		printf "#!/bin/sh\necho brave\n" >usr/bin/brave-origin-stable; chmod 755 usr/bin/brave-origin-stable
		printf "[Desktop Entry]\nType=Application\nName=Brave Origin\nExec=/usr/bin/brave-origin-stable %%U\nX-Version='"$1"'\n" \
			>usr/share/applications/brave-origin.desktop
		echo "Depends: brave-keyring" >>DEBIAN/control
		printf "#!/bin/sh\nset -e\nupdate-alternatives --install /usr/bin/x-www-browser x-www-browser /usr/bin/brave-origin-stable 201\n'"${2:-}"'\n" >DEBIAN/postinst
		printf "#!/bin/sh\n[ \"\$1\" = upgrade ] || update-alternatives --remove x-www-browser /usr/bin/brave-origin-stable\n" >DEBIAN/prerm
		chmod 755 DEBIAN/postinst DEBIAN/prerm'
}
brave 1
brave 2
brave 3 'exit 1'
shows() { # stand-in | VERSION | nothing, WHEN
	if [ ! -e $entry ]; then got=nothing; elif cmp -s $entry $stand_in; then got=stand-in; else got=$(sed -n 's/^X-Version=//p' $entry); fi
	[ "$got" = "$1" ] || fail "$2: the launcher's entry is '$got', not '$1'"
	[ "$(find /usr/share/applications /usr/local/share -name '*brave*' 2>/dev/null)" = "$([ "$1" = nothing ] || echo $entry)" ] ||
		fail "$2: other entries too: $(find /usr/share/applications /usr/local/share -name '*brave*')"
}

install "$deb"
[ -z "$(dpkg --verify vesper-browser)" ] || fail "files differ from the package's"
shows stand-in 'installed'
[ "$(readlink -f /usr/bin/x-www-browser)" = /usr/bin/vesper-browser ] || fail 'x-www-browser is not vesper-browser'
cmp $key /usr/share/vesper/browser/brave-browser-archive-keyring.gpg || fail "Brave's key is not in its place"
grep -qx "Signed-By: $key" $source || fail "Brave's software source names another key"
apt-get update --print-uris | grep -q "^'https://brave-browser-apt-release.s3.brave.com/" || fail "apt does not know Brave's software source"
# Installing the package must never start the service: that would install Brave unasked.
if dpkg-deb --ctrl-tarfile "$deb" | tar -xO ./postinst | grep -v 'systemctl daemon-reload' | grep -E 'deb-systemd|systemctl'; then fail 'the postinst starts something'; fi
if grep '^\[Install\]' /usr/lib/systemd/system/vesper-browser-install.service; then fail 'the service could start at boot'; fi

sh "$(dirname "$0")/upgrade.sh" "$deb"
shows stand-in 'upgraded'

# Brave comes, through apt as in real life, then a newer one, then one whose setup fails.
install "$work/brave-keyring_1.deb" "$work/brave-origin_1.deb"
shows 1 'with Brave'
[ "$(cat $key)" = newer ] || fail "the key is not brave-keyring's"
[ "$(readlink -f /usr/bin/x-www-browser)" = /usr/bin/brave-origin-stable ] || fail 'links do not go to Brave'
[ "$(HOME=$work vesper-browser)" = brave ] || fail 'vesper-browser does not open Brave'
install "$work/brave-origin_2.deb"
shows 2 'with a newer Brave'
[ -z "$(dpkg --verify brave-origin)$(dpkg --verify vesper-browser)" ] || fail 'changed files'
if apt-get install -y -qq "$work/brave-origin_3.deb" </dev/null >"$work/log" 2>&1; then fail 'the broken Brave was installed'; fi
shows stand-in "Brave's update cut short"
install "$work/brave-origin_2.deb" --allow-downgrades
shows 2 'repaired'
# Brave removed and installed with dpkg alone, which runs nothing of apt's.
dpkg -r brave-origin >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'dpkg -r'; }
shows stand-in 'Brave removed with dpkg'
dpkg -i "$work/brave-origin_2.deb" >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'dpkg -i'; }
shows 2 'Brave installed with dpkg'
# An update of this package while Brave is there: Brave keeps its key and its entry.
sh "$(dirname "$0")/upgrade.sh" "$deb"
shows 2 'upgraded with Brave'
[ "$(cat $key)" = newer ] || fail "the update replaced brave-keyring's key"

# Without this package, Brave is as it brought itself; with it again, nothing changes for people.
apt-get remove -y -qq vesper-browser </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing'; }
[ "$(sed -n 's/^X-Version=//p' $entry)" = 2 ] && [ -z "$(dpkg --verify brave-origin)" ] || fail "removed: Brave's own entry is not back"
[ ! -e /usr/share/vesper/browser ] && [ -z "$(dpkg-divert --list | grep vesper-browser)" ] || fail 'removed: something stayed'
install "$deb"
shows 2 'installed when Brave was there'

# Brave goes for good, and its key with it. The entry comes back, and so does the way to install it.
apt-get purge -y -qq brave-origin brave-keyring </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing Brave'; }
shows stand-in 'Brave removed'
cmp $key /usr/share/vesper/browser/brave-browser-archive-keyring.gpg || fail "Brave's source stays, but its key is gone"
[ "$(readlink -f /usr/bin/x-www-browser)" = /usr/bin/vesper-browser ] || fail 'Brave removed: links go nowhere'

# Installed where another browser is: the entry is there all the same, and an update leaves it.
printf '#!/bin/sh\n' >/usr/bin/other-browser; chmod 755 /usr/bin/other-browser
update-alternatives --install /usr/bin/x-www-browser x-www-browser /usr/bin/other-browser 100 >/dev/null
apt-get remove -y -qq vesper-browser </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'removing'; }
shows nothing 'removed, without Brave'
install "$deb"
shows stand-in 'installed beside another browser'
install --reinstall "$deb"
shows stand-in 'updated beside another browser'
update-alternatives --remove x-www-browser /usr/bin/other-browser >/dev/null
rm /usr/bin/other-browser

# A failed installation changes nothing.
apt-get purge -y -qq vesper-browser </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'purging'; }
shows nothing 'purged'
[ ! -e $key ] && [ ! -e $source ] && [ ! -e /etc/apt/apt.conf.d/90vesper-browser ] || fail 'purged: something stayed'
[ ! -e /etc/alternatives/x-www-browser ] || fail 'purged: links still go to vesper-browser'
install "$work/brave-keyring_1.deb" "$work/brave-origin_1.deb"
dpkg-deb -R "$deb" "$work/clash"
echo x >"$work/clash/usr/bin/dpkg"
dpkg-deb -b --root-owner-group "$work/clash" "$work/clash.deb" >/dev/null
if dpkg -i "$work/clash.deb" >"$work/log" 2>&1; then fail 'a clash was installed'; fi
grep -q 'trying to overwrite' "$work/log" || { cat "$work/log" >&2; fail 'another failure'; }
[ -z "$(dpkg --verify brave-origin)" ] && [ -z "$(dpkg-divert --list | grep vesper-browser)" ] || fail 'a failed installation changed something'
rm -r "$work"
echo 'vesper-browser: ok'
