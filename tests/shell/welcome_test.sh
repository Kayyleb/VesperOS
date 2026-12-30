#!/bin/sh
# welcome_test.sh
#
# Tests for /usr/bin/vesper-welcome, its desktop entry and the app id. The command runs
# with fake qml6, kwriteconfig6, flock and dbus-send, and a PATH that holds only those and
# the basic tools, so nothing on this machine is started. Everything is written in a
# temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-21
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
repo=$(pwd)
package=$repo/src/vesper-welcome
cmd=$package/usr/bin/vesper-welcome
share=$package/usr/share
entry=$share/applications/org.vesper.welcome.qml.desktop
autostart=$package/etc/xdg/autostart/org.vesper.welcome.qml.desktop
lib=$package/usr/lib/vesper
qml=$share/vesper/welcome/Main.qml

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
same() {
	[ "$1" = "$2" ] || fail "$3: expected [$2], got [$1]"
}

# A PATH of fakes and links to the few tools the command uses.
bin=$work/bin
mkdir -p "$bin" "$work/home" "$work/run" "$work/config" "$work/apps"
chmod 700 "$work/run"
for tool in sh cat grep sed mkdir dirname rm cp readlink; do
	path=$(command -v "$tool") || { echo "need $tool" >&2; exit 1; }
	ln -s "$path" "$bin/$tool"
done
log=$work/calls.log

# The window must not get the lock's descriptor (9): apps it starts would keep the lock.
cat >"$bin/qml6" <<'FAKE'
#!/bin/sh
echo "qml6 $*" >>"$FAKE_LOG"
if { true >&9; } 2>/dev/null; then echo "qml6-has-fd9" >>"$FAKE_LOG"; fi
exit "${FAKE_QML_STATUS:-0}"
FAKE
cat >"$bin/kwriteconfig6" <<'FAKE'
#!/bin/sh
# kwriteconfig6 --file F --group G --key K V
echo "kwriteconfig6 $*" >>"$FAKE_LOG"
# Other keys stay, as with the real one (which keeps them sorted).
{ [ ! -f "$2" ] || grep -v -e '^\[' -e "^$6=" "$2"; echo "$6=$7"; } >"$2.new"
{ echo "[$4]"; cat "$2.new"; } >"$2"
rm -f "$2.new"
FAKE
cat >"$bin/flock" <<'FAKE'
#!/bin/sh
echo "flock $*" >>"$FAKE_LOG"
if ! { true >&9; } 2>/dev/null; then echo "flock-without-fd9" >>"$FAKE_LOG"; fi
[ -z "${FAKE_LOCKED:-}" ]
FAKE
cat >"$bin/dbus-send" <<'FAKE'
#!/bin/sh
echo "dbus-send $*" >>"$FAKE_LOG"
case $* in
*loadScript*)
	for a in "$@"; do
		case $a in string:/*) cp "${a#string:}" "$FAKE_SCRIPT" ;; esac
	done
	printf 'method return time=1 sender=:1.2 -> destination=:1.9 serial=3 reply_serial=2\n   int32 7\n'
	;;
esac
FAKE
chmod +x "$bin"/qml6 "$bin"/kwriteconfig6 "$bin"/flock "$bin"/dbus-send

# run ARGS...: run the command in the fake environment; its status is left in $status.
rc=$work/config/vesper-welcomerc
locked=
run() {
	: >"$log"
	rm -f "$work/raise.js"
	status=0
	# VESPER_CMDLINE unset here means the command reads /proc/cmdline.
	if [ "${VESPER_CMDLINE+set}" = set ]; then
		set -- "VESPER_CMDLINE=$VESPER_CMDLINE" "$@"
	else
		set -- "VESPER_UNSET=1" "$@"
	fi
	env -i PATH="$bin" HOME="$work/home" XDG_CONFIG_HOME="$work/config" XDG_RUNTIME_DIR="$work/run" \
		FAKE_LOG="$log" FAKE_SCRIPT="$work/raise.js" FAKE_LOCKED="$locked" FAKE_QML_STATUS="${qml_status:-0}" \
		VESPER_QML=/fake/Main.qml VESPER_APPS="$work/apps" VESPER_LIB="$lib" VESPER_LOCALTIME="$work/localtime" \
		VESPER_SOURCES="$work/vesper.sources" VESPER_AI_USES="$work/uses" \
		sh -c 'export "$1"; shift; exec sh "$0" "$@"' "$cmd" "$@" >"$work/out" 2>&1 || status=$?
}
calls() { grep -c "^$1 " "$log" || :; }

# ---- modes from the kernel command line ----
VESPER_CMDLINE="BOOT_IMAGE=/live/vmlinuz boot=live components quiet splash"
run
same "$status" 0 "no arguments: exit status"
same "$(cat "$log" | grep '^qml6 ')" "qml6 /fake/Main.qml -- --live --reopened" "live command line"
VESPER_CMDLINE="quiet splash root=/dev/sda1"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "installed command line"
# Only the whole word boot=live counts.
for cl in "xboot=live" "boot=livecd" "foo=boot=live" ""; do
	VESPER_CMDLINE=$cl
	run
	same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "command line [$cl] is not live"
done
VESPER_CMDLINE="boot=live"
run --first-login
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "--first-login forces the mode"
VESPER_CMDLINE="quiet"
run --live
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --live --reopened" "--live forces the mode"
# Without VESPER_CMDLINE it reads /proc/cmdline; whatever that holds, a mode comes out.
unset VESPER_CMDLINE
run
case $(grep '^qml6 ' "$log") in
"qml6 /fake/Main.qml -- --live --reopened" | "qml6 /fake/Main.qml -- --first-login --reopened") ;;
*) fail "reading /proc/cmdline gave: $(cat "$log")" ;;
esac

# ---- the installer flag follows the launcher file ----
VESPER_CMDLINE="boot=live"
touch "$work/apps/calamares-install-debian.desktop"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --live --reopened --installer" "installer launcher present"
rm "$work/apps/calamares-install-debian.desktop"
run
case $(grep '^qml6 ' "$log") in *--installer*) fail "--installer without the launcher" ;; esac

# ---- no arguments never reads or writes "seen" ----
rm -f "$rc"
run
[ ! -e "$rc" ] || fail "no arguments created the seen file"
same "$(calls kwriteconfig6)" 0 "no arguments: kwriteconfig6 calls"
printf '[General]\nShown=1\n' >"$rc"
cp "$rc" "$work/rc.before"
run
same "$(calls qml6)" 1 "no arguments with Shown=1 still opens the window"
cmp -s "$rc" "$work/rc.before" || fail "no arguments changed the seen file"
same "$(calls kwriteconfig6)" 0 "no arguments with Shown=1: kwriteconfig6 calls"

# ---- the time zone: only an installed system says that nobody picked one ----
zone_flag() { grep '^qml6 ' "$log" | grep -c -- ' --zone-unset' || :; }
for place in /usr/share/zoneinfo/Atlantic/St_Helena ../usr/share/zoneinfo/Atlantic/St_Helena; do
	ln -sf "$place" "$work/localtime"
	VESPER_CMDLINE=quiet
	run
	same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened --zone-unset" "the installer's zone, $place"
	VESPER_CMDLINE="boot=live"
	run
	same "$(zone_flag)" 0 "the live session doesn't mind its zone"
done
VESPER_CMDLINE=quiet
for place in /usr/share/zoneinfo/Europe/Berlin /usr/share/zoneinfo/Etc/UTC /usr/share/zoneinfo/Atlantic/St_Helena2; do
	ln -sf "$place" "$work/localtime"
	run
	same "$(zone_flag)" 0 "the zone $place was picked"
done
rm "$work/localtime"
run
same "$status $(calls qml6) $(zone_flag)" "0 1 0" "no /etc/localtime"

# ---- updates for Vesper's own packages: once their software source is there ----
touch "$work/vesper.sources"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened --vesper-updates" "with Vesper's software source"
rm "$work/vesper.sources"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "and without"

# ---- AI: once there is a choice, and something that uses it ----
mkdir "$work/uses"
printf '#!/bin/sh\n' >"$bin/vesper-ai" && chmod +x "$bin/vesper-ai"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "AI that nothing uses"
touch "$work/uses/a.txt" "$work/uses/b.txt"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened --ai" "AI that something uses"
run --live
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --live --reopened" "no AI in the live session"
rm "$bin/vesper-ai"
run
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --reopened" "uses without vesper-ai"
rm -r "$work/uses"

# ---- --autostart: once per user ----
# The first login of an installed system.
rm -f "$rc"
run --autostart
same "$status" 0 "autostart on an installed system: status"
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --first-login --report-shown" "autostart opens the first login's pages"
run --shown
run --autostart
same "$(cat "$log")" "" "autostart at the second login does nothing"

VESPER_CMDLINE="boot=live"
rm -f "$rc"
record() { printf 'kwriteconfig6 --file %s --group General --key %s 1' "$rc" "$1"; }
run --autostart
same "$status" 0 "autostart first time: status"
same "$(grep '^kwriteconfig6 ' "$log")" "$(record Tried)" "the first start records the try, not that it was seen"
same "$(grep '^qml6 ' "$log")" "qml6 /fake/Main.qml -- --live --report-shown" "autostart opens the live pages, without --reopened"
first=$(grep -n '^kwriteconfig6 ' "$log" | sed 's/:.*//')
second=$(grep -n '^qml6 ' "$log" | sed 's/:.*//')
[ "$first" -lt "$second" ] || fail "the try was not recorded before the window opened"
# The window reports its first frame: --shown records it and opens nothing.
run --shown
same "$status" 0 "--shown: status"
same "$(grep -v '^kwriteconfig6 ' "$log" || :)" "" "--shown only records"
same "$(grep '^kwriteconfig6 ' "$log")" "$(record Shown)" "--shown records Shown=1"
cp "$rc" "$work/rc.before"
run --autostart
same "$status" 0 "autostart once seen: status"
same "$(cat "$log")" "" "autostart once seen does nothing"
cmp -s "$rc" "$work/rc.before" || fail "autostart once seen changed the file"

# Logging out with Welcome open: it was seen, so the next login doesn't open it (above), and
# the ended command must not have undone that. One that never got a frame is tried once more.
for ending in 0 1; do
	rm -f "$rc"
	qml_status=$ending
	run --autostart
	same "$status" "$ending" "a window that ends without a frame (status $ending)"
	same "$(calls qml6)" 1 "first try opens"
	run --autostart
	same "$(calls qml6)" 1 "second try opens"
	same "$(grep '^kwriteconfig6 ' "$log")" "$(record Shown)" "the second try is the last"
	run --autostart
	same "$(cat "$log")" "" "there is no third try"
done
qml_status=

# Other contents of the file don't count as seen.
for content in '[General]
Shown=0' '[Other]
Shown=1' '[General]
Shown=10' ''; do
	printf '%s\n' "$content" >"$rc"
	run --autostart
	same "$(calls qml6)" 1 "autostart with seen file [$content] opens"
	same "$(grep '^kwriteconfig6 ' "$log")" "$(record Tried)" "autostart with seen file [$content] is a first try"
done
# Reopening by hand doesn't count as seen for autostart.
rm -f "$rc"
run
same "$(grep -c -e --report-shown "$log" || :)" 0 "a manual start asks for no report"
run --autostart
same "$(calls qml6)" 1 "autostart after a manual start still opens"
# Recording it can fail (a full or read-only home): the window opens all the same.
rm -f "$rc"
mv "$bin/kwriteconfig6" "$work/kwriteconfig6"
printf '#!/bin/sh\nexit 1\n' >"$bin/kwriteconfig6"
chmod +x "$bin/kwriteconfig6"
run --autostart
same "$status" 0 "autostart that can't record: status"
same "$(calls qml6)" 1 "autostart that can't record still opens"
grep -q "can't record" "$work/out" || fail "autostart that can't record: no message"
mv "$work/kwriteconfig6" "$bin/kwriteconfig6"
# Without kwriteconfig6 the command writes the same file itself.
rm -f "$rc" "$bin/kwriteconfig6"
run --autostart
same "$(calls qml6)" 1 "autostart without kwriteconfig6 opens"
same "$(cat "$rc")" "[General]
Tried=1" "fallback: the try"
run --shown
same "$(cat "$rc")" "[General]
Shown=1" "fallback: seen"
run --autostart
same "$(calls qml6)" 0 "autostart without kwriteconfig6 sees its own file"
VESPER_CMDLINE="quiet"

# ---- one window at a time ----
rm -f "$rc"
locked=1
run
locked=
same "$status" 0 "second start: status"
same "$(calls qml6)" 0 "second start opens no second window"
same "$(grep '^flock ' "$log")" "flock -n 9" "second start: lock attempt"
loads=$(grep '^dbus-send .*org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript' "$log" | grep -c 'string:vesper-raise-org.vesper.welcome.qml' || :)
same "$loads" 1 "second start loads one KWin script"
same "$(grep -c 'dbus-send .*/Scripting/Script7 org.kde.kwin.Script.run' "$log" || :)" 1 "second start runs the loaded script (id 7)"
same "$(grep -c 'org.kde.kwin.Scripting.unloadScript string:vesper-raise-org.vesper.welcome.qml' "$log" || :)" 2 "second start unloads a stale script, then its own"
same "$(grep '^dbus-send' "$log" | sed 's/.*org\.kde\.kwin\.//; s/ .*//' | tr '\n' ' ')" \
	"Scripting.unloadScript Scripting.loadScript Script.run Scripting.unloadScript " "raise: order of KWin calls"
same "$(grep '^dbus-send' "$log" | grep -vc -- '--print-reply' || :)" 0 "raise: every KWin call waits for its reply"
grep -q 'resourceClass === "org.vesper.welcome.qml"' "$work/raise.js" || fail "the script doesn't look for the app id org.vesper.welcome.qml"
grep -q 'workspace.activeWindow = w' "$work/raise.js" || fail "the script doesn't activate the window"
same "$(ls "$work/run" | tr '\n' ' ')" "vesper-welcome.lock " "only the lock stays in the runtime dir"
same "$(calls kwriteconfig6)" 0 "second start records nothing"
# An autostart that finds the window open (and Shown unset) doesn't record it either.
VESPER_CMDLINE="boot=live"
locked=1
run --autostart
locked=
VESPER_CMDLINE="quiet"
same "$(calls flock)" 1 "locked autostart tried the lock"
same "$(calls kwriteconfig6)" 0 "locked autostart records nothing"
same "$(calls qml6)" 0 "locked autostart opens nothing"
# The first start takes the lock without raising anything.
run
same "$(calls dbus-send)" 0 "first start raises nothing"
same "$(grep '^flock ' "$log")" "flock -n 9" "first start: lock attempt"
same "$(grep -c -e '^qml6-has-fd9' -e '^flock-without-fd9' "$log" || :)" 0 "the lock is on descriptor 9 and the window doesn't inherit it"
# The window's exit status is the command's.
qml_status=3
run
qml_status=
same "$status" 3 "the window's exit status is passed on"
# Ending the command ends the window too, so none is left without the lock.
mv "$bin/qml6" "$work/qml6"
cat >"$bin/qml6" <<'FAKE'
#!/bin/sh
trap 'echo closed >>"$FAKE_LOG"; exit 0' TERM
echo "$$" >"$FAKE_SCRIPT.pid"
while :; do /bin/sleep 0.1; done
FAKE
chmod +x "$bin/qml6"
: >"$log"
env -i PATH="$bin" HOME="$work/home" XDG_CONFIG_HOME="$work/config" XDG_RUNTIME_DIR="$work/run" \
	FAKE_LOG="$log" FAKE_SCRIPT="$work/raise.js" VESPER_CMDLINE=quiet sh "$cmd" >"$work/out" 2>&1 &
command=$!
tries=0
until [ -s "$work/raise.js.pid" ] || [ "$tries" -ge 100 ]; do sleep 0.1; tries=$((tries + 1)); done
window=$(cat "$work/raise.js.pid")
kill -TERM "$command"
wait "$command" || : # its status is the window's, or the signal's
grep -qx closed "$log" || fail "TERM to the command did not close the window"
if kill -0 "$window" 2>/dev/null; then kill -KILL "$window"; fail "the window outlived its command"; fi
mv "$work/qml6" "$bin/qml6"
# Without XDG_RUNTIME_DIR nothing is written to a shared directory.
: >"$log"
status=0
env -i PATH="$bin" HOME="$work/home" XDG_CONFIG_HOME="$work/config" FAKE_LOG="$log" VESPER_CMDLINE=quiet \
	sh "$cmd" >"$work/out" 2>&1 || status=$?
same "$status" 1 "no XDG_RUNTIME_DIR: status"
same "$(calls flock)$(calls qml6)" 00 "no XDG_RUNTIME_DIR: no lock and no window"
grep -q 'XDG_RUNTIME_DIR is not set' "$work/out" || fail "no XDG_RUNTIME_DIR: no message"
[ -e "$work/run/vesper-welcome.lock" ] || fail "no lock file in the runtime dir"

# ---- bad arguments ----
for bad in --bogus -x autostart "--autostart=1"; do
	run "$bad"
	same "$status" 2 "argument [$bad]: status"
	same "$(calls qml6)" 0 "argument [$bad] opened a window"
done

# ---- the desktop entry and the app id ----
key() { sed -n "s/^$1=//p" "$entry"; }
akey() { sed -n "s/^$1=//p" "$autostart"; }
same "$(grep -m 1 -v -e '^#' -e '^$' "$entry")" "[Desktop Entry]" "entry header"
same "$(key Type)" Application "entry Type"
same "$(key Name)" "Welcome to Vesper" "entry Name"
same "$(key Exec)" vesper-welcome "entry Exec (no arguments: every page, nothing recorded)"
same "$(key Terminal)" false "entry Terminal"
same "$(key Icon)" vesper-welcome "entry Icon"
same "$(akey Icon)" vesper-welcome "autostart Icon"
[ -f "$share/icons/hicolor/scalable/apps/vesper-welcome.svg" ] || fail "the icon vesper-welcome.svg is not shipped"
case $(key Categories) in System\;*) ;; *) fail "entry Categories: $(key Categories)" ;; esac
for word in welcome tour install "getting started"; do
	case ";$(key Keywords)" in *";$word;"*) ;; *) fail "entry Keywords lack [$word]" ;; esac
done
if grep -q '^StartupWMClass=' "$entry"; then fail "entry has StartupWMClass; the file name carries the app id"; fi
if grep -q '^NoDisplay=\|^Hidden=\|^OnlyShowIn=' "$entry"; then fail "entry must be shown everywhere, also in the live session"; fi

# qml6 builds the Wayland app id from the organization domain, reversed, plus its own name
# ("qml"); the desktop file must carry that name for KWin's icon and the dock.
domains=$(sed -n 's/.*Qt\.application\.domain = "\([a-z0-9.-]*\)";.*/\1/p' "$qml")
same "$(printf '%s\n' "$domains" | grep -c .)" 1 "Main.qml sets Qt.application.domain once"
reversed=$(printf '%s\n' "$domains" | awk -F. '{ s = $NF; for (i = NF - 1; i >= 1; i--) s = s "." $i; print s }')
same "$reversed.qml.desktop" "$(basename "$entry")" "desktop file name is the reversed domain plus .qml"
same "$reversed.qml" "org.vesper.welcome.qml" "the app id"
# The window stays hidden until the domain is set (Qt reads it on first show).
visible_line=$(grep -n '^    visible: false$' "$qml" | sed 's/:.*//')
domain_line=$(grep -n 'Qt.application.domain = ' "$qml" | sed 's/:.*//')
show_line=$(grep -n 'root.visible = true;' "$qml" | sed 's/:.*//')
[ -n "$visible_line" ] && [ -n "$domain_line" ] && [ -n "$show_line" ] ||
	fail "Main.qml lacks the hidden window, the domain or the show"
[ "$visible_line" -lt "$domain_line" ] && [ "$domain_line" -lt "$show_line" ] ||
	fail "Main.qml must hide the window, then set the domain, then show it"
same "$(grep -c 'visible: true' "$qml")" 0 "the window is never made visible early"

# ---- the autostart entry ----
# It must carry the app id's name too: Plasma leaves apps with such an entry out when it
# reopens the last session's windows, so logging out with Welcome open doesn't bring it back.
[ -f "$autostart" ] || fail "no autostart entry named after the app id"
same "$(basename "$autostart")" "$(basename "$entry")" "autostart entry name"
same "$(grep -m 1 -v -e '^#' -e '^$' "$autostart")" "[Desktop Entry]" "autostart header"
same "$(akey Type)" Application "autostart Type"
same "$(akey Exec)" "vesper-welcome --autostart" "autostart Exec"
same "$(akey OnlyShowIn)" "KDE;" "autostart OnlyShowIn"
if grep -q '^Hidden=\|^NotShowIn=\|^X-KDE-autostart-condition=\|^AutostartCondition=' "$autostart"; then fail "the autostart entry is switched off"; fi
# One entry only: a second one would open it again.
same "$(grep -rl vesper-welcome "$repo"/config/includes.chroot/etc "$repo"/src/*/etc | wc -l | tr -d ' ')" 1 "autostart entries that run Welcome"

# ---- the command itself ----
[ -x "$cmd" ] || fail "vesper-welcome is not executable"
same "$(head -n 1 "$cmd")" "#!/bin/sh" "shebang"
sh -n "$cmd" || fail "vesper-welcome has a syntax error"


# ---- the build hook (config/hooks/live/0450-vesper-welcome.hook.chroot) ----
hook=$repo/config/hooks/live/0450-vesper-welcome.hook.chroot
image=$work/image
qt=usr/lib/x86_64-linux-gnu/qt6
mkdir -p "$image/usr/share/vesper/welcome" "$image/usr/share/applications" "$image/usr/local/bin" "$image/usr/bin" \
	"$image/etc/xdg/autostart" "$image/usr/lib/vesper"
cp "$share"/vesper/welcome/*.qml "$share"/vesper/welcome/*.svg "$image/usr/share/vesper/welcome/"
cp "$entry" "$image/usr/share/applications/"
cp "$autostart" "$image/etc/xdg/autostart/"
cp "$lib/raise-window" "$lib/welcome-libreoffice" "$image/usr/lib/vesper/"
installer=usr/share/applications/calamares-install-debian.desktop
printf '[Desktop Entry]\nType=Application\nName=Install Vesper\nExec=vesper-install\n' >"$image/$installer"
cp "$cmd" "$image/usr/bin/vesper-welcome"
printf '#!/bin/sh\n' >"$image/usr/bin/vesper-settings"
printf '#!/bin/sh\n' >"$image/usr/bin/vesper-appearance"
printf '#!/bin/sh\n' >"$image/usr/local/bin/vesper-install"
chmod +x "$image"/usr/local/bin/* "$image/usr/bin/vesper-welcome" "$image/usr/bin/vesper-settings" "$image/usr/bin/vesper-appearance" "$image/usr/lib/vesper/raise-window"
for prog in qml6 flock dbus-send kwriteconfig6 kcmshell6 kioclient; do
	printf '#!/bin/sh\n: >"$HOOK_QML_CALLED"\nexit 1\n' >"$image/usr/bin/$prog"
	chmod +x "$image/usr/bin/$prog"
done
for module in QtQuick/Controls QtQuick/Layouts QtQuick/Window org/kde/kirigami \
	org/kde/plasma/plasma5support org/kde/plasma/networkmanagement; do
	mkdir -p "$image/$qt/qml/$module"
done
mkdir -p "$image/$qt/plugins/plasma5support/dataengine"
: >"$image/$qt/plugins/plasma5support/dataengine/plasma_engine_executable.so"
mkdir -p "$image/$qt/plugins/imageformats"
: >"$image/$qt/plugins/imageformats/libqsvg.so"
kcms=$qt/plugins/plasma/kcms
mkdir -p "$image/$kcms/systemsettings_qwidgets"
: >"$image/$kcms/kcm_networkmanagement.so"
: >"$image/$kcms/systemsettings_qwidgets/kcm_clock.so"

snapshot() { (cd "$image" && find . | sort | while read -r f; do [ -f "$f" ] && cksum <"$f" | sed "s|^|$f |" || echo "$f"; done); }
# hook [EXPECTED TEXT]: with no text the hook must pass; with text it must fail and say it.
hook() {
	before=$(snapshot)
	rm -f "$work/hook-called"
	hstatus=0
	HOOK_QML_CALLED="$work/hook-called" VESPER_ROOT="$image" sh "$hook" >"$work/hook.out" 2>&1 || hstatus=$?
	[ ! -e "$work/hook-called" ] || fail "the hook ran a program from the image"
	[ "$before" = "$(snapshot)" ] || fail "the hook changed the image tree"
	if [ -z "${1:-}" ]; then
		[ "$hstatus" -eq 0 ] || fail "the hook failed on a complete image: $(cat "$work/hook.out")"
		grep -q 'window, installer and programs found' "$work/hook.out" || fail "the hook's success line is missing"
	else
		[ "$hstatus" -ne 0 ] || fail "the hook accepted an image without: $1"
		grep -qF -- "$1" "$work/hook.out" || fail "the hook's message lacks [$1]: $(cat "$work/hook.out")"
	fi
}
hook
for path in usr/share/vesper/welcome/Main.qml usr/share/vesper/welcome/Tokens.qml \
	usr/share/vesper/welcome/NetworkProbe.qml usr/share/vesper/welcome/Look.qml usr/share/vesper/welcome/Choice.qml usr/share/vesper/welcome/Mark.qml usr/share/vesper/welcome/Ai.qml usr/share/vesper/welcome/Office.qml usr/lib/vesper/welcome-libreoffice usr/bin/vesper-appearance usr/share/vesper/welcome/mark-light.svg \
	usr/share/vesper/welcome/mark-dark.svg "$qt/plugins/imageformats/libqsvg.so" usr/share/applications/org.vesper.welcome.qml.desktop \
	usr/bin/vesper-welcome usr/bin/vesper-settings usr/local/bin/vesper-install \
	"$installer" etc/xdg/autostart/org.vesper.welcome.qml.desktop usr/lib/vesper/raise-window usr/bin/qml6 usr/bin/flock usr/bin/dbus-send \
	usr/bin/kwriteconfig6 usr/bin/kcmshell6 usr/bin/kioclient \
	"$qt/qml/QtQuick/Controls" "$qt/qml/QtQuick/Layouts" "$qt/qml/QtQuick/Window" "$qt/qml/org/kde/kirigami" \
	"$qt/qml/org/kde/plasma/plasma5support" "$qt/qml/org/kde/plasma/networkmanagement" \
	"$qt/plugins/plasma5support/dataengine/plasma_engine_executable.so"; do
	mv "$image/$path" "$work/removed"
	hook "$(basename "$path")"
	mv "$work/removed" "$image/$path"
done
for page in "$kcms/kcm_networkmanagement.so" "$kcms/systemsettings_qwidgets/kcm_clock.so"; do
	mv "$image/$page" "$work/removed"
	hook "missing the settings page $(basename "$page" .so)"
	mv "$work/removed" "$image/$page"
done
# Not executable counts as missing.
chmod -x "$image/usr/bin/vesper-welcome"
hook vesper-welcome
chmod +x "$image/usr/bin/vesper-welcome"
# The launcher must be Vesper's (0400-installer), the page must open that launcher, and the
# autostart entry must run --autostart.
printf '[Desktop Entry]\nExec=calamares-install-debian\n' >"$work/other"
swap() {
	cp "$image/$1" "$work/kept"
	cat "$2" >"$image/$1"
	hook "$3"
	cat "$work/kept" >"$image/$1"
}
swap "$installer" "$work/other" "does not run vesper-install"
sed 's/ --autostart$//' "$autostart" >"$work/other"
swap etc/xdg/autostart/org.vesper.welcome.qml.desktop "$work/other" "does not run vesper-welcome --autostart"
sed 's/calamares-install-debian/other-installer/' "$qml" >"$work/other"
swap usr/share/vesper/welcome/Main.qml "$work/other" "does not open"
hook
# The desktop file must carry the app id the window's domain gives.
sed 's/welcome\.vesper\.org/example.vesper.org/' "$qml" >"$image/usr/share/vesper/welcome/Main.qml"
hook "app id is org.vesper.example.qml"
sed '/Qt.application.domain/d' "$qml" >"$image/usr/share/vesper/welcome/Main.qml"
hook "no Qt.application.domain"
cp "$qml" "$image/usr/share/vesper/welcome/Main.qml"
hook

# ---- offline: nothing fetched, no web address except clickable links ----
if grep -n 'XMLHttpRequest\|WebSocket\|http://\|https://' "$share"/vesper/welcome/*.qml; then
	fail "Welcome's QML must not fetch from the network or carry web addresses"
fi

[ "$failures" -eq 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo "welcome_test: ok"
