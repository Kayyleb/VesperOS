# Build the ISO inside a Debian 13 (trixie) container so your host distro
# does not matter. Needs Docker (or Podman with the same flags).
IMAGE ?= debian:trixie
ISO   ?= $(firstword $(shell ls -t *.iso 2>/dev/null))

.PHONY: iso clean run lint test check-packages gen deb rust-check

iso:
	docker run --rm --platform=linux/amd64 --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
			live-build apt-utils debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin \
			mtools dosfstools syslinux syslinux-common isolinux ca-certificates && \
		chmod +x auto/* config/hooks/live/* && \
		lb config && lb build'

# Regenerate color schemes, wallpaper SVGs, global themes, installer branding, the Plasma theme and the boot splash from design/tokens.json (Python stdlib only).
# Outputs are committed; CI fails if running this changes any file.
gen:
	python3 tools/gen/colorschemes.py
	python3 tools/gen/wallpaper.py
	python3 tools/gen/lookandfeel.py
	python3 tools/gen/installer.py
	python3 tools/gen/plasmatheme.py
	python3 tools/gen/bootsplash.py
	python3 tools/gen/launcher.py

# Fast preflight: do all listed packages resolve on trixie? (about a minute)
check-packages:
	docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh tools/check-packages.sh

clean:
	docker run --rm --platform=linux/amd64 --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && apt-get install -y live-build && lb clean --purge'

# Boot the newest ISO in QEMU with UEFI, like CI (KVM if available, else emulation).
run:
	@[ -n "$(ISO)" ] || { echo "no .iso here; run make iso first" >&2; exit 1; }
	sh tools/run-iso.sh "$(ISO)"

SCRIPTS = auto/* config/hooks/live/* config/includes.chroot/usr/local/bin/* config/includes.chroot/usr/lib/live/config/* config/includes.chroot/usr/lib/vesper/installer/* tools/*.sh $(wildcard tests/*.sh tests/boot/*.sh)

# Syntax-check every script; also run shellcheck when it is installed (CI has it).
lint:
	for f in $(SCRIPTS); do sh -n "$$f" || exit 1; done
	if command -v shellcheck >/dev/null; then shellcheck -S warning $(SCRIPTS); \
	else echo "shellcheck not installed, skipped"; fi

# Each tests/*.sh is a standalone POSIX sh script that exits non-zero on failure.
test:
	@set -e; for t in tests/*.sh; do [ -e "$$t" ] || continue; echo "== $$t"; sh "$$t"; done

# vesper-search (src/vesper-search): build the .deb in a trixie container, with
# trixie's rustc, into dist/.
deb:
	docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
			cargo rustc libsqlite3-dev libdbus-1-dev pkg-config dpkg-dev ca-certificates && \
		CARGO_TARGET_DIR=/tmp/target sh tools/build-deb.sh dist'

# vesper-search's own checks (needs a Rust toolchain; CI runs them in trixie). On Linux
# the bus tests need dbus-daemon; VESPER_SKIP_BUS_TESTS=1 skips them outside CI.
rust-check:
	cd src/vesper-search && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings && cargo test --locked
