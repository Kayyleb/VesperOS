#!/bin/sh
# vesper-icons-fluent.sh FOLDER: install the icon package in FOLDER and check the themes, then
# remove it. As root in a throwaway trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-icons-fluent_*_all.deb)
icons=/usr/share/icons
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# What earlier images had in place without a package. dpkg takes it over without a question.
mkdir -p $icons/Fluent $icons/.Fluent-base/scalable
echo old >$icons/Fluent/index.theme
ln -s ../.Fluent-base/scalable $icons/Fluent/scalable
apt-get install -y -qq --no-install-recommends "$deb" </dev/null >/dev/null
[ -z "$(dpkg --verify vesper-icons-fluent)" ] || fail "files differ from the package's"
# GTK's tool can come after the icons: they get their index then.
if [ ! -x /usr/sbin/update-icon-caches ]; then
	[ ! -e $icons/Fluent/icon-theme.cache ] || fail 'an icon index without the tool that makes it'
	apt-get install -y -qq --no-install-recommends gtk-update-icon-cache </dev/null >/dev/null
fi

# Only icons and documents, no conffiles, and links that stay inside the package.
bad=$(dpkg-deb --fsys-tarfile "$deb" | tar -t | grep -v -e '/$' -e "^\.$icons/\.\?Fluent" -e '^./usr/share/doc/vesper-icons-fluent/' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"
[ ! -s /var/lib/dpkg/info/vesper-icons-fluent.conffiles ] || fail 'conffiles'
for theme in Fluent:breeze Fluent-light:breeze Fluent-dark:breeze-dark; do
	folder=$icons/${theme%:*}
	grep -qx "Inherits=${theme#*:},hicolor" "$folder/index.theme" || fail "$folder doesn't inherit ${theme#*:}"
	[ -f "$icons/${theme#*:}/index.theme" ] || fail "no ${theme#*:} icons"
	[ -s "$folder/scalable/apps/org.kde.dolphin.svg" ] || fail "no Dolphin icon in $folder"
	grep -q "Brave Origin's lion, redrawn for Vesper" "$folder/scalable/apps/brave-origin.svg" ||
		fail "$folder doesn't have Vesper's Brave Origin icon"
	# GTK ignores an index older than its folder.
	[ -s "$folder/icon-theme.cache" ] || fail "no icon index in $folder"
	gtk-update-icon-cache --validate "$folder" || fail "the icon index in $folder"
done
# The icons themselves came along, not only links to them.
[ "$(find $icons/.Fluent-base $icons/.Fluent-dark-base $icons/.Fluent-light-base -type f | wc -l)" -gt 5000 ] ||
	fail 'too few icons'
broken=$(find $icons/.Fluent* $icons/Fluent* -xtype l | head -n 3)
[ -z "$broken" ] || fail "broken icon links, for example: $broken"
# Panel icons: dark ones in light mode, light ones in dark mode.
grep -rql '#363636' $icons/Fluent-light/22/panel/ || fail "Fluent-light's panel icons aren't dark"
grep -rql '#dedede' $icons/Fluent-dark/22/panel/ || fail "Fluent-dark's panel icons aren't light"

doc=/usr/share/doc/vesper-icons-fluent
grep -q 'Vince Liuice' $doc/AUTHORS || fail "Fluent's credits are missing"
if [ -f $doc/COPYING ]; then cat $doc/COPYING; else zcat $doc/COPYING.gz; fi | grep -q 'Version 3, 29 June 2007' ||
	fail "Fluent's license is missing"

sh "$(dirname "$0")/upgrade.sh" "$deb"
# The upgrade test must notice a folder that should have become a link.
work=$(mktemp -d)
dpkg-deb -R "$deb" "$work/old"
sed -i 's/^Version: .*/Version: 0~older/' "$work/old/DEBIAN/control"
rm "$work/old$icons/Fluent/scalable"
mkdir -p "$work/old$icons/Fluent/scalable/apps"
echo old >"$work/old$icons/Fluent/scalable/apps/old.svg"
dpkg-deb -b --root-owner-group "$work/old" "$work/old.deb" >/dev/null
apt-get purge -y -qq vesper-icons-fluent </dev/null >/dev/null 2>&1
if sh "$(dirname "$0")/upgrade.sh" "$deb" "$work/old.deb" >"$work/log" 2>&1; then
	fail 'the upgrade test accepts a folder in place of a link'
fi
grep -q 'link /usr/share/icons/Fluent/scalable is not a link now' "$work/log" || { cat "$work/log" >&2; fail 'the upgrade test: wrong reason'; }
rm -r "$work"
apt-get purge -y -qq vesper-icons-fluent </dev/null >/dev/null 2>&1
left=$(find $icons -name '*Fluent*')
[ -z "$left" ] || fail "left behind after removal: $left"
echo 'vesper-icons-fluent: ok'
