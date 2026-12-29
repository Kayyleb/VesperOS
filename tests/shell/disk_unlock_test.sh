#!/bin/sh
# disk_unlock_test.sh
#
# usr/lib/vesper/disk-unlock, the installer's steps for an encrypted disk, on made-up systems.
# The initrd is a folder here, which a stand-in for unmkinitramfs "unpacks".
#
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
script=$PWD/config/includes.chroot/usr/lib/vesper/disk-unlock
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

mkdir "$work/bin"
cat >"$work/bin/stub" <<'SH'
#!/bin/sh
case "${0##*/} $*" in
'findmnt -nvro SOURCE /') echo "$ROOT_SOURCE" ;;
"lsblk -ndro TYPE $ROOT_SOURCE") echo "$ROOT_TYPE" ;;
"mountpoint -q $VESPER_ROOT/boot") [ -z "${NO_BOOT:-}" ] ;;
"unmkinitramfs $VESPER_ROOT/boot/initrd.img-"*) [ -z "${BAD_IMAGE:-}" ] && cp -R "$INITRDS/${1##*/}" "$2" ;;
*) echo "unexpected: ${0##*/} $*" >&2; exit 99 ;;
esac
SH
chmod +x "$work/bin/stub"
for tool in findmnt lsblk mountpoint unmkinitramfs; do ln -s stub "$work/bin/$tool"; done
export VESPER_ROOT="$work/a root" INITRDS="$work/initrds"
line='luks-1 UUID=9581b981-df2a-45f5-91af-bdb935f43533 none luks,discard,tries=0'

# initrd NAME [FOLDER]: one that can open the disk, below FOLDER.
initrd() {
	touch "$VESPER_ROOT/boot/$1"
	at=$INITRDS/$1/${2:-}
	mkdir -p "$at/cryptroot" "$at/scripts/local-top" "$at/usr/sbin" "$at/usr/lib/cryptsetup" "$at/usr/bin"
	for file in scripts/local-top/cryptroot usr/sbin/cryptsetup usr/lib/cryptsetup/askpass usr/bin/setupcon; do
		echo x >"$at/$file"
	done
	echo "$line" >"$at/cryptroot/crypttab"
}
# As Calamares 3.3.14 leaves it with an unencrypted /boot: no options for /.
new_system() {
	rm -rf "$VESPER_ROOT" "$INITRDS"
	mkdir -p "$VESPER_ROOT/etc" "$VESPER_ROOT/boot" "$VESPER_ROOT/var/tmp" "$INITRDS"
	cat >"$VESPER_ROOT/etc/crypttab" <<'EOF'
# /etc/crypttab: mappings for encrypted partitions.
# <name>               <device>                         <password> <options>
luks-1                UUID=9581b981-df2a-45f5-91af-bdb935f43533     none 
luks-10               UUID=0f2c0000-df2a-45f5-91af-bdb935f43533     none luks,discard
EOF
	initrd initrd.img-6.12
	mkdir "$INITRDS/initrd.img-6.12-early" # not in /boot
	initrd initrd.img-6.13 main
	mkdir -p "$INITRDS/initrd.img-6.13/early/kernel"
}
step() {
	env PATH="$work/bin:$PATH" ROOT_SOURCE=/dev/mapper/luks-1 ROOT_TYPE=crypt "$@" >"$work/said" 2>&1
}
completed() { step sh "$script" crypttab || fail "crypttab: $(cat "$work/said")"; }
# refused MESSAGE COMMAND...
refused() {
	message=$1
	shift
	if step "$@"; then fail "accepted: $message"; fi
	grep -Fq "$message" "$work/said" || fail "another reason than \"$message\": $(cat "$work/said")"
	[ -z "$(ls "$VESPER_ROOT/var/tmp" 2>/dev/null)" ] || fail "$message: left its files"
}

new_system
cp "$VESPER_ROOT/etc/crypttab" "$work/before"
refused 'is not complete' sh "$script" check
completed
sed "s/^luks-1 .*/$line/" "$work/before" >"$work/expected"
diff "$work/expected" "$VESPER_ROOT/etc/crypttab" || fail 'crypttab: not only the options of / changed'
completed
diff "$work/expected" "$VESPER_ROOT/etc/crypttab" || fail 'crypttab: a second run changed something'
[ "$(ls "$VESPER_ROOT/etc")" = crypttab ] || fail 'crypttab: left a file'
step sh "$script" check || fail "a good system: $(cat "$work/said")"
[ -z "$(ls "$VESPER_ROOT/var/tmp")" ] || fail 'check left its files'

# Not encrypted: nothing to do, whatever is there.
new_system
rm -r "${VESPER_ROOT:?}/boot" "${VESPER_ROOT:?}/etc/crypttab"
for command in crypttab check; do
	step ROOT_SOURCE=/dev/vda3 ROOT_TYPE=part sh "$script" "$command" || fail "$command, not encrypted: $(cat "$work/said")"
done
refused 'cannot tell where / is' ROOT_SOURCE= sh "$script" check
refused 'cannot tell what' ROOT_TYPE= sh "$script" crypttab
refused usage sh "$script"
refused usage sh "$script" other

# Lines that are not the one Calamares writes for this layout.
for wrong in 'luks-2 UUID=95 none' 'luks-1 UUID=95 /crypto_keyfile.bin luks' 'luks-1 /dev/vda3 none' \
	'luks-1 UUID=95 none luks extra' '# luks-1 UUID=95 none'; do
	new_system
	echo "$wrong" >"$VESPER_ROOT/etc/crypttab"
	refused 'no single line for luks-1' sh "$script" crypttab
	[ "$(cat "$VESPER_ROOT/etc/crypttab")" = "$wrong" ] || fail "changed: $wrong"
done
new_system
echo "$line" >>"$VESPER_ROOT/etc/crypttab"
refused 'no single line for luks-1' sh "$script" crypttab

# broken MESSAGE COMMAND: check must refuse after COMMAND, run in the folder with both.
broken() {
	new_system
	completed
	(cd "$work" && eval "$2")
	refused "$1" ${3:+"$3"} sh "$script" check
}
broken 'a key to the disk in /crypto_keyfile.bin' 'touch "a root/crypto_keyfile.bin"'
broken '/boot is not a partition' : NO_BOOT=yes
broken 'cannot read' : BAD_IMAGE=yes
broken 'no initrd in /boot' 'rm "a root/boot/"*'
for file in cryptroot/crypttab scripts/local-top/cryptroot usr/sbin/cryptsetup usr/lib/cryptsetup/askpass usr/bin/setupcon; do
	broken "has no $file" "rm initrds/initrd.img-6.12/$file"
	broken "initrd.img-6.13 has no $file" ": >initrds/initrd.img-6.13/main/$file"
done
broken 'does not say how to open luks-1' 'sed "s/,discard//" initrds/initrd.img-6.12/cryptroot/crypttab >x; cp x initrds/initrd.img-6.12/cryptroot/crypttab'
broken 'does not say how to open luks-1' 'sed "s/,tries=0//" initrds/initrd.img-6.12/cryptroot/crypttab >x; cp x initrds/initrd.img-6.12/cryptroot/crypttab'
broken 'does not say how to open luks-1' 'echo "luks-2 UUID=95 none luks,discard" >initrds/initrd.img-6.13/main/cryptroot/crypttab'
broken 'has a key to the disk' 'touch initrds/initrd.img-6.13/main/crypto_keyfile.bin'
broken 'has a key to the disk' 'mkdir initrds/initrd.img-6.12/cryptroot/keyfiles; touch initrds/initrd.img-6.12/cryptroot/keyfiles/luks-1.key'
echo 'PASS: disk-unlock completes crypttab and refuses a disk that could not be opened'
