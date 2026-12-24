# Build the ISO inside a Debian 13 (trixie) container so your host distro
# does not matter. Needs Docker (or Podman with the same flags).
IMAGE ?= debian:trixie
ISO   ?= $(firstword $(shell ls -t *.iso 2>/dev/null))

.PHONY: iso sources test-iso clean run lint test check-packages gen deb deb-rebuild deb-copyright deb-image rust-check

# The image installs vesper-search from config/packages.chroot/: the .deb named by
# VESPER_DEB (CI passes the one its deb job built and tested), else one built now with
# make deb, so an image never ships an older daemon than the checkout.
#
# lb clean comes first: live-build skips the stages an earlier build finished, and that image
# would be named after a commit it wasn't built from. It keeps the downloaded packages
# (cache/) but removes the previous build's vesper*.iso, so each build replaces the last ISO:
# rename one to keep it. ISOs from make test-iso (test-RUN.iso) stay.
VESPER_DEB ?=
iso:
	@[ -n "$(VESPER_DEB)" ] || $(MAKE) deb
	mkdir -p config/packages.chroot && rm -f config/packages.chroot/vesper-search_*.deb
	deb="$(VESPER_DEB)"; cp "$${deb:-$$(ls dist/vesper-search_*_amd64.deb)}" config/packages.chroot/
	sh tools/fetch-fluent.sh
	python3 tools/default-wallpapers.py
	sh tools/build-id.sh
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
	git archive HEAD config src tools | \
	docker run --rm -i --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		{ apt-get update -qq && \
		DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 xorriso \
			squashfs-tools gpgv debian-archive-keyring ca-certificates zstd grub-common >/dev/null; } </dev/null && \
		python3 -IB tools/source-bundle.py list "$$1" --checkout -' sh "$(ISO)"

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
	docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work $(IMAGE) sh tools/check-packages.sh

clean:
	docker run --rm --platform=linux/amd64 --privileged -v "$(CURDIR)":/work -w /work $(IMAGE) sh -c '\
		apt-get update && apt-get install -y live-build && lb clean --purge'

# Fetch the ISO of a GitHub build started by hand, encrypted to the maintainers' key, as
# test-RUN.iso. make run then boots it, being the newest.
test-iso:
	sh tools/test-iso.sh get $(RUN)

# Boot the newest ISO in QEMU with UEFI, like CI (KVM if available, else emulation).
run:
	@[ -n "$(ISO)" ] || { echo "no .iso here; run make iso first" >&2; exit 1; }
	sh tools/run-iso.sh "$(ISO)"

SCRIPTS = auto/* config/hooks/live/* config/includes.chroot/usr/local/bin/* config/includes.chroot/usr/lib/live/config/* config/includes.chroot/usr/lib/vesper/installer/* config/includes.chroot/usr/lib/vesper/boot-profile config/includes.chroot/usr/lib/vesper/kdeconnect-* config/includes.chroot/usr/lib/vesper/browser-* config/includes.chroot/usr/lib/vesper/raise-window tools/*.sh $(wildcard tests/*.sh tests/boot/*.sh)

# Syntax-check every script; also run shellcheck when it is installed (CI has it).
lint:
	for f in $(SCRIPTS); do sh -n "$$f" || exit 1; done
	if command -v shellcheck >/dev/null; then shellcheck -S warning $(SCRIPTS); \
	else echo "shellcheck not installed, skipped"; fi

# Each tests/*.sh is a standalone POSIX sh script that exits non-zero on failure.
test:
	@set -e; for t in tests/*.sh; do [ -e "$$t" ] || continue; echo "== $$t"; sh "$$t"; done

# vesper-search (src/vesper-search): build its Debian package, the .deb and its source
# package, in a trixie container with trixie's rustc, into dist/. The crates are vendored
# first (network on); the build runs with the network off.
DEB_RUN = docker run --rm --platform=linux/amd64 -v "$(CURDIR)":/work -w /work
DEB_IMAGE = vesper-deb-build
# For a new Debian revision of a published version: the folder (in this one) with that
# version's .dsc and .orig archives, which are then used as they are.
ORIG_DIR ?=
deb: deb-image
	rm -f dist/vesper-search_* dist/vesper-search-dbgsym_*
	sh tools/build-deb.sh files dist
	$(DEB_RUN) -e ORIG_DIR="$(ORIG_DIR)" $(DEB_IMAGE) sh tools/build-deb.sh fetch dist
	$(DEB_RUN) --network none $(DEB_IMAGE) sh tools/build-deb.sh build dist

# Build the .deb again from the source package in dist/, network off: the same bytes?
deb-rebuild: deb-image
	$(DEB_RUN) --network none $(DEB_IMAGE) sh tools/build-deb.sh rebuild dist

# Rewrite debian/copyright after a change to Cargo.lock; make deb fails until it matches.
deb-copyright: deb-image
	$(DEB_RUN) $(DEB_IMAGE) sh tools/build-deb.sh copyright dist

deb-image:
	mkdir -p dist
	docker build -q --platform=linux/amd64 -t $(DEB_IMAGE) -f tools/deb-build.Dockerfile tools >/dev/null

# vesper-search's own checks (needs a Rust toolchain; CI runs them in trixie). On Linux
# the bus tests need dbus-daemon; VESPER_SKIP_BUS_TESTS=1 skips them outside CI.
rust-check:
	cd src/vesper-search && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings && cargo test --locked
