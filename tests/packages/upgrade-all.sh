#!/bin/sh
# upgrade-all.sh NEW [OLD]: install Vesper's whole desktop from the packages in the folder OLD,
# then upgrade it to those in NEW as `apt full-upgrade` does, with nobody there to answer a
# question. Then remove all of Vesper and install it again, and the same with purging. As root in a
# throwaway trixie container (it downloads the real desktop, 1.5 GB); CI runs it on every build's
# packages.
#
# Without OLD, NEW under older version numbers stands in. That tries the installation scripts
# and how the packages go together, not what changed between two releases: before a release,
# give it the one before and the oldest that is still supported.
#
# Fails on any question of Vesper's packages or about a settings file, error, warning of dpkg's,
# removal that isn't in $expected below, package held back or wrong version, contents that changed
# without a new version, settings files that a new version forgot, and files that stay after
# purging. A question that one of Debian's packages asks isn't noticed: apt answers it itself here.
# Calamares isn't in it: an installed system has none.
# Each package's own test is beside this one, and what a restart brings is up to the boot tests.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
new=$(cd "$1" && pwd)
old=
[ $# -lt 2 ] || old=$(cd "${2:?the second folder has no name}" && pwd)
# Packages that a release leaves out on purpose, one per line: the upgrade and apt autoremove may
# take these. Each stays here until no supported release has it.
expected=
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
work=$(mktemp -d)
chmod 755 "$work" # apt reads the package source below as its own user.
trap 'rm -rf "$work"; rm -f /etc/apt/sources.list.d/upgrade-all-test.list' EXIT
fail() { echo "FAIL: upgrade-all: $*" >&2; exit 1; }
# quiet COMMAND...: with nobody at the keyboard, a time limit, and its words only if it fails.
quiet() {
	timeout 1800 "$@" </dev/null >"$work/log" 2>&1 || { tail -n 40 "$work/log" >&2; fail "$*"; }
	if grep -E '^dpkg(-[a-z]+)*: (warning|error)|^/var/lib/dpkg/.*: not found|^W: |^E: ' "$work/log" >&2; then fail "it complains: $*"; fi
}
# unexpected: the names that aren't in $expected.
unexpected() { grep . | grep -vxF "${expected:-none expected}" || :; }
version() { dpkg-query -W -f '${db:Status-Status} ${Version}' "$1" 2>/dev/null | sed -n 's/^installed //p'; }

apt-get update -qq
command -v apt-ftparchive >/dev/null || quiet apt-get install -y -qq --no-install-recommends apt-utils

# ---- the two sets of packages ----
mkdir "$work/new" "$work/old" "$work/source"
for deb in "$new"/vesper-*.deb; do
	case $deb in *-dbgsym_*) ;; *) cp "$deb" "$work/new/" ;; esac
done
packages=$(for deb in "$work"/new/*.deb; do dpkg-deb -f "$deb" Package; done | sort)
for control in "$root"/src/vesper-*/debian/control; do
	name=$(sed -n 's/^Package: //p' "$control")
	printf '%s\n' "$packages" | grep -qx "$name" || fail "$name is not in $new"
done
if [ -n "$old" ]; then
	cp "$old"/vesper-*.deb "$work/old/"
	rm -f "$work"/old/*-dbgsym_*
	differ=
	for deb in "$work"/new/*.deb; do
		name=$(dpkg-deb -f "$deb" Package)
		for before in "$work/old/${name}"_*.deb; do
			if [ -f "$before" ] && cmp -s "$before" "$deb"; then continue; fi
			differ=yes
			[ ! -f "$before" ] || dpkg --compare-versions "$(dpkg-deb -f "$before" Version)" lt "$(dpkg-deb -f "$deb" Version)" ||
				fail "$name changed, but its version $(dpkg-deb -f "$deb" Version) isn't newer than $(dpkg-deb -f "$before" Version): no computer would get it"
		done
	done
	[ -n "$differ" ] || fail "$old has the same packages as $new"
else
	# What one of them asks of another's version is lowered with it: "needs at least" and "breaks
	# earlier than" 0~older fit the others here.
	for deb in "$work"/new/*.deb; do
		rm -rf "$work/open"
		dpkg-deb -R "$deb" "$work/open"
		sed -i -e 's/^Version: .*/Version: 0~older/' \
			-e 's/\(vesper-[a-z-]*\) (\([<>=]*\) [^)]*)/\1 (\2 0~older)/g' "$work/open/DEBIAN/control"
		dpkg-deb -b --root-owner-group "$work/open" "$work/old" >/dev/null
	done
fi
for deb in "$work"/new/*.deb; do
	# Debconf's questions are answered by nobody without a word, so there must be none.
	if dpkg-deb --ctrl-tarfile "$deb" | tar -t | grep -E '^\./(config|templates)$'; then fail "$deb asks questions while it is installed"; fi
done

# offer FOLDER: Vesper's package source has these now.
offer() {
	rm -rf "$work/source"
	cp -R "$work/$1" "$work/source"
	(cd "$work/source" && apt-ftparchive packages . >Packages)
	echo "deb [trusted=yes] file:$work/source ./" >/etc/apt/sources.list.d/upgrade-all-test.list
	apt-get update -qq
}
# are FOLDER: exactly its versions are installed, and all is well.
are() {
	for deb in "$work/$1"/*.deb; do
		name=$(dpkg-deb -f "$deb" Package)
		[ "$(version "$name")" = "$(dpkg-deb -f "$deb" Version)" ] ||
			fail "$2: $name is '$(version "$name")', not $(dpkg-deb -f "$deb" Version)"
	done
	audit=$(dpkg --audit)
	[ -z "$audit" ] || fail "$2: dpkg --audit: $audit"
	quiet apt-get check
	VESPER_PACKAGES=$packages VESPER_DEBS=$work/$1 sh "$root/config/hooks/live/0970-vesper-packages.hook.chroot" ||
		fail "$2: the packages are not as they were built"
	wanted=$(apt-mark showmanual 'vesper-*')
	[ "$wanted" = vesper-desktop ] || fail "$2: wanted for their own sake: $wanted"
	forgotten=$(dpkg-query -W -f '${Conffiles}\n' $packages | grep ' obsolete$') &&
		fail "$2: settings files that the new version no longer has, and doesn't remove: $forgotten"
	plan=$(apt-get -s autoremove | awk '$1 == "Remv" { print $2 }' | unexpected)
	[ -z "$plan" ] || fail "$2: autoremove would take $plan"
}

# ---- the release before, and the upgrade ----
offer old
quiet apt-get install -y vesper-desktop
if [ -z "$old" ]; then are old 'the older versions'; fi
[ -n "$(version vesper-desktop)" ] || fail 'the older vesper-desktop is not installed'
echo "upgrade-all: $(dpkg-query -W -f '${db:Status-Status}\n' | grep -c '^installed') packages installed, of Vesper: $(printf '%s\n' "$packages" | wc -l)"

offer new
apt-get -s full-upgrade >"$work/plan"
gone=$(awk '$1 == "Remv" { print $2 }' "$work/plan" | unexpected)
[ -z "$gone" ] || fail "the upgrade would remove $gone"
if grep -A3 'kept back' "$work/plan" >&2; then fail 'the upgrade leaves packages out'; fi
quiet apt-get full-upgrade -y
are new 'after the upgrade'
echo 'upgrade-all: upgraded without a question'

# ---- all of Vesper goes, and comes back ----
quiet apt-get remove -y $packages
quiet apt-get check
quiet apt-get install -y vesper-desktop
are new 'removed and installed again'
echo 'upgrade-all: removed and installed again'
# (A package that was left out on purpose is still installed, or its settings are, until someone clears it away.)
dropped=$(for name in $expected; do
	case $(dpkg-query -W -f '${db:Status-Status}' "$name" 2>/dev/null) in ('' | not-installed) ;; (*) echo "$name" ;; esac
done)
quiet apt-get purge -y $packages $dropped
for name in $packages; do
	[ -z "$(dpkg-query -W -f '${db:Status-Status}' "$name" 2>/dev/null | grep -v '^not-installed$')" ] || fail "purging left $name"
done
# What has Vesper's name, and what our packages put where others have theirs.
left=$(find /etc /usr /var/lib /var/cache -name '*vesper*' ! -path '/var/lib/apt/*' ! -path "$root/*"
	for path in /usr/share/applications/brave-origin.desktop /usr/share/keyrings/brave-browser-archive-keyring.gpg \
		/usr/lib/os-release.debian /usr/share/icons/Fluent /usr/share/icons/Fluent-dark /usr/share/icons/Fluent-light; do
		[ ! -e "$path" ] || echo "$path"
	done
	for path in /etc/alternatives/*-www-browser; do [ -e "$path" ] || [ ! -L "$path" ] || echo "$path"; done)
[ -z "$left" ] || fail "purging left: $left"
grep -qx 'ID=debian' /usr/lib/os-release || fail 'after purging, the system still is not Debian by name'
moved=$(dpkg-divert --list | grep -i vesper) && fail "purging left diversions: $moved"
quiet apt-get check
quiet apt-get install -y vesper-desktop
are new 'installed again'
echo "upgrade-all: ok ($([ -n "$old" ] && echo 'from other packages' || echo 'from the same packages under a lower version number'))"
