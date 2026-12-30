#!/bin/sh
# install-guest.sh
#
# What the install test runs inside the guest, as root: first in the live system, then in the
# installed one. install-test.sh hands it over through QEMU (fw_cfg), started by a systemd unit
# that comes the same way (SMBIOS credentials), so nothing of it is in the image or on the
# disk. The harness puts these lines above it:
#   user=...  password=...  passphrase=...   (the last two only for the installed system)
#   neighbour_...=...   if there is another system on the disk (install-neighbour.sh)
#   bios=yes            if the machine has no UEFI
#
# It only looks; the installer is driven by keyboard from outside. It answers on the second
# serial port, a line each:
#   on: WORD          reached, see live and installed below
#   lost: WORD        never reached; nothing follows but what it knows about it
#   ok: CHECK         installed system: this check passed
#   bad: CHECK: why   it did not
#   | ...             anything worth knowing, for whoever reads the log
# In the live system the third port carries Calamares' own log while it is written. Calamares
# doesn't log passwords (3.3.14); the harness looks for them in everything all the same,
# before it shows or keeps any of it.
#
# A check that can't look fails: what a command says counts only if the command worked.
#
# Tests set GUEST_ROOT and use functions of it with stand-ins.
# shellcheck disable=SC2154  # user, password, passphrase: see above.
#
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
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
	if ! wait_for 240 live_welcome; then
		say 'lost: welcome'
		journalctl -b --no-pager | tail -n 200 | tell
		return
	fi
	say 'on: welcome'
	wait_for 600 runs calamares || return
	say 'on: calamares'
	wait_for 60 test -s "$calamares_log" || say 'lost: calamares-log'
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
		# What wrong said, and then the rest: a command's own words may have come first.
		say "bad: $1: $(printf '%s\n' "$why" | sed -n 's/^wrong: //p')"
		printf '%s\n' "$why" | grep -v '^wrong: ' | tell
	fi
}

wrong() {
	printf 'wrong: %s\n' "$*"
	exit 1
}

# nothing WHAT TEXT PATTERN: no line of TEXT may match.
nothing() {
	found=$(printf '%s\n' "$2" | grep -E -- "$3")
	case $? in
	1) ;;
	0) wrong "$1: $found" ;;
	*) wrong "could not look for: $1" ;;
	esac
}

# read_all FILE...: those that are there; one that can't be read is an error.
read_all() {
	for file; do
		[ -e "$file" ] || continue
		cat "$file" || return 1
	done
}

names() {
	[ -d "$1" ] || return 1
	find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' '
}

as_user() {
	runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$user")" \
		DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u "$user")/bus" "$@"
}

# Only the person's own account, and it has to log in.
check_accounts() (
	people=$(awk -F: '$3 >= 1000 && $3 < 60000 { print $1 }' "$root/etc/passwd") || wrong 'cannot read the accounts'
	[ "$people" = "$user" ] || wrong "the accounts are: $(printf '%s' "$people" | tr '\n' ' ')"
	homes=$(names "$root/home") || wrong 'cannot read /home'
	[ "$homes" = "$user " ] || wrong "in /home: $homes"
	# The section SDDM reads automatic logins from, in all its files.
	conf=$(read_all "$root"/usr/lib/sddm/sddm.conf.d/* "$root"/etc/sddm.conf.d/* "$root/etc/sddm.conf") || wrong "cannot read SDDM's settings"
	[ -n "$conf" ] || wrong 'SDDM has no settings at all'
	auto=$(printf '%s\n' "$conf" | awk '/^\[/ { inside = $0 == "[Autologin]" } inside && /^User=./')
	[ -z "$auto" ] || wrong "someone is logged in automatically: $auto"
)

check_sudo() (
	rules=$(read_all "$root/etc/sudoers" "$root"/etc/sudoers.d/*) && [ -n "$rules" ] || wrong "cannot read sudo's rules"
	nothing 'sudo without a password' "$rules" '^[^#]*NOPASSWD'
	# It must refuse because it wants the password, not for any other reason.
	said=$(LC_ALL=C runuser -u "$user" -- sudo -k -n true 2>&1) && wrong 'sudo does not ask for the password'
	case $said in *'password is required'*) ;; *) wrong "sudo fails without asking: $said" ;; esac
	[ "$(printf '%s\n' "$password" | runuser -u "$user" -- sudo -k -S -p '' id -u 2>/dev/null)" = 0 ] ||
		wrong 'sudo does not take the password'
)

check_installer_gone() (
	packages=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n') || wrong 'cannot read the packages'
	printf '%s\n' "$packages" | grep -qx 'installed dpkg' || wrong 'the list of packages lacks dpkg itself'
	nothing 'still installed' "$packages" '^installed (calamares.*|live-(boot|config|tools).*)$'
	left=
	for file in usr/local/bin/vesper-install usr/lib/calamares/modules/vesper-espcheck \
		usr/lib/vesper/disk-unlock usr/lib/live/config/2000-vesper-session etc/live/config.conf.d/vesper.conf \
		usr/share/applications/calamares-install-debian.desktop; do
		[ ! -e "$root/$file" ] || left="$left /$file"
	done
	for file in "$root/home/$user"/Desktop/*; do [ ! -e "$file" ] || left="$left $file"; done
	[ -z "$left" ] || wrong "still there:$left"
)

check_identity() (
	id=$(sed -n 's/^ID=//p' "$root/etc/os-release") || wrong 'cannot read os-release'
	[ "$id" = vesper ] || wrong "os-release says ID=$id"
	[ "$(cat "$root/etc/hostname")" = vesper ] || wrong "the computer's name is $(cat "$root/etc/hostname")"
	cmdline=$(cat "$root/proc/cmdline") && [ -n "$cmdline" ] || wrong 'cannot read the kernel command line'
	nothing 'this is the live system' "$cmdline" 'boot=live'
)

# / is encrypted the strong way, with the passphrase as its only key, and is told which space
# is free. The swap is on it. /boot is not encrypted, so nothing in it may open the disk.
check_encryption() (
	source=$(findmnt -nro SOURCE /) || wrong 'cannot tell where / is'
	[ "$(lsblk -ndo TYPE "$source")" = crypt ] || wrong "/ is on $source, which is not encrypted"
	disk=$(cryptsetup status "$source" | sed -n 's/^ *device: *//p') && [ -n "$disk" ] || wrong "cannot tell which disk $source is on"
	header=$(cryptsetup luksDump "$disk") && [ -n "$header" ] || wrong "cannot read how $disk is encrypted"
	printf '%s\n' "$header" | grep -Eq '^Version:[[:space:]]+2$' || wrong 'it is not LUKS2'
	kinds=$(printf '%s\n' "$header" | sed -n 's/^[[:space:]]*PBKDF:[[:space:]]*//p' | tr '\n' ' ')
	[ "$kinds" = 'argon2id ' ] || wrong "not one passphrase with Argon2id: $kinds"
	table=$(dmsetup table "$source") && [ -n "$table" ] || wrong "cannot read how $source is opened"
	case $table in *allow_discards*) ;; *) wrong 'the disk is not told which space is free' ;; esac
	[ "$(findmnt -nro FSTYPE /boot)" = ext4 ] || wrong '/boot is not a partition of its own'
	[ "$(lsblk -ndo TYPE "$(findmnt -nro SOURCE /boot)")" = part ] || wrong '/boot is not a plain partition'
	swaps=$(swapon --noheadings --raw --show=NAME) || wrong 'cannot list the swap'
	file=
	for swap in $swaps; do
		case $swap in
		/dev/zram[0-9]*) ;; # in memory
		/dev/*) wrong "swap on $swap, not on the encrypted disk" ;;
		*)
			[ "$(findmnt -nro TARGET -T "$swap")" = / ] || wrong "the swap file $swap is not on the encrypted disk"
			file=$swap
			;;
		esac
	done
	[ -n "$file" ] || wrong 'no swap file is on'
	journal=$(journalctl -b --no-pager -o cat) && [ -n "$journal" ] || wrong 'cannot read the journal'
	nothing 'a passphrase was asked for again' "$journal" '[Ee]nter passphrase|unlock (the )?disk'
	[ ! -e "$root/crypto_keyfile.bin" ] || wrong 'there is a key to the disk in /crypto_keyfile.bin'
	initrds=0
	for image in "$root"/boot/initrd.img-*; do
		[ -e "$image" ] || continue
		initrds=$((initrds + 1))
		content=$(lsinitramfs "$image") && [ -n "$content" ] || wrong "cannot read $image"
		nothing "a key to the disk in $image" "$content" 'crypto_keyfile|cryptroot/keyfiles/.'
	done
	[ "$initrds" -gt 0 ] || wrong 'there is no initrd in /boot'
	# Nothing would find what hibernation saved.
	said=$(busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager CanHibernate) ||
		wrong 'cannot ask whether it would hibernate'
	[ "$said" != 's "yes"' ] || wrong 'it would hibernate'
)

# The secrets themselves, in any file that is likely to have caught them, and in the journal.
check_no_secrets() (
	secrets=$(printf '%s\n%s\n' "$passphrase" "$password")
	set --
	for dir in var/log etc root home tmp var/tmp; do
		[ -d "$root/$dir" ] || wrong "there is no /$dir"
		set -- "$@" "$root/$dir"
	done
	said=$(printf '%s\n' "$secrets" | LC_ALL=C grep -rlF -f - "$@" 2>&1)
	case $? in
	1) ;;
	# Files come and go while it looks; anything else it can't read is an error.
	2) said=$(printf '%s\n' "$said" | grep -v ': No such file or directory$') ;;
	esac
	[ -z "$said" ] || wrong "the passphrase or password is in (or could not be looked for): $(printf '%s' "$said" | tr '\n' ' ')"
	journal=$(journalctl -b --no-pager -o cat) && [ -n "$journal" ] || wrong 'cannot read the journal'
	printf '%s\n' "$journal" | grep -qF -e "$passphrase" -e "$password"
	[ $? -eq 1 ] || wrong 'the passphrase or password is in the journal'
)

boot_disk() { lsblk -ndpo PKNAME "$(findmnt -nro SOURCE /boot)"; }

# GRUB's package, as at an update that nobody can answer: it knows the disk, by a name that stays the
# same, and writes GRUB there again. Only without UEFI. The harness starts the machine once more.
check_grub_update() (
	disk=$(boot_disk) && [ -n "$disk" ] || wrong 'cannot tell which disk this is'
	known=$(debconf-show grub-pc | sed -n 's/^[* ]*grub-pc\/install_devices: //p')
	case $known in /dev/disk/by-id/*) ;; *) wrong "grub-pc writes to: ${known:-nobody told it}" ;; esac
	[ "$(readlink -f "$root$known")" = "$(readlink -f "$root$disk")" ] || wrong "grub-pc writes to $known, and GRUB is on $disk"
	before=$(mktemp) || wrong 'no temporary file'
	said=$(DEBIAN_FRONTEND=noninteractive dpkg-reconfigure grub-pc 2>&1 </dev/null) || wrong "the update fails: $said"
	new=$(find "$root/boot/grub/i386-pc/core.img" -newer "$before")
	rm "$before"
	[ -n "$new" ] || wrong "it did not write GRUB: $said"
)

# EFI/BOOT is Vesper's whole set, and in its record. For check_boot_files.
own_fallback() {
	record=
	for pair in BOOTX64.EFI:shimx64.efi GRUBX64.EFI:grubx64.efi MMX64.EFI:mmx64.efi FBX64.EFI:fbx64.efi; do
		name=${pair%:*}
		file=$efi/BOOT/$name
		[ -e "$file" ] || file=$efi/BOOT/${pair#*:} # where names do matter, in the test's test
		cmp -s "$file" "$efi/vesper/${pair#*:}" || wrong "EFI/BOOT/$name is not EFI/vesper/${pair#*:}"
		sum=$(sha256sum <"$file") || wrong "cannot read EFI/BOOT/$name"
		record="$record${sum%% *} $name
"
	done
	files=$(names "$efi/BOOT") || wrong 'cannot read EFI/BOOT'
	[ "$(printf %s "$files" | wc -w)" -eq 4 ] || wrong "in EFI/BOOT: $files"
	[ "$(printf %s "$record" | sort)" = "$(sort "$efi/vesper/fallback.sha256")" ] || wrong 'the record is not of what is in EFI/BOOT'
}

# As /usr/lib/vesper/efi-fallback describes: Vesper's entry was used, EFI/BOOT is Vesper's
# (or all the other system's), GRUB's packages leave it alone, and a refresh changes nothing.
# Without UEFI there is only GRUB at the start of the disk, and a package that can write it.
check_boot_files() (
	# An update puts a kernel beside those that are there, and makes each initrd anew first.
	need=$(du -ckL "$root"/boot/vmlinuz-* "$root"/boot/initrd.img-* | awk 'END { print 2 * $1 }') && [ "$need" -gt 0 ] ||
		wrong 'cannot tell how big a kernel is'
	free=$(df -kP "$root/boot" | awk 'NR == 2 { print $4 }') && [ -n "$free" ] || wrong 'cannot tell how much room /boot has'
	[ "$free" -gt "$need" ] || wrong "/boot has $free KB free, and two more kernels need $need"
	if [ -n "${bios:-}" ]; then
		[ ! -e "$root/sys/firmware/efi" ] || wrong 'the machine has UEFI'
		[ -z "$(findmnt -nro FSTYPE /boot/efi)" ] || wrong 'there is an EFI partition'
		# The harness can't see GRUB's question here: it isn't on a serial port.
		grep -q '^[[:space:]]*linux' "$root/boot/grub/grub.cfg" || wrong 'cannot read the boot menu'
		! grep -q cryptomount "$root/boot/grub/grub.cfg" || wrong 'GRUB would ask for the passphrase too'
		dd if="$root$(boot_disk)" bs=512 count=1 2>/dev/null | LC_ALL=C grep -aq GRUB || wrong 'GRUB is not at the start of the disk'
		[ "$(dpkg-query -W -f='${db:Status-Status}' grub-pc)" = installed ] || wrong "GRUB's package for this machine is not installed"
		return
	fi
	[ "$(findmnt -nro FSTYPE /boot/efi)" = vfat ] || wrong 'the EFI partition is not mounted'
	efi=$root/boot/efi/EFI
	# FAT doesn't tell upper and lower case apart, and Linux may show either.
	folders=$(names "$efi") || wrong 'cannot read the EFI partition'
	[ "$(printf %s "$folders" | tr '[:upper:]' '[:lower:]')" = "boot ${neighbour_table:+microsoft }vesper " ] || wrong "in EFI: $folders"
	cmp -s "$efi/vesper/shimx64.efi" "$root/usr/lib/shim/shimx64.efi.signed" || wrong 'EFI/vesper has another shim'
	if [ -n "${neighbour_table:-}" ]; then
		# EFI/BOOT is the other system's (check_neighbour looks at its files).
		[ ! -e "$efi/vesper/fallback.sha256" ] || wrong "Vesper counts the other system's EFI/BOOT as its own"
	else
		own_fallback
	fi
	everything() { find "$efi" -type f -exec sha256sum {} + | sort; }
	before=$(everything) && [ -n "$before" ] || wrong 'cannot read the EFI partition'
	said=$(sh "$root/usr/lib/vesper/efi-fallback" refresh 2>&1) || wrong "a refresh fails: $said"
	[ -z "$said" ] || wrong "a refresh without an update says: $said"
	[ "$(everything)" = "$before" ] || wrong 'a refresh without an update changed something'
	debconf=$(debconf-show grub-efi-amd64 2>/dev/null) || wrong "cannot read GRUB's settings"
	printf '%s\n' "$debconf" | grep -q 'force_efi_extra_removable: false' || wrong 'GRUB updates would write EFI/BOOT themselves'
	entries=$(efibootmgr) || wrong "cannot read the firmware's entries"
	entry=$(printf '%s\n' "$entries" | sed -n 's/^BootCurrent: //p')
	[ -n "$entry" ] || wrong 'the firmware does not say what it started'
	printf '%s\n' "$entries" | grep -qi "^Boot$entry\* vesper" ||
		wrong "the firmware started: $(printf '%s\n' "$entries" | grep "^Boot$entry")"
)

# The other system on the disk: its partitions are where they were, the files we know on them are
# the same, and Vesper's boot menu has it. Vesper lies in the room that C: gave up, so C:
# ends sooner; or, with $neighbour_old, in the place of that partition, which is gone.
check_neighbour() (
	disk=$(boot_disk) && [ -n "$disk" ] || wrong 'cannot tell which disk this is'
	table=$(sfdisk --dump "$disk" | sed -n 's/^.*\([0-9]\) : /\1,/p' | tr -d ' ') && [ -n "$table" ] || wrong "cannot read the partitions of $disk"
	said=$(printf '%s\n=\n%s\n' "$neighbour_table" "$table" | awk -F, -v old="${neighbour_old:-}" '
		function size() { split($3, part, "="); return part[2] + 0 }
		function start() { split($2, part, "="); return part[2] + 0 }
		function uuid() { return match($0, /uuid=[^,]*/) ? substr($0, RSTART, RLENGTH) : "" }
		/^=$/ {
			now = 1
			if (old != "") { end = from[old]; room = end + long[old]; delete was[old]; count-- }
			next
		}
		!now && $1 == old { gone = uuid() }
		!now { was[$1] = $0; from[$1] = start(); long[$1] = size(); count++; next }
		{ seen++; is[$1] = 1 }
		gone != "" && uuid() == gone { print "partition " $1 " is still the old one" }
		old == "" && $1 == 3 {
			room = from[3] + long[3]
			if (size() >= long[3]) print "C: is as big as before"
			end = start() + size()
			sub(/size=[0-9]*/, "size=" long[3])
		}
		$1 in was { if ($0 != was[$1]) print "partition " $1 " was " was[$1] " and is " $0; next }
		start() < end || start() + size() > room { print "partition " $1 " is not in the room for Vesper: " $0 }
		{ end = start() + size(); used += size() }
		END {
			for (number in was) if (!(number in is)) print "partition " number " is gone"
			if (seen != count + 2) print seen " partitions"
			if (old != "" && used < 0.99 * long[old]) print "Vesper has only " used " of the " long[old] " sectors of the old one"
		}') || wrong 'cannot compare the partitions'
	[ -z "$said" ] || wrong "$said"
	said=$(cd "$root/boot/efi" && printf '%s\n' "$neighbour_efi" | sha256sum -c - 2>&1) || wrong "on the EFI partition: $said"
	# And no others beside them, but for Vesper's own folder. FAT ignores case.
	said=$(cd "$root/boot/efi" && find EFI -type f | tr '[:upper:]' '[:lower:]' | grep -v '^efi/vesper/' | LC_ALL=C sort) || wrong 'cannot read the EFI partition'
	[ "$said" = "$(printf '%s\n' "$neighbour_efi" | sed 's/^[^ ]*  //' | tr '[:upper:]' '[:lower:]' | LC_ALL=C sort)" ] ||
		wrong "on the EFI partition there are: $(printf %s "$said" | tr '\n' ' ')"
	at=$(mktemp -d "${TMPDIR:-/tmp}/neighbour.XXXXXX") || wrong 'no temporary directory'
	for pair in "3:$neighbour_windows" "4:$neighbour_recovery"; do
		mount -t ntfs-3g -o ro "$disk${pair%%:*}" "$at" || wrong "cannot open partition ${pair%%:*}"
		said=$(cd "$at" && printf '%s\n' "${pair#*:}" | sha256sum -c - 2>&1)
		good=$?
		umount "$at" || wrong "cannot close partition ${pair%%:*}"
		[ "$good" -eq 0 ] || wrong "on partition ${pair%%:*}: $said"
	done
	rmdir "$at"
	[ -n "$(menu_entry)" ] || wrong "the other system is not in Vesper's boot menu"
)

# Partitions that don't start on a whole MiB. A disk reads and writes 4 KiB at a time, or more, and
# one that starts in between can be slower. Every tool starts them on a whole MiB, Calamares with
# our patch (src/calamares).
off_grid() {
	for start in "$root"/sys/class/block/vda*/start; do
		sector=$(cat "$start") && [ $((sector % 2048)) -eq 0 ] || echo "not aligned: $start ${sector:-unknown}"
	done
}

# What GRUB calls the entry that starts Windows' boot loader.
menu_entry() {
	awk '/^menuentry / { id = ""; if (match($0, /osprober-efi-[^\047 ]*/)) id = substr($0, RSTART, RLENGTH) }
		tolower($0) ~ /chainloader .*\/efi\/microsoft\/boot\/bootmgfw\.efi/ && id != "" { print id; exit }' "$root/boot/grub/grub.cfg"
}

check_packages() (
	out=$(dpkg --audit) && [ -z "$out" ] || wrong "dpkg --audit: $out"
	packages=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n') || wrong 'cannot read the packages'
	printf '%s\n' "$packages" | grep -qx 'ii  dpkg' || wrong 'the list of packages lacks dpkg itself'
	half=$(printf '%s\n' "$packages" | awk '!/^(ii|rc|hi) /')
	[ -z "$half" ] || wrong "half installed: $half"
	out=$(apt-get check 2>&1) || wrong "apt-get check: $(printf '%s\n' "$out" | tail -n 3)"
	# The medium was a package source during the install.
	sources=$(read_all "$root/etc/apt/sources.list" "$root"/etc/apt/sources.list.d/*) || wrong 'cannot read the package sources'
	nothing 'still a package source' "$sources" '^[^#]*(file:|cdrom:|/run/live)'
	printf '%s\n' "$sources" | grep -qE '^deb .* trixie main contrib non-free-firmware$' || wrong 'no Debian in sources.list'
)

# GRUB's settings: its own file is as its package wrote it, so that no update asks about it, and
# the kernel gets each word once from the three files (Debian's, the installer's, Vesper's).
check_grub_settings() (
	theirs=$(awk '$2 == "/etc/default/grub" { print $1 }' "$root/var/lib/ucf/hashfile") && [ -n "$theirs" ] ||
		wrong "cannot tell how GRUB's package wrote /etc/default/grub"
	ours=$(md5sum <"$root/etc/default/grub") || wrong 'cannot read /etc/default/grub'
	[ "${ours%% *}" = "$theirs" ] || wrong "/etc/default/grub is not as GRUB's package wrote it"
	grep -qx 'GRUB_DISABLE_OS_PROBER=false' "$root/etc/default/grub" || wrong 'GRUB would not look for other systems'
	[ -s "$root/etc/default/grub.d/00calamares.cfg" ] || wrong 'no settings from the installer in /etc/default/grub.d'
	line=$(cat "$root/proc/cmdline") && [ -n "$line" ] || wrong "cannot read the kernel's command line"
	for word in quiet loglevel=3 'cryptdevice=UUID=[^ ]*' 'root=/dev/mapper/luks-[^ ]*'; do
		count=$(printf '%s\n' "$line" | tr ' ' '\n' | grep -cx "$word")
		[ "$count" -eq 1 ] || wrong "$count times $word in: $line"
	done
)

# Welcome opens by itself only in the live session for now (vesper-welcome --autostart).
check_welcome() (
	pgrep -f /usr/share/vesper/welcome/Main.qml >/dev/null
	case $? in
	1) ;;
	0) wrong 'Welcome opened' ;;
	*) wrong 'cannot tell whether Welcome is open' ;;
	esac
	seen=$(read_all "$root/home/$user/.config/vesper-welcomerc") || wrong "cannot read Welcome's file"
	nothing 'Welcome counts as seen, though it never opened' "$seen" '^Shown=1$'
)

check_units() (
	state=$(timeout 180 systemctl is-system-running --wait)
	[ "$state" = running ] || wrong "the system is ${state:-not answering}
$(systemctl --failed --no-legend --plain)"
	failed=$(as_user systemctl --user --failed --no-legend --plain) || wrong "the session's services do not answer"
	[ -z "$failed" ] || wrong "failed in the session: $failed"
)

greeter() { pgrep -f sddm-greeter >/dev/null; }
desktop() { pgrep -u "$user" -x plasmashell >/dev/null; }

checks='identity accounts sudo installer_gone encryption no_secrets boot_files grub_settings packages welcome units'
[ -z "${neighbour_table:-}" ] || checks="$checks neighbour"
[ -z "${bios:-}" ] || checks="$checks grub_update"

# Logins that SDDM has refused since the start.
refusals() { journalctl -b -t sddm-helper --no-pager -o cat | grep -c 'pam_unix(sddm:auth): authentication failure'; }

# The login screen is there and nobody is logged in: the only place for the password.
login_screen() { greeter && ! desktop; }

give_up() {
	say "lost: $1"
	journalctl -b --no-pager | tail -n 200 | tell
	exit
}

installed() {
	say 'on: installed'
	wait_for 120 login_screen || give_up greeter
	sleep 3
	login_screen || give_up greeter
	say 'on: greeter'
	refused=0
	left=300
	until desktop; do
		[ "$left" -gt 0 ] || give_up desktop
		left=$((left - 1))
		sleep 1
		count=$(refusals)
		if [ "$count" -gt "$refused" ] && login_screen; then
			refused=$count
			say 'on: refused'
		fi
	done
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
	if [ -n "${neighbour_table:-}" ]; then
		off_grid | tell
		# Next time, and only then, GRUB starts the other system, as if it had been picked in the menu.
		grub-reboot "$(menu_entry)" 2>&1 | tell
	fi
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
