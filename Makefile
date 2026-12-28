# Makefile
#
# Build the ISO inside a Debian 13 (trixie) container so your host distro
# does not matter. Needs Docker (or Podman with the same flags).
#
# Author: Kayyleb
# Created: 2026-12-05
# License: GPL-3.0-or-later
IMAGE ?= debian:trixie
ISO   ?= $(firstword $(shell ls -t *.iso 2>/dev/null))

.PHONY: iso sources test-iso clean run lint test check-packages gen deb deb-rebuild deb-copyright deb-image rust-check

# The image installs Vesper's own packages (src/*/debian) from config/packages.chroot/: the
# .debs in the folder VESPER_DEBS (CI passes the ones its deb jobs built and tested), else
# built now with make deb. tools/build/stage-debs.sh takes only the checkout's own versions.
#
# lb clean comes first: live-build skips the stages an earlier build finished, and that image
# would be named after a commit it wasn't built from. It keeps the downloaded packages
# (cache/) but removes the previous build's vesper*.iso, so each build replaces the last ISO:
# rename one to keep it. ISOs from make test-iso (test-RUN.iso) stay.
VESPER_DEBS ?=
iso:
	@[ -n "$(VESPER_DEBS)" ] || $(MAKE) deb
	sh tools/build/stage-debs.sh "$(or $(VESPER_DEBS),dist)"
	sh tools/build/build-id.sh
	docker run --rm --platform=linux/amd64 --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
			live-build apt-utils debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin \
			mtools dosfstools syslinux syslinux-common isolinux ca-certificates && \
		chmod +x auto/* config/hooks/live/* && \
		lb clean && lb config && lb build'

# Find the exact source of everything in the newest ISO, right after make iso (it reads
# build.log, live-build's cache/ and Vesper's packages in dist/), and write dist/MANIFEST.json
# and dist/unowned.txt. Fails if something has none, or if the ISO isn't from the current
# commit (docs/plans/sources.md), whose files it gets from git, not from the working tree.
# First the last ISO's results go, so that they can't pass for this one's.
sources:
	rm -f dist/MANIFEST.json dist/unowned.txt
	@[ -n "$(ISO)" ] || { echo "no .iso here; run make iso first" >&2; exit 1; }
	git archive HEAD | \
	docker run --rm -i --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		{ apt-get update -qq && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 xorriso \
			squashfs-tools gpgv debian-archive-keyring ca-certificates zstd grub-common >/dev/null; } </dev/null && \
		python3 -IB tools/build/source-bundle.py list "$$1" --checkout -' sh "$(ISO)"

# Regenerate color schemes, wallpaper SVGs, global themes, installer branding, the Plasma theme and the boot splash from design/tokens.json (Python stdlib only).
# Outputs are committed; CI fails if running this changes any file.
gen:
	python3 tools/gen/logo.py
	python3 tools/gen/colorschemes.py
	python3 tools/gen/wallpaper.py
	python3 tools/gen/lookandfeel.py
	python3 tools/gen/installer.py
	python3 tools/gen/plasmatheme.py
	python3 tools/gen/bootsplash.py
	python3 tools/gen/launcher.py

# Fast preflight: do all listed packages resolve on trixie? (about a minute)
check-packages:
	docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh tools/build/check-packages.sh

clean:
	docker run --rm --platform=linux/amd64 --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && apt-get install -y live-build && lb clean --purge'

# Fetch the ISO of a GitHub build started by hand, encrypted to the maintainers' key, as
# test-RUN.iso. make run then boots it, being the newest.
test-iso:
	sh tools/build/test-iso.sh get $(RUN)

# Boot the newest ISO in QEMU with UEFI, like CI (KVM if available, else emulation).
run:
	@[ -n "$(ISO)" ] || { echo "no .iso here; run make iso first" >&2; exit 1; }
	sh tools/vm/run-iso.sh "$(ISO)"

SCRIPTS = auto/* config/hooks/live/* config/includes.chroot/usr/local/bin/* config/includes.chroot/usr/lib/live/config/* config/includes.chroot/usr/lib/vesper/disk-unlock config/includes.chroot/usr/lib/vesper/keep-screen-reader config/includes.chroot/usr/lib/vesper/boot-profile src/vesper-branding/usr/lib/vesper/* src/vesper-browser/usr/bin/* src/vesper-browser/usr/lib/vesper/* src/vesper-kdeconnect/usr/bin/* src/vesper-kdeconnect/usr/lib/vesper/* src/vesper-defaults/etc/xdg/plasma-workspace/env/*.sh src/vesper-search/data/vesper-file-search src/vesper-defaults/usr/lib/vesper/* src/vesper-settings/usr/bin/* src/vesper-updates/usr/bin/* src/vesper-updates/usr/lib/vesper/* src/vesper-startup/usr/lib/vesper/* src/vesper-startup/usr/share/initramfs-tools/hooks/* src/vesper-welcome/usr/bin/* src/vesper-welcome/usr/lib/vesper/raise-window tools/*/*.sh $(wildcard src/*/*.sh src/*/debian/preinst src/*/debian/postinst src/*/debian/prerm src/*/debian/postrm) tests/*/*.sh

# Syntax-check every script; also run shellcheck when it is installed (CI has it).
lint:
	for f in $(SCRIPTS); do sh -n "$$f" || exit 1; done
	if command -v shellcheck >/dev/null; then shellcheck -S warning $(SCRIPTS); \
	else echo "shellcheck not installed, skipped"; fi

# Each tests/shell/*.sh is a standalone POSIX sh script that exits non-zero on failure.
test:
	@set -e; for t in tests/shell/*.sh; do echo "== $$t"; sh "$$t"; done

# Vesper's own packages, each a folder of src/ with a debian/ folder: build the .deb and its
# source package in a trixie container, into dist/. What a package needs is downloaded first
# (vesper-search's crates, Fluent's and Calamares' archives); the build runs with the network off. One
# package only: make deb PACKAGES=vesper-search
# What a person can get wrong (a picture git doesn't know) is checked for all of them first,
# before anything slow.
PACKAGES ?= $(patsubst src/%/debian/changelog,%,$(wildcard src/*/debian/changelog))
DEB_RUN = docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work
DEB_IMAGE = vesper-deb-build
# In a loop over $$p: the image that package is built in (deb-build.Dockerfile).
DEB_IN = $(DEB_IMAGE)$$([ $$p != calamares ] || echo -calamares)
# For a new Debian revision of a published version: the folder (in this one) with that
# version's .dsc and .orig archives, which are then used as they are. With PACKAGES.
ORIG_DIR ?=
deb:
	set -e; for p in $(PACKAGES); do \
		sh tools/build/build-deb.sh files $$p dist; \
	done
	$(MAKE) deb-image
	set -e; for p in $(PACKAGES); do \
		rm -f dist/$${p}_* dist/$$p-dbgsym_*; \
		$(DEB_RUN) -e ORIG_DIR="$(ORIG_DIR)" $(DEB_IN) sh tools/build/build-deb.sh fetch $$p dist; \
		$(DEB_RUN) --network none $(DEB_IN) sh tools/build/build-deb.sh build $$p dist; \
	done

# Build the .debs again from the source packages in dist/, network off: the same bytes?
deb-rebuild: deb-image
	set -e; for p in $(PACKAGES); do \
		$(DEB_RUN) --network none $(DEB_IN) sh tools/build/build-deb.sh rebuild $$p dist; \
	done

# Rewrite vesper-search's debian/copyright after a change to Cargo.lock; make deb fails until
# it matches.
deb-copyright: PACKAGES = vesper-search
deb-copyright: deb-image
	$(DEB_RUN) $(DEB_IMAGE) sh tools/build/build-deb.sh copyright vesper-search dist

deb-image:
	mkdir -p dist
	docker build -q --platform=linux/amd64 --target vesper -t $(DEB_IMAGE) -f tools/build/deb-build.Dockerfile tools/build >/dev/null
	$(if $(filter calamares,$(PACKAGES)),docker build -q --platform=linux/amd64 --target calamares -t $(DEB_IMAGE)-calamares -f tools/build/deb-build.Dockerfile tools/build >/dev/null)

# vesper-search's own checks (needs a Rust toolchain; CI runs them in trixie). On Linux
# the bus tests need dbus-daemon; VESPER_SKIP_BUS_TESTS=1 skips them outside CI. The reading
# helper is tried as shipped too: another build may make system calls its lock doesn't allow.
rust-check:
	cd src/vesper-search && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings && cargo test --locked && \
		cargo test --release --locked --test extract --test extract_locked
