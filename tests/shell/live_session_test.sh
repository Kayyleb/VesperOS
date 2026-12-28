#!/bin/sh
# live_session_test.sh
#
# The live session's 2000-vesper-session: no screen lock, dimming or sleep.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

live_config=config/includes.chroot/usr/lib/live/config
# live-config runs what is executable in this folder; the 0400-installer hook checks that the
# built image has it (tests/shell/installer_test.sh).
component=$live_config/2000-vesper-session

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

entry=$(git ls-files -s -- "$component")
[ "${entry%% *}" = 100755 ] || fail "$component is not executable in the Git index"
IFS= read -r shebang <"$component"
[ "$shebang" = '#!/bin/sh' ] || fail "$component must start with #!/bin/sh"
sh -n "$component"
echo 'PASS: Git mode of the live-config component, shebang and shell syntax'

# Read the resolved variable from make without running lint or expanding the shell glob.
scripts=$(make -s --no-print-directory -f Makefile -f - print-test-scripts <<'MAKE'
.PHONY: print-test-scripts
print-test-scripts:
	@printf '%s\n' '$(SCRIPTS)'
MAKE
)
case " $scripts " in
    *" $live_config/* "*) ;;
    *) fail "SCRIPTS must contain $live_config/*" ;;
esac
echo 'PASS: Makefile SCRIPTS includes the live-config glob'

printf ' vesper-session' >"$work/first.stdout"
: >"$work/empty"
cat >"$work/kscreenlockerrc" <<'INI'
[General]
KeepGeneral=locker

[Daemon]
Autolock=true
LockOnResume=true
Timeout=7
INI
cat >"$work/powerdevilrc" <<'INI'
[AC][Display]
DimDisplayWhenIdle=true
TurnOffDisplayWhenIdle=true
KeepDisplay=ac

[Battery][SuspendAndShutdown]
AutoSuspendAction=2
KeepSuspend=battery

[OtherProfile][Display]
KeepDisplay=other
INI

cat >"$work/kdeglobals" <<'INI'
[General]
ColorScheme=VesperLightNeutral
INI

cat >"$work/org.kde.discover.notifier.desktop" <<'INI'
[Desktop Entry]
Type=Application
Exec=/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier
Name=Discover
X-KDE-autostart-phase=2

[Desktop Action Check]
Name=Check
Exec=DiscoverNotifier --check
INI

run_session() {
    interpreter=$1
    fixture=$2
    case_dir=$work/$interpreter-$fixture
    root=$case_dir/root
    xdg=$root/etc/xdg
    state=$root/var/lib/live/config/vesper-session
    mkdir -p "$root"
    if [ "$fixture" = seeded ]; then
        mkdir -p "$xdg/autostart"
        cp "$work/kscreenlockerrc" "$work/powerdevilrc" "$work/kdeglobals" "$xdg"
        cp "$work/org.kde.discover.notifier.desktop" "$xdg/autostart"
    fi

    VESPER_LIVE_ROOT="$root" "$interpreter" "$component" >"$case_dir/stdout" ||
        fail "$interpreter/$fixture: first invocation failed"
    cmp -s "$work/first.stdout" "$case_dir/stdout" ||
        fail "$interpreter/$fixture: first stdout must be ' vesper-session' with no newline"
    [ -d "$xdg" ] && [ -f "$state" ] ||
        fail "$interpreter/$fixture: missing config directory or vesper-session state file"

    notifier=$xdg/autostart/org.kde.discover.notifier.desktop
    if [ "$fixture" = clean ] && [ -e "$notifier" ]; then
        fail "$interpreter/$fixture: created a Discover notifier entry that was not installed"
    fi
    [ ! -e "$notifier.vesper" ] || fail "$interpreter/$fixture: left a temporary notifier file"
    cp "$xdg/kscreenlockerrc" "$xdg/powerdevilrc" "$state" "$case_dir"
    if [ -f "$notifier" ]; then cp "$notifier" "$case_dir"; fi
    VESPER_LIVE_ROOT="$root" "$interpreter" "$component" >"$case_dir/stdout" ||
        fail "$interpreter/$fixture: second invocation failed"
    cmp -s "$work/empty" "$case_dir/stdout" ||
        fail "$interpreter/$fixture: second invocation wrote to stdout"
    for config in kscreenlockerrc powerdevilrc; do
        cmp -s "$case_dir/$config" "$xdg/$config" ||
            fail "$interpreter/$fixture: second invocation changed $config"
    done
    if [ -f "$notifier" ]; then
        cmp -s "$case_dir/org.kde.discover.notifier.desktop" "$notifier" ||
            fail "$interpreter/$fixture: second invocation changed the Discover notifier entry"
    fi
    cmp -s "$case_dir/vesper-session" "$state" ||
        fail "$interpreter/$fixture: second invocation changed the state file"
}

run_session sh clean
run_session sh seeded
if command -v dash >/dev/null 2>&1; then
    run_session dash clean
    run_session dash seeded
fi

root=$work/blocked-locker
mkdir -p "$root/etc/xdg/kscreenlockerrc"
if VESPER_LIVE_ROOT="$root" sh "$component" >"$root/stdout" 2>"$root/stderr"; then
    fail 'live-session component succeeded with a directory at kscreenlockerrc'
fi
state=$root/var/lib/live/config/vesper-session
[ ! -e "$state" ] && [ ! -L "$state" ] ||
    fail 'live-session component recorded completion after the kscreenlockerrc write failed'
echo 'PASS: failed kscreenlockerrc write exits non-zero without recording completion'

# The notifier's rewrite fails (a full RAM overlay): not done, and the entry is as it was.
mkdir "$work/bin"
printf '#!/bin/sh\necho half\nexit 2\n' >"$work/bin/awk"
chmod +x "$work/bin/awk"
root=$work/failed-notifier
notifier=$root/etc/xdg/autostart/org.kde.discover.notifier.desktop
mkdir -p "$(dirname "$notifier")"
cp "$work/org.kde.discover.notifier.desktop" "$notifier"
if PATH="$work/bin:$PATH" VESPER_LIVE_ROOT="$root" sh "$component" >"$root/stdout" 2>&1; then
    fail 'live-session component succeeded although the notifier rewrite failed'
fi
[ ! -e "$root/var/lib/live/config/vesper-session" ] ||
    fail 'live-session component recorded completion after the notifier rewrite failed'
cmp -s "$work/org.kde.discover.notifier.desktop" "$notifier" || fail 'a failed rewrite changed the notifier entry'
echo 'PASS: a failed notifier rewrite exits non-zero without recording completion'

python3 -I - "$work" <<'PY'
import re
import sys
from pathlib import Path

work = Path(sys.argv[1])


def require(condition, message):
    if not condition:
        sys.exit(f"FAIL: {message}")


def kde_ini(path):
    """Merge repeated KDE groups, keeping the last value for each key."""
    groups = {(): {}}
    group = groups[()]
    for lineno, line in enumerate(path.read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if re.fullmatch(r"(?:\[[^\[\]]+\])+", line):
            groups_path = tuple(re.findall(r"\[([^\[\]]+)\]", line))
            group = groups.setdefault(groups_path, {})
        else:
            key, separator, value = line.partition("=")
            require(separator and key.strip(), f"{path}:{lineno}: invalid INI line {line!r}")
            group[key.strip()] = value.strip()
    return groups


def check_values(path, groups, group, **expected):
    for key, value in expected.items():
        actual = groups.get(group, {}).get(key)
        require(actual == value, f"{path} {group} {key}: expected {value!r}, got {actual!r}")


for case_dir in sorted(work.glob("*/root")):
    xdg = case_dir / "etc/xdg"
    locker = xdg / "kscreenlockerrc"
    power = xdg / "powerdevilrc"
    locker_groups = kde_ini(locker)
    power_groups = kde_ini(power)
    check_values(locker, locker_groups, ("Daemon",), Autolock="false", LockOnResume="false")
    for profile in ("AC", "Battery"):
        check_values(power, power_groups, (profile, "Display"),
                     DimDisplayWhenIdle="false", TurnOffDisplayWhenIdle="false")
        check_values(power, power_groups, (profile, "SuspendAndShutdown"), AutoSuspendAction="0")
    require(all(group[:1] != ("LowBattery",) for group in power_groups),
            f"{power} contains a LowBattery group")

    login = case_dir / "etc/sddm.conf.d/vesper-live.conf"
    require(kde_ini(login) == {(): {}, ("Autologin",): {"Relogin": "true"}},
            f"{login}: expected only Relogin=true, got {login.read_text()!r}")
    # KDE's own name for "Switch User", which would log in a second time.
    check_values(xdg / "kdeglobals", kde_ini(xdg / "kdeglobals"), ("KDE Action Restrictions",),
                 **{"action/start_new_session": "false"})

    if case_dir.parent.name.endswith("-seeded"):
        for path in (locker, power, xdg / "kdeglobals"):
            original = (work / path.name).read_bytes()
            require(path.read_bytes().startswith(original), f"{path} lost its original byte prefix")
        check_values(locker, locker_groups, ("General",), KeepGeneral="locker")
        check_values(locker, locker_groups, ("Daemon",), Timeout="7")
        check_values(power, power_groups, ("AC", "Display"), KeepDisplay="ac")
        check_values(power, power_groups, ("Battery", "SuspendAndShutdown"), KeepSuspend="battery")
        check_values(power, power_groups, ("OtherProfile", "Display"), KeepDisplay="other")
        # The update notifier is off in the live session: Hidden=true in its entry's own
        # group, everything else as installed.
        notifier = xdg / "autostart/org.kde.discover.notifier.desktop"
        original = (work / notifier.name).read_text().splitlines()
        lines = notifier.read_text().splitlines()
        require(lines == original[:1] + ["Hidden=true"] + original[1:],
                f"{notifier}: expected Hidden=true right after [Desktop Entry], got {lines!r}")
        notifier_groups = kde_ini(notifier)
        check_values(notifier, notifier_groups, ("Desktop Entry",), Hidden="true")
        require("Hidden" not in notifier_groups.get(("Desktop Action Check",), {}),
                f"{notifier}: Hidden=true landed in another group")
    print(f"PASS: {case_dir.parent.name} first boot, idempotency and effective KDE settings")

PY
