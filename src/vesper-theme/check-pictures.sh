#!/bin/sh
# check-pictures.sh SHARE: Qt, which draws the desktop, must be able to open every wallpaper in
# SHARE. A damaged one would be a black background. debian/rules runs it.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu

run=$(mktemp -d)
trap 'rm -rf "$run"' EXIT
for file in "$(cd "$1" && pwd)"/wallpapers/*/contents/images*/*; do
	cat >"$run/Load.qml" <<QML
import QtQuick
Image {
    source: "file://$file"
    sourceSize.width: 640
    Component.onCompleted: { console.log("PICTURE", status === Image.Ready ? "ok" : "bad"); Qt.quit() }
}
QML
	HOME=$run XDG_RUNTIME_DIR=$run QML_DISABLE_DISK_CACHE=1 QT_QPA_PLATFORM=offscreen \
		QT_QUICK_BACKEND=software timeout 120 qml6 "$run/Load.qml" 2>&1 | grep -q 'PICTURE ok' ||
		{ echo "check-pictures: Qt can't open $file" >&2; exit 1; }
done
