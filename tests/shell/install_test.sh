#!/bin/sh
# install_test.sh
#
# tests/boot/install-test.sh against a made-up machine: a stand-in for QEMU, and one for the
# monitor that plays the firmware, GRUB, Calamares' pages and the guest's answers. It behaves
# as Calamares 3.3.14 did when the same keys were tried on it: what is logged when, which keys
# do nothing, and how matching passphrases differ between Erase and Alongside. It has only what
# QEMU's own arguments give it: the installation is written to that disk, the boot entry to
# those firmware settings, and the guest runs the script it was handed. The clock is made up
# too. Then hmp.py on a socket, install-guest.sh's checks on made-up systems, and
# install-files.sh.
#
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
work=$(mktemp -d)
work=$(CDPATH='' cd "$work" && pwd -P)
simulator=
cleanup() {
    if [ -n "$simulator" ]; then
        kill "$simulator" 2>/dev/null || :
        wait "$simulator" 2>/dev/null || :
    fi
    rm -rf "$work"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work" SIM="$work/sim" PYTHONDONTWRITEBYTECODE=1
REAL_PYTHON=$(command -v python3)
export REAL_PYTHON GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

mkdir "$work/bin" "$work/ovmf"
echo code >"$work/ovmf/OVMF_CODE_4M.fd"
echo vars >"$work/ovmf/OVMF_VARS_4M.fd"
echo iso >"$work/a vesper.iso"
: >"$work/kvm"
# Requests are synchronous. Keep the simulator's interpreter warm across keystrokes.
cat >"$work/bin/python3" <<'SH'
#!/bin/sh
if [ "$1" != -I ] || [ "${2:-}" != "$SIM/machine.py" ]; then exec "$REAL_PYTHON" "$@"; fi
reply=output
case $3 in
start) request=start; reply=started ;;
later) request=later ;;
*) IFS= read -r request || exit 1 ;;
esac
printf '%s\n%s\n' "$PWD" "$request" >"$SIM/input"
IFS= read -r answer <"$SIM/$reply" && [ "$answer" = ok ]
SH
cat >"$work/bin/date" <<'SH'
#!/bin/sh
[ "$*" = +%s ] || exit 1
read -r now <"$SIM/clock" && echo "$now"
SH
cat >"$work/bin/sleep" <<'SH'
#!/bin/sh
# HURRY: time flies in the runs that only wait for a time limit. HURRY_LIVE: only at first.
if [ -n "${HURRY_LIVE:-}" ] && [ ! -e "$SIM/second" ]; then HURRY=$HURRY_LIVE; fi
read -r now <"$SIM/clock"
now=$((now + $1 * ${HURRY:-1}))
echo "$now" >"$SIM/clock"
# What the machine does by itself after a while.
if [ -e "$SIM/pending" ] && read -r due <"$SIM/pending" && [ "$now" -ge "$due" ]; then
    python3 -I "$SIM/machine.py" later
fi
SH
cat >"$work/bin/qemu-img" <<'SH'
#!/bin/sh
case "$*" in
'create -q -f qcow2 disk.qcow2 40G') : >disk.qcow2 ;;
'convert -O qcow2 disk.img disk.qcow2') cp "$4" "$5" ;;
*) exit 1 ;;
esac
SH
cat >"$work/neighbour" <<'SH'
set -eu
[ "${FAULT:-}" != maker ]
old=
if [ "$1" = --old ]; then old=', "old": true'; shift; fi
letter='letter ab12cd'
sum=d93c82b5e13a16dc5149d4ce8dd2fa3be48270a0a2831a881fbc1570f002f40e
printf '{"neighbour": ["%s", "%s"]%s}\n' "$letter" "$sum" "$old" >"$1"
echo "neighbour_table='stand-in'" >"$2"
printf '%s\n' "$letter" "$sum" >"$3"
SH
# Starts, says what the firmware and the guest say first, and runs until the monitor ends it.
cat >"$work/bin/qemu-system-x86_64" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >"$SIM/args.new"
python3 -I "$SIM/machine.py" start || exit 9
IFS= read -r code <"$SIM/power" || exit 9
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
import subprocess
import sys
import traceback
import zlib
from pathlib import Path

sim = Path(os.environ["SIM"])
fault = os.environ.get("FAULT", "")
state_file = sim / "state"
state = {"keys": 0, "starts": 0}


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
    state["powered"] = True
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
    network = (options(args, "-nic") or ["user"])[0]
    assert network == "none" if live or state["starts"] >= 3 else "restrict=on" in network, network
    installed = json.loads(Path(state["disk"]).read_text() or "null") if state["disk"] else None
    entry = bool(state["nvram"]) and "vesper" in Path(state["nvram"]).read_text()
    state["beside"] = installed and installed.get("neighbour")
    state["alongside"] = state["beside"] and fault != "erase-only"
    state["old"] = bool(installed and installed.get("old"))  # and an old Linux, vda5
    state["choice"] = "Alongside" if state["alongside"] else "Erase"
    state["picked"] = False
    state["tablet"] = ("virtio-tablet-pci" in options(args, "-device")
                       and "unix:live.qmp,server=on,wait=off" in options(args, "-qmp"))
    state.update(page="app" if live else "question", lines=1, focus="", fields={}, encrypt=False, selected=False, typed="",
                 confirmed=False, chosen=False, popup=False, guest=bool(guest), installed=installed,
                 checks=[], report="opt/org.vesper.boot-profile" in given)
    state["says_reader"] = "say 'on: reader'" in guest
    state["told_reader"] = "\nreader=on\n" in "\n" + guest
    if state["starts"] == 2 and guest:
        # Source the delivered script with its actual values, keeping those off the command line.
        state["checks"] = subprocess.check_output(
            ["sh"], input=guest + '\nprintf "%s" "$checks $logins"', env={**os.environ, "GUEST_ROOT": str(sim)},
            text=True).split()
    if live:
        write("serial", 'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00005 " from PciRoot(0x0)')
        tell("on: live", *(["again: live"] if fault == "second-login" else []),
             *(["on: welcome"] if fault != "no-welcome" else []))
        return
    if not installed or not installed.get("password"):
        write("serial", "BdsDxe: No bootable option or device was found.")
        state["page"] = "dead"
        return
    vesper = '"vesper" from HD(1,GPT,0F2C,0x1000,0x96000)/\\EFI\\vesper\\shimx64.efi'
    other = '"UEFI Misc Device" from PciRoot(0x0)/Pci(0x4,0x0)'
    if state["starts"] >= 3 and not state["beside"]:
        # Without an entry it starts EFI/BOOT, and that makes a new one.
        if state["starts"] == 3:
            write("serial", "BdsDxe: starting Boot0001 " + (vesper if entry else other))
            if fault != "not-restored":
                Path(state["nvram"]).write_text("vesper")
            if fault == "forgotten-hang":
                state["lines"] = 0
            if fault == "forgotten-dead":  # Some text, and nobody asks.
                state["page"] = "dead"
        else:
            name = "debian" if fault == "debian-entry" else "vesper"
            write("serial", "BdsDxe: starting Boot0002 " + (vesper.replace('"vesper"', f'"{name}"') if entry else other))
        return
    if state["starts"] >= 3:
        phase = {3: "menu", 4: "forgotten"}[state["starts"]]
        if fault == phase + "-entry":
            entry = not entry
        write("serial", "BdsDxe: starting Boot0003 " + (vesper if entry else other))
        if fault == phase + "-fallback":
            write("serial", "BdsDxe: starting Boot0002 " + other)
        if state["beside"] and fault != phase + "-hang":
            letter, checksum = state["beside"]
            write("serial", "letter wrong" if fault == phase + "-letter" else letter,
                  ("0" * 64 if fault == phase + "-checksum" else checksum) + "  /pictures.bin")
            off()
        return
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
    due = int((sim / "clock").read_text()) + seconds
    (sim / "pending").write_text(f"{due}\n")


def later():
    what = state.pop("pending")
    (sim / "pending").unlink()
    if what == "opened":
        state["lines"] += 1
        return
    if what == "users":
        log("WARNING: libpwquality error -20 No password supplied ")
        return
    if what == "desktop":
        state["page"] = "desktop"
        tell("on: desktop")
        pending("checks", 30)
        return
    answers = ["ok: " + check for check in state["checks"]]
    if state["told_reader"] != bool(state.get("reader")):
        answers[answers.index("ok: screen_reader")] = "bad: screen_reader: not as during the installation"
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
    if fault == "missing-neighbour":
        answers.remove("ok: neighbour")
    if fault == "bad-neighbour":
        answers[answers.index("ok: neighbour")] = "bad: neighbour: changed partition"
    if fault == "alignment":
        tell("| not aligned: /sys/class/block/vda5/start 12345")
    tell(*answers)
    if state["report"]:
        journal = "sudo: " + (state["installed"]["password"] if fault == "leak-journal" else "nothing") + "\n"
        packed = base64.encodebytes(gzip.compress(journal.encode() * 9)).decode().splitlines()
        write("third", "== journal.gz.b64", *packed, "== end", "== vesper-boot-profile done")
    tell("on: end")
    if fault != "stays-on":
        off()


def off(code=0):
    if state.pop("powered", False):
        state["exit_code"] = code


def plan():
    rows = [("", "unknown", "unknown", "false"), ("/boot/efi", "fat32", "fat32", "true"),
            ("/boot", "ext4", "luks2" if fault == "closed-boot" else "ext4", "true"),
            ("/", "ext4", {"plain": "ext4", "luks1": "luks"}.get(fault, "luks2" if state["confirmed"] else "ext4"), "true")]
    if fault == "swap-partition":
        rows.append(("", "linuxswap", "luks2", "true"))
    devices = [""] * len(rows)
    if state["alongside"]:
        devices = ["/dev/vda1", "/dev/vda2", "/dev/vda3", "", "", "/dev/vda4"]
        rows = [("/boot/efi", "fat32", "fat32", "true" if fault == "format-efi" else "false"),
                ("", "unknown", "unknown", "false"),
                ("/data" if fault == "mount-ntfs" else "", "ntfs", "ntfs", "false"),
                *rows[2:], ("", "ntfs", "ntfs", "true" if fault == "format-ntfs" else "false")]
        if fault == "other-efi":
            devices[0] = "/dev/vda4"
    log(f"Summary for Partition 1 Config::{state['choice']} ", "Building partition information map ",
        '.. partitions on "%s" ' % ("/dev/vda" if state["disk"] and fault != "other-disk" else "/dev/sda"))
    for device, (mount, fs, name, claimed) in zip(devices, rows):
        log(f'..  mapping for "{device}" "Partition" ')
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
        if state["choice"] == "Replace" and state["picked"] and state["confirmed"]:
            log('doReplacePartition for device "/dev/vda5" ')
            state["deaf"] = True
        elif state["alongside"]:
            if not state["picked"]:
                log("No partition selected for alongside or replace ")
            elif not state["confirmed"]:
                log("No passphrase provided or passphrase mismatch. ")
        elif state["confirmed"]:
            log('InstallChoice Config::Erase "erase" ')
            state["deaf"] = True  # until this request is over
        else:
            log("No passphrase provided or passphrase mismatch. ")


def chosen():
    log(f'InstallChoice Config::{state["choice"]} "{state["choice"].lower()}" ')


ORDER = {"partitions": ["disks", "first-choice", "bar", "size", "after"], "encrypt": ["encrypt", "pass1", "pass2"],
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
        if name == "meta_l-alt-s":  # The screen reader, on and off again.
            state["reader"] = not state.get("reader") and fault != "no-reader"
            if state["reader"] and state["says_reader"]:
                tell("on: reader")
        elif name == "tab":
            state["focus"] = "install"
        elif name == "ret" and state["focus"] == "install":
            state["page"] = "welcome"
            tell("on: calamares", *({"silent": [], "unread": ["lost: read-aloud"]}.get(fault, ["on: read-aloud"])))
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
        elif page == "partitions" and state.get("chosen") and (not state["alongside"] or state["picked"]) and (state.get("confirmed") or not state["encrypt"]):
            state.update(page="users", focus="name", fields=dict(state["fields"]))
            if fault == "slow-users" and not state.get("slow"):
                state["slow"] = True
                pending("users", 45)
            else:
                log("WARNING: libpwquality error -20 No password supplied ")
            if state["choice"] == "Alongside":
                log(f'Install alongside leaves {state["size"]} bytes for "/dev/vda3" ')
        elif page == "partitions" and state["alongside"]:
            type_in("n")
        elif page == "users" and state["fields"].get("word1") and state["fields"]["word1"] == state["fields"].get("word2"):
            state["page"] = "summary"
            state["secrets"] = [state["fields"]["pass1"], state["fields"]["word1"]]
            state["host"] = state["fields"].get("host", "")
            plan()
    elif name == "alt-b" and page == "users":
        state["page"] = "partitions"
        if state["choice"] == "Alongside":  # "Replace" keeps its partition too, and says nothing.
            chosen()
            state["picked"] = fault != "forgets"  # as Calamares did before our patch
            if fault == "forgets-size":
                state["size"] = 33000000000
            if state["picked"]:
                log('itemToResize: "/dev/vda3" ', "Partition selected for Alongside. ")
    elif name == "alt-v" and page == "partitions":
        state["focus"] = "disks"
    elif name == "alt-c" and page == "partitions" and state.get("chosen"):
        state["focus"] = "encrypt" if state["focus"] == "cancel" else "cancel"
    elif name == "spc":
        if page == "keyboard":
            state["popup"] = True
        elif state["focus"] == "first-choice":
            state["encrypt"] = state["encrypt"] or (not state["chosen"] and fault != "not-ticked")
            state["chosen"] = True
            chosen()
        elif state["focus"] == "encrypt":
            state.update(encrypt=not state["encrypt"], confirmed=False)
            state["fields"].update(pass1="", pass2="")
        elif state["focus"] == "cancel":
            state["popup"] = True
    elif name == "right" and page == "partitions" and state["focus"] == "bar" and state["choice"] == "Alongside" and state["alongside"]:
        if fault != "deaf-bar":
            state.update(picked=True, size=33000000000)
            log(f'itemToResize: "/dev/vda{4 if fault == "wrong-part" else 3}" ', "Partition selected for Alongside. ")
            if not state["confirmed"]:
                log("No passphrase provided or passphrase mismatch. ")
    elif name == "pgdn" and page == "partitions" and state["focus"] == "size" and state["picked"]:
        if fault != "deaf-size":
            state["size"] -= 10 << 30
            log(f'The keyboard chose {state["size"]} bytes ')
    elif name == "down" and state["focus"] == "first-choice" and state["chosen"] and state["alongside"]:
        if fault != "no-replace":
            state["choice"] = "Replace"
        chosen()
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
            wrote = {"neighbour": state["beside"] if state["alongside"] else None, "passphrase": state["fields"].get("pass1"), "password": state["fields"]["word1"],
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
    missed = ((char and fault == "drop-" + state["focus"] and state["page"] == "partitions") or
              (name == "tab" and fault == "drop-bar-tab" and state["focus"] == "first-choice" and state["chosen"]) or
              (name == "tab" and fault == "drop-size-tab" and state["focus"] == "bar") or
              (name in ("right", "pgdn") and fault == "drop-" + name) or
              (name == "tab" and fault == "drop-user-tab" and state["page"] == "users" and state["focus"] == "login"))
    if missed and not state.get("dropped"):
        state["dropped"] = True
        return
    if str(state["keys"]) in os.environ.get("LOST", "").split() or state.get("no-keys"):
        return
    if state["page"] in ("question", "greeter") and char:
        state["typed"] = state.get("typed", "") + char
    elif char:
        type_in(char)
    else:
        press(name)


def simulate(request):
    if request == "start":
        start()
    elif request == "later":
        later()
    else:
        kind, _, rest = request.partition(" ")
        with open(sim / "requests", "a") as out:
            out.write(f"{state['page']}: {kind} {rest if kind != 'text' else len(rest)}\n")
        state["deaf"] = False
        if fault == "monitor-fails" and state["page"] == "location":
            sys.exit("hmp: made up")
        if kind == "keys":
            for name in rest.split():
                key(name)
        elif kind == "click":
            x, y = map(int, rest.split())
            height = {"high-bar": 519, "low-bar": 539}.get(fault, 529)
            if state["choice"] != "Replace":
                return
            height -= 19
            if state["picked"]:
                return  # The same partition again is no change.
            if (state["page"] == "partitions" and state["chosen"] and state["alongside"] and state["tablet"]
                    and fault != "miss-bar" and 375 <= x <= 1135 and abs(y - height) <= 3):
                state["picked"] = True
                part = 4 if fault == "wrong-part" else 3 if not state["old"] or x < 770 or fault == "short-bar" else 5
                log(f'doReplacePartition for device "/dev/vda{part}" ')
                state["no-keys"] = fault == "no-keys"
                if not state["confirmed"]:
                    log("No passphrase provided or passphrase mismatch. ")
        elif kind == "text":
            for char in rest:
                key(None, char)
        else:
            if rest == "screendump lines.png -f png":
                console(Path("lines.png"), state["lines"] if state["page"] in ("question", "greeter", "dead") else 0)
                return
            assert rest == "screendump frame.png -f png", rest
            # What is typed at a console nobody reads from is on the screen.
            assert state["page"] != "question" or state.get("typed", "") == "", "a passphrase in a picture"
            words = [state["fields"].get(name) for name in ("word1", "pass1")]
            shown = [state["fields"].get(name) for name in ("name", "login", "host")]
            assert state["page"] != "users" or not set(filter(None, words)) & set(shown), "a password in a picture"
            Path("frame.png").write_text("picture of " + state["page"])
# Keep each pipe open across requests. In particular, a client reading the next
# reply must never see EOF left over from the previous writer. QEMU has its own
# reply pipe because a timed screenshot can arrive while QEMU starts.
def pipe(name):
    return os.open(sim / name, os.O_RDWR)

requests = os.fdopen(pipe("input"), "r")
responses = pipe("output")
started = pipe("started")
power = pipe("power")
while True:
    directory = requests.readline().rstrip("\n")
    request = requests.readline().rstrip("\n")
    os.chdir(directory)
    try:
        simulate(request)
        state_file.write_text(json.dumps(state))
        answer = b"ok\n"
    except (Exception, SystemExit):
        traceback.print_exc()
        answer = b"error\n"
    os.write(started if request == "start" else responses, answer)
    if "exit_code" in state:
        os.write(power, f"{state.pop('exit_code')}\n".encode())

PY

# run [VARIABLE=VALUE...]: the whole test. Sets $status; its messages are in $work/said.
run() {
	rm -rf "$SIM" "$work/shots"
	mkdir "$SIM"
	cp "$work/machine.py" "$SIM/"
	echo 1000 >"$SIM/clock"
	mkfifo "$SIM/input" "$SIM/output" "$SIM/started" "$SIM/power"
    env FAULT= LOST= "$@" "$REAL_PYTHON" -I "$SIM/machine.py" >"$SIM/machine.log" 2>&1 &
    simulator=$!
    status=0
	env PATH="$work/bin:$PATH" OVMF_DIR="$work/ovmf" INSTALL_TEST_HMP="$SIM/machine.py" FAULT= LOST= "$@" \
		INSTALL_TEST_NEIGHBOUR="$work/neighbour" INSTALL_TEST_KVM="$work/kvm" sh "${harness:-$repo/tests/boot}/install-test.sh" ${beside:+--beside} ${replace:+--replace} "$work/a vesper.iso" "$work/shots" >"$work/said" 2>&1 || status=$?
	kill "$simulator"
	wait "$simulator" 2>/dev/null || :
	simulator=
	[ -z "$(find "$work" -mindepth 1 -maxdepth 1 -name 'tmp.*')" ] || fail 'left its temporary files'
	# The test goes on without a picture that fails, so the made-up machine's word counts.
	if grep '^AssertionError: .* in a picture' "$SIM/machine.log" >&2; then fail 'took a picture that shows a secret'; fi
}
passes() {
	what=$1
	shift
	run "$@"
	[ "$status" = 0 ] || { cat "$work/said" "$SIM/machine.log" "$SIM/requests" >&2; fail "$what: did not pass"; }
	grep -q 'result: pass' "$work/said" || fail "$what: does not say that it passed"
}
# refused FAULT MESSAGE [HURRY]
refused() {
	run FAULT="$1" HURRY="${3:-9}"
	[ "$status" != 0 ] || fail "passes with the fault $1"
	grep -Fq "$2" "$work/said" || { cat "$work/said" >&2; fail "$1: wrong reason"; }
}
installed_with() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$SIM/installed" "$1"; }
# The live session began twice: passes, and says so.
second_login() {
	passes 'a second login' FAULT=second-login
	grep -q 'a second one began' "$work/said" || fail 'says nothing about a second login'
}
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

screenshots() {
for page in live installer location keyboard partitions encrypted users summary installed passphrase passphrase-refused login desktop; do
	set -- "$work/shots/"[0-9][0-9]-"$page.png"
	[ -s "$1" ] || fail "no screenshot of $page"
done
}

good_image() {
passes 'a good image'
screenshots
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

}

# Keys lost on the way, one a run (counted from the first): Alt+N, the choice of the disk,
# "Encrypt system", letters of the passphrase, a Tab between the account's fields, a letter
# and Enter at each question for the passphrase, and a letter at the login. INSTALL_TEST_LOST names others.
lost_key() {
    key=$1
    run LOST="$key"
    [ "$status" = 0 ] || { cat "$work/said" "$SIM/machine.log" "$SIM/requests" >&2; fail "lost key $key"; }
}

# typed_at PAGE: how often something was typed there.
typed_at() { grep -c "^$1: text" "$SIM/requests" || :; }

installer_fails() {
	refused installer-fails 'the installer failed'
	grep -q '^| .*Bad bootloader' "$work/said" || fail 'does not pass on what the installer said'
}
wrong_phrase() {
	refused wrong-phrase 'was it refused' 1
	[ "$(typed_at question)" = 3 ] || fail 'typed the passphrase more than once'
}
bad_check() {
	refused bad-check 'the installed system is not as it should be' 1
	grep -Fq '| bad: sudo: sudo does not ask for the password' "$work/said" || fail 'does not say which check failed'
}
logged_in() {
	refused logged-in 'the guest waited in vain' 1
	[ "$(typed_at desktop)" = 0 ] && [ "$(typed_at greeter)" = 0 ] || fail 'typed the password without a login screen'
}
slow_desktop() {
	passes 'a slow desktop' FAULT=slow-login
	[ "$(typed_at greeter)" = 1 ] && [ "$(typed_at desktop)" = 0 ] || fail 'typed the password again though it was not refused'
}
refused_password() {
	passes 'a refused password' FAULT=refuse-once
	[ "$(typed_at greeter)" = 2 ] || fail 'did not type a refused password again, once'
}
leak_case() {
	leak=$1
	refused "leak-${leak%%:*}" 'could not be published as it is' 1
	kept_secret || fail "leak-${leak%%:*}: a secret got out"
	grep -q '^Kept back: ' "$work/shots/${leak#*:}.txt" || fail "leak-${leak%%:*}: nothing said about ${leak#*:}.txt"
}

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
# started OUTDIR [VARIABLE=VALUE]: only its first words, for what stops it at once.
started() {
	where=$1
	shift
	env PATH="$work/bin:$PATH" OVMF_DIR="$work/ovmf" INSTALL_TEST_KVM="$work/kvm" "$@" \
		sh tests/boot/install-test.sh "$work/a vesper.iso" "$where" >"$work/said" 2>&1
}
startup() {
mkdir "$work/used"
echo x >"$work/used/old"
if started "$work/used"; then fail 'mixes its files with older ones'; fi
grep -q 'not empty' "$work/said" || fail 'does not say that OUTDIR is in use'
if started "$work/new" INSTALL_TEST_KVM="$work/none"; then fail 'starts without KVM'; fi
grep -q 'not made for software emulation' "$work/said" || fail 'does not say that it needs KVM'
echo 'PASS: install-test.sh: a good run, lost keys and what must stop it'

}

monitor_test() {
    (cd "$work" && python3 -I - "${harness:-$repo/tests/boot}/hmp.py" "$1" <<'PY'
from contextlib import contextmanager
import json
import os
import queue
import socket
import subprocess
import sys
import threading
import time

script, mode = sys.argv[1:]
path = "live.sock"
endpoint = path if mode == "hmp" else "live.qmp"
server = socket.socket(socket.AF_UNIX)
pairs = queue.Queue()
try:
    server.bind(endpoint)
except PermissionError:
    # Some macOS sandboxes permit connected Unix sockets but deny filesystem listeners.
    server.close()
    server = None
else:
    server.listen()
    if mode == "qmp":
        server.settimeout(4)

def accept():
    return server.accept()[0] if server else pairs.get(timeout=15)

@contextmanager
def client():
    args = [sys.executable, "-I", script, path, str(os.getpid())]
    if server:
        yield args, {}
        return
    peer, child = socket.socketpair()
    pairs.put(peer)
    # Only replace connect. Check the requested address and use the connected descriptor.
    connect = """
import os, runpy, socket, sys
fd, endpoint = int(sys.argv[1]), sys.argv[2]
def connect(self, address):
    assert self.family == socket.AF_UNIX and address == endpoint, address
    os.dup2(fd, self.fileno())
socket.socket.connect = connect
sys.argv = sys.argv[3:]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
    with child:
        yield [*args[:2], "-c", connect, str(child.fileno()), endpoint, *args[2:]], {"pass_fds": (child.fileno(),)}

got = []

def monitor():
    while True:
        peer = accept()
        with peer, peer.makefile("rb") as lines:
            try:
                peer.sendall(b"QEMU 10.0 monitor - type 'help' for more information\r\n(qemu) ")
            except BrokenPipeError:
                continue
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


def send(text):
    got.clear()
    with client() as (cmd, options):
        return subprocess.run(cmd, input=text, text=True, capture_output=True, timeout=20, **options)

def check_hmp():
    threading.Thread(target=monitor, daemon=True).start()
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

def packet(peer, value):
    peer.sendall(json.dumps(value).encode() + b"\r\n")

def click(x, y, expected, fault=None):
    with client() as (cmd, options), subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options) as child:
        try:
            child.stdin.write(f"click {x} {y}\n".encode())
            child.stdin.close()
            peer = accept()
            with peer, peer.makefile("rb") as replies:
                peer.settimeout(4)
                packet(peer, {"status": "ready"} if fault == "greeting" else {"QMP": {}})
                for index, want in enumerate(expected):
                    line = replies.readline()
                    assert line and json.loads(line) == want, (index, line, want)
                    packet(peer, {"event": "RESUME"})
                    if fault == "error" and index == 1:
                        packet(peer, {"error": {"class": "GenericError", "desc": "refused"}})
                        break
                    packet(peer, {"return": {}})
                code = child.wait(timeout=4)
                peer.setblocking(False)
                assert not replies.readline(), "unexpected extra request"
            error = child.stderr.read().decode()
            if fault:
                assert code and ("refused" if fault == "error" else "not QEMU") in error, error
            else:
                assert code == 0, error
        finally:
            child.kill()

def sequence(x, y):
    move = [{"type": "abs", "data": {"axis": axis, "value": at}} for axis, at in (("x", x), ("y", y))]
    steps = [move] + [[{"type": "btn", "data": {"button": "left", "down": down}}] for down in (True, False)]
    return [{"execute": "qmp_capabilities"}] + [
        {"execute": "input-send-event", "arguments": {"events": step}} for step in steps]

if mode == "hmp":
    check_hmp()
else:
    click(600, 549, sequence(15372, 22514))
    click(1279, 799, sequence(32767, 32767))
    click(0, 0, sequence(0, 0), "error")
    click(0, 0, [], "greeting")
    for point in ("1280 0", "0 800", "-1 20", "50 -1"):
        with client() as (cmd, options):
            done = subprocess.run(cmd, **options, input="click " + point + "\n", text=True, capture_output=True, timeout=4)
        assert done.returncode and "not on the screen" in done.stderr, done
PY
    )
}

guest_setup() {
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
'findmnt -nro SOURCE /') if fault no-findmnt; then exit 1; elif fault plain-root; then echo /dev/vda2; elif fault long-name; then echo /dev/mapper/luks-1; else echo /dev/mapper/Vesper; fi ;;
"apt-mark showmanual"*) echo vesper-desktop; if fault all-wanted; then echo vesper-theme; fi; ! fault no-marks ;;
'apt-get -s autoremove') if fault leftover; then echo 'Remv liba [1]'; fi; ! fault no-plan ;;
'findmnt -nro FSTYPE /boot/efi') echo vfat ;;
'findmnt -nro FSTYPE /boot') if ! fault no-boot; then echo ext4; fi ;;
'lsblk -ndpo PKNAME /dev/vda5') echo /dev/vda ;;
'sfdisk --dump /dev/vda') cat "$GUEST_ROOT/dump" ;;
'mount -t ntfs-3g -o ro /dev/vda'[34]' '*)
    case $6 in "$TMPDIR"/*) ;; *) exit 1 ;; esac
    [ -d "$6" ] && [ ! -e "$GUEST_ROOT/mounted" ] || exit 1
    ! fault "open-${5##*/}" || exit 1
    cp "$GUEST_ROOT/${5##*/}/"* "$6/" && echo "$6" >"$GUEST_ROOT/mounted" ;;
'umount '*)
    [ "$(cat "$GUEST_ROOT/mounted")" = "$1" ] || exit 1
    rm "$1/"* "$GUEST_ROOT/mounted" ;;
'findmnt -nro SOURCE /boot') if [ -n "${neighbour_table:-}" ]; then echo /dev/vda5; elif fault closed-boot; then echo /dev/mapper/luks-2; else echo /dev/vda2; fi ;;
'findmnt -nro TARGET -T /swapfile') if fault swap-elsewhere; then echo /data; else echo /; fi ;;
'cryptsetup status /dev/mapper/Vesper') printf '%s\n' '/dev/mapper/Vesper is active and is in use.' '  type:    LUKS2' '  device:  /dev/vda3' ;;
'cryptsetup luksDump /dev/vda3')
    ! fault no-header || exit 1
    if fault luks1; then echo 'Version:        1'; else printf 'LUKS header information\nVersion:       \t2\n'; fi
    if fault weak; then kind=pbkdf2; else kind=argon2id; fi
    printf 'Keyslots:\n  0: luks2\n\tPBKDF:      %s\n' "$kind"
    if fault two-keys; then printf '  1: luks2\n\tPBKDF:      argon2id\n'; fi
    printf 'Digests:\n  0: pbkdf2\n' ;;
'dmsetup table /dev/mapper/Vesper') echo "0 1 crypt aes-xts-plain64 :64:logon:x 0 254:3 32768$(fault no-discard || echo ' 1 allow_discards')" ;;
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
'journalctl '*) if fault login1 || fault login2; then
        # As in the live system: SDDM's lines, then one service that fills the log.
        case $* in *'-u sddm'*) echo 'sddm[8]: only in its own part'; exit ;; esac
        for login in 1 2; do
            [ $login = 1 ] || fault login2 || break
            echo "sddm-helper[$login]: pam_unix(sddm-autologin:session): session opened for user user(uid=1000)"
            echo "the session said $login"
        done
        i=0; while [ $i -lt 400 ]; do echo 'systemd[9]: drkonqi-coredump-launcher.socket: again'; i=$((i + 1)); done
    elif fault asked-again; then echo 'Please unlock disk vda3_crypt'; elif fault journal-secret; then echo 'got word5ecret'; else echo 'nothing'; fi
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
'runuser -u '*'ExecMainExitTimestampMonotonic app-org.vesper.welcome.qml@autostart.service')
    if fault not-started || fault welcome-again; then echo 0; else echo 4242; fi ;;
'runuser -u tester -- env '*) if fault user-unit; then echo 'x.service loaded failed'; fi
    ! fault no-user-bus || { echo 'Failed to connect to user scope bus' >&2; exit 1; } ;;
'timeout 180 systemctl is-system-running --wait') if fault unit; then echo degraded; else echo running; fi ;;
'systemctl --failed '*) echo 'y.service loaded failed failed' ;;
'pgrep -u tester -x orca') if fault no-pgrep; then exit 3; fi; fault reader ;;
'stat -c '*) echo "${READER_OWNER:-tester}" ;;
'pgrep -f /usr/share/vesper/welcome/Main.qml') if fault no-pgrep; then exit 3; fi; fault welcome-again ;;
'pgrep -u '*' -af /usr/share/vesper/welcome/Main.qml')
    [ "$(cat "$GUEST_ROOT/session")" = "$2" ] && ! fault welcome-closed || exit 1
    echo "4242 qml6 /usr/share/vesper/welcome/Main.qml -- --first-login$(fault untold || echo ' --zone-unset') --report-shown" ;;
# Sessions: loginctl ends them, and SDDM, started again, opens one for whom its settings name.
'pgrep -u '*' -x plasmashell') [ "$(cat "$GUEST_ROOT/session")" = "$2" ] ;;
'loginctl terminate-user '*) [ "$(cat "$GUEST_ROOT/session")" = "$2" ] || exit 1; fault stays || : >"$GUEST_ROOT/session" ;;
'systemctl restart sddm')
    fault no-login || sed -n '/^\[Autologin\]$/,/^\[/s/^User=//p' "$GUEST_ROOT/etc/sddm.conf.d/zz-install-test.conf" >"$GUEST_ROOT/session" ;;
'useradd -m -s /bin/bash other')
    mkdir -p "$GUEST_ROOT/home/other/.config"
    fault welcome-once || printf '[General]\nShown=1\n' >"$GUEST_ROOT/home/other/.config/vesper-welcomerc" ;;
'sleep '*) ;;
'id -u tester') echo 1000 ;;
*) echo "unexpected: $tool $*" >&2; exit 99 ;;
esac
SH
chmod +x "$GUEST_BIN/stub"
ln -s stub "$GUEST_BIN/stub-grep"
for tool in sfdisk mount umount dpkg-query dpkg apt-get apt-mark findmnt lsblk swapon journalctl cryptsetup dmsetup lsinitramfs busctl du df efibootmgr debconf-show runuser timeout systemctl loginctl useradd sleep pgrep stat id; do
	ln -s stub "$GUEST_BIN/$tool"
done
new_guest() {
	rm -rf "$guest"
	for dir in dev etc/apt/sources.list.d etc/sudoers.d etc/sddm.conf.d usr/lib/sddm/sddm.conf.d usr/lib/vesper usr/lib/shim \
		home/tester/Desktop home/tester/.config root tmp var/log var/tmp proc boot/efi/EFI/BOOT boot/efi/EFI/vesper; do
		mkdir -p "$guest/$dir"
	done
	printf '%s\n' 'root:x:0:0::/root:/bin/sh' 'sddm:x:110:1::/:/bin/false' 'tester:x:1000:1000::/home/tester:/bin/sh' \
		'nobody:x:65534:1::/:/bin/false' >"$guest/etc/passwd"
	printf 'ID=vesper\n' >"$guest/etc/os-release"
	echo tester >"$guest/session"
	printf '[General]\nTried=1\nShown=1\n' >"$guest/home/tester/.config/vesper-welcomerc"
	ln -s /usr/share/zoneinfo/Atlantic/St_Helena "$guest/etc/localtime"
	echo vesper >"$guest/etc/hostname"
	echo 'BOOT_IMAGE=/boot/vmlinuz quiet' >"$guest/proc/cmdline"
	printf '%%sudo ALL=(ALL:ALL) ALL\n# x NOPASSWD: ALL\n' >"$guest/etc/sudoers"
	printf '[Autologin]\nUser=\n[Theme]\nCurrent=vesper\n' >"$guest/usr/lib/sddm/sddm.conf.d/vesper.conf"
	echo 'deb http://deb.debian.org/debian trixie main contrib non-free-firmware' >"$guest/etc/apt/sources.list"
	touch "$guest/boot/initrd.img-6.12" "$guest/boot/vmlinuz-6.12"
	for file in shim grub mm fb; do echo "$file" >"$guest/boot/efi/EFI/vesper/${file}x64.efi"; done
	cp "$guest/boot/efi/EFI/vesper/"* "$guest/boot/efi/EFI/BOOT/"
	printf 'shimx64.efi,vesper,,This is the boot entry for vesper\n' | iconv -f UTF-8 -t UTF-16LE >"$guest/boot/efi/EFI/vesper/BOOTX64.CSV"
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
		"${harness:-$repo/tests/boot}/install-guest.sh" "$asked"
	sed -n '/^ok: /p; /^bad: /p' "$guest/dev/ttyS1"
}
}
# bad CHECK TEXT [VARIABLE=VALUE...]: must fail and say TEXT.
bad() {
	looked=$1
	text=$2
	shift 2
	said=$(answer "$looked" "$@")
	case $said in
	"bad: $looked: "*"$text"*) ;;
	*) fail "$looked [$text]: ${said:-no answer}" ;;
	esac
}

# installer_read, on a made-up accessibility bus: the programs on it, and what is in them.
read_aloud_test() {
	new_guest
	bus=$work/bus
	mkdir -p "$bus/gi" "$guest/home/tester/.config"
	touch "$guest/home/tester/.config/vesper-welcomerc"
	mkdir "$guest/home/other"
	cat >"$bus/gi/__init__.py" <<'PY'
def require_version(name, version):
    assert (name, version) == ("Atspi", "2.0")
PY
	cat >"$bus/gi/repository.py" <<'PY'
import json, os
class Thing:
    def __init__(self, role, name, *inside):
        self.role, self.name, self.inside = role, name, inside
    def get_role_name(self): return self.role
    def get_name(self): return self.name
    def get_child_count(self): return len(self.inside)
    def get_child_at_index(self, at): return self.inside[at]
def made(what):
    return what and Thing(what[0], what[1], *map(made, what[2:]))
class Atspi:
    @staticmethod
    def get_desktop(number):
        assert os.environ["DBUS_SESSION_BUS_ADDRESS"] == "unix:path=/run/user/1000/bus"
        return made(["desktop", "main", *json.loads(os.environ["ON_THE_BUS"])])
PY
	printf '#!/bin/sh\n[ "$1 $2 $3" = "-u tester --" ] || exit 9\nshift 3\nexec "$@"\n' >"$bus/runuser"
	printf '#!/bin/sh\n[ "$1" = 20 ] || exit 9\nshift\nexec "$@"\n' >"$bus/timeout"
	printf '#!/bin/sh\n[ "$*" = "-u tester" ] && echo 1000\n' >"$bus/id"
	# -I keeps other modules out, the made-up ones too.
	printf '#!/bin/sh\n[ "$1 $2" = "-I -c" ] || exit 9\nexec "%s" -c "import sys; sys.path.insert(0, \\"%s\\")\n$3"\n' \
		"$(command -v python3)" "$bus" >"$bus/python3"
	chmod +x "$bus/runuser" "$bus/timeout" "$bus/id" "$bus/python3"
	reads() { env ON_THE_BUS="$1" PATH="$bus:$PATH" sh -c '. "$0"; installer_read' "$repo/tests/boot/install-guest.sh"; }
	welcome='["application", "Welcome", ["button", "Next"]]'
	said=$(reads "[null, $welcome, [\"application\", \"Calamares\", null, [\"frame\", \"\", [\"label\", \"Hello\"], [\"button\", \"&Next\"]]]]") ||
		fail "installer_read: $said"
	[ "$said" = 'application: Calamares
label: Hello
button: &Next' ] || fail "installer_read: $said"
	if said=$(reads "[$welcome]"); then fail 'installer_read is content without the installer'; fi
	case $said in *'the installer is not there'*) ;; *) fail "installer_read: $said" ;; esac
	if reads '[["application", "calamares", ["label", "Next"]]]' >/dev/null; then fail 'installer_read is content without a button'; fi
}

guest_test() {
guest_setup
new_guest
for name in $(sed -n "s/^checks='\(.*\)'$/\1/p; s/^logins='\(.*\)'$/\1/p" tests/boot/install-guest.sh); do
	said=$(answer "$name")
	[ "$said" = "ok: $name" ] || fail "a good system: $said"
done
new_guest # The last ones have logged in as somebody else.
for case in 'installer_gone:calamares:installer-left' 'installer_gone:live-boot:live-left' 'packages:half installed:half' \
	'packages:dpkg --audit:audit' 'packages:apt-get check:apt' 'packages:wanted for their own sake:all-wanted' 'encryption:is called luks-1, not Vesper:long-name' \
	'packages:apt autoremove would take:leftover' 'encryption:not encrypted:plain-root' \
	'encryption:swap on /dev/vda3, not on:plain-swap' 'encryption:no swap file is on:no-swap' 'encryption:asked for again:asked-again' \
	'encryption:/swapfile is not on:swap-elsewhere' 'encryption:not LUKS2:luks1' 'encryption:with Argon2id: pbkdf2:weak' \
	'encryption:with Argon2id: argon2id argon2id:two-keys' 'encryption:which space is free:no-discard' \
	'encryption:not a partition of its own:no-boot' 'encryption:not a plain partition:closed-boot' \
	'encryption:a key to the disk in:key-in-initrd' 'encryption:it would hibernate:hibernates' \
	'boot_files:two more kernels need 244000:full-boot' 'boot_files:the firmware started:other-entry' \
	'boot_files:GRUB updates:debconf' 'sudo:does not ask:free-sudo' 'sudo:does not take:no-sudo' \
	'units:the system is degraded:unit' 'units:failed in the session:user-unit' 'welcome:not open any more:welcome-closed' \
	'welcome:time zone is /usr/share/zoneinfo/Atlantic/St_Helena:untold' \
	'screen_reader:nobody turned it on:reader' \
	'no_secrets:in the journal:journal-secret'; do
	rest=${case#*:}
	bad "${case%%:*}" "${rest%:*}" "GUEST_FAULT=${rest##*:}"
done
read_aloud_test
# A question that gets no answer is not a good answer.
for case in 'installer_gone:cannot read the packages:no-dpkg' 'packages:cannot read the packages:no-dpkg' \
	'packages:cannot ask what is wanted:no-marks' 'packages:cannot ask what autoremove:no-plan' \
	'encryption:cannot list the swap:swapon-fails' 'encryption:cannot tell where / is:no-findmnt' \
	'encryption:cannot read how /dev/vda3:no-header' 'encryption:cannot read:no-lsinitramfs' 'encryption:cannot ask:no-logind' \
	'encryption:cannot read the journal:no-journal' 'no_secrets:cannot read the journal:no-journal' \
	'no_secrets:Input/output error:grep-fails' 'units:do not answer:no-user-bus' 'sudo:fails without asking:sudo-broken' \
	"boot_files:cannot read the firmware's entries:no-efibootmgr" 'welcome_once:cannot tell:no-pgrep' \
	'welcome_once:Welcome opened again:welcome-again' 'welcome_once:cannot log in a second time:no-login' \
	'welcome_once:cannot log in a second time:stays' 'welcome_once:proves nothing:not-started' 'welcome_other:the new account cannot log in:no-login' \
	'welcome_other:Welcome did not open:welcome-once' \
	'screen_reader:cannot tell:no-pgrep'; do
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
broken boot_files 'would not be called vesper' 'printf "shimx64.efi,debian,,This is the boot entry for debian\n" | iconv -f UTF-8 -t UTF-16LE >boot/efi/EFI/vesper/BOOTX64.CSV'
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
broken installer_gone '/etc/sddm.conf.d/vesper-live.conf' 'touch etc/sddm.conf.d/vesper-live.conf'
new_guest
said=$(answer screen_reader reader=on GUEST_FAULT=reader)
[ "$said" = 'ok: screen_reader' ] || fail "the screen reader stayed on: $said"
bad screen_reader 'is off now' reader=on READER_WAIT=1
said=$(answer screen_reader reader=on GUEST_FAULT=reader READER_OWNER=root)
case $said in 'bad: screen_reader: its setting belongs to root'*) ;; *) fail "a setting of root's: $said" ;; esac
broken screen_reader 'set to start' "mkdir -p home/tester/.config; printf '[ScreenReader]\nEnabled=true\n' >home/tester/.config/kaccessrc"
broken installer_gone '/usr/lib/vesper/keep-screen-reader' 'touch usr/lib/vesper/keep-screen-reader'
broken installer_gone '/usr/lib/vesper/disk-unlock' 'touch usr/lib/vesper/disk-unlock'
broken identity 'cannot read the kernel' ': >proc/cmdline'
broken packages 'no Debian' ': >etc/apt/sources.list'
broken welcome 'did not open' 'echo Tried=1 >home/tester/.config/vesper-welcomerc'
broken welcome 'Berlin, and Welcome runs as' 'ln -sf /usr/share/zoneinfo/Europe/Berlin etc/localtime'
broken welcome 'cannot read the time zone' 'rm etc/localtime'
echo 'PASS: install-guest.sh notices each fault in a made-up system'

# live_says FAULT: what the live part says, up to Welcome, without waiting for anything.
live_says() {
	: >"$guest/dev/ttyS1"
	GUEST_FAULT=$1 PATH="$GUEST_BIN:$PATH" sh -c '. "$0"; wait_for() { [ "$1" != 600 ] || return 1; shift; "$@"; }; live' \
		"${harness:-$repo/tests/boot}/install-guest.sh" || :
	cat "$guest/dev/ttyS1"
}
new_guest
rm "$guest/home/tester/.config/vesper-welcomerc"
mkdir -p "$guest/home/tester/.local/share/sddm"
echo 'startplasma said this' >"$guest/home/tester/.local/share/sddm/wayland-session.log"
said=$(live_says login1)
case $said in *'lost: welcome'*'only in its own part'*'the session said 1'*'startplasma said'*) ;; *) fail "no Welcome: $said" ;; esac
case $said in *drkonqi* | *'on: welcome'*) fail "no Welcome: $said" ;; esac
echo Shown=1 >"$guest/home/tester/.config/vesper-welcomerc"
said=$(live_says login1 | tr '\n' ' ')
[ "$said" = 'on: live on: welcome ' ] || fail "one login: $said"
said=$(live_says login2)
case $said in *'again: live'*'the session said 1'*'on: welcome') ;; *) fail "two logins: $said" ;; esac
case $said in *'the session said 2'*) fail "two logins, and not only the first: $said" ;; esac
echo 'PASS: install-guest.sh says when the live session was lost or began twice, and why'

}

files_test() {
# ---- install-files.sh ----
files() { printf '%s\n' "$@" | sh tests/boot/install-files.sh; }
if files README.md src/vesper-search/src/live.rs tests/shell/dualboot_test.sh >/dev/null; then fail 'install-files.sh: other files'; fi
for file in src/vesper-welcome/usr/share/vesper/welcome/Main.qml src/vesper-welcome/usr/bin/vesper-welcome \
	config/includes.chroot/usr/lib/systemd/system/vesper-boot-profile.service src/vesper-welcome/usr/lib/vesper/raise-window \
	tests/boot/publish.py; do
	[ -e "$file" ] || fail "$file has moved: tell install-files.sh"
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
		grep -E 'grub|efi[-_/.]|initramfs|crypt|disk-unlock|sleep\.conf|calamares|vesper-install$|sddm|plymouth|sudoers|pam\.d|/live/|bootloaders|package-lists|keep-screen-reader' |
		sed 's,^config/hooks/,config/hooks/live/,'
	grep -lE '^[^#]*(update-initramfs|update-grub|grub-install|cryptsetup)' config/hooks/live/* src/*/debian/post*
} | sort -u >"$work/matter"
[ "$(wc -l <"$work/matter")" -gt 25 ] || fail 'the list of files that matter is too short to be right'
sh tests/boot/install-files.sh <"$work/matter" >"$work/covered"
diff "$work/matter" "$work/covered" || fail 'install-files.sh leaves out the files above'
flow=.github/workflows/build-iso.yml
[ "$(grep -c "needs.check.outputs.install == 'yes'" "$flow")" = 6 ] && grep -q 'sh tests/boot/install-files.sh' "$flow" ||
	fail 'build-iso.yml must ask install-files.sh'
echo 'PASS: install-files.sh covers the installer, the boot loader and the login'
}

beside_pass() {
    beside=yes
    passes "$1" FAULT="$1"
    case $1 in
    normal)
        screenshots
        kept_secret || fail 'beside leaked a secret'
        grep -qx 'ok: neighbour' "$work/shots/installed-status.txt" || fail 'no neighbour answer'
        for phase in menu forgotten; do
            grep -q 'letter ab12cd' "$work/shots/$phase-serial.txt" || fail "$phase did not run"
        done
        ! grep -q ' click ' "$SIM/requests" || fail 'the mouse was used'
        [ "$(grep -cx 'users: keys alt-b' "$SIM/requests")" = 1 ] || fail 'did not go back and forth'
        ;;
    drop-bar-tab|drop-right) [ "$(grep -cx 'partitions: keys tab right' "$SIM/requests")" = 2 ] || fail 'no second try' ;;
    drop-size-tab|drop-pgdn) [ "$(grep -cx 'partitions: keys tab pgdn' "$SIM/requests")" = 2 ] || fail 'no second try' ;;
    drop-pass1|drop-pass2) [ "$(typed_at partitions)" -ge 4 ] || fail 'no passphrase retry' ;;
    slow-users)
        grep -q '^users: text 16$' "$SIM/requests" || fail 'typed no passphrase on the Users page' ;;
    drop-user-tab)
        [ "$(grep -cx 'users: keys alt-b' "$SIM/requests")" = 2 ] || fail 'did not go back a page' ;;
    esac
}
# "Replace a partition": what differs from the above.
replace_pass() {
    replace=yes
    passes "$1" FAULT="$1"
    case $1 in
    normal)
        screenshots
        kept_secret || fail 'replace leaked a secret'
        grep -qx 'partitions: keys alt-v tab spc down' "$SIM/requests" || fail 'another choice'
        for phase in menu forgotten; do
            grep -q 'letter ab12cd' "$work/shots/$phase-serial.txt" || fail "$phase did not run"
        done ;;
    high-bar|low-bar) [ "$(grep -c '^partitions: click ' "$SIM/requests")" -gt 1 ] || fail 'no second click' ;;
    drop-pass1|drop-pass2) [ "$(typed_at partitions)" -ge 3 ] || fail 'no passphrase retry' ;;
    drop-user-tab) grep -qx 'users: keys alt-b' "$SIM/requests" || fail 'did not go back a page' ;;
    esac
}
replace_refused() {
    replace=yes
    refused "$1" "$2"
    [ ! -e "$SIM/installed" ] || fail "installed despite $1"
}
replace_mutant() {
    replace=yes
    mutant "$@"
}
beside_refused() {
    beside=yes
    refused "$1" "$2" "${3:-1}"
    case $1 in
    erase-only|deaf-bar|deaf-size|forgets|forgets-size|wrong-part|format-*|mount-ntfs|plain|maker)
        [ ! -e "$SIM/installed" ] || fail "installed despite $1" ;;
    bad-neighbour)
        grep -Fq '| bad: neighbour: changed partition' "$work/said" || fail 'no reason from neighbour' ;;
    esac
}
beside_mutant() {
    beside=yes
    mutant "$@"
}

# Original table has C: at [240, 2240). After shrinking C: ends at 1240.
neighbour_guest() {
    guest_setup
    new_guest
    efi=$guest/boot/efi
    rm -r "$efi/EFI/BOOT" "$efi/EFI/vesper/fallback.sha256"
    mkdir -p "$efi/EFI/BOOT" "$efi/EFI/Microsoft/Boot" "$guest/boot/grub" "$guest/vda3" "$guest/vda4"
    echo loader >"$efi/EFI/BOOT/bootx64.efi"
    echo windows >"$efi/EFI/Microsoft/Boot/bootmgfw.efi"
    echo database >"$efi/EFI/Microsoft/Boot/BCD"
    echo letter >"$guest/vda3/letter.txt"
    echo pictures >"$guest/vda3/pictures.bin"
    echo recovery >"$guest/vda4/winre.wim"
    grub=$guest/boot/grub/grub.cfg
    cat >"$grub" <<'GRUB'
menuentry 'Another OS' --id 'osprober-efi-other' {
    chainloader /EFI/Other/boot.efi
}
menuentry 'Windows Boot Manager' --id 'osprober-efi-windows' {
    chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
GRUB
    cat >"$guest/original" <<'TABLE'
/dev/vda1 : start= 20, size= 200, type=EFI, uuid=100, name="EFI system"
/dev/vda2 : start= 220, size= 20, type=MSR, uuid=200, name="reserved"
/dev/vda3 : start= 240, size= 2000, type=DATA, uuid=300, name="Basic data"
/dev/vda4 : start= 2240, size= 100, type=RECOVERY, uuid=400, attrs="RequiredPartition GUID:63"
TABLE
    neighbour_table=$(sed 's@^/dev/vda\([0-9]\) : @\1,@;s/ //g' "$guest/original")
    neighbour_efi=$(cd "$efi" && sha256sum EFI/BOOT/* EFI/Microsoft/Boot/*)
    neighbour_windows=$(cd "$guest/vda3" && sha256sum letter.txt pictures.bin)
    neighbour_recovery=$(cd "$guest/vda4" && sha256sum winre.wim)
    export neighbour_table neighbour_efi neighbour_windows neighbour_recovery
    sed 's/size= 2000/size= 1000/' "$guest/original" >"$guest/good"
    cat >>"$guest/good" <<'TABLE'
/dev/vda5 : start= 1240, size= 200, type=Linux, uuid=500
/dev/vda6 : start= 1440, size= 800, type=Linux, uuid=600
TABLE
    cp "$guest/good" "$guest/dump"
    good_answer() {
        result=$(answer "$1")
        [ "$result" = "ok: $1" ] || fail "$result"
    }
    unmounted() { [ ! -e "$guest/mounted" ] || fail "$1 left a partition mounted"; }
    case $1 in
    tables)
        good_answer neighbour
        unmounted good
        for pair in 's/start= 20,/start= 21,/|partition 1 was' 's/size= 20,/size= 21,/|partition 2 was' \
            's/uuid=300/uuid=301/|partition 3 was' 's/type=EFI/type=FAT/|partition 1 was' \
            's/Basic data/My data/|partition 3 was' 's/GUID:63/GUID:62/|partition 4 was'; do
            edit=${pair%|*}
            reason=${pair#*|}
            sed "$edit" "$guest/good" >"$guest/dump"
            bad neighbour "$reason"
            unmounted "$edit"
        done
        for pair in 's/size= 1000/size= 2000/|C: is as big as before' \
            's/start= 1240/start= 1239/|partition 5 is not in the room' \
            's/size= 800/size= 801/|partition 6 is not in the room' \
            '6d|5 partitions'; do
            sed "${pair%|*}" "$guest/good" >"$guest/dump"
            bad neighbour "${pair#*|}"
            unmounted "$pair"
        done
        cp "$guest/good" "$guest/dump"
        printf '#!/bin/sh\nexit 2\n' >"$GUEST_BIN/awk"
        chmod +x "$GUEST_BIN/awk"
        bad neighbour 'cannot compare the partitions'
        rm "$GUEST_BIN/awk"
        sed 's/vda4 :/vda7 :/' "$guest/good" >"$guest/dump"
        bad neighbour 'partition 7 is not in the room'
        grep -q 'partition 4 is gone' "$guest/dev/ttyS1" || fail 'does not miss partition 4'
        sed 's/size= 800/size= 790/' "$guest/good" >"$guest/dump"
        echo '/dev/vda7 : start= 2230, size= 10, type=Linux, uuid=700' >>"$guest/dump"
        bad neighbour '7 partitions'
        unmounted extra ;;
    BOOT-*|Microsoft-*)
        tree=${1%-*}
        case $tree in BOOT) file=EFI/BOOT/bootx64.efi ;; Microsoft) file=EFI/Microsoft/Boot/BCD ;; esac
        case ${1#*-} in
        changed) echo changed >>"$efi/$file"; reason='on the EFI partition' ;;
        missing) rm "$efi/$file"; reason='on the EFI partition' ;;
        added) touch "$efi/${file%/*}/extra"; reason="$(printf %s "${file%/*}" | tr '[:upper:]' '[:lower:]')/extra" ;;
        esac
        bad neighbour "$reason"
        unmounted "$1" ;;
    volumes)
        for number in 3 4; do
            bad neighbour "cannot open partition $number" "GUEST_FAULT=open-vda$number"
            unmounted "open vda$number"
            for file in "$guest/vda$number/"*; do
                cp "$file" "$guest/old"
                echo changed >>"$file"
                bad neighbour "on partition $number"
                unmounted "$file"
                mv "$guest/old" "$file"
            done
        done ;;
    menu)
        id=$(sh -c '. "$0"; menu_entry' "$repo/tests/boot/install-guest.sh")
        [ "$id" = osprober-efi-windows ] || fail "menu_entry returned [$id]"
        sed -n '1,3p' "$grub" >"$guest/other"
        mv "$guest/other" "$grub"
        bad neighbour "not in Vesper's boot menu"
        unmounted menu ;;
    grid)
        off_grid() { sh -c '. "$0"; off_grid' "${harness:-$repo/tests/boot}/install-guest.sh"; }
        [ -n "$(off_grid 2>/dev/null)" ] || fail 'no partitions at all count as aligned'
        for part in 1:2048 2:206848 3:239616 5:66512896; do
            mkdir -p "$guest/sys/class/block/vda${part%:*}"
            echo "${part#*:}" >"$guest/sys/class/block/vda${part%:*}/start"
        done
        [ -z "$(off_grid)" ] || fail "aligned partitions: $(off_grid)"
        # Where Calamares put it without the patch, and one on the 4 KiB grid only.
        for sector in 66510850 66512904; do
            echo "$sector" >"$guest/sys/class/block/vda5/start"
            [ "$(off_grid)" = "not aligned: $guest/sys/class/block/vda5/start $sector" ] || fail "sector $sector: $(off_grid)"
        done ;;
    boot)
        good_answer boot_files
        touch "$efi/EFI/vesper/fallback.sha256"
        bad boot_files "counts the other system's EFI/BOOT as its own" ;;
    esac
}

# The same with an old Linux at [1240, 2240) of which Vesper takes the place: C: ends at 1240 before
# and after.
replace_guest() {
    neighbour_guest none
    sed 's/size= 2000/size= 1000/' "$guest/original" >"$guest/before"
    echo '/dev/vda5 : start= 1240, size= 1000, type=Linux, uuid=old' >>"$guest/before"
    neighbour_table=$(sed 's@^/dev/vda\([0-9]\) : @\1,@;s/ //g' "$guest/before")
    neighbour_old=5
    export neighbour_table neighbour_old
    good_answer neighbour
    unmounted good
    for pair in 's/size= 1000, type=DATA/size= 990, type=DATA/|partition 3 was' 's/uuid=400/uuid=401/|partition 4 was' \
        's/uuid=500/uuid=old/|partition 5 is still the old one' 's/start= 1240/start= 1239/|partition 5 is not in the room' \
        's/size= 800/size= 801/|partition 6 is not in the room' 's/size= 800/size= 700/|Vesper has only 900 of the 1000' \
        's/start= 1440/start= 1400/|partition 6 is not in the room' '6d|5 partitions' '4d|partition 4 is gone'; do
        sed "${pair%|*}" "$guest/good" >"$guest/dump"
        bad neighbour "${pair#*|}"
        unmounted "$pair"
    done
}

# Exercise the named assertion against a deliberately broken copy. Use a separate shell:
# putting a test function inside an "if" would suppress errexit throughout the function.
caught_mutant() {
    file=$1 edit=$2 message=$3
    shift 3
    cp -R "$repo/tests/boot" "$work/mutated"
    sed "$edit" "$repo/tests/boot/$file" >"$work/mutated/$file"
    if cmp -s "$repo/tests/boot/$file" "$work/mutated/$file"; then fail "unchanged mutant: $edit"; fi
    if harness="$work/mutated" sh "$repo/tests/shell/install_test.sh" "$@" >"$work/result" 2>&1; then
        fail "$* passed with $edit"
    fi
    grep -Fq "$message" "$work/result" || { cat "$work/result" >&2; fail "$edit failed for another reason"; }
}
beside_cases() {
    for fault in normal drop-bar-tab drop-right drop-size-tab drop-pgdn drop-pass1 drop-pass2 drop-user-tab slow-users; do job beside_pass "$fault"; done
    job beside_refused erase-only 'did not take the choice Config::Alongside'
    job beside_refused deaf-bar 'the keyboard did not pick the partition to shrink'
    job beside_refused deaf-size 'the keyboard did not choose the size'
    job beside_refused forgets 'the partition to shrink is not chosen any more'
    job beside_refused forgets-size 'does not get the size that was chosen, 22262581760 bytes (after "Back")'
    job beside_refused no-reader 'Meta+Alt+S does not turn the screen reader on'
    job beside_refused wrong-part 'picked another partition than C:'
    for fault in format-efi format-ntfs mount-ntfs plain; do job beside_refused "$fault" 'the plan on the Summary page'; done
    job beside_refused other-efi 'the plan on the Summary page'
    job beside_refused alignment 'does not start on a whole MiB'
    job beside_refused missing-neighbour 'the check "neighbour" did not answer exactly once'
    job beside_refused bad-neighbour 'the installed system is not as it should be'
    for phase in menu forgotten; do
        job beside_refused "$phase-hang" "the other system did not start and turn off ($phase)"
    done
    for phase in menu forgotten; do
        for fault in letter checksum; do
            job beside_refused "$phase-$fault" "can't read its files as they were ($phase-serial.txt)"
        done
    done
    job beside_refused menu-entry "did not start from Vesper's menu"
    job beside_refused menu-fallback "did not start from Vesper's menu"
    job beside_refused forgotten-entry 'the firmware has not forgotten Vesper'
    job beside_refused maker 'cannot make the disk with another system on it'
    for group in tables boot grid volumes menu BOOT-changed BOOT-missing BOOT-added Microsoft-changed Microsoft-missing Microsoft-added; do
        job neighbour_guest "$group"
    done
    job beside_mutant 'did not take the passphrase' install-test.sh '/^passphrase_beside()/,/^}/s/keys tab/keys shift-tab/'
    job beside_mutant 'did not take the choice Config::Alongside' install-test.sh 's/qemu-img convert -O qcow2 disk.img disk.qcow2/: >disk.qcow2/'
    job beside_mutant 'the check "neighbour" did not answer' install-test.sh 's/cat typed guest-neighbour/cat typed/'
    job beside_mutant 'the check "neighbour" did not answer' install-guest.sh '/checks="\$checks neighbour"/d'
    job beside_mutant 'the firmware has not forgotten Vesper' install-test.sh '/reset the firmware/d'
    job caught_mutant install-test.sh '/await 5 calamares .*itemToResize/d' 'passes with the fault wrong-part' \
        beside_refused wrong-part 'picked another partition'
    job caught_mutant install-test.sh 's/ || keys alt-v tab$/ || :/' 'did not pick' beside_pass drop-right
    job caught_mutant install-test.sh 's/ || keys alt-v tab tab$/ || :/' 'did not choose the size' beside_pass drop-pgdn
    job caught_mutant install-test.sh '/planned_size .after/d' 'passes with the fault forgets-size' \
        beside_refused forgets-size 'does not get the size'
    job caught_mutant install-test.sh '/^passphrase_beside()/,/^}/s/^\([[:space:]]*\)back_to_partitions$/\1:/' 'did not go on after "Back"' \
        beside_pass normal
    job caught_mutant install-test.sh 's/^check_plan() {$/check_plan() { return 0;/' 'passes with the fault format-efi' beside_refused format-efi 'the plan on the Summary page'
    job caught_mutant install-guest.sh '/if (\$0 != was/s/if (.*) print/if (0) print/' 'partition 1 was' neighbour_guest tables
    job caught_mutant install-guest.sh '/umount "\$at"/d' 'cannot open partition 4' neighbour_guest tables
    job caught_mutant install-test.sh '/^passphrase_beside()/,/^}/s/private=yes/:/' 'took a picture that shows a secret' \
        beside_pass slow-users
    job beside_mutant 'the installed system is not as it should be' install-test.sh '/echo reader=on/d'
    job beside_mutant 'Meta+Alt+S does not turn the screen reader on' install-guest.sh "/say 'on: reader'/d"
    job caught_mutant install-guest.sh 's/sector % 2048/sector % 1/' 'sector 66510850' neighbour_guest grid
    job caught_mutant hmp.py 's/(True, False)/(False, True)/' AssertionError monitor_test qmp
}
replace_cases() {
    for fault in normal high-bar low-bar drop-pass1 drop-pass2 drop-user-tab; do job replace_pass "$fault"; done
    job replace_refused no-replace 'did not take the choice Config::Replace'
    job replace_refused miss-bar 'no click picked the partition to replace'
    job replace_refused no-keys 'or the installer gets no keys'
    for fault in wrong-part short-bar; do job replace_refused "$fault" 'picked another partition than the old Linux'; done
    for fault in format-efi format-ntfs mount-ntfs plain; do job replace_refused "$fault" 'the plan on the Summary page'; done
    job replace_guest
    job replace_mutant 'picked another partition than the old Linux' install-test.sh 's/click 950/click 600/'
    job replace_mutant 'no click picked' install-test.sh 's/-device virtio-tablet-pci //'
    job replace_mutant 'no click picked' install-test.sh 's/live.qmp/wrong.qmp/'
    job replace_mutant 'no click picked' install-test.sh 's/click 950/click 300/'
    job replace_mutant 'did not take the choice Config::Replace' install-test.sh 's/ [$]{replace:+down}//'
    job caught_mutant install-guest.sh '/still the old one/d' 'still the old one' replace_guest
    job caught_mutant install-guest.sh 's/old == "" && [$]1 == 3/$1 == 3/' 'C: is as big as before' replace_guest
}
# Each manifest entry starts a fresh shell with its own temporary directory and clock.
# Keep collecting failures so a defect in one case does not hide the others.
cases() {
job good_image
for key in ${INSTALL_TEST_LOST:-3 7 9 13 44 72 114 120 130 154}; do job lost_key "$key"; done
job passes 'a password in the wrong field' LOST=72 HURRY_LIVE=35
job refused no-welcome 'did not come up with Welcome'
job second_login
job refused silent 'the screen reader cannot read the installer'
job refused unread 'the guest waited in vain'
job refused plain 'the plan on the Summary page is not the one asked for'
job refused other-disk 'the plan on the Summary page is not the one asked for'
job installer_fails
job refused never-ends 'did not finish within 25 minutes'
job refused qemu-dies 'QEMU ended by itself'
job refused monitor-fails 'the monitor did not take'
job refused fallback "did not start Vesper's own entry"
job refused not-ticked '"Encrypt system" is not ticked from the start'
for fault in closed-boot luks1 swap-partition; do job refused "$fault" 'the plan on the Summary page is not the one asked for'; done
job refused no-question 'did not ask for the passphrase'
job refused grub-asks 'GRUB asked for the passphrase too' 1
for fault in deaf-question echo one-try; do job refused "$fault" 'it does not ask again after a wrong passphrase' 1; done
job refused slow-disk 'the disk was not open 20 s after' 1
job wrong_phrase
job refused asks-again 'does it ask again?' 1
job bad_check
job refused check-missing 'the check "encryption" did not answer exactly once' 1
job refused check-twice 'the check "sudo" did not answer exactly once' 1
job refused check-extra 'a check answered that is not on the list' 1
job refused stays-on 'did not turn off' 3
job refused forgotten-hang 'did not start after the firmware forgot its settings' 1
job refused forgotten-dead 'does not ask again after a wrong passphrase (forgotten)' 1
job refused not-restored 'not called vesper, or was not made' 1
job refused debian-entry 'not called vesper, or was not made' 1
job passes 'a live system that waits for Enter' FAULT=wants-enter
job logged_in
job slow_desktop
job refused_password
for leak in failure:calamares check:installed-status journal:installed-profile; do job leak_case "$leak"; done
job mutant 'the plan on the Summary page' install-test.sh '/-drive file=disk\.qcow2/d'
job mutant '"Encrypt system" is not ticked from the start' install-test.sh 's/keys tab x backspace/keys tab backspace/'
job mutant 'the plan on the Summary page' install-test.sh 's/^	shot encrypted$/	keys alt-c alt-c spc/'
job mutant "did not start Vesper's own entry" install-test.sh 's/^\(	*\)start_machine installed /\1: >disk.qcow2; start_machine installed /'
job mutant "did not start Vesper's own entry" install-test.sh 's/^\(	*\)start_machine installed /\1cp "$vars" vars.fd; start_machine installed /'
job mutant 'the firmware has not forgotten Vesper' install-test.sh '/reset the firmware/d'
job mutant 'did not come up with Welcome' install-test.sh '/-fw_cfg name=opt\/org\.vesper\.install-test/d'
job mutant 'did not come up with Welcome' install-test.sh '/systemd\.extra-unit\./d'
job mutant 'did not come up with Welcome' install-test.sh '/systemd\.unit-dropin\./d'
job mutant 'the check "encryption" did not answer' install-guest.sh "s/^checks='\(.*\) encryption/checks='\1/"
job startup
job monitor_test hmp
job monitor_test qmp
job guest_test
job files_test
beside_cases
replace_cases
}

job() { printf '%s\n' "$@" ''; }
if [ "$#" -gt 0 ]; then
    "$@"
    exit
fi
cases >"$work/cases"
python3 -I - "$repo/tests/shell/install_test.sh" "$work/cases" <<'PYRUN'
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import signal
import subprocess
import sys

def run_case(args):
    with subprocess.Popen(["sh", sys.argv[1], *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, start_new_session=True) as child:
        try:
            output, _ = child.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            # A deadlocked stand-in cannot advance its clock. Clean up the entire case.
            os.killpg(child.pid, signal.SIGKILL)
            output, _ = child.communicate()
            output += "\nCase exceeded 180 seconds of wall time."
        if child.returncode:
            print(f"FAIL: {' '.join(args)}\n{output}", file=sys.stderr, flush=True)
        return child.returncode

cases = [case.splitlines() for case in Path(sys.argv[2]).read_text().strip().split("\n\n")]
with ThreadPoolExecutor(max_workers=4) as workers:
    failures = sum(bool(code) for code in workers.map(run_case, cases))
print(f"{len(cases) - failures}/{len(cases)} install test cases passed")
sys.exit(bool(failures))
PYRUN
