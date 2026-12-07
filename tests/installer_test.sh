#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"
unset PYTHONOPTIMIZE

hook=config/hooks/live/0400-installer.hook.chroot
includes=config/includes.chroot
launcher=usr/share/applications/calamares-install-debian.desktop
icon=usr/share/icons/hicolor/scalable/apps/vesper-installer.svg
os_release=usr/lib/os-release
baseline=$work/debian
mkdir -p "$baseline/etc" "$baseline/usr/lib" "$baseline/$(dirname "$launcher")" "$baseline/$(dirname "$icon")"
cp -R "$includes/etc/calamares" "$baseline/etc/"
cp "$includes/$icon" "$baseline/$icon"
printf '%s\n' 'VERSION_ID="0.1"' >"$baseline/$os_release"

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
installEFIFallback: true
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
        -e '/^  - umount$/i\
  - shellprocess@vesper_efi_fallback\
  - shellprocess@vesper_cleanup
' "$baseline/etc/calamares/settings.conf" >"$work/settings.expected"
    cat >>"$work/settings.expected" <<'EOF'

# Vesper: UEFI fallback boot path, and remove live-session-only files from the
# installed system.
instances:
- id: vesper_efi_fallback
  module: shellprocess
  config: shellprocess_vesper_efi_fallback.conf
- id: vesper_cleanup
  module: shellprocess
  config: shellprocess_vesper_cleanup.conf
EOF
    diff -u "$work/settings.expected" "$cal/settings.conf"

    grep '^[[:blank:]]*efiBootloaderId:' "$cal/modules/bootloader.conf" >"$work/efi-id"
    printf '%s\n' 'efiBootloaderId: "vesper"' >"$work/efi-id.expected"
    diff -u "$work/efi-id.expected" "$work/efi-id"

    sed -E 's/^(show(Support|KnownIssues|ReleaseNotes)Url:[[:space:]]*)true$/\1false/' \
        "$baseline/etc/calamares/modules/welcome.conf" >"$work/welcome.expected"
    diff -u "$work/welcome.expected" "$cal/modules/welcome.conf"

    grep -qx 'Name=Install Vesper' "$root/$launcher"
    grep -qx 'Icon=vesper-installer' "$root/$launcher"
    grep -qx 'Exec=calamares-install-debian' "$root/$launcher"
    if grep -Ei '^(Comment|Keywords)=.*debian' "$root/$launcher"; then
        echo 'launcher Comment or Keywords still mentions Debian' >&2
        return 1
    fi
    # Compare all other launcher lines and preserve the mutable keys themselves.
    sed -E 's/^(Name|Icon|Comment|Keywords)=.*/\1=/' "$baseline/$launcher" >"$work/launcher.expected"
    sed -E 's/^(Name|Icon|Comment|Keywords)=.*/\1=/' "$root/$launcher" >"$work/launcher.actual"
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

upstream_vesper_id() {
    target=$work/upstream-vesper
    cp -R "$baseline" "$target"
    conf=$target/etc/calamares/modules/bootloader.conf
    printf '%s\n' 'efiBootloaderId: "vesper"' >>"$conf"
    cp "$conf" "$work/bootloader.upstream"
    run_hook "$target"
    diff -u "$work/bootloader.upstream" "$conf"
}

space_in_path() {
    target="$work/root with spaces"
    cp -R "$baseline" "$target"
    check_success "$target"
}

reject_hook() {
    target=$work/$1
    cp -R "$baseline" "$target"
    settings=$target/etc/calamares/settings.conf
    case $1 in
        missing-settings) rm "$settings" ;;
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
        missing-efi-fallback) rm "$target/etc/calamares/modules/shellprocess_vesper_efi_fallback.conf" ;;
        missing-version) printf '%s\n' 'ID=vesper' >"$target/$os_release" ;;
        version-with-space) printf '%s\n' 'VERSION_ID="0.1 beta"' >"$target/$os_release" ;;
        version-with-slash) printf '%s\n' 'VERSION_ID="0.1/beta"' >"$target/$os_release" ;;
        unexpected-launcher)
            sed 's/^Name=Install Debian$/Name=Install Something/' "$target/$launcher" >"$work/launcher.edited"
            mv "$work/launcher.edited" "$target/$launcher" ;;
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

check_cleanup_path() {
    path=${1#"$includes"}
    awk -v command="- \"rm -f $path\"" '
        /^script: *$/ { script = 1; next }
        /^[[:alpha:]]/ { script = 0 }
        script && /^[[:blank:]]+- / {
            sub(/^[[:blank:]]+/, "")
            if ($0 == command) found = 1
        }
        END { exit !found }
    ' "$module" || {
        printf 'cleanup module script does not remove %s\n' "$path" >&2
        return 1
    }
}

check_cleanup_module() {
    set -- "$includes"/usr/lib/live/config/[0-9][0-9][0-9][0-9]-*-session
    [ "$#" -eq 1 ] && [ -f "$1" ] || {
        echo 'expected one live-session component under usr/lib/live/config' >&2
        return 1
    }
    module=$includes/etc/calamares/modules/shellprocess_vesper_cleanup.conf
    grep -qx 'dontChroot: false' "$module"
    check_cleanup_path "$1"

    live_config=$includes/etc/live/config.conf.d/vesper.conf
    [ -f "$live_config" ] || {
        printf 'missing live-config fixture %s\n' "$live_config" >&2
        return 1
    }
    check_cleanup_path "$live_config"

    find "$includes/etc/live" \( -type f -o -type l \) -print >"$work/live-files"
    while IFS= read -r file; do
        [ "$file" != "$live_config" ] || continue
        check_cleanup_path "$file" || return 1
    done <"$work/live-files"
}

check_efi_fallback_module() {
    module=$includes/etc/calamares/modules/shellprocess_vesper_efi_fallback.conf
    grep -qx 'dontChroot: false' "$module"
    mkdir "$work/efi-bin"
    cat >"$work/efi-bin/debconf-set-selections" <<'SH'
#!/bin/sh
printf 'debconf %s\n' "$#" >>"$EFI_CALLS"
/bin/cat >>"$EFI_CALLS"
SH
    cat >"$work/efi-bin/grub-install" <<'SH'
#!/bin/sh
printf 'grub %s\n' "$#" >>"$EFI_CALLS"
printf '%s\n' "$@" >>"$EFI_CALLS"
SH
    chmod +x "$work/efi-bin/"*
    python3 -I - "$module" "$work" <<'PY'
import json
import os
import re
import subprocess
import sys
from pathlib import Path

module, work = map(Path, sys.argv[1:])
# The module uses one double-quoted scalar per script item.
block = re.search(r"^script:[ \t]*\n((?:[ \t]+[^\n]*\n?)+)", module.read_text(), re.M)
assert block, "missing script list"
commands = []
for line in block[1].splitlines():
    marker, scalar = line.strip().split(None, 1)
    command = json.loads(scalar)
    assert marker == "-" and command.startswith("-"), f"expected an ignored-failure command: {line}"
    commands.append(command[1:])
assert len(commands) == 2, commands

calls = work / "efi.calls"
env = dict(os.environ, PATH=str(work / "efi-bin"), EFI_CALLS=str(calls))


def shell_quote(value):
    # Calamares expands shellprocess macros with expandMacrosShellQuote.
    return "'" + value.replace("'", "'\\''") + "'"


for firmware, esp in (("efi", "/mnt/test-esp"), ("efi", "/mnt/test esp"), ("bios", "/mnt/test-esp")):
    efi_calls = [
        b"debconf 0\ngrub-efi-amd64 grub2/force_efi_extra_removable boolean true\n",
        f"grub 4\n--target=x86_64-efi\n--efi-directory={esp}\n--bootloader-id=vesper\n--force-extra-removable\n".encode(),
    ]
    for command, expected in zip(commands, efi_calls):
        calls.write_bytes(b"")
        script = command.replace("${gs[firmwareType]}", shell_quote(firmware))
        script = script.replace("${gs[efiSystemPartition]}", shell_quote(esp))
        subprocess.run(["/bin/sh", "-c", script], cwd=work, env=env, stdin=subprocess.DEVNULL, check=True)
        actual = calls.read_bytes()
        assert actual == (expected if firmware == "efi" else b""), (firmware, esp, command, actual)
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
run_case 'installer: offline EFI and BIOS package lists cover Calamares and keep conflicting GRUB packages apart' check_installer_package_lists
run_case 'installer: brands the Debian fixtures, renders PNGs and preserves the tree on repeat' success_and_repeat
run_case 'installer: handles a root path with spaces' space_in_path
run_case 'installer: rejects missing settings.conf' reject_hook missing-settings 'missing '"$work/missing-settings/etc/calamares/settings.conf"
run_case 'installer: rejects a missing unmount step' reject_hook no-umount "no single '  - umount' step"
run_case 'installer: rejects duplicate unmount steps' reject_hook duplicate-umount "no single '  - umount' step"
run_case 'installer: rejects bootloader after umount' reject_hook wrong-order 'Vesper steps are not between bootloader and umount'
run_case 'installer: rejects an unrelated instances block' reject_hook unrelated-instances 'instance vesper_efi_fallback not defined exactly once'
run_case 'installer: requires the EFI fallback module' reject_hook missing-efi-fallback 'shellprocess_vesper_efi_fallback.conf'
run_case 'installer: rejects missing VERSION_ID' reject_hook missing-version 'no VERSION_ID'
run_case 'installer: rejects a space in VERSION_ID' reject_hook version-with-space "unexpected VERSION_ID '0.1 beta'"
run_case 'installer: rejects a slash in VERSION_ID' reject_hook version-with-slash "unexpected VERSION_ID '0.1/beta'"
run_case 'installer: rejects an unexpected launcher name' reject_hook unexpected-launcher 'launcher name not set'
run_case 'installer: rejects a missing icon' reject_hook missing-icon 'missing vesper-installer.svg'
run_case 'installer: rejects missing logo SVG and PNG' reject_hook missing-logo 'missing or empty '"$work/missing-logo/etc/calamares/branding/vesper/logo.png"
run_case 'installer: rejects a different EFI bootloader ID' reject_hook unexpected-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects an upstream EFI bootloader ID of debian' reject_hook debian-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects two vesper EFI bootloader ID lines' reject_hook duplicate-vesper-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects both vesper and debian EFI bootloader ID lines' reject_hook mixed-efi-ids 'efiBootloaderId is not "vesper"'
run_case 'installer: rejects an indented EFI bootloader ID instead of adding a second' reject_hook indented-efi-id 'efiBootloaderId is not "vesper"'
run_case 'installer: keeps an upstream vesper EFI bootloader ID unchanged' upstream_vesper_id
run_case 'installer: cleanup module removes the live-session component and every shipped file under /etc/live in the target chroot' check_cleanup_module
run_case 'installer: EFI fallback installs to the target ESP on EFI and skips both commands on BIOS' check_efi_fallback_module
exit "$failed"
