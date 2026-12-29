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
kdeconnect=$repo/src/vesper-kdeconnect
wrapper=$kdeconnect/usr/bin/vesper-kdeconnect
allow=$kdeconnect/usr/lib/vesper/kdeconnect-allow
gate=$kdeconnect/usr/lib/vesper/kdeconnect-daemon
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

# make_root NAME: a root with Discover's notifier and KDE Connect's files as trixie ships them,
# and the package vesper-kdeconnect installed.
make_root() {
	r=$work/$1
	mkdir -p "$r/etc/xdg/autostart" "$r/usr/share/applications" "$r/usr/bin"
	mkdir -p "$r/usr/share/dbus-1/services" "$r/usr/share/vesper/kdeconnect" "$r/usr/lib/vesper/kdeconnect"
	printf '[D-BUS Service]\nName=org.kde.kdeconnect\nExec=/usr/bin/kdeconnectd\n' \
		>"$r/usr/share/dbus-1/services/org.kde.kdeconnect.service"
	printf '[Desktop Entry]\nType=Application\nExec=/usr/bin/kdeconnectd\nX-KDE-autostart-phase=1\nName[fr]=KDEConnect\n' \
		>"$r/etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop"
	printf '#!/bin/sh\n' >"$r/usr/lib/vesper/kdeconnect/kdeconnectd"
	chmod +x "$r/usr/lib/vesper/kdeconnect/kdeconnectd"
	cp "$gate" "$r/usr/lib/vesper/"
	ln -s ../lib/vesper/kdeconnect-daemon "$r/usr/bin/kdeconnectd"
	cp "$kdeconnect"/usr/share/applications/*.desktop "$r/usr/share/applications/"
	cat >"$r/usr/share/vesper/kdeconnect/org.kde.kdeconnect.app.desktop" <<'EOF'
[Desktop Entry]
Name=KDE Connect
Name[fr]=A translation that changed
GenericName=Device Synchronization
Comment=Make all your devices one
Exec=kdeconnect-app
Icon=kdeconnect
Type=Application
Terminal=false
Categories=Qt;KDE;Network
EOF
	cat >"$r/usr/share/vesper/kdeconnect/org.kde.kdeconnect.sms.desktop" <<'EOF'
[Desktop Entry]
Name=KDE Connect SMS
GenericName=Text Messaging
Comment=Read and send SMS messages on connected devices
Exec=kdeconnect-sms
Icon=kdeconnect
Type=Application
Terminal=false
Categories=Qt;KDE;Network;InstantMessaging
SingleMainWindow=true

X-DBUS-StartupType=Unique
X-DBUS-ServiceName=org.kde.kdeconnect.sms
EOF
	cat >"$r/etc/xdg/autostart/org.kde.discover.notifier.desktop" <<'EOF'
[Desktop Entry]
Name=Discover
Name[de]=Discover
Exec=/usr/lib/x86_64-linux-gnu/libexec/DiscoverNotifier --check-delay 20
Type=Application
X-KDE-autostart-phase=1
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
cp "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop" "$work/notifier.orig"
files() { find "$root" -type f -exec cksum {} + | sort; }
files >"$work/before"
run_hook good || { cat "$work/good.err" >&2; fail 'hook failed'; }
files | cmp - "$work/before" || fail 'the hook changed a file: packages have them now'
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
run_hook good || fail 'second run failed'
echo 'PASS: hook 0170 removes Welcome Center, finds Discover delayed and KDE Connect guarded'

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

# KDE Connect's program could start past the check, or its entries are other ones now.
# breaks NAME MESSAGE COMMAND...: run COMMAND in the root, then the hook must fail.
breaks() {
	name=$1 message=$2
	shift 2
	root=$(make_root "$name")
	(cd "$root" && "$@")
	if run_hook "$name"; then fail "hook passed: $name"; fi
	grep -q "$message" "$work/$name.err" || fail "$name: no message [$message]: $(cat "$work/$name.err")"
}
breaks own-program 'not the check' sh -c 'rm usr/bin/kdeconnectd && cp usr/lib/vesper/kdeconnect/kdeconnectd usr/bin/'
breaks no-gate 'not the check' rm usr/lib/vesper/kdeconnect-daemon
breaks no-daemon 'not the check' rm usr/lib/vesper/kdeconnect/kdeconnectd
breaks no-autostart 'missing .*kdeconnect.daemon.desktop' rm etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop
breaks no-service 'missing .*kdeconnect.service' rm usr/share/dbus-1/services/org.kde.kdeconnect.service
breaks login-elsewhere 'does not run /usr/bin/kdeconnectd' \
	sed -i.bak 's#/usr/bin/#/usr/libexec/#' etc/xdg/autostart/org.kde.kdeconnect.daemon.desktop
breaks dbus-elsewhere 'does not run /usr/bin/kdeconnectd' \
	sed -i.bak 's#/usr/bin/#/usr/libexec/#' usr/share/dbus-1/services/org.kde.kdeconnect.service
breaks no-sms 'missing .*sms.desktop' rm usr/share/applications/org.kde.kdeconnect.sms.desktop
breaks unasked 'does not run vesper-kdeconnect' \
	sed -i.bak 's/^Exec=vesper-kdeconnect$/Exec=kdeconnect-app/' usr/share/applications/org.kde.kdeconnect.app.desktop
breaks new-command "KDE Connect's own .*app.desktop changed" \
	sed -i.bak 's/^Exec=.*/Exec=kdeconnect-app %U/' usr/share/vesper/kdeconnect/org.kde.kdeconnect.app.desktop
breaks new-line "KDE Connect's own .*sms.desktop changed" \
	sh -c 'echo DBusActivatable=true >>usr/share/vesper/kdeconnect/org.kde.kdeconnect.sms.desktop'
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
printf '#!/bin/sh\necho "started$*" >>"%s/started"\n' "$work" >"$work/fake-daemon"
chmod +x "$wbin"/* "$work/fake-daemon"
: >"$work/rules"

# as USER COMMAND...: run it as that user, on the shared machine.
as() {
	user=$1
	shift
	h=$work/home-$user
	mkdir -p "$h"
	env -u XDG_CONFIG_HOME -u PKEXEC_UID -u SUDO_UID HOME="$h" PATH="${path:-$wbin:$PATH}" FAKE_USER="$user" FAKE_USERS="$work/users" \
		FAKE_LOG="$h/log" FAKE_ANSWER="${answer:-0}" FAKE_PKEXEC="${prompt:-0}" FAKE_RULES="$work/rules" FAKE_SLOW="${slow:-0}" \
		FAKE_REFUSES="${refuses:-}" FAKE_KEEPS="${keeps:-}" FAKE_ON_ASK="${on_ask:-}" FAKE_AFTER_PKEXEC="${after_pkexec:-}" \
		VESPER_ROOT="$machine" VESPER_LIB="$kdeconnect/usr/lib/vesper" VESPER_KDECONNECTD="$work/fake-daemon" "$@"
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
# daemon USER [dbus]: does the daemon start, at login or over D-Bus? Prints its status and
# "started" if it did, with its arguments.
daemon() {
	rm -f "$work/started"
	st=0
	as "$1" env ${2:+DBUS_STARTER_ADDRESS=unix:path=/run/user/1/bus} sh "$gate" || st=$?
	echo "$st$(cat "$work/started" 2>/dev/null)"
}
# on USER, off USER: allowed or not, both ways the daemon starts.
on() { [ "$(daemon "$1" dbus) $(daemon "$1")" = '0started 0started' ] || fail "$2: the daemon does not start for $1"; }
off() { [ "$(daemon "$1" dbus) $(daemon "$1")" = '1 0' ] || fail "$2: the daemon starts for $1 (or a wrong status)"; }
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
as one sh "$gate" --replace && grep -qx 'started--replace' "$work/started" || fail 'allow: the daemon lost its arguments'
opened allow
off two 'allowed for one'
mv "$work/fake-daemon" "$work/removed"
off one 'allowed, but KDE Connect is removed'
mv "$work/removed" "$work/fake-daemon"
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
said one 'not confirmed.*stays off' cancel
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
# For everybody at once, when the package is removed; an administrator's own rule stays.
printf "ufw allow from 10.0.0.0/8 to any app 'KDE Connect'\n" >"$work/rules"
helper one && helper two || fail 'remove-all: could not allow two users'
[ "$(wc -l <"$work/rules")" -eq 6 ] || fail 'remove-all: not every rule was there'
keeps=fe80::/10
if helper --remove-all; then fail 'remove-all: passed though a rule stayed'; fi
keeps=
[ -e "$grants/1001" ] && [ -e "$grants/rules" ] || fail 'remove-all: forgot what it still has to undo'
helper --remove-all && helper --remove-all || fail 'remove-all, twice'
[ "$(cat "$work/rules")" = "ufw allow from 10.0.0.0/8 to any app 'KDE Connect'" ] || fail "remove-all: the rules are: $(cat "$work/rules")"
[ "$(ls "$grants")" = lock ] || fail "remove-all: still remembered: $(ls "$grants")"
if helper --remove-all one; then fail 'remove-all: accepted a user'; fi
: >"$work/rules"
# --- Without the firewall: ufw is not installed, here nor where the wrapper looks for it. ---
bare=$work/bare
mkdir "$bare"
for prog in awk basename cat chmod dirname env grep mkdir mv python3 rm sh sleep tr; do
	ln -s "$(command -v "$prog")" "$bare/$prog"
done
for prog in "$wbin"/*; do
	[ "${prog##*/}" = ufw ] || ln -s "$prog" "$bare/${prog##*/}"
done
rm -f "$work/home-one/log.ufw"
mkdir -p "$machine/etc/ufw"
: >"$machine/etc/ufw/user.rules" # What ufw keeps when it is removed, not purged.
path=$bare
off one 'no firewall, at first'
wrap one 1 0
[ "$st$ran" = 0 ] || fail "no firewall, not now: status and what ran: $st $ran"
said one "firewall (ufw) isn't installed, so unless you use another one, nothing keeps others" 'no firewall'
off one 'no firewall, not now'
wrap one 0 126
[ "$st" != 0 ] || fail 'no firewall, cancelled: reported success'
off one 'no firewall, cancelled'
wrap one 0 0
[ "$st" = 0 ] || fail "no firewall, allow: failed: $(cat "$work/err" "$work/home-one/log.helper")"
on one 'no firewall, allow'
off two 'no firewall, allowed for one'
wrap one 1 0 --off
said one "reach this computer. Paired phones" 'no firewall, off'
on one 'no firewall, off, cancelled'
wrap one 0 126 --off
[ "$st" = 0 ] || fail 'no firewall, off, prompt cancelled: nothing is open, but it complained'
off one 'no firewall, off, prompt cancelled'
wrap one 0 0 --off
[ "$(ls "$grants")" = lock ] || fail "no firewall, off: still remembered: $(ls "$grants")"
[ ! -e "$work/home-one/log.ufw" ] || fail "no firewall: called ufw: $(cat "$work/home-one/log.ufw")"
# Removed while KDE Connect was on: off all the same. ufw's rules come back with it, and then the
# check takes them out.
for last in '--remove one' --remove-all; do
	path=
	helper one || fail 'kdeconnect-allow one'
	path=$bare
	# shellcheck disable=SC2086 # several arguments
	helper $last 2>&1 || fail "no firewall, $last"
	[ "$(ls "$grants" | tr '\n' ' ')" = 'lock rules ' ] || fail "no firewall, $last: remembered: $(ls "$grants")"
	opened "no firewall, $last" # in ufw's own files, which nothing reads
	path=
	helper --check || fail "the firewall is back, $last"
	closed "the firewall is back, $last"
	[ "$(ls "$grants")" = lock ] || fail "the firewall is back, $last: still remembered: $(ls "$grants")"
done
# The package goes while ufw is gone: it says what ufw still has.
helper one
path=$bare
as one env FAKE_ROOT=1 sh "$allow" --remove-all 2>"$work/err" || fail 'no firewall, --remove-all'
grep -q 'saved rules let KDE Connect in' "$work/err" || fail "no firewall, --remove-all: said: $(cat "$work/err")"
# Purged: there is nothing left to take out, and a rule that somebody makes later is theirs.
rm "$machine/etc/ufw/user.rules"
: >"$work/rules"
as one env FAKE_ROOT=1 sh "$allow" --remove-all 2>"$work/err" && [ ! -s "$work/err" ] || fail "ufw purged: $(cat "$work/err")"
[ "$(ls "$grants")" = lock ] || fail "ufw purged: still remembered: $(ls "$grants")"
# Allowed without ufw, which is installed later, or anew: the rules are added, once.
: >"$work/home-one/$mark"
helper one && helper --check || fail 'no firewall, --check'
on one 'no firewall, --check'
path=
helper --check && helper --check || fail 'a new firewall, --check'
opened 'a new firewall'
[ "$(cat "$grants/rules" | wc -l)" -eq 6 ] || fail "a new firewall: remembered: $(cat "$grants/rules")"
on one 'a new firewall'
# What an administrator closed since stays closed: one rule, then all.
grep -v 'from 10\.0\.0\.0/8 ' "$work/rules" >"$work/fewer"
[ "$(wc -l <"$work/fewer")" -eq $(($(wc -l <"$work/rules") - 1)) ] || fail 'the test did not take one rule out'
cp "$work/fewer" "$work/rules"
helper --check || fail '--check, one rule closed by hand'
cmp "$work/fewer" "$work/rules" || fail '--check opened again what an administrator closed'
: >"$work/rules"
helper --check || fail '--check, all rules closed by hand'
[ ! -s "$work/rules" ] || fail "--check opened again what an administrator closed: $(cat "$work/rules")"
# Turned off and on again, everything is there.
helper --remove one && helper one || fail 'off and on after the rules were closed by hand'
opened 'off and on after the rules were closed by hand'
helper --remove one || fail 'off after that'
closed 'off after that'
path=$bare
helper one || fail 'no firewall, allowed again'
path=
refuses=fe80::/10
if helper --check; then fail '--check passed though a rule was refused'; fi
refuses=
on one 'a rule was refused'
helper --remove one || fail 'a new firewall, --remove'
closed 'a new firewall, off'
rm "$work/home-one/$mark"
if helper --check one; then fail '--check: accepted a user'; fi
echo 'PASS: without the firewall KDE Connect still asks and says so, and the rules fit when it is back'
# With it in /usr/sbin, which is not in a user's PATH, the wrapper sees it.
mkdir -p "$machine/usr/sbin"
ln -s "$wbin/ufw" "$machine/usr/sbin/ufw"
path=$bare
wrap one 1 0
said one "Vesper's firewall lets devices on local networks" 'the firewall is in /usr/sbin'
# And so does the helper, from a root shell with a user's PATH.
helper one || fail 'the firewall is in /usr/sbin: kdeconnect-allow'
opened 'the firewall is in /usr/sbin'
helper --remove one || fail 'the firewall is in /usr/sbin: --remove'
closed 'the firewall is in /usr/sbin'
path=
rm "$machine/usr/sbin/ufw"

echo 'PASS: kdeconnect-allow is root only, local networks only, all or nothing, and removes only its own rules'

# --- The files behind the rest. ---
# The way to turn it off that the question names: a right-click in the launcher.
app=$kdeconnect/usr/share/applications/org.kde.kdeconnect.app.desktop
[ "$(grep '^Actions=' "$app")" = 'Actions=VesperOff;' ] && [ "$(tail -n 3 "$app")" = '[Desktop Action VesperOff]
Name=Turn Off KDE Connect
Exec=vesper-kdeconnect --off' ] || fail "$app has no Turn Off action"
for name in app sms; do
	grep -qx "TryExec=kdeconnect-$name" "$kdeconnect/usr/share/applications/org.kde.kdeconnect.$name.desktop" ||
		fail "the $name entry would stay in the launcher without KDE Connect"
done
profile=$kdeconnect/etc/ufw/applications.d/vesper-kdeconnect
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
