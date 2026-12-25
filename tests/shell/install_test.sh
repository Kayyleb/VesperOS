#!/bin/sh
# tests/boot/install-test.sh against a made-up machine: a stand-in for QEMU, and one for the
# monitor that plays the firmware, GRUB, Calamares' pages and the guest's answers. It behaves
# as Calamares 3.3.14 did when the same keys were tried on it: what is logged when, which keys
# do nothing, and that it is deaf for a moment once two passphrases match. It has only what
# QEMU's own arguments give it: the installation is written to that disk, the boot entry to
# those firmware settings, and the guest runs the script it was handed. The clock is made up
# too. Then hmp.py on a socket, install-guest.sh's checks on made-up systems, and
# install-files.sh.
set -eu
cd "$(dirname "$0")/../.."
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
: >"$work/kvm"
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
# What the machine does by itself after a while.
if [ -e "$SIM/pending" ] && [ "$(cat "$SIM/clock")" -ge "$(cat "$SIM/pending")" ]; then
    python3 -I "$SIM/machine.py" later
fi
SH
cat >"$work/bin/qemu-img" <<'SH'
#!/bin/sh
[ "$*" = 'create -q -f qcow2 disk.qcow2 40G' ] && : >disk.qcow2
SH
# Starts, says what the firmware and the guest say first, and runs until the monitor ends it.
cat >"$work/bin/qemu-system-x86_64" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"$SIM/args.new"
python3 -I "$SIM/machine.py" start || exit 9
until [ -e "$SIM/off" ] && read -r code when <"$SIM/off" && [ "$(cat "$SIM/clock")" -ge "$when" ]; do
    "$REAL_SLEEP" 0.02
done
exit "$code"
SH
chmod +x "$work/bin/"*

cat >"$work/machine.py" <<'PY'
"""The made-up machine. "machine.py start" when QEMU starts, "machine.py later" when what is
pending is due; else as hmp.py SOCKET PID."""
import base64
import gzip
import json
import os
import re
import struct
import sys
import zlib
from pathlib import Path

sim = Path(os.environ["SIM"])
fault = os.environ.get("FAULT", "")
state_file = sim / "state"
state = json.loads(state_file.read_text()) if state_file.exists() else {"keys": 0, "starts": 0}


def write(port, *lines):
    with open(state["ports"][port], "a", newline="") as out:
        out.writelines(line + "\r\n" for line in lines)


def log(*lines):
    write("third", *("2026-12-24 - 00:29:50 [6]:     " + line for line in lines))


def options(args, name):
    return [args[at + 1] for at, arg in enumerate(args) if arg == name]


def start():
    args = (sim / "args.new").read_text().split("\n")
    state["starts"] += 1
    (sim / "args.new").rename(sim / f"args-{state['starts']}")
    (sim / "off").unlink(missing_ok=True)
    ports = [Path.cwd() / serial.removeprefix("file:") for serial in options(args, "-serial")]
    state["ports"] = {name: str(path) for name, path in zip(("serial", "status", "third"), ports)}
    drives = [dict(part.partition("=")[::2] for part in drive.split(",")) for drive in options(args, "-drive")]
    kept = {("nvram" if drive.get("if") == "pflash" else "disk"): str(Path.cwd() / drive["file"])
            for drive in drives if drive.get("readonly") != "on" and drive.get("snapshot") != "on"}
    state["nvram"], state["disk"] = kept.get("nvram"), kept.get("disk")
    # The guest runs the script that a unit from SMBIOS names, if fw_cfg has it.
    given = dict(option.removeprefix("name=").split(",", 1) for option in options(args, "-fw_cfg"))
    units = {}
    for option in options(args, "-smbios"):
        found = re.fullmatch(r"type=11,value=io\.systemd\.credential\.binary:systemd\.(extra-unit|unit-dropin)\.([^=]+)=(.*)", option)
        if found:
            units[found[1]] = found[2], base64.b64decode(found[3]).decode()
    guest = ""
    if "extra-unit" in units and units.get("unit-dropin", ("", ""))[1] == f"[Unit]\nWants={units['extra-unit'][0]}\n":
        script = re.search(r"/bin/sh /sys/firmware/qemu_fw_cfg/by_name/(\S+)/raw", units["extra-unit"][1])
        source = given.get(script[1], "") if script else ""
        guest = Path(source.removeprefix("file=")).read_text() if source.startswith("file=") else ""
    live = "-cdrom" in args
    if not live:
        (sim / "second").touch()
    checks = re.search(r"^checks='(.*)'$", guest, re.M)
    network = (options(args, "-nic") or ["user"])[0]
    assert network == "none" if live else "restrict=on" in network, network
    installed = json.loads(Path(state["disk"]).read_text() or "null") if state["disk"] else None
    entry = bool(state["nvram"]) and "vesper" in Path(state["nvram"]).read_text()
    state.update(page="app" if live else "question", lines=1, focus="", fields={}, encrypt=False, selected=False, typed="",
                 confirmed=False, chosen=False, popup=False, guest=bool(guest), installed=installed,
                 checks=checks[1].split() if checks else [], report="opt/org.vesper.boot-profile" in given)
    if live:
        write("serial", 'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00005 " from PciRoot(0x0)')
        tell("on: live", *(["on: welcome"] if fault != "no-welcome" else []))
        return
    if not installed:
        write("serial", "BdsDxe: No bootable option or device was found.")
        state["page"] = "dead"
        return
    vesper = '"vesper" from HD(1,GPT,0F2C,0x1000,0x96000)/\\EFI\\vesper\\shimx64.efi'
    other = '"UEFI Misc Device" from PciRoot(0x0)/Pci(0x4,0x0)'
    write("serial", "BdsDxe: starting Boot0003 " + (vesper if entry and fault != "fallback" else other))
    if fault == "grub-asks":
        write("serial", "Enter passphrase for hd0,gpt2 (e93ca2ec-be80-4e59-969a-4a6eca2d9530): ")
    if fault == "no-question" or not installed["passphrase"]:
        state["lines"] = 0


def tell(*lines):
    """The guest's script says this, if it runs at all."""
    if state["guest"]:
        write("status", *lines)


def pending(what, seconds):
    state["pending"] = what
    (sim / "pending").write_text(str(int((sim / "clock").read_text()) + seconds))


def later():
    what = state.pop("pending")
    (sim / "pending").unlink()
    if what == "opened":
        state["lines"] += 1
        return
    if what == "desktop":
        state["page"] = "desktop"
        tell("on: desktop")
        pending("checks", 30)
        return
    answers = ["ok: " + check for check in state["checks"]]
    if fault == "bad-check":
        answers[2] = "bad: sudo: sudo does not ask for the password"
    if fault == "check-missing":
        answers.remove("ok: encryption")
    if fault == "check-twice":
        answers[answers.index("ok: encryption")] = "ok: sudo"
    if fault == "check-extra":
        answers.append("ok: surprise")
    if fault == "leak-check":
        answers[2] = "bad: sudo: it said " + state["installed"]["password"]
    tell(*answers)
    if state["report"]:
        journal = "sudo: " + (state["installed"]["password"] if fault == "leak-journal" else "nothing") + "\n"
        packed = base64.encodebytes(gzip.compress(journal.encode() * 9)).decode().splitlines()
        write("third", "== journal.gz.b64", *packed, "== end", "== vesper-boot-profile done")
    tell("on: end")
    if fault != "stays-on":
        off()


def off(code=0, later=0):
    now = int((sim / "clock").read_text())
    (sim / "off.new").write_text(f"{code} {now + later}\n")
    (sim / "off.new").rename(sim / "off")


def plan():
    rows = [("", "unknown", "unknown", "false"), ("/boot/efi", "fat32", "fat32", "true"),
            ("/boot", "ext4", "luks2" if fault == "closed-boot" else "ext4", "true"),
            ("/", "ext4", {"plain": "ext4", "luks1": "luks"}.get(fault, "luks2" if state["confirmed"] else "ext4"), "true")]
    if fault == "swap-partition":
        rows.append(("", "linuxswap", "luks2", "true"))
    log("Summary for Partition 1 Config::Erase ", "Building partition information map ",
        '.. partitions on "%s" ' % ("/dev/vda" if state["disk"] and fault != "other-disk" else "/dev/sda"))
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
    new = old[:-1] if char is None and not state["selected"] else old + (char or "")
    edited = new != state["fields"].get(name, "")
    state["fields"][name] = new
    state["selected"] = False
    if name.startswith("pass") and edited:  # Backspace in an empty field is no edit.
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
            tell("on: calamares")
            log("All requirements have been checked. ")
        return
    if name == "tab" or name == "shift-tab":
        move(1 if name == "tab" else -1)
    elif name == "ctrl-a":
        state["selected"] = True
    elif name == "backspace":
        type_in(None)
    elif len(name) == 1:
        type_in(name)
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
            state["secrets"] = [state["fields"]["pass1"], state["fields"]["word1"]]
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
            state["encrypt"] = state["encrypt"] or (not state["chosen"] and fault != "not-ticked")
            state["chosen"] = True
            log('InstallChoice Config::Erase "erase" ')
        elif state["focus"] == "encrypt":
            state.update(encrypt=not state["encrypt"], confirmed=False)
            state["fields"].update(pass1="", pass2="")
        elif state["focus"] == "cancel":
            state["popup"] = True
    elif name == "alt-i" and page == "summary":
        state["page"] = "finished"
        log('Starting job "vesper-espcheck" ( 1 / 30 ) ')
        if fault == "installer-fails":
            log('ERROR: Installation failed: "Bad bootloader" ', '.. - message: "Bad bootloader" ')
        elif fault == "leak-failure":
            log('ERROR: Installation failed: "Bad" ', ".. - details: cryptsetup got " + state["fields"]["pass1"])
        elif fault == "qemu-dies":
            off(1)
        elif fault != "never-ends":
            log('Notification not sent; completion: "succeeded" ')
            wrote = {"passphrase": state["fields"].get("pass1"), "password": state["fields"]["word1"],
                     "login": state["fields"]["login"], "host": state["fields"].get("host", "")}
            if state["disk"]:
                Path(state["disk"]).write_text(json.dumps(wrote))
            (sim / "installed").write_text(json.dumps(wrote))  # for the test to compare with
    elif name == "alt-d" and page == "finished":
        state["page"] = "off"
        if state["nvram"]:
            with open(state["nvram"], "a") as settings:
                settings.write("vesper\n")
        if fault != "wants-enter":
            off()
    elif name == "ret":
        entered, state["typed"] = state.get("typed", ""), ""
        if page == "off":
            off()
        elif page == "question" and fault != "deaf-question":
            if fault == "slow-disk" and entered == state["installed"]["passphrase"]:
                pending("opened", 35)
                return
            state["lines"] += 1 if fault == "echo" else 3
            if fault == "one-try":  # "maximum number of tries exceeded", and a shell
                state["page"] = "dead"
            elif entered == state["installed"]["passphrase"] and fault != "wrong-phrase":
                state["page"] = "greeter"
                state["lines"] -= 2
                if fault == "logged-in":  # Nobody typed a password, and there is a desktop.
                    state["page"] = "desktop"
                    tell("on: installed", "lost: greeter")
                elif fault != "asks-again":
                    # The firmware's last colors stand before the guest's first word.
                    tell("\x1b[0m\x1b[30m\x1b[2J\x1b[001;001H\x1b[37m\x1b[40mon: installed", "on: greeter")
        elif page == "greeter" and entered and "pending" not in state:
            if entered == state["installed"]["password"] and not (fault == "refuse-once" and not state.get("refused")):
                pending("desktop", 200 if fault == "slow-login" else 7)
            else:
                state["refused"] = True
                tell("on: refused")


def console(path, lines):
    """A picture of a console with that many lines of text, and a cursor that blinks."""
    width, height = 128, 400
    state["blink"] = not state.get("blink")
    rows = [bytes(1 + width * 3)] * height
    for line in range(lines):
        for y in range(line * 16 + 2, line * 16 + 12):
            rows[y] = b"\0" + b"\xaa" * 30 + bytes(width * 3 - 30)
    if state["blink"]:
        rows[lines * 16 + 14] = rows[lines * 16 + 15] = b"\0" + bytes(60) + b"\xaa" * 24 + bytes(width * 3 - 84)

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


def key(name, char=None):
    state["keys"] += 1
    if str(state["keys"]) in os.environ.get("LOST", "").split():
        return
    if state["page"] in ("question", "greeter") and char:
        state["typed"] = state.get("typed", "") + char
    elif char:
        type_in(char)
    else:
        press(name)


if sys.argv[1] == "start":
    start()
elif sys.argv[1] == "later":
    later()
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
            if rest == "screendump lines.png -f png":
                console(Path("lines.png"), state["lines"] if state["page"] in ("question", "greeter", "dead") else 0)
                continue
            assert rest == "screendump frame.png -f png", rest
            # What is typed at a console nobody reads from is on the screen.
            assert state["page"] != "question" or state.get("typed", "") == "", "a passphrase in a picture"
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
		INSTALL_TEST_KVM="$work/kvm" sh "${harness:-$repo/tests/boot}/install-test.sh" "$work/a vesper.iso" "$work/shots" >"$work/said" 2>&1 || status=$?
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
installed_with() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$SIM/installed" "$1"; }
# secrets_typed: both secrets of the last run, from what was typed in the installer.
secrets_typed() {
	python3 -I -c 'import json, sys
print(*json.load(open(sys.argv[1]))["secrets"], sep="\n")' "$SIM/state" >"$work/secrets"
	[ "$(wc -l <"$work/secrets")" -eq 2 ] || fail 'cannot tell what the secrets were'
}
# kept_secret: neither is in what the run printed, published or gave QEMU as arguments, nor
# packed in the published report.
kept_secret() {
	secrets_typed
	again=$((${again:-0} + 1))
	mkdir "$work/again-$again"
	python3 -I "$repo/tests/boot/publish.py" "$work/secrets" "$work/shots" "$work/again-$again" >/dev/null 2>&1 &&
		! grep -rqF -f "$work/secrets" "$work/shots" "$work/said" "$SIM"/args-*
}

passes 'a good image'
[ "$(installed_with passphrase | tr -d '\n' | wc -c | tr -d ' ')" = 16 ] && [ "$(installed_with password | tr -d '\n' | wc -c | tr -d ' ')" = 16 ] ||
	fail 'the passphrase or password was not typed whole'
[ "$(installed_with passphrase)" != "$(installed_with password)" ] || fail 'one secret for both'
# The installer refuses a word with several letters next to their neighbours in the alphabet.
printf '%s\n%s\n' "$(installed_with passphrase)" "$(installed_with password)" | python3 -I -c '
import sys
sys.exit(any(abs(ord(a) - ord(b)) < 2 for word in sys.stdin.read().split() for a, b in zip(word, word[1:])))' ||
	fail 'a password the installer could find too systematic'
[ -z "$(installed_with host)" ] || fail "changed the computer's suggested name"
installed_with login | grep -Eqx 't[a-z]{6}' || fail 'another account name'
for page in live installer location keyboard partitions encrypted users summary installed passphrase passphrase-refused login desktop; do
	set -- "$work/shots/"[0-9][0-9]-"$page.png"
	[ -s "$1" ] || fail "no screenshot of $page"
done
for file in timings live-status installed-status calamares live-serial installed-serial installed-profile; do
	[ -s "$work/shots/$file.txt" ] || fail "no $file.txt"
done
if grep -q "$(printf '\r')" "$work/shots/"*.txt; then fail 'carriage returns in the saved logs'; fi
[ -s "$SIM/args-2" ] || fail 'the second start left no arguments to look at'
kept_secret || fail 'a secret in the output or on the command line'
[ ! -e "$work/shots/reason.txt" ] || fail 'a good run gives a reason'
first=$(installed_with passphrase)
passes 'a second run'
[ "$(installed_with passphrase)" != "$first" ] || fail 'the same passphrase twice'

# Keys lost on the way, one a run (counted from the first): Alt+N, the choice of the disk,
# "Encrypt system", letters of the passphrase, a Tab between the account's fields, a letter
# and Enter at each question for the passphrase, and a letter at the login. INSTALL_TEST_LOST names others.
for key in ${INSTALL_TEST_LOST:-3 7 9 13 44 72 114 120 130 154}; do
	run LOST="$key"
	[ "$status" = 0 ] || { cat "$work/said" "$SIM/requests" >&2; fail "lost key $key"; }
done
# That Tab puts the password in the computer's name: no picture then, when one is due either.
passes 'a password in the wrong field' LOST=72 HURRY_LIVE=35

# typed_at PAGE: how often something was typed there.
typed_at() { grep -c "^$1: text" "$SIM/requests" || :; }

refused no-welcome 'did not come up with Welcome'
refused plain 'the plan on the Summary page is not the one asked for'
refused other-disk 'the plan on the Summary page is not the one asked for'
refused installer-fails 'the installer failed'
grep -q '^| .*Bad bootloader' "$work/said" || fail 'does not pass on what the installer said'
refused never-ends 'did not finish within 25 minutes'
refused qemu-dies 'QEMU ended by itself'
refused monitor-fails 'the monitor did not take'
refused fallback "did not start Vesper's own entry"
refused not-ticked '"Encrypt system" is not ticked from the start'
for fault in closed-boot luks1 swap-partition; do refused "$fault" 'the plan on the Summary page is not the one asked for'; done
refused no-question 'did not ask for the passphrase'
refused grub-asks 'GRUB asked for the passphrase too' 1
for fault in deaf-question echo one-try; do refused "$fault" 'it does not ask again after a wrong passphrase' 1; done
refused slow-disk 'the disk was not open 20 s after' 1
refused wrong-phrase 'was it refused' 1
[ "$(typed_at question)" = 3 ] || fail 'typed the passphrase more than once'
refused asks-again 'does it ask again?' 1
refused bad-check 'the installed system is not as it should be' 1
grep -Fq '| bad: sudo: sudo does not ask for the password' "$work/said" || fail 'does not say which check failed'
refused check-missing 'the check "encryption" did not answer exactly once' 1
refused check-twice 'the check "sudo" did not answer exactly once' 1
refused check-extra 'a check answered that is not on the list' 1
refused stays-on 'did not turn off' 3
passes 'a live system that waits for Enter' FAULT=wants-enter

# The password goes to the login screen only: not where somebody is logged in already, once if
# the desktop is slow, and again only when it was refused.
refused logged-in 'the guest waited in vain' 1
[ "$(typed_at desktop)" = 0 ] && [ "$(typed_at greeter)" = 0 ] || fail 'typed the password without a login screen'
passes 'a slow desktop' FAULT=slow-login
[ "$(typed_at greeter)" = 1 ] && [ "$(typed_at desktop)" = 0 ] || fail 'typed the password again though it was not refused'
passes 'a refused password' FAULT=refuse-once
[ "$(typed_at greeter)" = 2 ] || fail 'did not type a refused password again, once'

# A secret in what the installer or a check says, or in the packed journal: nowhere to be
# seen, and never a pass.
for leak in failure:calamares check:installed-status journal:installed-profile; do
	refused "leak-${leak%%:*}" 'could not be published as it is' 1
	kept_secret || fail "leak-${leak%%:*}: a secret got out"
	grep -q '^Kept back: ' "$work/shots/${leak#*:}.txt" || fail "leak-${leak%%:*}: nothing said about ${leak#*:}.txt"
done

# mutant MESSAGE FILE SED: the test with a mistake in FILE must not pass on a good image.
mutant() {
	mutants=$((${mutants:-0} + 1))
	harness=$work/boot-$mutants
	cp -R "$repo/tests/boot" "$harness"
	sed "$3" "$repo/tests/boot/$2" >"$harness/$2"
	! cmp -s "$repo/tests/boot/$2" "$harness/$2" || fail "mutant [$3] changed nothing"
	run HURRY=1
	harness=
	[ "$status" != 0 ] || fail "passes with the mistake [$3]"
	grep -Fq "$1" "$work/said" || { cat "$work/said" >&2; fail "mutant [$3]: wrong reason"; }
}
mutant 'the plan on the Summary page' install-test.sh '/-drive file=disk\.qcow2/d'
mutant '"Encrypt system" is not ticked from the start' install-test.sh 's/keys tab x backspace/keys tab backspace/'
mutant 'the plan on the Summary page' install-test.sh 's/^	shot encrypted$/	keys alt-c alt-c spc/'
mutant "did not start Vesper's own entry" install-test.sh 's/^\(	*\)start_machine installed /\1: >disk.qcow2; start_machine installed /'
mutant "did not start Vesper's own entry" install-test.sh 's/^\(	*\)start_machine installed /\1cp "$vars" vars.fd; start_machine installed /'
mutant 'did not come up with Welcome' install-test.sh '/-fw_cfg name=opt\/org\.vesper\.install-test/d'
mutant 'did not come up with Welcome' install-test.sh '/systemd\.extra-unit\./d'
mutant 'did not come up with Welcome' install-test.sh '/systemd\.unit-dropin\./d'
mutant 'the check "encryption" did not answer' install-guest.sh "s/^checks='\(.*\) encryption/checks='\1/"

# started OUTDIR [VARIABLE=VALUE]: only its first words, for what stops it at once.
started() {
	where=$1
	shift
	env PATH="$work/bin:$PATH" OVMF_DIR="$work/ovmf" INSTALL_TEST_KVM="$work/kvm" "$@" \
		sh tests/boot/install-test.sh "$work/a vesper.iso" "$where" >"$work/said" 2>&1
}
mkdir "$work/used"
echo x >"$work/used/old"
if started "$work/used"; then fail 'mixes its files with older ones'; fi
grep -q 'not empty' "$work/said" || fail 'does not say that OUTDIR is in use'
if started "$work/new" INSTALL_TEST_KVM="$work/none"; then fail 'starts without KVM'; fi
grep -q 'not made for software emulation' "$work/said" || fail 'does not say that it needs KVM'
echo 'PASS: install-test.sh: a good run, lost keys and what must stop it'

# ---- hmp.py ----
python3 -I - "$repo/tests/boot/hmp.py" "$work/hmp.sock" <<'PY'
import os
import socket
import subprocess
import sys
import threading
import time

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
                peer.sendall(line.rstrip(b"\n") + b"\r\n")
                if b"wrong" in line:
                    peer.sendall(b"unknown command: 'wrong'\r\n")
                while b"babble" in line:  # Never a prompt, never quiet.
                    try:
                        peer.sendall(b"still here\r\n")
                        time.sleep(0.01)
                    except OSError:
                        return
                peer.sendall(b"(qemu) ")


threading.Thread(target=monitor, daemon=True).start()


def send(text):
    got.clear()
    return subprocess.run([sys.executable, "-I", script, os.path.basename(path), str(os.getpid())], input=text,
                          text=True, capture_output=True)


done = send("keys alt-n tab\ntext aB3 -\ndo screendump frame.png -f png\n")
assert done.returncode == 0, done
assert got == ["sendkey alt-n", "sendkey tab", "sendkey a 20", "sendkey shift-b 20", "sendkey 3 20",
               "sendkey spc 20", "sendkey minus 20", "screendump frame.png -f png"], got
done = send("do wrong s3cret\nkeys tab\n")
assert done.returncode != 0 and "refused" in done.stderr, done
assert "s3cret" not in done.stderr and got == ["wrong s3cret"], (done, got)
for wrong in "text s3creté\n", "press s3cret\n":
    done = send(wrong)
    assert done.returncode != 0 and "s3cret" not in done.stdout + done.stderr, done
    assert not got, got
begun = time.monotonic()
done = send("do babble\n")
assert done.returncode != 0 and "in time" in done.stderr and time.monotonic() - begun < 20, done
PY
echo 'PASS: hmp.py sends keys one at a time and never repeats what it types'

# ---- install-guest.sh ----
guest=$work/guest
export GUEST_ROOT="$guest" GUEST_BIN="$work/guest-bin"
mkdir "$GUEST_BIN"
cat >"$GUEST_BIN/grep-fails" <<'SH'
#!/bin/sh
case ${GUEST_FAULT:-}:$1 in grep-fails:-rlF) exec "$GUEST_BIN/stub-grep" "$@" ;; esac
exec "$REAL_GREP" "$@"
SH
chmod +x "$GUEST_BIN/grep-fails"
ln -s grep-fails "$GUEST_BIN/grep"
REAL_GREP=$(command -v grep)
export REAL_GREP
cat >"$GUEST_BIN/stub" <<'SH'
#!/bin/sh
# The commands the checks use, for one made-up system. $GUEST_FAULT breaks one thing.
fault() { [ "${GUEST_FAULT:-}" = "$1" ]; }
tool=${0##*/}
tool=${tool#stub-}
case "$tool $*" in
'dpkg-query -W -f=${db:Status-Status} ${Package}\n')
    printf '%s\n' 'installed dpkg' 'config-files live-boot' 'not-installed calamares'
    if fault installer-left; then echo 'installed calamares'; fi
    if fault live-left; then echo 'installed live-boot-initramfs-tools'; fi
    ! fault no-dpkg ;;
'dpkg-query -W -f=${db:Status-Abbrev} ${Package}\n')
    printf '%s\n' 'ii  dpkg' 'rc  live-boot' 'hi  linux-image-amd64'
    if fault half; then echo 'iF  grub-efi-amd64'; fi
    ! fault no-dpkg ;;
'dpkg --audit') if fault audit; then echo 'packages are only half configured'; fi ;;
'apt-get check') ! fault apt ;;
'findmnt -nro SOURCE /') if fault no-findmnt; then exit 1; elif fault plain-root; then echo /dev/vda2; else echo /dev/mapper/luks-1; fi ;;
'findmnt -nro FSTYPE /boot/efi') echo vfat ;;
'findmnt -nro FSTYPE /boot') if ! fault no-boot; then echo ext4; fi ;;
'findmnt -nro SOURCE /boot') if fault closed-boot; then echo /dev/mapper/luks-2; else echo /dev/vda2; fi ;;
'findmnt -nro TARGET -T /swapfile') if fault swap-elsewhere; then echo /data; else echo /; fi ;;
'cryptsetup status /dev/mapper/luks-1') printf '%s\n' '/dev/mapper/luks-1 is active and is in use.' '  type:    LUKS2' '  device:  /dev/vda3' ;;
'cryptsetup luksDump /dev/vda3')
    ! fault no-header || exit 1
    if fault luks1; then echo 'Version:        1'; else printf 'LUKS header information\nVersion:       \t2\n'; fi
    if fault weak; then kind=pbkdf2; else kind=argon2id; fi
    printf 'Keyslots:\n  0: luks2\n\tPBKDF:      %s\n' "$kind"
    if fault two-keys; then printf '  1: luks2\n\tPBKDF:      argon2id\n'; fi
    printf 'Digests:\n  0: pbkdf2\n' ;;
'dmsetup table /dev/mapper/luks-1') echo "0 1 crypt aes-xts-plain64 :64:logon:x 0 254:3 32768$(fault no-discard || echo ' 1 allow_discards')" ;;
'lsinitramfs '*) echo cryptroot/crypttab; if fault key-in-initrd; then echo crypto_keyfile.bin; fi; ! fault no-lsinitramfs ;;
'busctl call '*' CanHibernate') if fault hibernates; then echo 's "yes"'; else echo 's "na"'; fi; ! fault no-logind ;;
'du -ckL '*) printf '12000\t/boot/vmlinuz-6.12\n110000\t/boot/initrd.img-6.12\n122000\ttotal\n' ;;
'df -kP '*) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda2 1992552 130000 %s 8%% /boot\n' "$(if fault full-boot; then echo 244000; else echo 1700000; fi)" ;;
'lsblk -ndo TYPE '*) case $3 in /dev/mapper/*) echo crypt ;; /dev/zram0) echo disk ;; *) echo part ;; esac ;;
'swapon --noheadings --raw --show=NAME')
    # Codex's case: the first question fails, and a later one would name a plain partition.
    if fault swapon-fails && [ ! -e "$GUEST_ROOT/asked" ]; then : >"$GUEST_ROOT/asked"; exit 1; fi
    if fault swapon-fails; then echo /dev/vda3; exit; fi
    echo /dev/zram0
    if fault plain-swap; then echo /dev/vda3; elif ! fault no-swap; then echo /swapfile; fi ;;
'journalctl '*) if fault asked-again; then echo 'Please unlock disk vda3_crypt'; elif fault journal-secret; then echo 'got word5ecret'; else echo 'nothing'; fi
    ! fault no-journal ;;
'grep -rlF '*) echo 'grep: /var/log/x: Input/output error' >&2; exit 2 ;; # only with the fault grep-fails
'efibootmgr ')
    ! fault no-efibootmgr || exit 1
    printf '%s\n' 'BootCurrent: 0003' 'BootOrder: 0003,0000' 'Boot0000* UiApp'
    if fault other-entry; then echo 'Boot0003* UEFI Misc Device'; else echo 'Boot0003* vesper HD(1,GPT)'; fi ;;
'debconf-show grub-efi-amd64')
    if fault debconf; then answer=true; else answer=false; fi
    echo "* grub2/force_efi_extra_removable: $answer" ;;
'runuser -u tester -- sudo -k -n true')
    ! fault free-sudo || exit 0
    if fault sudo-broken; then echo 'sudo: unable to resolve host' >&2; else echo 'sudo: a password is required' >&2; fi
    exit 1 ;;
"runuser -u tester -- sudo -k -S "*) read -r typed && [ "$typed" = word5ecret ] && ! fault no-sudo && echo 0 ;;
'runuser -u tester -- env '*) if fault user-unit; then echo 'x.service loaded failed'; fi
    ! fault no-user-bus || { echo 'Failed to connect to user scope bus' >&2; exit 1; } ;;
'timeout 180 systemctl is-system-running --wait') if fault unit; then echo degraded; else echo running; fi ;;
'systemctl --failed '*) echo 'y.service loaded failed failed' ;;
'pgrep -f /usr/share/vesper/welcome/Main.qml') if fault no-pgrep; then exit 3; fi; fault welcome ;;
'id -u tester') echo 1000 ;;
*) echo "unexpected: $tool $*" >&2; exit 99 ;;
esac
SH
chmod +x "$GUEST_BIN/stub"
ln -s stub "$GUEST_BIN/stub-grep"
for tool in dpkg-query dpkg apt-get findmnt lsblk swapon journalctl cryptsetup dmsetup lsinitramfs busctl du df efibootmgr debconf-show runuser timeout systemctl pgrep id; do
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
	touch "$guest/boot/initrd.img-6.12" "$guest/boot/vmlinuz-6.12"
	for file in shim grub mm fb; do echo "$file" >"$guest/boot/efi/EFI/vesper/${file}x64.efi"; done
	cp "$guest/boot/efi/EFI/vesper/"* "$guest/boot/efi/EFI/BOOT/"
	mv "$guest/boot/efi/EFI/BOOT/shimx64.efi" "$guest/boot/efi/EFI/BOOT/BOOTX64.EFI"
	echo shim >"$guest/usr/lib/shim/shimx64.efi.signed"
	# As efi-fallback writes it: checksum, and the name in capitals.
	(cd "$guest/boot/efi/EFI/BOOT" && for file in *; do
		sum=$(sha256sum <"$file")
		printf '%s %s\n' "${sum%% *}" "$(printf %s "$file" | tr '[:lower:]' '[:upper:]')"
	done) >"$guest/boot/efi/EFI/vesper/fallback.sha256"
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
	'encryption:swap on /dev/vda3, not on:plain-swap' 'encryption:no swap file is on:no-swap' 'encryption:asked for again:asked-again' \
	'encryption:/swapfile is not on:swap-elsewhere' 'encryption:not LUKS2:luks1' 'encryption:with Argon2id: pbkdf2:weak' \
	'encryption:with Argon2id: argon2id argon2id:two-keys' 'encryption:which space is free:no-discard' \
	'encryption:not a partition of its own:no-boot' 'encryption:not a plain partition:closed-boot' \
	'encryption:a key to the disk in:key-in-initrd' 'encryption:it would hibernate:hibernates' \
	'boot_files:two more kernels need 244000:full-boot' 'boot_files:the firmware started:other-entry' \
	'boot_files:GRUB updates:debconf' 'sudo:does not ask:free-sudo' 'sudo:does not take:no-sudo' \
	'units:the system is degraded:unit' 'units:failed in the session:user-unit' 'welcome:Welcome opened:welcome' \
	'no_secrets:in the journal:journal-secret'; do
	rest=${case#*:}
	bad "${case%%:*}" "${rest%:*}" "GUEST_FAULT=${rest##*:}"
done
# A question that gets no answer is not a good answer.
for case in 'installer_gone:cannot read the packages:no-dpkg' 'packages:cannot read the packages:no-dpkg' \
	'encryption:cannot list the swap:swapon-fails' 'encryption:cannot tell where / is:no-findmnt' \
	'encryption:cannot read how /dev/vda3:no-header' 'encryption:cannot read:no-lsinitramfs' 'encryption:cannot ask:no-logind' \
	'encryption:cannot read the journal:no-journal' 'no_secrets:cannot read the journal:no-journal' \
	'no_secrets:Input/output error:grep-fails' 'units:do not answer:no-user-bus' 'sudo:fails without asking:sudo-broken' \
	"boot_files:cannot read the firmware's entries:no-efibootmgr" 'welcome:cannot tell:no-pgrep'; do
	rest=${case#*:}
	new_guest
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
broken boot_files 'the record is not of' 'echo 5 >>boot/efi/EFI/vesper/fallback.sha256'
broken boot_files 'the record is not of' "printf '%s\\n' 1 2 3 4 >boot/efi/EFI/vesper/fallback.sha256"
broken boot_files 'the record is not of' 'sed "s/FBX64/MMX64/" boot/efi/EFI/vesper/fallback.sha256 >r; mv r boot/efi/EFI/vesper/fallback.sha256'
broken boot_files 'a refresh fails' 'echo "exit 1" >usr/lib/vesper/efi-fallback'
broken boot_files 'without an update says' 'echo "echo updated" >usr/lib/vesper/efi-fallback'
broken boot_files 'changed something' "echo 'echo x >>\"\$GUEST_ROOT/boot/efi/EFI/BOOT/fbx64.efi\"' >usr/lib/vesper/efi-fallback"
broken packages 'still a package source' "echo 'deb [trusted=yes] file:/run/live/medium trixie main' >etc/apt/sources.list.d/m.list"
broken no_secrets 'there is no /var/log' 'mv var/log var/logs'
broken encryption 'no initrd' 'mv boot/initrd.img-6.12 boot/other'
broken encryption 'in /crypto_keyfile.bin' 'touch crypto_keyfile.bin'
broken installer_gone '/usr/lib/vesper/disk-unlock' 'touch usr/lib/vesper/disk-unlock'
broken identity 'cannot read the kernel' ': >proc/cmdline'
broken packages 'no Debian' ': >etc/apt/sources.list'
broken welcome 'counts as seen' 'mkdir home/tester/.config; echo Shown=1 >home/tester/.config/vesper-welcomerc'
echo 'PASS: install-guest.sh notices each fault in a made-up system'

# ---- install-files.sh ----
files() { printf '%s\n' "$@" | sh tests/boot/install-files.sh; }
if files README.md src/vesper-search/src/live.rs tests/shell/dualboot_test.sh >/dev/null; then fail 'install-files.sh: other files'; fi
for file in config/includes.chroot/usr/share/vesper/welcome/Main.qml config/includes.chroot/usr/local/bin/vesper-welcome \
	config/includes.chroot/usr/lib/systemd/system/vesper-boot-profile.service config/includes.chroot/usr/lib/vesper/raise-window \
	tests/boot/publish.py; do
	[ -e "$file" ] || case $file in *welcome*) [ -d src/vesper-welcome ] ;; *) false ;; esac || fail "$file has moved: tell install-files.sh"
	[ "$(files "$file")" = "$file" ] || fail "install-files.sh leaves out $file"
done
# Against a base, in a small repository of its own.
(
	unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
	mkdir "$work/branch"
	cd "$work/branch"
	commit() { git add -A && git -c user.name=x -c user.email=x@example.invalid commit -q --allow-empty -m "$1"; }
	mkdir -p auto docs
	git init -q
	commit one
	git branch base
	echo x >docs/x
	commit two
	if sh "$repo/tests/boot/install-files.sh" base; then exit 1; fi
	echo x >auto/config
	commit three
	[ "$(sh "$repo/tests/boot/install-files.sh" base)" = auto/config ] || exit 1
	sh "$repo/tests/boot/install-files.sh" no-such-commit 2>/dev/null | grep -q "can't compare"
) || fail 'install-files.sh BASE'
if : | sh tests/boot/install-files.sh; then fail 'install-files.sh: no files'; fi
[ "$(files README.md config/hooks/live/0400-installer.hook.chroot)" = config/hooks/live/0400-installer.hook.chroot ] ||
	fail 'install-files.sh must name the installer hook'
[ "$(files src/vesper-branding/debian/control)" ] || fail 'install-files.sh leaves out the package with the boot files'
# By name, and hooks and package scripts by what they run.
{
	git ls-files auto config src | sed 's,^config/hooks/live/,config/hooks/,' |
		grep -E 'grub|efi[-_/.]|initramfs|crypt|disk-unlock|sleep\.conf|calamares|vesper-install$|sddm|plymouth|sudoers|pam\.d|/live/|bootloaders|package-lists' |
		sed 's,^config/hooks/,config/hooks/live/,'
	grep -lE '^[^#]*(update-initramfs|update-grub|grub-install|cryptsetup)' config/hooks/live/* src/*/debian/post*
} | sort -u >"$work/matter"
[ "$(wc -l <"$work/matter")" -gt 25 ] || fail 'the list of files that matter is too short to be right'
sh tests/boot/install-files.sh <"$work/matter" >"$work/covered"
diff "$work/matter" "$work/covered" || fail 'install-files.sh leaves out the files above'
flow=.github/workflows/build-iso.yml
[ "$(grep -c "needs.check.outputs.install == 'yes'" "$flow")" = 5 ] && grep -q 'sh tests/boot/install-files.sh' "$flow" ||
	fail 'build-iso.yml must ask install-files.sh'
echo 'PASS: install-files.sh covers the installer, the boot loader and the login'
