#!/bin/sh
# login_test.sh
#
# The login screen: its theme and settings, and the 0160-login hook.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export LC_ALL=C

hook=config/hooks/live/0160-login.hook.chroot
package=src/vesper-theme
sddm_config=usr/lib/sddm/sddm.conf.d/vesper.conf
theme_dir=usr/share/sddm/themes/vesper
theme_config=$theme_dir/theme.conf
reader=usr/lib/vesper/login-screen-reader
orca=usr/share/vesper/login-orca-customizations.py

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Use the same Python standard library available to the generators.
python3 -IB - "$package/$sddm_config" "$package/$theme_config" <<'PY'
import configparser
import json
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        sys.exit(f"FAIL: {message}")


def read_ini(filename):
    config = configparser.ConfigParser(interpolation=None)
    config.optionxform = str
    with open(filename) as source:
        config.read_file(source)
    return config


tokens = json.loads(Path("design/tokens.json").read_text())
sddm = read_ini(sys.argv[1])
require(sddm.get("Theme", "Current", fallback="") == "vesper",
        "vesper.conf must set [Theme] Current=vesper")
require(sddm.get("Theme", "CursorTheme", fallback="") == "breeze_cursors",
        "vesper.conf must set [Theme] CursorTheme=breeze_cursors")
family = tokens["font"]["family"]
require(sddm.get("Theme", "Font", fallback="").partition(",")[0] == family,
        f"vesper.conf [Theme] Font family must equal {family!r}")
print("PASS: vesper.conf selects the vesper theme, breeze_cursors, and the token font family")

theme = read_ini(sys.argv[2])
require(theme.get("General", "type", fallback="") == "image",
        "theme.conf must set [General] type=image")
# The link src/vesper-theme/wallpapers.sh makes (tests/shell/default_wallpapers_test.sh).
# A bare name: with a path, saving System Settings' login page would delete it.
expected = "login-background"
require(theme.get("General", "background", fallback="") == expected,
        f"theme.conf must set [General] background={expected}")
print("PASS: theme.conf selects the default wallpaper's dark picture")
PY

grep -Eq '^[[:space:]]*sddm-theme-breeze[[:space:]]*$'     config/package-lists/desktop.list.chroot ||
    fail 'desktop.list.chroot must include sddm-theme-breeze'
echo 'PASS: desktop package list includes sddm-theme-breeze'

# System Settings > Login Screen saves to /etc/sddm.conf.d/kde_settings.conf.
# A vesper.conf in that folder would sort after it and undo the user's choice.
obsolete_config=etc/sddm.conf.d/vesper.conf
[ ! -e "$package/$obsolete_config" ] && [ ! -e "config/includes.chroot/$obsolete_config" ] ||
    fail 'obsolete etc/sddm.conf.d/vesper.conf still exists'
echo 'PASS: obsolete etc/sddm.conf.d/vesper.conf is absent'

# The rest of the theme is links to Breeze's files (tests/packages/vesper-theme.sh compares
# them with the real ones and shows the greeter).
grep -qx "$(echo $theme_dir | sed 's/vesper$/breeze/')/Main.qml $theme_dir/BreezeMain.qml" "$package/debian/links" ||
    fail "the package must link Breeze's Main.qml"
grep -q '^BreezeMain {' "$package/$theme_dir/Main.qml" || fail "Vesper's Main.qml must be Breeze's page"
grep -Eq '^ sddm-theme-breeze,$' "$package/debian/control" || fail 'the package must depend on sddm-theme-breeze'
echo 'PASS: the vesper theme uses Breeze'

background=$(sed -n 's/^background=//p' "$package/$theme_config")
[ -n "$background" ] || fail 'theme.conf needs a background= line to build the fixture'

base=$work/base
case $background in /*) ;; *) background=/$theme_dir/$background ;; esac
mkdir -p "$base/${sddm_config%/*}" "$base/etc/sddm.conf.d" "$base/$theme_dir" "${base}${background%/*}"
cp "$package/$sddm_config" "$base/$sddm_config"
cp "$package/$theme_config" "$base/$theme_config"
mkdir -p "$base/usr/lib/vesper" "$base/usr/share/vesper"
cp "$package/$theme_dir/Main.qml" "$base/$theme_dir/Main.qml"
printf 'Item {}\n' >"$base/$theme_dir/BreezeMain.qml"
cp "$package/$reader" "$base/$reader"
cp "$package/$orca" "$base/$orca"
printf 'wallpaper fixture\n' >"$base$background"

new_root() {
    root=$work/$1
    cp -R "$base" "$root"
}

check_hook() {
    label=$1
    diagnostic=${2-}
    status=0
    VESPER_ROOT="$root" sh "$hook" >"$work/stdout" 2>"$work/stderr" || status=$?

    if [ -z "$diagnostic" ]; then
        if [ "$status" -ne 0 ]; then
            cat "$work/stderr" >&2
            fail "$label: expected exit 0, got $status"
        fi
    else
        [ "$status" -ne 0 ] || fail "$label: expected non-zero exit status"
        if ! grep -Fq "$diagnostic" "$work/stderr"; then
            cat "$work/stderr" >&2
            fail "$label: stderr must mention $diagnostic"
        fi
    fi
    printf 'PASS: %s\n' "$label"
}

root=$base
check_hook 'complete login fixture succeeds'

new_root missing-main
rm "$root/$theme_dir/Main.qml"
check_hook 'missing Main.qml fails and names our package' 'vesper-theme'

new_root missing-breeze
rm "$root/$theme_dir/BreezeMain.qml"
check_hook "missing Breeze page fails and names Breeze's package" 'sddm-theme-breeze'

new_root missing-reader
chmod -x "$root/$reader"
check_hook 'a screen reader helper that cannot run fails' "$reader"

new_root missing-orca-settings
rm "$root/$orca"
check_hook "missing settings for the login screen's Orca fail" "$orca"

new_root missing-setting
sed '/^background=/d' "$base/$theme_config" >"$root/$theme_config"
check_hook 'missing background setting fails and names the key' 'background='

new_root missing-background
rm "$root$background"
check_hook 'missing background file fails and names it' login-background

new_root absolute-background
sed 's#^background=.*#background=/usr/share/pictures/a.png#' "$base/$theme_config" >"$root/$theme_config"
check_hook 'missing background with a full path fails and names it' '/usr/share/pictures/a.png'
mkdir -p "$root/usr/share/pictures"
echo picture >"$root/usr/share/pictures/a.png"
check_hook 'background with a full path succeeds'

new_root empty-background
: >"$root$background"
check_hook 'empty background file fails and names it' login-background

new_root later-drop-in
printf '[Theme]\nCurrent=debian-breeze\n' >"$root/etc/sddm.conf.d/zz-other.conf"
check_hook 'later etc drop-in wins and reports the competing theme' "SDDM theme is 'debian-breeze', not vesper"

new_root main-config
printf '[Theme]\nCurrent=sugar\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
printf '[Theme]\nCurrent=maui\n' >"$root/etc/sddm.conf"
check_hook 'sddm.conf wins over kde_settings.conf and reports maui' "SDDM theme is 'maui', not vesper"

new_root vendor-earlier
printf '[Theme]\nCurrent=other\n' >"$root/usr/lib/sddm/sddm.conf.d/a.conf"
check_hook 'vendor drop-in sorting before vesper.conf loses'

new_root vendor-later
printf '[Theme]\nCurrent=other\n' >"$root/usr/lib/sddm/sddm.conf.d/zz.conf"
check_hook 'vendor drop-in sorting after vesper.conf wins and is reported' "SDDM theme is 'other', not vesper"

new_root settings-page
printf '[Theme]\nCurrent=sugar\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'System Settings choice in kde_settings.conf overrides Vesper' "SDDM theme is 'sugar', not vesper"

new_root other-section
printf '[Theme]\nCurrent=sugar\n[General]\nCurrent=vesper\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'Current in General leaves the Theme setting at sugar' "SDDM theme is 'sugar', not vesper"

new_root vesper-comment
printf '[Theme]\nCurrent=vesper # default\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'inline comment after vesper is ignored'

new_root sugar-comment
printf '[Theme]\nCurrent=sugar # vesper\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'inline comment after sugar is omitted from the diagnostic' "SDDM theme is 'sugar', not vesper"

new_root backup-drop-in
printf '[Theme]\nCurrent=sugar\n' >"$root/etc/sddm.conf.d/kde_settings.conf.bak"
check_hook 'drop-in with a .bak suffix still selects sugar' "SDDM theme is 'sugar', not vesper"

new_root hidden-drop-in
printf '[Theme]\nCurrent=sugar\n' >"$root/etc/sddm.conf.d/.hidden"
check_hook 'hidden drop-in is ignored'

new_root section-reset
printf '[Theme]\nCurrent=vesper\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
printf 'Current=sugar\n' >"$root/etc/sddm.conf.d/zz-other.conf"
check_hook 'section resets before reading the next drop-in'

new_root appearance-only
printf '[Theme]\nCursorTheme=other\nFont=Other,10\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'System Settings cursor and font overrides preserve the vesper theme'

new_root autologin
printf '[Autologin]\nUser=user\nSession=plasma.desktop\n' >"$root/etc/sddm.conf"
check_hook 'live-config autologin preserves the drop-in theme'

new_root spaced-current
printf '[Theme]\nCurrent  =  vesper\n' >"$root/$sddm_config"
check_hook 'Current accepts spaces around the equals sign'
