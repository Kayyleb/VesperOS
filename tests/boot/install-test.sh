#!/bin/sh
# Install Vesper as a person would, and start it from the disk.
# Usage: tests/boot/install-test.sh ISO OUTDIR
#
# 1. The ISO starts in QEMU (UEFI) with an empty disk and no network. "Install Vesper" in
#    Welcome is pressed, and the installer is driven by keyboard through all its pages: Erase
#    disk, with encryption. Calamares' own log, which the guest passes on while it is
#    written, says after each page whether it took what was typed, so nothing goes on blindly:
#    a lost key is typed again. Before "Install" the plan in that log must be the one that
#    was asked for. At the end "Done" restarts the machine, which ends QEMU.
# 2. The same disk and firmware settings start without the ISO. The firmware must start
#    Vesper's own entry (\EFI\vesper\shimx64.efi: the firmware and GRUB show what they do on
#    the first serial port too). GRUB asks for the passphrase, and nothing asks for it again.
#    Then the login screen, the password, and the desktop.
# 3. On the installed system install-guest.sh checks what is there and what must not be, and
#    boot-profile writes the report that check-privacy.sh and check-build-id.sh read
#    (OUTDIR/installed-profile.txt).
#
# Name, password and passphrase are made up for each run. They are typed from a file that is
# deleted at the end, never shown on a command line or in a message, and the run fails if one
# turns up in OUTDIR.
#
# Not tried here: real firmware, Secure Boot, BIOS, other languages and keyboards, a network
# during the install, "Install alongside" and "Replace a partition" (they need the mouse),
# hibernation.
#
# OUTDIR: a screenshot of every page and every 30 s (NN-name.png), timings.txt,
# live-status.txt and installed-status.txt (the guest's answers), calamares.txt,
# live-serial.txt and installed-serial.txt, installed-profile.txt.
#
# Tests set OVMF_DIR and INSTALL_TEST_HMP (what sends the keys).
set -u

here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
hmp=${INSTALL_TEST_HMP:-$here/hmp.py}
reason='unexpected error'
pid=
tmp=
out=
shots=0
last_shot=
phase=setup
started=0
shot_due=0
from=0
private=

now() { date +%s; }
since() { echo $(($(now) - started)); }
note() {
	echo "install-test: $*" >&2
	[ -z "$out" ] || echo "$*" >>"$out/timings.txt"
}
warn() { echo "::warning::install test: $1"; }
fail() {
	reason=$1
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
	if [ -n "$tmp" ]; then
		for file in "$tmp"/*.raw; do
			[ ! -f "$file" ] || tr -d '\r' <"$file" >"$out/$(basename "$file" .raw).txt"
		done
		if [ -s "$tmp/secrets" ] && caught=$(grep -rlF -f "$tmp/secrets" "$out"); then
			printf '%s\n' "$caught" | while IFS= read -r file; do
				echo 'emptied: the passphrase or password was in here' >"$file"
			done
			code=1
			reason="the passphrase or password was in $(printf '%s\n' "$caught" | sed 's,.*/,,' | tr '\n' ' '); $reason"
		fi
		cd /
		rm -rf "${tmp:?}"
	fi
	note "result: $reason"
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

# No picture while $private is set: a lost Tab has put a password where it can be read.
shot() {
	shot_due=$(($(now) + 30))
	[ -z "$private" ] || return 0
	shots=$((shots + 1))
	last_shot=$(printf '%02d-%s.png' "$shots" "$1")
	# A plain name: the monitor would need quotes for others.
	monitor 'do screendump frame.png -f png'
	mv "$tmp/frame.png" "$out/$last_shot" || warn "no screenshot $last_shot"
}

# ---- waiting ----
# The guest's serial ports, each a file: live-status and so on. mark NAME: only what comes
# after this counts for has and await.
mark() { from=$(wc -c <"$tmp/$1.raw"); }
has() { tail -c "+$((from + 1))" "$tmp/$1.raw" | plain | grep -aEq -- "$2"; }
# The firmware and GRUB write to every port, and their last codes for colors and the cursor
# stand before the guest's first word, on the same line.
escape=$(printf '\033')
plain() { tr -d '\r' | LC_ALL=C sed "s/$escape\[[0-9;?=]*[A-Za-z]//g" 2>/dev/null; } # grep -q may stop reading

# await SECONDS NAME PATTERN: wait for it. Stops at once if the installer gives up.
await() {
	end=$(($(now) + $1))
	until has "$2" "$3"; do
		alive || fail "QEMU ended by itself ($phase; see $phase-qemu.txt)"
		if [ "$phase" = live ] && grep -aq 'ERROR: Installation failed' "$tmp/calamares.raw"; then
			sleep 10 # The guest sends the journal.
			fail "the installer failed: $(grep -a -A 6 'ERROR: Installation failed' "$tmp/calamares.raw" | tr -d '\r' | tr '\n' ' ')"
		fi
		[ "$(now)" -lt "$end" ] || return 1
		[ "$(now)" -lt "$shot_due" ] || shot wait
		sleep 1
	done
}
need() { await "$1" "$2" "$3" || fail "$4"; }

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
	if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
		set -- "$@" -enable-kvm -cpu host
	else
		warn 'no /dev/kvm: this will take hours'
		set -- "$@" -accel tcg
	fi
	started=$(now)
	shot_due=$((started + 30))
	from=0
	qemu-system-x86_64 "$@" -machine q35 -m 4096 -smp 4 \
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
		</dev/null >/dev/null 2>"$out/$phase-qemu.txt" &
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

# The disk to erase and the passphrase. Alt+V goes to the list of disks, and Tab from there to
# the first choice, "Erase disk". Tab gets no further than the picture of the disk, so on
# with Alt+C: "Cancel" and "Encrypt system" share it, and it goes from one to the other
# without pressing either, Cancel first.
partitions() {
	mark calamares
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail 'the installer did not take "Erase disk"'
		# While nothing is chosen Alt+N does nothing on this page. So if the first one was
		# lost, on the page before, the next one makes up for it. Escape closes the list that
		# the space bar has opened there; it does nothing else.
		keys esc alt-n
		sleep 3
		shot partitions
		keys alt-v tab spc
		! await 10 calamares 'InstallChoice Config::Erase "erase"' || break
	done
	sleep 2
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail 'the installer did not take "Encrypt system"'
		mark calamares
		keys alt-c alt-c spc
		sleep 1
		keys tab x backspace
		! await 5 calamares 'No passphrase provided' || break
		shot not-encrypted
		keys esc alt-v tab # Close what Cancel may have asked, and go back to the first choice.
	done
	for try in 1 2 3 none; do
		[ "$try" != none ] || fail 'the installer did not take the passphrase'
		mark calamares
		secret passphrase
		keys tab
		# Calamares takes the two as soon as they are the same, and is deaf for a moment
		# then. If that is before the last letter, the first one lacks it.
		secret passphrase start
		sleep 1
		if ! has calamares 'InstallChoice Config::Erase "erase"'; then secret passphrase last; else mark calamares; fi
		! await 10 calamares 'InstallChoice Config::Erase "erase"' || break
		shot passphrases-differ
		keys ctrl-a backspace shift-tab ctrl-a backspace
	done
	sleep 2
	shot encrypted
}

# The name fills in the account's; type that one ourselves. The computer's name stays as
# suggested. Next stays grey until both passwords are the same and good enough. A lost Tab
# leaves everything after it in the wrong field, so a second try goes back a page and comes
# again: then the first field has the focus.
users() {
	for try in 1 2 3; do
		if [ "$try" -gt 1 ]; then
			note "live: the Users page needs try $try"
			keys alt-b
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

# The plan Calamares logged for its Summary page: this disk and no other, a new EFI partition,
# and everything else encrypted.
check_plan() {
	tr -d '\r' <"$tmp/calamares.raw" | python3 -I -c '
import re, sys
text = sys.stdin.read().rpartition("Building partition information map")[2]
disks = re.findall(r"partitions on \"(.*?)\"", text)
found = []
for block in text.split("mapping for ")[1:]:
    row = []
    for name in "mountPoint:", "fs:", "fsName", "claimed":
        match = re.search(r"^ +" + name + r" : +\"(.*?)\"", block, re.M)
        row.append(match[1] if match else None)
    if row[1] != "unknown":
        found.append(row)
want = [["/boot/efi", "fat32", "fat32", "true"], ["/", "ext4", "luks", "true"], ["", "linuxswap", "luks", "true"]]
if disks != ["/dev/vda"] or found != want:
    sys.exit(f"the installer plans {found} on {disks}")
' || fail 'the plan on the Summary page is not the one asked for (calamares.txt)'
}

# ---- the run ----
if [ $# != 2 ] || [ ! -f "$1" ] || [ -z "$2" ]; then fail 'usage: install-test.sh ISO OUTDIR'; fi
for tool in qemu-system-x86_64 qemu-img python3; do
	command -v "$tool" >/dev/null || fail "$tool is missing"
done
iso=$(CDPATH='' cd "$(dirname "$1")" && pwd)/$(basename "$1")
mkdir -p "$2" && out=$(CDPATH='' cd "$2" && pwd) || fail 'cannot create OUTDIR'
: >"$out/timings.txt"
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
tmp=$(mktemp -d) && chmod 700 "$tmp" && cd "$tmp" || fail 'no temporary directory'
cp "$vars" vars.fd && chmod u+w vars.fd && ln -s "$iso" live.iso &&
	qemu-img create -q -f qcow2 disk.qcow2 40G || fail 'cannot prepare the machine'
# None that look alike, and enough of them for the installer's password check.
user=t$(python3 -I -c 'import secrets; print("".join(secrets.choice("abcdefghkmnprstu") for _ in range(6)))')
python3 -I -c '
import secrets
for name in "passphrase", "password":
    print(name + "=" + "".join(secrets.choice("abcdefghkmnprstuvwxyz23456789") for _ in range(16)))
' >typed && sed 's/^[a-z]*=//' typed >secrets && [ "$(wc -l <secrets)" -eq 2 ] || fail 'cannot make up a password'

echo "user=$user" >guest-values
start_machine live calamares -cdrom live.iso -nic none
need 300 live-status '^on: welcome$' 'the live session did not come up with Welcome'
note "live: Welcome open after $(since) s"
sleep 3
shot live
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
next_page location 'LocaleConfiguration::fromLanguageAndLocation'
next_page keyboard 'guessLocaleKeyboardLayout'
partitions
next_page users 'No password supplied'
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

cat typed >>guest-values
# GRUB asks once: after a wrong passphrase it gives up, and a person has to start again. So
# does this, in case it was only a lost key.
for start in 1 2; do
	# A network that leads nowhere, so that what listens once there is one does it here.
	start_machine installed installed-profile -fw_cfg name=opt/org.vesper.boot-profile,string=1 \
		-nic user,model=virtio-net-pci,restrict=on \
		-smbios type=11,value=io.systemd.credential:vesper.boot-profile=1
	need 90 installed-serial 'BdsDxe: starting Boot[0-9A-F]+ "vesper" from HD\(1,GPT.*\\EFI\\vesper\\shimx64\.efi' \
		"the firmware did not start Vesper's own entry (installed-serial.txt)"
	need 60 installed-serial 'Enter passphrase for' 'GRUB did not ask for the passphrase'
	note "installed: GRUB asks for the passphrase after $(since) s"
	shot passphrase
	asked_at=$(now)
	secret passphrase
	keys ret
	need 300 installed-serial 'Slot [0-9]+ opened|access denied' 'GRUB took more than 5 minutes over the passphrase'
	has installed-serial 'access denied' || break
	[ "$start" = 1 ] || fail 'GRUB did not accept the passphrase'
	warn 'GRUB did not accept the passphrase; starting again and typing it once more'
	sleep 5
	shot passphrase-refused
	stop_machine
done
note "installed: GRUB opened the disk $(($(now) - asked_at)) s after the passphrase"
# Nothing more is typed until the login screen, so a second question would stop it here.
need 180 installed-status '^on: installed$' 'the installed system did not start after the passphrase; does it ask again?'
note "installed: started after $(since) s, with one question for the passphrase"
need 150 installed-status '^on: greeter$' 'no login screen'
note "installed: login screen after $(since) s"
sleep 3
shot login
for try in 1 2 3 none; do
	[ "$try" != none ] || fail 'the password did not open the desktop'
	private=yes
	secret password
	keys ret
	! await 40 installed-status '^on: desktop$' || break
	keys ctrl-a backspace
	private=
	shot not-logged-in
done
# A late desktop may have got a second try's keys, and shown them.
[ "$try" = 1 ] || keys ctrl-a backspace esc
private=
note "installed: desktop after $(since) s"
sleep 15
shot desktop
need 700 installed-status '^on: end$' 'the checks on the installed system did not finish'
shot end
await_end 120 || fail 'the installed system did not turn off'
note "installed: off after $(since) s"

answers=$(cat live-status.raw installed-status.raw | plain | grep -aE '^(ok|bad): ')
printf '%s\n' "$answers" >&2
bad=$(printf '%s\n' "$answers" | grep '^bad: ' | tr '\n' ' ')
[ -z "$bad" ] || fail "$bad(installed-status.txt)"
wanted=$(sed -n "s/^checks='\(.*\)'$/\1/p" "$here/install-guest.sh" | wc -w)
[ "$(printf '%s\n' "$answers" | grep -c '^ok: ')" -eq "$wanted" ] ||
	fail "not all $wanted checks on the installed system answered (installed-status.txt)"
reason='pass, installed and started from the disk'
