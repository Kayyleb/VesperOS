#!/bin/sh
# ai_choice_test.sh
#
# vesper-ai, the command that records which AI somebody chose, downloads it in the background and switches
# it on or off. Stand-ins take the place of systemctl, the other AI commands, llama.cpp and the tools
# that say whether a disk is encrypted. Nothing is downloaded, and nothing outside a folder of its own is
# touched.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
fail() { echo "FAIL: $*" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# Notes what it is told and leaves the links that systemd leaves. "refuses" names what doesn't work,
# "active" is how the setup's unit is, and "meanwhile" is run by whatever comes first.
cat >"$work/bin/systemctl" <<'SH'
#!/bin/sh
if [ "$*" = '--user show -P ActiveState vesper-ai-setup.service' ]; then cat "$W/active"; exit; fi
[ "$1 $2" = '--user --quiet' ] || exit 9
shift 2
echo "$*" >>"$W/calls"
if [ -e "$W/refuses" ] && [ "$*" = "$(cat "$W/refuses")" ]; then exit 1; fi
for unit; do :; done
case $unit in *.socket) wants=sockets ;; *) wants=default ;; esac
wants=$XDG_CONFIG_HOME/systemd/user/$wants.target.wants
case $1 in
enable) mkdir -p "$wants" && ln -sf /nowhere "$wants/$unit" ;;
disable) rm -f "$wants/$unit" ;;
start) echo active >"$W/active" ;;
stop) [ "$unit" != vesper-ai-setup.service ] || echo inactive >"$W/active" ;;
esac
SH
cat >"$work/bin/vesper-ai-tier" <<'SH'
#!/bin/sh
echo "tier $*" >>"$W/calls"
if [ -z "$*" ] && [ -e "$W/meanwhile" ]; then . "$W/meanwhile"; fi
[ -e "$W/tier$*" ] || exit 1
cat "$W/tier$*"
SH
cat >"$work/bin/vesper-ai-models" <<'SH'
#!/bin/sh
echo "models $*" >>"$W/calls"
here=$XDG_DATA_HOME/vesper/ai-models
case $1 in
list) cat "$W/list" ;;
get)
	[ ! -e "$W/progress" ] || cat "$W/progress"
	if [ -e "$W/meanwhile" ]; then . "$W/meanwhile"; fi
	code=$(cat "$W/code")
	if [ "$code" != 0 ]; then echo 'what is wrong' >&2; exit "$code"; fi
	mkdir -p "$here" && echo "{\"tier\": \"$2\"}" >"$here/current.json"
	;;
remove) rm -r "$here" ;;
esac
SH
cat >"$work/bin/findmnt" <<'SH'
#!/bin/sh
[ "$1 $2 $3" = '-nvo SOURCE,FSTYPE,UUID -T' ] || exit 9
case $4 in /) name=root ;; */home) name=home ;; *) name=swapfile ;; esac
cat "$W/mount-$name"
SH
cat >"$work/bin/lsblk" <<'SH'
#!/bin/sh
[ "$1 $2" = '-sJo NAME,TYPE' ] || exit 9
cat "$W/device-${3##*/}"
SH
printf '#!/bin/sh\necho "server $*" >>"$W/calls"\ncat "$W/devices"\n' >"$work/server"
chmod 755 "$work"/bin/* "$work/server"

WORK=$work python3 - <<'PY' || fail 'vesper-ai'
import contextlib, fcntl, importlib.machinery, importlib.util, io, json, os, shutil, subprocess, sys, tempfile, threading, time, types, unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
work = Path(os.environ["WORK"])


def module(name):
    loader = importlib.machinery.SourceFileLoader(name.replace("-", "_"), f"src/vesper-ai/usr/bin/{name}")
    made = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(made)
    return made


tool = module("vesper-ai")
FILES_ONLY = """off: yes
basic: yes, on the processor
standard: yes, on the graphics chip
performance: unknown, the NVIDIA card's memory is checked after you choose
plus: no, needs 32 GB of memory
recommended: standard
"""
ALL = FILES_ONLY.replace("performance: unknown, the NVIDIA card's memory is checked after you choose", "performance: yes, on the graphics card")
DEVICES = "Available devices:\n  Vulkan0: AMD (24560 MiB, 20000 MiB free)\n"
GET = "\n".join(json.dumps({"done": done, "total": 40, "state": state}) for done, state in
                ((0, "checking"), (10, "downloading"), (20, "waiting"), (40, "done"))) + "\n"


def device(kind, *parts):
    return {"name": kind, "type": kind, **({"children": list(parts)} if parts else {})}


def tree(*devices):
    return json.dumps({"blockdevices": list(devices)})


PLAIN = tree(device("part", device("disk")))
CRYPT = tree(device("lvm", device("crypt", device("part", device("disk")))))


class Awake:
    """What keeps the computer awake, for as long as somebody holds it."""

    def __init__(self, steps):
        self.steps = steps

    def __del__(self):
        self.steps.append({"step": "may sleep"})


class Made(unittest.TestCase):
    def setUp(self):
        self.w = Path(tempfile.mkdtemp(dir=work))
        self.home = self.w / "home"
        self.home.mkdir()
        (self.w / "run").mkdir()
        self.config, self.data = self.w / "config", self.w / "data"
        env = {"W": str(self.w), "HOME": str(self.home), "PATH": f"{work}/bin:/usr/bin:/bin", "XDG_CONFIG_HOME": str(self.config),
               "XDG_DATA_HOME": str(self.data), "XDG_RUNTIME_DIR": str(self.w / "run")}
        self.steps = []
        self.put("active", "inactive\n")
        real_write = tool.write

        def write(path, what):
            if path == tool.step_file():
                self.steps.append(what)
            real_write(path, what)

        for patch in (mock.patch.dict(os.environ, env), mock.patch.object(tool, "SERVER", str(work / "server")),
                      mock.patch.object(tool, "SWAPS", self.w / "swaps"), mock.patch.object(tool, "BTRFS", self.w / "btrfs"),
                      mock.patch.object(tool, "USES", self.w / "uses"), mock.patch.object(tool, "write", write),
                      mock.patch.object(tool, "stay_awake", lambda: Awake(self.steps)),
                      mock.patch.object(os, "geteuid", lambda: 1000)):  # In a container the tests run as root.
            patch.start()
            self.addCleanup(patch.stop)
        self.put("tier--files-only", FILES_ONLY)
        self.put("tier", ALL)
        self.put("devices", DEVICES)
        self.put("progress", GET)
        self.put("code", "0")
        self.put("swaps", "Filename Type Size Used Priority\n")
        self.put("list", json.dumps([{"tier": tier, "size": size, "download": size, "in_use": False, "newest": False}
                                     for tier, size in (("basic", 2), ("standard", 4), ("performance", 7), ("plus", 24))]))
        for name in ("root", "home"):
            self.put(f"mount-{name}", f"/dev/{name} ext4 1-2-{name}\n")
            self.put(f"device-{name}", PLAIN)

    def put(self, name, text):
        (self.w / name).write_text(text)

    def run_(self, *arguments):
        """The code it ends with, what it prints and what it says is wrong."""
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch.object(sys, "argv", ["vesper-ai", *arguments]):
            code = tool.run()
        return code, out.getvalue(), err.getvalue()

    def said(self, *arguments):
        code, out, err = self.run_(*arguments)
        self.assertEqual((code, err, out.count("\n")), (0, "", 1))
        return json.loads(out)

    def state(self, **expected):
        found = self.said("state")
        self.assertEqual({name: found[name] for name in expected}, expected)
        return found

    def calls(self):
        """What was called since the last time."""
        file = self.w / "calls"
        found = file.read_text().splitlines() if file.exists() else []
        file.unlink(missing_ok=True)
        return found

    def on(self, unit="sockets.target.wants/vesper-ai.socket"):
        return (self.config / "systemd/user" / unit).is_symlink()

    def choose(self, tier):
        """Choose, and let the unit run."""
        self.assertEqual(self.run_("choose", tier)[0], 0)
        self.calls()
        return self.setup_runs()

    def setup_runs(self):
        """As the unit does it, which is then waiting for its next try, or not."""
        self.put("active", "active\n")
        code = self.run_("setup")[0]
        self.put("active", {0: "inactive\n", 3: "activating\n"}.get(code, "failed\n"))
        return code


class Looking(Made):
    def test_nothing_happens_before_a_choice(self):
        self.said("tiers")
        self.assertEqual(self.said("state"), {"choice": "", "ready": "", "kept": 0, "step": "", "done": 0, "total": 0, "tier": "", "why": ""})
        self.assertEqual(self.calls(), ["tier --files-only", "models list --json"])
        self.assertEqual([p.name for p in (self.config, self.data) if p.exists()] + os.listdir(self.w / "run"), [])

    def test_tiers(self):
        found = self.said("tiers")
        self.assertEqual(found["recommended"], "standard")
        self.assertEqual([(row["tier"], row["fits"], row["why"], row["size"]) for row in found["tiers"]],
                         [("basic", "yes", "on the processor", 2), ("standard", "yes", "on the graphics chip", 4),
                          ("performance", "unknown", "the NVIDIA card's memory is checked after you choose", 7),
                          ("plus", "no", "needs 32 GB of memory", 24)])

    def test_uses(self):
        self.assertEqual(self.said("tiers")["uses"], [])
        (self.w / "uses").mkdir()
        self.put("uses/search.txt", "# Whose file this is\n\nfind files by what they mean\n")
        self.put("uses/a.txt", "answer questions\n")
        self.put("uses/empty.txt", "")
        self.put("uses/readme", "not one\n")
        self.assertEqual(self.said("tiers")["uses"], ["answer questions", "find files by what they mean"])

    def test_a_computer_that_cannot_be_looked_at(self):
        (self.w / "tier--files-only").unlink()
        found = self.said("tiers")
        self.assertEqual((found["recommended"], found["tiers"]), ("off", []))
        self.put("tier--files-only", FILES_ONLY)
        for text in ("no list", "[]"):
            self.put("list", text)
            found = self.said("tiers")
            self.assertEqual((found["recommended"], found["tiers"]), ("off", []))

    def test_a_detector_that_breaks_off(self):
        (work / "bin/vesper-ai-tier").rename(work / "tier-kept")
        self.addCleanup((work / "tier-kept").rename, work / "bin/vesper-ai-tier")
        (work / "bin/vesper-ai-tier").write_text("#!/bin/sh\necho 'basic: yes, on the processor'\nexit 1\n")
        (work / "bin/vesper-ai-tier").chmod(0o755)
        self.assertEqual(self.said("tiers")["tiers"], [])

    def test_words_that_are_not_ours(self):
        self.put("tier--files-only", "off: yes\nbasic: perhaps, who knows\nhuge: yes, really\nrecommended: huge\n")
        found = self.said("tiers")
        self.assertEqual((found["recommended"], found["tiers"]), ("off", []))

    def test_room(self):
        gigabyte = 10**9
        rows = [{"tier": "basic", "size": 2 * gigabyte, "download": 2 * gigabyte, "in_use": False, "newest": False},
                {"tier": "standard", "size": 4 * gigabyte, "download": 4 * gigabyte, "in_use": False, "newest": True},
                {"tier": "performance", "size": 7 * gigabyte, "download": 0, "in_use": True, "newest": True},
                {"tier": "plus", "size": 9 * gigabyte, "download": 9 * gigabyte, "in_use": True, "newest": False}]
        self.put("list", json.dumps(rows))
        with mock.patch.object(shutil, "disk_usage", return_value=mock.Mock(free=4 * gigabyte)) as usage:
            found = self.said("tiers")["tiers"]
            self.assertTrue(usage.call_args[0][0].exists())
        self.assertEqual([row["room"] for row in found], [True, False, True, False])
        self.assertEqual([row["newest"] for row in found], [False, False, True, False])
        with mock.patch.object(shutil, "disk_usage", return_value=mock.Mock(free=0)):
            self.assertEqual([row["room"] for row in self.said("tiers")["tiers"]], [False, False, True, False])
        self.assertEqual(tool.KEEP_FREE, module("vesper-ai-models").KEEP_FREE)

    def test_disk(self):
        def disk(**changed):
            for name, text in changed.items():
                self.put(name.replace("_", "-"), text)
            return self.said("tiers")["disk"]

        self.assertEqual(disk(), "unencrypted")
        self.assertEqual(disk(device_root=CRYPT), "partly")
        self.assertEqual(disk(device_home=CRYPT), "encrypted")
        head = "Filename Type Size Used Priority\n"
        self.assertEqual(disk(swaps=head + "/dev/zram0 partition 1 0 100\n"), "encrypted")
        self.assertEqual(disk(swaps=head + "/dev/sda3 partition 1 0 -2\n", device_sda3=PLAIN), "partly")
        self.assertEqual(disk(device_sda3=tree(device("crypt", device("part")))), "encrypted")
        self.assertEqual(disk(swaps=head + "/swapfile file 1 0 -2\n", mount_swapfile="/dev/plain ext4\n", device_plain=tree(device("disk"))), "partly")
        self.put("swaps", head)
        # Made of several: each has to be.
        both = device("crypt", device("part")), device("crypt", device("disk"))
        self.assertEqual(disk(device_home=tree(device("raid1", *both))), "encrypted")
        self.assertEqual(disk(device_home=tree(device("raid1", both[0], device("part", device("disk"))))), "partly")
        self.assertEqual(disk(device_home=CRYPT, mount_home="/dev/home btrfs 1-2\n"), "unknown")
        for name in ("dm-0", "sdb1"):
            (self.w / "btrfs/1-2/devices" / name).mkdir(parents=True)
        self.assertEqual(disk(device_dm_0=CRYPT, device_sdb1=PLAIN), "partly")
        self.assertEqual(disk(device_sdb1=CRYPT), "encrypted")
        # What can't be told isn't claimed.
        self.assertEqual(disk(mount_home="overlay overlay\n"), "unknown")
        self.assertEqual(disk(mount_home=""), "unknown")
        self.assertEqual(disk(mount_home="/dev/home ext4\n", device_home=""), "unknown")
        self.assertEqual(disk(device_home='{"blockdevices": []}'), "unknown")
        self.assertEqual(disk(device_home=CRYPT, swaps=""), "encrypted")
        (self.w / "swaps").unlink()
        self.assertEqual(disk(), "unknown")


class Choosing(Made):
    def test_choose_a_tier(self):
        self.assertEqual(self.run_("choose", "basic"), (0, "", ""))
        self.assertEqual(self.calls(), ["stop vesper-ai-setup.service", "enable vesper-ai-setup.service",
                                        "start --no-block vesper-ai-setup.service"])
        self.state(choice="basic", ready="", step="checking", tier="basic")  # At once, not when the unit gets to it.
        self.assertFalse(self.on())
        self.steps.clear()
        self.assertEqual(self.run_("setup"), (0, "", ""))
        self.assertEqual([(step["step"], step.get("done"), step.get("total")) for step in self.steps],
                         [("checking", None, None), ("checking", 0, 40), ("downloading", 10, 40), ("waiting", 20, 40), ("checking", 40, 40),
                          ("may sleep", None, None)])
        self.assertEqual(self.calls(), ["tier ", "models get basic --progress", "enable --now vesper-ai.socket", "disable vesper-ai-setup.service"])
        self.state(choice="basic", ready="basic", step="", done=0, total=0, tier="", why="")
        self.assertTrue(self.on())
        self.assertFalse(self.on("default.target.wants/vesper-ai-setup.service"))
        self.assertEqual([p.name for p in (self.w / "run").iterdir()] + [p.name for p in (self.config / "vesper").iterdir()], ["vesper-ai.lock", "ai.json"])

    def test_the_connection_is_lost(self):
        self.put("code", "3")
        self.assertEqual(self.choose("basic"), 3)  # The unit starts it again.
        self.state(choice="basic", ready="", step="offline", why="what is wrong", tier="basic")
        self.assertFalse(self.on())
        self.assertTrue(self.on("default.target.wants/vesper-ai-setup.service"))  # So does the next login.
        self.put("code", "5")
        self.assertEqual(self.setup_runs(), 3)
        self.state(step="waiting")
        self.put("code", "0")
        self.assertEqual(self.setup_runs(), 0)
        self.state(ready="basic", step="")

    def test_what_somebody_has_to_decide(self):
        for code, step in (("4", "space"), ("1", "failed"), ("130", "failed")):
            with self.subTest(code):
                self.put("code", code)
                self.assertEqual(self.choose("basic"), 4)
                self.state(choice="basic", ready="", step=step, why="what is wrong")
                self.assertFalse(self.on())

    def test_whatever_goes_wrong_is_said(self):
        self.put("progress", "not a line of ours\n")
        self.assertEqual(self.choose("basic"), 4)
        self.state(choice="basic", step="failed")
        self.put("progress", GET)
        self.put("refuses", "enable --now vesper-ai.socket")
        self.assertEqual(self.choose("basic"), 4)
        self.state(choice="basic", ready="basic", step="failed")
        self.put("refuses", "start --no-block vesper-ai-setup.service")
        code, _, err = self.run_("choose", "basic")
        self.assertEqual((code, err), (1, "The download could not be started.\n"))
        self.state(step="failed")

    def test_nobody_is_at_it(self):
        """After a restart the runtime folder is empty."""
        self.run_("choose", "basic")
        (self.w / "run/vesper-ai-setup.json").unlink()
        self.state(choice="basic", step="failed", tier="basic")
        self.assertEqual(self.run_("setup")[0], 0)
        self.state(step="")
        (self.config / "systemd/user/sockets.target.wants/vesper-ai.socket").unlink()
        self.state(choice="basic", ready="basic", step="failed")

    def test_it_does_not_fit_after_all(self):
        verdicts = (ALL.replace("standard: yes, on the graphics chip", "standard: no, needs more"), DEVICES, "needs more"), \
                   (ALL, "Available devices:\n  (none)\n", "its graphics can't be used for this yet"), \
                   (FILES_ONLY.replace("standard: yes, on the graphics chip", "standard: unknown, the NVIDIA card's memory is checked after you choose"), DEVICES,
                    "the graphics card doesn't say how much memory it has"), \
                   ("", DEVICES, "this computer couldn't be looked at")
        for tier, devices, why in verdicts:
            with self.subTest(why):
                self.put("tier", tier)
                self.put("devices", devices)
                self.assertEqual(self.choose("standard"), 4)
                self.assertNotIn("models get standard --progress", self.calls())
                self.state(choice="", ready="", step="unfit", tier="standard", why=why)
                self.assertFalse(self.on("default.target.wants/vesper-ai-setup.service"))
                (self.config / "vesper/ai.json").unlink()

    def test_the_processor_needs_no_graphics(self):
        self.put("devices", "Available devices:\n  (none)\n")
        self.assertEqual(self.run_("choose", "basic")[0], 0)
        self.calls()
        self.assertEqual(self.run_("setup")[0], 0)
        self.assertNotIn("server --list-devices", self.calls())
        self.assertEqual(self.choose("standard"), 4)

    def test_what_counts_after_one_that_does_not_fit(self):
        self.assertEqual(self.choose("basic"), 0)
        self.assertEqual(self.run_("choose", "plus")[0], 0)
        self.assertEqual(self.choose("plus"), 4)  # Clicked twice.
        self.state(choice="basic", ready="basic", step="unfit", tier="plus")
        self.assertTrue(self.on())
        self.run_("choose", "off")
        self.assertEqual(self.choose("plus"), 4)
        self.state(choice="off", ready="basic", step="unfit")
        self.assertFalse(self.on())
        self.put("code", "3")
        self.assertEqual(self.choose("standard"), 3)
        self.run_("choose", "plus")
        code, _, err = self.run_("setup")  # Standard never got here.
        self.assertEqual((code, err), (4, "vesper-ai: plus: unfit: needs 32 GB of memory\n"))
        self.state(choice="off", ready="basic", step="unfit")
        # Nor does one whose models are here count, if it was off and wasn't switched on again yet.
        self.run_("choose", "basic")
        self.assertEqual(self.choose("plus"), 4)
        self.state(choice="off", ready="basic", step="unfit")
        # The same with one in use: it stays in use, and is still what was chosen.
        self.put("code", "0")
        self.assertEqual(self.choose("basic"), 0)
        self.put("code", "3")
        self.assertEqual(self.choose("standard"), 3)
        self.assertEqual(self.choose("plus"), 4)
        self.state(choice="basic", ready="basic", step="unfit")
        self.assertTrue(self.on())
        # Unless its models have gone in the meantime.
        self.put("meanwhile", 'rm "$XDG_DATA_HOME/vesper/ai-models/current.json"')
        self.assertEqual(self.choose("plus"), 4)
        self.state(choice="", ready="", step="unfit")

    def test_the_old_one_works_until_the_new_one_is_there(self):
        self.choose("basic")
        self.put("code", "3")
        self.choose("standard")
        self.state(choice="standard", ready="basic", step="offline")
        self.assertTrue(self.on())
        self.put("code", "0")
        self.put("tier", "")  # The one in use isn't looked at again.
        self.assertEqual(self.choose("basic"), 0)
        self.state(choice="basic", ready="basic", step="")

    def test_off(self):
        self.choose("basic")
        self.calls()
        self.assertEqual(self.run_("choose", "off"), (0, "", ""))
        self.assertEqual(self.calls(), ["stop vesper-ai-setup.service", "disable --now vesper-ai.socket", "stop vesper-ai.service",
                                        "disable vesper-ai-setup.service"])
        found = self.state(choice="off", ready="basic", step="")
        self.assertEqual(found["kept"], (self.data / "vesper/ai-models/current.json").stat().st_size)
        self.assertFalse(self.on())
        # Its unit, if it is started all the same, does nothing.
        tool.write(tool.step_file(), {"step": "checking", "tier": "basic"})
        self.assertEqual(self.run_("setup")[0], 0)
        self.assertEqual(self.calls(), ["disable vesper-ai-setup.service"])
        self.state(choice="off", step="")  # And leaves nothing for a window to wait for.
        self.assertFalse(self.on())

    def test_off_in_the_middle_of_a_download(self):
        self.run_("choose", "basic")
        self.run_("choose", "off")
        self.state(choice="off", step="")
        self.assertFalse(self.on("default.target.wants/vesper-ai-setup.service"))

    def test_off_that_does_not_work(self):
        self.choose("basic")
        self.calls()
        self.put("refuses", "disable --now vesper-ai.socket")
        self.assertEqual(self.run_("choose", "off"), (1, "", "AI could not be switched off.\n"))
        self.assertIn("stop vesper-ai.service", self.calls())  # The rest is done all the same.
        self.state(choice="off", step="failed", tier="off")
        for refused in ("stop vesper-ai.service", "stop vesper-ai-setup.service"):
            self.choose("basic")
            self.put("refuses", refused)
            self.assertEqual(self.run_("choose", "off")[0], 1)
            self.assertFalse(self.on())
            self.state(choice="off", step="failed", tier="off")
        self.choose("basic")
        self.put("refuses", "disable --now vesper-ai.socket")
        self.run_("choose", "off")
        tool.step_file().unlink()  # After a restart it is on again, and that is still said.
        self.state(choice="off", step="failed", tier="off")
        (self.w / "refuses").unlink()
        self.run_("choose", "off")
        self.state(choice="off", step="")

    def test_something_else_is_chosen_meanwhile(self):
        """The setup can't be stopped, or has just passed the point: what it decides doesn't count any more."""
        for tier, choice in (("basic", "off"), ("basic", "standard"), ("plus", "off"), ("plus", "basic")):
            with self.subTest(f"{tier}, then {choice}"):
                self.put("meanwhile", f"echo '{{\"choice\": \"{choice}\"}}' >\"$XDG_CONFIG_HOME/vesper/ai.json\"\n")
                self.assertEqual(self.choose(tier), 0)
                self.assertEqual("enable --now vesper-ai.socket" in self.calls(), choice != "off")
                self.state(choice=choice, step="", **({} if choice == "off" else {"ready": choice}))
                (self.w / "meanwhile").unlink()
                self.run_("choose", "off")

    def test_a_decision_waits_for_somebody_who_chooses(self):
        """The one about a tier that doesn't fit, and the one at the end."""
        holder = ("import fcntl, os, time\nfile = open(os.environ['XDG_RUNTIME_DIR'] + '/vesper-ai.lock', 'w')\n"
                  "fcntl.flock(file, fcntl.LOCK_EX)\nopen(os.environ['W'] + '/held', 'w').close()\ntime.sleep(0.5)\n"
                  "print('released', file=open(os.environ['W'] + '/calls', 'a'), flush=True)\n")
        self.put("holder.py", holder)
        self.put("meanwhile", f'"{sys.executable}" "$W/holder.py" >/dev/null 2>&1 &\nwhile [ ! -e "$W/held" ]; do sleep 0.01; done\nrm "$W/meanwhile"\n')
        kept = (self.w / "meanwhile").read_text()
        for tier, decision in (("basic", "enable --now vesper-ai.socket"), ("plus", "disable vesper-ai-setup.service")):
            with self.subTest(tier):
                (self.w / "held").unlink(missing_ok=True)
                self.put("meanwhile", kept)
                self.put("tier", ALL)
                self.choose(tier)
                calls = self.calls()
                self.assertLess(calls.index("released"), calls.index(decision), calls)

    def test_one_at_a_time(self):
        """While somebody chooses, another choice, "remove" and the setup's decisions wait."""
        self.choose("basic")
        for words in (("choose", "off"), ("remove",), ("setup",)):
            with self.subTest(words):
                process = [sys.executable, "-c", f"import fcntl, sys\nfile = open({str(tool.lock_file())!r}, 'w')\n"
                           "fcntl.flock(file, fcntl.LOCK_EX)\nprint(flush=True)\nsys.stdin.read()"]
                with subprocess.Popen(process, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as other:
                    other.stdout.readline()
                    self.calls()
                    with mock.patch.object(tool, "Problem", tool.Problem):
                        waits = threading.Thread(target=lambda: self.run_(*words))
                        waits.start()
                        time.sleep(0.3)
                        self.assertTrue(waits.is_alive())
                        self.assertEqual(self.calls(), [])
                        other.stdin.close()
                        waits.join(10)
                        self.assertFalse(waits.is_alive())

    def test_nobody_is_at_it_any_more(self):
        """Something has ended the setup from outside, or a window was closed before it could start it."""
        for step in ("checking", "downloading", "waiting", "offline"):
            with self.subTest(step):
                self.run_("choose", "basic")
                tool.write(tool.step_file(), {"step": step, "tier": "basic", "done": 5})
                self.state(step=step, done=5)
                self.put("active", "activating\n")
                self.state(step=step)
                self.put("active", "inactive\n")
                self.state(step="failed", tier="basic", done=0)
                with tool.alone():  # It is about to be started.
                    self.state(step=step)

    def test_it_ends_while_somebody_asks(self):
        self.run_("choose", "basic")

        def ended():
            with open(tool.lock_file(), "a") as file:  # And nobody can start it at this moment.
                self.assertRaises(BlockingIOError, fcntl.flock, file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            tool.step_file().unlink(missing_ok=True)
            return False

        with mock.patch.object(tool, "at_work", ended):
            self.assertEqual(tool.step_now(), {})

    def test_remove(self):
        self.choose("basic")
        self.calls()
        code, _, err = self.run_("remove")
        self.assertEqual((code, self.calls()), (1, []))
        self.assertIn("Choose Off first", err)
        self.run_("choose", "off")
        (self.data / "vesper/ai-models").rename(self.data / "away")
        self.assertEqual(self.run_("remove")[0], 1)  # The stand-in finds nothing to delete.
        (self.data / "away").rename(self.data / "vesper/ai-models")
        self.assertEqual(self.run_("remove")[0], 0)
        self.state(choice="off", ready="", kept=0, step="")

    def test_a_choice_that_is_not_ours(self):
        (self.config / "vesper").mkdir(parents=True)
        for text in ('{"choice": "huge"}', '["basic"]', "nothing", '{"choice": ["basic"]}'):
            (self.config / "vesper/ai.json").write_text(text)
            self.state(choice="")
            self.run_("setup")
        (self.data / "vesper/ai-models").mkdir(parents=True)
        (self.data / "vesper/ai-models/current.json").write_text('{"tier": "huge"}')
        self.state(ready="")
        self.assertEqual(set(self.calls()), {"disable vesper-ai-setup.service"})


class Command(Made):
    def test_wrong_words(self):
        for words in ((), ("choose",), ("choose", "huge"), ("choose", ""), ("choose", "basic", "x"), ("state", "x"), ("get", "basic")):
            code, out, err = self.run_(*words)
            self.assertEqual((code, out, err[:16]), (2, "", "usage: vesper-ai"))
        self.assertEqual(self.calls(), [])
        self.assertIn("choose TIER", self.run_("--help")[1])
        self.assertNotIn("Author", self.run_("--help")[1])

    def test_root(self):
        with mock.patch.object(os, "geteuid", lambda: 0):
            code, _, err = self.run_("choose", "basic")
        self.assertEqual((code, self.calls()), (1, []))
        self.assertIn("without sudo", err)

    def test_a_folder_that_cannot_be_written(self):
        self.config.write_text("a file")
        code, _, err = self.run_("choose", "basic")
        self.assertEqual((code, self.calls()), (1, []))
        self.assertIn("can't be used", err)
        for file in (self.w / "run").iterdir():
            file.unlink()
        # Nothing half-written stays when the disk is full.
        with mock.patch.object(Path, "replace", side_effect=OSError(28, "No space left on device")):
            self.assertRaises(OSError, tool.write, self.w / "run/x.json", {})
        self.assertEqual(os.listdir(self.w / "run"), [])

    def test_a_folder_that_is_not_a_whole_path(self):
        with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": "config"}):
            self.assertEqual(tool.choice_file(), self.home / ".config/vesper/ai.json")

    def test_without_a_desktop(self):
        """Nothing to keep awake is no reason not to download."""
        mock.patch.stopall()
        with mock.patch.dict(sys.modules, {"gi": None}):
            self.assertIsNone(module("vesper-ai").stay_awake())

    def test_awake(self):
        """What Plasma's power management is asked, tried on Debian 13; and that the connection is kept, which it asks for."""
        mock.patch.stopall()
        gi = types.ModuleType("gi.repository")
        gi.Gio, gi.GLib = mock.MagicMock(), mock.MagicMock()
        with mock.patch.dict(sys.modules, {"gi": types.ModuleType("gi"), "gi.repository": gi}):
            self.assertIs(module("vesper-ai").stay_awake(), gi.Gio.bus_get_sync.return_value)
            self.assertEqual(gi.Gio.bus_get_sync.return_value.call_sync.call_args[0][:4],
                             ("org.freedesktop.PowerManagement", "/org/freedesktop/PowerManagement/Inhibit",
                              "org.freedesktop.PowerManagement.Inhibit", "Inhibit"))
            gi.Gio.bus_get_sync.return_value.call_sync.side_effect = RuntimeError("no such service")
            self.assertIsNone(module("vesper-ai").stay_awake())

    def test_awake_later(self):
        """After a login the download can be earlier than the desktop."""
        asked = []
        with mock.patch.object(tool, "stay_awake", lambda: asked.append(1)), mock.patch.object(tool, "AWAKE_AGAIN", 0):
            self.assertEqual(self.choose("basic"), 0)
        self.assertEqual(len(asked), 5)  # At the start and at each line.
        # Once that has worked it is kept until the end.
        answers = [None, None, Awake(self.steps)]
        with mock.patch.object(tool, "stay_awake", lambda: answers.pop(0)), mock.patch.object(tool, "AWAKE_AGAIN", 0):
            self.steps.clear()
            self.assertEqual(self.choose("basic"), 0)
        self.assertEqual(answers, [])
        self.assertEqual([step["step"] for step in self.steps][-2:], ["checking", "may sleep"])
        asked.clear()
        with mock.patch.object(tool, "stay_awake", lambda: asked.append(1)):
            self.assertEqual(self.choose("basic"), 0)
        self.assertEqual(len(asked), 1)


unittest.main(argv=["ai_choice_test"], verbosity=0)
PY

# The unit: what makes it go on after a restart and without a connection, and stop after anything else.
unit=src/vesper-ai/usr/lib/systemd/user/vesper-ai-setup.service
for line in 'ExecStart=/usr/bin/vesper-ai setup' Restart=on-failure 'RestartPreventExitStatus=1 2 4' StartLimitIntervalSec=0 WantedBy=default.target; do
	grep -qxF "$line" "$unit" || fail "vesper-ai-setup.service has no $line"
done
echo 'ai_choice_test: ok'
