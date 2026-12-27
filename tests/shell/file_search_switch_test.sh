#!/bin/sh
# file_search_switch_test.sh
#
# vesper-file-search, which switches between Baloo and Vesper's own search, with stand-ins for
# the programs it calls.
#
# Author: Kayyleb
# Created: 2026-12-16
# License: GPL-3.0-or-later

set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d /tmp/vesper-switch.XXXXXXXX)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/bin" "$work/runners" "$work/run"
chmod 700 "$work/run"
export XDG_RUNTIME_DIR="$work/run"
# Like util-linux flock, lock the inherited open file description so the calling
# shell retains the lock. Shorten the wait to keep contention tests fast.
cat >"$work/bin/flock" <<'FAKE'
#!/usr/bin/env python3
import fcntl
import os
from pathlib import Path
import sys
import time

args = sys.argv[1:]
shared = args[:1] == ["-s"]
flag, timeout, fd = args[1:] if shared else args
assert flag == "-w" and float(timeout) > 0
mode = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
waiting = os.environ.get("TEST_FLOCK_WAITING")
deadline = time.monotonic() + (float(timeout) if waiting else 0.1)
while True:
    try:
        fcntl.flock(int(fd), mode | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if waiting:
            Path(waiting).touch()
        if time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.01)
FAKE
chmod +x "$work/bin/flock"
cat >"$work/bin/kreadconfig6" <<'FAKE'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
# The test gives each invocation a private cwd shared by its three fakes.
log = Path("calls")
previous = [json.loads(line)[0] for line in log.read_text().splitlines()]
with log.open("a") as stream:
    print(json.dumps([tool, *args]), file=stream)

config = Path("krunnerrc")
keys = json.loads(config.read_text())


def enabled(key, default):
    return keys.get(key, default).lower() in ("yes", "on", "1", "true")


if tool == "busctl":
    # What KRunner would read now: the signal must come after the last write.
    with Path("told").open("a") as stream:
        print(json.dumps([enabled("vesper-searchEnabled", "false"), enabled("baloosearchEnabled", "true")]),
              file=stream)
    sys.exit(int(os.environ["SIGNAL_RC"]))
if tool == "systemctl":
    sys.exit(int(os.environ["SERVICE_RC"]))
if tool == "vesper-search":
    sys.exit(int(os.environ["TEXTS_RC"]))

if "--type" not in args or args[args.index("--type") + 1] != "bool":
    print("fake KConfig expects --type bool", file=sys.stderr)
    sys.exit(2)
key = args[args.index("--key") + 1]
if tool == "kreadconfig6":
    if previous.count(tool) + 1 == int(os.environ["FAIL_READ"]):
        sys.exit(2)
    default = args[args.index("--default") + 1]
    sys.exit(0 if enabled(key, default) else 1)

value = args[-1]
if f"{key}={value}" == os.environ["FAIL_WRITE"]:
    sys.exit(1)
if key != os.environ["LOCK_KEY"]:
    keys[key] = value
    config.write_text(json.dumps(keys))

# Sample after every acknowledged write, including an immutable key.
if enabled("vesper-searchEnabled", "false") and enabled("baloosearchEnabled", "true"):
    with Path("both").open("a") as stream:
        print(f"both enabled after writing {key} {value}", file=stream)
FAKE
chmod +x "$work/bin/kreadconfig6"
ln -s kreadconfig6 "$work/bin/kwriteconfig6"
ln -s kreadconfig6 "$work/bin/systemctl"
ln -s kreadconfig6 "$work/bin/busctl"
ln -s kreadconfig6 "$work/bin/vesper-search"

python3 -I - "$work" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import fcntl
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import subprocess
import sys
import time
import unittest

work = Path(sys.argv.pop()).resolve()
switch = Path("config/includes.chroot/usr/local/bin/vesper-file-search").resolve()
runners = work / "runners"
vk, bk = "vesper-searchEnabled", "baloosearchEnabled"
flags = ["--file", "krunnerrc", "--group", "Plugins", "--key"]
reads = [["kreadconfig6", *flags, key, "--type", "bool", "--default", default]
         for key, default in ((vk, "false"), (bk, "true"))]


def write(key, value):
    return ["kwriteconfig6", *flags, key, "--type", "bool", value]


# The signal that makes KRunner reload its runners, exactly as KConfig's own.
tell = [["busctl", "--user", "emit", "/krunnerrc", "org.kde.kconfig.notify", "ConfigChanged",
         "a{saay}", "1", "Plugins", "0"]]


class FileSearch(unittest.TestCase):
    def invoke(self, args, keys, calls, *, rc=0, stdout=None, stderr=(),
               fail_read=0, fail_write="", lock="", service_rc=0, default_dir=False,
               runtime=work / "run", unprivileged=False, both_after=None, waiting=None,
               signal_rc=0, texts_rc=0):
        if keys is not None:
            (work / "krunnerrc").write_text(json.dumps(keys))
        (work / "calls").write_text("")
        (work / "both").write_text("")
        (work / "told").write_text("")
        env = dict(os.environ, HOME=str(work), XDG_CONFIG_HOME=str(work),
                   PATH=str(work / "bin") + os.pathsep + os.environ["PATH"],
                   VESPER_RUNNER_DIR=str(runners), FAIL_READ=str(fail_read), FAIL_WRITE=fail_write,
                   LOCK_KEY=lock, SERVICE_RC=str(service_rc), SIGNAL_RC=str(signal_rc),
                   TEXTS_RC=str(texts_rc))
        if waiting:
            env["TEST_FLOCK_WAITING"] = str(waiting)
        if default_dir:
            del env["VESPER_RUNNER_DIR"]
        if runtime is None:
            env.pop("XDG_RUNTIME_DIR")
        else:
            env["XDG_RUNTIME_DIR"] = str(runtime)
        program = switch
        credentials = {}
        if unprivileged and os.geteuid() == 0:
            # CI runs as root, which can write through mode 0444. Only the
            # switch subprocess needs to run as an ordinary user for this check.
            nobody = pwd.getpwnam("nobody")
            credentials = dict(user=nobody.pw_uid, group=nobody.pw_gid, extra_groups=[])
            work.chmod(0o711)
            program = work / switch.name
            shutil.copy2(switch, program)
        try:
            result = subprocess.run([str(program), *args], env=env, cwd=work, capture_output=True,
                                    timeout=10, **credentials)
        finally:
            if credentials:
                work.chmod(0o700)
        actual = [json.loads(line) for line in (work / "calls").read_text().splitlines()]
        unsafe = (work / "both").read_text()
        self.assertEqual(result.returncode, rc, f"stderr={result.stderr!r}, calls={actual}")
        self.assertEqual(actual, calls, f"args={args}, stderr={result.stderr!r}")
        # Told once at most, and of the state the switch left behind.
        final = json.loads((work / "krunnerrc").read_text()) if (work / "krunnerrc").is_file() else {}
        on = [final.get(k, d).lower() in ("yes", "on", "1", "true") for k, d in ((vk, "false"), (bk, "true"))]
        told = [json.loads(line) for line in (work / "told").read_text().splitlines()]
        self.assertEqual(told, [on] * actual.count(tell[0]))
        self.assertLessEqual(len(told), 1)
        if stdout is not None:
            self.assertEqual(result.stdout, stdout)
        for message in stderr:
            self.assertIn(message.encode(), result.stderr)
        if both_after is None:
            self.assertFalse(unsafe, unsafe)
        else:
            self.assertEqual(unsafe.splitlines(), [both_after])
        if args in (["vesper"], ["baloo"]) and rc in (1, 4):
            self.assertEqual(json.loads((work / "krunnerrc").read_text()), keys,
                             f"args={args}, stderr={result.stderr!r}")

    def test_status(self):
        for keys, status in [
            ({}, "baloo"), ({bk: "off"}, "none"), ({vk: "YES"}, "both"),
            ({vk: "oN", bk: "false"}, "vesper"), ({vk: "1", bk: "0"}, "vesper"),
            ({vk: "TrUe", bk: "YeS"}, "both"), ({vk: "no", bk: "OFF"}, "none"),
        ]:
            with self.subTest(keys=keys):
                self.invoke([], keys, reads, stdout=(status + "\n").encode())
        for n in (1, 2):
            with self.subTest(failed_read=n):
                self.invoke([], {}, reads[:n], rc=1, stdout=b"", stderr=("can't read krunnerrc",),
                            fail_read=n)

    def test_lock_contention(self):
        with (work / "run/vesper-file-search.lock").open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            self.invoke(["vesper"], {}, [], rc=4, stderr=("another switch",))
            self.invoke([], {}, [], rc=4, stdout=b"", stderr=("a switch is running",))
            fcntl.flock(held, fcntl.LOCK_SH)
            self.invoke([], {}, reads, stdout=b"baloo\n")

        fresh = work / "unused-runtime"
        fresh.mkdir(mode=0o700)
        self.invoke([], {}, reads, stdout=b"baloo\n", runtime=fresh)
        self.assertTrue((fresh / "vesper-file-search.lock").is_file())
        self.invoke([], {}, reads, stdout=b"baloo\n", runtime=None)

    def test_read_during_switch(self):
        # Pause the writer between turning Vesper off and turning Baloo on.
        config = work / "krunnerrc"
        waiting = work / "reader-blocked"
        with ThreadPoolExecutor(max_workers=1) as pool:
            with (work / "run/vesper-file-search.lock").open("a") as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                config.write_text(json.dumps({vk: "true", bk: "false"}))
                result = pool.submit(self.invoke, [], None, reads, stdout=b"baloo\n", waiting=waiting)
                deadline = time.monotonic() + 4
                while not waiting.exists() and not result.done() and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertTrue(waiting.exists(), "reader never waited for the writer's lock")
                self.assertEqual((work / "calls").read_text(), "")
                config.write_text(json.dumps({vk: "false", bk: "false"}))
                config.write_text(json.dumps({vk: "false", bk: "true"}))
            result.result()

    def test_runtime_directory(self):
        for runtime in (None, work / "missing", work / "krunnerrc"):
            with self.subTest(runtime=runtime):
                self.invoke(["vesper"], {}, [], rc=1, stderr=("XDG_RUNTIME_DIR",), runtime=runtime)

        restricted = work / "restricted"
        restricted.mkdir(mode=0o555)
        try:
            self.invoke(["vesper"], {}, [], rc=1, stderr=("XDG_RUNTIME_DIR",),
                        runtime=restricted, unprivileged=True)
            if os.geteuid() == 0:
                os.chown(restricted, pwd.getpwnam("nobody").pw_uid, -1)
            restricted.chmod(0o700)
            (restricted / "vesper-file-search.lock").touch(mode=0o444)
            self.invoke(["vesper"], {}, [], rc=1, stderr=("can't open",),
                        runtime=restricted, unprivileged=True)
        finally:
            restricted.chmod(0o700)

    def test_usage(self):
        for args in (["other"], [""], ["vesper", "baloo"]):
            with self.subTest(args=args):
                self.invoke(args, {}, [], rc=2, stderr=("vesper-file-search vesper", "vesper-file-search baloo"))

    def test_switch(self):
        for target, new, old, plugin, action in (
            ("vesper", vk, bk, "vesper-search.desktop", "enable"),
            ("baloo", bk, vk, "plasma-runner-baloosearch.desktop", "disable"),
        ):
            service = [["systemctl", "--user", action, "--now", "vesper-search.service"]]
            if target == "baloo":
                # The service has stopped by then, whatever came of that.
                service.append(["vesper-search", "ctl", "content", "off"])
            off, on = write(old, "false"), write(new, "true")
            # The outgoing key is read back before the incoming one is turned on.
            check = reads[1] if old == bk else reads[0]
            check_new = reads[0] if new == vk else reads[1]
            undo = [write(new, "false"), check_new, write(old, "true"), check] + tell
            initial = {old: "true", new: "false"}
            change = reads + [off, check, on] + reads
            changed = change + tell + service
            args = [target]
            path = runners / plugin
            with self.subTest(target=target, case="default plugin directory"):
                installed = Path("/usr/share/krunner/dbusplugins") / plugin
                if installed.is_file():
                    self.invoke(args, initial, changed, default_dir=True)
                else:
                    self.invoke(args, initial, [], rc=1, stderr=("is not installed", str(installed)),
                                default_dir=True)
            # Leave the other plugin installed so checking the wrong file is observable.
            for filename in ("vesper-search.desktop", "plasma-runner-baloosearch.desktop"):
                (runners / filename).touch()
            path.unlink()
            with self.subTest(target=target, case="missing"):
                self.invoke(args, initial, [], rc=1, stderr=("is not installed",))
            path.touch()
            with self.subTest(target=target, case="already selected"):
                self.invoke(args, {old: "false", new: "true"}, reads + tell + service)
            for start in (initial, {old: "false", new: "false"}, {old: "true", new: "true"}):
                with self.subTest(target=target, start=start):
                    self.invoke(args, start, changed)
            with self.subTest(target=target, case="first write fails"):
                self.invoke(args, initial, reads + [off] + undo, rc=1, fail_write=old + "=false")
            with self.subTest(target=target, case="second write fails"):
                self.invoke(args, initial, reads + [off, check, on] + undo, rc=1, fail_write=new + "=true")
            with self.subTest(target=target, immutable=new):
                self.invoke(args, initial, change + undo, rc=1, stderr=("still says",), lock=new)
            with self.subTest(target=target, immutable=old):
                self.invoke(args, initial, reads + [off, check], rc=1, stderr=("keeps",), lock=old)
            with self.subTest(target=target, case="service unavailable"):
                self.invoke(args, initial, changed, rc=3, service_rc=1, stderr=("vesper-search.service",))
                self.assertEqual(json.loads((work / "krunnerrc").read_text()), {old: "false", new: "true"})
                self.invoke(args, None, reads + tell + service)
            with self.subTest(target=target, case="the launcher can't be told"):
                untold = "couldn't tell the launcher"
                self.invoke(args, initial, changed, rc=6, signal_rc=1, stderr=(untold,))
                self.assertEqual(json.loads((work / "krunnerrc").read_text()), {old: "false", new: "true"})
                # Again, still not told; then told.
                self.invoke(args, None, reads + tell + service, rc=6, signal_rc=1, stderr=(untold,))
                self.invoke(args, None, reads + tell + service)
                # The service too: the launcher's search is what the exit code is about.
                self.invoke(args, initial, changed, rc=6, signal_rc=1, service_rc=1,
                            stderr=(untold, "vesper-search.service"))
                if target == "baloo":
                    # Text that is left is the worst of it, and said whatever else went wrong.
                    left = "text of documents"
                    for codes in ({}, {"service_rc": 1}, {"signal_rc": 1}):
                        self.invoke(args, initial, changed, rc=7, texts_rc=1, stderr=(left,), **codes)
                        self.assertEqual(json.loads((work / "krunnerrc").read_text()),
                                         {old: "false", new: "true"})
                    # Gone, but the search's own settings are damaged: Baloo is in use, and that's it.
                    self.invoke(args, initial, changed, texts_rc=3)
                    self.invoke(args, None, reads + tell + service)
                # A switch that failed is that, told or not.
                self.invoke(args, initial, change + undo, rc=1, signal_rc=1, stderr=("still says",), lock=new)
            for n in (1, 2, 3, 4, 5):
                expected = (reads[:n] if n <= 2 else reads + [off, check] + undo if n == 3
                            else reads + [off, check, on] + reads[:n - 3] + undo)
                with self.subTest(target=target, failed_read=n):
                    self.invoke(args, initial, expected, rc=1, stderr=("can't read krunnerrc",), fail_read=n)
            for value, both_after in (("false", None), ("true", f"both enabled after writing {old} true")):
                start = {old: value, new: value}
                with self.subTest(target=target, start=start, failed_read=5):
                    self.invoke(args, start, change + [write(new, value), write(old, value), check_new, check] + tell,
                                rc=1, stderr=("can't read krunnerrc",), fail_read=5, both_after=both_after)

            # A failed fourth read starts undo with the new key on. Never
            # re-enable the old key until the read-back confirms the new one off.
            until_failure = reads + [off, check, on, reads[0]]
            for failed_write, rollback, final in (
                (new + "=false", undo[:2] + tell, {old: "false", new: "true"}),
                (old + "=true", undo, {old: "false", new: "false"}),
            ):
                with self.subTest(target=target, undo_write=failed_write):
                    self.invoke(args, initial, until_failure + rollback, rc=5, fail_read=4,
                                fail_write=failed_write, stderr=("may be incomplete",))
                    self.assertEqual(json.loads((work / "krunnerrc").read_text()), final)
            with self.subTest(target=target, case="unreadable undo"):
                self.invoke(args, initial, reads + [off, check, on] + undo[:2] + tell, rc=5, fail_read=4,
                            fail_write=new + "=true", stderr=("may be incomplete",))

    def test_without_vesper_search(self):
        # Then there is no text either. Its stand-in goes; a real one must not be found instead.
        (work / "bin/vesper-search").unlink()
        try:
            if not shutil.which("vesper-search"):
                self.invoke(["baloo"], {vk: "false", bk: "true"}, reads + tell
                            + [["systemctl", "--user", "disable", "--now", "vesper-search.service"]])
        finally:
            (work / "bin/vesper-search").symlink_to("kreadconfig6")

    def test_launcher_runners(self):
        ui = Path("src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.launcher/contents/ui")
        qml = re.sub(r"//[^\n]*|/\*.*?\*/", "", (ui / "main.qml").read_text(), flags=re.S)
        binding = re.search(r"\brunners\s*:\s*\[([^\]]*)\]", qml)
        self.assertIsNotNone(binding, "missing launcher runners list")
        self.assertTrue({"vesper-search", "baloosearch"} <= set(re.findall(r'"([^"]+)"', binding[1])))


unittest.main()
PY
