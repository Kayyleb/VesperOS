#!/bin/sh
# initrd_trim_test.sh
#
# vesper-trim (initramfs-tools hook): data-centre NIC drivers, every module that depends
# on one, and their firmware leave the initrd; everything else stays.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/src/vesper-startup/usr/share/initramfs-tools/hooks/vesper-trim
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$hook" ] || fail "$hook is not executable"
# Last of the hooks in its folder, so it names all the others, and not itself.
mkdir "$work/hooks"
cp "$hook" "$work/hooks/"
touch "$work/hooks/live" "$work/hooks/zzz" "$work/hooks/zzz~" "$work/hooks/a name" "$work/hooks/off" "$work/hooks/README"
echo 'if then' >"$work/hooks/broken"
mkdir "$work/hooks/folder"
chmod 755 "$work/hooks"/*
chmod 644 "$work/hooks/off" "$work/hooks/README"
# mkinitramfs runs what is named, so nothing may be named that it would skip.
[ "$(sh "$work/hooks/vesper-trim" prereqs)" = 'live zzz ' ] || fail "prereqs: $(sh "$work/hooks/vesper-trim" prereqs)"
[ "$(mkdir "$work/alone" && cp "$hook" "$work/alone/" && sh "$work/alone/vesper-trim" prereqs)" = '' ] || fail 'prereqs, alone'

v=6.12.0-test
e=kernel/drivers/net/ethernet
# A fake host module tree (modules.dep) and initrd (DESTDIR, merged /usr).
host=$work/host/$v
dest=$work/initrd
mods=$dest/usr/lib/modules/$v
mkdir -p "$host" "$mods" "$dest/usr/lib/firmware"
ln -s usr/lib "$dest/lib"
# uses-qedf comes before qedf, so finding it takes a second pass.
cat >"$host/modules.dep" <<EOF
$e/netronome/nfp/nfp.ko.xz:
$e/cavium/liquidio/liquidio-core.ko.xz:
$e/chelsio/cxgb4/cxgb4.ko.xz:
$e/chelsio/cxgb3/cxgb3.ko.xz:
kernel/drivers/scsi/csiostor/csiostor.ko.xz:
kernel/drivers/scsi/cxgbi/cxgb4i/cxgb4i.ko.xz: kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz $e/chelsio/cxgb4/cxgb4.ko.xz
kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz:
$e/qlogic/qed/qed.ko.xz:
$e/qlogic/qede/qede.ko.xz: $e/qlogic/qed/qed.ko.xz
kernel/drivers/test/uses_qedf.ko.xz: kernel/drivers/scsi/qedf/qedf.ko.xz
kernel/drivers/scsi/qedf/qedf.ko.xz: $e/qlogic/qed/qed.ko.xz
$e/qlogic/qla3xxx.ko.xz:
$e/qlogic/qedx/qedx.ko.xz:
$e/intel/e1000e/e1000e.ko.xz:
$e/intel/igb/igb.ko.xz:
$e/realtek/r8169.ko.xz:
$e/broadcom/tg3.ko.xz:
$e/broadcom/bnx2x/bnx2x.ko.xz:
kernel/drivers/nvme/host/nvme.ko.xz:
EOF
# fill: every module and firmware folder in the initrd, as before the hook.
fill() {
	cut -d: -f1 "$host/modules.dep" | while read -r m; do
		mkdir -p "$mods/$(dirname "$m")"
		: >"$mods/$m"
	done
	for f in netronome liquidio cxgb4 bnx2x qed i915 amdgpu nvidia rtl_nic; do
		mkdir -p "$dest/usr/lib/firmware/$f"
		: >"$dest/usr/lib/firmware/$f/blob.bin"
	done
}
fill

# mkinitramfs's queue of modules still to copy, as hooks before this one left it.
queue=$work/queue
# liquidio_core is liquidio-core.ko by its other spelling.
printf '%s\n' =drivers/net/ethernet =drivers/scsi/ qed uses-qedf liquidio_core ext4 =drivers/nvme e1000e >"$queue"

DESTDIR=$dest version=$v MODULESDIR=$host __MODULES_TO_ADD=$queue sh "$hook" || fail 'hook failed'

# The ethernet folder becomes its kept modules; scsi keeps libcxgbi only; removed names
# go ("uses-qedf" is uses_qedf); entries covering nothing removed stay as they were.
got=$(sort "$queue" | tr '\n' ' ')
want=$(printf '%s\n' qla3xxx qedx e1000e igb r8169 tg3 libcxgbi ext4 =drivers/nvme e1000e | sort | tr '\n' ' ')
[ "$got" = "$want" ] || fail "queue was: $got; expected: $want"
[ ! -e "$queue.vesper" ] || fail 'the temporary queue file was left behind'

for m in $e/netronome/nfp/nfp.ko.xz $e/cavium/liquidio/liquidio-core.ko.xz $e/chelsio/cxgb4/cxgb4.ko.xz \
	kernel/drivers/scsi/cxgbi/cxgb4i/cxgb4i.ko.xz $e/qlogic/qed/qed.ko.xz \
	$e/qlogic/qede/qede.ko.xz kernel/drivers/scsi/qedf/qedf.ko.xz \
	kernel/drivers/test/uses_qedf.ko.xz $e/broadcom/bnx2x/bnx2x.ko.xz \
	$e/chelsio/cxgb3/cxgb3.ko.xz kernel/drivers/scsi/csiostor/csiostor.ko.xz; do
	[ ! -e "$mods/$m" ] || fail "$m should be gone"
done
for m in kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz $e/qlogic/qla3xxx.ko.xz \
	$e/qlogic/qedx/qedx.ko.xz $e/intel/e1000e/e1000e.ko.xz $e/broadcom/tg3.ko.xz \
	$e/intel/igb/igb.ko.xz $e/realtek/r8169.ko.xz kernel/drivers/nvme/host/nvme.ko.xz; do
	[ -e "$mods/$m" ] || fail "$m should stay"
done
for f in netronome liquidio cxgb4 bnx2x qed; do
	[ ! -e "$dest/usr/lib/firmware/$f" ] || fail "firmware $f should be gone"
done
# NVIDIA's stays until it is tested on such a card (owner).
for f in i915 amdgpu nvidia rtl_nic; do
	[ -e "$dest/usr/lib/firmware/$f/blob.bin" ] || fail "firmware $f should stay"
done
[ -L "$dest/lib" ] || fail 'the /lib link was removed'

# Again on the trimmed tree: still succeeds (initramfs can be rebuilt).
: >"$work/empty-queue"
DESTDIR=$dest version=$v MODULESDIR=$host __MODULES_TO_ADD=$work/empty-queue sh "$hook" || fail 'second run failed'

# A split-/usr initrd: modules and firmware under /lib.
dest2=$work/initrd2
mkdir -p "$dest2/lib/modules/$v/$e/netronome/nfp" "$dest2/lib/firmware/netronome" "$dest2/lib/firmware/i915"
: >"$dest2/lib/modules/$v/$e/netronome/nfp/nfp.ko.xz"
DESTDIR=$dest2 version=$v MODULESDIR=$host __MODULES_TO_ADD=$work/empty-queue sh "$hook" || fail 'hook failed on split /usr'
[ ! -e "$dest2/lib/modules/$v/$e/netronome/nfp/nfp.ko.xz" ] || fail 'split /usr: nfp should be gone'
[ ! -e "$dest2/lib/firmware/netronome" ] || fail 'split /usr: netronome firmware should be gone'
[ -d "$dest2/lib/firmware/i915" ] || fail 'split /usr: i915 firmware should stay'

# From here on the hook must leave the initrd and the queue exactly as they were, and
# succeed: a failing hook stops mkinitramfs, which on an installed system leaves a kernel
# update half done.
snapshot() { (cd "$dest" && find . | sort); cat "$queue"; }
# untouched NAME WARNING VAR=VALUE...: run the hook on a full initrd with these settings.
untouched() {
	name=$1 warning=$2
	shift 2
	fill
	printf '%s\n' =drivers/net/ethernet qed ext4 >"$queue"
	before=$(snapshot)
	env DESTDIR="$dest" version="$v" MODULESDIR="$host" __MODULES_TO_ADD="$queue" "$@" \
		sh "$hook" 2>"$work/err" || fail "$name: the hook failed"
	[ "$(snapshot)" = "$before" ] || fail "$name: the initrd or the queue changed"
	if [ -n "$warning" ]; then
		grep -q "^W: vesper-trim: .*$warning" "$work/err" || fail "$name: no warning [$warning]: $(cat "$work/err")"
	else
		[ ! -s "$work/err" ] || fail "$name: said: $(cat "$work/err")"
	fi
}
untouched 'no modules.dep' 'no .*/modules.dep' MODULESDIR="$work/none"
untouched 'no queue variable' 'no module queue' __MODULES_TO_ADD=
untouched 'queue file missing' 'no module queue' __MODULES_TO_ADD="$work/missing-queue"
untouched 'MODULES=dep' '' MODULES=dep
untouched 'MODULES=netboot' '' MODULES=netboot
# awk fails (a full disk, say) while it rewrites the queue.
mkdir "$work/bin"
real_awk=$(command -v awk)
cat >"$work/bin/awk" <<EOF
#!/bin/sh
case \$* in *gone_list=*) exit 2 ;; esac
exec $real_awk "\$@"
EOF
chmod +x "$work/bin/awk"
untouched 'the queue cannot be rewritten' 'cannot rewrite' PATH="$work/bin:$PATH"
[ ! -e "$queue.vesper" ] || fail 'a failed rewrite left its temporary file'
# The user asked for one of the drivers, by either spelling and with options.
mkdir -p "$dest/conf"
for line in bnx2x 'liquidio_core debug=1' uses-qedf; do
	printf '# comment\next4\n%s\n' "$line" >"$dest/conf/modules"
	untouched "asked for $line" "asks for ${line%% *}"
done
# Other modules in that file don't matter.
printf 'ext4\nnvme\n' >"$dest/conf/modules"
fill
printf '%s\n' =drivers/net/ethernet >"$queue"
DESTDIR=$dest version=$v MODULESDIR=$host __MODULES_TO_ADD=$queue MODULES=most sh "$hook" || fail 'hook failed with conf/modules'
[ ! -e "$mods/$e/netronome/nfp/nfp.ko.xz" ] || fail 'an unrelated conf/modules stopped the trim'
# Without DESTDIR it touches nothing (not /).
env -u DESTDIR version="$v" MODULESDIR="$host" __MODULES_TO_ADD="$queue" sh "$hook" 2>"$work/err" || fail 'failed without DESTDIR'
grep -q 'not run by mkinitramfs' "$work/err" || fail 'no warning without DESTDIR'
echo 'PASS: trims the initrd, or leaves it whole and never fails its build'

# ---- tests/boot/check-initrd.sh, which reads CI's boot report ----
check=$PWD/tests/boot/check-initrd.sh
inventory() { # NAME: a good initrd's part of each section, in the files contents and modules
	cat >>"$work/contents" <<EOF
image $1
   165.2 total (uncompressed)
    61.6 usr/lib/firmware/nvidia
    20.1 usr/lib/firmware/amdgpu
     9.0 usr/lib/firmware/i915
EOF
	echo "image $1" >>"$work/modules"
	printf '%s yes\n' nvme ahci xhci_pci usb_storage e1000e r8169 usbhid hid_generic i2c_hid_acpi surface_aggregator_registry surface_hid surface_kbd applespi virtio_input >>"$work/modules"
	printf '%s no\n' nfp liquidio cxgb4 bnx2x qed csiostor >>"$work/modules"
}
report() {
	echo '== vesper-boot-profile part 2'
	echo '== initrd-contents'
	cat "$work/contents"
	echo '== initrd-modules'
	cat "$work/modules"
	echo '== journal.gz.b64'
}
# rejects MESSAGE SED: the good report changed by SED must fail, for this reason and no other.
rejects() {
	sed "$2" "$work/report" >"$work/bad"
	! cmp -s "$work/report" "$work/bad" || fail "$1: the change did nothing"
	if sh "$check" "$work/bad" >/dev/null 2>"$work/err"; then fail "check-initrd accepts: $1"; fi
	[ "$(grep '^check-initrd: ' "$work/err")" = "check-initrd: $1" ] ||
		fail "expected only [$1], got: $(grep '^check-initrd: ' "$work/err")"
}
inventory initrd.img-6.12
report >"$work/report"
sh "$check" "$work/report" >/dev/null || fail 'check-initrd fails on a good report'
report | awk '{ printf "%s\r\n", $0 }' >"$work/crlf"
sh "$check" "$work/crlf" >/dev/null || fail 'check-initrd fails on CRLF line endings'
for section in contents modules; do
	report | sed "/^== initrd-$section\$/d" >"$work/bad"
	if sh "$check" "$work/bad" >/dev/null 2>"$work/err"; then fail "check-initrd accepts a report without initrd-$section"; fi
	grep -qx "check-initrd: the report has no initrd-$section section" "$work/err" || fail "initrd-$section: $(cat "$work/err")"
done
report | sed '/^image /d' >"$work/bad"
if sh "$check" "$work/bad" >/dev/null 2>&1; then fail 'check-initrd accepts a report that names no initrd'; fi

# With one initrd, then with a second one: a good one must not make up for a bad one.
for image in initrd.img-6.12 initrd.img-6.13; do
	[ "$image" = initrd.img-6.12 ] || inventory "$image"
	report >"$work/report"
	sh "$check" "$work/report" >/dev/null || fail "check-initrd fails on good reports up to $image"
	last="/^image $image\$/,/^==/"
	rejects "$image: the listing has no total over 50 MB" "${last}s/165.2 total/0.0 total/"
	for f in nvidia amdgpu i915; do rejects "$image: firmware $f is missing" "$last{/firmware\/$f\$/d;}"; done
	for f in netronome liquidio cxgb4 bnx2x qed; do
		rejects "$image: firmware $f is still there" "${last}s/^     9.0 .*/&~     2.0 usr\/lib\/firmware\/$f/;y/~/\n/"
	done
	for m in nvme ahci xhci_pci usb_storage e1000e r8169 usbhid hid_generic i2c_hid_acpi surface_aggregator_registry surface_hid surface_kbd applespi virtio_input; do
		rejects "$image: driver $m is missing" "${last}s/^$m yes/$m no/"
	done
	for m in nfp liquidio cxgb4 bnx2x qed csiostor; do
		rejects "$image: driver $m is still there, or wasn't looked for" "${last}s/^$m no/$m yes/"
	done
	rejects "$image: driver csiostor is still there, or wasn't looked for" "$last{/^csiostor/d;}"
done
rejects 'the two sections are not about the same initrds' '/^== initrd-modules$/,$s/^image initrd.img-6.13/image initrd.img-6.14/'
inventory initrd.img-6.13
report >"$work/bad"
if sh "$check" "$work/bad" >/dev/null 2>&1; then fail 'check-initrd accepts the same initrd twice'; fi
if sh "$check" "$work/no-such-report" >/dev/null 2>&1; then fail 'check-initrd accepts a missing report'; fi
echo 'PASS: check-initrd accepts trimmed initrds only, each by itself'
