#!/bin/sh
# vesper-trim (initramfs-tools hook): data-centre NIC drivers, every module that depends
# on one, and their firmware leave the initrd; everything else stays.
set -eu

cd "$(dirname "$0")/.."
hook=$PWD/config/includes.chroot/etc/initramfs-tools/hooks/vesper-trim
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$hook" ] || fail "$hook is not executable"
[ "$(sh "$hook" prereqs)" = "" ] || fail 'prereqs should print nothing'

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
kernel/drivers/scsi/cxgbi/cxgb4i/cxgb4i.ko.xz: kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz $e/chelsio/cxgb4/cxgb4.ko.xz
kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz:
$e/qlogic/qed/qed.ko.xz:
$e/qlogic/qede/qede.ko.xz: $e/qlogic/qed/qed.ko.xz
kernel/drivers/test/uses_qedf.ko.xz: kernel/drivers/scsi/qedf/qedf.ko.xz
kernel/drivers/scsi/qedf/qedf.ko.xz: $e/qlogic/qed/qed.ko.xz
$e/qlogic/qla3xxx.ko.xz:
$e/qlogic/qedx/qedx.ko.xz:
$e/intel/e1000e/e1000e.ko.xz:
$e/broadcom/tg3.ko.xz:
$e/broadcom/bnx2x/bnx2x.ko.xz:
kernel/drivers/nvme/host/nvme.ko.xz:
EOF
cut -d: -f1 "$host/modules.dep" | while read -r m; do
	mkdir -p "$mods/$(dirname "$m")"
	: >"$mods/$m"
done
for f in netronome liquidio cxgb4 bnx2x qed i915 amdgpu rtl_nic; do
	mkdir -p "$dest/usr/lib/firmware/$f"
	: >"$dest/usr/lib/firmware/$f/blob.bin"
done

# mkinitramfs's queue of modules still to copy, as hooks before this one left it.
queue=$work/queue
# liquidio_core is liquidio-core.ko by its other spelling.
printf '%s\n' =drivers/net/ethernet =drivers/scsi/ qed uses-qedf liquidio_core ext4 =drivers/nvme e1000e >"$queue"

DESTDIR=$dest version=$v MODULESDIR=$host __MODULES_TO_ADD=$queue sh "$hook" || fail 'hook failed'

# The ethernet folder becomes its kept modules; scsi keeps libcxgbi only; removed names
# go ("uses-qedf" is uses_qedf); entries covering nothing removed stay as they were.
got=$(sort "$queue" | tr '\n' ' ')
want=$(printf '%s\n' qla3xxx qedx e1000e tg3 libcxgbi ext4 =drivers/nvme e1000e | sort | tr '\n' ' ')
[ "$got" = "$want" ] || fail "queue was: $got; expected: $want"
[ ! -e "$queue.vesper" ] || fail 'the temporary queue file was left behind'

for m in $e/netronome/nfp/nfp.ko.xz $e/cavium/liquidio/liquidio-core.ko.xz $e/chelsio/cxgb4/cxgb4.ko.xz \
	kernel/drivers/scsi/cxgbi/cxgb4i/cxgb4i.ko.xz $e/qlogic/qed/qed.ko.xz \
	$e/qlogic/qede/qede.ko.xz kernel/drivers/scsi/qedf/qedf.ko.xz \
	kernel/drivers/test/uses_qedf.ko.xz $e/broadcom/bnx2x/bnx2x.ko.xz; do
	[ ! -e "$mods/$m" ] || fail "$m should be gone"
done
for m in kernel/drivers/scsi/cxgbi/libcxgbi.ko.xz $e/qlogic/qla3xxx.ko.xz \
	$e/qlogic/qedx/qedx.ko.xz $e/intel/e1000e/e1000e.ko.xz $e/broadcom/tg3.ko.xz \
	kernel/drivers/nvme/host/nvme.ko.xz; do
	[ -e "$mods/$m" ] || fail "$m should stay"
done
for f in netronome liquidio cxgb4 bnx2x qed; do
	[ ! -e "$dest/usr/lib/firmware/$f" ] || fail "firmware $f should be gone"
done
for f in i915 amdgpu rtl_nic; do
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

# No modules.dep: the initrd build fails instead of shipping an untrimmed one.
if DESTDIR=$dest version=$v MODULESDIR=$work/none sh "$hook" 2>/dev/null; then
	fail 'hook should fail without modules.dep'
fi
# No module queue: mkinitramfs would copy the removed modules back after the hook's checks,
# so the hook fails instead.
for q in '' "$work/missing-queue"; do
	if DESTDIR=$dest version=$v MODULESDIR=$host __MODULES_TO_ADD=$q sh "$hook" 2>"$work/err"; then
		fail "hook should fail with module queue [$q]"
	fi
	grep -q 'no module queue' "$work/err" || fail "no message for module queue [$q]"
done
# No DESTDIR: fails rather than touching /.
if env -u DESTDIR version=$v MODULESDIR="$host" sh "$hook" 2>/dev/null; then
	fail 'hook should fail without DESTDIR'
fi

echo 'initrd trim: ok'
