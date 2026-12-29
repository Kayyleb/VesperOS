#!/bin/sh
# appearance_test.sh
#
# vesper-appearance: light and dark mode and the accent, with stand-ins for Plasma's own tools.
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

script=src/vesper-settings/usr/bin/vesper-appearance
root=$PWD
test_shell=${APPEARANCE_TEST_SHELL:-sh}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[ "$(git ls-files -s -- "$script" | awk '{print $1}')" = 100755 ] ||
    fail 'vesper-appearance must be executable in git (100755)'
[ "$(head -n 1 "$script")" = '#!/bin/sh' ] || fail 'expected a #!/bin/sh shebang'
sh -n "$script" || fail 'vesper-appearance failed sh -n'
make -s -f Makefile -f - appearance-test-scripts >"$work/lint" <<'MAKE'
.PHONY: appearance-test-scripts
appearance-test-scripts:
	@printf '%s\n' $(wildcard $(SCRIPTS))
MAKE
grep -Fxq "$script" "$work/lint" || fail 'make lint SCRIPTS must include vesper-appearance'
echo 'PASS: git mode, shebang, shell syntax, and make lint coverage'

share=$root/src/vesper-theme/usr/share
VESPER_SCHEMES_DIR=$share/color-schemes
VESPER_LNF_DIR=$share/plasma/look-and-feel
VESPER_CHANGEICONS=''
HOME=$work/home
XDG_CONFIG_HOME=$HOME/.config
APPEARANCE_CALLS=$work/calls
kdeglobals=$XDG_CONFIG_HOME/kdeglobals
applets=$XDG_CONFIG_HOME/plasma-org.kde.plasma.desktop-appletsrc
mkdir -p "$work/bin" "$XDG_CONFIG_HOME" "$work/no-themes"
export VESPER_SCHEMES_DIR VESPER_LNF_DIR HOME XDG_CONFIG_HOME APPEARANCE_CALLS
export VESPER_CHANGEICONS

cat >"$work/bin/plasma-stub" <<'SH'
#!/bin/sh
set -eu

command=${0##*/}
{
    printf '%s' "$command"
    printf ' <%s>' "$@"
    printf '\n'
} >>"$APPEARANCE_CALLS"

config=$XDG_CONFIG_HOME/kdeglobals
if [ "$command" = plasma-apply-colorscheme ]; then
    [ "$#" -eq 1 ] || exit 2
    set -- --file kdeglobals --group General --key ColorScheme "$1"
fi

case $command in
    plasma-changeicons) exit 0 ;;
    plasma-apply-lookandfeel) exit 2 ;;
    kreadconfig6|kwriteconfig6|plasma-apply-colorscheme) ;;
    *) exit 2 ;;
esac

[ "$#" -ge 6 ] && [ "$1" = --file ] && [ "$3" = --group ] || exit 2
case $2 in
    kdeglobals) file=$config ;;
    /*) file=$2 ;;
    *) exit 2 ;;
esac
section=[$4]
shift 4
while [ "$1" = --group ]; do
    section=$section\[$2\]
    shift 2
done
[ "$1" = --key ] || exit 2
key=$2
shift 2

if [ "$command" = kreadconfig6 ]; then
    [ "$#" -eq 0 ] || exit 2
    awk -v section="$section" -v key="$key" '
        /^\[/ { in_section = ($0 == section) }
        in_section && index($0, key "=") == 1 {
            print substr($0, length(key) + 2)
            exit
        }
    ' "$file"
else
    [ "$#" -eq 1 ] && [ "$file" = "$config" ] || exit 2
    awk -v section="$section" -v key="$key" -v value="$1" '
        function add_missing_key() {
            if (in_section && !written) {
                print key "=" value
                written = 1
            }
        }
        /^\[/ {
            add_missing_key()
            in_section = ($0 == section)
        }
        in_section && index($0, key "=") == 1 {
            print key "=" value
            written = 1
            next
        }
        { print }
        END {
            add_missing_key()
            if (!written) {
                print section
                print key "=" value
            }
        }
    ' "$file" >"$file.new"
    mv "$file.new" "$file"
fi
SH
chmod +x "$work/bin/plasma-stub"
for tool in kreadconfig6 kwriteconfig6 plasma-apply-colorscheme plasma-apply-lookandfeel plasma-changeicons; do
    ln -s plasma-stub "$work/bin/$tool"
done

printf '[Containments][1][Wallpaper][org.kde.image][General]\nImage=file:///custom-wallpaper.png\n[Containments][2]\nformfactor=2\n' >"$applets"
cp "$applets" "$work/applets.original"
touch -t 200001010000 "$applets" "$work/applets.original"

seed_scheme() {
    printf '[General]\n' >"$kdeglobals"
    if [ "$#" -gt 0 ]; then
        printf 'ColorScheme=%s\n' "$1" >>"$kdeglobals"
    fi
}

run_appearance() {
    : >"$APPEARANCE_CALLS"
    status=0
    (cd "$work" && PATH="$work/bin:$PATH" "$test_shell" "$root/$script" "$@") \
        >"$work/stdout" 2>"$work/stderr" || status=$?
    if grep -Eq '^plasma-apply-lookandfeel |^kwriteconfig6 .*([Ww]allpaper|plasma-org\.kde\.plasma\.desktop-appletsrc)' "$APPEARANCE_CALLS"; then
        cat "$APPEARANCE_CALLS" >&2
        fail "$label invoked a global-theme, wallpaper, or applet layout change"
    fi
    cmp -s "$applets" "$work/applets.original" &&
        [ -z "$(find "$applets" -newer "$work/applets.original" -print)" ] ||
        fail "$label touched plasma-org.kde.plasma.desktop-appletsrc"
}

expect_success() {
    if [ "$status" -ne 0 ]; then
        cat "$work/stderr" >&2
        fail "$label exited $status"
    fi
}

expect_stdout() {
    diff -u "$1" "$work/stdout" || fail "$label produced unexpected stdout"
}

expect_no_writes() {
    if grep -Ev '^kreadconfig6 ' "$APPEARANCE_CALLS"; then
        fail "$label made an apply or write call"
    fi
}

check_status() {
    label=$1
    printf '%s\n' "$2" >"$work/expected"
    run_appearance
    expect_success
    expect_stdout "$work/expected"
    expect_no_writes
    printf 'PASS: %s\n' "$label"
}

seed_scheme
check_status 'no arguments with no ColorScheme' 'mode=light accent=neutral'
seed_scheme VesperDarkSage
check_status 'no arguments with VesperDarkSage' 'mode=dark accent=sage'
seed_scheme BreezeDark
check_status 'no arguments with BreezeDark' 'mode=light accent=neutral'

# Use the same Python standard library available to the generators to read JSON.
python3 -I - >"$work/accents" <<'PY'
import json
from pathlib import Path

accents = json.loads(Path("design/tokens.json").read_text())["accents"]
if len(accents) != 5 or len(set(accents)) != 5:
    raise SystemExit("FAIL: expected five distinct accents in design/tokens.json")
print(*sorted(accents), sep="\n")
PY
label='--list'
run_appearance --list
expect_success
expect_stdout "$work/accents"
expect_no_writes
echo 'PASS: --list prints the five token accents in sorted order'

capitalize() {
    printf '%s%s' "$(printf '%s' "$1" | cut -c1 | tr '[:lower:]' '[:upper:]')" \
        "$(printf '%s' "$1" | cut -c2-)"
}

check_change() {
    expected_mode=$1
    expected_accent=$2
    shift 2
    label="$* -> $expected_mode/$expected_accent"
    scheme=Vesper$(capitalize "$expected_mode")$(capitalize "$expected_accent")
    case $expected_mode in
        dark) package=org.vesper.desktop; icons=Fluent-dark ;;
        light) package=org.vesper.desktop.light; icons=Fluent-light ;;
    esac
    defaults=$VESPER_LNF_DIR/$package/contents/defaults
    [ -f "$VESPER_SCHEMES_DIR/$scheme.colors" ] || fail "missing $scheme.colors"

    run_appearance "$@"
    expect_success
    printf 'mode=%s accent=%s\n' "$expected_mode" "$expected_accent" >"$work/expected"
    expect_stdout "$work/expected"
    grep -Fxq "kreadconfig6 <--file> <$defaults> <--group> <kdeglobals> <--group> <Icons> <--key> <Theme>" \
        "$APPEARANCE_CALLS" || fail "$label did not read the matching global theme's icon default"

    cat >"$work/expected-writes" <<EOF
plasma-apply-colorscheme <$scheme>
kwriteconfig6 <--file> <kdeglobals> <--group> <Icons> <--key> <Theme> <$icons>
kwriteconfig6 <--file> <kdeglobals> <--group> <KDE> <--key> <LookAndFeelPackage> <$package>
EOF
    grep -v '^kreadconfig6 ' "$APPEARANCE_CALLS" >"$work/writes" || :
    sort "$work/writes" >"$work/sorted-writes"
    sort "$work/expected-writes" >"$work/sorted-expected"
    diff -u "$work/sorted-expected" "$work/sorted-writes" || fail "$label made unexpected apply or write calls"

    for setting in "General:ColorScheme:$scheme" "Icons:Theme:$icons" "KDE:LookAndFeelPackage:$package"; do
        group=${setting%%:*}
        entry=${setting#*:}
        key=${entry%%:*}
        value=${entry#*:}
        awk -v section="[$group]" -v entry="$key=$value" '
            /^\[/ { in_section = ($0 == section) }
            in_section && $0 == entry { found = 1 }
            END { exit !found }
        ' "$kdeglobals" || fail "$label did not persist [$group] $key=$value"
    done
    printf 'PASS: %s\n' "$label"
}

seed_scheme
check_change dark sage --mode dark --accent sage
check_change light sage --mode light
check_change light amber --accent amber
check_change dark amber --mode toggle
check_change light amber --mode toggle
check_change light sage --accent SAGE

check_error() {
    diagnostic=$1
    shift
    label=$*
    cp "$kdeglobals" "$work/kdeglobals.before"
    run_appearance "$@"
    [ "$status" -ne 0 ] || fail "$label unexpectedly succeeded"
    if ! grep -Fq "$diagnostic" "$work/stderr"; then
        cat "$work/stderr" >&2
        fail "$label should report '$diagnostic' on stderr"
    fi
    expect_no_writes
    cmp -s "$kdeglobals" "$work/kdeglobals.before" || fail "$label modified kdeglobals"
    printf 'PASS: rejects %s before applying or writing\n' "$label"
}

check_error 'unknown mode' --mode blue
check_error 'unknown accent' --accent purple
check_error 'unknown accent' --accent 'sa ge'
check_error 'unknown accent' --accent ../x
check_error 'vesper-appearance' --mode
check_error 'vesper-appearance' --unknown
(VESPER_LNF_DIR=$work/no-themes check_error 'global theme org.vesper.desktop not found' --mode dark)

for mode in light dark; do
    while IFS= read -r accent; do
        check_change "$mode" "$accent" --mode "$mode" --accent "$accent"
    done <"$work/accents"
done

# Icons somebody chose stay; those of KDE's own themes make way.
for icons in Papirus:Papirus breeze-dark:Fluent-light breeze:Fluent-light; do
    printf '[General]\nColorScheme=VesperDarkSage\n[Icons]\nTheme=%s\n' "${icons%:*}" >"$kdeglobals"
    label="--mode light with the icons ${icons%:*}"
    run_appearance --mode light
    expect_success
    grep -qx "Theme=${icons#*:}" "$kdeglobals" && grep -qx ColorScheme=VesperLightSage "$kdeglobals" ||
        fail "$label: $(cat "$kdeglobals")"
    printf 'PASS: %s\n' "$label"
done
# Another accent says nothing about icons, unless the scheme before wasn't Vesper's.
for case in VesperLightSage:Fluent-dark:Fluent-dark VesperLightSage:breeze:breeze VesperLightSage::Fluent-light BreezeLight:breeze:Fluent-light; do
    before=${case#*:}
    before=${before%:*}
    printf '[General]\nColorScheme=%s\n[Icons]\nTheme=%s\n' "${case%%:*}" "$before" >"$kdeglobals"
    label="--accent amber from ${case%%:*} with the icons '$before'"
    run_appearance --accent amber
    expect_success
    grep -qx "Theme=${case##*:}" "$kdeglobals" && grep -qx ColorScheme=VesperLightAmber "$kdeglobals" ||
        fail "$label: $(cat "$kdeglobals")"
    printf 'PASS: %s\n' "$label"
done
seed_scheme VesperLightAmber

label='icon helper override'
VESPER_CHANGEICONS="$work/bin/plasma-changeicons" run_appearance --mode dark --accent sage
expect_success
printf '%s\n' 'plasma-changeicons <Fluent-dark>' >"$work/expected-helper"
grep '^plasma-changeicons ' "$APPEARANCE_CALLS" >"$work/helper-calls" || :
diff -u "$work/expected-helper" "$work/helper-calls" || fail "$label used unexpected helper arguments"
if grep -Fq 'kwriteconfig6 <--file> <kdeglobals> <--group> <Icons> <--key> <Theme>' "$APPEARANCE_CALLS"; then
    fail "$label also wrote the icon theme through the fallback"
fi
printf 'PASS: %s\n' "$label"

echo 'PASS: changes preserve wallpaper and applet layout without applying a global theme'

VESPER_CHANGEICONS='' # sh keeps what was set for a function
export XDG_STATE_HOME="$work/state"
seen=$XDG_STATE_HOME/vesper/icons-mode
settings() { printf '[General]\nColorScheme=%s\n[Icons]\nTheme=%s\n[KDE]\nLookAndFeelPackage=%s\n' "$1" "$2" "$3"; }
# In place of its wait of a second: no wait, and what somebody changes meanwhile ($work/meanwhile), once.
cat >"$work/bin/sleep" <<EOF
#!/bin/sh
[ "\$*" = 1 ] || { echo "waits '\$*', not a second" >&2; exit 1; }
[ ! -f "$work/meanwhile" ] || mv "$work/meanwhile" "$kdeglobals"
EOF
chmod +x "$work/bin/sleep"

# check_follow WHAT LAST SCHEME ICONS THEME: the mode seen last (- for none), and the settings after a
# choice elsewhere; then ICONS THEME as they must be, and the mode it must remember.
check_follow() {
    label="--follow: $1"
    rm -rf "$XDG_STATE_HOME"
    mkdir -p "${seen%/*}"
    [ "$2" = - ] || echo "$2" >"$seen"
    settings "$3" "$4" "$5" >"$kdeglobals"
    run_appearance --follow
    expect_success
    [ ! -s "$work/stdout" ] && [ ! -s "$work/stderr" ] || fail "$label says something"
    settings "$3" "$6" "$7" >"$work/expected"
    diff -u "$work/expected" "$kdeglobals" || fail "$label"
    [ "$(cat "$seen" 2>/dev/null || echo -)" = "$8" ] || fail "$label remembers $(cat "$seen")"
    # Not even the same value again: each write is a change for every KDE program.
    [ "$4 $5" != "$6 $7" ] || expect_no_writes
    run_appearance --follow
    expect_success
    expect_no_writes
    printf 'PASS: %s\n' "$label"
}
light=org.vesper.desktop.light
dark=org.vesper.desktop
check_follow 'a dark scheme chosen in light mode' light VesperDarkSage Fluent-light $light Fluent-dark $dark dark
check_follow 'a light scheme chosen in dark mode' dark VesperLightNeutral Fluent-dark $dark Fluent-light $light light
check_follow 'another accent of the same mode' light VesperLightAmber Fluent-light $light Fluent-light $light light
check_follow 'icons somebody chose stay in the other mode' light VesperDarkSage Papirus $light Papirus $dark dark
check_follow "Vesper's dark icons, chosen in light mode" light VesperLightSage Fluent-dark $light Fluent-dark $light light
check_follow "Vesper's light icons, chosen in dark mode" dark VesperDarkSage Fluent-light $dark Fluent-light $dark dark
check_follow 'the first time it only remembers' - VesperDarkSage Fluent-light $light Fluent-light $light dark
check_follow 'a scheme that is not from Vesper' dark BreezeDark Fluent-dark $dark Fluent-dark $dark dark
check_follow 'another global theme' light VesperDarkSage breeze org.kde.breeze.desktop breeze org.kde.breeze.desktop dark
# KDE's theme page and its light and dark buttons write the theme first, the scheme later.
check_follow 'a global theme whose scheme is still to come' light VesperLightSage Fluent-light $dark Fluent-light $dark light
check_follow 'a global theme, icons still to come' light VesperDarkNeutral Fluent-light $dark Fluent-light $dark dark
check_follow "only the icons of Vesper's dark theme" light VesperLightSage Fluent-dark $dark Fluent-dark $dark light

# check_meanwhile WHAT, SCHEME ICONS THEME when it starts in light mode, the same three as somebody
# changes them while it runs, and ICONS THEME as they must be in the end.
check_meanwhile() {
    label="--follow: $1"
    echo light >"$seen"
    settings "$2" "$3" "$4" >"$kdeglobals"
    settings "$5" "$6" "$7" >"$work/meanwhile"
    run_appearance --follow
    expect_success
    [ ! -e "$work/meanwhile" ] || fail "$label doesn't wait"
    settings "$5" "$8" "$9" >"$work/expected"
    diff -u "$work/expected" "$kdeglobals" || fail "$label"
    printf 'PASS: %s\n' "$label"
}
check_meanwhile 'dark, and light again at once' VesperDarkSage Fluent-light $light VesperLightSage Fluent-dark $dark Fluent-light $light
check_meanwhile 'a scheme chosen while it ran for something else' VesperLightSage Fluent-light $light VesperDarkSage Fluent-light $light Fluent-dark $dark
check_meanwhile "KDE's dark button" VesperLightSage Fluent-light $dark VesperDarkSage Fluent-dark $dark Fluent-dark $dark
rm "$work/bin/sleep"
check_error 'vesper-appearance' --follow --mode dark

# What runs it: a watch on KDE's settings, on in every graphical session.
units=src/vesper-settings/usr/lib/systemd/user
grep -qx 'PathChanged=%E/kdeglobals' $units/vesper-icons.path && grep -qx 'PartOf=graphical-session.target' $units/vesper-icons.path &&
    grep -qx 'Wants=vesper-icons.service' $units/vesper-icons.path ||
    fail 'vesper-icons.path must watch kdeglobals while the session lasts'
grep -qx '/usr/lib/systemd/user/vesper-icons.path /usr/lib/systemd/user/graphical-session.target.wants/vesper-icons.path' \
    src/vesper-settings/debian/links || fail 'vesper-icons.path is not on'
grep -qx 'ExecStart=/usr/bin/vesper-appearance --follow' $units/vesper-icons.service &&
    grep -qx 'StartLimitIntervalSec=0' $units/vesper-icons.service || fail 'vesper-icons.service'
echo 'PASS: a new color scheme starts it'
