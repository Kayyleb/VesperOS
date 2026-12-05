# Build the ISO inside a Debian 13 (trixie) container so your host distro
# does not matter. Needs Docker (or Podman with the same flags).
IMAGE ?= debian:trixie
ISO   ?= $(firstword $(wildcard *.iso))

.PHONY: iso clean run lint

iso:
	docker run --rm --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
			live-build debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin \
			mtools dosfstools syslinux syslinux-common isolinux ca-certificates && \
		chmod +x auto/* config/hooks/live/* && \
		lb config && lb build'

clean:
	docker run --rm --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && apt-get install -y live-build && lb clean --purge'

# Boot the ISO in QEMU (needs qemu-system-x86_64; remove -enable-kvm if unsupported).
run:
	qemu-system-x86_64 -enable-kvm -m 4G -smp 2 -cdrom "$(ISO)" -boot d -vga virtio

lint:
	for f in auto/* config/hooks/live/* config/includes.chroot/usr/local/bin/*; do sh -n "$$f" || exit 1; done
