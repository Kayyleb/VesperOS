#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export LC_ALL=C

hook=config/hooks/live/0160-login.hook.chroot
wallpaper_hook=config/hooks/live/0150-wallpaper.hook.chroot
includes=config/includes.chroot
sddm_config=usr/lib/sddm/sddm.conf.d/vesper.conf
theme_dir=usr/share/sddm/themes/breeze
theme_config=$theme_dir/theme.conf.user

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Use the same Python standard library available to the generators.
python3 -I - "$includes/$sddm_config" "$includes/$theme_config" <<'PY'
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
require(sddm.get("Theme", "Current", fallback="") == "breeze",
        "vesper.conf must set [Theme] Current=breeze")
family = tokens["font"]["family"]
require(sddm.get("Theme", "Font", fallback="").startswith(family),
        f"vesper.conf [Theme] Font must start with {family!r}")
print("PASS: vesper.conf selects Breeze and uses the token font family")

theme = read_ini(sys.argv[2])
require(theme.get("General", "type", fallback="") == "image",
        "theme.conf.user must set [General] type=image")
width, height = max(tokens["wallpaper"]["sizes"], key=lambda size: size[0] * size[1])
expected = f"/usr/share/wallpapers/Vesper/contents/images_dark/{width}x{height}.png"
require(theme.get("General", "background", fallback="") == expected,
        f"theme.conf.user must set [General] background={expected}")
print("PASS: theme.conf.user selects the largest dark wallpaper by pixel area")
PY

grep -Eq '^[[:space:]]*sddm-theme-breeze[[:space:]]*$'     config/package-lists/desktop.list.chroot ||
    fail 'desktop.list.chroot must include sddm-theme-breeze'
echo 'PASS: desktop package list includes sddm-theme-breeze'

# System Settings > Login Screen saves to /etc/sddm.conf.d/kde_settings.conf; a Vesper file
# in that folder would sort after it and undo the user's choice.
[ ! -e "$includes/etc/sddm.conf.d" ] ||
    fail 'Vesper SDDM defaults belong in usr/lib/sddm/sddm.conf.d, not etc/sddm.conf.d'
echo 'PASS: Vesper SDDM defaults stay out of etc/sddm.conf.d'

[ -f "$wallpaper_hook" ] && [ -f "$hook" ] &&
    [ "$(printf '%s\n' "$hook" "$wallpaper_hook" | sort | head -n 1)" = "$wallpaper_hook" ] ||
    fail 'login hook must sort after the wallpaper hook'
echo 'PASS: login hook sorts after the wallpaper hook'

background=$(sed -n 's/^background=//p' "$includes/$theme_config")
[ -n "$background" ] || fail 'theme.conf.user needs a background= line to build the fixture'

base=$work/base
mkdir -p "$base/${sddm_config%/*}" "$base/etc/sddm.conf.d" "$base/$theme_dir" "${base}${background%/*}"
cp "$includes/$sddm_config" "$base/$sddm_config"
cp "$includes/$theme_config" "$base/$theme_config"
printf 'Item {}\n' >"$base/$theme_dir/Main.qml"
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
check_hook 'missing Main.qml fails and names the Breeze package' 'sddm-theme-breeze'

new_root missing-setting
sed '/^background=/d' "$base/$theme_config" >"$root/$theme_config"
check_hook 'missing background setting fails and names the key' 'background='

new_root missing-background
rm "$root$background"
check_hook 'missing background file fails and names the wallpaper path' "$background"

new_root empty-background
: >"$root$background"
check_hook 'empty background file fails and names the wallpaper path' "$background"

new_root later-drop-in
printf '[Theme]\nCurrent=debian-breeze\n' >"$root/etc/sddm.conf.d/zz-other.conf"
check_hook 'later etc drop-in wins and reports the competing theme' 'debian-breeze'

new_root main-config
printf '[Theme]\nCurrent=maui\n' >"$root/etc/sddm.conf"
check_hook 'sddm.conf wins over etc drop-ins and reports the competing theme' 'maui'

new_root vendor-earlier
printf '[Theme]\nCurrent=other\n' >"$root/usr/lib/sddm/sddm.conf.d/a.conf"
check_hook 'vendor drop-in sorting before vesper.conf loses'

new_root vendor-later
printf '[Theme]\nCurrent=other\n' >"$root/usr/lib/sddm/sddm.conf.d/zz.conf"
check_hook 'vendor drop-in sorting after vesper.conf wins and is reported' 'other'

new_root settings-page
printf '[Theme]\nCurrent=sugar\n' >"$root/etc/sddm.conf.d/kde_settings.conf"
check_hook 'System Settings choice in kde_settings.conf overrides Vesper' 'sugar'

new_root autologin
printf '[Autologin]\nUser=user\nSession=plasma.desktop\n' >"$root/etc/sddm.conf"
check_hook 'live-config autologin preserves the drop-in theme'

new_root spaced-current
printf '[Theme]\nCurrent  =  breeze\n' >"$root/$sddm_config"
check_hook 'Current accepts spaces around the equals sign'
