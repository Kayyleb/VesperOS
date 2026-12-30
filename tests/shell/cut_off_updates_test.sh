#!/bin/sh
# cut_off_updates_test.sh
#
# finish-updates, which finishes an update that was cut off, its helper in the startup files, for a
# system whose first program can't run, and 11_vesper_startable, which keeps the boot menu from
# starting a kernel without its startup file: in a folder that stands in for the system and with
# fake commands. Real power cuts are described in docs/plans/updates.md.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
package=$PWD/src/vesper-updates
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export VESPER_ROOT="$work/a root"
dpkg=$VESPER_ROOT/var/lib/dpkg
mkdir "$work/bin"

# Each command writes down how it was called. What dpkg and apt-get do then is in $work/does-NAME.
for name in dpkg apt-get dpkg-trigger plymouth; do
	cat >"$work/bin/$name" <<'END'
#!/bin/sh
work=${0%/bin/*}
echo "${0##*/} $*" >>"$work/calls"
[ "$DEBIAN_FRONTEND" = noninteractive ] || echo 'dpkg may ask' >>"$work/calls"
[ ! -e "$work/does-${0##*/}" ] || . "$work/does-${0##*/}"
END
	chmod +x "$work/bin/$name"
done
# status NAME STATE...: dpkg's list of packages
status() {
	while [ $# -gt 0 ]; do
		printf 'Package: %s\nStatus: %s\nVersion: 1\nDescription: Status: install ok unpacked\n Package: x\n\n' "$1" "$2"
		shift 2
	done >"$dpkg/status"
}
new() {
	rm -rf "$VESPER_ROOT" "$work"/does-* "$work/calls"
	mkdir -p "$dpkg/updates" "$dpkg/triggers"
	: >"$work/calls"
	echo '/usr/share/mime shared-mime-info' >"$dpkg/triggers/File"
	: >"$dpkg/triggers/Unincorp"
	echo libc-bin >"$dpkg/triggers/ldconfig"
	status whole 'install ok installed' gone 'deinstall ok config-files' never 'unknown ok not-installed'
}
finish() { PATH="$work/bin:$PATH" sh "$package/usr/lib/vesper/finish-updates" "$@" >"$work/said" 2>&1; }
called() { grep -c "^$1" "$work/calls" || :; }

new
if finish check; then fail 'something to finish after a whole update'; fi
[ ! -s "$work/calls" ] || fail "the check ran something: $(cat "$work/calls")"
for state in half-installed unpacked half-configured triggers-awaited triggers-pending; do
	for ok in ok reinstreq; do
		status whole 'install ok installed' half "install $ok $state"
		finish check || fail "nothing to finish with $ok $state"
	done
done
new
touch "$dpkg/updates/tmp.i"
if finish check; then fail "dpkg's empty working file counts"; fi
touch "$dpkg/updates/0003"
finish check || fail "dpkg's notes don't count"

# dpkg can do it alone; apt-get is asked anyway, for packages that wait for others.
new
status half 'install ok unpacked' whole 'install ok installed'
echo 'sed "s/unpacked/installed/" "$VESPER_ROOT/var/lib/dpkg/status" >"$work/s"; cat "$work/s" >"$VESPER_ROOT/var/lib/dpkg/status"' >"$work/does-dpkg"
finish || fail "not finished: $(cat "$work/said")"
grep -qx 'half unpacked' "$work/said" || fail "it doesn't say what was open: $(cat "$work/said")"
[ "$(grep -v ^plymouth "$work/calls")" = 'dpkg --force-confdef --force-confold --configure -a
apt-get -y -f --no-remove --no-download -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install' ] ||
	fail "it ran: $(cat "$work/calls")"
[ "$(grep display "$work/calls")" = 'plymouth display-message --text=Finishing an update that was cut off. This can take a few minutes.
plymouth display-message --text=' ] || fail "the screen says: $(cat "$work/calls")"
if finish check; then fail 'something is left'; fi

# Without a startup screen the console says it.
new
mkdir "$VESPER_ROOT/dev"
status half 'install ok unpacked'
echo 'exit 1' >"$work/does-plymouth"
finish || :
[ "$(cat "$VESPER_ROOT/dev/console")" = 'Finishing an update that was cut off. This can take a few minutes.' ] || fail 'the console says nothing'

# Neither can: it fails, and is not tried again before something has changed.
new
status half 'install ok half-configured'
echo 'exit 1' | tee "$work/does-dpkg" >"$work/does-apt-get"
if finish; then fail 'finished, it says, and nothing was done'; fi
[ "$(called dpkg)-$(called apt-get)" = 1-1 ] || fail "gave up early: $(cat "$work/calls")"
if finish check; then fail 'it would be tried again at every start'; fi
touch "$dpkg/updates/0001"
finish check || fail 'cut off once more, and not looked at'
if finish; then fail 'finished, it says, with notes left'; fi
if finish check; then fail 'with notes left, it would be tried again at every start'; fi
rm "$dpkg/updates/0001"
status half 'install ok half-configured' other 'install ok unpacked'
finish check || fail 'something else is open, and not looked at'
echo 'printf "Package: half\nStatus: install ok installed\n" >"$VESPER_ROOT/var/lib/dpkg/status"' >"$work/does-apt-get"
finish || fail 'apt-get finished it, and it says no'
status half 'install ok half-configured'
finish check || fail 'the same package later on is not looked at'

# dpkg's list of triggers, full of zeros: emptied, and everything is asked for.
new
status half 'install ok triggers-pending'
printf '\0\0\0\0' >"$dpkg/triggers/Unincorp"
cat >"$work/does-dpkg" <<'END'
[ ! -s "$VESPER_ROOT/var/lib/dpkg/triggers/Unincorp" ] || exit 2
printf 'Package: half\nStatus: install ok installed\n' >"$VESPER_ROOT/var/lib/dpkg/status"
END
finish || fail "a damaged list: $(cat "$work/said")"
[ "$(sed -n 's/^dpkg-trigger //p' "$work/calls")" = '--by-package=vesper-updates --no-await /usr/share/mime
--by-package=vesper-updates --no-await ldconfig' ] || fail "asked for: $(cat "$work/calls")"
[ "$(grep -n '^dpkg --force' "$work/calls" | cut -d : -f 1)" -gt "$(grep -n ^dpkg-trigger "$work/calls" | tail -n 1 | cut -d : -f 1)" ] ||
	fail "it asks too late: $(cat "$work/calls")"
new
status half 'install ok triggers-pending'
echo 'ldconfig libc6' >"$dpkg/triggers/Unincorp"
finish || :
[ -s "$dpkg/triggers/Unincorp" ] && [ "$(called dpkg-trigger)" = 0 ] || fail 'a good list was emptied'
# In the startup files less works, so failing there says nothing about the service.
new
status half 'install ok unpacked'
if finish early; then fail 'finished, it says, in the startup files'; fi
finish check || fail 'the startup files gave up, and the service does nothing'
# Ended from outside, with the program it waits for, as systemd does it. After the time limit it is not
# tried again; when somebody switched the computer off, it is.
echo 'kill $PPID; exit 1' >"$work/does-dpkg"
if finish; then fail 'finished, it says, after the time limit'; fi
[ "$(called apt-get)" = 1 ] || fail "it went on after the time limit: $(cat "$work/calls")"
SERVICE_RESULT=signal finish stopped || fail 'stopped, by somebody'
finish check || fail 'switched off meanwhile, and not tried again'
SERVICE_RESULT='timeout' finish stopped || fail 'stopped, by the time limit'
if finish check; then fail 'after the time limit, it would be tried again at every start'; fi
# Finished by hand; then cut off in the same place.
status half 'install ok installed'
if finish check; then fail 'something to finish after a repair by hand'; fi
status half 'install ok unpacked'
finish check || fail 'after a repair by hand, the next cut is not looked at'
status half 'install ok installed'
SERVICE_RESULT='timeout' finish stopped || fail 'stopped with nothing open'
[ ! -e "$VESPER_ROOT/var/lib/vesper/finish-updates.failed" ] || fail 'nothing is open, and it is remembered'

# When the service runs: with these lines missing, it could run beside an update, or wait for itself.
for line in 'ConditionPathExists=!/run/live' 'ConditionPathExists=!/run/vesper-finish-updates' 'After=local-fs.target dbus.service' \
	'Before=display-manager.service' 'ExecCondition=/bin/touch /run/vesper-finish-updates' \
	'ExecCondition=/usr/lib/vesper/finish-updates check' 'TimeoutStartSec=15min' 'ExecStopPost=/usr/lib/vesper/finish-updates stopped' 'WantedBy=graphical.target'; do
	grep -qxF "$line" "$package/usr/lib/systemd/system/vesper-finish-updates.service" || fail "the service lacks $line"
done
echo 'PASS: a cut-off update is finished, once'

# In the startup files. early INIT CHECK [init=...]: init runs or not, something is unfinished or not.
cat >"$work/bin/chroot" <<'END'
#!/bin/sh
[ "$1" = /root ] || exit 9
shift
case $* in '/usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin '*) shift 3 ;; esac
echo "$*" >>"$CALLS"
case $* in
'/usr/lib/systemd/systemd --version') [ "$INIT" = runs ] ;;
*' check') [ "$CHECK" = unfinished ] ;;
"findmnt --fstab $NOTAB") exit 1 ;;
"mount $BAD") exit 32 ;;
esac
END
for name in mount umount sync; do
	printf '#!/bin/sh\necho "early %s $*" >>"$CALLS"\n' $name >"$work/bin/$name"
done
chmod +x "$work/bin"/*
early() {
	: >"$work/calls"
	init=$1 check=$2
	shift 2
	env PATH="$work/bin:$PATH" CALLS="$work/calls" INIT="$init" CHECK="$check" BAD= NOTAB= rootmnt=/root readonly=y "$@" \
		sh "$package/usr/share/initramfs-tools/scripts/init-bottom/vesper-finish-updates" >"$work/said" 2>&1 || fail "the startup stops: $*"
}
early runs unfinished
[ "$(cat "$work/calls")" = '/usr/lib/systemd/systemd --version' ] || fail "init runs, and still: $(cat "$work/calls")"
early broken whole
[ "$(wc -l <"$work/calls" | tr -d ' ')" = 2 ] || fail "nothing to finish, and still: $(cat "$work/calls")"
early broken unfinished init=/bin/sh
[ ! -s "$work/calls" ] || fail "another init was asked for, and still: $(cat "$work/calls")"
early broken unfinished
[ "$(cat "$work/calls")" = '/usr/lib/systemd/systemd --version
/usr/lib/vesper/finish-updates check
early mount -o bind /proc /root/proc
early mount -o bind /sys /root/sys
early mount -o bind /run /root/run
mount -o remount,rw /
modprobe -a vfat nls_cp437 nls_ascii
findmnt --fstab /boot
mount /boot
findmnt --fstab /boot/efi
mount /boot/efi
timeout 900 /usr/lib/vesper/finish-updates early
early sync 
umount /boot/efi
umount /boot
mount -o remount,ro /
early umount /root/run
early umount /root/sys
early umount /root/proc' ] || fail "in the startup files it ran: $(cat "$work/calls")"
ran() { grep -c "$1" "$work/calls" || :; }
early broken unfinished NOTAB=/boot/efi
[ "$(ran '^mount /boot/efi')$(ran early$)" = 01 ] || fail "without an EFI partition: $(cat "$work/calls")"
early broken unfinished BAD=/boot/efi
[ "$(ran early$)" = 1 ] && grep -q "can't open /boot/efi" "$work/said" || fail "a broken EFI partition: $(cat "$work/said")"
early broken unfinished BAD=/boot
[ "$(ran early$)$(ran remount,ro)" = 01 ] && grep -q 'nothing is done' "$work/said" || fail "/boot doesn't open: $(cat "$work/calls")"
early broken unfinished readonly=n
[ "$(ran early$)$(ran remount,ro)" = 10 ] || fail "with rw: $(cat "$work/calls")"
[ "$(sh $package/usr/share/initramfs-tools/scripts/init-bottom/vesper-finish-updates prereqs)" = udev ] || fail 'it has to run after udev'
rm "$work/bin/mount" "$work/bin/umount" "$work/bin/sync"
echo 'PASS: an update that keeps the system from starting is finished before'

# menu [NAME=VALUE...]: what 11_vesper_startable adds to the boot menu.
boot=$VESPER_ROOT/boot
mkdir -p "$boot" "$work/lib"
cat >"$work/lib/grub-mkconfig_lib" <<'END'
grub_get_device_id() { echo "id-of-$1"; }
grub_file_is_not_garbage() { case $1 in *.dpkg-*) return 1 ;; esac; }
END
menu() { env pkgdatadir="$work/lib" GRUB_DEVICE=/dev/x "$@" sh "$package/etc/grub.d/11_vesper_startable" 2>"$work/said" || echo "code $?"; }
adds() {
	want=$1
	shift
	got=$(menu "$@")
	[ "$got" = "$want" ] || fail "the menu gets: $got, not $want ($(cat "$work/said"))"
}
chosen='if [ -z "${boot_once}" ]; then
  set default='
adds ''
echo x | tee "$boot/vmlinuz-6.9" "$boot/vmlinuz-6.12.9" "$boot/initrd.img-6.9" "$boot/config-6.99" >"$boot/initrd.img-6.12.9"
adds ''
[ ! -s "$work/said" ] || fail "it says: $(cat "$work/said")"
# 6.12.10 is newer than 6.12.9 and 6.9.
echo x >"$boot/vmlinuz-6.12.10"
adds "$chosen'gnulinux-advanced-id-of-/dev/x>gnulinux-6.12.9-advanced-id-of-/dev/x'
fi"
grep -qx 'vmlinuz-6.12.10 has no startup file: the menu starts 6.12.9' "$work/said" || fail "it says: $(cat "$work/said")"
: >"$boot/initrd.img-6.12.10" # cut off while it was written
adds "$chosen'gnulinux-6.12.9-advanced-id-of-/dev/x'
fi" GRUB_DISABLE_SUBMENU=y GRUB_DEFAULT=0
adds '' GRUB_DEFAULT=saved
adds '' GRUB_TOP_LEVEL=/boot/vmlinuz-6.12.10
mv "$boot/vmlinuz-6.12.10" "$boot/vmlinuz-6.12.10.dpkg-new"
adds ''
mv "$boot/vmlinuz-6.12.10.dpkg-new" "$boot/vmlinuz-6.12.10"
rm "$boot/initrd.img-6.12.9" "$boot/initrd.img-6.9"
adds ''
echo 'PASS: the boot menu starts a kernel that has its startup file'
