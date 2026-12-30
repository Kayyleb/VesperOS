#!/bin/sh
# install-neighbour.sh
#
# Make a disk with another system on it, for install-test.sh --beside and --replace.
# Usage: tests/boot/install-neighbour.sh [--old] DISK VALUES SAYS
#
# The disk is laid out as Windows 11 lays out an empty one: an EFI partition of only 100 MB, the
# reserved partition, C: over almost everything, and a recovery partition at the end, so that
# the room for Vesper comes to lie between two that must stay. Windows itself can't be used
# here. In its place, under the names and in the folders Windows uses, is a small program (GRUB
# with its own menu inside). It finds C:, shows a letter that lies there and the checksum of a
# big file beside it, and turns the machine off. So it starts only if the firmware still finds
# it, and says the right thing only if it can still read those two files as they were.
#
# With --old there is a partition of 30 GiB between C: and the recovery partition, with files of
# an old Linux on it: the one to install Vesper in the place of.
#
# DISK is a raw image, 64 GiB, nearly all of it holes. VALUES gets what install-guest.sh
# compares with, as lines for a shell. SAYS gets the two lines the program shows. No root needed.
# Needs sfdisk, mkfs.vfat, mke2fs, mtools, ntfs-3g and grub-mkstandalone with GRUB's modules for
# x86_64-efi (GRUB_MODULES names another folder of them).
#
# Author: Kayyleb
# Created: 2026-12-25
# License: GPL-3.0-or-later
set -eu

old=0
if [ "${1:-}" = --old ]; then old=30720; shift; fi
[ $# = 3 ] || { echo 'usage: install-neighbour.sh [--old] DISK VALUES SAYS' >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
PATH=$PATH:/usr/sbin:/sbin

mib=2048 # sectors
esp=100
reserved=16
recovery=700
whole=65536
windows=$((whole - 2 - esp - reserved - old - recovery))
rm -f "$1"
truncate -s "${whole}M" "$1"
# The old Linux came last, so it has the last number, though it lies before the recovery partition.
linux=
[ "$old" = 0 ] || linux="disk5: size=$((old * mib)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
"
sfdisk --quiet "$1" <<END
label: gpt
disk1: start=$mib, size=$((esp * mib)), type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"
disk2: size=$((reserved * mib)), type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, name="Microsoft reserved partition"
disk3: size=$((windows * mib)), type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="Basic data partition"
${linux}disk4: size=$((recovery * mib)), type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC, attrs="RequiredPartition GUID:63"
END

letter="letter $(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "$letter" >"$work/letter.txt"
head -c 50000000 /dev/urandom >"$work/pictures.bin"
head -c 700000 /dev/urandom >"$work/winre.wim"
head -c 30000 /dev/urandom >"$work/BCD"
head -c 25000000 /dev/urandom >"$work/fonts.bin" # Windows takes about as much.
sum() { sha256sum <"$1" | cut -d ' ' -f 1; }
pictures=$(sum "$work/pictures.bin")

cat >"$work/grub.cfg" <<'END'
search --no-floppy --file --set=root /letter.txt
cat /letter.txt
echo
sha256sum /pictures.bin
echo
sleep 2
halt
END
grub-mkstandalone -O x86_64-efi ${GRUB_MODULES:+-d "$GRUB_MODULES"} -o "$work/bootmgfw.efi" --locales= --fonts= --themes= \
	--modules='part_gpt ntfs search search_fs_file' \
	"boot/grub/grub.cfg=$work/grub.cfg"

# put NUMBER: write $work/part where the partition is.
put() {
	at=$(sfdisk --dump "$1" | sed -n "s/^.*$2 : start= *\([0-9]*\),.*/\1/p")
	dd if="$work/part" of="$1" bs=1M seek=$((at / mib)) conv=notrunc,sparse status=none
	rm "$work/part"
}
truncate -s "${esp}M" "$work/part"
mkfs.vfat -F 32 "$work/part" >/dev/null
MTOOLS_SKIP_CHECK=1
export MTOOLS_SKIP_CHECK
mmd -i "$work/part" ::/EFI ::/EFI/Microsoft ::/EFI/Microsoft/Boot ::/EFI/Boot
mcopy -i "$work/part" "$work/bootmgfw.efi" "$work/BCD" "$work/fonts.bin" ::/EFI/Microsoft/Boot/
mcopy -i "$work/part" "$work/bootmgfw.efi" ::/EFI/Boot/bootx64.efi
put "$1" 1
# ntfs NUMBER MIB LABEL FILE...
ntfs() {
	disk=$1 number=$2 size=$3 label=$4
	shift 4
	truncate -s "${size}M" "$work/part"
	mkntfs -q -Q -F -L "$label" "$work/part" >"$work/said" 2>&1 || { cat "$work/said" >&2; exit 1; }
	for file; do ntfscp -q "$work/part" "$work/$file" "/$file"; done
	put "$disk" "$number"
}
ntfs "$1" 3 "$windows" Windows letter.txt pictures.bin
ntfs "$1" 4 "$recovery" Recovery winre.wim
if [ "$old" != 0 ]; then
	mkdir -p "$work/linux/etc" "$work/linux/home/somebody"
	echo 'PRETTY_NAME="An old Linux"' >"$work/linux/etc/os-release"
	echo 'nobody needs this any more' >"$work/linux/home/somebody/notes.txt"
	truncate -s "${old}M" "$work/part"
	mke2fs -q -t ext4 -L old-linux -d "$work/linux" "$work/part"
	put "$1" 5
fi

{
	# A line each: number, start, size and the rest, without spaces.
	echo "neighbour_table='$(sfdisk --dump "$1" | sed -n 's/^.*\([0-9]\) : /\1,/p' | tr -d ' ')'"
	echo "neighbour_efi='$(sum "$work/bootmgfw.efi")  EFI/Boot/bootx64.efi
$(sum "$work/bootmgfw.efi")  EFI/Microsoft/Boot/bootmgfw.efi
$(sum "$work/BCD")  EFI/Microsoft/Boot/BCD
$(sum "$work/fonts.bin")  EFI/Microsoft/Boot/fonts.bin'"
	echo "neighbour_windows='$(sum "$work/letter.txt")  letter.txt
$pictures  pictures.bin'"
	[ "$old" = 0 ] || echo 'neighbour_old=5'
	echo "neighbour_recovery='$(sum "$work/winre.wim")  winre.wim'"
} >"$2"
printf '%s\n%s\n' "$letter" "$pictures" >"$3"
