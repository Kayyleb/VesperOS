#!/bin/sh
# What the install test runs inside the guest, as root: first in the live system, then in the
# installed one. install-test.sh hands it over through QEMU (fw_cfg), started by a systemd unit
# that comes the same way (SMBIOS credentials), so nothing of it is in the image or on the
# disk. The harness puts these lines above it:
#   user=...  password=...  passphrase=...   (the last two only for the installed system)
#
# It only looks; the installer is driven by keyboard from outside. It answers on the second
# serial port, a line each:
#   on: WORD          reached, see live and installed below
#   ok: CHECK         installed system: this check passed
#   bad: CHECK: why   it did not
#   | ...             anything worth knowing, for whoever reads the log
# In the live system the third port carries Calamares' own log while it is written. Calamares
# doesn't log passwords (3.3.14); the harness looks for them all the same.
#
# Tests set GUEST_ROOT and use functions of it with stand-ins.
# shellcheck disable=SC2154  # user, password, passphrase: see above.
root=${GUEST_ROOT:-}
status=$root/dev/ttyS1
calamares_log=$root/root/.cache/calamares/session.log

say() { printf '%s\n' "$*" >>"$status"; }
tell() { sed 's/^/| /' >>"$status"; }

# Try "$@" once a second, $1 seconds at most.
wait_for() {
	left=$1
	shift
	until "$@"; do
		[ "$left" -gt 0 ] || return 1
		left=$((left - 1))
		sleep 1
	done
}

# ---- the live system ----
runs() { pgrep -x "$1" >/dev/null; }

live_welcome() {
	grep -qsx Shown=1 "$root"/home/*/.config/vesper-welcomerc
}

# How the install is doing, for a run that has to be judged from its log.
progress() {
	printf 'load %s; ' "$(cut -d ' ' -f 1-3 "$root/proc/loadavg")"
	df -m 2>/dev/null | awk '/calamares-root/ { printf "%s MB in %s; ", $3, $6 }'
	ps -eo pcpu,etimes,args --sort=-pcpu | sed -n '2,3p' | cut -c 1-100 | tr -s ' ' | tr '\n' ';'
	echo
}

live() {
	say 'on: live'
	wait_for 240 live_welcome || { say 'bad: live: Welcome did not open'; journalctl -b --no-pager | tail -n 200 | tell; }
	say 'on: welcome'
	wait_for 600 runs calamares || return
	say 'on: calamares'
	wait_for 60 test -s "$calamares_log" || say 'bad: live: Calamares writes no log'
	tail -n +1 -F "$calamares_log" 2>/dev/null >>"$root/dev/ttyS2" &
	seconds=0
	while runs calamares; do
		sleep 1
		seconds=$((seconds + 1))
		[ $((seconds % 20)) != 0 ] || progress | tell
		if [ -z "${told:-}" ] && grep -q 'Installation failed' "$calamares_log"; then
			told=yes
			{ lsblk -f; journalctl -b --no-pager | tail -n 300; } 2>&1 | tell
		fi
	done
	say 'on: calamares-ended'
}

# ---- the installed system ----
# check NAME: run check_NAME, which says what is wrong and fails.
check() {
	if why=$("check_$1" 2>&1); then
		say "ok: $1"
	else
		say "bad: $1: $(printf '%s' "$why" | head -n 1)"
		printf '%s\n' "$why" | tail -n +2 | tell
	fi
}

wrong() {
	printf '%s\n' "$*"
	exit 1
}

names() { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' '; }

as_user() {
	runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$user")" \
		DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u "$user")/bus" "$@"
}

# Only the person's own account, and it has to log in.
check_accounts() (
	people=$(awk -F: '$3 >= 1000 && $3 < 60000 { print $1 }' "$root/etc/passwd" | tr '\n' ' ')
	[ "$people" = "$user " ] || wrong "the accounts are: $people"
	homes=$(names "$root/home")
	[ "$homes" = "$user " ] || wrong "in /home: $homes"
	# The sections SDDM reads automatic logins from, in all its files.
	auto=$(cat "$root"/usr/lib/sddm/sddm.conf.d/* "$root"/etc/sddm.conf.d/* "$root/etc/sddm.conf" 2>/dev/null |
		awk '/^\[/ { inside = $0 == "[Autologin]" } inside && /^User=./')
	[ -z "$auto" ] || wrong "someone is logged in automatically: $auto"
)

check_sudo() (
	free=$(grep -rsE '^[^#]*NOPASSWD' "$root/etc/sudoers" "$root/etc/sudoers.d")
	[ -z "$free" ] || wrong "sudo without a password: $free"
	! runuser -u "$user" -- sudo -k -n true 2>/dev/null || wrong 'sudo does not ask for the password'
	[ "$(printf '%s\n' "$password" | runuser -u "$user" -- sudo -k -S -p '' id -u 2>/dev/null)" = 0 ] ||
		wrong 'sudo does not take the password'
)

check_installer_gone() (
	left=
	for package in calamares calamares-settings-debian live-boot live-config live-config-systemd live-tools; do
		[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null)" != installed ] || left="$left $package"
	done
	for file in usr/local/bin/vesper-install usr/lib/calamares/modules/vesper-espcheck \
		usr/lib/live/config/2000-vesper-session etc/live/config.conf.d/vesper.conf \
		usr/share/applications/calamares-install-debian.desktop; do
		[ ! -e "$root/$file" ] || left="$left /$file"
	done
	for file in "$root/home/$user"/Desktop/*; do [ ! -e "$file" ] || left="$left $file"; done
	[ -z "$left" ] || wrong "still there:$left"
)

check_identity() (
	. "$root/etc/os-release"
	[ "$ID" = vesper ] || wrong "os-release says ID=$ID"
	[ "$(cat "$root/etc/hostname")" = vesper ] || wrong "the computer's name is $(cat "$root/etc/hostname")"
	! grep -q 'boot=live' "$root/proc/cmdline" || wrong 'this is the live system'
)

# Encrypted root and swap, unlocked with one question, and the key that does that is nobody
# else's to read.
check_encryption() (
	source=$(findmnt -nro SOURCE /)
	[ "$(lsblk -ndo TYPE "$source")" = crypt ] || wrong "/ is on $source, which is not encrypted"
	for swap in $(swapon --noheadings --raw --show=NAME); do
		case $(lsblk -ndo TYPE "$swap"):$swap in
		crypt:* | *:*zram*) ;;
		*) wrong "swap on $swap is not encrypted" ;;
		esac
	done
	swapon --noheadings --raw --show=NAME | grep -qv zram || wrong 'no swap on the disk is on'
	asked=$(journalctl -b --no-pager -o cat | grep -ciE 'enter passphrase|unlock the disk|unlock disk')
	[ "$asked" = 0 ] || wrong "a passphrase was asked for again after GRUB ($asked lines in the journal)"
	for key in "$root"/crypto_keyfile.bin "$root"/boot/initrd.img-*; do
		[ ! -e "$key" ] || case $(stat -c '%u %a' "$key") in
		'0 '?00 | '0 0') ;;
		*) wrong "others can read $key ($(stat -c '%U %a' "$key")), which can open the disk" ;;
		esac
	done
)

# The secrets themselves, in any file that is likely to have caught them.
check_no_secrets() (
	files=$(printf '%s\n%s\n' "$passphrase" "$password" |
		grep -rlF -f - "$root/var/log" "$root/etc" "$root/root" "$root/home" "$root/tmp" "$root/var/tmp" 2>/dev/null)
	[ -z "$files" ] || wrong "the passphrase or password is in: $(printf '%s' "$files" | tr '\n' ' ')"
)

# As /usr/lib/vesper/efi-fallback describes: Vesper's entry was used, EFI/BOOT is Vesper's
# whole set and in its record, GRUB's packages leave it alone, and a refresh changes nothing.
check_boot_files() (
	[ "$(findmnt -nro FSTYPE /boot/efi)" = vfat ] || wrong 'the EFI partition is not mounted'
	efi=$root/boot/efi/EFI
	# FAT doesn't tell upper and lower case apart, and Linux may show either.
	[ "$(names "$efi" | tr '[:upper:]' '[:lower:]')" = 'boot vesper ' ] || wrong "in EFI: $(names "$efi")"
	cmp -s "$efi/vesper/shimx64.efi" "$root/usr/lib/shim/shimx64.efi.signed" || wrong 'EFI/vesper has another shim'
	for pair in BOOTX64.EFI:shimx64.efi grubx64.efi:grubx64.efi mmx64.efi:mmx64.efi fbx64.efi:fbx64.efi; do
		cmp -s "$efi/BOOT/${pair%:*}" "$efi/vesper/${pair#*:}" || wrong "EFI/BOOT/${pair%:*} is not EFI/vesper/${pair#*:}"
	done
	[ "$(names "$efi/BOOT" | wc -w)" -eq 4 ] || wrong "in EFI/BOOT: $(names "$efi/BOOT")"
	[ "$(wc -l <"$efi/vesper/fallback.sha256")" -eq 4 ] || wrong 'the record does not have four files'
	before=$(cat "$efi"/*/* | sha256sum)
	said=$(sh "$root/usr/lib/vesper/efi-fallback" refresh 2>&1)
	[ -z "$said" ] || wrong "a refresh without an update says: $said"
	[ "$(cat "$efi"/*/* | sha256sum)" = "$before" ] || wrong 'a refresh without an update changed something'
	debconf-show grub-efi-amd64 2>/dev/null | grep -q 'force_efi_extra_removable: false' ||
		wrong 'GRUB updates would write EFI/BOOT themselves'
	entry=$(efibootmgr | sed -n 's/^BootCurrent: //p')
	efibootmgr | grep -qi "^Boot$entry\* vesper" || wrong "the firmware started: $(efibootmgr | grep "^Boot$entry")"
)

check_packages() (
	out=$(dpkg --audit) && [ -z "$out" ] || wrong "dpkg --audit: $out"
	half=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' | grep -vE '^(ii|rc|hi) ')
	[ -z "$half" ] || wrong "half installed: $half"
	apt-get check >/dev/null 2>&1 || wrong "apt-get check: $(apt-get check 2>&1 | tail -n 3)"
	# The medium was a package source during the install.
	left=$(grep -rhsE '^[^#]*(file:|cdrom:|/run/live)' "$root/etc/apt/sources.list" "$root/etc/apt/sources.list.d")
	[ -z "$left" ] || wrong "still a package source: $left"
	grep -qE '^deb .* trixie main contrib non-free-firmware$' "$root/etc/apt/sources.list" || wrong 'no Debian in sources.list'
)

# Welcome opens by itself only in the live session for now (vesper-welcome --autostart).
check_welcome() (
	! pgrep -f /usr/share/vesper/welcome/Main.qml >/dev/null || wrong 'Welcome opened'
	! grep -qsx Shown=1 "$root/home/$user/.config/vesper-welcomerc" || wrong 'Welcome counts as seen, though it never opened'
)

check_units() (
	state=$(timeout 180 systemctl is-system-running --wait)
	[ "$state" = running ] || wrong "the system is $state
$(systemctl --failed --no-legend --plain)"
	failed=$(as_user systemctl --user --failed --no-legend --plain)
	[ -z "$failed" ] || wrong "failed in the session: $failed"
)

greeter() { pgrep -f sddm-greeter >/dev/null; }
desktop() { pgrep -u "$user" -x plasmashell >/dev/null; }

checks='identity accounts sudo installer_gone encryption no_secrets boot_files packages welcome units'

installed() {
	say 'on: installed'
	wait_for 120 greeter || say 'bad: greeter: the login screen did not start'
	sleep 3
	say 'on: greeter'
	wait_for 300 desktop || { say 'bad: desktop: nobody logged in'; journalctl -b --no-pager | tail -n 200 | tell; }
	say 'on: desktop'
	sleep 20 # Welcome would have opened, and the session's services have started or failed.
	for name in $checks; do check "$name"; done
	{
		lsblk -o NAME,TYPE,FSTYPE,SIZE,MOUNTPOINTS
		cat /etc/crypttab /etc/fstab
		efibootmgr -v
		findmnt -no OPTIONS /
		systemd-analyze
		timedatectl | sed -n '/Time zone/p'
		cat /etc/default/locale
		apt-mark showmanual | grep -E 'calamares|live-|kdialog'
	} 2>&1 | tell
	# The boot report (firewall, AppArmor, what listens, the build ID) takes two minutes more.
	wait_for 300 sh -c '! systemctl -q is-active vesper-boot-profile.service'
	say 'on: end'
	systemctl poweroff
}

# Tests define GUEST_ROOT and call the functions themselves.
if [ -z "$root" ]; then
	stty -F "$status" raw -echo
	stty -F /dev/ttyS2 raw -echo
	if grep -q 'boot=live' /proc/cmdline; then live; else installed; fi
fi
