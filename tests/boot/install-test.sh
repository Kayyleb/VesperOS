#!/bin/sh
# install-test.sh
#
# Install Vesper as a person would, and start it from the disk.
# Usage: tests/boot/install-test.sh [--beside|--replace] ISO OUTDIR
#
# 1. The ISO starts in QEMU (UEFI) with an empty disk and no network. "Install Vesper" in
#    Welcome is pressed, and the installer is driven by keyboard through all its pages: Erase
#    disk, with the encryption it offers by itself. Calamares' own log, which the guest passes on while it is
#    written, says after each page whether it took what was typed, so nothing goes on blindly:
#    a lost key is typed again. Before "Install" the plan in that log must be the one that
#    was asked for. At the end "Done" restarts the machine, which ends QEMU.
# 2. The same disk and firmware settings start without the ISO. The firmware must start
#    Vesper's own entry (\EFI\vesper\shimx64.efi: the firmware and GRUB show what they do on
#    the first serial port). GRUB asks nothing. Linux asks for the passphrase on a screen of
#    plain text, which is all that can be seen of it from outside: its lines are counted. Two
#    wrong ones are typed and then the right one, and nothing asks for it again. Then the
#    login screen, the password, and the desktop.
# 3. On the installed system install-guest.sh checks what is there and what must not be, and
#    boot-profile writes the report that check-privacy.sh and check-build-id.sh read
#    (OUTDIR/installed-profile.txt).
#
# 4. The firmware forgets its settings, as after a reset. It must start Vesper by itself, up to
#    the question for the passphrase, and make the entry again under the name "vesper": the
#    machine starts once more, and the firmware says which entry that is.
#
# With --beside there is another system on the disk, laid out as Windows does it
# (install-neighbour.sh), and "Install alongside" is chosen: C: and its new size are chosen
# with the keyboard, and both must still be there after "Back". install-guest.sh also checks that
# nothing of the other system has changed. Then, instead of 4, the machine starts twice more: the other system from
# Vesper's boot menu, and once more after the firmware has forgotten its settings, as after a
# reset, when it must find the other system by itself. Each time that system shows a letter
# from C: and the checksum of a file there.
#
# With --replace that disk also has an old Linux, and "Replace a partition" is chosen: that
# partition is picked, and Vesper takes its place. C: must keep its size. The rest is the same.
#
# Name, password and passphrase are made up for each run, and typed from a file that is
# deleted at the end. OUTDIR is public in CI, and so is the log. So while it runs this prints
# only its own words, no picture is taken while a password could be seen, and OUTDIR is filled
# at the very end (publish.py), with what the guest and the installer said, once neither
# secret is in any of it. The password is typed only at the login screen, and a second time
# only after SDDM has refused it.
#
# Not tried here: real firmware, Secure Boot, BIOS, other languages and keyboards, a network
# during the install, an encrypted partition replaced, one of the old system kept for /home, its
# folder on the EFI partition and its entry in the firmware, real Windows (BitLocker, a disk it has not let go
# of), more than one kernel. It needs /dev/kvm: without it an install takes hours.
#
# OUTDIR: a screenshot of every page and every 30 s (NN-name.png), timings.txt,
# live-status.txt and installed-status.txt (the guest's answers), calamares.txt,
# live-serial.txt and installed-serial.txt, installed-profile.txt; reason.txt if it failed.
#
# Tests set OVMF_DIR, INSTALL_TEST_HMP (what sends the keys), INSTALL_TEST_NEIGHBOUR (what makes
# the disk with the other system) and INSTALL_TEST_KVM.
#
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
set -u

here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
hmp=${INSTALL_TEST_HMP:-$here/hmp.py}
neighbour=${INSTALL_TEST_NEIGHBOUR:-$here/install-neighbour.sh}
kvm=${INSTALL_TEST_KVM:-/dev/kvm}
beside= # another system is on the disk and stays there
replace= # and Vesper takes the place of a third one
choice='Config::Erase "erase"'
# What install-guest.sh must have checked on the installed system. Its own list says what it
# does; this one says what counts, so that neither can lose a check alone.
required='identity accounts sudo installer_gone encryption no_secrets boot_files packages welcome screen_reader units welcome_once welcome_other'
reason='unexpected error'
pid=
tmp=
out=
shots=0
phase=setup
started=0
shot_due=0
from=0
private=

now() { date +%s; }
since() { echo $(($(now) - started)); }
# note, warn and fail are shown at once, so nothing the guest said may be in them. That goes
# in fail's second argument, which is kept and shown only once it has been looked through.
note() {
	echo "install-test: $*" >&2
	[ -z "$tmp" ] || echo "$*" >>"$tmp/public/timings.txt"
}
warn() { echo "::warning::install test: $1"; }
fail() {
	reason=$1
	[ -z "${2:-}" ] || printf '%s\n' "$2" >"$tmp/public/reason.txt"
	exit 1
}

alive() { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }

finish() {
	code=$?
	trap - 0
	trap '' HUP INT TERM
	if alive; then
		[ "$code" -eq 0 ] || (shot failure) || :
		stop_machine
	fi
	note "result: $reason"
	if [ -n "$tmp" ]; then
		cd "$tmp" || exit 1
		for file in *.raw; do
			[ ! -f "$file" ] || plain <"$file" >"public/${file%.raw}.txt"
		done
		if ! python3 -I "$here/publish.py" secrets public "$out"; then
			echo 'install-test: failed: what the run left could not be published as it is' >&2
			code=1
		fi
		if [ -f "$out/reason.txt" ]; then sed 's/^/| /' "$out/reason.txt" >&2; fi
		cd /
		rm -rf "${tmp:?}"
	fi
	exit "$code"
}
trap finish 0
trap 'fail interrupted' HUP INT TERM

# ---- keys and screenshots ----
# monitor REQUEST: see hmp.py. Not at the end of a pipe: there, fail would not end the test.
monitor() {
	alive || fail "QEMU ended by itself ($phase; see $phase-qemu.txt)"
	python3 -I "$hmp" "$tmp/$phase.sock" "$pid" <<END || fail 'the monitor did not take a key or a command'
$1
END
}
keys() { monitor "keys $*"; }
words() { monitor "text $*"; }
# secret NAME [start|last]: type the password or passphrase from the file only this script
# reads: all of it, all but its last letter, or that one.
secret() {
	letters=$(sed -n "s/^$1=//p" "$tmp/typed")
	case ${2:-} in
	start) letters=${letters%?} ;;
	last) letters=${letters#"${letters%?}"} ;;
	esac
	monitor "text $letters"
}

# No picture while $private is set: a password could be in it. One that fails is no reason to
# stop: the machine may just have turned itself off, and the next key would tell.
shot() {
	shot_due=$(($(now) + 30))
	[ -z "$private" ] || return 0
	shots=$((shots + 1))
	# A plain name: the monitor would need quotes for others.
	if echo 'do screendump frame.png -f png' | python3 -I "$hmp" "$tmp/$phase.sock" "$pid" 2>/dev/null; then
		mv "$tmp/frame.png" "$tmp/public/$(printf '%02d-%s.png' "$shots" "$1")" 2>/dev/null && return 0
	fi
	warn "no screenshot $shots ($1)"
}

# ---- waiting ----
# The guest's serial ports, each a file: live-status and so on. mark NAME: only what comes
# after this counts for has and await.
mark() { from=$(wc -c <"$tmp/$1.raw"); }
has() { tail -c "+$((from + 1))" "$tmp/$1.raw" | plain | grep -aEq -- "$2"; }
# The firmware and GRUB write to every port, and their last codes for colors and the cursor
# stand before the guest's first word, on the same line.
escape=$(printf '\033')
plain() { tr -d '\r' 2>/dev/null | LC_ALL=C sed "s/$escape\[[0-9;?=]*[A-Za-z]//g" 2>/dev/null; } # grep -q may stop reading

# await SECONDS NAME PATTERN: wait for it. Stops at once if the installer or the guest gives up.
await() {
	end=$(($(now) + $1))
	until has "$2" "$3"; do
		if ! alive; then
			! has "$2" "$3" || return 0 # its last words
			fail "QEMU ended by itself ($phase; see $phase-qemu.txt)"
		fi
		if [ "$phase" = live ] && grep -aq 'ERROR: Installation failed' "$tmp/calamares.raw"; then
			sleep 10 # The guest sends the journal.
			fail 'the installer failed' "$(plain <"$tmp/calamares.raw" | grep -a -A 6 'ERROR: Installation failed')"
		fi
		if plain <"$tmp/$phase-status.raw" | grep -aq '^lost: '; then
			sleep 5
			fail "the guest waited in vain ($phase-status.txt)" "$(plain <"$tmp/$phase-status.raw" | grep -a '^lost: ')"
		fi
		[ "$(now)" -lt "$end" ] || return 1
		[ "$(now)" -lt "$shot_due" ] || shot wait
		sleep 1
	done
}
need() { await "$1" "$2" "$3" || fail "$4"; }

# ---- the text console ----
# How many lines of text the screen shows; 0 if it shows anything else.
text_lines() {
	echo 'do screendump lines.png -f png' | python3 -I "$hmp" "$tmp/$phase.sock" "$pid" 2>/dev/null &&
		python3 -I "$here/frame_color.py" --lines "$tmp/lines.png" 2>/dev/null || echo 0
}
# settled SECONDS: until the screen has shown the same lines of text for a while, which is
# when it waits for an answer. Sets $lines. Fails at once if the system has started.
settled() {
	end=$(($(now) + $1))
	lines=0
	same=0
	while [ "$same" -lt 4 ]; do
		alive || fail "QEMU ended by itself ($phase; see $phase-qemu.txt)"
		[ "$(now)" -lt "$end" ] || return 1
		! has "$phase-status" '^on: ' || return 1
		sleep 1
		seen=$(text_lines)
		if [ "$seen" -gt 0 ] && [ "$seen" = "$lines" ]; then same=$((same + 1)); else same=0; fi
		lines=$seen
	done
}
# more_lines SECONDS: until there are more than $before, or the system has started.
more_lines() {
	end=$(($(now) + $1))
	until [ "$(text_lines)" -gt "$before" ] || has "$phase-status" '^on: '; do
		alive || fail "QEMU ended by itself ($phase; see $phase-qemu.txt)"
		[ "$(now)" -lt "$end" ] || return 1
		sleep 1
	done
}

# ---- the machine ----
# start_machine PHASE THIRD [QEMU OPTIONS]: with the disk, the firmware's settings and three
# serial ports: the firmware's, PHASE-status and THIRD.
start_machine() {
	phase=$1
	third=$2
	shift 2
	for port in "$phase-serial" "$phase-status" "$third"; do : >"$tmp/$port.raw"; done
	cat "$tmp/guest-values" "$here/install-guest.sh" >"$tmp/guest.sh" || fail 'cannot prepare install-guest.sh'
	# SMBIOS holds little, so the unit there only runs the script from fw_cfg.
	unit=$(python3 -I -c 'import base64, sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())' <<'UNIT'
[Unit]
Description=Install test
After=multi-user.target
[Service]
ExecStart=/bin/sh -c 'modprobe -q qemu_fw_cfg; exec /bin/sh /sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.install-test/raw'
UNIT
	) || fail 'cannot prepare the unit'
	wants=$(printf '[Unit]\nWants=vesper-install-test.service\n' |
		python3 -I -c 'import base64, sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')
	started=$(now)
	shot_due=$((started + 30))
	from=0
	qemu-system-x86_64 "$@" -enable-kvm -cpu host -machine q35 -m 4096 -smp 4 \
		-drive "if=pflash,format=raw,readonly=on,file=$firmware" \
		-drive if=pflash,format=raw,file=vars.fd \
		-drive file=disk.qcow2,format=qcow2,if=virtio,cache=unsafe,discard=unmap \
		-vga none -device virtio-vga,xres=1280,yres=800 -device virtio-keyboard-pci \
		-display none -no-reboot \
		-monitor "unix:$phase.sock,server=on,wait=off" \
		-serial "file:$phase-serial.raw" -serial "file:$phase-status.raw" -serial "file:$third.raw" \
		-fw_cfg name=opt/org.vesper.install-test,file=guest.sh \
		-smbios "type=11,value=io.systemd.credential.binary:systemd.extra-unit.vesper-install-test.service=$unit" \
		-smbios "type=11,value=io.systemd.credential.binary:systemd.unit-dropin.multi-user.target~install-test=$wants" \
		</dev/null >/dev/null 2>"$tmp/public/$phase-qemu.txt" &
	pid=$!
}

stop_machine() {
	kill -KILL "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	pid=
}

# await_end SECONDS [KEY]: until the machine turns itself off, or restarts, which ends QEMU
# too. KEY is pressed every 10 s meanwhile.
await_end() {
	end=$(($(now) + $1))
	press=$(($(now) + 10))
	while alive; do
		[ "$(now)" -lt "$end" ] || return 1
		if [ -n "${2:-}" ] && [ "$(now)" -ge "$press" ]; then
			(keys "$2") 2>/dev/null || : # It may just have ended.
			press=$(($(now) + 10))
		fi
		sleep 1
	done
	wait "$pid" || fail "QEMU ended with an error ($phase; see $phase-qemu.txt)"
	pid=
}

# ---- the installer's pages ----
# next_page NAME PATTERN: Alt+N until Calamares logs what it does when that page opens.
next_page() {
	mark calamares
	for try in 1 2 3; do
		keys alt-n
		if await 10 calamares "$2"; then
			sleep 2
			shot "$1"
			return
		fi
	done
	fail "the installer did not go on to its page \"$1\""
}

# pick_partition: the old Linux with the mouse, in the right half of the bar "Current", or C: and
# its new size with the keyboard. The bar's height depends on fonts, so a click that meets nothing
# is tried a little higher or lower. Below it are the partitions' names, which take clicks too:
# only the right one will do.
pick_partition() {
	if [ -n "$replace" ]; then
		for height in 510 520 500 530 490; do
			mark calamares
			monitor "click 950 $height"
			if await 5 calamares 'doReplacePartition for device +"[^"]*"'; then
				has calamares 'doReplacePartition for device +"/dev/vda5"' || fail 'the click picked another partition than the old Linux'
				return
			fi
		done
		shot not-picked
		fail 'no click picked the partition to replace'
	fi
	# Tab goes from the choices to the bar, and C: is the first there that can be shrunk. The arrow
	# does nothing on the choices, if Tab was lost.
	for try in 1 2 3 none; do
		if [ "$try" = none ]; then
			shot not-picked
			fail 'the keyboard did not pick the partition to shrink'
		fi
		mark calamares
		[ "$try" = 1 ] || keys alt-v tab
		keys tab right
		! await 5 calamares 'Partition selected for Alongside' || break
	done
	await 5 calamares 'itemToResize: +"/dev/vda3"' || fail 'the keyboard picked another partition than C:'
	# The bar with the size comes next. 10 GiB less than half is a size that nobody suggested. A
	# second Page Down would take 10 more, so it only comes when the first one is surely lost.
	for try in 1 2 3; do
		mark calamares
		[ "$try" = 1 ] || keys alt-v tab tab
		keys tab pgdn
		if await 30 calamares 'The keyboard chose [0-9]+ bytes'; then
			size=$(tail -c "+$((from + 1))" "$tmp/calamares.raw" | plain |
				LC_ALL=C sed -n 's/.*The keyboard chose \([0-9][0-9]*\) bytes.*/\1/p' | tail -n 1)
			return
		fi
	done
	shot no-size
	fail 'the keyboard did not choose the size'
}

# The plan is made when the page is left.
planned_size() {
	await 5 calamares "Install alongside leaves $size bytes for +\"/dev/vda3\"" ||
		fail "C: does not get the size that was chosen, $size bytes ($1)"
}

# From the Users page back to the partitions: the one to shrink is still chosen (#152). Reading the
# disk again takes a while, and a second Alt+B after that would go back one page more.
back_to_partitions() {
	for try in 1 2 3; do
		mark calamares
		keys alt-b
		if await 30 calamares 'itemToResize: +"/dev/vda3"'; then
			sleep 3
			return
		fi
	done
	shot forgotten-partition
	fail 'after "Back" the partition to shrink is not chosen any more'
}

# What to do with the disk, and the passphrase. Alt+V goes to the list of disks, and Tab from
# there to the first choice: "Erase disk", or "Install alongside" if there is something to
# shrink. "Replace a partition" is one further down. The log says which it was, and only the
# right one will do. How far Tab has to go from there differs, so on with Alt+C: "Cancel" and
# "Encrypt system" share it, and it goes from one to the other without pressing either, Cancel
# first. "Encrypt system" must be ticked already: only then are there fields for a passphrase
# behind it.
partitions() {
	mark calamares
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail "the installer did not take the choice $choice"
		# While nothing is chosen Alt+N does nothing on this page. So if the first one was
		# lost, on the page before, the next one makes up for it. Escape closes the list that
		# the space bar has opened there; it does nothing else.
		keys esc alt-n
		sleep 3
		shot partitions
		keys alt-v tab spc ${replace:+down}
		! await 10 calamares "InstallChoice $choice" || break
	done
	sleep 2
	[ -z "$beside" ] || pick_partition
	for try in 1 2 3 none; do
		# Calamares 3.3.14 showed a dialog after each partition picked to be replaced, which could
		# take the keyboard away for good. Ours doesn't (#260), so nothing here gives it back.
		[ "$try" != none ] || fail '"Encrypt system" is not ticked from the start, or the installer gets no keys'
		mark calamares
		keys alt-c alt-c
		sleep 1
		keys tab x backspace
		! await 5 calamares 'No passphrase provided' || break
		shot not-encrypted
		keys esc alt-v tab # Close what Cancel may have asked, and go back to the first choice.
	done
	if [ -n "$beside" ] && [ -z "$replace" ]; then
		passphrase_beside
		return
	fi
	same='InstallChoice Config::Erase "erase"'
	[ -z "$replace" ] || same='doReplacePartition for device +"[^"]*"'
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail 'the installer did not take the passphrase'
		mark calamares
		secret passphrase
		keys tab
		# Calamares plans the disk again as soon as the two are the same, and is deaf for a
		# moment then. If that is before the last letter, the first one lacks it.
		secret passphrase start
		if ! await 3 calamares "$same"; then secret passphrase last; else mark calamares; fi
		! await 10 calamares "$same" || break
		shot passphrases-differ
		keys ctrl-a backspace shift-tab ctrl-a backspace
	done
	sleep 2
	shot encrypted
}

# With "Install alongside" the log says nothing when the two are the same, so Alt+N has to show
# it. If they are not, it types an "n" into the field, which is emptied then. But the page may
# also only be slow, and then a second try types into the next one, where all can read it:
# no pictures from there until users has put that right. It goes back a page if need be.
passphrase_beside() {
	mark calamares
	for try in 1 2 3; do
		secret passphrase
		keys tab
		secret passphrase
		sleep 2
		shot encrypted
		keys alt-n
		if await 30 calamares 'No password supplied'; then
			planned_size 'first time'
			sleep 2
			back_to_partitions
			for again in 1 2 none; do
				[ "$again" != none ] || fail 'the installer did not go on after "Back"'
				mark calamares
				keys alt-n
				! await 30 calamares 'No password supplied' || break
			done
			planned_size 'after "Back"'
			sleep 2
			shot users
			return
		fi
		private=yes
		keys ctrl-a backspace shift-tab ctrl-a backspace
	done
	fail 'the installer did not take the passphrase'
}

# The name fills in the account's; type that one ourselves. The computer's name stays as
# suggested. Next stays grey until both passwords are the same and good enough. A lost Tab
# leaves everything after it in the wrong field, so a second try goes back a page and comes
# again: then the first field has the focus.
users() {
	for try in 1 2 3; do
		if [ "$try" -gt 1 ]; then
			note "live: the Users page needs try $try"
			mark calamares
			keys alt-b
			[ -z "$beside" ] || [ -n "$replace" ] || await 30 calamares 'itemToResize: +"/dev/vda3"' || :
			sleep 3
			keys alt-n
			sleep 3
		fi
		keys ctrl-a
		words Install Test
		keys tab ctrl-a
		words "$user"
		keys tab
		if [ "$try" -gt 1 ]; then
			keys ctrl-a
			words vesper
		fi
		private=yes
		keys tab ctrl-a
		secret password
		keys tab ctrl-a
		secret password
		sleep 1
		mark calamares
		keys alt-n
		if await 10 calamares 'Summary for Partition'; then
			private=
			sleep 3
			shot summary
			return
		fi
	done
	fail 'the installer did not take the account'
}

# The plan Calamares logged for its Summary page: this disk and no other, a new EFI partition
# (or the one that is there, as it is), an unencrypted /boot, and everything else encrypted the
# way GRUB can't open. Of the other system nothing is formatted or mounted. An old Linux isn't in
# the plan any more: the two new ones have its place.
check_plan() {
	planned=$(plain <"$tmp/calamares.raw" | python3 -I -c '
import re, sys
text = sys.stdin.read().rpartition("Building partition information map")[2]
disks = re.findall(r"partitions on \"(.*?)\"", text)
found = []
for block in text.split("mapping for ")[1:]:
    row = [re.match(r"\"(.*?)\" ", block)[1]]  # empty for a new one
    for name in "mountPoint:", "fs:", "fsName", "claimed":
        match = re.search(r"^ +" + name + r" : +\"(.*?)\"", block, re.M)
        row.append(match[1] if match else None)
    if row[2] != "unknown":
        found.append(row)
want = [["", "/boot", "ext4", "ext4", "true"], ["", "/", "ext4", "luks2", "true"]]
if sys.argv[1:]:
    want = [["/dev/vda1", "/boot/efi", "fat32", "fat32", "false"], ["/dev/vda3", "", "ntfs", "ntfs", "false"],
            *want, ["/dev/vda4", "", "ntfs", "ntfs", "false"]]
else:
    want = [["", "/boot/efi", "fat32", "fat32", "true"], *want]
if disks != ["/dev/vda"] or found != want:
    print(f"the installer plans {found} on {disks}")
' ${beside:+beside} 2>&1)
	[ -z "$planned" ] || fail 'the plan on the Summary page is not the one asked for (calamares.txt)' "$planned"
}

# neighbour_starts PHASE: the machine starts, and the other system says what it should.
neighbour_starts() {
	start_machine "$1" "$1-third" -nic none
	await_end 120 || fail "the other system did not start and turn off ($1)"
	while IFS= read -r line; do
		plain <"$1-serial.raw" | grep -aqF -- "$line" || fail "the other system can't read its files as they were ($1-serial.txt)"
	done <says
	note "$1: the other system started, and C: is as it was"
}

# ---- the run ----
case ${1:-} in
--beside) beside=yes choice='Config::Alongside "alongside"' ;;
--replace) beside=yes replace=yes choice='Config::Replace "replace"' ;;
esac
if [ -n "$beside" ]; then
	required="$required neighbour"
	shift
fi
if [ $# != 2 ] || [ ! -f "$1" ] || [ -z "$2" ]; then fail 'usage: install-test.sh [--beside|--replace] ISO OUTDIR'; fi
for tool in qemu-system-x86_64 qemu-img python3; do
	command -v "$tool" >/dev/null || fail "$tool is missing"
done
iso=$(CDPATH='' cd "$(dirname "$1")" && pwd)/$(basename "$1")
[ -r "$kvm" ] && [ -w "$kvm" ] || fail 'no /dev/kvm: this test is not made for software emulation'
mkdir -p "$2" && out=$(CDPATH='' cd "$2" && pwd) || fail 'cannot create OUTDIR'
[ -z "$(ls -A "$out")" ] || fail 'OUTDIR is not empty'
firmware=
for suffix in _4M ''; do
	code=${OVMF_DIR:-/usr/share/OVMF}/OVMF_CODE$suffix.fd
	vars=${OVMF_DIR:-/usr/share/OVMF}/OVMF_VARS$suffix.fd
	if [ -r "$code" ] && [ -r "$vars" ]; then
		firmware=$code
		break
	fi
done
[ -n "$firmware" ] || fail 'no UEFI firmware (package ovmf)'
tmp=$(mktemp -d) && chmod 700 "$tmp" && cd "$tmp" && mkdir public || fail 'no temporary directory'
cp "$vars" vars.fd && chmod u+w vars.fd && ln -s "$iso" live.iso || fail 'cannot prepare the machine'
: >guest-neighbour
if [ -n "$beside" ]; then
	sh "$neighbour" ${replace:+--old} disk.img guest-neighbour says && [ -s guest-neighbour ] && [ "$(wc -l <says)" -eq 2 ] &&
		qemu-img convert -O qcow2 disk.img disk.qcow2 && rm disk.img || fail 'cannot make the disk with another system on it'
else
	qemu-img create -q -f qcow2 disk.qcow2 40G || fail 'cannot prepare the machine'
fi
# None that look alike, and enough of them for the installer's password check. That also
# refuses what it finds "too systematic": five or so letters next to their neighbours in the
# alphabet, which one random word in a thousand has.
user=t$(python3 -I -c 'import secrets; print("".join(secrets.choice("abcdefghkmnprstu") for _ in range(6)))')
python3 -I -c '
import secrets
for name in "passphrase", "password":
    word = ""
    while len(word) < 16:
        char = secrets.choice("abcdefghkmnprstuvwxyz23456789")
        if not word or abs(ord(char) - ord(word[-1])) > 1:
            word += char
    print(name + "=" + word)
' >typed && sed 's/^[a-z]*=//' typed >secrets && [ "$(wc -l <secrets)" -eq 2 ] || fail 'cannot make up a password'

echo "user=$user" >guest-values
# shellcheck disable=SC2086  # the options for the mouse are several words
# asks_again WORD: types a wrong passphrase, which shows that the text on the screen is the question
# for it. Then the screen has three more lines: two about it, and the question again. With fewer
# the keys were lost, or nobody was asking.
asks_again() {
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail "it does not ask again after a wrong passphrase ($phase)"
		before=$lines
		words "wrong $1"
		keys ret
		if more_lines 30 && settled 30 && [ $((lines - before)) -ge 3 ]; then return; fi
		settled 30 || fail "it stopped asking after a wrong passphrase ($phase)"
	done
}

start_machine live calamares -cdrom live.iso -nic none \
	${beside:+-device virtio-tablet-pci -qmp unix:live.qmp,server=on,wait=off}
need 300 live-status '^on: welcome$' 'the live session did not come up with Welcome'
note "live: Welcome open after $(since) s"
# Not a failure: the live system is made to log in again. But the first session shouldn't end.
! has live-status '^again: live$' ||
	note "live: the first session ended by itself, and a second one began (#253; see live-status.txt)"
sleep 3
shot live
# One of the two installations is made with the screen reader on (keep-screen-reader). Pressed
# again only if nothing came of it: a second time turns it off.
if [ -n "$beside" ]; then
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail 'Meta+Alt+S does not turn the screen reader on'
		keys meta_l-alt-s
		! await 40 live-status '^on: reader$' || break
	done
	echo reader=on >>guest-values
fi
for try in 1 2 3 none; do
	[ "$try" != none ] || fail '"Install Vesper" in Welcome did not start the installer'
	keys tab ret
	! await 40 live-status '^on: calamares$' || break
	shot not-opened
	keys alt-right alt-left # Welcome's first page again, with the focus at its top.
done
need 90 calamares 'All requirements have been checked' 'the installer did not get ready'
sleep 5
shot installer
# It runs as root, away from the live session the screen reader is in (vesper-install).
need 120 live-status '^on: read-aloud$' 'the screen reader cannot read the installer (live-status.txt)'
next_page location 'LocaleConfiguration::fromLanguageAndLocation'
next_page keyboard 'guessLocaleKeyboardLayout'
partitions
{ [ -n "$beside" ] && [ -z "$replace" ]; } || next_page users 'No password supplied'
users
check_plan
note "live: ready to install after $(since) s"

mark calamares
for try in 1 2 3 none; do
	[ "$try" != none ] || fail '"Install" did nothing'
	keys alt-i
	! await 20 calamares 'Starting job' || break
done
begun=$(since)
need 1500 calamares 'completion: *"?succeeded' 'the installer did not finish within 25 minutes'
note "live: installed in $(($(since) - begun)) s"
sleep 3
shot installed
# "Restart now" is ticked, and Done restarts. The live system may ask to remove the medium
# and press Enter.
keys alt-d
await_end 180 ret || fail 'the machine did not restart after the installer'
note "live: restarted after $(since) s"

cat typed guest-neighbour >>guest-values
# A network that leads nowhere, so that what listens once there is one does it here.
start_machine installed installed-profile -fw_cfg name=opt/org.vesper.boot-profile,string=1 \
	-nic user,model=virtio-net-pci,restrict=on \
	-smbios type=11,value=io.systemd.credential:vesper.boot-profile=1
own_entry='BdsDxe: starting Boot[0-9A-F]+ "vesper" from HD\(1,GPT.*\\EFI\\vesper\\shimx64\.efi'
need 90 installed-serial "$own_entry" \
	"the firmware did not start Vesper's own entry (installed-serial.txt)"
settled 120 || fail 'the installed system did not ask for the passphrase'
note "installed: asks for the passphrase after $(since) s"
shot passphrase
asks_again one
asks_again two
shot passphrase-refused
# No pictures from here to the login screen: a console nobody reads from shows what is typed.
private=yes
# Once only: typed again it could land in a system that is starting, or at its login screen.
before=$lines
asked_at=$(now)
secret passphrase
keys ret
# A lost Enter looks the same as a slow disk, and a slow disk must not pass.
more_lines 20 || fail 'the disk was not open 20 s after the right passphrase'
note "installed: the disk was open $(($(now) - asked_at)) s after the passphrase"
need 180 installed-status '^on: installed$' \
	'the installed system did not start after the passphrase; was it refused, or does it ask again?'
from=0
! has installed-serial 'Enter passphrase for' || fail 'GRUB asked for the passphrase too'
note "installed: started after $(since) s"
need 150 installed-status '^on: greeter$' 'no login screen'
note "installed: login screen after $(since) s"
sleep 3
private=
shot login
# The guest says when SDDM refuses a login, and only then is the password typed again. If it
# says nothing, Enter may have been lost: that is safe to press again anywhere.
logged_in=$(($(now) + 300))
tries=0
while :; do
	tries=$((tries + 1))
	[ "$tries" -le 3 ] || fail 'the login screen refused the password three times'
	private=yes
	secret password
	mark installed-status
	while :; do
		keys ret
		! await 40 installed-status '^on: (desktop|refused)$' || break
		[ "$(now)" -lt "$logged_in" ] || fail 'no desktop within 5 minutes of the password'
	done
	! has installed-status '^on: desktop$' || break
	warn 'the login screen refused the password; typing it once more'
	sleep 3
	keys ctrl-a backspace
done
from=0
private=
note "installed: desktop after $(since) s"
sleep 15
shot desktop
need 1100 installed-status '^on: end$' 'the checks on the installed system did not finish'
await_end 120 || fail 'the installed system did not turn off'
note "installed: off after $(since) s"

# Each check that counts, exactly once, on the installed system's own port; nothing else there
# may have failed either.
answers=$(plain <installed-status.raw | grep -aE '^(ok|bad)(:|$)')
for name in $required; do
	[ "$(printf '%s\n' "$answers" | grep -cE "^(ok|bad): $name(:|\$)")" -eq 1 ] || fail "the check \"$name\" did not answer exactly once" "$answers"
	if printf '%s\n' "$answers" | grep -qx "ok: $name"; then note "installed: $name is right"; fi
done
[ "$(printf '%s\n' "$answers" | grep -c .)" -eq "$(echo "$required" | wc -w)" ] || fail 'a check answered that is not on the list' "$answers"
bad=$(printf '%s\n' "$answers" | grep '^bad')
[ -z "$bad" ] || fail 'the installed system is not as it should be (installed-status.txt)' "$bad"
if [ -n "$beside" ]; then
	from=0
	! has installed-status '^[|] not aligned: ' || fail 'a partition does not start on a whole MiB (installed-status.txt)'
	neighbour_starts menu
	# Vesper's entry and no other: after one that fails the firmware tries the next, which would do without the menu.
	starts=$(plain <menu-serial.raw | grep -a 'BdsDxe: starting ')
	[ "$(printf '%s\n' "$starts" | grep -c .)" -eq 1 ] && printf '%s\n' "$starts" | grep -Eq 'starting Boot[0-9A-F]+ "vesper"' ||
		fail "the other system did not start from Vesper's menu"
	cp "$vars" vars.fd || fail 'cannot reset the firmware'
	neighbour_starts forgotten
	! plain <forgotten-serial.raw | grep -aEq 'BdsDxe: starting Boot[0-9A-F]+ "vesper"' || fail 'the firmware has not forgotten Vesper'
else
	from=0
	cp "$vars" vars.fd || fail 'cannot reset the firmware'
	start_machine forgotten forgotten-third -nic none
	settled 120 || fail 'Vesper did not start after the firmware forgot its settings'
	shot forgotten
	asks_again three
	! has forgotten-serial 'BdsDxe: starting Boot[0-9A-F]+ "vesper"' || fail 'the firmware has not forgotten Vesper'
	stop_machine
	start_machine restored restored-third -nic none
	need 90 restored-serial "$own_entry" 'the boot entry that was made again is not called vesper, or was not made (restored-serial.txt)'
	stop_machine
	note 'restored: a lost boot entry is made again as "vesper"'
fi
reason='pass, installed and started from the disk'
