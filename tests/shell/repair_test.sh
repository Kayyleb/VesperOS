#!/bin/sh
# repair_test.sh
#
# vesper-repair, which repairs an installed Vesper from the USB stick, on a made-up computer: its
# disks are folders, and one Python program stands in for lsblk, mount, cryptsetup and the rest. What
# the command says, what it changes, and that nothing stays open. What was tried with real systems
# is in docs/plans/updates.md.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
command=$PWD/config/includes.chroot/usr/local/bin/vesper-repair
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() {
	echo "FAIL: $*" >&2
	sed 's/^/  | /' "$work/said" "$work/pc/calls" >&2 2>/dev/null || :
	exit 1
}
mkdir "$work/bin"
cat >"$work/fake.py" <<'END'
import json, os, shutil, signal, sys
pc = os.environ['PC']; name = os.path.basename(sys.argv[0]); args = sys.argv[1:]
state = json.load(open(pc + '/state')); devices = state['devices']; mounts = state['mounts']
with open(pc + '/calls', 'a') as calls: print(name, *args, file=calls)
def end(code=0, text=''):
    json.dump(state, open(pc + '/state', 'w'))
    if text: print(text)
    sys.exit(code)
def tree(device): return pc + '/fs/' + devices[device]['fs']
fault = os.environ.get('FAULT', '')
if name == 'id': end(0, '1000' if fault == 'user' else '0')
if name in ('sudo', 'systemd-run'): end(7)
if name == 'systemctl': end(0, {'running': 'activating', 'stopping': 'deactivating', 'ended-badly': 'failed'}.get(fault, 'inactive'))
if name == 'stty' and args[0] == '-echo' and fault == 'interrupt': os.kill(os.getppid(), signal.SIGTERM)
if name == 'stty' and args[0] == 'size' and fault == 'narrow': end(0, '24 40')
if name in ('stty', 'sync'): end()
if name == 'findfs': end(0, state['specs'][args[0]]) if args[0] in state['specs'] else end(1)
if name == 'readlink': end(0, args[1])
if name == 'dd':
    if fault == 'unreadable': end(1)
    open(args[1][3:], 'w').write(state['sector']); end()
if name == 'findmnt': end(0, '/dev/sdz1')
if name == 'lsblk':
    options, columns, rest = args[0], None, args[1:]
    if options.endswith('o'): columns, rest = rest[0], rest[1:]
    if not rest: end(0, '\n'.join(devices))
    if columns == 'MODEL': end(0, 'Test Disk  ')
    if not rest[0] in devices: end(32)
    if fault == 'taken' and columns == 'MOUNTPOINT' and 'mapper' in rest[0]: end(0, '/media/live/disk')
    d = devices[rest[0]]; children = [c for c in devices.values() if c.get('inside') == rest[0]]
    rows = [d] if 'd' in options else [d] + children
    end(0, '\n'.join({'MOUNTPOINT': next((t for t, dev, _ in mounts if devices.get(dev) is r), r.get('elsewhere', ''))}.get(columns) or
                     ('' if columns == 'MOUNTPOINT' else str(r.get(columns, columns if columns == 'NAME' else ''))) for r in rows))
if name == 'mount':
    if args[0] == '--rbind':
        if fault == 'bind': end(32)
        mounts.append([args[3], '', 'bind']); end()
    options, device, target = args[1], args[2], args[3]
    if device not in devices or fault == 'mount-' + options: end(32)
    d = devices[device]
    if d.get('dirty') == 'mount' and 'rw' not in options: end(32)
    source = tree(device) + ('/@' if 'subvol=@' in options else '')
    shutil.copytree(source, target, dirs_exist_ok=True, symlinks=True)
    if d.get('dirty') == 'read' and 'rw' not in options: shutil.rmtree(target + '/etc', ignore_errors=True) or os.path.isdir(source + '/etc') and os.mkdir(target + '/etc')
    mounts.append([target, device, options]); end()
if name == 'mountpoint': end(0 if any(t == args[1] for t, _, _ in mounts) else 1)
if name == 'umount':
    path = args[-1]
    if fault == 'busy' and any(o == 'rw' and t == path for t, _, o in mounts): end(32)
    found = [m for m in mounts if m[0] == path]
    if not found or any(t.startswith(path + '/') for t, _, _ in mounts): end(32)
    target, device, options = found[-1]; mounts.remove(found[-1])
    if device in devices:
        if options.startswith('rw'):
            shutil.rmtree(tree(device)); shutil.copytree(target, tree(device), symlinks=True)
        for entry in os.listdir(target):
            entry = os.path.join(target, entry); shutil.rmtree(entry) if os.path.isdir(entry) else os.remove(entry)
    end()
if name == 'dumpe2fs': end(0, 'Filesystem features:      has_journal ' + ('needs_recovery ' if devices[args[1]].get('dirty') else '') + 'extent')
if name == 'fsck': end({'fsck': 4 if 'mapper' in args[-1] else 1, 'fsck-boot': 5 if args[-1] == '/dev/sda2' else 0, 'fsck-var': 4 if args[-1] == '/dev/sda4' else 0, 'no-fsck': 8}.get(fault, 1))
if name == 'cryptsetup':
    if args[0] == 'luksUUID': end(0, 'u-1')
    if args[0] == 'status': end(0 if '/dev/mapper/' + args[1] in devices else 4)
    if args[0] == 'open':
        if fault == 'device': end(4)
        if any('test' in a for a in args): sys.exit('the passphrase is an argument')
        if sys.stdin.read() != 'te st\\': end(2)
        devices['/dev/mapper/' + args[3]] = {'FSTYPE': 'ext4', 'TYPE': 'crypt', 'fs': 'locked', 'inside': args[2], 'SIZE': '9G', 'NAME': args[3]}
        if fault == 'opening': os.kill(os.getppid(), signal.SIGTERM)
        end()
    if args[0] == 'close':
        device = '/dev/mapper/' + args[1]
        if any(dev == device for _, dev, _ in mounts): end(5)
        del devices[device]; end()
if name == 'chroot':
    target, args = args[0], args[1:]
    if args[:2] == ['/usr/bin/env', '-i']: args = [a for a in args[2:] if '=' not in a.split('/')[0]]
    line = ' '.join(args)
    if not any(t == target and o.startswith('rw') for t, _, o in mounts): sys.exit('not mounted: ' + line)
    if args[0] == 'findmnt': end(0, 'UUID=' + args[-1]) if args[-1] in state['fstab'] else end(1)
    if args[0] == 'mount':
        if fault == 'boot': end(32)
        mounts.append([target + args[1], '', 'inner']); end()
    if args[0] == 'dpkg-query': end(0, 'installed' if args[-1] == state['loader'] else 'config-files')
    if args[0] == 'dpkg': end(0, state['loader'].split('-')[-1] if 'efi' in state['loader'] else 'amd64')
    if args[0] == 'debconf-show': end(0, '* grub2/force_efi_extra_removable: ' + state['removable'] + '\n* grub2/update_nvram: ' + state['nvram'])
    if args[0] == 'grub-probe': end(0, state['disks'])
    if args[0] == 'grub-install' and fault == 'loader': end(1)
    if line.endswith('finish-updates check'):
        # Ctrl+C reaches every program in the window.
        if fault == 'late': [os.kill(os.getppid(), one) for one in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM, signal.SIGQUIT)]
        end(127 if fault == 'check' else 0 if state['unfinished'] else 1)
    if line.endswith('finish-updates') and fault == 'update': end(1)
    if args[0] == 'update-initramfs' and fault == 'initrd' and args[-1] == '6.1': end(1)
    if args[0] == 'sh' and fault == 'forgets' and '6.1' in args[-2]: end(1)
    end()
sys.exit('no such command: ' + name)
END
for name in dumpe2fs id sudo systemd-run systemctl sync stty dd findfs readlink findmnt lsblk mount mountpoint umount fsck cryptsetup chroot; do
	printf '#!/bin/sh\nexec python3 -I -c "import sys; sys.argv = [\\"%s\\"] + sys.argv[1:]; exec(open(\\"%s\\").read())" "$@"\n' "$name" "$work/fake.py" >"$work/bin/$name"
	chmod +x "$work/bin/$name"
done
# computer DEVICES [KEY=VALUE...]: DEVICES as JSON; the stick is always there, with a system of its own.
computer() {
	rm -rf "$work/pc"
	mkdir -p "$work/pc/medium" "$work/pc/firmware"
	for fs in locked plain other btrfs/@; do
		mkdir -p "$work/pc/fs/$fs/etc" "$work/pc/fs/$fs/boot" "$work/pc/fs/$fs/var/log" "$work/pc/fs/$fs/var/lib/dpkg"
		echo 'Package: base-files' >"$work/pc/fs/$fs/var/lib/dpkg/status"
		echo 'ID=vesper' >"$work/pc/fs/$fs/etc/os-release"
		echo kernel | tee "$work/pc/fs/$fs/boot/vmlinuz-6.1" >"$work/pc/fs/$fs/boot/vmlinuz-6.2"
		echo other >"$work/pc/fs/$fs/boot/vmlinuz-6.2.dpkg-new"
		printf '%s\n' '# <name> <device>' '#old UUID=u-1 none luks' 'swap UUID=s-1 none swap' 'luks-u-1 UUID=u-1 none luks' >"$work/pc/fs/$fs/etc/crypttab"
	done
	echo 'ID=debian' >"$work/pc/fs/other/etc/os-release"
	: >"$work/pc/calls"
	python3 -I - "$work/pc/state" "$@" <<'END'
import json, sys
devices = {'/dev/sdz1': {'FSTYPE': 'ext4', 'TYPE': 'part', 'PKNAME': 'sdz', 'fs': 'plain', 'SIZE': '8G'}}
for name, (kind, fs) in json.loads(sys.argv[2]).items():
    devices['/dev/' + name] = {'FSTYPE': kind, 'TYPE': 'part', 'PKNAME': name.rstrip('0123456789'), 'fs': fs, 'SIZE': '9G'}
state = {'devices': devices, 'mounts': [], 'fstab': ['/boot', '/boot/efi'], 'loader': 'grub-efi-amd64', 'unfinished': True, 'removable': 'false', 'nvram': 'true', 'disks': '/dev/sda',
         'sector': 'xGRUB Geom', 'specs': {'UUID=u-1': '/dev/sda3', '/dev/disk/by-partuuid/p-1': '/dev/sda3', 'UUID=s-1': '/dev/sda9', 'UUID=/var': '/dev/sda4', 'UUID=/boot': '/dev/sda2', 'UUID=/boot/efi': '/dev/sda1'}}
changes = json.loads(sys.argv[3]) if len(sys.argv) > 3 else {}
state['specs'].update(changes.pop('specs', {})); state.update(changes)
json.dump(state, open(sys.argv[1], 'w'))
END
}
# repair ANSWERS [ARGUMENT...]: its answers, one on each line. "with FAULT ANSWERS..." is the same with
# something going wrong ("FAULT=x repair" would keep the fault for the next one in some shells).
with() {
	FAULT=$1
	shift
	code=0
	repair "$@" || code=$?
	kept=$code FAULT=
	return "$kept"
}
repair() {
	answers=$1
	shift
	code=0
	# shellcheck disable=SC2059 # the answers have the line ends in them
	printf "$answers" | PATH="$work/bin:$PATH" PC="$work/pc" FAULT="${FAULT:-}" TMPDIR="$work" VESPER_REPAIR_LIVE="$work/pc/medium" VESPER_REPAIR_LOG="$work/log" VESPER_REPAIR_FIRMWARE="$work/pc/firmware" VESPER_REPAIR_SERVICE="${SERVICE-yes}" \
		sh "$command" "$@" >"$work/said" 2>&1 || code=$?
	# Whatever happened: nothing stays mounted or open, and it doesn't only look so ("lazy").
	! grep -q '^umount.* -[a-zA-Z]*l' "$work/pc/calls" || fail 'a lazy umount'
	# Nothing is mended that needs a decision.
	! grep '^fsck' "$work/pc/calls" | grep -v '^fsck -T -p /dev/' || fail 'another fsck'
	[ "${FAULT:-}" = busy ] || python3 -I -c 'import json, sys; s = json.load(open(sys.argv[1])); sys.exit(bool(s["mounts"]) or any("mapper" in d for d in s["devices"]))' \
		"$work/pc/state" || fail 'something stays open'
	return "$code"
}
says() { grep -qF -- "$1" "$work/said" || fail "it doesn't say: $1"; }
ran() { grep -qxF -- "$1" "$work/pc/calls" || fail "it didn't run: $1"; }
in_system() { sed -n 's,^chroot [^ ]* /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive ,,p' "$work/pc/calls"; }
untouched() { ! grep -q '^mount -o rw\|^fsck\|^mount --rbind' "$work/pc/calls" || fail "it changed something: $*"; }

# An encrypted disk, after a wrong passphrase; one with a space and a backslash.
computer '{"sda1": ["vfat", "other"], "sda3": ["crypto_LUKS", ""]}'
repair 'no\nte st\\\ny\n' || fail 'an encrypted system'
says "That didn't open it. Check Caps Lock"
says 'Vesper is on /dev/sda3, 9G, on Test Disk.'
says 'Done. Restart the computer without the stick.'
[ "$(in_system | sed 's/unmkinitramfs.*crypttab sh/LOOK/')" = 'findmnt --fstab -nro SOURCE /var
findmnt --fstab -nro SOURCE /boot
mount /boot
findmnt --fstab -nro SOURCE /boot/efi
mount /boot/efi
rm -f /var/lib/vesper/finish-updates.failed
/usr/lib/vesper/finish-updates check
/usr/lib/vesper/finish-updates
update-initramfs -c -k 6.1
sh -c LOOK /boot/initrd.img-6.1 luks-u-1
rm -rf /tmp/vesper-repair
update-initramfs -c -k 6.2
sh -c LOOK /boot/initrd.img-6.2 luks-u-1
rm -rf /tmp/vesper-repair
dpkg --print-architecture
dpkg-query -W -f ${db:Status-Status} grub-efi-amd64
debconf-show grub-efi-amd64
grub-install --target=x86_64-efi
update-grub' ] || fail "in the system it ran: $(in_system)"
ran 'cryptsetup open --key-file=- /dev/sda3 luks-u-1'
! grep -q 'te st' "$work/log" "$work/said" || fail 'the passphrase is in the log or on the screen'
[ "$(grep -c '^stty -echo' "$work/pc/calls")" = 2 ] && [ "$(grep ^stty "$work/pc/calls" | tail -n 1)" = 'stty echo' ] || fail 'the passphrase shows, or nothing does afterwards'
! grep -q 'still in use' "$work/said" || fail 'it says that the disk is in use'
! grep -q 'rbind.*/run' "$work/pc/calls" || fail "the live session's /run is in the system"
[ "$(grep ^fsck "$work/pc/calls")" = 'fsck -T -p /dev/mapper/luks-u-1
fsck -T -p /dev/sda2
fsck -T -p /dev/sda1' ] || fail 'not every file system is looked at'
! grep -q 'stick was started\|Another system' "$work/said" || fail 'it warns without a reason'
[ -s "$work/pc/fs/locked/var/log/vesper-repair.log" ] || fail 'the system has no log of it'

# Its own name for the disk: without it, the new startup files wouldn't ask for the passphrase.
computer '{"sda3": ["crypto_LUKS", ""]}'
echo 'cryptroot UUID=u-1 none luks' >"$work/pc/fs/locked/etc/crypttab"
repair 'te st\\\ny\n' || fail 'another name for the disk'
[ "$(grep -c '^mount -o rw /dev/mapper/cryptroot' "$work/pc/calls")" = 1 ] || fail 'it is not opened under its name'
[ "$(in_system | grep -cF 'grep -qs "^$2[[:space:]]" /tmp/vesper-repair/cryptroot/crypttab')" = 2 ] &&
	[ "$(in_system | grep -c '/boot/initrd.img-6.* cryptroot$')" = 2 ] || fail "it doesn't look for that name"
computer '{"sda3": ["crypto_LUKS", ""]}'
echo 'mine /dev/disk/by-partuuid/p-1 none luks' >"$work/pc/fs/locked/etc/crypttab"
repair 'te st\\\ny\n' || fail 'a disk named in another way'
ran 'cryptsetup open --key-file=- /dev/sda3 mine'
computer '{"sda3": ["crypto_LUKS", ""]}'
printf 'last UUID=u-1' >"$work/pc/fs/locked/etc/crypttab"
repair 'te st\\\ny\n' || fail 'a list without an end of line'
ran 'cryptsetup open --key-file=- /dev/sda3 last'
computer '{"sda3": ["crypto_LUKS", ""]}'
echo '# nothing' >"$work/pc/fs/locked/etc/crypttab"
if repair 'te st\\\ny\n'; then fail 'a system that has no line for the disk'; fi
says "doesn't name /dev/sda3"
echo 'PASS: an encrypted system, under its own name'

# Not encrypted, nothing cut off, BIOS. The stick's own system and another Linux are left out.
computer '{"sda1": ["ext4", "other"], "sda2": ["ext4", "plain"]}' '{"unfinished": false, "loader": "grub-pc", "fstab": []}'
repair 'y\n' || fail 'a system without encryption'
says 'Vesper is on /dev/sda2'
[ "$(in_system | grep -v '^findmnt\|^dpkg')" = 'rm -f /var/lib/vesper/finish-updates.failed
/usr/lib/vesper/finish-updates check
update-initramfs -c -k 6.1
update-initramfs -c -k 6.2
grub-probe --target=disk /boot
grub-install --target=i386-pc /dev/sda
update-grub' ] || fail "in the system it ran: $(in_system)"
# "loop" matters: without it the kernel tidies up on the disk itself, although it is mounted read-only.
[ "$(grep '^mount.*/dev/sda1' "$work/pc/calls" | cut -d ' ' -f 1-4)" = 'mount -o ro,noload,loop /dev/sda1' ] || fail 'the other system may have been changed'
computer '{"sda2": ["btrfs", "btrfs"]}'
repair 'y\n' || fail 'btrfs'
grep -q '^mount -o ro,rescue=nologreplay /dev/sda2' "$work/pc/calls" || fail 'btrfs may be changed by looking'
ran "$(grep '^mount -o rw,subvol=@ /dev/sda2' "$work/pc/calls")"

# The boot loader. Windows was installed later, without UEFI: its start of the disk stays.
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "grub-pc", "sector": "Missing operating system"}'
for answer in n '' q; do
	if repair "y\n$answer\n"; then fail "Windows' start of the disk: all is well"; fi
	says "GRUB, which starts Vesper, isn't at the start of /dev/sda."
	! in_system | grep -q grub-install || fail "it overwrote Windows' start of the disk"
done
repair 'y\ny\n' || fail 'GRUB put back'
in_system | grep -qx 'grub-install --target=i386-pc /dev/sda' || fail 'GRUB is not put back'
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "grub-pc"}'
if with unreadable 'y\ny\n'; then fail 'a disk that cannot be read: all is well'; fi
! in_system | grep -q grub-install || fail 'it writes on a disk that it cannot read'
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "grub-pc", "disks": "/dev/sda\n/dev/sdb"}'
repair 'y\n' || fail 'two disks'
[ "$(in_system | grep -c 'grub-install --target=i386-pc /dev/sd[ab]$')" = 2 ] || fail 'not on both disks'
# The stick was started without UEFI.
computer '{"sda2": ["ext4", "plain"]}'
rmdir "$work/pc/firmware"
repair 'y\n' || fail 'the stick without UEFI'
says "choose the stick's UEFI entry"
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "grub-pc"}'
rmdir "$work/pc/firmware"
repair 'y\n' || fail 'all without UEFI'
! grep -q 'UEFI entry' "$work/said" || fail 'it asks for UEFI on a computer without'
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "grub-efi-arm64", "removable": "true"}'
repair 'y\n' || fail 'arm64'
in_system | grep -qx 'grub-install --target=arm64-efi --force-extra-removable' || fail "the boot loader: $(in_system)"
computer '{"sda2": ["ext4", "plain"]}' '{"nvram": "false"}'
repair 'y\n' || fail "without the firmware's list"
in_system | grep -qx 'grub-install --target=x86_64-efi --no-nvram' || fail "the boot loader: $(in_system)"
computer '{"sda2": ["ext4", "plain"]}' '{"loader": "none"}'
if repair 'y\n'; then fail 'no boot loader: all is well'; fi
# /var on a partition of its own; and a system without a list of programs.
computer '{"sda2": ["ext4", "plain"]}' '{"fstab": ["/var"]}'
repair 'y\n' || fail '/var of its own'
in_system | grep -qx 'mount /var' || fail '/var is not there'
computer '{"sda2": ["ext4", "plain"]}' '{"fstab": ["/var"]}'
if with fsck-var 'y\n'; then fail 'a damaged /var: all is well'; fi
says 'Programs keep what they store on it'
! grep -q "Your own files aren't on it" "$work/said" || fail 'it calls /var unimportant'
computer '{"sda2": ["ext4", "plain"]}'
: >"$work/pc/fs/plain/var/lib/dpkg/status"
if repair 'y\n'; then fail 'no list of programs: all is well'; fi
says 'list of installed programs is missing'
echo 'PASS: the boot loader, and where the rest of the system is'

# After a power cut it can't be read without a change, so somebody has to say yes first.
# dirty DEVICE HOW: "mount", it can't be opened; "read", the file that says what it is can't be read.
dirty() {
	python3 -I - "$work/pc/state" "$1" "$2" <<'END'
import json, sys
s = json.load(open(sys.argv[1])); s['devices'][sys.argv[2]]['dirty'] = sys.argv[3]; json.dump(s, open(sys.argv[1], 'w'))
END
}
for how in mount read; do
	computer '{"sda2": ["ext4", "plain"]}'
	dirty /dev/sda2 $how
	repair 'y\n' || fail "after a power cut ($how)"
	says "/dev/sda2, 9G, on Test Disk can't be read without tidying up its file system first"
	says 'Done.'
	computer '{"sda2": ["ext4", "plain"]}'
	dirty /dev/sda2 $how
	if repair 'n\n'; then fail "no counts as yes ($how)"; fi
	untouched "after a power cut, and no ($how)"
	computer '{"sda1": ["ext4", "other"]}'
	dirty /dev/sda1 $how
	if repair 'y\n'; then fail "another system after a power cut ($how)"; fi
	says 'There is no Vesper on /dev/sda1'
	[ -z "$(in_system)" ] || fail "in another system it ran: $(in_system)"
done
# A disk for files, cut off as well, isn't asked about.
computer '{"sda2": ["ext4", "plain"], "sdb1": ["ext4", "files"]}'
mkdir -p "$work/pc/fs/files/photos"
dirty /dev/sdb1 read
repair 'y\n' || fail 'beside a disk for files'
says 'Vesper is on /dev/sda2'

# Two that could be it.
computer '{"sda2": ["ext4", "plain"], "sdb3": ["crypto_LUKS", ""]}' '{"specs": {"UUID=u-1": "/dev/sdb3"}}'
repair '2\nte st\\\ny\n' || fail 'the second of two'
says '  1  /dev/sda2, 9G, on Test Disk'
says '  2  /dev/sdb3, 9G, on Test Disk, encrypted'
says 'Vesper is on /dev/sdb3'
for answer in '' 0 3 x 1x; do
	computer '{"sda2": ["ext4", "plain"], "sdb3": ["crypto_LUKS", ""]}'
	if repair "$answer\n"; then fail "'$answer' is a choice"; fi
	untouched "'$answer'"
done
# One named, whatever else there is.
computer '{"sda2": ["ext4", "plain"], "sdb2": ["ext4", "plain"]}'
repair 'y\n' /dev/sdb2 || fail 'named'
says 'Vesper is on /dev/sdb2'
if repair 'y\n' /dev/sdq; then fail 'a partition that is not there'; fi
echo 'PASS: finds the system, or asks which'

# It hands itself to a service of its own, or closing the window would kill it in the middle.
SERVICE=
for case in user:sudo root:systemd-run; do
	computer '{}'
	code=0
	with "${case%:*}" '' /dev/sda2 || code=$?
	[ "$code" = 7 ] && [ "$(tail -n 1 "$work/pc/calls" | sed 's/^sudo //')" = "systemd-run --quiet --collect --pty --background= --unit=vesper-repair --description=Repairing Vesper -p KillMode=mixed -p TimeoutStopSec=15min --setenv=VESPER_REPAIR_SERVICE=yes -- $command /dev/sda2" ] &&
		grep -q "^${case#*:} " "$work/pc/calls" || fail "started by ${case%:*}"
done
# A second one doesn't start beside it, and doesn't touch its log.
for fault in running stopping; do
	computer '{}'
	echo first >"$work/log"
	if with "$fault" ''; then fail "a second start, $fault: all is well"; fi
	says 'A repair is running already'
	! grep -q '^systemd-run' "$work/pc/calls" && [ "$(cat "$work/log")" = first ] || fail "a second start, $fault"
done
computer '{}'
code=0
with ended-badly '' || code=$?
[ "$code" = 7 ] || fail 'no new start after one that failed'
SERVICE=yes
# Lines break between words, as wide as the window is.
computer '{"sda2": ["ext4", "plain"]}'
with narrow 'n\n' || :
grep -q '^cut off, and makes everything new that *$' "$work/said" || fail 'lines are longer than the window, or break in a word'

# No is no, and so is everything but yes.
for answer in n '' q; do
	computer '{"sda3": ["crypto_LUKS", ""]}'
	if repair "te st\\\\\\n$answer\n"; then fail "'$answer' counts as yes"; fi
	says 'Nothing was changed.'
	untouched "'$answer'"
done
computer '{"sda3": ["crypto_LUKS", ""]}'
if repair '\n'; then fail 'no passphrase'; fi
untouched 'no passphrase'
computer '{"sda3": ["crypto_LUKS", ""]}'
if repair 'wrong\n\n'; then fail 'given up'; fi
untouched 'given up'
! grep -q 'still in use' "$work/said" || fail 'it says that a disk is open that never was'
computer '{"sda1": ["ext4", "other"], "sda2": ["ntfs", "other"]}'
if repair 'y\n'; then fail 'nothing there'; fi
says 'No installed Vesper was found.'
! grep -q 'mount.*sda2' "$work/pc/calls" || fail "it opened Windows' disk"
computer '{"sda1": ["ext4", "other"]}'
if repair 'y\n' /dev/sda1; then fail 'another system'; fi
untouched 'another system'
# Open elsewhere, in the file manager.
computer '{"sda3": ["crypto_LUKS", ""]}'
python3 -I - "$work/pc/state" <<'END'
import json, sys
s = json.load(open(sys.argv[1])); s['devices']['/dev/dm-0'] = {'FSTYPE': 'ext4', 'TYPE': 'crypt', 'fs': 'locked', 'inside': '/dev/sda3', 'elsewhere': '/media/x', 'NAME': 'x'}
json.dump(s, open(sys.argv[1], 'w'))
END
if repair 'y\n'; then fail 'a disk in use'; fi
says 'In use, so left out: /dev/sda3.'
if repair 'te st\\\ny\n' /dev/sda3; then fail 'a disk in use, named'; fi
says '/dev/sda3 is in use.'
rm -r "$work/pc/medium"
if repair 'y\n'; then fail 'outside the live session'; fi
says 'from the USB stick'
echo 'PASS: changes nothing without a yes'

# Ended at the passphrase: the terminal shows again what is typed.
computer '{"sda3": ["crypto_LUKS", ""]}'
code=0
with interrupt 'te st\\\ny\n' || code=$?
[ "$code" = 130 ] && [ "$(grep ^stty "$work/pc/calls" | tail -n 1)" = 'stty echo' ] || fail "ended at the passphrase: code $code"
untouched 'ended at the passphrase'
# Just while the disk is opened.
computer '{"sda3": ["crypto_LUKS", ""]}'
if with opening 'te st\\\ny\n'; then fail 'ended while opening'; fi
untouched 'ended while opening'
# In the middle of the repair nothing ends it.
computer '{"sda3": ["crypto_LUKS", ""]}'
with late 'te st\\\ny\n' || fail 'ended in the middle of the repair'
says 'Done.'

# What goes wrong is said, and the rest is done all the same.
computer '{"sda3": ["crypto_LUKS", ""]}'
with no-fsck 'te st\\\ny\n' || fail 'no program to check a file system'
for case in 'fsck:is damaged' 'fsck-boot:/dev/sda2 (/boot) is damaged' "fsck-boot:Your own files aren't on it" 'taken:in use by now' "boot:/boot can't be opened" "bind:/dev can't be used" 'device:not because of the passphrase' \
	'initrd:Not everything worked' 'forgets:Not everything worked' 'check:Not everything worked' 'update:Not everything worked' \
	'loader:Not everything worked' 'busy:still in use'; do
	computer '{"sda3": ["crypto_LUKS", ""]}'
	code=0
	with "${case%%:*}" 'te st\\\ny\n' || code=$?
	says "${case#*:}"
	case $case in
	initrd* | forgets* | check* | update* | loader*)
		[ "$(grep -c 'this did not work' "$work/said")" = 1 ] || fail "${case%%:*}: what didn't work"
		in_system | grep -qx 'update-initramfs -c -k 6.2' || fail "${case%%:*}: the newest kernel is left out"
		ran "$(grep ' update-grub$' "$work/pc/calls")"
		;;
	taken*) ! grep -q '^fsck\|rw' "$work/pc/calls" || fail 'it used a disk that is open elsewhere' ;;
	fsck* | boot* | bind* | device*) ! grep -q 'update-initramfs\|update-grub' "$work/pc/calls" || fail "${case%%:*}: it went on" ;;
	esac
	case $case in busy*) ;; *) [ "$code" = 1 ] || fail "${case%%:*}: code $code" ;; esac
done
echo 'PASS: says what went wrong'

# Only the live session has it, and its entry starts it.
entry=config/includes.chroot/usr/share/applications/vesper-repair.desktop
grep -qx 'Exec=konsole --hold -e vesper-repair' "$entry" || fail "the entry doesn't start it"
grep -q '"rm -f /usr/local/bin/vesper-repair /usr/share/applications/vesper-repair.desktop"' \
	config/includes.chroot/etc/calamares/modules/shellprocess_vesper_cleanup.conf || fail 'installed systems keep it'
echo 'repair_test: ok'
