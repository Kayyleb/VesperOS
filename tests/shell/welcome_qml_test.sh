#!/bin/sh
# welcome_qml_test.sh
#
# Welcome's window under qmltestrunner (tests/qml/welcome).
#
# Author: Kayyleb
# Created: 2026-12-21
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

if [ ! -f tests/qml/welcome/tst_Welcome.qml ]; then
    skip "welcome QML tests (tests/qml/welcome/tst_Welcome.qml missing)"
fi
runner=/usr/lib/qt6/bin/qmltestrunner
if [ ! -x "$runner" ]; then
    skip "welcome QML tests ($runner unavailable)"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export HOME="$work/home" TMPDIR="$work/tmp" XDG_RUNTIME_DIR="$work/run" XDG_DATA_HOME="$work/data"
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache" XDG_STATE_HOME="$work/state"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QML_DISABLE_DISK_CACHE=1
# The controls' style that Plasma picks for Vesper's windows (plasma-integration, which
# brings it). Without a session the tests would get Qt's own, which hides its mistakes.
for style in /usr/lib/*/qt6/qml/org/kde/breeze/qmldir; do
    [ ! -f "$style" ] || export QT_QUICK_CONTROLS_STYLE=org.kde.breeze
done
mkdir -p "$HOME" "$TMPDIR" "$work/with" "$work/without" "$work/bin"
mkdir -m 700 "$XDG_RUNTIME_DIR"
app=src/vesper-welcome/usr/share/vesper/welcome
# Welcome's own files beside each suite, as in the image.
cp "$app"/*.qml "$app"/*.svg "$work/with/"
cp "$app"/*.qml "$app"/*.svg "$work/without/"
cp tests/qml/welcome/tst_Welcome.qml "$work/with/"
cp tests/qml/welcome/tst_Fallback.qml "$work/without/"
# The main button's colors in each color scheme we ship: its window, fill and text. The schemes
# are among the image's own files, or in one of our packages.
{
    echo 'const list = ['
    for scheme in config/includes.chroot/usr/share/color-schemes/Vesper*.colors \
        src/*/usr/share/color-schemes/Vesper*.colors; do
        [ -f "$scheme" ] || continue
        awk -v name="$(basename "$scheme" .colors)" '
            /^\[/ { group = $0; next }
            { value = $0; sub(/^[^=]*=/, "", value); split(value, c, ",") }
            group == "[Colors:Window]" && /^BackgroundNormal=/ { window = sprintf("#%02x%02x%02x", c[1], c[2], c[3]) }
            group == "[Colors:Selection]" && /^BackgroundNormal=/ { fill = sprintf("#%02x%02x%02x", c[1], c[2], c[3]) }
            group == "[Colors:Selection]" && /^ForegroundNormal=/ { text = sprintf("#%02x%02x%02x", c[1], c[2], c[3]) }
            END { printf "    { name: \"%s\", window: \"%s\", fill: \"%s\", text: \"%s\" },\n", name, window, fill, text }' "$scheme"
    done
    echo ']'
} >"$work/with/Schemes.js"
[ "$(grep -c 'name: "Vesper' "$work/with/Schemes.js")" -ge 10 ] ||
    { echo 'FAIL: not all ten color schemes were found' >&2; exit 1; }

# The buttons really run their commands (Plasma's executable engine); these stand-ins record
# them instead of opening anything.
for prog in kcmshell6 kioclient vesper-settings vesper-welcome; do
    printf '#!/bin/sh\necho "%s $*" >>"$WELCOME_TEST_DIR/ran.log"\n' "$prog" >"$work/bin/$prog"
    chmod +x "$work/bin/$prog"
done
# One that keeps the mode and the accent in a file, takes a moment for a change as the real one
# does, and fails while there is look.broken, in the way that file says (shell).
cat >"$work/bin/vesper-appearance" <<'FAKE'
#!/bin/sh
state=$WELCOME_TEST_DIR/look.state
[ -f "$state" ] || echo 'mode=light accent=neutral' >"$state"
case ${1:-} in
'') cat "$state"; exit ;;
--list) printf '%s\n' amber blue neutral rose sage teal 'No name' 'x;y'; exit ;;
esac
read -r mode accent <"$state"
while [ $# -gt 0 ]; do
    case $1 in --mode) mode=mode=$2 ;; --accent) accent=accent=$2 ;; esac
    shift 2
done
sleep 0.3
[ ! -e "$WELCOME_TEST_DIR/look.broken" ] || . "$WELCOME_TEST_DIR/look.broken"
echo "$mode $accent" >"$state"
FAKE
chmod +x "$work/bin/vesper-appearance"
# And one for LibreOffice's installation; the suite says what it answers.
cat >"$work/office" <<'FAKE'
#!/bin/sh
sleep 0.1
case $1 in
state) cat "$WELCOME_TEST_DIR/office.now" ;;
install) cp "$WELCOME_TEST_DIR/office.after" "$WELCOME_TEST_DIR/office.now" ;;
esac
FAKE
chmod +x "$work/office"
# And one for the choice of AI: it says what ai.tiers and ai.state have, and a choice makes ai.after the
# state.
cat >"$work/ai" <<'FAKE'
#!/bin/sh
case $1 in
tiers) sleep 0.1; cat "$WELCOME_TEST_DIR/ai.tiers" ;;
# Looked at first, then said: a choice can come between.
state) said=$(cat "$WELCOME_TEST_DIR/ai.state"); sleep 0.1; echo "$said" ;;
choose) sleep 0.4; cp "$WELCOME_TEST_DIR/ai.after" "$WELCOME_TEST_DIR/ai.state" ;;
esac
FAKE
chmod +x "$work/ai"
export WELCOME_TEST_DIR="$work" PATH="$work/bin:$PATH"

# suite FOLDER IMPORTS: runs it. Qt only warns about a binding loop, whether it is in Main.qml
# or in a control that Main.qml uses in a way the style can't settle.
suite() {
    status=0
    "$runner" -input "$work/$1" -import "tests/qml/welcome/$2" -platform offscreen >"$work/$1.log" 2>&1 || status=$?
    cat "$work/$1.log"
    [ "$status" = 0 ] || exit "$status"
    if grep -q 'Binding loop' "$work/$1.log"; then
        echo 'FAIL: the window has binding loops:' >&2
        grep 'Binding loop' "$work/$1.log" | sort | uniq -c >&2
        exit 1
    fi
}
# With a fake plasma-nm module (the real one needs NetworkManager on the bus).
suite with fake
# With a plasma-nm module that doesn't load (tests/qml/welcome/broken, ahead of any real one
# on the import path): the Loader fails and Welcome must carry on.
suite without broken

# Each of the four commands ran, as written (the engine starts them in the background).
tries=0
while [ "$tries" -lt 50 ]; do
    [ -f "$work/ran.log" ] && [ "$(sort -u "$work/ran.log" | wc -l | tr -d ' ')" -ge 4 ] && break
    tries=$((tries + 1))
    sleep 0.1
done
for want in "kcmshell6 kcm_networkmanagement" \
    "kioclient exec /usr/share/applications/calamares-install-debian.desktop" \
    "vesper-settings " "vesper-welcome --shown"; do
    if ! grep -qxF "$want" "$work/ran.log" 2>/dev/null; then
        echo "FAIL: the button's command did not run: $want" >&2
        cat "$work/ran.log" >&2 2>/dev/null || :
        exit 1
    fi
done
