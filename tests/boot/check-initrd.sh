#!/bin/sh
# Check the image's initrd, from the guest's boot report (/usr/lib/vesper/boot-profile,
# which the CI boot test saves as boot-shots/boot-profile.txt): the data-centre network
# cards are out (config/includes.chroot/etc/initramfs-tools/hooks/vesper-trim, which only
# warns when it can't trim), and what ordinary computers boot with is in.
# Usage: check-initrd.sh REPORT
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

# A listing that failed is empty or near it; a real initrd is over 50 MB.
printf '%s\n' "$contents" | awk '/ total \(uncompressed\)$/ { if ($1 + 0 > 50) ok = 1 } END { exit !ok }' ||
	bad 'the listing has no total over 50 MB'
for f in i915 amdgpu nvidia; do
	printf '%s\n' "$contents" | grep -Eq "/firmware/$f\$" || bad "firmware $f is missing"
done
for f in netronome liquidio cxgb4 bnx2x qed; do
	! printf '%s\n' "$contents" | grep -Eq "/firmware/$f\$" || bad "firmware $f is still there"
done
for m in nvme ahci xhci_pci usb_storage e1000e r8169; do
	printf '%s\n' "$modules" | grep -qx "$m yes" || bad "driver $m is missing"
done
for m in nfp liquidio cxgb4 bnx2x qed csiostor; do
	printf '%s\n' "$modules" | grep -qx "$m no" || bad "driver $m is still there, or wasn't looked for"
done

[ -z "$failed" ] || { printf '%s\n' "$contents" "$modules" >&2; exit 1; }
echo 'check-initrd: data-centre network cards are out; disks, USB, common network cards and graphics are in'
