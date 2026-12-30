#!/bin/sh
# install-files.sh
#
# Does a change need the install test (install-test.sh)? It takes too long for every push, so
# CI runs it on main, in builds started by hand, and for branches that change one of these.
#
#   sh tests/boot/install-files.sh BASE      what this branch changed since it left BASE
#   ... | sh tests/boot/install-files.sh     a list of files
#
# Prints the files that ask for it, and fails if there are none. If git can't say what
# changed, the test is needed. tests/shell/install_test.sh fails
# when a file whose name says installer, boot loader, disk or login is not covered here, or a
# package that ships such files.
#
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
set -eu

if [ $# -gt 0 ]; then
	changed=$(git diff --name-only "$1...HEAD") || { echo "git can't compare with $1"; exit 0; }
	printf '%s\n' "$changed" | sh "$0"
	exit
fi
while IFS= read -r file; do
	case $file in
	# The installer, what it installs from and what it runs.
	config/includes.chroot/etc/calamares/* | config/includes.chroot/usr/lib/vesper/keep-screen-reader | config/includes.chroot/usr/lib/calamares/* | \
		config/includes.chroot/usr/local/bin/vesper-install | config/hooks/live/04[01]0-* | \
		src/calamares/* | tools/build/fetch-calamares.sh | \
		config/package-lists/* | config/apt/* | config/includes.binary/* | auto/* | \
		tools/gen/installer.py) ;;
	# Starting from the disk: boot loader, kernel, initramfs, encryption.
	config/includes.chroot/usr/lib/vesper/efi-fallback | config/includes.chroot/etc/default/grub* | \
		config/includes.chroot/usr/lib/vesper/disk-unlock | \
		config/includes.chroot/usr/lib/systemd/sleep.conf.d/* | \
		config/includes.chroot/etc/grub.d/* | config/includes.chroot/etc/initramfs-tools/* | \
		config/includes.chroot/etc/crypttab* | config/includes.chroot/etc/cryptsetup* | \
		config/includes.chroot/etc/kernel/* | config/includes.chroot/etc/apt/apt.conf.d/* | \
		config/bootloaders/*) ;;
	# Who may log in and how, and what tells the live system from an installed one.
	config/hooks/live/0160-* | config/hooks/live/0200-* | config/includes.chroot/etc/live/* | \
		config/includes.chroot/usr/lib/live/* | config/includes.chroot/etc/sddm* | \
		config/includes.chroot/usr/lib/sddm/* | config/includes.chroot/etc/pam.d/* | \
		config/includes.chroot/etc/sudoers* | src/vesper-theme/usr/lib/sddm/* | \
		src/vesper-theme/usr/share/sddm/* | src/vesper-theme/usr/lib/vesper/login-* | \
		src/vesper-theme/usr/share/vesper/login-*) ;;
	# The package with the boot files.
	src/vesper-branding/*) ;;
	# Welcome, whose first button starts the installer, and how it opens at login.
	config/includes.chroot/usr/local/bin/vesper-welcome | config/includes.chroot/usr/share/vesper/welcome/* | \
		config/includes.chroot/usr/lib/vesper/raise-window | config/includes.chroot/etc/xdg/autostart/* | \
		config/includes.chroot/usr/share/applications/org.vesper.welcome.* | config/hooks/live/0450-* | \
		src/vesper-welcome/*) ;;
	# What this test is made of.
	tests/boot/install-* | tests/boot/hmp.py | tests/boot/frame_color.py | tests/boot/check-privacy.sh | tests/boot/check-build-id.sh | \
		tests/boot/publish.py | config/includes.chroot/usr/lib/vesper/boot-profile | \
		config/includes.chroot/usr/lib/systemd/system/vesper-boot-profile.service | config/hooks/live/0460-* | \
		config/hooks/live/0100-* | .github/workflows/build-iso.yml) ;;
	*) continue ;;
	esac
	echo "$file"
	found=yes
done
[ -n "${found:-}" ]
