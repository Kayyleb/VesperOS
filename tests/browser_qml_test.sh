#!/bin/sh
# The browser's first-use window under qmltestrunner, with a fake systemctl.
set -eu
cd "$(dirname "$0")/.."

# CI's settings-qml job sets VESPER_REQUIRE_QML_TESTS=1: there a missing runner is a failure.
runner=/usr/lib/qt6/bin/qmltestrunner
if [ ! -x "$runner" ]; then
	if [ "${VESPER_REQUIRE_QML_TESTS:-}" = 1 ]; then
		echo "FAIL: $runner is missing" >&2
		exit 1
	fi
	echo "SKIP: browser QML tests ($runner unavailable)"
	exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export HOME="$work/home" TMPDIR="$work/tmp" XDG_RUNTIME_DIR="$work/run" XDG_DATA_HOME="$work/data"
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache" XDG_STATE_HOME="$work/state"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QML_DISABLE_DISK_CACHE=1
# As vesper-browser sets it: the window reads a local file.
export QML_XHR_ALLOW_FILE_READ=1
mkdir -p "$HOME" "$TMPDIR" "$work/bin" "$work/app"
mkdir -m 700 "$XDG_RUNTIME_DIR"
cp config/includes.chroot/usr/share/vesper/browser/Main.qml tests/browser_qml/tst_Browser.qml "$work/app/"

export BROWSER_TEST_DIR="$work"
cat >"$work/bin/systemctl" <<'FAKE'
#!/bin/sh
echo "$*" >>"$BROWSER_TEST_DIR/calls"
[ ! -e "$BROWSER_TEST_DIR/refuse" ] || exit 1
echo 'run9 download 33' >"$BROWSER_TEST_DIR/app/status"
FAKE
chmod +x "$work/bin/systemctl"
export PATH="$work/bin:$PATH"

"$runner" -input "$work/app" -platform offscreen
grep -qx -- 'start --no-block vesper-browser-install.service' "$work/calls" ||
	{ echo 'FAIL: the window did not start the service' >&2; exit 1; }

# A refused start (someone not at the computer) must end in an explanation, not a wait.
: >"$work/refuse"
rm -f "$work/app/status"
cat >"$work/app/tst_Browser.qml" <<'QML'
import QtQuick
import QtTest
Item {
    Main {
        id: app
        statusFile: "/nonexistent"
        TestCase {
            when: windowShown
            parent: app.contentItem
            function test_refused() { tryCompare(app, "problem", "denied", 5000) }
        }
    }
}
QML
"$runner" -input "$work/app" -platform offscreen
echo 'browser_qml_test: ok'
