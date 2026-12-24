#!/bin/sh
# tests/boot/install-test.sh against a made-up machine: a stand-in for QEMU, and one for the
# monitor that plays the firmware, GRUB, Calamares' pages and the guest's answers. It behaves
# as Calamares 3.3.14 did when the same keys were tried on it: what is logged when, which keys
# do nothing, and that it is deaf for a moment once two passphrases match. The clock is made
# up too. Then hmp.py on a socket, install-guest.sh's checks on made-up systems, and
# install-files.sh.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
work=$(mktemp -d)
work=$(CDPATH='' cd "$work" && pwd -P)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work" SIM="$work/sim" PYTHONDONTWRITEBYTECODE=1
REAL_SLEEP=$(command -v sleep)
export REAL_SLEEP
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

mkdir "$work/bin" "$work/ovmf"
echo code >"$work/ovmf/OVMF_CODE_4M.fd"
echo vars >"$work/ovmf/OVMF_VARS_4M.fd"
echo iso >"$work/a vesper.iso"
cat >"$work/bin/date" <<'SH'
#!/bin/sh
[ "$*" = +%s ] || exit 1
cat "$SIM/clock"
SH
cat >"$work/bin/sleep" <<'SH'
#!/bin/sh
# HURRY: time flies in the runs that only wait for a time limit. HURRY_LIVE: only at first.
if [ -n "${HURRY_LIVE:-}" ] && [ ! -e "$SIM/second" ]; then HURRY=$HURRY_LIVE; fi
echo $(($(cat "$SIM/clock") + $1 * ${HURRY:-1})) >"$SIM/clock.new" && mv "$SIM/clock.new" "$SIM/clock"
SH
cat >"$work/bin/qemu-img" <<'SH'
#!/bin/sh
[ "$*" = 'create -q -f qcow2 disk.qcow2 40G' ] && echo disk >disk.qcow2
SH
# Starts, says what the firmware and the guest say first, and runs until the monitor ends it.
cat >"$work/bin/qemu-system-x86_64" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"$SIM/args.new"
python3 -I "$SIM/machine.py" start && mv "$SIM/args.new" "$SIM/args" || exit 9
until [ -e "$SIM/off" ] && read -r code when <"$SIM/off" && [ "$(cat "$SIM/clock")" -ge "$when" ]; do
    "$REAL_SLEEP" 0.02
done
exit "$code"
SH
chmod +x "$work/bin/"*

cat >"$work/machine.py" <<'PY'
"""The made-up machine. "machine.py start" when QEMU starts; else as hmp.py SOCKET PID."""
import json
import os
import re
import sys
from pathlib import Path

sim = Path(os.environ["SIM"])
fault = os.environ.get("FAULT", "")
state_file = sim / "state"
state = json.loads(state_file.read_text()) if state_file.exists() else {"keys": 0, "starts": 0, "disk": None}


def write(port, *lines):
    with open(state["ports"][port], "a", newline="") as out:
        out.writelines(line + "\r\n" for line in lines)


def log(*lines):
    write("third", *("2026-12-24 - 00:29:50 [6]:     " + line for line in lines))


def start():
    args = (sim / "args.new").read_text().split("\n")
    state["starts"] += 1
    state["ports"] = dict(zip(("serial", "status", "third"), (Path.cwd() / a[5:] for a in args if a.startswith("file:") and a.endswith(".raw"))))
    state["ports"] = {name: str(path) for name, path in state["ports"].items()}
    (sim / "off").unlink(missing_ok=True)
    guest = Path("guest.sh").read_text()
    live = "-cdrom" in args
    if not live:
        (sim / "second").touch()
    assert live == (state["starts"] == 1), "the ISO must be there the first time only"
    state["typed"] = ""
    assert ("password=" in guest.split("#!/bin/sh")[0]) == (not live), "who gets the password"
    assert Path("vars.fd").read_text() == ("vars\n" if live else "vars\nvesper\n"), "the firmware's settings"
    network = args[args.index("-nic") + 1]
    assert network == "none" if live else "restrict=on" in network, network
    assert not any("password" in a or "passphrase" in a for a in args)
    state.update(page="app" if live else "grub", focus="", fields={}, encrypt=False, selected=False, seen=0)
    if live:
        write("serial", 'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00005 " from PciRoot(0x0)')
        if fault != "no-welcome":
            write("status", "on: live", "on: welcome")
    else:
        entry = '"UEFI Misc Device" from PciRoot(0x0)/Pci(0x4,0x0)' if fault == "fallback" else \
            '"vesper" from HD(1,GPT,0F2C,0x1000,0x96000)/\\EFI\\vesper\\shimx64.efi'
        write("serial", "BdsDxe: starting Boot0003 " + entry)
        if fault != "no-question":
            write("serial", "Enter passphrase for hd0,gpt2 (e93ca2ec-be80-4e59-969a-4a6eca2d9530): ")


def off(code=0, later=0):
    now = int((sim / "clock").read_text())
    (sim / "off.new").write_text(f"{code} {now + later}\n")
    (sim / "off.new").rename(sim / "off")


def plan():
    rows = [("", "unknown", "unknown", "false"), ("/boot/efi", "fat32", "fat32", "true"),
            ("/", "ext4", "ext4" if fault == "plain" else "luks", "true"), ("", "linuxswap", "luks", "true")]
    log("Summary for Partition 1 Config::Erase ", "Building partition information map ",
        '.. partitions on "%s" ' % ("/dev/sda" if fault == "other-disk" else "/dev/vda"))
    for mount, fs, name, claimed in rows:
        log('..  mapping for "" "New Partition" ')
        write("third", '     partlabel :   "" ', '     mountPoint: :   "%s" ' % mount, '     fs: :   "%s" ' % fs,
              '     fsName :   "%s" ' % name, '     claimed :   "%s" ' % claimed)


def type_in(char):
    """A letter for the field that has the focus; None deletes."""
    name = state["focus"]
    if name not in ("pass1", "pass2", "name", "login", "host", "word1", "word2") or state.get("deaf"):
        return
    old = "" if state["selected"] else state["fields"].get(name, "")
    state["fields"][name] = old[:-1] if char is None and not state["selected"] else old + (char or "")
    state["selected"] = False
    if name.startswith("pass"):
        one, two = (state["fields"].get(f, "") for f in ("pass1", "pass2"))
        state["confirmed"] = bool(one) and one == two
        if state["confirmed"]:
            log('InstallChoice Config::Erase "erase" ')
            state["deaf"] = True  # until this request is over
        else:
            log("No passphrase provided or passphrase mismatch. ")


ORDER = {"partitions": ["disks", "erase", "bar"], "encrypt": ["encrypt", "pass1", "pass2"],
         "users": ["name", "login", "host", "word1", "word2"]}


def move(step):
    for fields in ORDER.values():
        if state["focus"] in fields:
            at = fields.index(state["focus"]) + step
            if state["focus"] == "encrypt" and not state["encrypt"]:
                return
            state["focus"] = fields[max(0, min(at, len(fields) - 1))]
            state["selected"] = False
            return


def press(name):
    page = state["page"]
    if page == "app":  # Welcome to Vesper
        if name == "tab":
            state["focus"] = "install"
        elif name == "ret" and state["focus"] == "install":
            state["page"] = "welcome"
            write("status", "on: calamares")
            log("All requirements have been checked. ")
        return
    if name == "tab" or name == "shift-tab":
        move(1 if name == "tab" else -1)
    elif name == "ctrl-a":
        state["selected"] = True
    elif name == "backspace":
        type_in(None)
    elif name == "esc":
        state["popup"] = False
    elif state.get("popup"):
        pass
    elif name == "alt-n":
        if page == "welcome":
            state["page"] = "location"
            log("static LocaleConfiguration LocaleConfiguration::fromLanguageAndLocation(const QString&)")
        elif page == "location":
            state["page"] = "keyboard"
            log("void Config::guessLocaleKeyboardLayout()")
        elif page == "keyboard":
            state.update(page="partitions", focus="")
        elif page == "partitions" and state.get("chosen") and (state.get("confirmed") or not state["encrypt"]):
            state.update(page="users", focus="name", fields=dict(state["fields"]))
            log("WARNING: libpwquality error -20 No password supplied ")
        elif page == "users" and state["fields"].get("word1") and state["fields"]["word1"] == state["fields"].get("word2"):
            state["page"] = "summary"
            state["host"] = state["fields"].get("host", "")
            plan()
    elif name == "alt-b" and page == "users":
        state["page"] = "partitions"
    elif name == "alt-v" and page == "partitions":
        state["focus"] = "disks"
    elif name == "alt-c" and page == "partitions" and state.get("chosen"):
        state["focus"] = "encrypt" if state["focus"] == "cancel" else "cancel"
    elif name == "spc":
        if page == "keyboard":
            state["popup"] = True
        elif state["focus"] == "erase":
            state["chosen"] = True
            log('InstallChoice Config::Erase "erase" ')
        elif state["focus"] == "encrypt":
            state["encrypt"] = not state["encrypt"]
        elif state["focus"] == "cancel":
            state["popup"] = True
    elif name == "alt-i" and page == "summary":
        state["page"] = "finished"
        log('Starting job "vesper-espcheck" ( 1 / 30 ) ')
        if fault == "installer-fails":
            log('ERROR: Installation failed: "Bad bootloader" ', '.. - message: "Bad bootloader" ')
        elif fault == "qemu-dies":
            off(1)
        elif fault != "never-ends":
            log('Notification not sent; completion: "succeeded" ' if fault != "leak" else state["fields"]["pass1"] + ' completion: "succeeded"')
            state["disk"] = {"passphrase": state["fields"].get("pass1"), "password": state["fields"]["word1"],
                             "login": state["fields"]["login"], "host": state["fields"].get("host", "")}
    elif name == "alt-d" and page == "finished":
        state["page"] = "off"
        with open("vars.fd", "a") as settings:
            settings.write("vesper\n")
        if fault != "wants-enter":
            off()
    elif name == "ret":
        entered, state["typed"] = state.get("typed", ""), ""
        if page == "off":
            off()
        elif page == "grub":
            write("serial", "Attempting to decrypt master key...")
            if entered == state["disk"]["passphrase"] and fault != "wrong-phrase":
                write("serial", "Slot 0 opened")
                state["page"] = "greeter"
                if fault != "asks-again":
                    write("status", "\x1b[0m\x1b[30m\x1b[40m\x1b[2J\x1b[001;001H\x1b[0m\x1b[37m\x1b[40mon: installed", "on: greeter")
            else:
                write("serial", "error: access denied.")
        elif page == "greeter" and entered == state["disk"]["password"]:
            state["page"] = "desktop"
            checks = re.search(r"^checks='(.*)'$", Path("guest.sh").read_text(), re.M)[1].split()
            answers = ["ok: " + check for check in checks]
            if fault == "bad-check":
                answers[2] = "bad: sudo: sudo does not ask for the password"
            if fault == "check-missing":
                del answers[4]
            write("status", "on: desktop", *answers, "on: end")
            write("third", "== vesper-boot-profile done")
            if fault != "stays-on":
                off(later=30)


def key(name, char=None):
    state["keys"] += 1
    if str(state["keys"]) in os.environ.get("LOST", "").split():
        return
    if state["page"] in ("grub", "greeter") and char:
        state["typed"] = state.get("typed", "") + char
    elif char:
        type_in(char)
    else:
        press(name)


if sys.argv[1] == "start":
    start()
else:
    for request in sys.stdin.read().splitlines():
        kind, _, rest = request.partition(" ")
        with open(sim / "requests", "a") as out:
            out.write(f"{state['page']}: {kind} {rest if kind != 'text' else len(rest)}\n")
        state["deaf"] = False
        if fault == "monitor-fails" and state["page"] == "location":
            sys.exit("hmp: made up")
        if kind == "keys":
            for name in rest.split():
                key(name)
        elif kind == "text":
            for char in rest:
                key(None, char)
        else:
            assert rest == "screendump frame.png -f png", rest
            words = [state["fields"].get(name) for name in ("word1", "pass1")]
            shown = [state["fields"].get(name) for name in ("name", "login", "host")]
            assert state["page"] != "users" or not set(filter(None, words)) & set(shown), "a password in a picture"
            Path("frame.png").write_text("picture of " + state["page"])
state_file.write_text(json.dumps(state))
PY

# run [VARIABLE=VALUE...]: the whole test. Sets $status; its messages are in $work/said.
run() {
	rm -rf "$SIM" "$work/shots"
	mkdir "$SIM"
	cp "$work/machine.py" "$SIM/"
	echo 1000 >"$SIM/clock"
	status=0
	env PATH="$work/bin:$PATH" OVMF_DIR="$work/ovmf" INSTALL_TEST_HMP="$SIM/machine.py" FAULT= LOST= "$@" \
		sh "$repo/tests/boot/install-test.sh" "$work/a vesper.iso" "$work/shots" >"$work/said" 2>&1 || status=$?
	[ -z "$(find "$work" -mindepth 1 -maxdepth 1 -name 'tmp.*')" ] || fail 'left its temporary files'
}
passes() {
	what=$1
	shift
	run "$@"
	[ "$status" = 0 ] || { cat "$work/said" "$SIM/requests" >&2; fail "$what: did not pass"; }
	grep -q 'result: pass' "$work/said" || fail "$what: does not say that it passed"
}
# refused FAULT MESSAGE [HURRY]
refused() {
	run FAULT="$1" HURRY="${3:-9}"
	[ "$status" != 0 ] || fail "passes with the fault $1"
	grep -Fq "$2" "$work/said" || { cat "$work/said" >&2; fail "$1: wrong reason"; }
}
installed_with() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["disk"][sys.argv[2]])' "$SIM/state" "$1"; }

passes 'a good image'
[ "$(installed_with passphrase | tr -d '\n' | wc -c | tr -d ' ')" = 16 ] && [ "$(installed_with password | tr -d '\n' | wc -c | tr -d ' ')" = 16 ] ||
	fail 'the passphrase or password was not typed whole'
[ "$(installed_with passphrase)" != "$(installed_with password)" ] || fail 'one secret for both'
[ -z "$(installed_with host)" ] || fail "changed the computer's suggested name"
installed_with login | grep -Eqx 't[a-z]{6}' || fail 'another account name'
for page in live installer location keyboard partitions encrypted users summary installed passphrase login desktop end; do
	set -- "$work/shots/"[0-9][0-9]-"$page.png"
	[ -s "$1" ] || fail "no screenshot of $page"
done
for file in timings live-status installed-status calamares live-serial installed-serial installed-profile; do
	[ -s "$work/shots/$file.txt" ] || fail "no $file.txt"
done
if grep -q "$(printf '\r')" "$work/shots/"*.txt; then fail 'carriage returns in the saved logs'; fi
if grep -rqF -e "$(installed_with passphrase)" -e "$(installed_with password)" "$work/shots" "$work/said" "$SIM/args"; then
	fail 'a secret in the output or on the command line'
fi
first=$(installed_with passphrase)
passes 'a second run'
[ "$(installed_with passphrase)" != "$first" ] || fail 'the same passphrase twice'

# Keys lost on the way, one a run (counted from the first): Alt+N, the choice of the disk,
# "Encrypt system", letters of the passphrase, a Tab between the account's fields, a letter
# at GRUB and one at the login. INSTALL_TEST_LOST names others.
for key in ${INSTALL_TEST_LOST:-3 7 9 14 45 73 112 131}; do
	run LOST="$key"
	[ "$status" = 0 ] || { cat "$work/said" "$SIM/requests" >&2; fail "lost key $key"; }
done
# That Tab puts the password in the computer's name: no picture then, when one is due either.
passes 'a password in the wrong field' LOST=73 HURRY_LIVE=35

refused no-welcome 'did not come up with Welcome'
refused plain 'the plan on the Summary page is not the one asked for'
refused other-disk 'the plan on the Summary page is not the one asked for'
refused installer-fails 'the installer failed: '
grep -Fq 'Bad bootloader' "$work/said" || fail 'does not pass on what the installer said'
refused never-ends 'did not finish within 25 minutes'
refused qemu-dies 'QEMU ended by itself'
refused monitor-fails 'the monitor did not take'
refused fallback "did not start Vesper's own entry"
refused no-question 'GRUB did not ask'
refused wrong-phrase 'GRUB did not accept the passphrase'
refused asks-again 'does it ask again?'
refused bad-check 'sudo does not ask for the password' 1
refused check-missing 'not all' 1
refused stays-on 'did not turn off' 3
refused leak 'the passphrase or password was in calamares.txt' 1
if grep -rqF "$(installed_with passphrase)" "$work/shots" "$work/said"; then fail 'the leaked passphrase is still there'; fi
passes 'a live system that waits for Enter' FAULT=wants-enter
echo 'PASS: install-test.sh: a good run, lost keys and what must stop it'

# ---- hmp.py ----
python3 -I - "$repo/tests/boot/hmp.py" "$work/hmp.sock" <<'PY'
import os
import socket
import subprocess
import sys
import threading

script, path = sys.argv[1:]
got = []
server = socket.socket(socket.AF_UNIX)
os.chdir(os.path.dirname(path))  # A socket's path must be short.
server.bind(os.path.basename(path))
server.listen()


def monitor():
    while True:
        peer, _ = server.accept()
        with peer, peer.makefile("rb") as lines:
            peer.sendall(b"QEMU 10.0 monitor - type 'help' for more information\r\n(qemu) ")
            for line in lines:
                got.append(line.decode().rstrip("\n"))
                peer.sendall(line.rstrip(b"\n") + b"\r\nanswer\r\n(qemu) ")


threading.Thread(target=monitor, daemon=True).start()


def send(text):
    got.clear()
    return subprocess.run([sys.executable, "-I", script, os.path.basename(path), str(os.getpid())], input=text,
                          text=True, capture_output=True)


done = send("keys alt-n tab\ntext aB3 -\ndo screendump frame.png -f png\n")
assert done.returncode == 0, done
assert got == ["sendkey alt-n", "sendkey tab", "sendkey a 20", "sendkey shift-b 20", "sendkey 3 20",
               "sendkey spc 20", "sendkey minus 20", "screendump frame.png -f png"], got
for wrong in "text s3creté\n", "press s3cret\n":
    done = send(wrong)
    assert done.returncode != 0 and "s3cret" not in done.stdout + done.stderr, done
    assert not got, got
PY
echo 'PASS: hmp.py sends keys one at a time and never repeats what it types'

# ---- install-guest.sh ----
guest=$work/guest
export GUEST_ROOT="$guest" GUEST_BIN="$work/guest-bin"
mkdir "$GUEST_BIN"
cat >"$GUEST_BIN/stub" <<'SH'
#!/bin/sh
# The commands the checks use, for one made-up system. $GUEST_FAULT breaks one thing.
fault() { [ "${GUEST_FAULT:-}" = "$1" ]; }
tool=${0##*/}
case "$tool $*" in
'dpkg-query -W -f=${db:Status-Status} '*)
    fault installer-left && [ "$3" = calamares ] && echo installed && exit
    fault live-left && [ "$3" = live-boot ] && echo installed && exit
    exit 1 ;;
'dpkg-query -W -f=${db:Status-Abbrev} '*) echo 'ii  bash'; if fault half; then echo 'iF  grub-efi-amd64'; fi ;;
'dpkg --audit') if fault audit; then echo 'packages are only half configured'; fi ;;
'apt-get check') ! fault apt ;;
'findmnt -nro SOURCE /') if fault plain-root; then echo /dev/vda2; else echo /dev/mapper/luks-1; fi ;;
'findmnt -nro FSTYPE /boot/efi') echo vfat ;;
'lsblk -ndo TYPE '*) case $3 in /dev/mapper/*) echo crypt ;; /dev/zram0) echo disk ;; *) echo part ;; esac ;;
'swapon --noheadings --raw --show=NAME')
    echo /dev/zram0
    if fault plain-swap; then echo /dev/vda3; elif ! fault no-swap; then echo /dev/mapper/luks-2; fi ;;
'journalctl '*) if fault asked-again; then echo 'Please unlock the disk vda3_crypt'; else echo 'nothing'; fi ;;
'stat -c %u %a '*) if fault open-key && [ "${3##*/}" = initrd.img-6.12 ]; then echo '0 644'; else echo '0 600'; fi ;;
'stat -c %U %a '*) echo 'root 644' ;;
'efibootmgr ')
    printf '%s\n' 'BootCurrent: 0003' 'BootOrder: 0003,0000' 'Boot0000* UiApp'
    if fault other-entry; then echo 'Boot0003* UEFI Misc Device'; else echo 'Boot0003* vesper HD(1,GPT)'; fi ;;
'debconf-show grub-efi-amd64')
    if fault debconf; then answer=true; else answer=false; fi
    echo "* grub2/force_efi_extra_removable: $answer" ;;
'runuser -u tester -- sudo -k -n true') fault free-sudo ;;
"runuser -u tester -- sudo -k -S "*) read -r typed && [ "$typed" = word5ecret ] && ! fault no-sudo && echo 0 ;;
'runuser -u tester -- env '*) if fault user-unit; then echo 'x.service loaded failed'; fi ;;
'timeout 180 systemctl is-system-running --wait') if fault unit; then echo degraded; else echo running; fi ;;
'systemctl --failed '*) echo 'y.service loaded failed failed' ;;
'pgrep -f /usr/share/vesper/welcome/Main.qml') fault welcome ;;
'id -u tester') echo 1000 ;;
*) echo "unexpected: $tool $*" >&2; exit 99 ;;
esac
SH
chmod +x "$GUEST_BIN/stub"
for tool in dpkg-query dpkg apt-get findmnt lsblk swapon journalctl stat efibootmgr debconf-show runuser timeout systemctl pgrep id; do
	ln -s stub "$GUEST_BIN/$tool"
done
new_guest() {
	rm -rf "$guest"
	for dir in dev etc/apt/sources.list.d etc/sudoers.d etc/sddm.conf.d usr/lib/sddm/sddm.conf.d usr/lib/vesper usr/lib/shim \
		home/tester/Desktop root tmp var/log var/tmp proc boot/efi/EFI/BOOT boot/efi/EFI/vesper; do
		mkdir -p "$guest/$dir"
	done
	printf '%s\n' 'root:x:0:0::/root:/bin/sh' 'sddm:x:110:1::/:/bin/false' 'tester:x:1000:1000::/home/tester:/bin/sh' \
		'nobody:x:65534:1::/:/bin/false' >"$guest/etc/passwd"
	printf 'ID=vesper\n' >"$guest/etc/os-release"
	echo vesper >"$guest/etc/hostname"
	echo 'BOOT_IMAGE=/boot/vmlinuz quiet' >"$guest/proc/cmdline"
	printf '%%sudo ALL=(ALL:ALL) ALL\n# x NOPASSWD: ALL\n' >"$guest/etc/sudoers"
	printf '[Autologin]\nUser=\n[Theme]\nCurrent=vesper\n' >"$guest/usr/lib/sddm/sddm.conf.d/vesper.conf"
	echo 'deb http://deb.debian.org/debian trixie main contrib non-free-firmware' >"$guest/etc/apt/sources.list"
	touch "$guest/boot/initrd.img-6.12" "$guest/crypto_keyfile.bin"
	for file in shim grub mm fb; do echo "$file" >"$guest/boot/efi/EFI/vesper/${file}x64.efi"; done
	cp "$guest/boot/efi/EFI/vesper/"* "$guest/boot/efi/EFI/BOOT/"
	mv "$guest/boot/efi/EFI/BOOT/shimx64.efi" "$guest/boot/efi/EFI/BOOT/BOOTX64.EFI"
	echo shim >"$guest/usr/lib/shim/shimx64.efi.signed"
	printf '%s\n' 1 2 3 4 >"$guest/boot/efi/EFI/vesper/fallback.sha256"
	: >"$guest/usr/lib/vesper/efi-fallback"
}
# answer CHECK [VARIABLE=VALUE...]: its line on the serial port.
answer() {
	asked=$1
	shift
	: >"$guest/dev/ttyS1"
	env "$@" PATH="$GUEST_BIN:$PATH" sh -c '. "$0"; user=tester password=word5ecret passphrase=phrase5ecret; check "$1"' \
		"$repo/tests/boot/install-guest.sh" "$asked"
	sed -n '/^ok: /p; /^bad: /p' "$guest/dev/ttyS1"
}
new_guest
for name in $(sed -n "s/^checks='\(.*\)'$/\1/p" tests/boot/install-guest.sh); do
	said=$(answer "$name")
	[ "$said" = "ok: $name" ] || fail "a good system: $said"
done
# bad CHECK TEXT [VARIABLE=VALUE]: must fail and say TEXT.
bad() {
	said=$(answer "$1" ${3:+"$3"})
	case $said in
	"bad: $1: "*"$2"*) ;;
	*) fail "$1 [$2]: ${said:-no answer}" ;;
	esac
}
for case in 'installer_gone:calamares:installer-left' 'installer_gone:live-boot:live-left' 'packages:half installed:half' \
	'packages:dpkg --audit:audit' 'packages:apt-get check:apt' 'encryption:not encrypted:plain-root' \
	'encryption:/dev/vda3 is not encrypted:plain-swap' 'encryption:no swap:no-swap' 'encryption:asked for again:asked-again' \
	'encryption:others can read:open-key' 'boot_files:the firmware started:other-entry' \
	'boot_files:GRUB updates:debconf' 'sudo:does not ask:free-sudo' 'sudo:does not take:no-sudo' \
	'units:the system is degraded:unit' 'units:failed in the session:user-unit' 'welcome:Welcome opened:welcome'; do
	rest=${case#*:}
	bad "${case%%:*}" "${rest%:*}" "GUEST_FAULT=${rest##*:}"
done
# broken CHECK TEXT COMMAND: the same, after COMMAND has changed the made-up system.
broken() {
	new_guest
	(cd "$guest" && eval "$3")
	bad "$1" "$2"
}
broken accounts 'the accounts are: user tester' "echo 'user:x:1001:1::/home/user:/bin/sh' | cat - etc/passwd >p && mv p etc/passwd"
broken accounts 'in /home: tester user' 'mkdir home/user'
broken accounts 'logged in automatically' "printf '[Autologin]\nUser=user\n' >etc/sddm.conf"
broken sudo 'without a password' "echo 'user ALL=(ALL) NOPASSWD: ALL' >etc/sudoers.d/live"
broken installer_gone '/usr/local/bin/vesper-install' 'mkdir -p usr/local/bin; touch usr/local/bin/vesper-install'
broken installer_gone 'Desktop/install.desktop' 'touch home/tester/Desktop/install.desktop'
broken identity 'ID=debian' 'echo ID=debian >etc/os-release'
broken identity "computer's name is debian" 'echo debian >etc/hostname'
broken identity 'live system' 'echo boot=live >proc/cmdline'
broken no_secrets 'installer.log' 'echo x phrase5ecret >var/log/installer.log'
broken no_secrets '.bash_history' 'echo word5ecret >home/tester/.bash_history'
broken boot_files 'in EFI: BOOT debian vesper' 'mkdir boot/efi/EFI/debian'
broken boot_files 'EFI/BOOT/BOOTX64.EFI is not' 'echo old >boot/efi/EFI/BOOT/BOOTX64.EFI'
broken boot_files 'in EFI: boot' 'rm -r boot/efi/EFI/vesper; mv boot/efi/EFI/BOOT boot/efi/EFI/b; mv boot/efi/EFI/b boot/efi/EFI/boot'
broken boot_files 'in EFI/BOOT' 'touch boot/efi/EFI/BOOT/extra.efi'
broken boot_files 'another shim' 'echo new >usr/lib/shim/shimx64.efi.signed'
broken boot_files 'does not have four files' 'echo 5 >>boot/efi/EFI/vesper/fallback.sha256'
broken boot_files 'without an update says' 'echo "echo updated" >usr/lib/vesper/efi-fallback'
broken boot_files 'changed something' "echo 'echo x >>\"\$GUEST_ROOT/boot/efi/EFI/BOOT/fbx64.efi\"' >usr/lib/vesper/efi-fallback"
broken packages 'still a package source' "echo 'deb [trusted=yes] file:/run/live/medium trixie main' >etc/apt/sources.list.d/m.list"
broken packages 'no Debian' ': >etc/apt/sources.list'
broken welcome 'counts as seen' 'mkdir home/tester/.config; echo Shown=1 >home/tester/.config/vesper-welcomerc'
echo 'PASS: install-guest.sh notices each fault in a made-up system'

# ---- install-files.sh ----
files() { printf '%s\n' "$@" | sh tests/boot/install-files.sh; }
if files README.md src/vesper-search/src/live.rs tests/dualboot_test.sh >/dev/null; then fail 'install-files.sh: other files'; fi
if : | sh tests/boot/install-files.sh; then fail 'install-files.sh: no files'; fi
[ "$(files README.md config/hooks/live/0400-installer.hook.chroot)" = config/hooks/live/0400-installer.hook.chroot ] ||
	fail 'install-files.sh must name the installer hook'
[ "$(files src/vesper-branding/debian/control)" ] || fail 'install-files.sh leaves out the package with the boot files'
# By name, and hooks and package scripts by what they run.
{
	git ls-files auto config src | sed 's,^config/hooks/live/,config/hooks/,' |
		grep -E 'grub|efi[-_/.]|initramfs|crypt|calamares|vesper-install$|sddm|plymouth|sudoers|pam\.d|/live/|bootloaders|package-lists' |
		sed 's,^config/hooks/,config/hooks/live/,'
	grep -lE '^[^#]*(update-initramfs|update-grub|grub-install|cryptsetup)' config/hooks/live/* src/*/debian/post*
} | sort -u >"$work/matter"
[ "$(wc -l <"$work/matter")" -gt 25 ] || fail 'the list of files that matter is too short to be right'
sh tests/boot/install-files.sh <"$work/matter" >"$work/covered"
diff "$work/matter" "$work/covered" || fail 'install-files.sh leaves out the files above'
flow=.github/workflows/build-iso.yml
[ "$(grep -c "needs.check.outputs.install == 'yes'" "$flow")" = 3 ] && grep -q 'sh tests/boot/install-files.sh' "$flow" ||
	fail 'build-iso.yml must ask install-files.sh'
echo 'PASS: install-files.sh covers the installer, the boot loader and the login'
