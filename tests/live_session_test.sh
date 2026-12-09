#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

live_config=config/includes.chroot/usr/lib/live/config
component=$live_config/2000-vesper-session
welcome=config/includes.chroot/etc/xdg/plasma-welcomerc

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

case $component in
    "$live_config"/[0-9][0-9][0-9][0-9]-?*) ;;
    *) fail "unexpected live-config component path: $component" ;;
esac
entry=$(git ls-files -s -- "$component")
[ "${entry%% *}" = 100755 ] || fail "$component is not executable in the Git index"
IFS= read -r shebang <"$component"
[ "$shebang" = '#!/bin/sh' ] || fail "$component must start with #!/bin/sh"
sh -n "$component"
echo 'PASS: live-config location, Git mode, shebang and shell syntax'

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

run_session() {
    interpreter=$1
    fixture=$2
    case_dir=$work/$interpreter-$fixture
    root=$case_dir/root
    xdg=$root/etc/xdg
    state=$root/var/lib/live/config/vesper-session
    mkdir -p "$root"
    if [ "$fixture" = seeded ]; then
        mkdir -p "$xdg"
        cp "$work/kscreenlockerrc" "$work/powerdevilrc" "$xdg"
    fi

    VESPER_LIVE_ROOT="$root" "$interpreter" "$component" >"$case_dir/stdout" ||
        fail "$interpreter/$fixture: first invocation failed"
    cmp -s "$work/first.stdout" "$case_dir/stdout" ||
        fail "$interpreter/$fixture: first stdout must be ' vesper-session' with no newline"
    [ -d "$xdg" ] && [ -f "$state" ] ||
        fail "$interpreter/$fixture: missing config directory or vesper-session state file"

    cp "$xdg/kscreenlockerrc" "$xdg/powerdevilrc" "$state" "$case_dir"
    VESPER_LIVE_ROOT="$root" "$interpreter" "$component" >"$case_dir/stdout" ||
        fail "$interpreter/$fixture: second invocation failed"
    cmp -s "$work/empty" "$case_dir/stdout" ||
        fail "$interpreter/$fixture: second invocation wrote to stdout"
    for config in kscreenlockerrc powerdevilrc; do
        cmp -s "$case_dir/$config" "$xdg/$config" ||
            fail "$interpreter/$fixture: second invocation changed $config"
    done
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

python3 -I - "$work" "$welcome" <<'PY'
import re
import sys
from pathlib import Path

work, welcome = map(Path, sys.argv[1:])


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

    if case_dir.parent.name.endswith("-seeded"):
        for path in (locker, power):
            original = (work / path.name).read_bytes()
            require(path.read_bytes().startswith(original), f"{path} lost its original byte prefix")
        check_values(locker, locker_groups, ("General",), KeepGeneral="locker")
        check_values(locker, locker_groups, ("Daemon",), Timeout="7")
        check_values(power, power_groups, ("AC", "Display"), KeepDisplay="ac")
        check_values(power, power_groups, ("Battery", "SuspendAndShutdown"), KeepSuspend="battery")
        check_values(power, power_groups, ("OtherProfile", "Display"), KeepDisplay="other")
    print(f"PASS: {case_dir.parent.name} first boot, idempotency and effective KDE settings")

welcome_groups = kde_ini(welcome)
require(welcome_groups.get(("General",), {}).get("LastSeenVersion"),
        f"{welcome} [General] needs a non-empty LastSeenVersion")
check_values(welcome, welcome_groups, ("General",), ShowUpdatePage="false")
require(all(group.get("LiveEnvironment", "").lower() != "true" for group in welcome_groups.values()),
        f"{welcome} enables LiveEnvironment")
print("PASS: Plasma Welcome Center auto-launch settings")
PY
