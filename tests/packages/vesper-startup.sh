#!/bin/sh
# vesper-startup.sh FOLDER: install the package in FOLDER beside a real kernel, and look into
# the startup file (initrd) that Debian's tools make: with the package, after an update of it,
# after an update with a mistake in it, and without it again. As root in a throwaway trixie
# container (it gets a kernel); CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-startup_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
apt_() { apt-get "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }
install() { apt_ install -y -qq --no-install-recommends "$@"; }

# again VERSION OUT COMMAND: the same package with another version, changed by COMMAND.
again() {
	rm -rf "$work/tree"
	dpkg-deb -R "$deb" "$work/tree"
	sed -i "s/^Version: .*/Version: $1/" "$work/tree/DEBIAN/control"
	(cd "$work/tree" && eval "$3" &&
		find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | xargs -0 md5sum >DEBIAN/md5sums)
	dpkg-deb --root-owner-group -b "$work/tree" "$2" >/dev/null
}
has() { lsinitramfs "$initrd" >"$work/list" && grep -Eq "$1" "$work/list"; }
card='/(cxgb4|bnx2x|qed)\.ko' # three of the network cards left out
keyboard='/virtio_input\.ko'

install initramfs-tools "linux-image-$(dpkg --print-architecture)"
initrd=$(ls /boot/initrd.img-*)
[ -f "$initrd" ] || fail "not one initrd: $initrd"
has "$card" || fail "Debian's initrd has none of the cards: nothing to test"
if has "$keyboard"; then fail "Debian's initrd has the keyboard: nothing to test"; fi

# Hooks that ask for every network driver: ours still has the last word. The first is like
# live-boot's, which knows nothing of prereqs and prints its progress; the words count as names
# of hooks it needs, so it comes late. The others are ones that mkinitramfs skips: one switched
# off, and one with a mistake.
hooks=/usr/share/initramfs-tools/hooks
printf '%s\n' '#!/bin/sh' 'echo "live-boot: core filesystems"' '. /usr/share/initramfs-tools/hook-functions' 'auto_add_modules net' >$hooks/live
printf '%s\n' '#!/bin/sh' '[ "$1" != prereqs ] || exit 0' '. /usr/share/initramfs-tools/hook-functions' 'auto_add_modules net' >$hooks/zzz
printf '%s\n' '#!/bin/sh' 'exit 1' >$hooks/off
printf '%s\n' '#!/bin/sh' 'if then' >$hooks/broken
chmod 755 $hooks/live $hooks/zzz $hooks/broken

# Every installation makes it again, with both hooks and without a word from them.
install "$deb"
if grep '^W: vesper' "$work/log"; then fail 'a hook has a problem'; fi
if has "$card"; then fail "the cards are in the initrd: $(grep -E "$card" "$work/list")"; fi
has "$keyboard" || fail 'the keyboard is not in the initrd'
has '/(e1000e|igb|r8169|virtio_net)\.ko' || fail 'ordinary network cards are not in the initrd'
[ -z "$(dpkg --verify vesper-startup)" ] || fail 'changed files'
[ "$(dpkg-query -W -f '${Conffiles}' vesper-startup | awk 'NF { print $1 }')" = /etc/apt/apt.conf.d/91vesper-efi-fallback ] ||
	fail 'conffiles'
# Here is no EFI partition: nothing to do, and nothing to say.
[ -z "$(/usr/lib/vesper/efi-fallback refresh 2>&1)" ] || fail 'efi-fallback refresh'

sh "$(dirname "$0")/upgrade.sh" "$deb"

# dracut takes initramfs-tools' place, but not this package's: the boot loader's copy needs it.
apt-get install -s --no-install-recommends dracut >"$work/log" || fail "can't try dracut"
grep -q '^Remv initramfs-tools ' "$work/log" || fail "dracut doesn't remove initramfs-tools: nothing to test"
if grep '^Remv vesper-startup' "$work/log"; then fail 'dracut would remove the package'; fi

# An update that changes a hook reaches the initrd by itself.
hook=usr/share/initramfs-tools/hooks/vesper-keyboard
again 9 "$work/new.deb" "echo 'echo new >\"\$DESTDIR/vesper-new\"' >>$hook"
install "$work/new.deb"
has '^vesper-new$' || fail 'an update of a hook is not in the initrd'

# One with a mistake says so, and the computer still starts from the initrd it has.
cksum <"$initrd" >"$work/before"
again 10 "$work/broken.deb" "echo 'exit 1' >>$hook"
if apt-get install -y -qq "$work/broken.deb" </dev/null >"$work/log" 2>&1; then fail 'a broken hook went unnoticed'; fi
grep -q 'vesper-keyboard' "$work/log" || { cat "$work/log" >&2; fail 'another failure'; }
[ "$(cksum <"$initrd")" = "$(cat "$work/before")" ] || fail 'a broken hook changed the initrd'
# The next update repairs it.
again 11 "$work/repaired.deb" :
install "$work/repaired.deb"
has "$keyboard" && ! has '^vesper-new$' || fail 'not repaired by the next update'
[ -z "$(dpkg --audit)" ] || fail "not set up: $(dpkg --audit)"

rm $hooks/live $hooks/zzz $hooks/off $hooks/broken

# Removed: Debian's own initrd again. apt's setting stays until the package is purged, and does nothing.
apt_ remove -y -qq vesper-startup
has "$card" && ! has "$keyboard" || fail "removed: the initrd is not Debian's"
[ -e /etc/apt/apt.conf.d/91vesper-efi-fallback ] || fail 'removed: a conffile is gone'
apt_ install -y -qq --reinstall hostname
if grep -i 'vesper\|not found' "$work/log"; then fail "removed: apt runs what isn't there"; fi
apt_ purge -y -qq vesper-startup
left=$(find /etc /usr /var/lib -name '*vesper*' ! -path '/var/lib/dpkg/*')
[ -z "$left" ] || fail "left behind: $left"
rm -r "$work"
echo 'vesper-startup: ok'
