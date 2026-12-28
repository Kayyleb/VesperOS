#!/bin/sh
# network_claims_test.sh
#
# The 0470-network-claims hook: everything that starts by itself in the image must be known,
# and nothing may add a request the privacy page doesn't mention. Runs against fake roots
# made from tests/fixtures/network_claims/image.txt, with a fake dpkg-query and apt-config.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/config/hooks/live/0470-network-claims.hook.chroot
image=$PWD/tests/fixtures/network_claims/image.txt
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$hook" ] || fail 'the hook is not executable'
mkdir "$work/bin"
cat >"$work/bin/dpkg-query" <<'EOF'
#!/bin/sh
[ "$*" = "--root=$VESPER_ROOT -W -f=\${db:Status-Status} \${Package}\\n" ] || exit 9
[ -z "${FAKE_DPKG:-}" ] || exit "$FAKE_DPKG"
echo 'installed dpkg'
[ -z "${FAKE_CONNECTIVITY:-}" ] || echo "$FAKE_CONNECTIVITY network-manager-config-connectivity-debian"
echo 'installed zlib1g'
EOF
# What the real one prints, from $work/apt; without the file it fails.
cat >"$work/bin/apt-config" <<EOF
#!/bin/sh
[ "\$*" = dump ] || exit 9
exec cat "$work/apt"
EOF
chmod +x "$work/bin/dpkg-query" "$work/bin/apt-config"

# One good tree, copied for each case.
good=$work/good
grep '^/' "$image" | while IFS= read -r path; do
	mkdir -p "$good$(dirname "$path")"
	case $path in
		*/systemd/*) # a link to its unit, as systemctl enable makes them
			scope=${path#*/systemd/}
			unit=/usr/lib/systemd/${scope%%/*}/${path##*/}
			mkdir -p "$good$(dirname "$unit")"
			[ -e "$good$unit" ] || printf '[Unit]\nDescription=%s\n' "${path##*/}" >"$good$unit"
			ln -s "$unit" "$good$path" ;;
		*/70-systemd-shell-extra.sh) ln -s "/nowhere/${path##*/}" "$good$path" ;; # a link counts wherever it leads
		*) printf '[Desktop Entry]\nType=Application\n' >"$good$path" ;;
	esac
done
mkdir -p "$good/etc/skel" "$good/etc/NetworkManager/conf.d" "$good/usr/lib/NetworkManager/conf.d" "$good/etc/rc5.d" \
	"$good/usr/lib/systemd/system/systemd-logind.service.d"
ln -s /dev/null "$good/etc/systemd/system/fwupd-refresh.timer"
printf 'SHELL=/bin/sh\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n# m h dom mon dow user command\n17 *\t* * *\troot\tcd / && run-parts --report /etc/cron.hourly\n25 6\t* * *\troot\ttest -x /usr/sbin/anacron || { cd / && run-parts --report /etc/cron.daily; }\n47 6\t* * 7\troot\ttest -x /usr/sbin/anacron || { cd / && run-parts --report /etc/cron.weekly; }\n52 6\t1 * *\troot\ttest -x /usr/sbin/anacron || { cd / && run-parts --report /etc/cron.monthly; }\n#\n' >"$good/etc/crontab"
# An init script with a unit isn't run as a script; a drop-in may name what is known, and targets.
ln -s ../init.d/ufw "$good/etc/rc5.d/S01ufw"
: >"$good/usr/lib/systemd/system/ufw.service"
printf '[Unit]\nWants=dbus.socket network.target\nAfter=phone-home.service\n' >"$good/usr/lib/systemd/system/systemd-logind.service.d/dbus.conf"
# Of vesper-updates: Debian's unit that installs security updates starts the search for them.
mkdir -p "$good/usr/lib/systemd/system/apt-daily-upgrade.service.d"
cp src/vesper-updates/usr/lib/systemd/system/apt-daily-upgrade.service.d/10-vesper.conf "$good/usr/lib/systemd/system/apt-daily-upgrade.service.d/"
: >"$good/usr/lib/systemd/system/apt-daily.service"
printf '[main]\nplugins=ifupdown,keyfile\n\n[connectivity]\n#uri=http://example.org\nuri=\n\n[device]\nuri=unrelated\n' \
	>"$good/etc/NetworkManager/NetworkManager.conf"
printf '[Global]\nFeedbackLevel=0\n' >"$good/etc/xdg/PlasmaUserFeedback"
printf '[DrKonqi]\nSentry=false\n#Sentry=true\n' >"$good/etc/xdg/drkonqirc"
printf '[Module-geotimezoned]\nautoload=No\n[Module-appmenu]\nautoload=true\n' >"$good/etc/xdg/kded5rc"
cat >"$work/apt.good" <<'EOF'
APT "";
APT::Periodic "";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Enable "1";
Unattended-Upgrade "";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Origins-Pattern "";
Unattended-Upgrade::Origins-Pattern:: "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
EOF

new_root() {
	root=$work/$1
	cp -R "$good" "$root"
	cp "$work/apt.good" "$work/apt"
}

run_hook() {
	PATH="$work/bin:$PATH" VESPER_ROOT="$root" FAKE_CONNECTIVITY="${connectivity:-}" sh "$hook" >"$work/out" 2>&1
}

# Everything in the image: names, what the files hold, and where the links lead.
snapshot() {
	(cd "$root" && find . | LC_ALL=C sort && find . -type f -exec cksum {} + | LC_ALL=C sort &&
		find . -type l | LC_ALL=C sort | while IFS= read -r link; do echo "$link $(readlink "$link")"; done) | cksum
}
new_root ours
before=$(snapshot)
echo '# changed in place' >>"$root/etc/crontab"
[ "$before" != "$(snapshot)" ] || fail 'the test would not notice a changed file'
cp "$good/etc/crontab" "$root/etc/crontab"
ln -sf /dev/zero "$root/etc/systemd/system/fwupd-refresh.timer"
[ "$before" != "$(snapshot)" ] || fail 'the test would not notice a changed link'
ln -sf /dev/null "$root/etc/systemd/system/fwupd-refresh.timer"
run_hook || { cat "$work/out" >&2; fail 'rejected an image like ours'; }
# Targets, and the masked firmware timer, don't count; a unit linked twice counts once.
count=$(grep '^/' "$image" | sed 's|^/etc/cron\.|cron cron.|; s|.*/systemd/\([a-z]*\)/.*/|\1 |; s|.*/autostart/|autostart |
	s|^/etc/network/|connect network/|; s|^/etc/profile\.d/|login profile.d/|; s|^/etc/X11/|login X11/|' |
	grep -Ev '\.target$|fwupd-refresh|^/etc/crontab$' | LC_ALL=C sort -u | wc -l | tr -d ' ')
count=$((count + 1)) # apt-daily.service, which only the drop-in above names
[ "$count" -gt 100 ] || fail "image.txt gave only $count names"
grep -q ": $count things start by themselves, all known" "$work/out" || fail "expected $count: $(cat "$work/out")"
[ "$before" = "$(snapshot)" ] || fail 'the hook changed the image'
for f in config/includes.chroot/etc/xdg/autostart/*.desktop src/*/etc/xdg/autostart/*.desktop; do
	[ -e "$f" ] || continue
	grep -qx "/etc/xdg/autostart/${f##*/}" "$image" || fail "${f##*/} is not in image.txt"
done
echo "PASS: all $count things that start by themselves in our image are known"

# reject NAME TEXT...: the hook must fail on $root and say each TEXT.
reject() {
	what=$1
	shift
	if run_hook; then fail "$what: accepted"; fi
	for text in "$@"; do
		grep -qF -- "$text" "$work/out" || { cat "$work/out" >&2; fail "$what: did not say [$text]"; }
	done
	echo "PASS: rejects $what"
}
# Every type of unit, in every folder systemd reads, however it is started.
n=0
while read -r place unit scope; do
	n=$((n + 1))
	new_root "unit$n"
	mkdir -p "$root/$place"
	ln -s "/nowhere/$unit" "$root/$place/$unit"
	reject "$unit in $place" "  $scope $unit"
done <<'EOF'
etc/systemd/system/timers.target.wants phone-home.timer system
etc/systemd/system/multi-user.target.wants phone-home.service system
usr/lib/systemd/system/sockets.target.wants phone-home.socket system
usr/local/lib/systemd/system/any.service.upholds phone-home.service system
etc/systemd/system/paths.target.requires phone-home.path system
etc/systemd/user/default.target.wants phone-home.service user
usr/lib/systemd/user/plasma-core.target.wants phone-home.path user
usr/share/systemd/user/timers.target.requires phone-home.timer user
etc/xdg/systemd/user/default.target.upholds phone-home.service user
etc/skel/.config/systemd/user/timers.target.wants phone-home.timer user
etc/skel/.local/share/systemd/user/default.target.wants phone-home.service user
etc/systemd/user/timers.target.wants fstrim.timer user
usr/lib/systemd/user/default.target.wants systemd-timesyncd.service user
EOF
n=0
while read -r place line; do
	n=$((n + 1))
	new_root "dropin$n"
	mkdir -p "$root/$place"
	printf '[Unit]\n%s\n' "$line" >"$root/$place/x.conf"
	reject "$line in $place" '  system phone-home.timer'
done <<'EOF'
etc/systemd/system/timers.target.d Wants=phone-home.timer
usr/lib/systemd/system/ufw.service.d Upholds = dbus.socket phone-home.timer
etc/systemd/system/basic.target.d Requires=phone-home.timer
usr/local/lib/systemd/system/basic.target.d BindsTo=phone-home.timer
EOF
for job in cron.daily/sync cron.hourly/sync cron.d/sync cron.monthly/sync; do
	new_root "cron-${job%%/*}"
	mkdir -p "$root/etc/${job%%/*}"
	: >"$root/etc/$job"
	reject "a job in /etc/$job" "  cron $job"
done
# Scripts run when a network connects or someone logs in, in subfolders and as links too.
n=0
while read -r path want; do
	n=$((n + 1))
	new_root "script$n"
	mkdir -p "$root/${path%/*}"
	if [ $((n % 2)) = 0 ]; then ln -s /nowhere "$root/$path"; else : >"$root/$path"; fi
	reject "/$path" "  $want"
done <<'EOF'
etc/NetworkManager/dispatcher.d/50-hello connect NetworkManager/dispatcher.d/50-hello
usr/lib/NetworkManager/dispatcher.d/50-hello connect NetworkManager/dispatcher.d/50-hello
etc/NetworkManager/dispatcher.d/no-wait.d/hello connect NetworkManager/dispatcher.d/no-wait.d/hello
usr/lib/NetworkManager/dispatcher.d/pre-up.d/hello connect NetworkManager/dispatcher.d/pre-up.d/hello
etc/network/if-up.d/hello connect network/if-up.d/hello
etc/network/if-pre-up.d/resolved connect network/if-pre-up.d/resolved
etc/network/if-down.d/hello connect network/if-down.d/hello
etc/network/if-post-down.d/hello connect network/if-post-down.d/hello
etc/xdg/plasma-workspace/env/hello.sh login plasma-workspace/env/hello.sh
etc/xdg/plasma-workspace/shutdown/hello.sh login plasma-workspace/shutdown/hello.sh
etc/skel/.config/plasma-workspace/env/hello.sh login skel/.config/plasma-workspace/env/hello.sh
etc/skel/.config/plasma-workspace/shutdown/hello login skel/.config/plasma-workspace/shutdown/hello
etc/X11/Xsession.d/60hello login X11/Xsession.d/60hello
etc/profile.d/debuginfod.sh login profile.d/debuginfod.sh
EOF
new_root crontabs
mkdir -p "$root/var/spool/cron/crontabs"
: >"$root/var/spool/cron/crontabs/root"
reject "a user's crontab" '  cron crontabs/root'
new_root crontab
echo '@daily root curl https://example.org' >>"$root/etc/crontab"
reject 'an extra line in /etc/crontab' '  cron crontab'
# Another command on one of Debian's own lines, before or after what belongs there.
n=0
while IFS='|' read -r from to; do
	n=$((n + 1))
	new_root "crontab$n"
	sed "s#$from#$to#" "$good/etc/crontab" >"$root/etc/crontab"
	! cmp -s "$good/etc/crontab" "$root/etc/crontab" || fail "crontab $from: nothing changed"
	reject "$to in /etc/crontab" '  cron crontab'
done <<'EOF'
cron.hourly$|cron.hourly; curl https://example.org
cd / .. run-parts --report /etc/cron.hourly|curl https://example.org; cd / \&\& run-parts --report /etc/cron.hourly
cron.daily; }|cron.daily; curl https://example.org; }
cron.daily; }|cron.daily; } ; curl https://example.org
cron.weekly;|cron.weekly.other;
^PATH=|PATH=/home/somebody:
root.test -x /usr/sbin/anacron|nobody test -x /usr/sbin/anacron
EOF
new_root init
ln -s ../init.d/phoned "$root/etc/rc5.d/S20phoned"
reject 'an init script without a unit' '  init phoned'
new_root unmasked
rm "$root/etc/systemd/system/fwupd-refresh.timer"
reject 'the firmware timer when it is not masked' '  system fwupd-refresh.timer'
new_root entry
: >"$root/etc/xdg/autostart/org.example.sync.desktop"
mkdir -p "$root/etc/skel/.config/autostart" "$root/etc/systemd/system/multi-user.target.wants"
: >"$root/etc/skel/.config/autostart/other.desktop"
ln -s /nowhere "$root/etc/systemd/system/multi-user.target.wants/phone-home.service"
: >"$root/etc/cron.daily/sync"
: >"$root/etc/network/if-up.d/hello"
: >"$root/etc/profile.d/hello.sh"
reject 'several at once, naming them all' '  autostart org.example.sync.desktop' '  autostart other.desktop' \
	'  system phone-home.service' '  cron cron.daily/sync' '  connect network/if-up.d/hello' '  login profile.d/hello.sh'
new_root norow
rm "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop" "$root/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service"
reject 'rows of the privacy page with nothing behind them' 'claim:updates autostart org.kde.discover.notifier.desktop' \
	'claim:clock system systemd-timesyncd.service'
new_root clockless
rm "$root/usr/lib/systemd/system/systemd-timesyncd.service"
reject 'a row of the privacy page whose unit is gone, with only the link left' 'claim:clock system systemd-timesyncd.service (no such unit)'
root=$work/empty
mkdir "$root"
reject 'an empty tree' 'is this the image?'

# Settings.
new_root aptly
for line in 'APT::Periodic::Unattended-Upgrade "always";' 'apt::periodic::Download-Upgradeable-Packages "10";' \
	'Unattended-Upgrade::Origins-Pattern:: "origin=Debian,codename=${distro_codename},label=Debian";' \
	'Unattended-Upgrade::Allowed-Origins:: "Brave Software:stable";' 'Unattended-Upgrade::Automatic-Reboot "true";' \
	'Unattended-Upgrade::InstallOnShutdown "true";' 'Unattended-Upgrade::Remove-Unused-Dependencies "1";'; do
	{ cat "$work/apt.good"; echo "$line"; } >"$work/apt"
	reject "apt with $line" "and nothing else, but has: " "$line"
done
{ cat "$work/apt.good"; echo 'APT::Periodic::Enable "0";'; } >"$work/apt"
reject 'apt with everything off' 'apt does nothing by itself'
for missing in Update-Package-Lists Unattended-Upgrade Origins-Pattern::; do
	grep -v "::$missing " "$work/apt.good" >"$work/apt"
	reject "apt without $missing" "and nothing else, but has: "
done
rm "$work/apt"
reject 'an image whose apt settings cannot be read' 'apt-config dump failed'
for dir in etc/NetworkManager/conf.d usr/lib/NetworkManager/conf.d; do
	new_root "nm-${dir%%/*}"
	printf '[connectivity]\nuri=http://network-test.debian.org/nm\n' >"$root/$dir/20-connectivity.conf"
	reject "NetworkManager's connectivity check in $dir" "$dir/20-connectivity.conf turns on NetworkManager's connectivity check"
done
new_root nm-main
printf '[connectivity]\nuri = http://network-test.debian.org/nm\n' >"$root/etc/NetworkManager/NetworkManager.conf"
reject "NetworkManager's connectivity check in its main file" 'NetworkManager.conf turns on'
new_root package
connectivity=installed
reject 'the package that turns it on' 'network-manager-config-connectivity-debian is installed'
connectivity=half-configured
reject 'the package that turns it on, half set up' 'network-manager-config-connectivity-debian is installed'
connectivity=
for FAKE_DPKG in 0 2; do # the real one ends with 0 when the list is missing
	export FAKE_DPKG
	new_root "dpkg$FAKE_DPKG"
	reject "a package list that cannot be read ($FAKE_DPKG)" 'cannot read the list of installed packages'
done
unset FAKE_DPKG
# KDE takes everything but false, no, off and 0 as on.
n=0
while IFS='|' read -r file group line; do
	n=$((n + 1))
	new_root "kde$n"
	mkdir -p "$root/$(dirname "$file")"
	printf '[Other]\nx=1\n%s\n%s\n' "$group" "$line" >"$root/$file"
	reject "$line in $file" "is turned on" "$file: $group $line"
done <<'EOF'
etc/xdg/PlasmaUserFeedback|[Global]|FeedbackLevel=16
etc/skel/.config/PlasmaUserFeedback|[Global][$i]|FeedbackLevel[$i]=64
etc/xdg/drkonqirc|[DrKonqi]|Sentry=true
etc/xdg/drkonqirc|[DrKonqi]|Sentry[$i]=true
etc/xdg/drkonqirc|[DrKonqi]|Sentry=1
etc/xdg/drkonqirc|[DrKonqi]|Sentry=On
etc/xdg/drkonqirc|[DrKonqi]|Sentry = yes
etc/skel/.config/drkonqirc|[DrKonqi]|Sentry=TRUE
etc/xdg/kded5rc|[Module-geotimezoned]|autoload=true
etc/xdg/kded6rc|[Module-geotimezoned][$i]|autoload=1
etc/skel/.config/kded5rc|[Module-geotimezoned]|autoload[$i]=true
EOF
# What this repository itself starts at login, when a network connects or on a schedule is in the
# list. The image would say so too, half an hour later.
ours=$(find src config/includes.chroot -type f \( -path '*/etc/xdg/autostart/*' -o -path '*/plasma-workspace/env/*' \
	-o -path '*/plasma-workspace/shutdown/*' -o -path '*/etc/X11/Xsession.d/*' -o -path '*/etc/profile.d/*' \
	-o -path '*/dispatcher.d/*' -o -path '*/etc/network/if-*' -o -path '*/etc/cron.*' \))
[ -n "$ours" ] || fail 'found nothing of our own that starts by itself'
for file in $ours; do
	name=$(basename "$(dirname "$file")")/$(basename "$file")
	awk -v name="$name" '/^(local|asked|claim:[a-z]+) / { for (i = 3; i <= NF && $i != "-"; i++) { n = split($i, part, "/")
		if ($i == name || "autostart/" $i == name || (n > 1 && part[n - 1] "/" part[n] == name)) found = 1 } }
		END { exit !found }' "$hook" || fail "$file starts by itself and is not in the list of $hook"
done
