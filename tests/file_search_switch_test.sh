#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/bin" "$work/runners"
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


if tool == "systemctl":
    sys.exit(int(os.environ["SERVICE_RC"]))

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
if key == os.environ["FAIL_WRITE"]:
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

python3 -I - "$work" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest

work = Path(sys.argv.pop()).resolve()
switch = Path("config/includes.chroot/usr/local/bin/vesper-file-search").resolve()
runners = work / "runners"
vk, bk = "vesper-searchEnabled", "baloosearchEnabled"
flags = ["--file", "krunnerrc", "--group", "Plugins", "--key"]
reads = [["kreadconfig6", *flags, key, "--type", "bool", "--default", default]
         for key, default in ((vk, "false"), (bk, "true"))]


def write(key, value):
    return ["kwriteconfig6", "--notify", *flags, key, "--type", "bool", value]


class FileSearch(unittest.TestCase):
    def invoke(self, args, keys, calls, *, rc=0, stdout=None, stderr=(),
               fail_read=0, fail_write="", lock="", service_rc=0, default_dir=False):
        (work / "krunnerrc").write_text(json.dumps(keys))
        (work / "calls").write_text("")
        (work / "both").write_text("")
        env = dict(os.environ, HOME=str(work), XDG_CONFIG_HOME=str(work),
                   PATH=str(work / "bin") + os.pathsep + os.environ["PATH"],
                   VESPER_RUNNER_DIR=str(runners), FAIL_READ=str(fail_read), FAIL_WRITE=fail_write,
                   LOCK_KEY=lock, SERVICE_RC=str(service_rc))
        if default_dir:
            del env["VESPER_RUNNER_DIR"]
        result = subprocess.run([str(switch), *args], env=env, cwd=work, capture_output=True)
        actual = [json.loads(line) for line in (work / "calls").read_text().splitlines()]
        unsafe = (work / "both").read_text()
        self.assertEqual(result.returncode, rc, f"stderr={result.stderr!r}, calls={actual}")
        self.assertEqual(actual, calls, f"args={args}, stderr={result.stderr!r}")
        if stdout is not None:
            self.assertEqual(result.stdout, stdout)
        for message in stderr:
            self.assertIn(message.encode(), result.stderr)
        self.assertFalse(unsafe, unsafe)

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
            off, on, undo = write(old, "false"), write(new, "true"), write(old, "true")
            # The outgoing key is read back before the incoming one is turned on.
            check = reads[1] if old == bk else reads[0]
            initial = {old: "true", new: "false"}
            change = reads + [off, check, on] + reads
            args = [target]
            path = runners / plugin
            with self.subTest(target=target, case="default plugin directory"):
                installed = Path("/usr/share/krunner/dbusplugins") / plugin
                if installed.is_file():
                    self.invoke(args, initial, change + service, default_dir=True)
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
                self.invoke(args, {old: "false", new: "true"}, reads + service)
            for start in (initial, {old: "false", new: "false"}, {old: "true", new: "true"}):
                with self.subTest(target=target, start=start):
                    self.invoke(args, start, change + service)
            with self.subTest(target=target, case="first write fails"):
                self.invoke(args, initial, reads + [off], rc=1, fail_write=old)
            with self.subTest(target=target, case="second write fails"):
                self.invoke(args, initial, reads + [off, check, on, undo], rc=1, fail_write=new)
            with self.subTest(target=target, immutable=new):
                self.invoke(args, initial, change, rc=1, stderr=("still says",), lock=new)
            with self.subTest(target=target, immutable=old):
                self.invoke(args, initial, reads + [off, check], rc=1, stderr=("keeps",), lock=old)
            with self.subTest(target=target, case="service unavailable"):
                self.invoke(args, initial, change + service, service_rc=1, stderr=("vesper-search.service",))
            for n in (1, 2, 3, 4, 5):
                expected = (reads[:n] if n <= 2 else reads + [off, check] if n == 3
                            else reads + [off, check, on] + reads[:n - 3])
                with self.subTest(target=target, failed_read=n):
                    self.invoke(args, initial, expected, rc=1, stderr=("can't read krunnerrc",), fail_read=n)

    def test_launcher_runners(self):
        ui = Path("config/includes.chroot/usr/share/plasma/plasmoids/org.vesper.launcher/contents/ui")
        qml = re.sub(r"//[^\n]*|/\*.*?\*/", "", (ui / "main.qml").read_text(), flags=re.S)
        binding = re.search(r"\brunners\s*:\s*\[([^\]]*)\]", qml)
        self.assertIsNotNone(binding, "missing launcher runners list")
        self.assertTrue({"vesper-search", "baloosearch"} <= set(re.findall(r'"([^"]+)"', binding[1])))


unittest.main()
PY
