#!/bin/sh
# The owner's desktop defaults of 2026-12-21: hook 0170 (Welcome Center removed,
# Discover's first check delayed, KDE Connect's launcher entry), vesper-kdeconnect and
# kdeconnect-allow (asked once, local networks only), and the files that set the rest
# (KDE Connect's autostart off, hidden files shown in Dolphin, Haruna and Elisa).
set -eu

cd "$(dirname "$0")/.."
repo=$PWD
inc=$repo/config/includes.chroot
hook=$repo/config/hooks/live/0170-desktop-defaults.hook.chroot
wrapper=$inc/usr/local/bin/vesper-kdeconnect
allow=$inc/usr/lib/vesper/kdeconnect-allow
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

for f in "$hook" "$wrapper" "$allow"; do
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
chmod +x "$bin"/*

# make_root NAME: a root with Discover's notifier and KDE Connect's entry as trixie ships
# them (with a translation and a desktop action).
make_root() {
	r=$work/$1
	mkdir -p "$r/etc/xdg/autostart" "$r/usr/share/applications" "$r/usr/bin"
	for prog in kdialog pkexec; do printf '#!/bin/sh\n' >"$r/usr/bin/$prog"; chmod +x "$r/usr/bin/$prog"; done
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
# Twice: the same result.
cp "$notifier" "$work/notifier.1"
cp "$copy" "$work/copy.1"
run_hook good || fail 'second run failed'
cmp -s "$notifier" "$work/notifier.1" || fail 'second run changed the notifier entry'
cmp -s "$copy" "$work/copy.1" || fail 'second run changed the KDE Connect entry'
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

root=$(make_root no-delay)
sed -i.bak 's/ --check-delay 20//' "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-delay; then fail 'hook passed though the notifier has no --check-delay to change'; fi
grep -q 'no --check-delay 300' "$work/no-delay.err" || fail 'no message for the notifier'

root=$(make_root no-notifier)
rm "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
if run_hook no-notifier; then fail 'hook passed without the notifier entry'; fi

for prog in kdialog pkexec; do
	root=$(make_root "no-$prog")
	rm "$root/usr/bin/$prog"
	if run_hook "no-$prog"; then fail "hook passed without /usr/bin/$prog"; fi
	grep -q "missing /usr/bin/$prog" "$work/no-$prog.err" || fail "no message for a missing $prog"
done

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

# --- vesper-kdeconnect, with fake kdialog, pkexec and app. ---
wbin=$work/wbin
mkdir -p "$wbin"
cat >"$wbin/kdialog" <<'SH'
#!/bin/sh
echo "kdialog $*" >>"$FAKE_LOG"
case $* in *--yesno*) exit "$FAKE_ANSWER" ;; esac
SH
cat >"$wbin/pkexec" <<'SH'
#!/bin/sh
echo "pkexec $*" >>"$FAKE_LOG"
exit "$FAKE_PKEXEC"
SH
cat >"$wbin/fake-app" <<'SH'
#!/bin/sh
echo "app $*" >>"$FAKE_LOG"
SH
chmod +x "$wbin"/*

# wrap NAME ANSWER PKEXEC: run the wrapper as user NAME (0 = Allow, 1 = Not Now).
wrap() {
	h=$work/home-$1
	mkdir -p "$h/.config/autostart"
	HOME=$h XDG_CONFIG_HOME='' XDG_STATE_HOME='' PATH="$wbin:$PATH" FAKE_LOG=$h/log FAKE_ANSWER=$2 \
		FAKE_PKEXEC=$3 VESPER_KDECONNECT_APP=fake-app sh "$wrapper" --device x
}
asked() { [ -e "$work/home-$1/.local/state/vesper/kdeconnect-firewall-asked" ]; }
override() { echo "$work/home-$1/.config/autostart/org.kde.kdeconnect.daemon.desktop"; }
skel_override=$inc/etc/skel/.config/autostart/org.kde.kdeconnect.daemon.desktop

# Allow, and the admin prompt succeeds.
mkdir -p "$work/home-allow/.config/autostart"
cp "$skel_override" "$(override allow)"
wrap allow 0 0 || fail 'allow: wrapper failed'
grep -qx 'pkexec /usr/lib/vesper/kdeconnect-allow' "$work/home-allow/log" || fail 'allow: kdeconnect-allow not run through pkexec'
asked allow || fail 'allow: not marked as asked'
[ ! -e "$(override allow)" ] || fail "allow: Vesper's autostart override was not removed"
[ "$(tail -n 1 "$work/home-allow/log")" = 'app --device x' ] || fail 'allow: app not run last with its arguments'
# Asked once only.
: >"$work/home-allow/log"
wrap allow 0 0 || fail 'allow: second run failed'
[ "$(cat "$work/home-allow/log")" = 'app --device x' ] || fail "allow: second run did more than open the app: $(cat "$work/home-allow/log")"

# Allow, but the admin prompt is cancelled: asked again next time, nothing removed.
mkdir -p "$work/home-cancel/.config/autostart"
cp "$skel_override" "$(override cancel)"
wrap cancel 0 126 || fail 'cancel: wrapper failed'
asked cancel && fail 'cancel: marked as asked though the firewall was not changed'
[ -e "$(override cancel)" ] || fail 'cancel: autostart override removed'
grep -q 'kdialog .*--sorry' "$work/home-cancel/log" || fail 'cancel: no message that nothing changed'
[ "$(tail -n 1 "$work/home-cancel/log")" = 'app --device x' ] || fail 'cancel: app not opened'

# Not Now: not asked again, no admin prompt, override kept.
mkdir -p "$work/home-no/.config/autostart"
cp "$skel_override" "$(override no)"
wrap no 1 0 || fail 'no: wrapper failed'
grep -q pkexec "$work/home-no/log" && fail 'no: pkexec run'
asked no || fail 'no: not marked as asked'
[ -e "$(override no)" ] || fail 'no: autostart override removed'
[ "$(tail -n 1 "$work/home-no/log")" = 'app --device x' ] || fail 'no: app not opened'

# The dialog didn't run (kdialog failed): nothing recorded, no admin prompt, app opened.
mkdir -p "$work/home-broken/.config/autostart"
wrap broken 254 0 || fail 'broken: wrapper failed'
asked broken && fail 'broken: marked as asked though the dialog never ran'
grep -q pkexec "$work/home-broken/log" && fail 'broken: pkexec run'
[ "$(tail -n 1 "$work/home-broken/log")" = 'app --device x' ] || fail 'broken: app not opened'

# A user's own autostart file of that name is left alone.
mkdir -p "$work/home-own/.config/autostart"
printf '[Desktop Entry]\nHidden=true\n' >"$(override own)"
wrap own 0 0 || fail 'own: wrapper failed'
[ -e "$(override own)" ] || fail "own: the user's own autostart file was removed"
echo 'PASS: vesper-kdeconnect asks once, opens the firewall only through pkexec, always opens the app'

# --- kdeconnect-allow, with fake id and ufw. ---
abin=$work/abin
mkdir -p "$abin"
printf '#!/bin/sh\n[ "$1" = -u ] && echo "$FAKE_UID"\n' >"$abin/id"
printf '#!/bin/sh\necho "$*" >>"$FAKE_LOG"\n' >"$abin/ufw"
chmod +x "$abin"/*
if PATH="$abin:$PATH" FAKE_UID=1000 FAKE_LOG=$work/ufw.log sh "$allow" 2>/dev/null; then
	fail 'kdeconnect-allow ran as a normal user'
fi
[ ! -e "$work/ufw.log" ] || fail 'kdeconnect-allow called ufw as a normal user'
PATH="$abin:$PATH" FAKE_UID=0 FAKE_LOG=$work/ufw.log sh "$allow" || fail 'kdeconnect-allow failed as root'
expected="allow from 10.0.0.0/8 to any app KDE Connect
allow from 172.16.0.0/12 to any app KDE Connect
allow from 192.168.0.0/16 to any app KDE Connect
allow from 169.254.0.0/16 to any app KDE Connect
allow from fe80::/10 to any app KDE Connect
allow from fd00::/8 to any app KDE Connect"
[ "$(cat "$work/ufw.log")" = "$expected" ] || fail "ufw rules were:
$(cat "$work/ufw.log")"
grep -q 'from any\|0\.0\.0\.0/0\|::/0' "$work/ufw.log" && fail 'kdeconnect-allow opened the ports to every address'
printf '#!/bin/sh\nexit 1\n' >"$abin/ufw"
if PATH="$abin:$PATH" FAKE_UID=0 sh "$allow" 2>/dev/null; then fail 'kdeconnect-allow passed though ufw failed'; fi
echo 'PASS: kdeconnect-allow is root only and allows private and link-local networks only'

# --- The files behind the rest. ---
profile=$inc/etc/ufw/applications.d/vesper-kdeconnect
[ "$(head -n 1 "$profile")" = '[KDE Connect]' ] || fail "$profile: the profile is not named KDE Connect"
grep -qx 'ports=1714:1764/tcp|1714:1764/udp' "$profile" || fail "$profile: wrong ports"
grep -qx 'Hidden=true' "$skel_override" || fail "$skel_override: autostart not turned off"
grep -qx 'X-Vesper-Default=true' "$skel_override" || fail "$skel_override: not marked as Vesper's"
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
echo 'PASS: KDE Connect profile and autostart, Dolphin hidden files, Haruna and Elisa'
