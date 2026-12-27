#!/bin/sh
# browser_qml_test.sh
#
# The browser's first-use window under qmltestrunner, with a fake systemctl.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."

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
cp config/includes.chroot/usr/share/vesper/browser/Main.qml tests/qml/browser/tst_Browser.qml "$work/app/"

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

# The whole way, with the real window in the real qml6: a link is opened while Brave's
# program is there but not set up (a power cut), the service mends it, and the window must
# end by itself with the exit status that makes vesper-browser open Brave with that link.
repo=$PWD
root=$work/root
mkdir -p "$root/usr/bin"
rm "$work/refuse"
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
cat "$BROWSER_TEST_DIR/brave.state"
FAKE
cat >"$work/bin/systemctl" <<'FAKE'
#!/bin/sh
case $1 in
show) echo inactive ;;
start)
	echo "run2 ${BROWSER_RESULT:?}" >"$BROWSER_TEST_DIR/status"
	[ "$BROWSER_RESULT" != 'done' ] || echo installed >"$BROWSER_TEST_DIR/brave.state" ;;
esac
FAKE
printf '#!/bin/sh\necho "$*" >>"%s/opened"\n' "$work" >"$root/usr/bin/brave-origin-stable"
chmod +x "$work/bin/dpkg-query" "$work/bin/systemctl" "$root/usr/bin/brave-origin-stable"
cat >"$work/app/Window.qml" <<QML
Main { statusFile: "$work/status" }
QML
real() { # RESULT: what the service says; the wrapper's exit status goes to $status
	echo half-configured >"$work/brave.state"
	echo 'run1 done' >"$work/status" # an earlier run's, which must not count
	rm -f "$work/opened"
	status=0
	BROWSER_RESULT=$1 VESPER_ROOT="$root" VESPER_BRAVE="$root/usr/bin/brave-origin-stable" VESPER_STATUS="$work/status" \
		VESPER_QML="$work/app/Window.qml" VESPER_LIB="$repo/config/includes.chroot/usr/lib/vesper" \
		timeout "${2:-20}" sh "$repo/config/includes.chroot/usr/local/bin/vesper-browser" 'https://a.example/?q=1&b=2' || status=$?
}
real 'done'
if [ "$status" != 0 ] || [ "$(cat "$work/opened" 2>/dev/null)" != 'https://a.example/?q=1&b=2' ]; then
	echo "FAIL: Brave did not open with the link once it was ready (exit $status: $(cat "$work/opened" 2>/dev/null))" >&2
	exit 1
fi
# After a failure the window stays, with its explanation.
real "failed pending" 4
if [ "$status" != 124 ] || [ -e "$work/opened" ]; then
	echo "FAIL: after a failure the window must stay open (exit $status)" >&2
	exit 1
fi
echo 'browser_qml_test: ok'
