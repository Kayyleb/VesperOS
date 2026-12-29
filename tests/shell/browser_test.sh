#!/bin/sh
# browser_test.sh
#
# Brave Origin on first use: the image hook, the service's installer, the command, the
# launcher entry, the permission and the icon. Fake apt-get, dpkg, qml6 and systemctl;
# nothing on this machine is installed or started. All writes go to a temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
inc=$repo/src/vesper-browser
hook=config/hooks/live/0250-brave.hook.chroot
installer=$inc/usr/lib/vesper/browser-install
cmd=$inc/usr/bin/vesper-browser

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
# "check" takes a line only if that is lock; overtaken is a lock that it doesn't see coming. $FAKE/NAME.state is what dpkg says of a package.
cat >"$bin/apt-get" <<'FAKE'
#!/bin/sh
# apt-get download NAME, into this folder: not a package that came from a file.
for last in "$@"; do :; done
case " $* " in *' download '*)
	[ ! -e "$FAKE/$last.nosource" ] || { echo "E: Can't find a source to download version '1' of '$last'" >&2; exit 100; }
	case $* in *--print-uris*) ;; *) echo "fetch $last" >>"$FAKE/calls"; : >"${last}_1_all.deb" ;; esac
	exit 0 ;;
esac
action=
for a in "$@"; do case $a in update) action=update ;; check) action=check ;; install) action=${action:-install} ;; --download-only) action=download ;; --reinstall) action=reinstall ;; esac; done
echo "$action $*" >>"$FAKE/calls"
# As the real one: progress on descriptor 3 only when asked for.
case " $* " in *' APT::Status-Fd=3 '*) ;; *) exec 3>/dev/null ;; esac
for a in "$@"; do case $a in Dir::Etc::Preferences=*) cp "${a#*=}" "$FAKE/preferences.$action" ;; esac; done
step=$(sed -n 1p "$FAKE/plan")
if [ "$action" = check ]; then
	ls "$VESPER_ROOT/var/lib/vesper" >"$FAKE/seen.note.waiting"
	cp "$FAKE/run/status" "$FAKE/seen.check" 2>/dev/null
	[ "$step" = lock ] || exit 0
fi
sed 1d "$FAKE/plan" >"$FAKE/plan.new"; mv "$FAKE/plan.new" "$FAKE/plan"
if [ "$action" = update ]; then
	echo 'dlstatus:1:50.0:Retrieving file 1 of 1' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.update"
fi
case ${step:-ok} in
ok) ;;
offline) echo "E: Failed to fetch https://x  Could not resolve 'x'" >&2; exit 100 ;;
server) echo "E: The repository 'https://x stable Release' is not signed." >&2; exit 100 ;;
space) echo "E: You don't have enough free space in /var/cache/apt/archives/." >&2; exit 100 ;;
lock | overtaken) echo 'E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1 (x)' >&2; exit 100 ;;
deps) echo 'E: Unable to correct problems, you have held broken packages.' >&2; exit 100 ;;
broken)
	if [ "$action" = install ]; then echo half-configured >"$FAKE/brave-origin.state"; echo triggers-pending >"$FAKE/menus.state"; fi
	echo 'E: Sub-process /usr/bin/dpkg returned an error code (1)' >&2; exit 100 ;;
esac
case $action in
reinstall) # the packages named, and what was waiting for them
	for f in "$FAKE"/*.nosource; do
		[ -e "$f" ] || continue
		package=$(basename "$f" .nosource)
		! grep -qx half-installed "$FAKE/$package.state" || { echo "E: The package $package needs to be reinstalled, but I can't find an archive for it." >&2; exit 100; }
	done
	for package in "$@"; do
		"$(dirname "$0")/ask" "$package" "$*" || exit 100
		[ ! -e "$FAKE/$package.state" ] || echo installed >"$FAKE/$package.state"
	done ;;
download)
	[ ! -e "$FAKE/on.download" ] || . "$FAKE/on.download"
	echo 'dlstatus:1:42.7:Retrieving file 1 of 2 (3s remaining)' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.download" ;;
install)
	echo 'pmstatus:brave-origin:61.5:Unpacking brave-origin' >&3
	echo 'pmstatus:libfoo:amd64:nonsense' >&3
	sleep 0.3; cp "$FAKE/run/status" "$FAKE/seen.install"
	ls "$VESPER_ROOT/var/lib/vesper" >"$FAKE/seen.note"
	cp "$FAKE/synced" "$FAKE/seen.synced"
	mkdir -p "$VESPER_ROOT/usr/bin"; : >"$VESPER_ROOT/usr/bin/brave-origin-stable"
	chmod +x "$VESPER_ROOT/usr/bin/brave-origin-stable"
	echo installed >"$FAKE/brave-origin.state"; echo installed >"$FAKE/brave-keyring.state" ;;
esac
FAKE
cat >"$bin/dpkg-query" <<'FAKE'
#!/bin/sh
[ ! -e "$FAKE/dpkg-query.fails" ] || { echo 'dpkg-query: error: cannot read' >&2; exit 2; }
case $2 in
'-f=${db:Status-Status}') cat "$FAKE/$3.state" 2>/dev/null ;;
'-f=${db:Status-Status} ${binary:Package}\n')
	echo 'installed dpkg'
	echo 'config-files gone'
	for f in "$FAKE"/*.state; do [ ! -e "$f" ] || printf '%s %s\n' "$(cat "$f")" "$(basename "$f" .state)"; done ;;
*) echo "dpkg-query $*" >>"$FAKE/unexpected"; exit 9 ;;
esac
FAKE
# ask PACKAGE OPTIONS: with $FAKE/PACKAGE.question, dpkg asks about a changed settings file,
# unless told to keep it. Without an answer it fails.
cat >"$bin/ask" <<'FAKE'
#!/bin/sh
[ -e "$FAKE/$1.question" ] || exit 0
case $2 in *--force-confdef*--force-confold*) echo kept >"$FAKE/$1.question"; exit 0 ;; esac
echo "*** $1.conf (Y/I/N/O/D/Z) [default=N] ?"
read -r answer || { echo "dpkg: error: end of file on stdin at conffile prompt" >&2; exit 1; }
echo "$answer" >"$FAKE/$1.question"
FAKE
# dpkg: --configure sets up what is unpacked (not half-installed), except what is in
# $FAKE/NAME.stuck; --remove takes a package away.
cat >"$bin/dpkg" <<'FAKE'
#!/bin/sh
echo "dpkg $*" >>"$FAKE/calls"
options=$*
while case $1 in --force-conf*) true ;; *) false ;; esac; do shift; done
case $1 in
--unpack)
	shift
	for f in "$@"; do package=$(basename "$f" _1_all.deb); echo unpacked >"$FAKE/$package.state"; done ;;
--configure)
	shift
	if [ "$1" = -a ]; then
		rm -f "${VESPER_ROOT:?}/var/lib/dpkg/updates/0001"
		set --
		for f in "$FAKE"/*.state; do [ ! -e "$f" ] || set -- "$@" "$(basename "$f" .state)"; done
	fi
	for package in "$@"; do
		if grep -qx unpacked "$FAKE/$package.state"; then "$(dirname "$0")/ask" "$package" "$options" || continue; fi
		[ -e "$FAKE/$package.stuck" ] || grep -qx half-installed "$FAKE/$package.state" || echo installed >"$FAKE/$package.state"
	done ;;
--remove)
	for package in "$@"; do :; done
	# As the real one: not while Brave, unpacked, needs it.
	if [ "$package" = brave-keyring ] && grep -qxE 'unpacked|half-configured|installed' "$FAKE/brave-origin.state" 2>/dev/null; then exit 1; fi
	rm -f "${FAKE:?}/${package:?}.state"
	[ "$package" != brave-origin ] || rm -f "${VESPER_ROOT:?}/usr/bin/brave-origin-stable" ;;
*) echo "dpkg $*" >>"$FAKE/unexpected" ;;
esac
FAKE
# sync: which files that are there it put on the disk.
cat >"$bin/sync" <<'FAKE'
#!/bin/sh
for f in "$@"; do [ ! -f "$f" ] || basename "$f" >>"$FAKE/synced"; done
FAKE
chmod +x "$bin"/*

# setup NAME PLAN...: a fresh root; apt-get answers with PLAN, one word per call.
setup() {
	FAKE=$work/$1
	root=$FAKE/root
	shift
	mkdir -p "$FAKE/run" "$root/usr/share/keyrings" "$root/usr/share/vesper/browser" "$root/var/cache/apt/archives" \
		"$root/usr/lib/vesper" "$root/usr/share/applications" "$root/etc/alternatives" "$root/var/lib/vesper" \
		"$root/var/lib/dpkg/updates" "$root/etc/apt/sources.list.d" "$root/usr/bin"
	cp "$inc/usr/lib/vesper/browser-entry" "$inc/usr/lib/vesper/browser-state" "$root/usr/lib/vesper/"
	cp "$inc/etc/apt/sources.list.d/brave-browser-release.sources" "$root/etc/apt/sources.list.d/"
	echo key >"$root/usr/share/keyrings/brave-browser-archive-keyring.gpg"
	echo key >"$root/usr/share/vesper/browser/brave-browser-archive-keyring.gpg"
	: >"$FAKE/calls"
	: >"$FAKE/plan"
	for word in "$@"; do echo "$word" >>"$FAKE/plan"; done
	export FAKE
}
run_installer() {
	status=0
	PATH="$bin:$PATH" VESPER_ROOT="$root" RUNTIME_DIRECTORY="$FAKE/run" INVOCATION_ID=run1 VESPER_LOCK_WAIT="${lock_wait:-0}" \
		VESPER_LOCK_TRIES="${lock_tries:-120}" sh "$installer" "$@" </dev/null >"$FAKE/out" 2>&1 || status=$?
	[ ! -e "$FAKE/unexpected" ] || fail "unexpected calls: $(cat "$FAKE/unexpected")"
}
state() { cat "$FAKE/run/status"; }
actions() { cut -d ' ' -f 1 "$FAKE/calls" | grep -v '^check$' | tr '\n' ' '; }
note=var/lib/vesper/browser-installing
noted() { if [ -e "$root/$note" ]; then echo noted; else echo no; fi; }
# has_brave STATE: Brave's files are there, and dpkg says STATE about it.
has_brave() {
	printf '#!/bin/sh\n' >"$root/usr/bin/brave-origin-stable"
	chmod +x "$root/usr/bin/brave-origin-stable"
	echo "$1" >"$FAKE/brave-origin.state"
	echo installed >"$FAKE/brave-keyring.state"
}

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
same "$(cat "$FAKE/seen.note")|$(noted)" 'browser-installing|no' 'fresh install: noted while it runs, and no longer'
same "$(cat "$FAKE/seen.synced" 2>/dev/null)" browser-installing 'fresh install: the note must be on the disk before anything changes'
# Brave's packages from Brave's server only, both times apt chooses; other settings stay.
for step in download install; do
	same "$(cat "$FAKE/preferences.$step")" 'Package: brave-origin brave-keyring
Pin: origin brave-browser-apt-release.s3.brave.com
Pin-Priority: 995

Package: brave-origin brave-keyring
Pin: version *
Pin-Priority: -1' "fresh install: $step must take Brave's packages from Brave only"
done
[ ! -e "$root/var/cache/apt/archives/brave-origin_1_amd64.deb" ] || fail "fresh install: Brave's download is left behind"
[ -e "$root/var/cache/apt/archives/other_1_amd64.deb" ] || fail 'fresh install: deleted another package'

before=$(cat "$FAKE/calls")
echo unpacked >"$FAKE/unrelated.state"
run_installer
same "$(state) $status" 'run1 done 0' 'already installed'
same "$(cat "$FAKE/calls")" "$before" 'already installed: must not call apt or dpkg again, whatever else is unfinished'
same "$(cat "$FAKE/unrelated.state")" unpacked 'already installed: an unrelated package was set up'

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

setup preferences
printf 'Package: *\nPin: release a=trixie-backports\nPin-Priority: 100\n' >"$root/etc/apt/preferences"
run_installer
same "$(tail -n 3 "$FAKE/preferences.install")" "$(cat "$root/etc/apt/preferences")" "this computer's own apt preferences must still count"

setup locked ok lock lock ok
run_installer
same "$(state)|$(actions)" 'run1 done|update download download download install ' 'waits for the lock'
setup locked-first lock lock ok
run_installer
same "$(state)|$(cut -d ' ' -f 1 "$FAKE/calls" | tr '\n' ' ')" 'run1 done|check check check update download check install ' 'waits for the lock before it looks at what is unfinished'
same "$(cat "$FAKE/seen.update")" 'run1 wait' 'waits for the lock: the window is told'

setup nokey
rm "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg"
run_installer
same "$(cat "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg" 2>/dev/null)" key 'the signing key comes back'
same "$(state)" 'run1 done' 'the signing key comes back: status'

# Our own install was cut short: everything it left is finished, other packages' menus and
# icons too, because nothing was unfinished when it began.
setup cut-short
: >"$root/$note"
echo half-installed >"$FAKE/brave-keyring.state"
echo unpacked >"$FAKE/brave-origin.state"
echo triggers-pending >"$FAKE/menus.state"
: >"$root/var/lib/dpkg/updates/0001"
: >"$FAKE/brave-origin.stuck"
run_installer
same "$(grep '^dpkg' "$FAKE/calls" | tr '\n' '|')" \
	'dpkg --remove --force-remove-reinstreq brave-keyring|dpkg --force-confdef --force-confold --configure -a|dpkg --remove --force-remove-reinstreq brave-origin|dpkg --remove --force-remove-reinstreq brave-keyring|' \
	'after an install cut short: repairs first'
same "$(state)|$(cat "$FAKE/menus.state")|$(noted)" 'run1 done|installed|no' 'after an install cut short: status'
# Cut off in the last moment: finished without the network.
setup cut-short-late offline
has_brave half-configured
: >"$root/$note"
run_installer
same "$(state)|$(actions)|$(noted)" 'run1 done|dpkg |no' 'cut short at the end: needs no download'
# It failed rather than being cut off: the note stays for the next time.
setup fails-then-works ok ok broken
run_installer
same "$(state)|$(noted)" 'run1 failed install|noted' "Brave's setup fails: noted"
: >"$FAKE/calls"
run_installer
same "$(state)|$(actions)|$(noted)" 'run1 done|dpkg update download install |no' "Brave's setup fails: the next try"
# Nothing changed on the disk before it failed: nothing to finish later.
setup fails-early ok ok space
run_installer
same "$(state)|$(noted)" 'run1 failed space|no' 'fails before dpkg: not noted'

# Cut off while a package from Debian was unpacked, which dpkg --configure -a passes over.
setup cut-short-dependency
: >"$root/$note"
echo half-installed >"$FAKE/libnew.state"
run_installer
same "$(state)|$(cat "$FAKE/libnew.state")|$(noted)" 'run1 done|installed|no' 'a dependency cut off while unpacking'
grep '^reinstall' "$FAKE/calls" | grep -q -- ' --no-remove .* libnew$' || fail 'a dependency cut off while unpacking: apt must be given its name, and remove nothing'
setup cut-short-dependency-offline offline
: >"$root/$note"
echo half-installed >"$FAKE/libnew.state"
run_installer
same "$(state)|$(noted)" 'run1 failed offline|noted' 'a dependency cut off, no network: tries again later'
# The keyring can't be taken away while Brave, unpacked, needs it.
for noted in no yes; do
	setup "cut-short-keyring-$noted"
	[ $noted = no ] || : >"$root/$note"
	has_brave unpacked
	echo half-installed >"$FAKE/brave-keyring.state"
	: >"$FAKE/brave-origin.stuck"
	run_installer
	same "$(state)|$(actions)" 'run1 done|dpkg dpkg dpkg dpkg update download install ' "the keyring half unpacked and Brave waiting for it (noted: $noted)"
done

# Another program takes apt's lock just before the install: no note may stay while that
# works, or its packages would count as ours if the power went.
setup overtaken ok ok overtaken lock
run_installer
same "$(state)|$(noted)|$(actions)" 'run1 done|no|update download install install ' 'overtaken by another program'
same "$(cat "$FAKE/seen.note.waiting")" '' 'overtaken by another program: noted as installing while waiting for it'
same "$(cat "$FAKE/seen.check")" 'run1 wait' 'overtaken by another program: the window is told'
# It never ends, with a lock that apt-get check doesn't see (another download).
setup overtaken-for-good ok ok overtaken overtaken overtaken ok
start=$(date +%s)
lock_tries=3 lock_wait=1
run_installer
lock_tries='' lock_wait=''
same "$(state)|$(actions)" 'run1 failed install|update download install install install ' 'another program never ends'
same "$(noted)" no "another program never ends: that program's packages would count as ours"
[ $(($(date +%s) - start)) -ge 2 ] || fail 'another program never ends: must wait between the tries'
setup overtaken-cut-short ok ok
cat >"$FAKE/on.download" <<'SH'
echo unpacked >"$FAKE/unrelated.state"
SH
run_installer
same "$(state)|$(noted)|$(actions)" 'run1 failed pending|no|update download ' 'something was left unfinished during the download'
same "$(cat "$FAKE/unrelated.state")" unpacked 'something was left unfinished during the download: it was set up'

# The window's advice for all that, followed word for word: then Brave can be installed.
advice=$(sed -n 's/^ *"pending": .* in a terminal with: \(sudo .*\)",$/\1/p' "$inc/usr/share/vesper/browser/Main.qml")
[ -n "$advice" ] || fail 'the window has no advice for an update cut short'
printf '#!/bin/sh\nprogram=$1; shift; exec sh "$SOURCE$program" "$@"\n' >"$bin/sudo"
chmod +x "$bin/sudo"
for left in half-installed unpacked half-configured triggers-pending; do
	setup "advice-$left"
	echo "$left" >"$FAKE/unrelated.state"
	: >"$root/var/lib/dpkg/updates/0001"
	run_installer
	same "$(state)" 'run1 failed pending' "advice ($left): before"
	rm "$FAKE/run/status"
	PATH="$bin:$PATH" VESPER_ROOT="$root" RUNTIME_DIRECTORY="$FAKE/run" VESPER_LOCK_WAIT=0 SOURCE="$inc" sh -c "$advice" >"$FAKE/out" 2>&1 ||
		fail "advice ($left): failed: $(cat "$FAKE/out")"
	[ ! -e "$FAKE/run/status" ] || fail "advice ($left): wrote to the window's status file"
	run_installer
	same "$(state)" 'run1 done' "advice ($left): afterwards"
done
setup advice-stuck
echo unpacked >"$FAKE/unrelated.state"
: >"$FAKE/unrelated.stuck"
run_installer --repair
[ "$status" != 0 ] && grep -q 'Still not finished.*: unrelated ' "$FAKE/out" || fail "repair that didn't work: must say so: $(cat "$FAKE/out")"

# A package that was installed from a file can't be downloaded again. The others are mended
# anyway, and what is said about that one, followed word for word, ends it.
setup repair-file
echo half-installed >"$FAKE/fromfile.state"
echo half-installed >"$FAKE/unrelated.state"
: >"$FAKE/fromfile.nosource"
run_installer --repair
[ "$status" != 0 ] || fail 'repair, one from a file: reported success'
same "$(cat "$FAKE/unrelated.state")|$(cat "$FAKE/fromfile.state")" 'installed|half-installed' 'repair, one from a file: the others must be mended'
grep -q '^      sudo dpkg -i FILE$' "$FAKE/out" && grep -q "fromfile didn't come from a software source" "$FAKE/out" &&
	! grep -q 'unrelated has to\|unrelated didn' "$FAKE/out" || fail "repair, one from a file: advice: $(cat "$FAKE/out")"
remove=$(sed -n 's/^      sudo \(dpkg --remove .*\)$/\1/p' "$FAKE/out")
# shellcheck disable=SC2086  # a command
(PATH="$bin:$PATH" VESPER_ROOT="$root" && export PATH VESPER_ROOT && $remove) || fail "repair, one from a file: [$remove] fails"
run_installer --repair
same "$status" 0 'repair, after removing the one from a file'
# Packages that could be downloaded, but not now.
setup repair-offline offline
echo half-installed >"$FAKE/unrelated.state"
mv "$bin/dpkg" "$bin/dpkg.kept"
printf '#!/bin/sh\n[ "$1" != --unpack ] || exit 1\nexec "%s" "$@"\n' "$bin/dpkg.kept" >"$bin/dpkg"
chmod +x "$bin/dpkg"
run_installer --repair
mv "$bin/dpkg.kept" "$bin/dpkg"
[ "$status" != 0 ] && grep -q 'unrelated has to be downloaded again' "$FAKE/out" && ! grep -q 'dpkg --remove' "$FAKE/out" ||
	fail "repair, offline: must not advise removing it: $(cat "$FAKE/out")"

# dpkg asks about a settings file that was changed. In a terminal the question must be seen,
# and answered there; the service has nobody to ask and keeps the file.
for left in half-installed unpacked; do
	setup "question-$left"
	echo "$left" >"$FAKE/unrelated.state"
	: >"$FAKE/unrelated.question"
	mkfifo "$FAKE/keyboard"
	PATH="$bin:$PATH" VESPER_ROOT="$root" RUNTIME_DIRECTORY="$FAKE/run" VESPER_LOCK_WAIT=0 sh "$installer" --repair <"$FAKE/keyboard" >"$FAKE/out" 2>&1 &
	exec 7>"$FAKE/keyboard"
	seen=no
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
		if grep -q 'unrelated.conf .*default=N' "$FAKE/out"; then seen=yes; break; fi
		sleep 0.5
	done
	(trap '' PIPE; echo Y >&7) 2>/dev/null || : # nobody reads it if there was no question
	exec 7>&-
	wait
	same "$seen|$(cat "$FAKE/unrelated.question")|$(cat "$FAKE/unrelated.state")" 'yes|Y|installed' "--repair in a terminal, settings changed ($left): question seen, answer, state"
	setup "question-service-$left"
	: >"$root/$note"
	echo "$left" >"$FAKE/libnew.state"
	: >"$FAKE/libnew.question"
	run_installer
	same "$(state)|$(cat "$FAKE/libnew.question")" 'run1 done|kept' "our own install cut short, settings changed ($left)"
done
grep '^install' "$FAKE/calls" | grep -q -- '--force-confdef.*--force-confold' || fail 'the install must keep changed settings files: nobody is there to ask'

# Another program's update was cut short. Anyone at the computer can start this service, so
# it must not run what those packages do when they are set up.
unrelated() { # WANT-STATUS WHAT
	run_installer
	same "$(state)" "$1" "unrelated package unfinished, $2: status"
	same "$(cat "$FAKE/unrelated.state")" unpacked "unrelated package unfinished, $2: it was set up"
	! grep -q -- '-a$' "$FAKE/calls" || fail "unrelated package unfinished, $2: set everything up"
}
setup unrelated-fresh
echo unpacked >"$FAKE/unrelated.state"
unrelated 'run1 failed pending' 'no Brave'
same "$(actions)" '' 'unrelated package unfinished, no Brave: apt would set it up as well'
grep -q 'not by this service: unrelated' "$FAKE/out" || fail 'unrelated package unfinished: must be named in the journal'
setup unrelated-brave-too
echo unpacked >"$FAKE/unrelated.state"
has_brave unpacked
unrelated 'run1 done' "Brave's update cut short too"
same "$(actions)$(cat "$FAKE/brave-origin.state")" 'dpkg installed' "Brave's update cut short too: Brave is set up"
setup unrelated-needed
echo unpacked >"$FAKE/unrelated.state"
has_brave unpacked
: >"$FAKE/brave-origin.stuck"
unrelated 'run1 failed pending' 'Brave waits for it'
same "$(cat "$FAKE/brave-origin.state")" unpacked 'Brave waits for an unrelated package: must stay, to be set up after it'
setup dpkg-cut-off
: >"$root/var/lib/dpkg/updates/0001"
run_installer
same "$(state)|$(actions)" 'run1 failed pending|' 'dpkg itself was cut off'
setup unreadable
: >"$FAKE/dpkg-query.fails"
run_installer
same "$(state)|$(actions)" 'run1 failed pending|' "dpkg's list can't be read: must not go on"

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
[ ! -e "$FAKE/installs" ] || echo installed >"$FAKE/brave-origin.state"
exit "$(cat "$FAKE/window.exit")"
FAKE
cat >"$bin/systemctl" <<'FAKE'
#!/bin/sh
cat "$FAKE/unit.state"
FAKE
# flock as the real one works on a descriptor (macOS has none), and slow: what must not
# happen between two steps then gets the time to happen.
cat >"$bin/flock" <<'FAKE'
#!/bin/sh
python3 -I -c 'import fcntl, sys
how = {"-n": fcntl.LOCK_EX | fcntl.LOCK_NB, "-u": fcntl.LOCK_UN}.get(sys.argv[1], fcntl.LOCK_EX)
try:
    fcntl.flock(int(sys.argv[-1]), how)
except BlockingIOError:
    sys.exit(1)' "$@" || exit 1
sleep "${FAKE_SLOW:-0}"
FAKE
mkdir "$work/lib"
cp "$inc/usr/lib/vesper/browser-state" "$work/lib/"
printf '#!/bin/sh\necho "raise $*" >>"$FAKE/ran"\n' >"$work/lib/raise-window"
chmod +x "$bin"/* "$work/lib/raise-window"
command_case() { # NAME: a fresh state, not installed, window closes with 10 and installs
	setup "$1"
	: >"$FAKE/ran"
	echo inactive >"$FAKE/unit.state"
	cp "$bin/brave" "$root/usr/bin/brave-origin-stable"
	echo 10 >"$FAKE/window.exit"
	: >"$FAKE/installs"
}
open() {
	status=0
	PATH="$bin:$PATH" VESPER_ROOT="$root" VESPER_BRAVE="$root/usr/bin/brave-origin-stable" VESPER_QML=/w/Main.qml VESPER_LIB="$work/lib" \
		VESPER_STATUS="$FAKE/run/status" XDG_RUNTIME_DIR="$FAKE/run" sh "$cmd" "$@" >"$FAKE/out" 2>&1 || status=$?
}

command_case installed
echo installed >"$FAKE/brave-origin.state"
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
[ ! -e "$FAKE/run/vesper-browser.links" ] || fail 'window closed: the link stays on the disk'

# Brave's program is there, but not (or no longer) set up, and nothing is running: a power
# cut, or a setup that failed. Opening it must go through the installer, which mends it.
for state in '' unpacked half-configured half-installed; do
	command_case "cut-off$state"
	[ -z "$state" ] || echo "$state" >"$FAKE/brave-origin.state"
	open https://a.example/
	same "$(sed 's/ .*//' "$FAKE/ran" | tr '\n' ' ')$(tail -n 1 "$FAKE/ran")" 'window brave brave [https://a.example/]' \
		"Brave is ${state:-unknown to dpkg}: window first, then Brave with the link"
done
command_case cut-off-noted
echo installed >"$FAKE/brave-origin.state"
: >"$root/$note"
open
same "$(sed -n '1s/ .*//p' "$FAKE/ran")" window 'an install cut short at the very end: window first'
command_case menus
echo triggers-awaited >"$FAKE/brave-origin.state"
open
same "$(cat "$FAKE/ran")" brave "Brave is set up and another program's menus aren't: opens"

command_case unpacking
echo unpacked >"$FAKE/brave-origin.state"
echo activating >"$FAKE/unit.state"
echo 'thisrun install 50' >"$FAKE/run/status"
open
same "$(head -n 1 "$FAKE/ran")" 'window /w/Main.qml -- --stale= xhr=1' 'half installed: shows the window, with the running progress'

command_case linebreak
open 'https://a.example/x
--gpu-launcher=calc' https://b.example/
same "$(tail -n 1 "$FAKE/ran")" 'brave [https://b.example/]' 'a link with a line break must not become an option'

# Many at once: one window, and every link reaches Brave exactly once, whether it came before
# the window, while it was open or as it closed.
cat >"$bin/qml6" <<'FAKE'
#!/bin/sh
echo "window" >>"$FAKE/ran"
sleep 1.5
echo installed >"$FAKE/brave-origin.state"
exit 10
FAKE
command_case many
for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
	(sleep "$(((n - 1) / 4)).$((n * 7 % 10))"; FAKE_SLOW=0.1 open "https://$n.example/") &
done
wait
same "$(grep -c '^window' "$FAKE/ran")" 1 'many at once: one window'
for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
	same "$(grep -oF "[https://$n.example/]" "$FAKE/ran" | wc -l | tr -d ' ')" 1 "many at once: link $n"
done
grep -q '^raise org.vesper.browser.qml$' "$FAKE/ran" || fail 'many at once: the window is not raised'
[ ! -e "$FAKE/run/vesper-browser.links" ] || fail 'many at once: the links stay behind'

# ---- names that must agree ----
entry=$inc/usr/share/vesper/browser/brave-origin.desktop
grep -qx 'Exec=vesper-browser %U' "$entry" || fail 'the launcher entry must run vesper-browser with its links'
for file in etc/xdg/kdeglobals etc/xdg/mimeapps.list; do
	grep -q '=brave-origin\.desktop' "$repo/src/vesper-defaults/$file" || fail "$file must name brave-origin.desktop"
done
for type in $(sed -n 's/=brave-origin\.desktop.*//p' "$repo/src/vesper-defaults/etc/xdg/mimeapps.list"); do
	grep '^MimeType=' "$entry" | grep -qF "$type;" || fail "the launcher entry must accept $type"
done
domain=$(sed -n 's/.*Qt\.application\.domain = "\(.*\)";/\1/p' "$inc/usr/share/vesper/browser/Main.qml")
same "$domain" browser.vesper.org 'the window: domain'
[ -f "$inc/usr/share/applications/org.vesper.browser.qml.desktop" ] || fail 'the window has no desktop file'
unit="vesper-browser-install.service"
for file in usr/share/vesper/browser/Main.qml usr/bin/vesper-browser usr/share/polkit-1/rules.d/50-vesper-browser.rules; do
	grep -q "$unit" "$inc/$file" || fail "$file must name $unit"
done
grep -qx 'ExecStart=/usr/lib/vesper/browser-install' "$inc/usr/lib/systemd/system/$unit" || fail "$unit must run the installer with no arguments"
! grep -q '^\[Install\]' "$inc/usr/lib/systemd/system/$unit" || fail "$unit must not be startable at boot"
for line in 'ExecStopPost=/usr/lib/vesper/browser-install --stopped' 'RuntimeDirectory=vesper-browser' \
	'RuntimeDirectoryPreserve=yes' 'StartLimitIntervalSec=0' 'Type=oneshot'; do
	grep -qx -- "$line" "$inc/usr/lib/systemd/system/$unit" || fail "$unit must have $line"
done
has 'browser-state unfinished' 'must check that no package is half set up: the first use would refuse to go on'
# The rule is safe only while a unit of that name exists: the build must check for both.
for file in "/usr/lib/systemd/system/$unit" /usr/share/polkit-1/rules.d/50-vesper-browser.rules; do
	has "$file" "must check that $file is in the image"
done

# The launcher entry: Brave's own once Brave is there; the stand-in when no browser is left.
grep -qF 'DPkg::Post-Invoke { "[ ! -x /usr/lib/vesper/browser-entry ] || /usr/lib/vesper/browser-entry || true"; };' \
	"$inc/etc/apt/apt.conf.d/90vesper-browser" || fail 'apt must run browser-entry after every change'
# BEFORE and WANT: ours (the stand-in), braves (Brave's own), old (of an earlier Brave) or none.
stand_in=$inc/usr/share/vesper/browser/brave-origin.desktop
entry_case() { # NAME BRAVE(dpkg's word, or no) BEFORE X-WWW-BROWSER WANT [NOTE]
	setup "entry-$1"
	shown=$root/usr/share/applications/brave-origin.desktop
	cp "$stand_in" "$root/usr/share/vesper/browser/"
	# Without Brave its package's key is gone too.
	if [ "$2" = no ]; then rm "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg"; else
		has_brave "$2"
		mkdir "$root/usr/share/vesper/browser/own"
		echo 'Exec=/usr/bin/brave-origin-stable %U' >"$root/usr/share/vesper/browser/own/brave-origin.desktop"
	fi
	[ -z "${6:-}" ] || : >"$root/$note"
	[ "${6:-}" != unfinished ] || echo triggers-pending >"$FAKE/menus.state"
	case $3 in
	ours) cp "$stand_in" "$shown" ;;
	braves) echo 'Exec=/usr/bin/brave-origin-stable %U' >"$shown" ;;
	old) echo 'Exec=/usr/bin/brave-origin-stable' >"$shown" ;;
	esac
	[ -z "$4" ] || ln -s "$4" "$root/etc/alternatives/x-www-browser"
	PATH="$bin:$PATH" VESPER_ROOT="$root" sh "$inc/usr/lib/vesper/browser-entry" 2>/dev/null || fail "browser-entry fails ($1)"
	if [ ! -e "$shown" ]; then got=none; elif cmp -s "$shown" "$stand_in"; then got=ours
	elif grep -qx 'Exec=/usr/bin/brave-origin-stable %U' "$shown"; then got=braves; else got=other; fi
	same "$got" "$5" "launcher entry ($1)"
	cmp -s "$root/usr/share/keyrings/brave-browser-archive-keyring.gpg" "$root/usr/share/vesper/browser/brave-browser-archive-keyring.gpg" ||
		fail "Brave's signing key is missing ($1)"
	same "$(find "$root/usr/share/applications" -type f ! -name brave-origin.desktop)" '' "left in the launcher's folder ($1)"
}
vesper=/usr/bin/vesper-browser
brave=/usr/bin/brave-origin-stable
entry_case first no none $vesper ours
entry_case fresh no ours $vesper ours
entry_case installed installed ours $brave braves
entry_case still-installed installed braves $brave braves
entry_case updated installed old $brave braves
entry_case unpacked unpacked ours $vesper ours
entry_case half-configured half-configured ours $brave ours
entry_case update-cut-short half-configured braves $brave ours
entry_case cut-short installed ours $brave ours unfinished
same "$(noted)" noted 'an install cut short: still noted'
entry_case finished installed ours $brave braves finished
same "$(noted)" no 'an install finished: no longer noted'
entry_case removed no braves $vesper ours
entry_case removed-other-browser no braves /usr/bin/firefox-esr none
entry_case other-browser no none /usr/bin/firefox-esr none
entry_case other-browser-too no ours /usr/bin/firefox-esr ours
entry_case nobody no none '' none

# A failed install, and no entry; the next run, still without Brave, brings it back.
setup repaired offline
cp "$stand_in" "$root/usr/share/vesper/browser/"
ln -s $vesper "$root/etc/alternatives/x-www-browser"
echo half-installed >"$FAKE/brave-origin.state"
run_installer
cmp "$root/usr/share/applications/brave-origin.desktop" "$stand_in" || fail 'the launcher entry must come back after a failed install'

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
python3 -I - src/vesper-icons-fluent/debian/brave-origin.svg <<'PY' || fail 'the icon'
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
grep -q '^	install -m 0644 debian/brave-origin.svg .*/Fluent/scalable/apps/$' src/vesper-icons-fluent/debian/rules ||
	fail 'the icon package must put the icon in Fluent'

[ "$failures" = 0 ] || exit 1
echo 'browser_test: ok'
