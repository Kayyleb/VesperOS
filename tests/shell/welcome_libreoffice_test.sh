#!/bin/sh
# welcome_libreoffice_test.sh
#
# src/vesper-welcome's welcome-libreoffice, which installs LibreOffice for Welcome's page about
# apps: what it says in every state, the progress, and the reasons for a failure. Stand-ins take
# the place of Flatpak's library (a Python module "gi"), of systemd-run and of the network.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0 # What still waits in there ends with it.
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
helper=$PWD/src/vesper-welcome/usr/lib/vesper/welcome-libreoffice

mkdir -p "$work/bin" "$work/lib/gi/repository" "$work/run" "$work/home" "$work/flatpak/repo"
export PYTHONPATH="$work/lib" PYTHONDONTWRITEBYTECODE=1 XDG_RUNTIME_DIR="$work/run" HOME="$work/home" \
	VESPER_FLATPAK="$work/flatpak" PATH="$work/bin:$PATH" WORK="$work"
unset XDG_DATA_HOME
# Starts it in the background, like the real one; "broken" is a session without a user manager.
cat >"$work/bin/systemd-run" <<'FAKE'
#!/bin/sh
echo "$*" >>"$WORK/units"
[ ! -e "$WORK/broken" ] || exit 1
while [ "$1" != -- ]; do shift; done
shift
python3 "$@" >/dev/null 2>"$WORK/journal" &
echo $! >"$WORK/pid"
FAKE
chmod +x "$work/bin/systemd-run"
echo 'def require_version(*_): pass' >"$work/lib/gi/__init__.py"
# Flatpak's library: three downloads (300, 100 and 600 bytes), LibreOffice last. $PLAN says what
# goes wrong: "PART DOMAIN CODE", also several, or "add DOMAIN CODE" before anything is downloaded.
cat >"$work/lib/gi/repository/__init__.py" <<'FAKE'
import os, time
from pathlib import Path
from types import SimpleNamespace as Space

class Failure(Exception):
    def __init__(self, domain, code):
        super().__init__(f"{domain} {code}")
        self.domain, self.code, self.message = domain, code, f"{domain} {code}"
    def matches(self, domain, code): return (self.domain, self.code) == (domain, code)

class Codes:
    def __init__(self, name): self.name = name
    def quark(self): return self.name
    def __getattr__(self, code): return code

GLib = Space(Error=Failure)
Gio = Space(io_error_quark=lambda: "io", dbus_error_quark=lambda: "dbus", IOErrorEnum=Codes("io"), DBusError=Codes("dbus"))
work = Path(os.environ["WORK"])
parts = [("runtime/org.example.Locale", 300), ("runtime/org.example.Platform", 100), ("app/org.libreoffice.LibreOffice", 600)]

class Progress:
    def set_update_frequency(self, _): pass
    def connect(self, _, call): self.call = call
    def get_progress(self): return self.percent
    def at(self, percent):
        self.percent = percent
        self.call(self)
        with open(work / "said", "a") as said: said.write((work / "run/vesper-libreoffice").read_text())

class Transaction:
    @staticmethod
    def new_for_installation(installation, _):
        assert installation == "system"
        return Transaction()
    def __init__(self):
        self.calls, self.plan = {}, os.environ.get("PLAN", "").split()
    def connect(self, name, call): self.calls[name] = call
    def add_install(self, remote, ref, _):
        assert (remote, ref) == ("flathub", "app/org.libreoffice.LibreOffice/x86_64/stable"), ref
        if self.plan[:1] == ["add"]: raise Failure(*self.plan[1:])
    def get_operations(self): return [Space(get_ref=lambda r=r: r, get_download_size=lambda s=s: s) for r, s in parts]
    def run(self, _):
        assert self.calls["ready"](self)
        while (work / "wait").exists(): time.sleep(0.05)
        for operation in self.get_operations():
            progress = Progress()
            self.calls["new-operation"](self, operation, progress)
            progress.at(50)
            progress.at(20)
            error = next((self.plan[i + 1:i + 3] for i in range(0, len(self.plan), 3) if self.plan[i] in operation.get_ref()), None)
            if error:
                if not self.calls["operation-error"](self, operation, Failure(*error), 0):
                    raise Failure("flatpak", "ABORTED")
                continue
            progress.at(100)
            self.calls["operation-done"](self, operation, "commit", 0)
        app = work / "flatpak/app/org.libreoffice.LibreOffice"
        app.mkdir(parents=True)
        (app / "current").touch()

Flatpak = Space(Error=Codes("flatpak"), Installation=Space(new_system=lambda _: "system"),
                Transaction=Transaction, get_default_arch=lambda: "x86_64")
FAKE
# The network: Flathub answers, unless there is "offline".
cat >"$work/lib/socket.py" <<'FAKE'
import os
def create_connection(address, timeout):
    open(os.environ["WORK"] + "/asked", "a").close()
    assert address == ("dl.flathub.org", 443)
    if os.path.exists(os.environ["WORK"] + "/offline"): raise OSError("no route")
    class Connection:
        def close(self): pass
    return Connection()
FAKE

run() { python3 "$helper" "$@"; }
is() { [ "$(run state)" = "$1" ] || fail "$2: expected \"$1\", got \"$(run state)\"; $(cat "$work/journal" 2>/dev/null)"; }
ends() { # Waits for the installation, then compares.
	for _ in $(seq 1 100); do case $(run state) in installing*) sleep 0.1 ;; *) break ;; esac; done
	is "$1" "$2"
}

is unavailable 'without Flatpak'
echo '[core]' >"$work/flatpak/repo/config"
is unavailable 'without Flathub'
run install || fail 'nothing to install from'
[ ! -e "$work/units" ] || fail 'it starts without a source'
printf '[remote "flathub"]\nurl=x\n' >>"$work/flatpak/repo/config"
is available 'with Flathub'
[ -z "$(ls "$work/run")" ] || fail 'asking leaves files behind'

# All goes well.
: >"$work/wait"
run install
is 'installing 0' 'right after the start'
run install
[ "$(wc -l <"$work/units")" -eq 1 ] || fail 'a second start while it runs'
grep -q -- '--user .*--collect .*--unit=vesper-libreoffice .*-- /.*/welcome-libreoffice run$' "$work/units" || fail "the unit: $(cat "$work/units")"
rm "$work/wait"
ends installed 'after it is done'
# By size, and never back.
[ "$(tr '\n' ' ' <"$work/said")" = 'installing 15 installing 15 installing 30 installing 35 installing 35 installing 40 installing 70 installing 70 installing 99 ' ] ||
	fail "progress: $(tr '\n' ' ' <"$work/said")"
run install
[ "$(wc -l <"$work/units")" -eq 1 ] || fail 'it is installed, and starts again'
rm -r "$work/flatpak/app"
is available 'removed later'
mkdir -p "$work/home/.local/share/flatpak/app/org.libreoffice.LibreOffice"
: >"$work/home/.local/share/flatpak/app/org.libreoffice.LibreOffice/current"
is installed "installed for this person only"
rm -r "$work/home/.local"
[ ! -e "$work/asked" ] || fail 'it asked Flathub, though nothing had gone wrong'

# What can go wrong, and that the next try starts anew.
while IFS='|' read -r plan network expected; do
	rm -f "$work/offline"
	[ -z "$network" ] || : >"$work/offline"
	PLAN=$plan
	export PLAN
	run install
	ends "$expected" "$plan $network"
	[ "$expected" != installed ] || rm -r "$work/flatpak/app"
done <<'EOF'
app/ flatpak OUT_OF_SPACE||failed space
Platform io NO_SPACE||failed space
Locale dbus ACCESS_DENIED||failed refused
Locale flatpak PERMISSION_DENIED||failed refused
app/ io TIMED_OUT||failed other
add flatpak REMOTE_REF_NOT_FOUND|offline|failed offline
Platform io FAILED|offline|failed offline
Locale io FAILED||installed
Locale io FAILED app/ flatpak OUT_OF_SPACE||failed space
Platform io FAILED app/ flatpak SKIPPED||failed other
add flatpak ALREADY_INSTALLED||available
EOF
unset PLAN
rm -f "$work/offline"

# The page asks at the very moment it starts.
python3 -c 'import fcntl, sys, time
with open(sys.argv[1]) as file:
    fcntl.flock(file, fcntl.LOCK_SH)
    time.sleep(0.5)' "$work/run/vesper-libreoffice" &
sleep 0.2
run install
ends installed 'asked while it starts'
rm -r "$work/flatpak/app"

# Killed in the middle, or never started.
: >"$work/wait"
run install
kill -9 "$(cat "$work/pid")" || fail 'nothing runs'
rm "$work/wait"
ends 'failed other' 'stopped in the middle'
: >"$work/broken"
if run install 2>/dev/null; then fail 'it says all is well without having started'; fi
is 'failed other' 'did not start'
rm "$work/broken"
run install
ends installed 'after all that'
for wrong in '' start 'install now'; do
	# shellcheck disable=SC2086 # several words
	if run $wrong 2>/dev/null; then fail "takes \"$wrong\""; fi
done
echo 'welcome_libreoffice_test: ok'
