#!/bin/sh
# vesper-search.sh FOLDER: install the vesper-search .deb in FOLDER and search a folder with
# it. The build's .buildinfo must be there too. As root in a throwaway trixie container; CI's
# deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-search_*_"$(dpkg --print-architecture)".deb)
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$deb" >/dev/null

dpkg-deb -f "$deb" Depends | grep -F "libsqlite3-0 (>= 3.42.0)"
dpkg-deb -f "$deb" Depends | grep -F libdbus-1-3
# What vesper-file-search runs: KConfig's commands, systemctl and busctl.
for needs in libkf6config-bin systemd; do
	dpkg-deb -f "$deb" Depends | tr ',' '\n' | grep -Eqx " *$needs"
done
# Rust's standard library is in the program. Its source must be named, in the version that
# dpkg's own record of the build says was installed there.
std=$(sed -n 's/^ libstd-rust-dev (= \([^)]*\)),*$/\1/p' "${deb%.deb}.buildinfo" | sed 's/+b[0-9]*$//')
test -n "$std"
dpkg-deb -f "$deb" Static-Built-Using | grep -Fx "rustc (= $std)"
grep -Fx X-KDE-PluginInfo-EnabledByDefault=false /usr/share/krunner/dbusplugins/vesper-search.desktop
test -f /usr/lib/systemd/user/vesper-search.service
# Newer than the 0.1.0 of earlier images; no conffiles or maintainer scripts, and the service
# is not turned on for anyone.
dpkg --compare-versions "$(dpkg-deb -f "$deb" Version)" gt 0.1.0
test "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = "./ ./control ./md5sums "
test -z "$(find /etc/systemd/user -name 'vesper-search*')"
grep -Fx SystemdService=vesper-search.service /usr/share/dbus-1/services/org.vesper.Search.service
grep -q '^License: GPL-3.0-or-later' /usr/share/doc/vesper-search/copyright
grep -q '^Files: vendor/rusqlite-' /usr/share/doc/vesper-search/copyright

sh "$(dirname "$0")/upgrade.sh" "$deb"

home=$(mktemp -d)
mkdir "$home/Docs"
touch "$home/Docs/Smoke Test.txt"
HOME=$home vesper-search index "$home"
HOME=$home vesper-search query smoke | grep -Fx "$home/Docs/Smoke Test.txt"

# The installed switch, with KDE's real commands: Baloo until somebody chooses, then Vesper's. No
# session's systemd runs here, so it can't start the service, and says so (3).
[ "$(command -v vesper-file-search)" = /usr/bin/vesper-file-search ]
mkdir -m 700 "$home/run"
switch() { HOME=$home XDG_CONFIG_HOME=$home/.config XDG_RUNTIME_DIR=$home/run dbus-run-session vesper-file-search "$@"; }
[ "$(switch)" = baloo ]
code=0
switch vesper || code=$?
[ "$code" -eq 3 ]
[ "$(switch)" = vesper ]
rm -r "$home"
