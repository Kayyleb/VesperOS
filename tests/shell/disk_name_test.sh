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
mkdir "$work/bin" "$work/mapper" "$work/block"
cat >"$work/bin/dmsetup" <<'SH'
#!/bin/sh
# As the kernel: the name is in /sys at once, the file in /dev/mapper comes from udev.
echo "$*" >>"$CALLS"
[ "$#:$1" = 3:rename ] || exit 99
disk=$(grep -lx "$2" "$BLOCK"/*/dm/name) || { echo 'Device does not exist.' >&2; exit 1; }
! grep -qx "$3" "$BLOCK"/*/dm/name || { echo "rename ioctl on $2 failed: Device or resource busy" >&2; exit 1; }
[ "$3" != "${STUCK:-}" ] || { echo 'no way back' >&2; exit 1; }
echo "$3" >"$disk"
[ ! -L "$MAPPER/$2" ] || rm "${MAPPER:?}/${2:?}"
[ "$3" = "${NO_FILE:-}" ] || ln -s "../block/$(basename "${disk%/dm/name}")" "$MAPPER/$3"
[ "$3" != "${FAILS_LATE:-}" ] || { echo 'udev did not answer' >&2; exit 1; }
[ "$3" != "${HANGS:-}" ] || exec sleep 30
SH
chmod +x "$work/bin/dmsetup"
cat >"$work/libcalamares.py" <<'PY'
import copy


class Storage(dict):
    """As in Calamares: what value() gives is a copy, only insert() changes something, and that
    takes no number of 2**63 or more, though value() gives them."""
    def value(self, key):
        return copy.deepcopy(self.get(key))

    def insert(self, key, value):
        for number in [n for row in value for n in row.values() if type(n) is int]:
            if not -2**63 <= number < 2**63:
                raise SystemError("insert returned a result with an exception set")
        self[key] = copy.deepcopy(value)


class utils:
    said = []
    debug = staticmethod(lambda text: utils.said.append(text))
    warning = staticmethod(lambda text: utils.said.append("WARNING " + text))


globalstorage = Storage()
PY
CALLS="$work/calls" MAPPER="$work/mapper" BLOCK="$work/block" PATH="$work/bin:$PATH" PYTHONPATH="$work" PYTHONDONTWRITEBYTECODE=1 \
	python3 - config/includes.chroot/usr/lib/calamares/modules/vesper-diskname/main.py <<'PY'
import importlib.util
import os
import shutil
import sys
from pathlib import Path
from unittest.mock import patch

import libcalamares as cal

spec = importlib.util.spec_from_file_location("diskname", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
assert (module.MAPPER, module.BLOCK) == ("/dev/mapper", "/sys/block")
mapper, block, calls = (Path(os.environ[name]) for name in ("MAPPER", "BLOCK", "CALLS"))
module.MAPPER, module.BLOCK = str(mapper), str(block)

ESP = {"mountPoint": "/boot/efi", "fs": "fat32", "device": "/dev/vda1", "claimed": True, "partattrs": 0}
BOOT = {"mountPoint": "/boot", "fs": "ext4", "device": "/dev/vda2", "claimed": True, "partattrs": 1 << 62}
# The flags of Windows' recovery partition: required, and no drive letter.
RECOVERY = {"mountPoint": "", "fs": "ntfs", "device": "/dev/vda4", "claimed": False, "partattrs": 1 << 63 | 1}


def secret(name, mount_point, fs="ext4", claimed=True):
    return {"mountPoint": mount_point, "fs": fs, "fsName": "luks2", "device": "/dev/" + name, "claimed": claimed,
            "luksMapperName": "luks-" + name, "luksPassphrase": "secret words", "partattrs": 0}


def bits(row):
    return {**row, "luksMapperName": 0, "partattrs": row["partattrs"] % 2**64}


def case(label, partitions, names, also_open=(), renames=None, warns=False, files=True, closed=(), **dmsetup):
    """names: what the partitions' disks are called afterwards, in the list and in the kernel."""
    for path in mapper.iterdir():
        path.unlink()
    shutil.rmtree(block)
    block.mkdir()
    calls.write_text("")
    cal.utils.said.clear()
    cal.globalstorage.clear()
    if partitions is not None:
        cal.globalstorage["partitions"] = partitions
    for number, name in enumerate([row["luksMapperName"] for row in partitions or [] if "luksMapperName" in row] + list(also_open)):
        if name in closed:
            continue
        (block / f"dm-{number}/dm").mkdir(parents=True)
        (block / f"dm-{number}/dm/name").write_text(name + "\n")
        (block / f"dm-{number}/of").write_text(name)
        (mapper / name).symlink_to(f"../block/dm-{number}")
    real = module.subprocess.run
    with patch.dict(os.environ, dmsetup), \
            patch.object(module.subprocess, "run", lambda *a, **k: real(*a, **{**k, "timeout": min(k["timeout"], 2)})):
        assert module.run() is None, (label, "the installation must go on")
    after = cal.globalstorage.value("partitions")
    assert [row.get("luksMapperName") for row in after or []] == names, (label, after, cal.utils.said)
    # Nothing else in the list has changed.
    assert [bits(row) for row in after or []] == [bits(row) for row in partitions or []], label
    called = {(disk / "of").read_text(): (disk / "dm/name").read_text().strip() for disk in block.iterdir()}
    for row, name in zip(partitions or [], names):
        if name and name not in closed:
            assert called[row["luksMapperName"]] == name, (label, "the list says", name, "but it is", called)
            assert not files or (mapper / name).exists(), (label, name, "has no file")
    assert len(calls.read_text().splitlines()) == (len([n for n in names if n and n.startswith("Vesper")])
                                                   if renames is None else renames), (label, calls.read_text())
    assert ("WARNING" in " ".join(cal.utils.said)) == warns, (label, cal.utils.said)
    assert "secret words" not in " ".join(cal.utils.said) + calls.read_text(), (label, "tells the passphrase")
    print("PASS:", label)


case("an encrypted /", [ESP, BOOT, secret("vda3", "/")], [None, None, "Vesper"])
case("beside Windows", [ESP, BOOT, secret("vda3", "/"), RECOVERY], [None, None, "Vesper", None])
case("nothing encrypted", [ESP, {**BOOT, "mountPoint": "/"}, RECOVERY], [None, None, None], renames=0)
case("no partitions", None, [], renames=0)
case("/home and swap of their own", [secret("a", "/"), secret("b", "/home"), secret("c", "", "linuxswap")],
     ["Vesper", "Vesper-home", "Vesper-swap"])
case("folders with other characters", [secret("a", "/srv/my files/é"), secret("b", "/é"), secret("c", "/")],
     ["Vesper-srv-my-files", "luks-b", "Vesper"])
# Another system's disk that is open too keeps its name.
case("beside another encrypted system", [secret("other", "", claimed=False), secret("swap", "", "linuxswap", claimed=False), secret("a", "/")],
     ["luks-other", "luks-swap", "Vesper"])
case("the name is taken", [secret("a", "/"), secret("b", "/home")], ["luks-a", "Vesper-home"],
     also_open=["Vesper"], renames=2, warns=True)
case("two for one name", [secret("a", "", "linuxswap"), secret("b", "", "linuxswap")], ["Vesper-swap", "luks-b"], renames=2, warns=True)
case("it runs a second time", [{**secret("a", "/"), "luksMapperName": "Vesper"}], ["Vesper"], renames=0)
case("no file for the new name: back again", [secret("a", "/")], ["luks-a"], renames=2, warns=True, NO_FILE="Vesper")
case("and no way back", [secret("a", "/")], ["Vesper"], renames=2, warns=True, files=False, NO_FILE="Vesper", STUCK="luks-a")
case("a disk that isn't open", [secret("a", "/home"), secret("b", "/")], ["luks-a", "Vesper"], warns=True, closed=["luks-a"])
# It has the new name, whatever dmsetup says.
case("dmsetup fails after it has renamed", [secret("a", "/")], ["Vesper"], warns=True, FAILS_LATE="Vesper")
case("dmsetup doesn't come to an end", [secret("a", "/")], ["Vesper"], warns=True, HANGS="Vesper")

os.environ["PATH"] = "/nonexistent"
case("no dmsetup", [secret("a", "/")], ["luks-a"], renames=0, warns=True)
PY
echo 'disk_name_test: ok'
