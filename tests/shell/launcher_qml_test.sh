#!/bin/sh
# launcher_qml_test.sh
#
# The launcher's window (LauncherWindow.qml) opened by the applet (main.qml), offscreen: a
# query typed in it reaches KRunner's model. And the top bar's search button. Plasma's own
# modules are stand-ins (tests/qml/launcher/fake); Kirigami and Qt are the real ones.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."

# CI's settings-qml job sets VESPER_REQUIRE_QML_TESTS=1: there a missing part fails the
# job instead of skipping the suite.
skip() {
    if [ "${VESPER_REQUIRE_QML_TESTS:-}" = 1 ]; then
        echo "FAIL: $1" >&2
        exit 1
    fi
    echo "SKIP: $1"
    exit 0
}

runner=/usr/lib/qt6/bin/qmltestrunner
if [ ! -x "$runner" ]; then
    skip "launcher QML tests ($runner unavailable)"
fi

work=$(mktemp -d)
writer=
# What still writes there has to end first.
trap '[ -z "$writer" ] || { kill "$writer"; wait "$writer"; } 2>/dev/null || :; rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export HOME="$work/home" TMPDIR="$work/tmp" XDG_RUNTIME_DIR="$work/run" XDG_DATA_HOME="$work/data"
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache" XDG_STATE_HOME="$work/state"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QML_DISABLE_DISK_CACHE=1
mkdir -p "$HOME" "$TMPDIR" "$work/qml/searchbutton"
mkdir -m 700 "$XDG_RUNTIME_DIR"
ui=src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.launcher/contents/ui
cp "$ui"/*.qml tests/qml/launcher/tst_*.qml "$work/qml/"
cp src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.searchbutton/contents/ui/*.qml \
    "$work/qml/searchbutton/"

# The one line a stand-in can't take: Plasmoid is an attached object, and QML alone can't
# make one.
line='    Plasmoid.icon: Plasmoid.configuration.icon'
if [ "$(grep -cxF "$line" "$ui/main.qml")" -ne 1 ]; then
    echo "FAIL: main.qml no longer sets the applet's icon with: $line" >&2
    exit 1
fi
grep -vxF "$line" "$ui/main.qml" >"$work/qml/main.qml"

# Plasma's settings, written anew every second as it does it (a new file in the old one's place).
mkdir -p "$XDG_CONFIG_HOME"
settings=$XDG_CONFIG_HOME/plasma-org.kde.plasma.desktop-appletsrc
echo 0 >"$settings"
(
    n=1
    while [ -d "$XDG_CONFIG_HOME" ]; do
        sleep 1
        n=$((n + 1))
        head -c $n /dev/zero >"$settings.new" && mv "$settings.new" "$settings"
    done
) >/dev/null 2>&1 &
writer=$!

"$runner" -input "$work/qml" -import tests/qml/launcher/fake -platform offscreen
