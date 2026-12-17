#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

data=src/vesper-search/data
unit=vesper-search.service
python3 -I - "$data" "$unit" "$work" <<'PY'
from configparser import ConfigParser, DuplicateOptionError
from pathlib import Path
import shlex
import sys

data, unit, work = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
sandbox = {
    "PrivateNetwork": "yes",
    "RestrictAddressFamilies": "AF_UNIX",
    "ProtectSystem": "strict",
    "ProtectHome": "read-only",
    "Environment": "SQLITE_TMPDIR=%S/vesper/search",
    "StateDirectory": "vesper/search",
    "StateDirectoryMode": "0700",
    "ConfigurationDirectory": "vesper",
    "NoNewPrivileges": "yes",
    "SystemCallFilter": "@system-service",
}


def read_ini(path):
    # Strict parsing rejects duplicate keys. Percent specifiers are literal.
    ini = ConfigParser(interpolation=None, delimiters=("=",))
    ini.optionxform = str
    ini.read_string(path.read_text(), source=str(path))
    assert not ini.defaults(), f"{path}: keys must appear in their own section"
    return ini


def require(section, values):
    for key, expected in values.items():
        actual = section.get(key)
        assert actual == expected, f"[{section.name}] {key}: expected {expected!r}, got {actual!r}"


def check_unit(path):
    ini = read_ini(path)
    service = ini["Service"]
    require(service, dict(Type="dbus", BusName="org.vesper.Search",
                          ExecStart="/usr/bin/vesper-search daemon", Restart="on-failure", **sandbox))
    require(ini["Install"], {"WantedBy": "graphical-session.target"})
    for section in ini.values():
        for key in ("PrivateTmp", "IPAddressDeny"):
            assert key not in section, f"unexpected [{section.name}] {key}"
    return service["BusName"]


bus = check_unit(data / unit)
activation = "org.vesper.Search.service"
require(read_ini(data / activation)["D-BUS Service"],
        dict(Name=bus, Exec="/bin/false", SystemdService=unit))
require(read_ini(data / "vesper-search.desktop")["Desktop Entry"], {
    "X-KDE-PluginInfo-Name": "vesper-search",
    "X-Plasma-DBusRunner-Service": bus,
    "X-KDE-PluginInfo-EnabledByDefault": "false",
})

# Exercise the same checker against one faulty unit at a time.
copy = work / unit
for key in sandbox:
    ini = read_ini(data / unit)
    del ini["Service"][key]
    with copy.open("w") as f:
        ini.write(f)
    try:
        check_unit(copy)
    except AssertionError as error:
        assert key in str(error), error
    else:
        sys.exit(f"checker accepted missing {key}")

# Duplicate the entry inside [Install] regardless of section order.
copy.write_text((data / unit).read_text().replace("[Install]", "[Install]\nWantedBy=default.target"))
try:
    check_unit(copy)
except DuplicateOptionError as error:
    assert (error.section, error.option) == ("Install", "WantedBy")
else:
    sys.exit("checker accepted a second WantedBy")

packages = Path("config/package-lists/desktop.list.chroot").read_text().splitlines()
assert "dbus-user-session" in {line.partition("#")[0].strip() for line in packages}, "missing dbus-user-session"
script = Path("tools/build-deb.sh").read_text().replace("\\\n", " ")
installs = [shlex.split(line, comments=True) for line in script.splitlines()
            if line.lstrip().startswith("install ")]
for name, directory in ((unit, "usr/lib/systemd/user"), (activation, "usr/share/dbus-1/services")):
    dst = "$stage/" + directory
    assert any(args[-2] == "$crate/data/" + name and args[-1].rstrip("/") in (dst, dst + "/" + name)
               for args in installs), f"missing install of {name} to {directory}"
print("PASS: search unit, sandbox mutations, activation, runner and package installation")
PY

mkdir -p "$work/bin" "$work/image/usr/lib/systemd/user"
cat >"$work/bin/systemctl" <<'FAKE'
#!/bin/sh
echo "systemctl $*" >>"$CALLS"
exit 0
FAKE
chmod +x "$work/bin/systemctl"
hook=config/hooks/live/0440-vesper-search.hook.chroot
run_hook() {
    CALLS="$work/calls" VESPER_ROOT="$work/image" PATH="$work/bin:$PATH" sh "$hook"
}
image_paths() {
    find "$work/image" -print | LC_ALL=C sort
}
cp "$data/$unit" "$work/image/usr/lib/systemd/user/$unit"
image_paths >"$work/before"
run_hook
image_paths >"$work/after"
diff -u "$work/before" "$work/after"
cmp "$data/$unit" "$work/image/usr/lib/systemd/user/$unit"
rm "$work/image/usr/lib/systemd/user/$unit"
image_paths >"$work/before"
if run_hook >"$work/missing" 2>&1; then
    echo 'FAIL: image hook accepted a missing unit' >&2
    exit 1
fi
grep -Fq 'config/packages.chroot' "$work/missing"
image_paths >"$work/after"
diff -u "$work/before" "$work/after"
if [ -e "$work/calls" ]; then
    cat "$work/calls" >&2
    exit 1
fi
echo 'PASS: image hook checks package presence and leaves activation to the user'

if command -v systemd-analyze >/dev/null; then
    mkdir -m 700 "$work/runtime"
    sed 's|/usr/bin/vesper-search daemon|/bin/true daemon|' "$data/$unit" >"$work/$unit"
    XDG_RUNTIME_DIR="$work/runtime" systemd-analyze --user verify "$work/$unit"
    echo 'PASS: systemd-analyze --user verify'
else
    echo 'SKIP: systemd-analyze is not installed'
fi
