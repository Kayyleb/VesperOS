#!/bin/sh
# vesper-startup-screen.sh FOLDER: install the startup screen's package in FOLDER beside
# Debian's Plymouth, look into the startup files made with it, update both, choose another
# theme, and remove it. As root in a throwaway trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-startup-screen_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
chmod 755 "$work"
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
defaults=/usr/share/plymouth/plymouthd.defaults
theme=/usr/share/plymouth/themes/vesper

# A kernel without modules, for the startup files to be made for.
install initramfs-tools
version=6.0.0-test
mkdir -p /lib/modules/$version /boot
touch /lib/modules/$version/modules.order /lib/modules/$version/modules.builtin /boot/vmlinuz-$version
sed -i 's/^MODULES=.*/MODULES=list/' /etc/initramfs-tools/initramfs.conf
update-initramfs -c -k $version >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'no startup files to begin with'; }
listed() { lsinitramfs /boot/initrd.img-$version | sort >"$work/listed"; }

install "$deb"
[ "$(plymouth-set-default-theme)" = vesper ] || fail "the theme is $(plymouth-set-default-theme)"
[ -z "$(dpkg --verify vesper-startup-screen)$(dpkg --verify plymouth)" ] || fail 'files were changed'
[ "$(dpkg-divert --listpackage $defaults)" = vesper-startup-screen ] || fail "Debian's file is not kept aside"
# The same settings as Debian's, but for the theme.
settings() { sed -n '/^[^#[]*=/p' "$1" | grep -v '^Theme=' | sort; }
settings $defaults.debian >"$work/debian"
settings $defaults | diff "$work/debian" - || fail "other settings than Debian's"
[ -z "$(dpkg-query -W -f '${Conffiles}' vesper-startup-screen)" ] || fail 'conffiles'

# The script knows cryptsetup by its words.
(cd "$work" && apt-get download -qq cryptsetup cryptsetup-initramfs >/dev/null 2>&1)
for package in "$work"/cryptsetup*.deb; do dpkg-deb -x "$package" "$work/cryptsetup"; done
# says FILE WORDS
says() {
	grep -Fq "\"$2\"" $theme/vesper.script || fail "the script doesn't look for: $2"
	grep -Fq "$2" "$work/cryptsetup/usr/$1" || fail "cryptsetup's $1 doesn't say: $2"
}
says lib/cryptsetup/functions 'unlock disk'
for words in 'bad password' 'set up successfully' 'Waiting for encrypted source'; do
	says share/initramfs-tools/scripts/local-top/cryptroot "$words"
done

# The startup files were made again, and have everything the screen needs.
listed
for file in ${theme#/}/vesper.script ${theme#/}/vesper.plymouth usr/share/fonts/opentype/inter/Inter-Regular.otf; do
	grep -qx "$file" "$work/listed" || fail "not in the startup files: $file"
done
grep -q '/plymouth/script.so$' "$work/listed" && grep -q '/plymouth/label-pango.so$' "$work/listed" ||
	fail 'Plymouth cannot run the script or write in the startup files'
for size in 1 1.5 2 3; do
	for name in dot field root star; do
		grep -qx "${theme#/}/$name-$size.png" "$work/listed" || fail "not in the startup files: $name-$size.png"
	done
done

sh "$(dirname "$0")/upgrade.sh" "$deb"
# A new plymouth of Debian's (with the same version: plymouth-label wants exactly that) is kept
# beside Vesper's file.
(cd "$work" && apt-get download -qq plymouth >/dev/null 2>&1)
dpkg-deb -R "$work"/plymouth_*.deb "$work/tree"
echo '# new' >>"$work/tree$defaults"
(cd "$work/tree" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | xargs -0 md5sum >DEBIAN/md5sums)
dpkg-deb --root-owner-group -b "$work/tree" "$work/new.deb" >/dev/null
dpkg -i "$work/new.deb" >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
[ "$(plymouth-set-default-theme)" = vesper ] || fail 'an update of plymouth changed the theme'
grep -qx '# new' $defaults.debian || fail 'the update of plymouth was lost'

# Somebody's own choice wins.
printf '[Daemon]\nTheme=tribar\n' >/etc/plymouth/plymouthd.conf
[ "$(plymouth-set-default-theme)" = tribar ] || fail "another theme can't be chosen"
rm /etc/plymouth/plymouthd.conf

apt-get purge -y -qq vesper-startup-screen </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; fail 'cannot be removed'; }
grep -qx '# new' $defaults && [ ! -e $defaults.debian ] || fail "Debian's file is not back"
[ -z "$(dpkg-divert --listpackage $defaults)" ] || fail 'the diversion stayed'
listed
if grep vesper "$work/listed"; then fail 'the startup files still have the screen'; fi
left=$(find /usr /etc -iname '*vesper*')
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-startup-screen: ok'
