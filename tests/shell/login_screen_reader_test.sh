#!/bin/sh
# login_screen_reader_test.sh
#
# The screen reader on the login screen: the helper that turns it on and off and remembers it
# (usr/lib/vesper/login-screen-reader), with stand-ins for systemd's commands, and the settings
# its Orca gets, with stand-ins for Orca and GTK. The page that calls it: login_qml_test.sh.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
package=src/vesper-theme/usr
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

# The helper with our own settings file in place of the installed one.
custom="$work/custom.py"
: >"$work/helper"
sed "s|^custom=/usr/share/vesper/login-orca-customizations.py\$|custom='$custom'|" \
	$package/lib/vesper/login-screen-reader >"$work/helper"
! cmp -s $package/lib/vesper/login-screen-reader "$work/helper" || fail 'the helper names another settings file'
cp $package/share/vesper/login-orca-customizations.py "$custom"

mkdir "$work/bin"
# One unit; whether it runs is a file.
cat >"$work/bin/systemctl" <<'SH'
#!/bin/sh
case $* in
'--user --quiet is-active vesper-login-screen-reader') [ -e "$WORK/running" ] ;;
'--user stop vesper-login-screen-reader')
	echo stop >>"$WORK/calls"
	[ -e "$WORK/running" ] || { echo 'Unit not loaded.' >&2; exit 5; }
	rm "$WORK/running" ;;
*) echo "unexpected: systemctl $*" >&2; exit 99 ;;
esac
SH
cat >"$work/bin/systemd-run" <<'SH'
#!/bin/sh
[ ! -e "$WORK/running" ] || { echo 'Unit was already loaded.' >&2; exit 1; }
echo "run $*" >>"$WORK/calls"
: >"$WORK/running"
SH
chmod +x "$work/bin/systemctl" "$work/bin/systemd-run"
run() {
	: >"$work/calls"
	env -u XDG_STATE_HOME -u XDG_DATA_HOME WORK="$work" HOME="$work/home" PATH="$work/bin:$PATH" \
		sh "$work/helper" "$@" >"$work/out" 2>&1
}
said() { [ ! -s "$work/out" ] || fail "$1: $(cat "$work/out")"; }
state=$work/home/.local/state/vesper/login-screen-reader
link=$work/home/.local/share/orca/orca-customizations.py
start='run --user --quiet --collect --unit=vesper-login-screen-reader --property=TimeoutStopSec=2 --setenv=DISPLAY --setenv=XAUTHORITY orca'

run start || fail 'the first login screen'
said 'the first login screen'
[ ! -s "$work/calls" ] && [ ! -e "$work/home" ] || fail 'a login screen nobody touched does something'
echo 'PASS: off until somebody turns it on'

run toggle || fail "$(cat "$work/out")"
said 'turning it on'
printf 'stop\n%s\n' "$start" | diff - "$work/calls" || fail 'Orca is started differently'
[ -e "$state" ] || fail 'not remembered'
[ "$(readlink "$link")" = "$custom" ] || fail "Orca doesn't get the login screen's settings"
echo 'PASS: turned on, with its own settings, and remembered'

# The next login screen, with the one before still there, and then without.
for before in running gone; do
	[ "$before" = running ] || rm "$work/running"
	run start || fail "$(cat "$work/out")"
	said "the next login screen ($before)"
	printf 'stop\n%s\n' "$start" | diff - "$work/calls" || fail "the next login screen ($before)"
done
echo 'PASS: on again at the next login screen'

run toggle || fail "$(cat "$work/out")"
[ "$(cat "$work/calls")" = stop ] && [ ! -e "$work/running" ] || fail 'not turned off'
[ ! -e "$state" ] || fail 'still remembered as on'
run start && [ ! -s "$work/calls" ] || fail 'back at the next login screen'
echo 'PASS: turned off, and off at the next login screen'

# Orca writes an empty file of this name when there is none.
rm "$link"
: >"$link"
run toggle && [ "$(readlink "$link")" = "$custom" ] || fail 'the settings do not replace the file that is there'
rm "$work/running"
for missing in empty gone; do
	if [ "$missing" = empty ]; then : >"$custom"; else rm "$custom"; fi
	! run start || fail "Orca with settings that are $missing"
	! grep -q '^run' "$work/calls" || fail "Orca was started with settings that are $missing"
done
cp $package/share/vesper/login-orca-customizations.py "$custom"
echo 'PASS: no Orca without the settings that keep its windows shut'

rm -r "${work:?}/home"
run remember && [ -e "$state" ] && [ ! -s "$work/calls" ] || fail '"remember" must only remember'
for wrong in '' restart; do
	status=0
	run $wrong || status=$?
	[ "$status" = 2 ] && grep -q '^usage: ' "$work/out" || fail "with [$wrong]: exit $status"
done
echo 'PASS: remember; and any other word is refused'

# What Orca reads, with stand-ins for it and for GTK.
PYTHONDONTWRITEBYTECODE=1 python3 - "$custom" <<'PY'
import runpy
import sys
import types

custom = sys.argv[1]


def module(name, **content):
    made = types.ModuleType(name)
    vars(made).update(content)
    sys.modules[name] = made
    return made


opened = []


class Window:
    pass


class Dialog(Window):
    pass


class Menu:
    pass


class LearnModePresenter:
    # As Orca's own: its command holds on to the function.
    def __init__(self):
        self.get_handlers(True)

    def get_handlers(self, refresh=False):
        if refresh:
            self.command = self.start
        return self.command

    def start(self, script=None, event=None):
        opened.append("learn mode")


# Every way GTK 3 shows a window or a menu with.
ways = {Dialog: ["present", "present_with_time", "show", "show_all", "show_now"],
        Menu: ["popup", "popup_at_pointer", "popup_at_rect", "popup_at_widget"]}


def orca():
    opened.clear()
    for kind, names in ways.items():
        for name in names:
            setattr(Window if kind is Dialog else kind, name, lambda self, *_: opened.append(self))
    gtk = module("gi.repository.Gtk", Window=Window, Dialog=Dialog, Menu=Menu, show_uri=lambda *_: opened.append("help"))
    module("gi").repository = module("gi.repository", Gtk=gtk)
    learn = module("orca.learn_mode_presenter", LearnModePresenter=type("LearnModePresenter", (LearnModePresenter,), {}))
    presenter = learn.LearnModePresenter()
    learn.get_presenter = lambda: presenter
    settings = module("orca.settings", enableKeyEcho=True)
    module("orca", settings=settings, learn_mode_presenter=learn)
    return gtk, settings, learn


gtk, settings, learn = orca()
runpy.run_path(custom)
assert settings.enableKeyEcho is False, "keys are spoken"
gtk.show_uri(None, "help:orca", 0)
learn.get_presenter().command(None, None)
for kind, names in ways.items():
    for name in names:
        getattr(kind(), name)(0, 0)
assert not opened, f"opened: {opened}"


# An Orca or a GTK that has changed: Orca must not start. It goes on after an Exception.
def without(break_it):
    parts = orca()
    break_it(*parts)
    try:
        runpy.run_path(custom)
    except Exception as error:
        raise AssertionError(f"Orca would go on after {error!r}")
    except SystemExit as end:
        assert "none on the login screen" in end.code, end.code
    else:
        raise AssertionError("it says nothing")


without(lambda gtk, settings, learn: sys.modules.update({"orca.settings": None}) or delattr(sys.modules["orca"], "settings"))
without(lambda gtk, settings, learn: delattr(settings, "enableKeyEcho"))
without(lambda gtk, settings, learn: delattr(learn, "LearnModePresenter"))
without(lambda gtk, settings, learn: delattr(gtk, "show_uri"))
for kind, names in ways.items():
    for name in names:
        without(lambda *_: delattr(Window if kind is Dialog else kind, name))
PY
echo "PASS: the login screen's Orca speaks no keys and opens nothing, or it doesn't start"
