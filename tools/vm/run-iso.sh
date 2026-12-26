#!/bin/sh
# run-iso.sh
#
# Boot an ISO in QEMU the way CI does: UEFI (OVMF), 4 GB, 2 CPUs, virtio graphics.
# Usage: sh tools/vm/run-iso.sh ISO
# Uses KVM when /dev/kvm is usable, otherwise software emulation (TCG, slow; on an
# Apple Silicon Mac every x86 guest is emulated). Firmware comes from Debian's ovmf
# package or from Homebrew's qemu. Firmware variables go to a temporary copy.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
set -eu

[ "$#" -eq 1 ] && [ -f "$1" ] || { echo "usage: sh tools/vm/run-iso.sh ISO" >&2; exit 2; }
iso=$1
command -v qemu-system-x86_64 >/dev/null || { echo "run-iso: qemu-system-x86_64 not installed" >&2; exit 1; }

code=
vars=
qemu_share=$(dirname "$(command -v qemu-system-x86_64)")/../share/qemu
for pair in \
	/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd \
	/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd \
	"$qemu_share/edk2-x86_64-code.fd:$qemu_share/edk2-i386-vars.fd"; do
	c=${pair%%:*} v=${pair#*:}
	if [ -r "$c" ] && [ -r "$v" ]; then code=$c vars=$v; break; fi
done
[ -n "$code" ] || { echo "run-iso: no UEFI firmware (install ovmf, or qemu from Homebrew)" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0
trap 'exit 1' HUP INT TERM
cp "$vars" "$tmp/vars.fd"
chmod u+w "$tmp/vars.fd"

if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
	set -- -enable-kvm -cpu host
else
	echo "run-iso: no usable /dev/kvm, using software emulation (slow)" >&2
	set -- -accel tcg
fi

qemu-system-x86_64 "$@" -machine q35 -m 4096 -smp 2 \
	-drive "if=pflash,format=raw,readonly=on,file=$code" \
	-drive "if=pflash,format=raw,file=$tmp/vars.fd" \
	-cdrom "$iso" -boot order=d \
	-vga none -device virtio-vga,xres=1280,yres=800
