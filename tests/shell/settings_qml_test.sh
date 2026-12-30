#!/bin/sh
# settings_qml_test.sh
#
# Vesper Settings' window under qmltestrunner (tests/qml/settings).
#
# Author: Kayyleb
# Created: 2026-12-18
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

if [ ! -f tests/qml/settings/tst_FileSearch.qml ]; then
    skip "settings QML tests (tests/qml/settings/tst_FileSearch.qml missing)"
fi
runner=/usr/lib/qt6/bin/qmltestrunner
if [ ! -x "$runner" ]; then
    skip "settings QML tests ($runner unavailable)"
fi
if ! command -v dbus-run-session >/dev/null || ! python3 -B -c 'import dbus, dbus.mainloop.glib; from gi.repository import GLib' 2>/dev/null; then
    skip "settings QML tests need dbus-run-session, python3-dbus and python3-gi"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export SETTINGS_TEST_DIR="$work" HOME="$work/home" TMPDIR="$work/tmp"
export XDG_RUNTIME_DIR="$work/run" XDG_DATA_HOME="$work/data" XDG_CONFIG_HOME="$work/config"
export XDG_CACHE_HOME="$work/cache" XDG_STATE_HOME="$work/state" PYTHONDONTWRITEBYTECODE=1
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QML_DISABLE_DISK_CACHE=1
mkdir -p "$HOME/chosen folder" "$TMPDIR" "$work/bin" "$work/qml" "$XDG_DATA_HOME/dbus-1/services"
mkdir -m 700 "$XDG_RUNTIME_DIR"
cp src/vesper-settings/usr/share/vesper/settings/*.qml tests/qml/settings/tst_FileSearch.qml \
    tests/qml/settings/tst_VesperSwitch.qml tests/qml/settings/tst_Settings.qml \
    tests/qml/settings/tst_About.qml tests/qml/settings/tst_Updates.qml \
    tests/qml/settings/tst_Ai.qml "$work/qml/"
cp tests/qml/settings/vesper-file-search "$work/bin/"
chmod +x "$work/bin/vesper-file-search"
# The programs that tiles open (tst_Settings.qml).
cat >"$work/bin/kcmshell6" <<'FAKE'
#!/bin/sh
case $1 in kcm_mouse) exec sleep 10 ;; kcm_users) exit 0 ;; *) exit 1 ;; esac
FAKE
# As if there were none, also where Discover is installed.
printf '#!/bin/sh\nexit 127\n' >"$work/bin/plasma-discover"
# What tst_About.qml's page shows.
printf '%s\n' 'Version: Vesper 0.1' 'Processor: Made up: with a colon, 4 threads' 'Memory: 15.4 GiB usable' >"$work/about"
printf '#!/bin/sh\ncat "$SETTINGS_TEST_DIR/about"\n' >"$work/bin/vesper-about"
# And tst_Updates.qml's.
cat >"$work/bin/vesper-security-updates" <<'FAKE'
#!/bin/sh
cd "$SETTINGS_TEST_DIR" || exit 1
[ $# = 1 ] || exec cat security
echo "$1" >>security-asked
code=$(cat security-code)
case $code in
slow) sleep 4; code=0 ;;
"slowly refused") sleep 4; code=126 ;;
turned) sed -i "s/^security-updates: .*/security-updates: $1/" security; code=1 ;;
gone) rm security; code=127 ;;
esac
[ "$code" = 0 ] || exit "$code"
sed "s/^security-updates: .*/security-updates: $1/" security >security-new && mv security-new security
FAKE
# And tst_Ai.qml's: a choice or a deletion makes ai.after the state.
cat >"$work/bin/vesper-ai" <<'FAKE'
#!/bin/sh
cd "$SETTINGS_TEST_DIR" || exit 1
echo "$*" >>ai-asked
sleep 0.1
case $1 in
tiers | state) cat "ai.$1" ;;
# The first of two choices, if it takes long.
choose) if [ -e "ai.$2" ]; then sleep 0.8; cp "ai.$2" ai.state; else cp ai.after ai.state; fi ;;
*) cp ai.after ai.state ;;
esac
FAKE
chmod +x "$work/bin/vesper-ai" "$work/bin/kcmshell6" "$work/bin/plasma-discover" "$work/bin/vesper-about" "$work/bin/vesper-security-updates"
export PATH="$work/bin:$PATH"

# A real activating call wakes the fixture even after it releases the search
# name. Calls to its unique name and GetNameOwner never invoke this service.
cat >"$XDG_DATA_HOME/dbus-1/services/org.vesper.Search.service" <<'SERVICE'
[D-BUS Service]
Name=org.vesper.Search
Exec=/usr/bin/env python3 -B -c "import dbus; dbus.SessionBus().get_object('org.vesper.SettingsTest', '/fixture', introspect=False).Own(dbus_interface='org.vesper.SettingsTest')"
SERVICE

dbus-run-session -- sh -eu -s -- "$runner" <<'SESSION'
python3 -B tests/qml/settings/service.py &
service=$!
trap 'kill "$service" 2>/dev/null || :; wait "$service" 2>/dev/null || :' 0
tries=0
while [ ! -f "$SETTINGS_TEST_DIR/ready" ]; do
    kill -0 "$service" || exit 1
    if [ "$tries" -ge 10 ]; then
        echo "fake search service did not start" >&2
        exit 1
    fi
    tries=$((tries + 1))
    sleep 1
done
"$1" -input "$SETTINGS_TEST_DIR/qml" -platform offscreen
SESSION
