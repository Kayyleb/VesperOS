#!/bin/sh
# disk_name_test.sh
#
# vesper-diskname, the installer's step that names the opened encrypted disk, with a stand-in for
# dmsetup that renames files in a folder, and one for Calamares.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/bin" "$work/mapper"
cat >"$work/bin/dmsetup" <<'SH'
#!/bin/sh
echo "$*" >>"$CALLS"
[ "$#:$1" = 3:rename ] || exit 99
[ -e "$MAPPER/$2" ] || { echo 'Device does not exist.' >&2; exit 1; }
[ ! -e "$MAPPER/$3" ] || { echo "rename ioctl on $2 failed: Device or resource busy" >&2; exit 1; }
# With NO_FILE the disk gets its name, but its file doesn't appear.
if [ "$3" = "${NO_FILE:-}" ]; then : >"$MAPPER/hidden"; exit 0; fi
mv "$MAPPER/$2" "$MAPPER/$3"
SH
chmod +x "$work/bin/dmsetup"
cat >"$work/libcalamares.py" <<'PY'
import copy


class Storage(dict):
    """As in Calamares: what value() gives is a copy, and only insert() changes something."""
    def value(self, key):
        return copy.deepcopy(self.get(key))

    def insert(self, key, value):
        self[key] = copy.deepcopy(value)


class utils:
    said = []
    debug = warning = staticmethod(lambda text: utils.said.append(text))


globalstorage = Storage()
PY
CALLS="$work/calls" MAPPER="$work/mapper" PATH="$work/bin:$PATH" PYTHONPATH="$work" PYTHONDONTWRITEBYTECODE=1 \
	python3 - config/includes.chroot/usr/lib/calamares/modules/vesper-diskname/main.py <<'PY'
import importlib.util
import os
import sys
from pathlib import Path

import libcalamares as cal

spec = importlib.util.spec_from_file_location("diskname", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
assert module.MAPPER == "/dev/mapper"
mapper = Path(os.environ["MAPPER"])
module.MAPPER = str(mapper)
calls = Path(os.environ["CALLS"])

ESP = {"mountPoint": "/boot/efi", "fs": "fat32", "device": "/dev/vda1", "claimed": True}
BOOT = {"mountPoint": "/boot", "fs": "ext4", "device": "/dev/vda2", "claimed": True}


def secret(name, mount_point, fs="ext4", claimed=True):
    return {"mountPoint": mount_point, "fs": fs, "fsName": "luks2", "device": "/dev/" + name, "claimed": claimed,
            "luksMapperName": "luks-" + name, "luksPassphrase": "secret words"}


def case(label, partitions, names, open_disks=None, renames=None, warns=False):
    """names: what the partitions' disks are called afterwards, in the list and in /dev/mapper."""
    for path in mapper.iterdir():
        path.unlink()
    calls.write_text("")
    cal.utils.said.clear()
    cal.globalstorage.clear()
    if partitions is not None:
        cal.globalstorage.insert("partitions", partitions)
    for name in open_disks or [row["luksMapperName"] for row in partitions or [] if "luksMapperName" in row]:
        (mapper / name).touch()
    assert module.run() is None, (label, "the installation must go on")
    after = cal.globalstorage.value("partitions")
    assert [row.get("luksMapperName") for row in after or []] == names, (label, after)
    # Nothing else in the list has changed.
    assert [{**row, "luksMapperName": 0} for row in after or []] == [{**row, "luksMapperName": 0} for row in partitions or []], label
    for name in filter(None, names):
        assert (mapper / name).exists(), (label, name, "is in the list, but not open")
    assert len(calls.read_text().splitlines()) == (len([n for n in names if n and n.startswith("Vesper")])
                                                   if renames is None else renames), (label, calls.read_text())
    assert ("keeps its name" in " ".join(cal.utils.said)) == warns, (label, cal.utils.said)
    assert "secret words" not in " ".join(cal.utils.said) + calls.read_text(), (label, "tells the passphrase")
    print("PASS:", label)


case("an encrypted /", [ESP, BOOT, secret("vda3", "/")], [None, None, "Vesper"])
case("nothing encrypted", [ESP, {**BOOT, "mountPoint": "/"}], [None, None], renames=0)
case("no partitions", None, [], renames=0)
case("/home and swap of their own", [secret("a", "/"), secret("b", "/home"), secret("c", "", "linuxswap")],
     ["Vesper", "Vesper-home", "Vesper-swap"])
case("a folder with other characters", [secret("a", "/srv/my files/é")], ["Vesper-srv-my-files"])
# Another system's disk that is open too keeps its name.
case("beside another encrypted system", [secret("other", "", claimed=False), secret("swap", "", "linuxswap", claimed=False), secret("a", "/")],
     ["luks-other", "luks-swap", "Vesper"])
case("the name is taken", [secret("a", "/"), secret("b", "/home")], ["luks-a", "Vesper-home"],
     open_disks=["luks-a", "luks-b", "Vesper"], renames=2, warns=True)
case("two for one name", [secret("a", "", "linuxswap"), secret("b", "", "linuxswap")], ["Vesper-swap", "luks-b"], renames=2, warns=True)
case("it runs a second time", [{**secret("a", "/"), "luksMapperName": "Vesper"}], ["Vesper"], renames=0)

os.environ["NO_FILE"] = "Vesper"
real = module.rename


def rename(old, new):
    """Back again: the disk is there under the new name, though its file isn't."""
    if old == "Vesper":
        (mapper / "hidden").unlink()
        calls.write_text(calls.read_text() + f"rename {old} {new}\n")
    else:
        real(old, new)


module.rename = rename
case("no file for the new name", [secret("a", "/")], ["luks-a"], renames=2, warns=True)
module.rename = real
del os.environ["NO_FILE"]

os.environ["PATH"] = "/nonexistent"
case("no dmsetup", [secret("a", "/")], ["luks-a"], renames=0, warns=True)
PY
echo 'disk_name_test: ok'
