#!/bin/sh
# install-guest.sh
#
# What the install test runs inside the guest, as root: first in the live system, then in the
# installed one. install-test.sh hands it over through QEMU (fw_cfg), started by a systemd unit
# that comes the same way (SMBIOS credentials), so nothing of it is in the image or on the
# disk. The harness puts these lines above it:
#   user=...  password=...  passphrase=...   (the last two only for the installed system)
#   neighbour_...=...   if there is another system on the disk (install-neighbour.sh)
#
# It only looks (the installer is driven by keyboard from outside), but for the end: there it
# adds an account and logs in twice more. It answers on the second serial port, a line each:
#   on: WORD          reached, see live and installed below
#   lost: WORD        never reached; nothing follows but what it knows about it
#   again: live       the desktop is there, but it took more than one login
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

# How SDDM's log says that it logged in by itself.
login='pam_unix(sddm-autologin:session): session opened'

# What the login screen and the desktop said. SDDM's own lines come first: a user service of
# KDE's (drkonqi) that can't run there repeats itself until nothing else is left of the rest.
# After a second login, what matters is how the first one ended: the lines up to the second.
live_log() {
	journalctl -b --no-pager -u sddm | tail -n 60 | tell
	journalctl -b --no-pager | grep -v drkonqi-coredump-launcher |
		awk -v login="$login" 'index($0, login) && logins++ { exit } { print }' | tail -n 300 | tell
	# What the desktop's start says itself; each login begins the file again.
	tail -n 60 "$root"/home/*/.local/share/sddm/*.log 2>/dev/null | tell
}

live_logins() {
	journalctl -b --no-pager | grep -cF "$login"
}

# What the screen reader could read of the installer: roles and names, from the live session's
# accessibility bus. Ends with an error when the installer isn't on it.
installer_read() {
	# The live session is of the account Welcome opened for.
	for home in "$root"/home/*; do [ ! -f "$home/.config/vesper-welcomerc" ] || person=${home##*/}; done
	run=/run/user/$(id -u "${person:-}") || return 1
	runuser -u "$person" -- env XDG_RUNTIME_DIR="$run" DBUS_SESSION_BUS_ADDRESS="unix:path=$run/bus" \
		timeout 20 python3 -I -c '
import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi
def walk(thing, depth=0):
    if thing is None or depth > 12:
        return
    yield f"{thing.get_role_name()}: {thing.get_name()}"
    for at in range(thing.get_child_count()):
        yield from walk(thing.get_child_at_index(at), depth + 1)
desktop = Atspi.get_desktop(0)
for at in range(desktop.get_child_count()):
    program = desktop.get_child_at_index(at)
    if program and program.get_name().lower() == "calamares":
        seen = [line for line in walk(program) if not line.endswith(": ")]
        print("\n".join(seen))
        # Without the button to go on, its first page is not there yet.
        raise SystemExit(not any(line.startswith(("button: ", "push button: ")) and "Next" in line for line in seen))
raise SystemExit("the installer is not there")
' 2>&1
}

live() {
	say 'on: live'
	if ! wait_for 240 live_welcome; then
		say 'lost: welcome'
		live_log
		return
	fi
	if [ "$(live_logins)" -gt 1 ]; then
		say 'again: live'
		live_log
	fi
	say 'on: welcome'
	(if wait_for 600 runs orca; then say 'on: reader'; fi) &
	wait_for 600 runs calamares || return
	say 'on: calamares'
	wait_for 60 test -s "$calamares_log" || say 'lost: calamares-log'
	tail -n +1 -F "$calamares_log" 2>/dev/null >>"$root/dev/ttyS2" &
	if wait_for 30 installer_read >"$root/tmp/read-aloud"; then
		grep -v '^list item: ' "$root/tmp/read-aloud" | tell # A hundred languages are in lists.
		say 'on: read-aloud'
	else
		tail -n 5 "$root/tmp/read-aloud" | tell
		say 'lost: read-aloud'
	fi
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
		usr/lib/calamares/modules/vesper-diskname usr/lib/vesper/disk-unlock usr/lib/vesper/keep-screen-reader usr/lib/live/config/2000-vesper-session etc/live/config.conf.d/vesper.conf \
		etc/sddm.conf.d/vesper-live.conf \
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
	# The name in the question for the passphrase (vesper-diskname).
	[ "$source" = /dev/mapper/Vesper ] || wrong "the encrypted disk is called ${source#/dev/mapper/}, not Vesper"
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
check_boot_files() (
	[ "$(findmnt -nro FSTYPE /boot/efi)" = vfat ] || wrong 'the EFI partition is not mounted'
	# An update puts a kernel beside those that are there, and makes each initrd anew first.
	need=$(du -ckL "$root"/boot/vmlinuz-* "$root"/boot/initrd.img-* | awk 'END { print 2 * $1 }') && [ "$need" -gt 0 ] ||
		wrong 'cannot tell how big a kernel is'
	free=$(df -kP "$root/boot" | awk 'NR == 2 { print $4 }') && [ -n "$free" ] || wrong 'cannot tell how much room /boot has'
	[ "$free" -gt "$need" ] || wrong "/boot has $free KB free, and two more kernels need $need"
	efi=$root/boot/efi/EFI
	# FAT doesn't tell upper and lower case apart, and Linux may show either.
	folders=$(names "$efi") || wrong 'cannot read the EFI partition'
	[ "$(printf %s "$folders" | tr '[:upper:]' '[:lower:]')" = "boot ${neighbour_table:+microsoft }vesper " ] || wrong "in EFI: $folders"
	cmp -s "$efi/vesper/shimx64.efi" "$root/usr/lib/shim/shimx64.efi.signed" || wrong 'EFI/vesper has another shim'
	[ "$(iconv -f UTF-16LE -t UTF-8 "$efi/vesper/BOOTX64.CSV")" = 'shimx64.efi,vesper,,This is the boot entry for vesper' ] ||
		wrong 'a boot entry that is made again would not be called vesper'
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
	disk=$(lsblk -ndpo PKNAME "$(findmnt -nro SOURCE /boot)") && [ -n "$disk" ] || wrong 'cannot tell which disk this is'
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
	# Updates bring new parts through vesper-desktop, and nothing is left that apt would clear away.
	wanted=$(apt-mark showmanual 'vesper-*') || wrong 'cannot ask what is wanted for its own sake'
	[ "$wanted" = vesper-desktop ] || wrong "of Vesper's packages these are wanted for their own sake: $wanted"
	plan=$(apt-get -s autoremove) || wrong 'cannot ask what autoremove would do'
	nothing 'apt autoremove would take' "$plan" '^Remv '
	# The medium was a package source during the install.
	sources=$(read_all "$root/etc/apt/sources.list" "$root"/etc/apt/sources.list.d/*) || wrong 'cannot read the package sources'
	nothing 'still a package source' "$sources" '^[^#]*(file:|cdrom:|/run/live)'
	printf '%s\n' "$sources" | grep -qE '^deb .* trixie main contrib non-free-firmware$' || wrong 'no Debian in sources.list'
)

# Welcome opens at an account's first login, and only then.
welcome_seen() { grep -qsx Shown=1 "$root/home/$user/.config/vesper-welcomerc"; }

# Its window has drawn a frame, and it knows whether somebody picked a time zone.
check_welcome() (
	wait_for 60 welcome_seen || wrong 'Welcome did not open'
	open=$(pgrep -u "$user" -af /usr/share/vesper/welcome/Main.qml) || wrong 'Welcome is not open any more'
	zone=$(readlink "$root/etc/localtime") || wrong 'cannot read the time zone'
	case $zone in */Atlantic/St_Helena) unset=yes ;; *) unset= ;; esac
	case $open in *' --zone-unset'*) told=yes ;; *) told= ;; esac
	[ "$unset" = "$told" ] || wrong "the time zone is $zone, and Welcome runs as: $open"
)

# log_in_as NAME: end the sessions, and let SDDM open one for NAME without a password.
session_of() { pgrep -u "$1" -x plasmashell >/dev/null; }
no_session() { ! desktop; }
log_in_as() {
	mkdir -p "$root/etc/sddm.conf.d" || return 1
	printf '[Autologin]\nUser=%s\nSession=plasma\n' "$1" >"$root/etc/sddm.conf.d/zz-install-test.conf" || return 1
	! desktop || loginctl terminate-user "$user" || return 1
	wait_for 60 no_session && systemctl restart sddm && wait_for 120 session_of "$1"
}
# no_login WHY: with the journal, for the boot report came before.
no_login() {
	journalctl -b --no-pager | tail -n 200
	wrong "$1"
}

# What Plasma starts at login runs as a unit of the session. This one has ended.
welcome_ran() {
	ended=$(as_user systemctl --user show -P ExecMainExitTimestampMonotonic 'app-org.vesper.welcome.qml@autostart.service') &&
		[ "${ended:-0}" -gt 0 ]
}

# These two come last: they end the session that the others look at.
check_welcome_once() (
	log_in_as "$user" || no_login 'cannot log in a second time'
	wait_for 90 welcome_ran
	ran=$?
	pgrep -f /usr/share/vesper/welcome/Main.qml >/dev/null
	case $? in
	1) ;;
	0) wrong 'Welcome opened again' ;;
	*) wrong 'cannot tell whether Welcome is open' ;;
	esac
	[ "$ran" = 0 ] || wrong 'nothing started it, so this proves nothing'
)

check_welcome_other() (
	useradd -m -s /bin/bash other || wrong 'cannot add an account'
	log_in_as other || no_login 'the new account cannot log in'
	user=other
	check_welcome
)

# $reader is "on" when it was on while the system was installed. It is then on now, at the first
# login; and otherwise nothing of it is there.
check_screen_reader() (
	# It may start a little later than the desktop.
	[ "${reader:-}" != on ] || wait_for "${READER_WAIT:-30}" pgrep -u "$user" -x orca >/dev/null
	pgrep -u "$user" -x orca >/dev/null
	running=$?
	[ "$running" -le 1 ] || wrong 'cannot tell whether the screen reader runs'
	saved=$(read_all "$root/home/$user/.config/kaccessrc") || wrong 'cannot read its setting'
	if [ "${reader:-}" = on ]; then
		[ "$running" = 0 ] || wrong 'it was on during the installation and is off now'
		owner=$(stat -c %U "$root/home/$user/.config" "$root/home/$user/.config/kaccessrc" | sort -u)
		[ "$owner" = "$user" ] || wrong "its setting belongs to $owner"
	else
		[ "$running" = 1 ] || wrong 'it is on, and nobody turned it on'
		nothing 'it is set to start' "$saved" '^Enabled=true$'
	fi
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

checks='identity accounts sudo installer_gone encryption no_secrets boot_files packages welcome screen_reader units'
logins='welcome_once welcome_other'
[ -z "${neighbour_table:-}" ] || checks="$checks neighbour"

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
	sleep 20 # Welcome has opened, and the session's services have started or failed.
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
	# The boot report (firewall, AppArmor, what listens, the build ID) takes two minutes more, and
	# is of the first session.
	wait_for 300 sh -c '! systemctl -q is-active vesper-boot-profile.service'
	for name in $logins; do check "$name"; done
	say 'on: end'
	systemctl poweroff
}

# Tests define GUEST_ROOT and call the functions themselves.
if [ -z "$root" ]; then
	stty -F "$status" raw -echo
	stty -F /dev/ttyS2 raw -echo
	if grep -q 'boot=live' /proc/cmdline; then live; else installed; fi
fi
