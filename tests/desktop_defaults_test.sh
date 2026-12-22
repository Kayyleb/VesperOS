#!/bin/sh
# The owner's desktop defaults of 2026-12-21: hook 0170 (Welcome Center removed,
# Discover's first check delayed, KDE Connect gated), vesper-kdeconnect, kdeconnect-daemon
# and kdeconnect-allow (off until allowed, local networks only), and the files that set the
# rest (hidden files shown in Dolphin, Haruna and Elisa).
set -eu

cd "$(dirname "$0")/.."
repo=$PWD
inc=$repo/config/includes.chroot
hook=$repo/config/hooks/live/0170-desktop-defaults.hook.chroot
wrapper=$inc/usr/local/bin/vesper-kdeconnect
allow=$inc/usr/lib/vesper/kdeconnect-allow
gate=$inc/usr/lib/vesper/kdeconnect-daemon
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

for f in "$hook" "$wrapper" "$allow" "$gate"; do
	[ -x "$f" ] || fail "$f is not executable"
done

# --- Hook 0170 against a fake root, with fake apt-get and dpkg-query. ---
bin=$work/bin
mkdir -p "$bin"
cat >"$bin/apt-get" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
[ "$*" = 'purge -y plasma-welcome' ] && echo deinstall >"$FAKE_STATUS"
SH
# Answers only the exact question the hook must ask about plasma-welcome.
cat >"$bin/dpkg-query" <<'SH'
#!/bin/sh
[ "$*" = '-W -f=${db:Status-Status} plasma-welcome' ] || { echo "dpkg-query: unexpected $*" >&2; exit 1; }
cat "$FAKE_STATUS"
SH
# mask, as systemctl does it offline: a link to /dev/null.
cat >"$bin/systemctl" <<'SH'
#!/bin/sh
[ "$*" = "--root=$VESPER_ROOT mask fwupd-refresh.timer" ] || { echo "systemctl: unexpected $*" >&2; exit 1; }
[ -z "${FAKE_NO_MASK:-}" ] || exit 0
mkdir -p "$VESPER_ROOT/etc/systemd/system"
ln -sf /dev/null "$VESPER_ROOT/etc/systemd/system/fwupd-refresh.timer"
SH
chmod +x "$bin"/*

# make_root NAME: a root with Discover's notifier and KDE Connect's files as trixie ships
# them (the app's entry with a translation and, unlike trixie's, a desktop action).
make_root() {
	r=$work/$1
	mkdir -p "$r/etc/xdg/autostart" "$r/usr/share/applications" "$r/usr/bin"
	mkdir -p "$r/usr/share/dbus-1/services" "$r/usr/local/share/dbus-1/services" "$r/usr/lib/vesper"
	printf '[D-BUS Service]\nName=org.kde.kdeconnect\nExec=/usr/bin/kdeconnectd\n' \
		>"$r/usr/share/dbus-1/services/org.kde.kdeconnect.service"
	cp "$inc/usr/local/share/dbus-1/services/org.kde.kdeconnect.service" "$r/usr/local/share/dbus-1/services/"
	cp "$gate" "$r/usr/lib/vesper/"
	printf '[Desktop Entry]\nType=Application\nExec=/usr/bin/kdeconnectd\nX-KDE-autostart-phase=1\nName[fr]=KDEConnect\n' \
		>"$r/etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop"
	printf '[Desktop Entry]\nName=KDE Connect SMS\nExec=kdeconnect-sms\nType=Application\n' \
		>"$r/usr/share/applications/org.kde.kdeconnect.sms.desktop"
	for prog in kdialog pkexec pkill kdeconnectd; do printf '#!/bin/sh\n' >"$r/usr/bin/$prog"; chmod +x "$r/usr/bin/$prog"; done
	cat >"$r/etc/xdg/autostart/org.kde.discover.notifier.desktop" <<'EOF'
[Desktop Entry]
Name=Discover
Name[de]=Discover
Exec=/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier --check-delay 20
Type=Application
X-KDE-autostart-phase=1
EOF
	cat >"$r/usr/share/applications/org.kde.kdeconnect.app.desktop" <<'EOF'
[Desktop Entry]
Name=KDE Connect
Name[fr]=KDE Connect
Exec=kdeconnect-app
TryExec=kdeconnect-app
Icon=kdeconnect
Type=Application
Actions=Settings;

[Desktop Action Settings]
Name=Settings
Exec=kdeconnect-app --settings
EOF
	echo installed >"$work/$1.status"
	echo "$r"
}

# run_hook NAME: run the hook on root NAME; its stderr goes to $work/NAME.err.
run_hook() {
	PATH="$bin:$PATH" VESPER_ROOT=$work/$1 FAKE_LOG=$work/$1.log FAKE_STATUS=$work/$1.status \
		sh "$hook" 2>"$work/$1.err"
}

root=$(make_root good)
cp "$root/usr/share/applications/org.kde.kdeconnect.app.desktop" "$work/entry.orig"
run_hook good || { cat "$work/good.err" >&2; fail 'hook failed'; }
grep -qx 'purge -y plasma-welcome' "$work/good.log" || fail 'plasma-welcome was not purged'
notifier=$root/etc/xdg/autostart/org.kde.discover.notifier.desktop
grep -qx 'Exec=/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier --check-delay 300' "$notifier" ||
	fail "notifier Exec is: $(grep '^Exec=' "$notifier")"
grep -qx 'Name\[de\]=Discover' "$notifier" || fail 'the notifier entry lost a line'
copy=$root/usr/local/share/applications/org.kde.kdeconnect.app.desktop
[ -f "$copy" ] || fail 'no KDE Connect entry in /usr/local/share/applications'
[ "$(grep -m1 '^Exec=' "$copy")" = 'Exec=vesper-kdeconnect' ] || fail "main Exec is: $(grep -m1 '^Exec=' "$copy")"
grep -qx 'Exec=vesper-kdeconnect --settings' "$copy" || fail 'the Settings action should go through vesper-kdeconnect too'
grep -qx 'Name\[fr\]=KDE Connect' "$copy" || fail 'the copy lost its translations'
grep -qx 'TryExec=vesper-kdeconnect' "$copy" || fail "the copy's TryExec still names kdeconnect-app"
cmp -s "$root/usr/share/applications/org.kde.kdeconnect.app.desktop" "$work/entry.orig" ||
	fail "the hook changed Debian's own KDE Connect entry"
cmp -s "$copy" /dev/null && fail 'empty copy'
grep -qx 'Actions=Settings;VesperOff;' "$copy" || fail "the copy's actions are: $(grep '^Actions=' "$copy")"
[ "$(tail -n 3 "$copy")" = '[Desktop Action VesperOff]
Name=Turn Off KDE Connect
Exec=vesper-kdeconnect --off' ] || fail 'the copy has no Turn Off action'
grep -qx 'Exec=vesper-kdeconnect --sms' "$root/usr/local/share/applications/org.kde.kdeconnect.sms.desktop" ||
	fail 'the SMS entry does not go through vesper-kdeconnect'
# The daemon starts through the gate only.
auto=$root/etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop
[ "$(grep '^Exec=' "$auto")" = 'Exec=/usr/lib/vesper/kdeconnect-daemon --autostart' ] ||
	fail "KDE Connect's autostart Exec is: $(grep '^Exec=' "$auto")"
grep -qx 'Name\[fr\]=KDEConnect' "$auto" || fail 'the autostart entry lost a line'
# Twice: the same result.
cp "$notifier" "$work/notifier.1"
cp "$copy" "$work/copy.1"
cp "$auto" "$work/auto.1"
run_hook good || fail 'second run failed'
cmp -s "$notifier" "$work/notifier.1" || fail 'second run changed the notifier entry'
cmp -s "$copy" "$work/copy.1" || fail 'second run changed the KDE Connect entry'
cmp -s "$auto" "$work/auto.1" || fail "second run changed KDE Connect's autostart entry"
# An entry without actions of its own, as trixie's is.
root=$(make_root no-actions)
printf '[Desktop Entry]\nName=KDE Connect\nExec=kdeconnect-app\nType=Application\n' \
	>"$root/usr/share/applications/org.kde.kdeconnect.app.desktop"
run_hook no-actions || { cat "$work/no-actions.err" >&2; fail 'no-actions: hook failed'; }
[ "$(cat "$root/usr/local/share/applications/org.kde.kdeconnect.app.desktop")" = '[Desktop Entry]
Name=KDE Connect
Exec=vesper-kdeconnect
Type=Application
Actions=VesperOff;

[Desktop Action VesperOff]
Name=Turn Off KDE Connect
Exec=vesper-kdeconnect --off' ] || fail 'no-actions: the entry is not as expected'
echo 'PASS: hook 0170 removes Welcome Center, delays Discover, routes KDE Connect, twice alike'

# Failures fail the build.
root=$(make_root still-installed)
printf '#!/bin/sh\necho "$*" >>"$FAKE_LOG"\n' >"$bin/apt-get"
if run_hook still-installed; then fail 'hook passed with plasma-welcome still installed'; fi
grep -q 'plasma-welcome is still installed' "$work/still-installed.err" || fail 'no message for plasma-welcome'
cat >"$bin/apt-get" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
[ "$*" = 'purge -y plasma-welcome' ] && echo deinstall >"$FAKE_STATUS"
SH

root=$(make_root no-mask)
export FAKE_NO_MASK=1
if run_hook no-mask; then fail 'hook passed though the firmware timer is not masked'; fi
unset FAKE_NO_MASK
grep -q 'fwupd-refresh.timer is not masked' "$work/no-mask.err" || fail 'no message for the firmware timer'

root=$(make_root no-delay)
sed -i.bak 's/ --check-delay 20//' "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-delay; then fail 'hook passed though the notifier has no --check-delay to change'; fi
grep -q 'no --check-delay 300' "$work/no-delay.err" || fail 'no message for the notifier'

root=$(make_root no-notifier)
rm "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-notifier; then fail 'hook passed without the notifier entry'; fi

for prog in kdialog pkexec pkill kdeconnectd; do
	root=$(make_root "no-$prog")
	rm "$root/usr/bin/$prog"
	if run_hook "no-$prog"; then fail "hook passed without /usr/bin/$prog"; fi
	grep -q "missing /usr/bin/$prog" "$work/no-$prog.err" || fail "no message for a missing $prog"
done

# A way for the daemon to start that the gate doesn't cover, or a gate that covers nothing.
# breaks NAME MESSAGE COMMAND...: run COMMAND in the root, then the hook must fail.
breaks() {
	name=$1 message=$2
	shift 2
	root=$(make_root "$name")
	(cd "$root" && "$@")
	if run_hook "$name"; then fail "hook passed: $name"; fi
	grep -q "$message" "$work/$name.err" || fail "$name: no message [$message]: $(cat "$work/$name.err")"
}
breaks renamed-service 'is not for org.kde.kdeconnect' \
	sed -i.bak 's/^Name=.*/Name=org.kde.kdeconnect6/' usr/share/dbus-1/services/org.kde.kdeconnect.service
breaks no-gate-service 'missing .*/usr/local/share/dbus-1' rm usr/local/share/dbus-1/services/org.kde.kdeconnect.service
breaks no-gate 'missing /usr/lib/vesper/kdeconnect-daemon' rm usr/lib/vesper/kdeconnect-daemon
breaks no-autostart 'missing .*kdeconnect.daemon.desktop' rm etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop
breaks another-start 'something else starts kdeconnectd' \
	cp usr/share/dbus-1/services/org.kde.kdeconnect.service usr/share/dbus-1/services/org.example.other.service
breaks no-sms 'missing .*sms.desktop' rm usr/share/applications/org.kde.kdeconnect.sms.desktop

root=$(make_root dbus)
printf 'DBusActivatable=true\n' >>"$root/usr/share/applications/org.kde.kdeconnect.app.desktop"
if run_hook dbus; then fail 'hook passed with a D-Bus activatable KDE Connect entry'; fi
grep -q 'D-Bus activatable' "$work/dbus.err" || fail 'no message for DBusActivatable'

root=$(make_root other-exec)
sed -i.bak 's/^Exec=kdeconnect-app$/Exec=flatpak run org.kde.kdeconnect/' "$root/usr/share/applications/org.kde.kdeconnect.app.desktop"
if run_hook other-exec; then fail "hook passed though the entry's own Exec could not be routed (an action's was)"; fi
grep -q 'not vesper-kdeconnect' "$work/other-exec.err" || fail 'no message for the entry Exec'
root=$(make_root full-path)
sed -i.bak 's/^Exec=kdeconnect-app$/Exec=\/usr\/bin\/kdeconnect-app %U/' "$root/usr/share/applications/org.kde.kdeconnect.app.desktop"
run_hook full-path || { cat "$work/full-path.err" >&2; fail 'hook failed on /usr/bin/kdeconnect-app'; }
grep -qx 'Exec=vesper-kdeconnect %U' "$root/usr/local/share/applications/org.kde.kdeconnect.app.desktop" ||
	fail 'a /usr/bin/kdeconnect-app Exec was not routed with its arguments'
echo 'PASS: hook 0170 fails the build when a step does not take'

# --- kdeconnect-daemon: nothing starts until the user has allowed it. ---
home=$work/home-gate
mkdir -p "$home"
printf '#!/bin/sh\necho started >>"%s/started"\n' "$home" >"$work/fake-daemon"
chmod +x "$work/fake-daemon"
# start [--autostart]: its exit status.
start() {
	st=0
	env -u XDG_CONFIG_HOME HOME="$home" VESPER_KDECONNECTD="$work/fake-daemon" sh "$gate" "$@" || st=$?
	echo "$st"
}
[ "$(start)" = 1 ] || fail 'gate: over D-Bus it must exit 1 (after 0, D-Bus waits 25 s)'
[ "$(start --autostart)" = 0 ] || fail 'gate: at login it must exit 0'
[ ! -e "$home/started" ] || fail 'gate: the daemon started though nobody allowed it'
mkdir -p "$home/.config/vesper"
: >"$home/.config/vesper/kdeconnect-allowed"
[ "$(start)$(start --autostart)" = 00 ] || fail 'gate: failed once allowed'
[ "$(cat "$home/started")" = 'started
started' ] || fail 'gate: the daemon did not start once allowed'
service=$inc/usr/local/share/dbus-1/services/org.kde.kdeconnect.service
grep -qx 'Exec=/usr/lib/vesper/kdeconnect-daemon' "$service" || fail 'the D-Bus service does not run the gate'
echo 'PASS: kdeconnect-daemon starts the daemon only once it is allowed'

# --- vesper-kdeconnect, with fake kdialog, pkexec, pkill and apps. ---
wbin=$work/wbin
mkdir -p "$wbin"
cat >"$wbin/kdialog" <<'SH'
#!/bin/sh
echo "kdialog $*" | tr '\n' ' ' >>"$FAKE_LOG"
echo >>"$FAKE_LOG"
case $* in *--yesno*) exit "$FAKE_ANSWER" ;; esac
SH
cat >"$wbin/pkexec" <<'SH'
#!/bin/sh
echo "pkexec $*" >>"$FAKE_LOG"
exit "$FAKE_PKEXEC"
SH
for prog in pkill kdeconnect-app kdeconnect-sms; do
	printf '#!/bin/sh\necho "%s $*" >>"$FAKE_LOG"\n' "$prog" >"$wbin/$prog"
done
chmod +x "$wbin"/*

# wrap NAME ANSWER PKEXEC [ARGUMENTS]: run the wrapper as user NAME (answer 0 = the yes
# button, 1 = the no button); its status in $st, what it ran (without dialogs) in $ran.
wrap() {
	h=$work/home-$1 answer=$2 pk=$3
	shift 3
	mkdir -p "$h"
	: >"$h/log"
	st=0
	HOME=$h XDG_CONFIG_HOME='' PATH="$wbin:$PATH" FAKE_LOG=$h/log FAKE_ANSWER=$answer FAKE_PKEXEC=$pk \
		sh "$wrapper" "$@" || st=$?
	ran=$(grep -v '^kdialog ' "$h/log" || :)
}
allowed() { [ -e "$work/home-$1/.config/vesper/kdeconnect-allowed" ]; }

# Allow, and the admin prompt succeeds: marked first, then the app opens with its arguments.
wrap allow 0 0 --device x
[ "$st" = 0 ] || fail 'allow: wrapper failed'
[ "$ran" = 'pkexec /usr/lib/vesper/kdeconnect-allow
kdeconnect-app --device x' ] || fail "allow: ran: $ran"
allowed allow || fail 'allow: not marked as allowed'
# Not asked again.
wrap allow 1 1
[ "$(cat "$work/home-allow/log")" = 'kdeconnect-app ' ] || fail "allow: second run: $(cat "$work/home-allow/log")"
wrap allow 1 1 --sms +123
[ "$ran" = 'kdeconnect-sms +123' ] || fail "allow: --sms ran: $ran"

# The admin prompt is cancelled, or ufw fails: off, with a message, and the app not opened.
wrap cancel 0 126
[ "$st" != 0 ] || fail 'cancel: reported success'
[ "$ran" = 'pkexec /usr/lib/vesper/kdeconnect-allow' ] || fail "cancel: ran: $ran"
! allowed cancel || fail 'cancel: marked as allowed though the firewall was not changed'
grep -q 'kdialog .*--sorry' "$work/home-cancel/log" || fail 'cancel: no message'

# Not Now, a closed dialog, or one that couldn't open: nothing runs, and it asks again.
for answer in 1 2 254; do
	for args in '' --sms; do
		# shellcheck disable=SC2086 # no argument, or one
		wrap no "$answer" 0 $args
		[ "$st" = 0 ] || fail "no ($answer): wrapper failed"
		[ -z "$ran" ] || fail "no ($answer $args): ran: $ran"
		! allowed no || fail "no ($answer): marked as allowed"
		grep -q 'kdialog .*--yesno' "$work/home-no/log" || fail "no ($answer): did not ask"
	done
done

# The choice can't be recorded: off, and it says so.
mkdir -p "$work/home-full/.config"
: >"$work/home-full/.config/vesper"
wrap full 0 0 2>/dev/null
[ "$st" != 0 ] || fail 'full: reported success'
[ "$ran" = 'pkexec /usr/lib/vesper/kdeconnect-allow' ] || fail "full: ran: $ran"

# Turning it off: the mark goes, the daemon stops, the rules go.
wrap allow 1 0 --off
[ -z "$ran" ] || fail "off, cancelled: ran: $ran"
allowed allow || fail 'off, cancelled: no longer allowed'
wrap allow 0 0 --off
[ "$ran" = "pkill -u $(id -u) -x kdeconnectd
pkexec /usr/lib/vesper/kdeconnect-allow --remove" ] || fail "off: ran: $ran"
! allowed allow || fail 'off: still allowed'
# Again: already off, nothing runs.
wrap allow 0 0 --off
[ -z "$ran" ] || fail "off twice: ran: $ran"
# The admin prompt is cancelled while turning it off: off anyway, and it says what is left.
wrap left 0 0
wrap left 0 126 --off
! allowed left || fail 'left: still allowed'
grep -q 'kdialog .*firewall still allows' "$work/home-left/log" || fail 'left: no message about the firewall'
echo 'PASS: vesper-kdeconnect starts nothing until it is allowed, and can turn it off again'

# --- kdeconnect-allow, with fake id and ufw. ---
abin=$work/abin
mkdir -p "$abin" "$work/etc-root/etc/default"
echo 'IPV6=yes' >"$work/etc-root/etc/default/ufw"
printf '#!/bin/sh\n[ "$1" = -u ] && echo "$FAKE_UID"\n' >"$abin/id"
# ufw keeps its rules in a file, and refuses the one for $FAKE_REFUSES.
cat >"$abin/ufw" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case $* in
"allow from ${FAKE_REFUSES:-none} "*) exit 1 ;;
allow*) echo "$*" >>"$FAKE_RULES" ;;
"delete allow"*) shift; grep -vxF "$*" "$FAKE_RULES" >"$FAKE_RULES.new"; mv "$FAKE_RULES.new" "$FAKE_RULES" ;;
*) exit 2 ;;
esac
SH
chmod +x "$abin"/*
uid=0 refuses=
helper() {
	: >"$work/ufw.log"
	PATH="$abin:$PATH" FAKE_UID=$uid FAKE_LOG=$work/ufw.log FAKE_RULES=$work/rules \
		FAKE_REFUSES=$refuses VESPER_ROOT=$work/etc-root sh "$allow" "$@" 2>/dev/null
}
: >"$work/rules"
uid=1000
if helper; then fail 'kdeconnect-allow ran as a normal user'; fi
[ ! -s "$work/ufw.log" ] || fail 'kdeconnect-allow called ufw as a normal user'
uid=0
helper || fail 'kdeconnect-allow failed as root'
expected="allow from 10.0.0.0/8 to any app KDE Connect
allow from 172.16.0.0/12 to any app KDE Connect
allow from 192.168.0.0/16 to any app KDE Connect
allow from 169.254.0.0/16 to any app KDE Connect
allow from fe80::/10 to any app KDE Connect
allow from fd00::/8 to any app KDE Connect"
[ "$(cat "$work/rules")" = "$expected" ] || fail "ufw rules were:
$(cat "$work/rules")"
helper --remove || fail 'kdeconnect-allow --remove failed'
[ ! -s "$work/rules" ] || fail "rules left after --remove: $(cat "$work/rules")"
# One rule is refused, first, in the middle or last: none stays.
for net in 10.0.0.0/8 192.168.0.0/16 fd00::/8; do
	refuses=$net
	if helper; then fail "kdeconnect-allow passed though ufw refused $net"; fi
	[ ! -s "$work/rules" ] || fail "rules left after ufw refused $net: $(cat "$work/rules")"
done
# ufw's IPv6 support off: it refuses IPv6 rules, so only the IPv4 ones are asked for.
echo 'IPV6=no' >"$work/etc-root/etc/default/ufw"
refuses=fe80::/10
helper || fail 'kdeconnect-allow failed with IPV6=no'
[ "$(cat "$work/rules")" = "$(printf '%s\n' "$expected" | head -n 4)" ] || fail 'IPV6=no: wrong rules'
if helper --bogus; then fail 'kdeconnect-allow accepted an unknown argument'; fi
[ ! -s "$work/ufw.log" ] || fail 'kdeconnect-allow called ufw for an unknown argument'
echo 'PASS: kdeconnect-allow is root only, local networks only, all or nothing, and undoes itself'

# --- The files behind the rest. ---
profile=$inc/etc/ufw/applications.d/vesper-kdeconnect
[ "$(head -n 1 "$profile")" = '[KDE Connect]' ] || fail "$profile: the profile is not named KDE Connect"
grep -qx 'ports=1714:1764/tcp|1714:1764/udp' "$profile" || fail "$profile: wrong ports"
dolphin_view=$inc/etc/skel/.local/share/dolphin/view_properties/global/.directory
[ "$(cat "$dolphin_view")" = '[Settings]
HiddenFilesShown=true
Version=4' ] || fail "$dolphin_view: hidden files not shown by default"
awk '/^\[General\]$/ { g = 1; next } /^\[/ { g = 0 } g && $0 == "GlobalViewProps=false" { found = 1 } END { exit !found }' \
	"$inc/etc/xdg/dolphinrc" || fail '/etc/xdg/dolphinrc: GlobalViewProps=false missing from [General]'
for pkg in haruna elisa; do
	grep -qx "$pkg" "$repo/config/package-lists/desktop.list.chroot" || fail "$pkg is not in the desktop package list"
done
[ ! -e "$inc/etc/xdg/plasma-welcomerc" ] || fail 'plasma-welcomerc is still shipped though Welcome Center is removed'
echo 'PASS: KDE Connect profile, Dolphin hidden files, Haruna and Elisa'
