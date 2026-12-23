#!/bin/sh
# Brave Origin on first use: the image hook, the service's installer, the command, the
# launcher entry, the permission and the icon. Fake apt-get, dpkg, qml6 and systemctl;
# nothing on this machine is installed or started. All writes go to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
inc=$repo/config/includes.chroot
hook=config/hooks/live/0250-brave.hook.chroot
installer=$inc/usr/lib/vesper/browser-install
cmd=$inc/usr/local/bin/vesper-browser

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
same() { # GOT WANT WHAT
	[ "$1" = "$2" ] || fail "$3: expected [$2], got [$1]"
}

# ---- the image hook (it works on absolute paths, so it is read, not run) ----
code=$(sed 's/^[[:space:]]*#.*//' "$hook")
has() { printf '%s\n' "$code" | grep -Eq -- "$1" || fail "hook: $2"; }
has '^apt-get purge -y firefox-esr konqueror$' 'must purge Firefox and Konqueror'
has '^for other in firefox-esr konqueror brave-origin brave-browser; do$' 'must check that no browser is left'
has "= 'brave-keyring brave-origin ' \]" 'must check that the first use downloads only Brave'
if printf '%s\n' "$code" | grep -E 'apt-get .*install' | grep -v -- ' -s ' | grep -q 'brave'; then
	fail 'hook: Brave must not be installed in the image'
fi
if grep -rhv '^[[:space:]]*#' config/package-lists | grep -qi 'brave'; then
	fail 'package lists: Brave must not be installed in the image'
fi

# ---- the installer the service runs ----
bin=$work/bin
mkdir -p "$bin"
# apt-get: writes its arguments to calls, then does what $FAKE/plan's next line says.
#   ok | offline | server | space | lock | deps (needs Debian's lists) | broken
cat >"$bin/apt-get" <<'FAKE'
#!/bin/sh
action=
for a in "$@"; do case $a in update) action=update ;; install) action=${action:-install} ;; --download-only) action=download ;; esac; done
echo "$action $*" >>"$FAKE/calls"
# As the real one: progress on descriptor 3 only when asked for.
case " $* " in *' APT::Status-Fd=3 '*) ;; *) exec 3>/dev/null ;; esac
step=$(sed -n 1p "$FAKE/plan"); sed 1d "$FAKE/plan" >"$FAKE/plan.new"; mv "$FAKE/plan.new" "$FAKE/plan"
if [ "$action" = update ]; then
	echo 'dlstatus:1:50.0:Retrieving file 1 of 1' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.update"
fi
case ${step:-ok} in
ok) ;;
offline) echo "E: Failed to fetch https://x  Could not resolve 'x'" >&2; exit 100 ;;
server) echo "E: The repository 'https://x stable Release' is not signed." >&2; exit 100 ;;
space) echo "E: You don't have enough free space in /var/cache/apt/archives/." >&2; exit 100 ;;
lock) echo 'E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1 (x)' >&2; exit 100 ;;
deps) echo 'E: Unable to correct problems, you have held broken packages.' >&2; exit 100 ;;
broken) echo 'E: Sub-process /usr/bin/dpkg returned an error code (1)' >&2; exit 100 ;;
esac
case $action in
download)
	echo 'dlstatus:1:42.7:Retrieving file 1 of 2 (3s remaining)' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.download" ;;
install)
	echo 'pmstatus:brave-origin:61.5:Unpacking brave-origin' >&3
	echo 'pmstatus:libfoo:amd64:nonsense' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.install"
	mkdir -p "$VESPER_ROOT/usr/bin"; : >"$VESPER_ROOT/usr/bin/brave-origin-stable"
	chmod +x "$VESPER_ROOT/usr/bin/brave-origin-stable"
	echo installed >"$FAKE/brave-origin.state" ;;
esac
FAKE
cat >"$bin/dpkg-query" <<'FAKE'
#!/bin/sh
for package in "$@"; do :; done
cat "$FAKE/$package.state" 2>/dev/null
FAKE
cat >"$bin/dpkg" <<'FAKE'
#!/bin/sh
case $1 in
--audit) cat "$FAKE/audit" 2>/dev/null; exit 0 ;;
--configure) : >"$FAKE/audit" ;;
esac
echo "dpkg $*" >>"$FAKE/calls"
FAKE
chmod +x "$bin"/*

# setup NAME PLAN...: a fresh root; apt-get answers with PLAN, one word per call.
setup() {
	FAKE=$work/$1
	root=$FAKE/root
	shift
	mkdir -p "$FAKE/run" "$root/usr/share/keyrings" "$root/usr/share/vesper/browser" "$root/var/cache/apt/archives" \
		"$root/usr/lib/vesper" "$root/usr/local/share/applications" "$root/etc/alternatives"
	cp "$inc/usr/lib/vesper/browser-entry" "$root/usr/lib/vesper/"
	echo key >"$root/usr/share/keyrings/brave-browser-archive-keyring.gpg"
	echo key >"$root/usr/share/vesper/browser/brave-browser-archive-keyring.gpg"
	: >"$FAKE/calls"
	: >"$FAKE/plan"
	for word in "$@"; do echo "$word" >>"$FAKE/plan"; done
	export FAKE
}
run_installer() {
	status=0
	PATH="$bin:$PATH" VESPER_ROOT="$root" RUNTIME_DIRECTORY="$FAKE/run" INVOCATION_ID=run1 VESPER_LOCK_WAIT=0 \
		sh "$installer" "$@" >"$FAKE/out" 2>&1 || status=$?
}
state() { cat "$FAKE/run/status"; }
actions() { cut -d ' ' -f 1 "$FAKE/calls" | tr '\n' ' '; }

setup fresh
: >"$root/var/cache/apt/archives/brave-origin_1_amd64.deb"
: >"$root/var/cache/apt/archives/other_1_amd64.deb"
run_installer
same "$status" 0 'fresh install: exit status'
same "$(state)" 'run1 done' 'fresh install: final status'
same "$(actions)" 'update download install ' 'fresh install: steps'
same "$(cat "$FAKE/seen.update")" 'run1 prepare' 'fresh install: reading the list must not show as a download'
same "$(cat "$FAKE/seen.download")" 'run1 download 42' 'fresh install: download progress'
same "$(cat "$FAKE/seen.install")" 'run1 install 61' 'fresh install: install progress (nonsense ignored)'
grep '^update' "$FAKE/calls" | grep -q "Dir::Etc::SourceList=$root/etc/apt/sources.list.d/brave-browser-release.sources" ||
	fail 'fresh install: must read only the list from Brave'
grep '^update' "$FAKE/calls" | grep -q 'APT::Update::Error-Mode=any' || fail 'fresh install: a failed update must count'
grep '^update' "$FAKE/calls" | grep -q 'Dir::Etc::SourceParts=/dev/null' || fail 'fresh install: the first update must leave out the other lists'
for step in download install; do
	grep "^$step" "$FAKE/calls" | grep -q ' brave-origin$' || fail "fresh install: $step must name brave-origin and nothing after it"
	grep "^$step" "$FAKE/calls" | grep -q -- ' --no-install-recommends ' || fail "fresh install: $step must not bring recommended packages"
done
grep '^install' "$FAKE/calls" | grep -q -- ' --no-download ' || fail 'fresh install: the install step must use what was downloaded'
! grep -Eiq 'allow-(unauthenticated|insecure)|force-yes|trusted=yes' "$FAKE/calls" "$installer" || fail 'signature checks must stay on'
[ ! -e "$root/var/cache/apt/archives/brave-origin_1_amd64.deb" ] || fail "fresh install: Brave's download is left behind"
[ -e "$root/var/cache/apt/archives/other_1_amd64.deb" ] || fail 'fresh install: deleted another package'

run_installer
same "$(state) $status" 'run1 done 0' 'already installed'
same "$(actions)" 'update download install ' 'already installed: must not call apt again'

for case in 'offline offline' 'server server' 'space space'; do
	set -- $case
	setup "update-$1" "$1"
	run_installer
	same "$(state)" "run1 failed $2" "update fails ($1)"
	same "$status" 1 "update fails ($1): exit status"
	same "$(actions)" 'update ' "update fails ($1): must stop there"
done

setup download-offline ok offline
run_installer
same "$(state)|$(actions)" 'run1 failed offline|update download ' 'network lost during the download'
setup download-space ok space
run_installer
same "$(state)" 'run1 failed space' 'disk full during the download'
setup new-dependency ok deps
run_installer
same "$(state)|$(actions)" 'run1 done|update download update download install ' 'a dependency the image lacks'
grep '^update' "$FAKE/calls" | sed -n 2p | grep -q SourceList && fail 'a dependency the image lacks: the second update must read every list'
setup install-broken ok ok broken
run_installer
same "$(state)|$status" 'run1 failed install|1' 'dpkg fails'

setup locked lock lock ok
run_installer
same "$(state)|$(actions)" 'run1 done|update update update download install ' 'waits for the lock'
same "$(cat "$FAKE/seen.update")" 'run1 wait' 'waits for the lock: the window is told'

setup nokey
rm "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg"
run_installer
same "$(cat "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg" 2>/dev/null)" key 'the signing key comes back'
same "$(state)" 'run1 done' 'the signing key comes back: status'

setup cut-short
echo half-installed >"$FAKE/brave-keyring.state"
echo half-configured >"$FAKE/brave-origin.state"
echo 'packages are in a mess' >"$FAKE/audit"
run_installer
same "$(grep '^dpkg' "$FAKE/calls" | tr '\n' '|')" \
	'dpkg --remove --force-remove-reinstreq brave-origin|dpkg --remove --force-remove-reinstreq brave-keyring|dpkg --configure -a|' \
	'after an install cut short: repairs first'
same "$(state)" 'run1 done' 'after an install cut short: status'

# --stopped: only a run that didn't say how it ended becomes a failure.
for case in 'run1 install 40|run1 failed install' 'run1 done|run1 done' 'run1 failed offline|run1 failed offline' \
	'older done|run1 failed install'; do
	setup "stopped-$(echo "$case" | tr -dc a-z0-9)"
	echo "${case%%|*}" >"$FAKE/run/status"
	run_installer --stopped
	same "$(state)" "${case#*|}" "--stopped after \"${case%%|*}\""
	same "$(actions)" '' '--stopped must not call apt'
done

# ---- the command ----
cat >"$bin/brave" <<'FAKE'
#!/bin/sh
{ printf 'brave'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >>"$FAKE/ran"
if { true >&9; } 2>/dev/null; then echo 'brave has the lock' >>"$FAKE/ran"; fi
FAKE
cat >"$bin/qml6" <<'FAKE'
#!/bin/sh
echo "window $* xhr=${QML_XHR_ALLOW_FILE_READ:-}" >>"$FAKE/ran"
if { true >&9; } 2>/dev/null; then echo 'the window has the lock' >>"$FAKE/ran"; fi
[ ! -e "$FAKE/second" ] || printf '%s\n' "$(cat "$FAKE/second")" >>"$XDG_RUNTIME_DIR/vesper-browser.links"
[ ! -e "$FAKE/installs" ] || { cp "$FAKE_BRAVE" "$FAKE/brave"; }
exit "$(cat "$FAKE/window.exit")"
FAKE
cat >"$bin/systemctl" <<'FAKE'
#!/bin/sh
cat "$FAKE/unit.state"
FAKE
printf '#!/bin/sh\n[ ! -e "$FAKE/locked" ]\n' >"$bin/flock"
mkdir "$work/lib"
printf '#!/bin/sh\necho "raise $*" >>"$FAKE/ran"\n' >"$work/lib/raise-window"
chmod +x "$bin"/* "$work/lib/raise-window"
command_case() { # NAME: a fresh state, not installed, window closes with 10 and installs
	setup "$1"
	: >"$FAKE/ran"
	echo inactive >"$FAKE/unit.state"
	echo 10 >"$FAKE/window.exit"
	: >"$FAKE/installs"
}
open() {
	status=0
	PATH="$bin:$PATH" FAKE_BRAVE="$bin/brave" VESPER_BRAVE="$FAKE/brave" VESPER_QML=/w/Main.qml VESPER_LIB="$work/lib" \
		VESPER_STATUS="$FAKE/run/status" XDG_RUNTIME_DIR="$FAKE/run" sh "$cmd" "$@" >"$FAKE/out" 2>&1 || status=$?
}

command_case installed
cp "$bin/brave" "$FAKE/brave"
open 'https://a.example/?q=1 2&x=$HOME' --incognito
same "$(cat "$FAKE/ran")" 'brave [https://a.example/?q=1 2&x=$HOME] [--incognito]' 'installed: opens Brave directly, arguments untouched'

command_case first
echo 'oldrun failed offline' >"$FAKE/run/status"
printf '%s\n' 'https://b.example/late' >"$FAKE/second"
open 'https://a.example/?q=1&x=$HOME'
same "$(cat "$FAKE/ran")" 'window /w/Main.qml -- --stale=oldrun xhr=1
brave [https://a.example/?q=1&x=$HOME] [https://b.example/late]' 'first use: window, then Brave with every link'
[ ! -e "$FAKE/run/vesper-browser.links" ] || fail 'first use: the links stay behind'

command_case nolink
open
same "$(tail -n 1 "$FAKE/ran")" brave 'first use without a link'

command_case closed
echo 0 >"$FAKE/window.exit"
open https://a.example/
same "$(grep -c brave "$FAKE/ran" || :)|$status" '0|0' 'window closed: Brave must not open'

command_case unpacking
cp "$bin/brave" "$FAKE/brave"
echo activating >"$FAKE/unit.state"
echo 'thisrun install 50' >"$FAKE/run/status"
open
same "$(head -n 1 "$FAKE/ran")" 'window /w/Main.qml -- --stale= xhr=1' 'half installed: shows the window, with the running progress'

command_case linebreak
open 'https://a.example/x
--gpu-launcher=calc' https://b.example/
same "$(tail -n 1 "$FAKE/ran")" 'brave [https://b.example/]' 'a link with a line break must not become an option'

command_case second
: >"$FAKE/locked"
open https://c.example/
same "$(cat "$FAKE/ran")|$(cat "$FAKE/run/vesper-browser.links")" \
	'raise org.vesper.browser.qml|https://c.example/' 'second start: adds its link and raises the window'

# ---- names that must agree ----
entry=$inc/usr/local/share/applications/brave-origin.desktop
grep -qx 'Exec=vesper-browser %U' "$entry" || fail 'the launcher entry must run vesper-browser with its links'
for file in etc/xdg/kdeglobals etc/xdg/mimeapps.list; do
	grep -q '=brave-origin\.desktop' "$inc/$file" || fail "$file must name brave-origin.desktop"
done
for type in $(sed -n 's/=brave-origin\.desktop.*//p' "$inc/etc/xdg/mimeapps.list"); do
	grep '^MimeType=' "$entry" | grep -qF "$type;" || fail "the launcher entry must accept $type"
done
domain=$(sed -n 's/.*Qt\.application\.domain = "\(.*\)";/\1/p' "$inc/usr/share/vesper/browser/Main.qml")
same "$domain" browser.vesper.org 'the window: domain'
[ -f "$inc/usr/share/applications/org.vesper.browser.qml.desktop" ] || fail 'the window has no desktop file'
unit="vesper-browser-install.service"
for file in usr/share/vesper/browser/Main.qml usr/local/bin/vesper-browser usr/share/polkit-1/rules.d/50-vesper-browser.rules; do
	grep -q "$unit" "$inc/$file" || fail "$file must name $unit"
done
grep -qx 'ExecStart=/usr/lib/vesper/browser-install' "$inc/usr/lib/systemd/system/$unit" || fail "$unit must run the installer with no arguments"
! grep -q '^\[Install\]' "$inc/usr/lib/systemd/system/$unit" || fail "$unit must not be startable at boot"
for line in 'ExecStopPost=/usr/lib/vesper/browser-install --stopped' 'RuntimeDirectory=vesper-browser' \
	'RuntimeDirectoryPreserve=yes' 'StartLimitIntervalSec=0' 'Type=oneshot'; do
	grep -qx -- "$line" "$inc/usr/lib/systemd/system/$unit" || fail "$unit must have $line"
done
# The rule is safe only while a unit of that name exists: the build must check for both.
for file in "/usr/lib/systemd/system/$unit" /usr/share/polkit-1/rules.d/50-vesper-browser.rules; do
	has "$file" "must check that $file is in the image"
done

# The launcher entry: gone once Brave is there; back when no browser is left.
grep -qF 'DPkg::Post-Invoke { "[ ! -x /usr/lib/vesper/browser-entry ] || /usr/lib/vesper/browser-entry || true"; };' \
	"$inc/etc/apt/apt.conf.d/90vesper-browser" || fail 'apt must run browser-entry after every change'
entry_case() { # NAME BRAVE(yes/no) ENTRY(yes/no) X-WWW-BROWSER WANT(yes/no)
	setup "entry-$1"
	ours=$root/usr/local/share/applications/brave-origin.desktop
	echo stand-in >"$root/usr/share/vesper/browser/brave-origin.desktop"
	mkdir -p "$root/usr/bin"
	if [ "$2" = yes ]; then : >"$root/usr/bin/brave-origin-stable"; chmod +x "$root/usr/bin/brave-origin-stable"; fi
	if [ "$3" = yes ]; then echo stand-in >"$ours"; fi
	[ -z "$4" ] || ln -s "$4" "$root/etc/alternatives/x-www-browser"
	VESPER_ROOT="$root" sh "$inc/usr/lib/vesper/browser-entry" 2>/dev/null || fail "browser-entry fails ($1)"
	if [ -e "$ours" ]; then got=yes; else got=no; fi
	same "$got" "$5" "launcher entry ($1)"
}
vesper=/usr/local/bin/vesper-browser
entry_case fresh no yes $vesper yes
entry_case installed yes yes /usr/bin/brave-origin-stable no
entry_case still-installed yes no /usr/bin/brave-origin-stable no
entry_case removed no no $vesper yes
entry_case other-browser no no /usr/bin/firefox-esr no
entry_case during-the-build no no '' no

# A failed install took the entry away; the next run, still without Brave, brings it back.
setup repaired offline
echo stand-in >"$root/usr/share/vesper/browser/brave-origin.desktop"
ln -s $vesper "$root/etc/alternatives/x-www-browser"
echo half-installed >"$FAKE/brave-origin.state"
run_installer
[ -e "$root/usr/local/share/applications/brave-origin.desktop" ] || fail 'the launcher entry must come back after a failed install'

# ---- the permission: that unit, starting it, someone at the computer; nothing else ----
if command -v node >/dev/null 2>&1; then
	node - "$inc/usr/share/polkit-1/rules.d/50-vesper-browser.rules" <<'JS' || fail 'the polkit rule'
let rule;
global.polkit = { addRule: f => { rule = f; }, Result: { YES: "yes" } };
eval(require("fs").readFileSync(process.argv[2], "utf8"));
const ask = (id, unit, verb, local, active) =>
    rule({ id, lookup: key => ({ unit, verb })[key] }, { local, active });
const manage = "org.freedesktop.systemd1.manage-units", unit = "vesper-browser-install.service";
const cases = [
    [[manage, unit, "start", true, true], "yes"],
    [[manage, unit, "stop", true, true], undefined],
    [[manage, unit, "restart", true, true], undefined],
    [[manage, "ssh.service", "start", true, true], undefined],
    [[manage, unit, "start", false, true], undefined],
    [[manage, unit, "start", true, false], undefined],
    [["org.freedesktop.policykit.exec", unit, "start", true, true], undefined],
];
for (const [args, want] of cases)
    if (ask(...args) !== want) { console.error("wrong answer for", args); process.exit(1); }
JS
else
	echo 'SKIP: the polkit rule (no node)'
fi

# ---- the icon ----
python3 -I - "$inc/usr/share/vesper/icons/brave-origin.svg" <<'PY' || fail 'the icon'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
tags = {e.tag.split('}')[1] for e in root.iter()}
assert tags == {'svg', 'g', 'path'}, f'only plain shapes, no picture or glow: {tags}'
colors = set()
for e in root.iter():
    colors |= {e.get(k) for k in ('fill', 'stroke')} - {None, 'none'}
    assert not any(k in e.attrib for k in ('opacity', 'fill-opacity', 'filter', 'style')), e.attrib
assert colors == {'#0f0f0f', '#fff'}, f'black and white only: {colors}'
assert root.get('viewBox') == '0 0 64 64', 'the size of the icons in Fluent'
PY
icons=config/hooks/live/0155-icons.hook.chroot
grep -q '^install -m 0644 "\$brave" /usr/share/icons/Fluent/scalable/apps/brave-origin.svg$' "$icons" ||
	fail 'the icon hook must put the icon in Fluent'

[ "$failures" = 0 ] || exit 1
echo 'browser_test: ok'
