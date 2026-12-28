#!/bin/sh
# desktop_defaults_test.sh
#
# The owner's desktop defaults of 2026-12-21: hook 0170 (Welcome Center removed,
# Discover's first check delayed, KDE Connect gated), vesper-kdeconnect, kdeconnect-daemon
# and kdeconnect-allow (off until allowed, local networks only), and the files that set the
# rest (hidden files shown in Dolphin, Haruna and Elisa).
#
# Author: Kayyleb
# Created: 2026-12-21
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
repo=$PWD
inc=$repo/config/includes.chroot
defaults=$repo/src/vesper-defaults
dropin='app-org.kde.discover.notifier@autostart.service.d'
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
[ "$*" = 'purge -y plasma-welcome' ] && echo not-installed >"$FAKE_STATUS"
SH
# Answers only the exact question the hook must ask, with plasma-welcome's state in the list.
cat >"$bin/dpkg-query" <<'SH'
#!/bin/sh
[ "$*" = '-W -f=${db:Status-Status} ${Package}\n' ] || { echo "dpkg-query: unexpected $*" >&2; exit 1; }
[ -z "${FAKE_DPKG:-}" ] || exit "$FAKE_DPKG"
printf 'installed dpkg\n%s plasma-welcome\n' "$(cat "$FAKE_STATUS")"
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
	mkdir -p "$r/usr/lib/systemd/user/$dropin" "$r/usr/lib/x86_64-linux-gnu/libexec"
	cp "$defaults/usr/lib/systemd/user/$dropin/10-vesper.conf" "$r/usr/lib/systemd/user/$dropin/"
	printf '#!/bin/sh\n' >"$r/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier"
	chmod +x "$r/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier"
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
cp "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop" "$work/notifier.orig"
run_hook good || { cat "$work/good.err" >&2; fail 'hook failed'; }
grep -qx 'purge -y plasma-welcome' "$work/good.log" || fail 'plasma-welcome was not purged'
notifier=$root/etc/xdg/autostart/org.kde.discover.notifier.desktop
cmp "$notifier" "$work/notifier.orig" || fail "the hook changed Discover's login entry, a config file of Debian's package"
# What systemd runs in its place, with a stand-in for the notifier.
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >"$RAN"\n' >"$root/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier"
conf=$root/usr/lib/systemd/user/$dropin/10-vesper.conf
[ "$(grep -v '^#' "$conf" | head -n 2)" = '[Service]
ExecStart=' ] || fail "$conf must take Debian's command away first"
# systemd goes by the drop-ins' names: `systemctl --user edit` makes override.conf, which must win.
[ "$(printf '%s\n' "${conf##*/}" override.conf | LC_ALL=C sort | tail -n 1)" = override.conf ] || fail "$conf would undo a person's own"
line=$(sed -n "s#^ExecStart=/bin/sh -c '\(.*\)'\$#\1#p" "$conf")
RAN=$work/ran sh -c "$(printf '%s' "$line" | sed "s# /usr/lib/# $root/usr/lib/#")" || fail "it can't run: $line"
[ "$(cat "$work/ran")" = '--check-delay 300' ] || fail "the notifier gets: $(cat "$work/ran")"
copy=$root/usr/local/share/applications/org.kde.kdeconnect.app.desktop
[ -f "$copy" ] || fail 'no KDE Connect entry in /usr/local/share/applications'
[ "$(grep -m1 '^Exec=' "$copy")" = 'Exec=vesper-kdeconnect' ] || fail "main Exec is: $(grep -m1 '^Exec=' "$copy")"
grep -qx 'Exec=vesper-kdeconnect --settings' "$copy" || fail 'the Settings action should go through vesper-kdeconnect too'
grep -qx 'Name\[fr\]=KDE Connect' "$copy" || fail 'the copy lost its translations'
grep -qx 'TryExec=vesper-kdeconnect' "$copy" || fail "the copy's TryExec still names kdeconnect-app"
cmp -s "$root/usr/share/applications/org.kde.kdeconnect.app.desktop" "$work/entry.orig" ||
	fail "the hook changed Debian's own KDE Connect entry"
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
[ "$*" = 'purge -y plasma-welcome' ] && echo not-installed >"$FAKE_STATUS"
SH

for FAKE_DPKG in 0 2; do # the real one ends with 0 when the list is missing
	export FAKE_DPKG
	root=$(make_root "dpkg$FAKE_DPKG")
	if run_hook "dpkg$FAKE_DPKG"; then fail 'hook passed though the package list cannot be read'; fi
	grep -q 'cannot read the list' "$work/dpkg$FAKE_DPKG.err" || fail 'no message for the package list'
done
unset FAKE_DPKG

root=$(make_root no-mask)
export FAKE_NO_MASK=1
if run_hook no-mask; then fail 'hook passed though the firmware timer is not masked'; fi
unset FAKE_NO_MASK
grep -q 'fwupd-refresh.timer is not masked' "$work/no-mask.err" || fail 'no message for the firmware timer'

root=$(make_root no-delay)
sed -i.bak 's/ --check-delay 20//' "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-delay; then fail 'hook passed though the notifier runs something else now'; fi
grep -q "Discover's notifier changed" "$work/no-delay.err" || fail 'no message for the notifier'

root=$(make_root no-notifier)
rm "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-notifier; then fail 'hook passed without the notifier entry'; fi

root=$(make_root no-dropin)
rm "$root/usr/lib/systemd/user/$dropin/10-vesper.conf"
if run_hook no-dropin; then fail 'hook passed though the notifier would check at once'; fi
root=$(make_root other-dropin)
sed -i.bak 's/delay 300/delay 20/' "$root/usr/lib/systemd/user/$dropin/10-vesper.conf"
if run_hook other-dropin; then fail 'hook passed with another delay'; fi
root=$(make_root no-program)
rm "$root/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier"
if run_hook no-program; then fail "hook passed though Discover's notifier is somewhere else"; fi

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
# A systemd user unit, however it runs it and wherever it is; systemd's lines aren't Exec=.
n=0
while IFS='|' read -r file line; do
	n=$((n + 1))
	# shellcheck disable=SC2016 # for the shell inside
	breaks "unit$n" 'something else starts kdeconnectd' \
		sh -c 'mkdir -p "$(dirname "$1")" && printf "[Service]\n%s\n%s\n" "$2" "$3" >"$1"' sh "$file" "${line%%~*}" "${line#*~}"
done <<'EOF'
usr/lib/systemd/user/phone.service|ExecStart=/usr/bin/kdeconnectd~
usr/lib/systemd/user/phone.service|ExecStart = -/usr/bin/kdeconnectd --replace~
usr/lib/systemd/user/phone.service|ExecStart=/usr/bin/env ~/usr/bin/kdeconnectd
etc/systemd/user/plasma-core.target.d/phone.conf|ExecStartPost=/bin/sh -c "kdeconnectd &"~
usr/local/lib/systemd/user/phone.service|ExecStartPre=/usr/bin/kdeconnectd~
EOF
root=$(make_root comment)
mkdir -p "$root/usr/lib/systemd/user"
printf '[Service]\n# not /usr/bin/kdeconnectd\nExecStart=/usr/lib/vesper/kdeconnect-daemon\n' >"$root/usr/lib/systemd/user/phone.service"
run_hook comment || { cat "$work/comment.err" >&2; fail 'hook failed on a unit that only mentions kdeconnectd'; }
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

# --- KDE Connect: the real wrapper, gate and helper together, for two users and one
# firewall. Fake kdialog, pkexec (runs the helper as root), pkill, apps, ufw, id and flock.
wbin=$work/wbin
machine=$work/machine
grants=$machine/var/lib/vesper/kdeconnect
mkdir -p "$wbin" "$machine/etc/default"
echo 'IPV6=yes' >"$machine/etc/default/ufw"
cat >"$wbin/kdialog" <<'SH'
#!/bin/sh
echo "kdialog $*" | tr '\n' ' ' >>"$FAKE_LOG"
echo >>"$FAKE_LOG"
[ -z "${FAKE_ON_ASK:-}" ] || eval "$FAKE_ON_ASK"
case $* in *--yesno*) exit "$FAKE_ANSWER" ;; esac
SH
# FAKE_PKEXEC: what the admin prompt ends with; 0 runs the program as root.
cat >"$wbin/pkexec" <<'SH'
#!/bin/sh
echo "pkexec $(basename "$1")${2:+ $2}" >>"$FAKE_LOG"
[ "$FAKE_PKEXEC" = 0 ] || exit "$FAKE_PKEXEC"
PKEXEC_UID=$(id -u) FAKE_ROOT=1 sh "$@" 2>>"$FAKE_LOG.helper" || exit 1
[ -z "${FAKE_AFTER_PKEXEC:-}" ] || eval "$FAKE_AFTER_PKEXEC"
SH
for prog in pkill kdeconnect-app kdeconnect-sms; do
	printf '#!/bin/sh\necho "%s $*" >>"$FAKE_LOG"\n' "$prog" >"$wbin/$prog"
done
# Users: root 0, one 1001, two 1002, and whatever $work/users adds or replaces.
printf 'root 0\none 1001\ntwo 1002\n' >"$work/users"
cat >"$wbin/id" <<'SH'
#!/bin/sh
who=${2:-${FAKE_USER:?}}
[ -n "${2:-}" ] || [ -z "${FAKE_ROOT:-}" ] || who=root
line=$(awk -v w="$who" '$1 == w || $2 == w { print; exit }' "$FAKE_USERS")
[ -n "$line" ] || { echo "id: '$who': no such user" >&2; exit 1; }
case $1 in -u) echo "${line#* }" ;; -un) echo "${line% *}" ;; *) exit 9 ;; esac
SH
# ufw keeps its rules in a file, as "ufw show added" prints them. It refuses to add the rule
# for $FAKE_REFUSES and to delete the one for $FAKE_KEEPS; a rule that isn't there is no error.
cat >"$wbin/ufw" <<'SH'
#!/bin/sh
[ -n "${FAKE_ROOT:-}" ] || { echo 'ERROR: You need to be root to run this script' >&2; exit 1; }
[ "$*" = 'show added' ] || echo "$*" >>"$FAKE_LOG.ufw"
[ ! -e "$FAKE_RULES.broken" ] || exit 1
last=$(for last; do :; done; echo "$last")
case $* in
'show added') echo "Added user rules (see 'ufw status' for running firewall):"; cat "$FAKE_RULES" ;;
"allow from ${FAKE_REFUSES:-none} "*) exit 1 ;;
"delete allow from ${FAKE_KEEPS:-none} "*) exit 1 ;;
"allow from "*" to any app KDE Connect")
	rule="ufw allow from $3 to any app '$last'"
	if grep -qxF "$rule" "$FAKE_RULES"; then echo 'Skipping adding existing rule'; else sleep "${FAKE_SLOW:-0}"; echo "$rule" >>"$FAKE_RULES"; fi ;;
"delete allow from "*" to any app KDE Connect")
	grep -vxF "ufw allow from $4 to any app '$last'" "$FAKE_RULES" >"$FAKE_RULES.new.$$"
	sleep "${FAKE_SLOW:-0}"
	mv "$FAKE_RULES.new.$$" "$FAKE_RULES" ;;
*) exit 2 ;;
esac
SH
cat >"$wbin/flock" <<'SH'
#!/bin/sh
exec python3 -I -c 'import fcntl, sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)' "$1"
SH
printf '#!/bin/sh\necho started >>"%s/started"\n' "$work" >"$work/fake-daemon"
chmod +x "$wbin"/* "$work/fake-daemon"
: >"$work/rules"

# as USER COMMAND...: run it as that user, on the shared machine.
as() {
	user=$1
	shift
	h=$work/home-$user
	mkdir -p "$h"
	env -u XDG_CONFIG_HOME -u PKEXEC_UID -u SUDO_UID HOME="$h" PATH="$wbin:$PATH" FAKE_USER="$user" FAKE_USERS="$work/users" \
		FAKE_LOG="$h/log" FAKE_ANSWER="${answer:-0}" FAKE_PKEXEC="${prompt:-0}" FAKE_RULES="$work/rules" FAKE_SLOW="${slow:-0}" \
		FAKE_REFUSES="${refuses:-}" FAKE_KEEPS="${keeps:-}" FAKE_ON_ASK="${on_ask:-}" FAKE_AFTER_PKEXEC="${after_pkexec:-}" \
		VESPER_ROOT="$machine" VESPER_LIB="$inc/usr/lib/vesper" VESPER_KDECONNECTD="$work/fake-daemon" "$@"
}
# wrap USER ANSWER PROMPT [ARGUMENTS]: vesper-kdeconnect as USER (answer 0 = the yes button, 1 =
# the no button); its status in $st, what it ran (without dialogs) in $ran.
wrap() {
	who=$1 answer=$2 prompt=$3
	shift 3
	mkdir -p "$work/home-$who"
	: >"$work/home-$who/log"
	st=0
	as "$who" sh "$wrapper" "$@" 2>"$work/err" || st=$?
	ran=$(grep -v '^kdialog ' "$work/home-$who/log" || :)
}
said() { grep -q "kdialog .*$2" "$work/home-$1/log" || fail "$3: did not say \"$2\": $(cat "$work/home-$1/log")"; }
# daemon USER [--autostart]: does the daemon start? Prints its status and "started" if it did.
daemon() {
	rm -f "$work/started"
	st=0
	who=$1
	shift
	as "$who" sh "$gate" "$@" || st=$?
	echo "$st$(cat "$work/started" 2>/dev/null)"
}
# on USER, off USER: allowed or not, both ways the daemon starts.
on() { [ "$(daemon "$1") $(daemon "$1" --autostart)" = '0started 0started' ] || fail "$2: the daemon does not start for $1"; }
off() { [ "$(daemon "$1") $(daemon "$1" --autostart)" = '1 0' ] || fail "$2: the daemon starts for $1 (or a wrong status)"; }
all_rules=$(for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 fe80::/10 fd00::/8; do
	echo "ufw allow from $net to any app 'KDE Connect'"
done)
opened() { [ "$(cat "$work/rules")" = "$all_rules" ] || fail "$1: the rules are: $(cat "$work/rules")"; }
closed() { [ ! -s "$work/rules" ] || fail "$1: rules left: $(cat "$work/rules")"; }
mark=.config/vesper/kdeconnect-allowed

off one 'at first'
# Allow, and the admin prompt succeeds: the app opens with its arguments.
wrap one 0 0 --device x
[ "$st" = 0 ] || fail "allow: wrapper failed: $(cat "$work/err")"
[ "$ran" = 'pkexec kdeconnect-allow
kdeconnect-app --device x' ] || fail "allow: ran: $ran"
on one allow
opened allow
off two 'allowed for one'
[ "$(ls "$work/home-one/.config/vesper")" = kdeconnect-allowed ] || fail 'allow: left something else in ~/.config/vesper'
# Not asked again.
wrap one 1 1
[ "$(cat "$work/home-one/log")" = 'kdeconnect-app ' ] || fail "allow: second run: $(cat "$work/home-one/log")"
wrap one 1 1 --sms +123
[ "$ran" = 'kdeconnect-sms +123' ] || fail "allow: --sms ran: $ran"

# The second user is asked too. One turning it off must not close the other's firewall.
wrap two 1 0
[ "$st$ran" = 0 ] || fail "two, not now: status and what ran: $st $ran"
off two 'two, not now'
wrap two 0 0
on two 'two, allow'
opened 'two allow'
wrap one 1 0 --off
[ -z "$ran" ] || fail "off, cancelled: ran: $ran"
on one 'off, cancelled'
wrap one 0 0 --off
[ "$ran" = 'pkill -u 1001 -x kdeconnectd
pkexec kdeconnect-allow --remove' ] || fail "off: ran: $ran"
off one 'one off'
on two 'one off'
opened 'one off, two still on'
# Again: already off, nothing runs.
wrap one 0 0 --off
[ -z "$ran" ] || fail "off twice: ran: $ran"
said one 'already off' 'off twice'
wrap two 0 0 --off
off two 'two off'
closed 'both off'
[ "$(ls "$grants")" = lock ] || fail "both off: still remembered: $(ls "$grants")"

# The admin prompt is cancelled, or a rule is refused: off, with a message, the app not opened.
wrap one 0 126
[ "$st" != 0 ] || fail 'cancel: reported success'
[ "$ran" = 'pkexec kdeconnect-allow' ] || fail "cancel: ran: $ran"
off one cancel
said one 'firewall was not changed' cancel
for refuses in 10.0.0.0/8 192.168.0.0/16 fd00::/8; do
	wrap one 0 0
	[ "$st" != 0 ] || fail "ufw refuses $refuses: reported success"
	off one "ufw refuses $refuses"
	closed "ufw refuses $refuses"
done
refuses=
# Not Now, a closed dialog, or one that couldn't open: nothing runs, and it asks again.
for no in 1 2 254; do
	for args in '' --sms; do
		# shellcheck disable=SC2086 # no argument, or one
		wrap one "$no" 0 $args
		[ "$st$ran" = 0 ] || fail "no ($no $args): status and what ran: $st $ran"
		off one "no ($no)"
		said one --yesno "no ($no)"
	done
done

# The choice can't be recorded: found out before the firewall is touched.
mv "$work/home-one/.config" "$work/kept"
: >"$work/home-one/.config"
wrap one 0 0
[ "$st" != 0 ] && [ -z "$ran" ] || fail "not recorded: status $st, ran: $ran"
said one "can't be written" 'not recorded'
rm "$work/home-one/.config"
mv "$work/kept" "$work/home-one/.config"
closed 'not recorded'
# The same when only the file itself can't be made (for root no folder is read-only).
mkdir "$work/home-one/$mark.new"
[ "$(command id -u)" = 0 ] || { rmdir "$work/home-one/$mark.new"; chmod 555 "$work/home-one/.config/vesper"; }
wrap one 0 0
chmod 755 "$work/home-one/.config/vesper"
[ ! -d "$work/home-one/$mark.new" ] || rmdir "$work/home-one/$mark.new"
[ "$st" != 0 ] && [ -z "$ran" ] || fail "read-only folder: status $st, ran: $ran"
said one "can't be written" 'read-only folder'
closed 'read-only folder'
# Or only after it was opened: closed again.
after_pkexec='[ ! -e "$HOME/.config/vesper/kdeconnect-allowed.new" ] || rm "$HOME/.config/vesper/kdeconnect-allowed.new"'
wrap one 0 0
after_pkexec=
[ "$st" != 0 ] || fail 'not recorded, late: reported success'
[ "$ran" = 'pkexec kdeconnect-allow
pkexec kdeconnect-allow --remove' ] || fail "not recorded, late: ran: $ran"
closed 'not recorded, late'
off one 'not recorded, late'

# Turning it off when the user's file can't be removed: the firewall's side still ends it.
wrap one 0 0
rm "$work/home-one/$mark"
mkdir "$work/home-one/$mark" # rm -f can't
wrap one 0 0 --off
[ "$st" = 0 ] || fail 'off, file stays: failed'
off one 'off, file stays'
closed 'off, file stays'
[ "$(printf '%s\n' "$ran" | grep -c pkill)" = 2 ] || fail "off, file stays: the daemon may have come back before the firewall's side was gone"
# Neither works: it is still on, and says so.
as one env FAKE_ROOT=1 PKEXEC_UID=1001 sh "$allow" || fail 'kdeconnect-allow'
wrap one 0 126 --off
[ "$st" != 0 ] || fail 'off, nothing works: reported success'
said one 'still on' 'off, nothing works'
rmdir "$work/home-one/$mark"
# Only the admin prompt is cancelled: off anyway, says what is left, and off again finishes it.
: >"$work/home-one/$mark"
on one 'on again'
wrap one 0 126 --off
[ "$st" != 0 ] || fail 'off, prompt cancelled: reported success'
off one 'off, prompt cancelled'
said one 'firewall still allows.*--remove one' 'off, prompt cancelled'
opened 'off, prompt cancelled'
keeps=192.168.0.0/16
wrap one 0 0 --off
[ "$st" != 0 ] || fail 'off, a rule stays: reported success'
[ "$(cat "$work/rules")" = "ufw allow from 192.168.0.0/16 to any app 'KDE Connect'" ] || fail "off, a rule stays: $(cat "$work/rules")"
keeps=
wrap one 0 0 --off
[ "$st" = 0 ] || fail 'off, at last: failed'
closed 'off, at last'
echo 'PASS: KDE Connect is on only for a user who allowed it, and the firewall follows, for two users'

# --- kdeconnect-allow by itself. ---
# helper ARGUMENTS: run as root by an administrator in a terminal.
helper() { as one env FAKE_ROOT=1 sh "$allow" "$@" 2>/dev/null; }
rm -f "$work/home-one/log.ufw"
if as one sh "$allow" one 2>/dev/null; then fail 'kdeconnect-allow ran as a normal user'; fi
for args in '' --remove --bogus '--remove one two' nobody-here; do
	# shellcheck disable=SC2086 # several arguments
	if helper $args; then fail "kdeconnect-allow accepted: $args"; fi
done
[ ! -e "$work/home-one/log.ufw" ] || fail "kdeconnect-allow called ufw: $(cat "$work/home-one/log.ufw")"
helper one && helper one || fail 'kdeconnect-allow one, twice'
opened 'twice'
helper --remove one && helper --remove one || fail 'kdeconnect-allow --remove one, twice'
closed 'twice'
# Rules the administrator made are not ours to remove, whatever their number.
echo "ufw allow from 192.168.0.0/16 to any app 'KDE Connect'" >"$work/rules"
cp "$work/rules" "$work/rules.theirs"
helper one || fail "the administrator's rule: kdeconnect-allow failed"
[ "$(sort "$work/rules")" = "$(printf '%s\n' "$all_rules" | sort)" ] || fail "the administrator's rule: $(cat "$work/rules")"
helper --remove one
cmp -s "$work/rules" "$work/rules.theirs" || fail "the administrator's rule: afterwards: $(cat "$work/rules")"
: >"$work/rules"
# IPv6 support turned off in between: what was added is still taken out.
helper one
echo 'IPV6=no' >"$machine/etc/default/ufw"
helper --remove one || fail '--remove failed with IPV6=no'
closed 'IPV6=no'
refuses=fe80::/10
helper one || fail 'kdeconnect-allow failed with IPV6=no'
refuses=
[ "$(cat "$work/rules")" = "$(printf '%s\n' "$all_rules" | head -n 4)" ] || fail 'IPV6=no: wrong rules'
helper --remove one
echo 'IPV6=yes' >"$machine/etc/default/ufw"
# Somebody whose account is gone needs no rules, and a later account with the same number
# has not allowed anything.
helper one && helper two || fail 'one and two'
printf 'root 0\none 1001\nthree 1002\n' >"$work/users"
mkdir -p "$work/home-three/.config/vesper"
: >"$work/home-three/$mark"
off three 'a new account with an old number'
helper --remove one || fail '--remove one, two is gone'
closed 'two is gone'
printf 'root 0\none 1001\ntwo 1002\n' >"$work/users"
# ufw doesn't work: nobody is let in.
: >"$work/rules.broken"
if helper one; then fail 'kdeconnect-allow passed though ufw does not work'; fi
rm "$work/rules.broken"
[ ! -e "$grants/1001" ] || fail 'ufw does not work: remembered as allowed'
# At the same moment, one on and two off: never two on without rules.
for n in 1 2 3; do
	helper two
	slow=0.05
	helper one &
	helper --remove two
	wait
	slow=0
	opened "at the same moment ($n)"
	helper --remove one
	closed "at the same moment, then off ($n)"
done
echo 'PASS: kdeconnect-allow is root only, local networks only, all or nothing, and removes only its own rules'
service=$inc/usr/local/share/dbus-1/services/org.kde.kdeconnect.service
grep -qx 'Exec=/usr/lib/vesper/kdeconnect-daemon' "$service" || fail 'the D-Bus service does not run the gate'

# --- The files behind the rest. ---
profile=$inc/etc/ufw/applications.d/vesper-kdeconnect
[ "$(grep -m 1 -v -e '^#' -e '^$' "$profile")" = '[KDE Connect]' ] || fail "$profile: the profile is not named KDE Connect"
grep -qx 'ports=1714:1764/tcp|1714:1764/udp' "$profile" || fail "$profile: wrong ports"
dolphin_view=$inc/etc/skel/.local/share/dolphin/view_properties/global/.directory
[ "$(cat "$dolphin_view")" = '[Settings]
HiddenFilesShown=true
Version=4' ] || fail "$dolphin_view: hidden files not shown by default"
awk '/^\[General\]$/ { g = 1; next } /^\[/ { g = 0 } g && $0 == "GlobalViewProps=false" { found = 1 } END { exit !found }' \
	"$defaults/etc/xdg/dolphinrc" || fail '/etc/xdg/dolphinrc: GlobalViewProps=false missing from [General]'
for pkg in haruna elisa; do
	grep -qx "$pkg" "$repo/config/package-lists/desktop.list.chroot" || fail "$pkg is not in the desktop package list"
done
[ ! -e "$inc/etc/xdg/plasma-welcomerc" ] && [ ! -e "$defaults/etc/xdg/plasma-welcomerc" ] || fail 'plasma-welcomerc is still shipped though Welcome Center is removed'
echo 'PASS: KDE Connect profile, Dolphin hidden files, Haruna and Elisa'
