#!/bin/sh
# login_qml_test.sh
#
# The login screen's own page (Main.qml of the "vesper" login theme) under qmltestrunner, on
# stand-ins for Breeze's page and for Plasma (tests/qml/login). With the real ones:
# tests/packages/vesper-theme.sh.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."

# CI's settings-qml job sets VESPER_REQUIRE_QML_TESTS=1: there a missing runner fails.
runner=/usr/lib/qt6/bin/qmltestrunner
if [ ! -x "$runner" ]; then
	if [ "${VESPER_REQUIRE_QML_TESTS:-}" = 1 ]; then echo "FAIL: no $runner" >&2; exit 1; fi
	echo "SKIP: login QML tests ($runner unavailable)"
	exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/qml" "$work/home"
mkdir -m 700 "$work/run"
cp -R tests/qml/login/. src/vesper-theme/usr/share/sddm/themes/vesper/Main.qml "$work/qml/"
HOME=$work/home XDG_RUNTIME_DIR=$work/run QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QML_DISABLE_DISK_CACHE=1 \
	"$runner" -input "$work/qml/tst_Login.qml" -import "$work/qml/fake"
echo 'PASS: the login page'
