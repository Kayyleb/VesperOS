#!/bin/sh
# check-initrd.sh
#
# Check the image's initrd, from the guest's boot report (/usr/lib/vesper/boot-profile,
# which the CI boot test saves as boot-shots/boot-profile.txt): the data-centre network
# cards are out (src/vesper-startup/usr/share/initramfs-tools/hooks/vesper-trim, which only
# warns when it can't trim), and what ordinary computers boot with is in.
# Usage: check-initrd.sh REPORT
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu

[ "$#" -eq 1 ] || { echo 'usage: check-initrd.sh REPORT' >&2; exit 2; }
[ -f "$1" ] || { echo "check-initrd: no report at $1" >&2; exit 1; }

# The body of section $2 of report $1, without a UART's carriage returns.
section() {
	tr -d '\r' <"$1" | awk -v name="== $2" '
		$0 == name { inside = 1; seen = 1; next }
		inside && /^== / { exit }
		inside { print }
		END { exit !seen }
	'
}

failed=
bad() {
	echo "check-initrd: $*" >&2
	failed=1
}

contents=$(section "$1" initrd-contents) || bad 'the report has no initrd-contents section'
modules=$(section "$1" initrd-modules) || bad 'the report has no initrd-modules section'

# Each section has one part per initrd on the medium (one per kernel), after an "image NAME"
# line. A computer boots with one of them, so each must pass by itself.
names() { printf '%s\n' "$1" | sed -n 's/^image //p'; }
part() { printf '%s\n' "$1" | awk -v name="$2" '$1 == "image" { inside = $2 == name; next } inside'; }
images=$(names "$contents")
if [ -z "$images" ]; then
	bad 'the report names no initrd'
elif [ "$images" != "$(names "$modules")" ]; then
	bad 'the two sections are not about the same initrds'
	images=
elif [ -n "$(printf '%s\n' "$images" | sort | uniq -d)" ]; then
	bad 'an initrd is there twice'
fi

for image in $images; do
	inside=$(part "$contents" "$image")
	drivers=$(part "$modules" "$image")
	# A listing that failed is empty or near it; a real initrd is over 50 MB.
	printf '%s\n' "$inside" | awk '/ total \(uncompressed\)$/ { if ($1 + 0 > 50) ok = 1 } END { exit !ok }' ||
		bad "$image: the listing has no total over 50 MB"
	for f in i915 amdgpu nvidia; do
		printf '%s\n' "$inside" | grep -Eq "/firmware/$f\$" || bad "$image: firmware $f is missing"
	done
	for f in netronome liquidio cxgb4 bnx2x qed; do
		! printf '%s\n' "$inside" | grep -Eq "/firmware/$f\$" || bad "$image: firmware $f is still there"
	done
	for m in nvme ahci xhci_pci usb_storage e1000e r8169 usbhid hid_generic i2c_hid_acpi surface_aggregator_registry surface_hid surface_kbd applespi virtio_input; do
		printf '%s\n' "$drivers" | grep -qx "$m yes" || bad "$image: driver $m is missing"
	done
	for m in nfp liquidio cxgb4 bnx2x qed csiostor; do
		printf '%s\n' "$drivers" | grep -qx "$m no" || bad "$image: driver $m is still there, or wasn't looked for"
	done
done

[ -z "$failed" ] || { printf '%s\n' "$contents" "$modules" >&2; exit 1; }
echo "check-initrd: data-centre network cards are out; disks, USB, keyboards, common network cards and graphics are in ($(echo $images))"
