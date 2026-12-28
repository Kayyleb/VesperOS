#!/bin/sh
# installer_test.sh
#
# The installer: its branding, its settings and the 0400-installer hook, on files like Debian's.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

work=$(mktemp -d)
work=$(CDPATH='' cd "$work" && pwd -P)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
cd "$(dirname "$0")/../.."
export TMPDIR="$work" PYTHONDONTWRITEBYTECODE=1 HOME="$work/home" XDG_CACHE_HOME="$work/cache"
mkdir -p "$HOME" "$XDG_CACHE_HOME"
unset PYTHONOPTIMIZE

hook=config/hooks/live/0400-installer.hook.chroot
includes=config/includes.chroot
launcher=usr/share/applications/calamares-install-debian.desktop
icon=usr/share/icons/hicolor/scalable/apps/vesper-installer.svg
os_release=usr/lib/os-release
sources=usr/share/calamares/helpers/calamares-sources-final
loader=usr/share/calamares/helpers/calamares-bootloader-config
starter=usr/bin/calamares-install-debian
baseline=$work/debian
mkdir -p "$baseline/etc" "$baseline/usr/lib" "$baseline/$(dirname "$launcher")" "$baseline/$(dirname "$icon")"
cp -R "$includes/etc/calamares" "$baseline/etc/"
cp "$includes/$icon" "$baseline/$icon"
printf '%s\n' 'VERSION_ID="0.1"' >"$baseline/$os_release"

espcheck=usr/lib/calamares/modules/vesper-espcheck
diskname=usr/lib/calamares/modules/vesper-diskname
fallback=usr/lib/vesper/efi-fallback
unlock=usr/lib/vesper/disk-unlock
reader=usr/lib/vesper/keep-screen-reader
for file in usr/local/bin/vesper-install "$espcheck/module.desc" "$espcheck/main.py" "$diskname/module.desc" "$diskname/main.py" \
    "$unlock" "$reader"; do
    mkdir -p "$baseline/$(dirname "$file")"
    cp -p "$includes/$file" "$baseline/$file"
done
cp -p "src/vesper-startup/$fallback" "$baseline/$fallback" # as its package puts it there
# The texts vesper-espcheck reads in the installer's log, among other bytes.
partition_module=usr/lib/x86_64-linux-gnu/calamares/modules/partition/libcalamares_viewmodule_partition.so
mkdir -p "$baseline/$(dirname "$partition_module")"
printf '\177ELF\000\377Building partition information map\000partitions on\000mapping for\000mountPoint:\000fs:\000parttype\000claimed\000luksMapperName:\000PCM::setBootLoaderInstallPath\000partition table type\000biosGrub:\000\001' \
    >"$baseline/$partition_module"
library=usr/lib/x86_64-linux-gnu/libcalamares.so
printf '\177ELF\000\377There are\000jobs, total weight\000Job\000+wt\000\001' >"$baseline/$library"
# The real file's layout: comments, tabs, and more columns on some lines.
mkdir -p "$baseline/usr/share/zoneinfo"
printf '# tzdb\nSH\t-1555-00542\tAtlantic/St_Helena\nUS\t+404251-0740023\tAmerica/New_York\tEastern (most areas)\n' \
    >"$baseline/usr/share/zoneinfo/zone.tab"
session=usr/lib/live/config/2000-vesper-session
mkdir -p "$baseline/usr/bin" "$baseline/$(dirname "$session")"
cp -p "$includes/$session" "$baseline/$session"
touch "$baseline/usr/bin/kdialog" "$baseline/usr/bin/live-config" "$baseline/usr/bin/ntfs-3g.probe"
chmod +x "$baseline/usr/bin/kdialog" "$baseline/usr/bin/live-config" "$baseline/usr/bin/ntfs-3g.probe"
# Debian's own (calamares-settings-debian 13.0.13), without its comments.
cat >"$baseline/$starter" <<'EOF'
#!/bin/sh
sudo mv /etc/fstab /etc/fstab.orig.calamares
export QT_AUTO_SCREEN_SCALE_FACTOR=1
xhost +si:localuser:root
pkexec calamares
xhost -si:localuser:root
sudo mv /etc/fstab.orig.calamares /etc/fstab
EOF
chmod +x "$baseline/$starter"

# Exercise the real renderer when available. Otherwise supply a blank PNG with
# the SVG's dimensions so the hook can still be tested without librsvg.
if ! command -v rsvg-convert >/dev/null 2>&1; then
    mkdir "$work/bin"
    cat >"$work/bin/rsvg-convert" <<'PY'
#!/usr/bin/env python3
import struct
import sys
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

flag, output, source = sys.argv[1:]
assert flag == "-o"
svg = ET.parse(source).getroot()
width, height = (int(svg.attrib[key]) for key in ("width", "height"))

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

header = struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0)
pixels = zlib.compress(bytes(height * (1 + width)))
Path(output).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b""))
PY
    chmod +x "$work/bin/rsvg-convert"
    export PATH="$work/bin:$PATH"
fi

# Fixtures from Debian trixie's calamares-settings-debian 13.0.13.
cat >"$baseline/etc/calamares/settings.conf" <<'EOF'
# Configuration file for Calamares
# Syntax is YAML 1.2
---

# "local" is LIBDIR/calamares/modules with settings in SHARE/calamares/modules
modules-search: [ local, /usr/lib/calamares/modules ]

# If this is set to true, Calamares refers to itself as a "setup program"
# rather than an "installer". Defaults to the value of dont-chroot, but
# Calamares will complain if this is not explicitly set.
oem-setup: false

# If this is set to true, the "Cancel" button will be disabled entirely.
# The button is also hidden from view.
#
# This can be useful if when e.g. Calamares is used as a post-install
# configuration tool and you require the user to go through all the
# configuration steps.
#
# Default is false, but Calamares will complain if this is not explicitly set.
#
# YAML: boolean.
disable-cancel: false

# If this is set to true, the "Cancel" button will be disabled once
# you start the 'Installation', meaning there won't be a way to cancel
# the Installation until it has finished or installation has failed.
#
# Default is false, but Calamares will complain if this is not explicitly set.
#
# YAML: boolean.
disable-cancel-during-exec: false

# If this is set to true, then once the end of the sequence has
# been reached, the quit (done) button is clicked automatically
# and Calamares will close. Default is false: the user will see
# that the end of installation has been reached, and that things are ok.
#
#
quit-at-end: false

sequence:
# Phase 1 - prepare.
# View modules are shown as UI pages, jobs from job modules
# are executed immediately in the background.
# Jobs should be executed sparingly (if at all) in this phase.
- show:
  - welcome
  - locale
  - keyboard
  - partition
  - users
  - summary

# Phase 2 - install.
# View modules are not shown. Only the view modules shown
# in the previous phase are allowed, their names should be
# added here as placeholders to specify the order in which
# view module jobs should be enqueued. Job modules are
# also allowed.
- exec:
  - partition
  - mount
  - unpackfs
  - luksbootkeyfile
  - dpkg-unsafe-io
  - sources-media
  - machineid
  - fstab
  - locale
  - keyboard
  - localecfg
  - users
  - displaymanager
  - networkcfg
  - hwclock
  - services-systemd
  - bootloader-config
  - grubcfg
  - bootloader
  - packages
  - plymouthcfg
  - initramfscfg
  - initramfs
  - dpkg-unsafe-io-undo
  - sources-media-unmount
  - sources-final
  - umount

# Phase 3 - postinstall.
# View modules are shown as UI pages, jobs from job modules are
# executed immediately in the background.
# Jobs should be executed sparingly (if at all) in this phase.
- show:
  - finished

# A branding component is a directory, either in
# SHARE/calamares/branding or in /etc/calamares/branding
# (the latter takes precedence). The directory must contain a
# YAML file branding.desc which may reference additional resources
# (such as images) as paths relative to the current directory.
# Only the name of the branding component (directory) should be
# specified here, Calamares then takes care of finding it and
# loading the contents.
branding: debian

# If this is set to true, Calamares will show an "Are you sure?" prompt right
# before each execution phase, i.e. at points of no return. If this is set to
# false, no prompt is shown. Default is false.
#
# YAML: boolean.
prompt-install: false

# If this is set to true, Calamares will execute all target environment
# commands in the current environment, without chroot. This setting should
# only be used when setting up Calamares as a post-install configuration tool,
# as opposed to a full operating system installer.
#
# Some official Calamares modules are not expected to function with this
# setting. (e.g. partitioning seems like a bad idea, since that is expected to
# have been done already)
#
# Default is false (for a normal installer).
#
# YAML: boolean.
dont-chroot: false

EOF

cat >"$baseline/etc/calamares/modules/bootloader.conf" <<'EOF'
# Bootloader configuration. The bootloader is installed to allow
# the system to start (and pick one of the installed operating
# systems to run).
---
# Define which bootloader you want to use for EFI installations
# Possible options are 'grub', 'sb-shim' and 'systemd-boot'.
efiBootLoader: "grub"

# systemd-boot configuration files settings, set kernel and initramfs file names
# and amount of time before default selection boots
kernel: "/vmlinuz-linux"
img: "/initramfs-linux.img"
fallback: "/initramfs-linux-fallback.img"
timeout: "10"

# Optionally set the menu entry name and kernel name to use in systemd-boot.
# If not specified here, these settings will be taken from branding.desc.
#
# bootloaderEntryName: "Generic GNU/Linux"
# kernelLine: ", with Stable-Kernel"
# fallbackKernelLine:  ", with Stable-Kernel (fallback initramfs)"

# GRUB 2 binary names and boot directory
# Some distributions (e.g. Fedora) use grub2-* (resp. /boot/grub2/) names.
# These names are also used when using sb-shim, since that needs some
# GRUB functionality (notably grub-probe) to work. As needed, you may use
# complete paths like `/usr/bin/efibootmgr` for the executables.
#
grubInstall: "grub-install"
grubMkconfig: "grub-mkconfig"
grubCfg: "/boot/grub/grub.cfg"
grubProbe: "grub-probe"
efiBootMgr: "efibootmgr"

# Optionally set the bootloader ID to use for EFI. This is passed to
# grub-install --bootloader-id.
#
# If not set here, the value from bootloaderEntryName from branding.desc
# is used, with problematic characters (space and slash) replaced.
#
# The ID is also used as a directory name within the EFI environment,
# and the bootloader is copied from /boot/efi/EFI/<dirname>/ . When
# setting the option here, keep in mind that the name is sanitized
# (problematic characters, see above, are replaced).
#
# efiBootloaderId: "dirname"

# Optionally install a copy of the GRUB EFI bootloader as the EFI
# fallback loader (either bootia32.efi or bootx64.efi depending on
# the system). This may be needed on certain systems (Intel DH87MC
# seems to be the only one). If you set this to false, take care
# to add another module to optionally install the fallback on those
# boards that need it.
EOF
printf '%s\n' 'installEFIFallback: true ' >>"$baseline/etc/calamares/modules/bootloader.conf"

cat >"$baseline/etc/calamares/modules/fstab.conf" <<'EOF'
---
mountOptions:
    default: defaults,noatime
    btrfs: defaults,noatime
ssdExtraMountOptions:
    ext4: discard
    jfs: discard
    xfs: discard
    swap: discard
    btrfs: discard,compress=lzo
crypttabOptions: luks,discard,keyscript=/bin/cat
EOF

cat >"$baseline/etc/calamares/modules/welcome.conf" <<'EOF'
---
showSupportUrl:         true
showKnownIssuesUrl:     true
showReleaseNotesUrl:    true

requirements:
    requiredStorage:    15
    requiredRam:        1.0
    check:
        - storage
        - ram
        - power
        - root
    required:
        - storage
        - ram
        - root
EOF

cat >"$baseline/etc/calamares/modules/users.conf" <<'EOF'
---
userGroup:       users
defaultGroups:
    - cdrom
    - sudo
autologinGroup:  autologin
sudoersGroup:    sudo
setRootPassword: false

passwordRequirements:
    nonempty: true
    minLength: -1  # Password at least this many characters
    libpwquality:
        - minlen=0
        - minclass=0

EOF

cat >"$baseline/$launcher" <<'EOF'
[Desktop Entry]
Type=Application
Version=1.0
Name=Install Debian
GenericName=Calamares Installer
Exec=calamares-install-debian
Comment=Calamares — Installer for Debian Live
Keywords=calamares;system;install;debian;installer
Icon=install-debian
Terminal=false
Categories=Qt;System;
StartupWMClass=calamares
StartupNotify=True
EOF

mkdir -p "$baseline/$(dirname "$sources")"
cat >"$baseline/$sources" <<'SCRIPT'
#!/bin/sh
#
# Writes the final sources.list file
#

CHROOT=$(mount | grep proc | grep calamares | awk '{print $3}' | sed -e "s#/proc##g")
RELEASE="trixie"

cat << EOF > $CHROOT/etc/apt/sources.list
# See https://wiki.debian.org/SourcesList for more information.
deb http://deb.debian.org/debian $RELEASE main non-free-firmware
deb-src http://deb.debian.org/debian $RELEASE main non-free-firmware

deb http://deb.debian.org/debian $RELEASE-updates main non-free-firmware
deb-src http://deb.debian.org/debian $RELEASE-updates main non-free-firmware

deb http://security.debian.org/debian-security/ $RELEASE-security main non-free-firmware
deb-src http://security.debian.org/debian-security/ $RELEASE-security main non-free-firmware

# Backports allow you to install newer versions of software made available for this release
deb http://deb.debian.org/debian $RELEASE-backports main non-free-firmware
deb-src http://deb.debian.org/debian $RELEASE-backports main non-free-firmware
EOF

exit 0
SCRIPT
chmod +x "$baseline/$sources"
cat >"$baseline/$loader" <<'SCRIPT'
#!/bin/bash

CHROOT=$(mount | grep proc | grep calamares | awk '{print $3}' | sed -e "s#/proc##g")

# Install luks utilities if needed.
# Also, set secure permissions for the initramfs if we're configuring
# full-disk-encryption. The initramfs is re-generated later in the
# installation process so we only set the permissions snippet without
# regenerating the initramfs right now:
if [ "$(mount | grep $CHROOT" " | cut -c -16)" = "/dev/mapper/luks" ]; then
    echo "UMASK=0077" > $CHROOT/etc/initramfs-tools/conf.d/initramfs-permissions
    chroot $CHROOT apt-get -y install cryptsetup-initramfs cryptsetup keyutils
fi

echo "Running bootloader-config..."

if [ -d /sys/firmware/efi/efivars ]; then
    echo " * Installing grub-efi (uefi)..."
    DEBIAN_FRONTEND=noninteractive chroot $CHROOT apt-get -y install grub-efi
else
    echo " * install grub... (bios)"
    DEBIAN_FRONTEND=noninteractive chroot $CHROOT apt-get -y install grub-pc
fi

# Re-enable os-prober:
sed -i "s/#GRUB_DISABLE_OS_PROBER=false/# OS_PROBER re-enabled by Debian Calamares installation:\nGRUB_DISABLE_OS_PROBER=false/g" $CHROOT/etc/default/grub
chroot $CHROOT /usr/sbin/update-grub
SCRIPT
chmod +x "$baseline/$loader"

run_hook() {
    VESPER_ROOT="$1" sh "$hook"
}

check_success() {
    root=$1
    cal=$root/etc/calamares
    brand=$cal/branding/vesper

    run_hook "$root"

    # Compare the entire settings file, including the unchanged show and exec lists.
    sed -e 's/^branding: debian$/branding: vesper/' \
        -e '/^- exec:$/a\
  - vesper-espcheck@plan
' \
        -e '/^  - mount$/i\
  - vesper-diskname
' \
        -e '/^  - mount$/a\
  - vesper-espcheck
' \
        -e '/^  - fstab$/a\
  - shellprocess@vesper_crypttab
' \
        -e '/^  - displaymanager$/a\
  - shellprocess@vesper_screen_reader
' \
        -e '/^  - initramfs$/a\
  - shellprocess@vesper_unlock_check
' \
        -e '/^  - umount$/i\
  - shellprocess@vesper_efi_fallback\
  - shellprocess@vesper_cleanup
' "$baseline/etc/calamares/settings.conf" >"$work/settings.expected"
    cat >>"$work/settings.expected" <<'EOF'

# Vesper: opening an encrypted disk, UEFI fallback boot path, remove live-session-only files
# from the installed system, and check the plan before a disk is changed.
instances:
- id: vesper_crypttab
  module: shellprocess
  config: shellprocess_vesper_crypttab.conf
- id: vesper_screen_reader
  module: shellprocess
  config: shellprocess_vesper_screen_reader.conf
- id: vesper_unlock_check
  module: shellprocess
  config: shellprocess_vesper_unlock_check.conf
- id: vesper_efi_fallback
  module: shellprocess
  config: shellprocess_vesper_efi_fallback.conf
- id: vesper_cleanup
  module: shellprocess
  config: shellprocess_vesper_cleanup.conf
- id: plan
  module: vesper-espcheck
  config: vesper-espcheck-plan.conf
EOF
    diff -u "$work/settings.expected" "$cal/settings.conf"

    grep '^[[:blank:]]*efiBootloaderId:' "$cal/modules/bootloader.conf" >"$work/efi-id"
    printf '%s\n' 'efiBootloaderId: "vesper"' >"$work/efi-id.expected"
    diff -u "$work/efi-id.expected" "$work/efi-id"

    check_fallback_key "$cal/modules/bootloader.conf"

    sed 's/^crypttabOptions: .*/crypttabOptions: luks,discard/' "$baseline/etc/calamares/modules/fstab.conf" >"$work/fstab.expected"
    diff -u "$work/fstab.expected" "$cal/modules/fstab.conf"

    sed -E 's/^(show(Support|KnownIssues|ReleaseNotes)Url:[[:space:]]*)true$/\1false/' \
        "$baseline/etc/calamares/modules/welcome.conf" >"$work/welcome.expected"
    diff -u "$work/welcome.expected" "$cal/modules/welcome.conf"

    # Debian's file unchanged, then one hostname section whose template is just "vesper".
    { cat "$baseline/etc/calamares/modules/users.conf"
      printf '%s\n' '' '# Vesper: a neutral suggestion for the computer name.' 'hostname:' '    template: "vesper"'
    } >"$work/users.expected"
    diff -u "$work/users.expected" "$cal/modules/users.conf"

    grep -qx 'Name=Install Vesper' "$root/$launcher"
    grep -qx 'Icon=vesper-installer' "$root/$launcher"
    grep -qx 'Exec=vesper-install' "$root/$launcher"
    if grep -i debian "$root/$launcher"; then
        echo 'launcher still mentions Debian' >&2
        return 1
    fi
    # The line that starts the installer: with the address of the accessibility bus, and without
    # one as Debian has it. Everything else in that file stays.
    sed 's/^pkexec .*//' "$baseline/$starter" >"$work/starter.expected"
    sed 's/^pkexec .*//' "$root/$starter" | diff -u "$work/starter.expected" -
    # shellcheck disable=SC1090  # the edited file itself
    started() { (pkexec() { printf '<%s>' "$@"; }; xhost() { :; }; sudo() { :; }; DISPLAY=:0; . "$root/$starter"); }
    [ "$(VESPER_A11Y_BUS='' started)" = '<calamares>' ]
    bus='unix:path=/run/user/1000/at-spi/bus_0,guid=a b'
    [ "$(unset XAUTHORITY; VESPER_A11Y_BUS=$bus started)" = "<env><AT_SPI_BUS_ADDRESS=$bus><DISPLAY=:0><calamares>" ]
    [ "$(XAUTHORITY='/run/x y' VESPER_A11Y_BUS=$bus started)" = \
        "<env><AT_SPI_BUS_ADDRESS=$bus><DISPLAY=:0><XAUTHORITY=/run/x y><calamares>" ]
    # Compare all other launcher lines and preserve the mutable keys themselves.
    sed -E 's/^(Name|Icon|Comment|Keywords|Exec)=.*/\1=/' "$baseline/$launcher" >"$work/launcher.expected"
    sed -E 's/^(Name|Icon|Comment|Keywords|Exec)=.*/\1=/' "$root/$launcher" >"$work/launcher.actual"
    diff -u "$work/launcher.expected" "$work/launcher.actual"

    python3 - "$brand" "$baseline/etc/calamares/branding/vesper" <<'PY'
import re
import struct
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

brand, original = map(Path, sys.argv[1:])
description = (brand / "branding.desc").read_text()
assert "@VERSION@" not in description, "branding.desc still has @VERSION@"
for key, value in {"version": "0.1", "shortVersion": "0.1", "versionedName": "Vesper 0.1"}.items():
    matches = re.findall(rf"^ +{key}: *([^\n]+)$", description, re.MULTILINE)
    assert len(matches) == 1 and matches[0].strip().strip('"\'') == value, (key, matches)

for name, size in {"logo": (256, 256), "welcome": (600, 375)}.items():
    svg = ET.parse(original / f"{name}.svg").getroot()
    dimensions = (int(svg.attrib["width"]), int(svg.attrib["height"]))
    assert dimensions == size, f"{name}.svg: expected {size}, got {dimensions}"
    assert not (brand / f"{name}.svg").exists(), f"{name}.svg was not removed"
    png = brand / f"{name}.png"
    with png.open("rb") as image:
        header = image.read(24)
    assert header[:16] == b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR", f"{png}: invalid PNG header"
    actual = struct.unpack(">II", header[16:24])
    assert actual == dimensions, f"{png}: expected {dimensions}, got {actual}"
PY
}

success_and_repeat() {
    target=$work/installed
    cp -R "$baseline" "$target"
    check_success "$target"
    cp -R "$target" "$work/before-repeat"
    run_hook "$target"
    diff -r "$work/before-repeat" "$target"
}

check_fallback_key() {
    grep '^[[:space:]]*installEFIFallback:' "$1" >"$work/fallback.actual"
    printf '%s\n' 'installEFIFallback: false' >"$work/fallback.expected"
    diff -u "$work/fallback.expected" "$work/fallback.actual"
}

fallback_key_variant() {
    target=$work/fallback-key-$2
    cp -R "$baseline" "$target"
    conf=$target/etc/calamares/modules/bootloader.conf
    sed '/^installEFIFallback:/d' "$conf" >"$work/bootloader.edited"
    mv "$work/bootloader.edited" "$conf"
    [ -z "$1" ] || printf '%s\n' "$1" >>"$conf"
    run_hook "$target"
    check_fallback_key "$conf"
    if [ -z "$1" ]; then
        tail -n 1 "$conf" | grep -Fxq 'installEFIFallback: false'
    fi
}

unused_internet_url() {
    target=$work/unused-internet-url
    cp -R "$baseline" "$target"
    printf '%s\n' '    internetCheckUrl: http://example.com' '    # - internet' '    note: "no internet needed"' \
        >>"$target/etc/calamares/modules/welcome.conf"
    run_hook "$target"
}

upstream_vesper_id() {
    target=$work/upstream-vesper
    cp -R "$baseline" "$target"
    conf=$target/etc/calamares/modules/bootloader.conf
    printf '%s\n' 'efiBootloaderId: "vesper"' >>"$conf"
    sed 's/^installEFIFallback: true $/installEFIFallback: false/' "$conf" >"$work/bootloader.upstream"
    run_hook "$target"
    diff -u "$work/bootloader.upstream" "$conf"
}

space_in_path() {
    target="$work/root with spaces"
    cp -R "$baseline" "$target"
    check_success "$target"
}

# Debian's script, edited by the hook and run on a made-up target, writes its own
# sources.list with contrib added and nothing else changed.
installed_sources() {
    target=$work/sources
    cp -R "$baseline" "$target"
    run_hook "$target"
    mkdir -p "$work/mount-bin"
    printf '#!/bin/sh\necho "proc on $MADE_UP/proc type proc (rw)"\n' >"$work/mount-bin/mount"
    chmod +x "$work/mount-bin/mount"
    for from in "$baseline" "$target"; do
        MADE_UP=$work/calamares-root-$(basename "$from")
        export MADE_UP
        mkdir -p "$MADE_UP/etc/apt"
        PATH="$work/mount-bin:$PATH" "$from/$sources"
    done
    sed 's/ main non-free-firmware$/ main contrib non-free-firmware/' \
        "$work/calamares-root-debian/etc/apt/sources.list" >"$work/sources.expected"
    [ "$(grep -c '^deb.* trixie.* main contrib non-free-firmware$' "$work/sources.expected")" -eq 8 ]
    diff -u "$work/sources.expected" "$work/calamares-root-sources/etc/apt/sources.list"
}

# Debian's script, edited by the hook, installs what asks for the passphrase on an encrypted disk
# whatever its name is, and only there. Run up to there: the rest needs a real system.
passphrase_programs() {
    target=$work/loader
    cp -R "$baseline" "$target"
    run_hook "$target"
    run_hook "$target"
    diff "$baseline/$loader" "$target/$loader" >"$work/loader.diff" || :
    [ "$(grep -c '^[<>]' "$work/loader.diff")" -eq 2 ]
    bin=$work/loader-bin made_up=$work/calamares-root-loader
    export made_up
    mkdir -p "$bin" "$made_up/etc/initramfs-tools/conf.d"
    printf '#!/bin/sh\necho "$disk on $made_up type ext4 (rw)"; echo "proc on $made_up/proc type proc (rw)"\n' >"$bin/mount"
    # The real one adds a btrfs subvolume to the disk, unless it gets -v.
    printf '#!/bin/sh\ncase $* in "-nvro SOURCE $made_up") echo "$disk" ;; *) echo "$disk[/@]" ;; esac\n' >"$bin/findmnt"
    printf '#!/bin/sh\n[ "$*" = "-ndro TYPE $disk" ] && echo "$type"\n' >"$bin/lsblk"
    printf '#!/bin/sh\necho "$*" >>"$made_up/ran"\n' >"$bin/chroot"
    chmod +x "$bin"/*
    sed '/^echo "Running bootloader-config/,$d' "$target/$loader" >"$work/loader-start"
    for case in crypt:/dev/mapper/Vesper crypt:/dev/mapper/luks-1234 part:/dev/sda2 lvm:/dev/mapper/luks; do
        type=${case%%:*} disk=${case#*:}
        export type disk
        rm -f "$made_up/ran" "$made_up/etc/initramfs-tools/conf.d/initramfs-permissions"
        PATH="$bin:$PATH" bash "$work/loader-start"
        if [ "$type" = crypt ]; then
            [ "$(cat "$made_up/ran")" = "$made_up apt-get -y install cryptsetup-initramfs cryptsetup keyutils" ] &&
                [ "$(cat "$made_up/etc/initramfs-tools/conf.d/initramfs-permissions")" = UMASK=0077 ]
        else
            [ ! -e "$made_up/ran" ] && [ ! -e "$made_up/etc/initramfs-tools/conf.d/initramfs-permissions" ]
        fi || { echo "wrong for $case" >&2; return 1; }
    done
}

reject_hook() {
    target=$work/$1
    if [ "$1" = missing-helper ]; then target=$target-$(printf %s "$3" | tr / -); fi
    cp -R "$baseline" "$target"
    settings=$target/etc/calamares/settings.conf
    case $1 in
        missing-settings) rm "$settings" ;;
        no-mount|duplicate-mount|late-mount-with-espcheck|unpack-first|misplaced-espcheck|late-plan|late-diskname)
            case $1 in
                late-diskname) edit='/^  - mount$/a\
  - vesper-diskname
' ;;
                no-mount) edit='/^  - mount$/d' ;;
                duplicate-mount) edit='/^  - mount$/p' ;;
                late-mount-with-espcheck) edit='/^  - mount$/a\
  - vesper-espcheck
/^  - umount$/i\
  - mount
' ;;
                unpack-first) edit='s/^  - mount$/  - unpackfs/; t
                                    s/^  - unpackfs$/  - mount/' ;;
                misplaced-espcheck) edit='/^- exec:$/a\
  - vesper-espcheck@plan
/^  - unpackfs$/a\
  - vesper-espcheck
' ;;
                late-plan) edit='/^  - mount$/i\
  - vesper-espcheck@plan
/^  - mount$/a\
  - vesper-espcheck
' ;;
            esac
            sed "$edit" "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        missing-helper) rm "$target/$3" ;;
        other-start) sed 's/^pkexec calamares$/pkexec calamares -d/' "$baseline/$starter" >"$target/$starter" ;;
        two-starts) sed 's/^pkexec calamares$/&; pkexec true/p' "$baseline/$starter" >"$target/$starter" ;;
        no-umount)
            sed '/^  - umount$/d' "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        duplicate-umount)
            sed '/^  - umount$/p' "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        wrong-order)
            awk '$0 == "  - bootloader" { next } { print } $0 == "  - umount" { print "  - bootloader" }' \
                "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        unrelated-instances)
            cat >>"$settings" <<'EOF'

instances:
- id: unrelated
  module: shellprocess
  config: shellprocess_unrelated.conf
EOF
            ;;
        no-fstab-step|no-displaymanager-step|no-initramfs-step)
            step=${1#no-}
            sed "/^  - ${step%-step}\$/d" "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        misplaced-crypttab)
            sed '/^  - bootloader$/a\
  - shellprocess@vesper_crypttab
' "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        initramfs-first)
            awk '$0 == "  - initramfs" { next } { print } $0 == "  - fstab" { print "  - initramfs" }' \
                "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        other-crypttab-options)
            sed 's/^crypttabOptions: .*/crypttabOptions: luks,keyscript=\/bin\/cat/' \
                "$target/etc/calamares/modules/fstab.conf" >"$work/fstab.edited"
            mv "$work/fstab.edited" "$target/etc/calamares/modules/fstab.conf" ;;
        reader-first)
            awk '/^- exec:$/ { on = 1 } on && $0 == "  - users" { next } { print }
                on && $0 == "  - displaymanager" { print "  - users" }' "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        reader-not-cleaned)
            sed '/keep-screen-reader/d' "$includes/etc/calamares/modules/shellprocess_vesper_cleanup.conf" \
                >"$target/etc/calamares/modules/shellprocess_vesper_cleanup.conf" ;;
        unlock-not-cleaned)
            sed '/disk-unlock/d' "$includes/etc/calamares/modules/shellprocess_vesper_cleanup.conf" \
                >"$target/etc/calamares/modules/shellprocess_vesper_cleanup.conf" ;;
        missing-locale-conf) rm "$target/etc/calamares/modules/locale.conf" ;;
        unknown-zone)
            sed 's/^zone: .*/zone: "Helena"/' "$includes/etc/calamares/modules/locale.conf" \
                >"$target/etc/calamares/modules/locale.conf" ;;
        no-zone) printf '%s\n' --- >"$target/etc/calamares/modules/locale.conf" ;;
        geoip) printf 'geoip:\n    style: "json"\n' >>"$target/etc/calamares/modules/locale.conf" ;;
        geoip-welcome) printf 'geoip:\n    style: "xml"\n' >>"$target/etc/calamares/modules/welcome.conf" ;;
        geoip-shipped)
            mkdir -p "$target/usr/share/calamares/modules"
            printf 'geoip:\n    style: "json"\n' >"$target/usr/share/calamares/modules/locale.conf" ;;
        geoip-quoted) printf '"geoip" :\n    style: "json"\n' >>"$target/etc/calamares/modules/locale.conf" ;;
        internet) # Debian's list, with one entry more and no internetCheckUrl.
            sed 's/^        - power$/&\
        - internet/' "$target/etc/calamares/modules/welcome.conf" >"$work/welcome.edited"
            mv "$work/welcome.edited" "$target/etc/calamares/modules/welcome.conf" ;;
        internet-quoted) printf '    also:\n        -  "internet"  # comment\n' >>"$target/etc/calamares/modules/welcome.conf" ;;
        internet-inline) printf '    check: [ storage, internet, ram ]\n' >>"$target/etc/calamares/modules/welcome.conf" ;;
        internet-last) printf "    check: [storage,'internet']\\n" >>"$target/etc/calamares/modules/welcome.conf" ;;
        session-not-executable) chmod -x "$target/$session" ;;
        session-renamed) mv "$target/$session" "$target/${session%/*}/2100-vesper-session" ;;
        session-not-cleaned)
            sed '/2000-vesper-session/d' "$includes/etc/calamares/modules/shellprocess_vesper_cleanup.conf" \
                >"$target/etc/calamares/modules/shellprocess_vesper_cleanup.conf" ;;
        plan-conf-without-when) echo --- >"$target/etc/calamares/modules/vesper-espcheck-plan.conf" ;;
        other-log-texts)
            LC_ALL=C sed 's/mountPoint:/mount_point:/' "$target/$partition_module" >"$work/module.edited"
            cat "$work/module.edited" >"$target/$partition_module" ;;
        other-job-texts)
            LC_ALL=C sed 's/+wt/+weight/' "$target/$library" >"$work/module.edited"
            cat "$work/module.edited" >"$target/$library" ;;
        unpatched-log)
            LC_ALL=C sed 's/biosGrub://' "$target/$partition_module" >"$work/module.edited"
            cat "$work/module.edited" >"$target/$partition_module" ;;
        missing-efi-fallback) rm "$target/etc/calamares/modules/shellprocess_vesper_efi_fallback.conf" ;;
        no-sources-step)
            sed '/^  - sources-final$/d' "$settings" >"$work/settings.edited"
            mv "$work/settings.edited" "$settings" ;;
        sources-*)
            case $1 in
                sources-components) edit='s/-backports main non-free-firmware$/-backports main/' ;;
                sources-one-less) edit='/^deb-src .*-updates /d' ;;
                sources-one-more) edit='/^deb .*-updates /{p;s/-updates/-proposed/;}' ;;
                sources-duplicate) edit='/^deb .*-updates /{p;s/^deb/deb-src/;}' ;;
                sources-other-file) edit='s,/etc/apt/sources.list$,/etc/apt/sources.list.d/debian.sources,' ;;
            esac
            sed "$edit" "$target/$sources" >"$work/sources.edited"
            if cmp -s "$target/$sources" "$work/sources.edited"; then echo 'nothing edited' >&2; return 1; fi
            cat "$work/sources.edited" >"$target/$sources" ;;
        other-loader)
            sed 's/cut -c -16/cut -c 1-16/' "$target/$loader" >"$work/loader.edited"
            cat "$work/loader.edited" >"$target/$loader" ;;
        missing-version) printf '%s\n' 'ID=vesper' >"$target/$os_release" ;;
        version-with-space) printf '%s\n' 'VERSION_ID="0.1 beta"' >"$target/$os_release" ;;
        version-with-slash) printf '%s\n' 'VERSION_ID="0.1/beta"' >"$target/$os_release" ;;
        unexpected-launcher)
            sed 's/^Name=Install Debian$/Name=Install Something/' "$target/$launcher" >"$work/launcher.edited"
            mv "$work/launcher.edited" "$target/$launcher" ;;
        missing-users) rm "$target/etc/calamares/modules/users.conf" ;;
        upstream-hostname)
            printf '%s\n' 'hostname:' '    template: "${first}-${product}"' >>"$target/etc/calamares/modules/users.conf" ;;
        indented-hostname)
            printf '%s\n' '  hostname:' '    template: "vesper"' >>"$target/etc/calamares/modules/users.conf" ;;
        missing-icon) rm "$target/$icon" ;;
        missing-logo) rm "$target/etc/calamares/branding/vesper/logo.svg" ;;
        unexpected-efi-id)
            printf '%s\n' 'efiBootloaderId: "other"' >>"$target/etc/calamares/modules/bootloader.conf" ;;
        debian-efi-id)
            printf '%s\n' 'efiBootloaderId: "debian"' >>"$target/etc/calamares/modules/bootloader.conf" ;;
        duplicate-vesper-efi-id)
            printf '%s\n' 'efiBootloaderId: "vesper"' 'efiBootloaderId: "vesper"' \
                >>"$target/etc/calamares/modules/bootloader.conf" ;;
        mixed-efi-ids)
            printf '%s\n' 'efiBootloaderId: "vesper"' 'efiBootloaderId: "debian"' \
                >>"$target/etc/calamares/modules/bootloader.conf" ;;
        indented-efi-id)
            conf=$target/etc/calamares/modules/bootloader.conf
            printf '%s\n' '  efiBootloaderId: "vesper"' >>"$conf"
            cp "$conf" "$work/bootloader.before-rejection" ;;
    esac

    if run_hook "$target" 2>"$work/hook.stderr"; then
        printf 'hook unexpectedly accepted %s\n' "$1" >&2
        return 1
    fi
    if ! grep -Fq -- "$2" "$work/hook.stderr"; then
        printf 'hook stderr did not mention %s\n' "$2" >&2
        cat "$work/hook.stderr" >&2
        return 1
    fi
    if [ "$1" = indented-efi-id ]; then
        diff -u "$work/bootloader.before-rejection" "$conf"
    fi
}

list_packages() {
    awk '{ sub(/#.*/, ""); for (i = 1; i <= NF; i++) print $i }' "$1"
}

check_installer_package_lists() {
    lists=config/package-lists
    efi_list=$lists/installer-efi.list.binary
    bios_list=$lists/installer-bios.list.binary
    for list in "$efi_list" "$bios_list"; do
        [ -f "$list" ] || { printf 'missing %s\n' "$list" >&2; return 1; }
    done

    list_packages "$efi_list" >"$work/efi.packages"
    list_packages "$bios_list" >"$work/bios.packages"

    # calamares-bootloader-config installs these when booting via UEFI or using encryption.
    for package in grub-efi cryptsetup-initramfs cryptsetup keyutils; do
        grep -Fxq "$package" "$work/efi.packages" || {
            printf '%s is missing Calamares package %s\n' "$efi_list" "$package" >&2
            return 1
        }
    done
    printf '%s\n' cryptsetup cryptsetup-initramfs grub-efi grub-efi-amd64 \
        grub-efi-amd64-signed keyutils shim-signed >"$work/efi.expected"
    LC_ALL=C sort "$work/efi.packages" >"$work/efi.sorted"
    diff -u "$work/efi.expected" "$work/efi.sorted"

    printf '%s\n' grub-pc >"$work/bios.expected"
    diff -u "$work/bios.expected" "$work/bios.packages"
    # Each binary list is resolved in one apt run. grub-pc conflicts with grub-efi-amd64.
    for list in "$lists"/*.list.binary; do
        [ "$list" != "$bios_list" ] || continue
        list_packages "$list" >"$work/binary.packages"
        if grep -Fxq grub-pc "$work/binary.packages"; then
            printf 'grub-pc belongs only in %s (also found in %s)\n' "$bios_list" "$list" >&2
            return 1
        fi
    done
}

check_cleanup_module() {
    set -- "$includes"/usr/lib/live/config/[0-9][0-9][0-9][0-9]-*-session
    [ "$#" -eq 1 ] && [ -f "$1" ] || {
        echo 'expected one live-session component under usr/lib/live/config' >&2
        return 1
    }
    module=$includes/etc/calamares/modules/shellprocess_vesper_cleanup.conf
    grep -qx 'dontChroot: false' "$module"
    component=${1#"$includes/"}

    live_config=$includes/etc/live/config.conf.d/vesper.conf
    [ -f "$live_config" ] || {
        printf 'missing live-config fixture %s\n' "$live_config" >&2
        return 1
    }
    target="$work/cleanup root"
    mkdir -p "$target/etc" "$target/$(dirname "$component")"
    cp -R "$baseline/usr/." "$target/usr"
    cp "$includes/$component" "$target/$component"
    cp -R "$includes/etc/live" "$target/etc/"
    find "$target/etc/live" \( -type f -o -type l \) -print >"$work/live-files"
    printf '%s\n' keep >"$target/usr/lib/vesper/unrelated"
    module_commands "$module" >"$work/cleanup.commands"
    python3 -I - "$work/cleanup.commands" "$target" <<'PY'
import shlex
import subprocess
import sys
from pathlib import Path

commands, root = map(Path, sys.argv[1:])
saw_rmdir = False
for command in commands.read_text().splitlines():
    optional = command.startswith("-")
    program, *args = shlex.split(command[1:] if optional else command)
    assert program in ("rm", "rmdir"), command
    if program == "rmdir":
        assert optional, command
        saw_rmdir = True
    argv = [program]
    for arg in args:
        if arg in ("-f", "-rf"):
            argv.append(arg)
        elif program == "rmdir" and arg == "--ignore-fail-on-non-empty":
            # BSD rmdir lacks this switch. This whole command is non-fatal.
            continue
        else:
            path = Path(arg)
            assert path.anchor == "/" and ".." not in path.parts and path != Path("/"), command
            argv.append(str(root / path.relative_to("/")))
    subprocess.run(argv, check=not optional, stderr=subprocess.DEVNULL if optional else None)
assert saw_rmdir, "missing cleanup rmdir"
PY
    while IFS= read -r file; do
        [ ! -e "$file" ] && [ ! -L "$file" ] || { printf 'cleanup left %s\n' "$file" >&2; return 1; }
    done <"$work/live-files"
    for file in "$component" usr/local/bin/vesper-install "$espcheck" "$diskname" "$unlock" "$reader"; do
        [ ! -e "$target/$file" ] || { printf 'cleanup left %s\n' "$file" >&2; return 1; }
    done
    grep -Fxq keep "$target/usr/lib/vesper/unrelated"
    # GRUB updates on the installed system need this one.
    [ -x "$target/$fallback" ] || { printf 'cleanup removed %s\n' "$fallback" >&2; return 1; }
}

check_efi_fallback_module() {
    module=$includes/etc/calamares/modules/shellprocess_vesper_efi_fallback.conf
    grep -qx 'dontChroot: false' "$module"
    commands=$(module_commands "$module")
    [ "$commands" = '/usr/lib/vesper/efi-fallback install ${gs[firmwareType]} ${gs[efiSystemPartition]}' ] || {
        printf 'unexpected EFI fallback script: %s\n' "$commands" >&2
        return 1
    }
}

module_commands() {
    # These modules use one double-quoted command per list item. Reject any
    # unrecognised item rather than silently counting only the ones we handle.
    python3 -I - "$1" <<'PY'
import json
import re
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text().splitlines()
assert lines.count("script:") == 1
for line in lines[lines.index("script:") + 1:]:
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    if not line[0].isspace() and not line.startswith("-"):
        break
    item = re.fullmatch(r'\s*-\s+(".*")\s*', line)
    assert item, line
    command = json.loads(item[1])
    assert command and "\n" not in command, line
    print(command)
PY
}

run_case() {
    label=$1
    shift
    (set -e; "$@") >"$work/case.log" 2>&1
    case $? in
        0) printf 'PASS: %s\n' "$label" ;;
        *) printf 'FAIL: %s\n' "$label" >&2
           cat "$work/case.log" >&2
           failed=1 ;;
    esac
}

failed=0
set +e
# A changed program of Debian's needs its reason in the list of sources, or the build fails at its
# very end (settings in /etc don't).
check_changed_are_known() {
    target=$work/changed-files
    cp -R "$baseline" "$target"
    run_hook "$target"
    (cd "$baseline" && find usr -type f) | sort >"$work/debian-files"
    changed=0
    while IFS= read -r file; do
        ! cmp -s "$baseline/$file" "$target/$file" || continue
        changed=$((changed + 1))
        grep -q "^changed  */$file " tools/build/source-bundle.known || {
            echo "the hook changes /$file, and tools/build/source-bundle.known doesn't say why" >&2
            return 1
        }
    done <"$work/debian-files"
    [ "$changed" -ge 3 ]
}
run_case 'installer: every file of Debian that changes has its reason' check_changed_are_known
run_case 'installer: offline EFI and BIOS package lists cover Calamares and keep conflicting GRUB packages apart' check_installer_package_lists
run_case 'installer: brands the Debian fixtures, renders PNGs and preserves the tree on repeat' success_and_repeat
run_case 'installer: handles a root path with spaces' space_in_path
run_case 'installer: rejects missing settings.conf' reject_hook missing-settings 'missing '"$work/missing-settings/etc/calamares/settings.conf"
run_case 'installer: rejects another way of starting the installer' reject_hook other-start "doesn't start the installer"
run_case 'installer: rejects two starts of the installer' reject_hook two-starts "doesn't start the installer"
run_case 'installer: rejects a missing unmount step' reject_hook no-umount "no single '  - umount' step"
run_case 'installer: rejects duplicate unmount steps' reject_hook duplicate-umount "no single '  - umount' step"
run_case 'installer: rejects bootloader after umount' reject_hook wrong-order 'Vesper steps are not between bootloader and umount'
run_case 'installer: rejects a missing mount step' reject_hook no-mount "no single '  - mount' step"
run_case 'installer: rejects duplicate mount steps' reject_hook duplicate-mount "no single '  - mount' step"
run_case 'installer: rejects a later duplicate mount step with vesper-espcheck already in place' reject_hook late-mount-with-espcheck "no single '  - mount' step"
run_case 'installer: rejects unpackfs before mount' reject_hook unpack-first "install steps don't start"
run_case 'installer: rejects a misplaced existing vesper-espcheck' reject_hook misplaced-espcheck "install steps don't start"
run_case 'installer: rejects a plan check after the partition step' reject_hook late-plan "install steps don't start"
run_case 'installer: rejects a disk that gets its name after it was mounted' reject_hook late-diskname "install steps don't start"
for file in usr/local/bin/vesper-install usr/bin/kdialog usr/bin/ntfs-3g.probe "$espcheck/module.desc" "$espcheck/main.py" \
    "$diskname/module.desc" "$diskname/main.py" "$fallback" "$unlock" \
    etc/calamares/modules/vesper-espcheck-plan.conf etc/calamares/modules/partition.conf \
    etc/calamares/modules/shellprocess_vesper_crypttab.conf etc/calamares/modules/shellprocess_vesper_unlock_check.conf; do
    run_case "installer: requires $file" reject_hook missing-helper "$file" "$file"
done
for case in session-not-executable session-renamed; do
    run_case "installer: rejects an image whose live session would not be set up ($case)" \
        reject_hook "$case" "the live session would not run"
done
run_case 'installer: requires live-config' reject_hook missing-helper 'the live session would not run' usr/bin/live-config
run_case 'installer: rejects a cleanup that leaves the live-session component' \
    reject_hook session-not-cleaned 'the cleanup step does not remove'
run_case 'installer: rejects a plan check that is not told to be one' reject_hook plan-conf-without-when 'vesper-espcheck-plan.conf'
run_case "installer: rejects a Calamares without its partition module" reject_hook missing-helper \
    "Calamares' partition module no longer logs" "$partition_module"
run_case 'installer: rejects a Calamares that logs its plan in other words' reject_hook other-log-texts "no longer logs 'mountPoint:'"
run_case 'installer: rejects a Calamares that lists its jobs in other words' reject_hook other-job-texts "no longer logs '+wt'"
run_case 'installer: rejects a Calamares without our patches' reject_hook unpatched-log "no longer logs 'biosGrub:'"
for step in fstab displaymanager initramfs; do
    run_case "installer: rejects a missing $step step" reject_hook "no-$step-step" "no single '  - $step' step"
done
run_case 'installer: rejects a crypttab step in another place' reject_hook misplaced-crypttab 'not right after fstab and initramfs'
run_case 'installer: rejects an initrd made before the kernel is in place' reject_hook initramfs-first "the installer's steps have another order"
run_case 'installer: rejects other options for crypttab' reject_hook other-crypttab-options 'crypttabOptions is not'
run_case 'installer: rejects a new account made after its screen reader is set' reject_hook reader-first 'does not come after the new account'
run_case 'installer: rejects a cleanup that leaves keep-screen-reader' reject_hook reader-not-cleaned 'does not remove /usr/lib/vesper/keep-screen-reader'
run_case 'installer: requires keep-screen-reader' reject_hook missing-helper 'missing' "$reader"
run_case 'installer: rejects a cleanup that leaves disk-unlock' reject_hook unlock-not-cleaned 'does not remove /usr/lib/vesper/disk-unlock'
run_case 'installer: rejects an unrelated instances block' reject_hook unrelated-instances 'instance vesper_crypttab not defined exactly once'
run_case 'installer: requires the EFI fallback module' reject_hook missing-efi-fallback 'shellprocess_vesper_efi_fallback.conf'
run_case 'installer: requires locale.conf' reject_hook missing-locale-conf 'etc/calamares/modules/locale.conf'
run_case 'installer: rejects a zone Calamares would replace with New York' reject_hook unknown-zone 'Atlantic/Helena in'
run_case 'installer: rejects a locale.conf without a zone' reject_hook no-zone 'is not in zone.tab'
for case in geoip geoip-quoted geoip-welcome geoip-shipped; do
    run_case "installer: rejects a location lookup ($case)" reject_hook "$case" 'the installer would look up where the computer is'
done
for case in internet internet-quoted internet-inline internet-last; do
    run_case "installer: rejects a check whether it is online ($case)" reject_hook "$case" 'the installer would ask a server whether'
done
run_case 'installer: an internetCheckUrl nobody uses, or the word in a comment, is no reason to stop' unused_internet_url
run_case 'installer: an installed system keeps contrib in its package sources' installed_sources
run_case 'installer: requires the script that writes the package sources' reject_hook missing-helper "$sources" "$sources"
run_case 'installer: rejects settings without the sources-final step' reject_hook no-sources-step "no single '  - sources-final' step"
run_case 'installer: rejects package sources with other components' reject_hook sources-components 'no single deb line with contrib for trixie-backports'
run_case 'installer: rejects package sources with a line missing' reject_hook sources-one-less 'no single deb-src line with contrib for trixie-updates'
run_case 'installer: rejects package sources with a line more' reject_hook sources-one-more 'not eight package sources'
run_case 'installer: rejects package sources with a line twice' reject_hook sources-duplicate 'no single deb-src line with contrib for trixie-updates'
run_case 'installer: rejects package sources written elsewhere' reject_hook sources-other-file "doesn't write etc/apt/sources.list once"
run_case 'installer: an encrypted disk gets what asks for the passphrase, whatever its name' passphrase_programs
run_case 'installer: requires the script before the boot loader step' reject_hook missing-helper "$loader" "$loader"
run_case 'installer: rejects another way to find out about encryption' reject_hook other-loader 'finds out in another way'
run_case 'installer: rejects missing VERSION_ID' reject_hook missing-version 'no VERSION_ID'
run_case 'installer: rejects a space in VERSION_ID' reject_hook version-with-space "unexpected VERSION_ID '0.1 beta'"
run_case 'installer: rejects a slash in VERSION_ID' reject_hook version-with-slash "unexpected VERSION_ID '0.1/beta'"
run_case 'installer: rejects an unexpected launcher name' reject_hook unexpected-launcher 'launcher name not set'
run_case 'installer: rejects missing users.conf' reject_hook missing-users 'modules/users.conf'
run_case "installer: rejects an upstream hostname section that isn't Vesper's" reject_hook upstream-hostname 'the suggested computer name is not "vesper"'
run_case 'installer: rejects an indented hostname section instead of adding a second' reject_hook indented-hostname 'the suggested computer name is not "vesper"'
run_case 'installer: rejects a missing icon' reject_hook missing-icon 'missing vesper-installer.svg'
run_case 'installer: rejects missing logo SVG and PNG' reject_hook missing-logo 'missing or empty '"$work/missing-logo/etc/calamares/branding/vesper/logo.png"
run_case 'installer: rejects a different EFI bootloader ID' reject_hook unexpected-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects an upstream EFI bootloader ID of debian' reject_hook debian-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects two vesper EFI bootloader ID lines' reject_hook duplicate-vesper-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects both vesper and debian EFI bootloader ID lines' reject_hook mixed-efi-ids 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects an indented EFI bootloader ID instead of adding a second' reject_hook indented-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: keeps an upstream vesper EFI bootloader ID unchanged' upstream_vesper_id
run_case 'installer: normalises an indented fallback key' fallback_key_variant '  installEFIFallback: true' indented
run_case 'installer: normalises a capitalised fallback value' fallback_key_variant 'installEFIFallback: True' capitalised
run_case 'installer: appends a missing fallback key' fallback_key_variant '' absent
run_case 'installer: cleanup module removes installer helpers, the live-session component and every shipped file under /etc/live in the target chroot' check_cleanup_module
# The packages step removes calamares-settings-debian from the installed system, and autoremove
# what only it needed. A package we list by name is wanted for its own sake, and stays.
check_installer_leaves() {
    for list in "${1:-config/package-lists}"/*.list.chroot; do list_packages "$list"; done >"$work/chroot.packages"
    if grep -qx calamares "$work/chroot.packages"; then
        echo 'calamares is listed by name, so it stays on installed systems' >&2
        return 1
    fi
    # What vesper-desktop and the others ask for stays just the same.
    if sh tools/build/image-packages.sh | grep -qx calamares; then
        echo 'a package of ours asks for calamares, so it stays on installed systems' >&2
        return 1
    fi
    grep -qx calamares-settings-debian "$work/chroot.packages"
}
run_case 'installer: calamares itself is not listed, so it leaves with its settings' check_installer_leaves
notices_listed_calamares() {
    for line in calamares 'kdialog calamares' '  calamares  # the installer'; do
        rm -rf "$work/lists"
        mkdir "$work/lists"
        cp config/package-lists/*.list.chroot "$work/lists/"
        printf '%s\n' "$line" >>"$work/lists/desktop.list.chroot"
        if check_installer_leaves "$work/lists" 2>/dev/null; then echo "not noticed: $line" >&2; return 1; fi
    done
}
run_case 'installer: notices calamares anywhere on a line of a package list' notices_listed_calamares
run_case 'installer: EFI fallback module runs one required command in the target chroot' check_efi_fallback_module
check_unlock_modules() {
    for name in crypttab:crypttab unlock_check:check; do
        module=$includes/etc/calamares/modules/shellprocess_vesper_${name%:*}.conf
        grep -qx 'dontChroot: false' "$module"
        [ "$(module_commands "$module")" = "/usr/lib/vesper/disk-unlock ${name#*:}" ]
    done
}
run_case 'installer: the steps for an encrypted disk run in the target chroot and must succeed' check_unlock_modules
# In the live session, where the screen reader runs; the installation goes on if it fails.
check_reader_module() {
    module=$includes/etc/calamares/modules/shellprocess_vesper_screen_reader.conf
    grep -qx 'dontChroot: true' "$module"
    [ "$(module_commands "$module")" = '-/usr/lib/vesper/keep-screen-reader ${gs[rootMountPoint]} ${gs[username]}' ]
}
run_case 'installer: the step for the screen reader runs in the live session and may fail' check_reader_module
# Calamares drops the whole list, and says so only in its log, if an entry has no name or size.
check_partition_conf() {
    grep -vE '^[[:space:]]*(#|$)' "$includes/etc/calamares/modules/partition.conf" >"$work/partition.actual"
    cat >"$work/partition.expected" <<'EOF'
---
partitionLayout:
    - name: ""
      filesystem: "ext4"
      noEncrypt: true
      mountPoint: "/boot"
      size: 2G
      minSize: 1G
    - name: ""
      filesystem: "ext4"
      mountPoint: "/"
      size: 100%
luksGeneration: luks2
preCheckEncryption: true
userSwapChoices: [ file ]
initialSwapChoice: file
showNotEncryptedBootMessage: false
EOF
    diff -u "$work/partition.expected" "$work/partition.actual"
}
run_case 'installer: an unencrypted /boot, the rest for /, LUKS2, encryption ticked and a swap file' check_partition_conf
check_no_hibernation() {
    for key in AllowHibernation AllowHybridSleep AllowSuspendThenHibernate; do
        grep -qx "$key=no" src/vesper-defaults/usr/lib/systemd/sleep.conf.d/vesper.conf
    done
    grep -qx '\[Sleep\]' src/vesper-defaults/usr/lib/systemd/sleep.conf.d/vesper.conf
}
run_case 'installer: installed systems do not hibernate' check_no_hibernation
exit "$failed"
