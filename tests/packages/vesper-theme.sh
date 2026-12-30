#!/bin/sh
# vesper-theme.sh FOLDER: install the theme package in FOLDER, check it against Plasma's real
# files and show the login screen, then remove it. As root in a throwaway trixie container;
# CI's deb job runs it. Installs much of Plasma.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-theme_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
install() { apt-get install -y -qq --no-install-recommends "$@" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }; }

# The icons are another job's package, tried there. An empty one stands in for it.
if ! dpkg-query -W -f '${db:Status-Status}' vesper-icons-fluent 2>/dev/null | grep -qx installed; then
	mkdir -p "$work/icons/DEBIAN"
	printf 'Package: vesper-icons-fluent\nVersion: 0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
		>"$work/icons/DEBIAN/control"
	dpkg-deb -b "$work/icons" "$work/icons.deb" >/dev/null
	install "$work/icons.deb"
fi

# What earlier images had in place without a package. dpkg takes it over without a question.
share=/usr/share
mkdir -p $share/color-schemes $share/wallpapers/Vesper/contents/images /usr/lib/sddm/sddm.conf.d
for file in $share/color-schemes/VesperDarkNeutral.colors $share/wallpapers/Vesper/metadata.json \
	$share/wallpapers/Vesper/contents/images/3840x2160.png /usr/lib/sddm/sddm.conf.d/vesper.conf; do
	echo old >"$file"
done
install "$deb"
[ -z "$(dpkg --verify vesper-theme)" ] || fail "files differ from the package's"

# No conffiles and no maintainer scripts, and everything below /usr.
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
bad=$(dpkg-query -L vesper-theme | grep -v -e '^/usr' -e '^/\.$' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

# The login screen is Breeze's: every program file of it is there, and its settings have the
# same names and values but for the background. A new Breeze that needs more fails here.
breeze=$share/sddm/themes/breeze
vesper=$share/sddm/themes/vesper
broken=$(find $vesper -xtype l)
[ -z "$broken" ] || fail "links to nothing: $broken"
for file in "$breeze"/*; do
	name=${file##*/}
	case $name in
	theme.conf | theme.conf.user | metadata.desktop | preview.png | default-logo.svg) ;;
	# Main.qml is ours, and shows Breeze's.
	Main.qml) [ "$(readlink -f $vesper/BreezeMain.qml)" = "$file" ] || fail "BreezeMain.qml isn't Breeze's Main.qml" ;;
	*) [ "$(readlink -f "$vesper/$name")" = "$file" ] || fail "the vesper login theme has no link to Breeze's $name" ;;
	esac
done
settings() { sed -n '/^[^#[]*=/p' "$1" | grep -v '^background=' | sort; }
settings $breeze/theme.conf >"$work/breeze"
settings $vesper/theme.conf | diff "$work/breeze" - || fail "theme.conf differs from Breeze's"

# The real greeter shows it, and the picture a user picks (System Settings writes it like this).
greeter() {
	[ -d "$work/run" ] || mkdir -m 700 "$work/run"
	HOME=$work/run XDG_RUNTIME_DIR=$work/run QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_FORCE_STDERR_LOGGING=1 \
		timeout 15 sddm-greeter-qt6 --test-mode --theme $vesper >"$work/log" 2>&1 || :
	grep -q 'Loading file://.*/vesper/Main.qml' "$work/log" || { cat "$work/log" >&2; fail 'the greeter did not start'; }
	! grep 'vesper/Main.qml:.*\(Error\|not\)' "$work/log" || fail "the login screen's own page has a fault"
	! grep -q 'Fallback to embedded theme' "$work/log" || { cat "$work/log" >&2; fail 'the greeter refuses the theme'; }
}
greeter
! grep 'Cannot open: file://.*/themes/vesper/' "$work/log" || fail 'the login background is missing'
printf '[General]\nbackground=mine.png\n' >$vesper/theme.conf.user
greeter
grep -q 'Cannot open: file://.*/themes/vesper/mine.png' "$work/log" || fail "the user's login background is ignored"

# A new version keeps that choice.
sh "$(dirname "$0")/upgrade.sh" "$deb"
grep -qx background=mine.png $vesper/theme.conf.user || fail "an update removed the user's login background"
rm $vesper/theme.conf.user

apt-get purge -y -qq vesper-theme </dev/null >/dev/null 2>&1
left=$(find /usr/share /usr/lib -iname '*vesper*' ! -path '*vesper-icons-fluent*')
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-theme: ok'
