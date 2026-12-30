#!/bin/sh
# calamares.sh FOLDER: compare the installer's package in FOLDER with Debian's, which it is but
# for a few patches, install it over Debian's and start the program. As root in a throwaway trixie
# container; CI's deb job runs it. That align-alongside.patch does what it should shows in the
# install test (tests/boot/install-test.sh --beside). grub-settings-apart.patch is tried here.
#
# Author: Kayyleb
# Created: 2026-12-25
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/calamares_*.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
apt-get update -qq

# Debian's next version must not go unnoticed: it can close a security hole.
version=$(dpkg-deb -f "$deb" Version)
theirs=$(apt-cache policy calamares | awk '$1 == "Candidate:" { print $2 }')
# 3.3.14-1+deb13 and 3.3.14-1+deb13p1 are both based on Debian's 3.3.14-1.
[ "${version%+deb13*}" = "$theirs" ] ||
	fail "Debian has calamares $theirs, and this is $version: base src/calamares on Debian's (tools/build/fetch-calamares.sh)"
# Ours wins over that one, and Debian's next security update wins over ours.
dpkg --compare-versions "$version" gt "$theirs" && dpkg --compare-versions "$version" lt "$theirs+deb13u1" ||
	fail "$version must be above Debian's $theirs and below its next, $theirs+deb13u1"
(cd "$work" && apt-get download -qq "calamares=$theirs" 2>/dev/null)
old=$(ls "$work"/calamares_*.deb)

list() { dpkg-deb --fsys-tarfile "$1" | tar -tv | awk '{ print $1, $2, $6, $7, $8 }' | LC_ALL=C sort; }
list "$old" >"$work/theirs"
list "$deb" >"$work/ours"
diff "$work/theirs" "$work/ours" || fail "other files than in Debian's package"
for part in conffiles preinst postinst prerm postrm triggers; do
	# But for comments, where debhelper leaves its version.
	for one in "$old:theirs" "$deb:ours"; do
		dpkg-deb -I "${one%:*}" $part 2>/dev/null | grep -v '^#' >"$work/${one##*:}" || :
	done
	cmp "$work/theirs" "$work/ours" || fail "another $part than in Debian's package"
done
# Names only: the versions are those of the libraries it was built with.
needs() { dpkg-deb -f "$1" Depends Recommends Breaks Replaces | sed 's/([^)]*)//g'; }
[ "$(needs "$old")" = "$(needs "$deb")" ] || fail "it needs other packages than Debian's: $(needs "$deb")"

sh "$(dirname "$0")/upgrade.sh" "$deb" "$old"
[ -z "$(dpkg --verify calamares)" ] || fail "files differ from the package's"
missing=$(dpkg -L calamares | grep '\.so\|/bin/' | while IFS= read -r file; do ldd "$file" 2>/dev/null | grep 'not found' || :; done)
[ -z "$missing" ] || fail "libraries are missing: $missing"
said=$(QT_QPA_PLATFORM=offscreen calamares --version 2>&1) || fail "it doesn't start: $said"
echo "$said" | grep -q "${version%-*}" || fail "it says it is: $said"

# GRUB's settings: the installer's file adds to /etc/default/grub, which it doesn't touch, and what
# somebody writes there later still counts. With Vesper's settings for that step.
apt-get install -y -qq python3-yaml </dev/null >/dev/null 2>&1
here=$(cd "$(dirname "$0")/../.." && pwd)
module=$(dpkg -L calamares | grep '/grubcfg/main\.py$')
grub=$work/target/etc/default
settings() { # WHAT IS ENCRYPTED (nothing, root, or everything with /boot): the installer's step
	rm -rf "$work/target"
	mkdir -p "$grub/grub.d"
	cp "$here/src/vesper-branding/etc/default/grub.d/vesper.cfg" "$grub/grub.d/"
	printf '%s\n' 'GRUB_TIMEOUT=5' 'GRUB_DISTRIBUTOR=Debian' 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"' >"$grub/grub"
	cp "$grub/grub" "$work/before"
	python3 - "$module" "$here/config/includes.chroot/etc/calamares/modules/grubcfg.conf" "$work/target" "$1" <<'PY' || fail "GRUB's step fails"
import importlib.util, sys, types, yaml
module, conf, target, encrypted = sys.argv[1:]
root = {"mountPoint": "/", "fs": "ext4", "uuid": "1"}
if encrypted != "nothing":
    root.update(luksMapperName="luks-2", luksUuid="2")
values = {"firmwareType": "efi", "efiSystemPartition": "/boot/efi", "rootMountPoint": target,
          "branding": {"bootloaderEntryName": "Vesper"},
          "partitions": [root, {"mountPoint": "/boot/efi", "fs": "vfat", "uuid": "4"}]}
if encrypted != "everything":
    values["partitions"].append({"mountPoint": "/boot", "fs": "ext4", "uuid": "3"})
lib = types.ModuleType("libcalamares")
lib.job = types.SimpleNamespace(configuration=yaml.safe_load(open(conf)))
lib.globalstorage = types.SimpleNamespace(value=values.get)
# The system has no dracut, no plymouth and no mkinitcpio.
lib.utils = types.SimpleNamespace(target_env_call=lambda command: 1, debug=print, warning=print,
                                  gettext_path=lambda: None, gettext_languages=lambda: None)
sys.modules["libcalamares"] = lib
spec = importlib.util.spec_from_file_location("grubcfg", module)
step = importlib.util.module_from_spec(spec)
spec.loader.exec_module(step)
said = step.run()
assert said is None, said
PY
	cmp "$work/before" "$grub/grub" || fail 'the installer changed /etc/default/grub'
}
# What GRUB gets, read as grub-mkconfig does.
gets() {
	sh -ec '. "$0/grub"; for x in "$0"/grub.d/*.cfg; do . "$x"; done
		echo "$GRUB_CMDLINE_LINUX_DEFAULT|$GRUB_DISTRIBUTOR|$GRUB_ENABLE_CRYPTODISK|$GRUB_TIMEOUT"' "$grub"
}
is() { said=$(gets); [ "$said" = "$1" ] || fail "GRUB gets: $said, not $1"; }
settings root
is 'quiet cryptdevice=UUID=2:luks-2 root=/dev/mapper/luks-2 loglevel=3|Vesper||5'
printf '%s\n' 'GRUB_CMDLINE_LINUX_DEFAULT="nomodeset loglevel=7"' 'GRUB_TIMEOUT=9' >"$grub/grub"
is 'nomodeset loglevel=7 cryptdevice=UUID=2:luks-2 root=/dev/mapper/luks-2|Vesper||9'
settings everything
is 'quiet cryptdevice=UUID=2:luks-2 root=/dev/mapper/luks-2 loglevel=3|Vesper|y|5'
settings nothing
is 'quiet loglevel=3|Vesper||5'

# Without UEFI: Debian's grub-pc package learns the disk that GRUB was written to, by the name that
# stays the same. Otherwise its next update has to ask, and fails where nobody can answer.
module=$(dpkg -L calamares | grep '/bootloader/main\.py$')
mkdir -p /dev/disk/by-id
: >/dev/testdisk
: >/dev/otherdisk
ln -s ../../otherdisk /dev/disk/by-id/ata-Other_1
ln -s ../../testdisk /dev/disk/by-id/ata-Test_2
ln -s ../../testdisk /dev/disk/by-id/wwn-0x2
writes_grub() { # FIRMWARE DISK [CODE]: the installer's step; what it runs, with debconf for real, or ending with CODE
	echo PURGE | debconf-communicate grub-pc >/dev/null 2>&1 || :
	python3 - "$module" "$1" "$2" "${3:-}" >"$work/ran" <<'PY' || fail "the boot loader's step fails"
import importlib.util, subprocess, sys, types
module, firmware, disk, code = sys.argv[1:]
values = {"bootLoader": {"installPath": disk or None}, "partitions": [{"mountPoint": "/", "fs": "ext4"}]}
def run(command, stdin="", timeout=0):
    print(*command)
    if command[0] != "debconf-set-selections":
        return 0
    return int(code) if code else subprocess.run(command, input=stdin, text=True).returncode
def must_run(command, *more):
    if run(command, *more):
        raise subprocess.CalledProcessError(1, command)
lib = types.ModuleType("libcalamares")
lib.job = types.SimpleNamespace(configuration={"grubInstall": "grub-install", "efiBootloaderId": "vesper"})
lib.globalstorage = types.SimpleNamespace(value=values.get)
lib.utils = types.ModuleType("libcalamares.utils")
vars(lib.utils).update(target_env_call=run, check_target_env_call=must_run, debug=print, warning=print,
                       gettext_path=lambda: None, gettext_languages=lambda: None)
sys.modules.update({"libcalamares": lib, "libcalamares.utils": lib.utils})
spec = importlib.util.spec_from_file_location("bootloader", module)
step = importlib.util.module_from_spec(spec)
spec.loader.exec_module(step)
step.run_grub_install(firmware, values["partitions"], "/boot/efi" if firmware == "efi" else None)
PY
	knows=$(echo GET grub-pc/install_devices | debconf-communicate grub-pc 2>/dev/null | sed -n 's/^0 //p')
}
writes_grub bios /dev/testdisk
[ "$(cat "$work/ran")" = 'grub-install --target=i386-pc --recheck --force /dev/testdisk
debconf-set-selections' ] || fail "the boot loader's step ran: $(cat "$work/ran")"
[ "$knows" = /dev/disk/by-id/ata-Test_2 ] || fail "grub-pc knows: $knows"
# Answered, or an update in a terminal would ask all the same.
[ "$(echo FGET grub-pc/install_devices seen | debconf-communicate grub-pc)" = '0 true' ] || fail 'grub-pc would still ask'
# The disk's own name isn't a partition's. And without debconf the installation goes on.
: >/dev/testdisk1
ln -s ../../testdisk1 /dev/disk/by-id/ata-Test_2-part1
writes_grub bios /dev/testdisk1
[ "$knows" = /dev/disk/by-id/ata-Test_2-part1 ] || fail "for a partition grub-pc knows: $knows"
writes_grub bios /dev/testdisk 1
grep -q "^grub-pc doesn't know its disk" "$work/ran" || fail 'it does not say that debconf failed'
rm -r /dev/disk/by-id
writes_grub bios /dev/testdisk
[ "$knows" = /dev/testdisk ] || fail "without a lasting name grub-pc knows: $knows"
# No boot loader wanted, and UEFI: nothing to tell.
writes_grub bios ''
[ ! -s "$work/ran" ] && [ -z "$knows" ] || fail "without a boot loader: $knows"
writes_grub efi ''
grep -q '^grub-install --target=.*-efi' "$work/ran" && ! grep -q debconf "$work/ran" || fail "with UEFI: $(cat "$work/ran")"
rm -f /dev/testdisk /dev/testdisk1 /dev/otherdisk

apt-get purge -y -qq calamares </dev/null >/dev/null 2>&1
echo 'calamares: ok'
