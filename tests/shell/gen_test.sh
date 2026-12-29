#!/bin/sh
# gen_test.sh
#
# The generators in tools/gen: the files in the repository are what they make, and bad colors
# and sizes are refused.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d /tmp/vesper-gen.XXXXXXXX)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work" PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE

tokens=design/tokens.json
logo="$work/logo"
colors="$work/colors"
wallpapers="$work/wallpapers"
lookandfeel="$work/look-and-feel"
plasmatheme="$work/Vesper"
installer="$work/installer"
bootsplash="$work/bootsplash"
share=config/includes.chroot/usr/share
theme=src/vesper-theme/usr/share
committed_logo=design/logo
committed_lookandfeel="$theme/plasma/look-and-feel"
committed_plasmatheme="$theme/plasma/desktoptheme/Vesper"
committed_branding=config/includes.chroot/etc/calamares/branding/vesper
committed_icons="$share/icons/hicolor/scalable/apps"
committed_welcome=src/vesper-welcome/usr/share
committed_logo_icon=src/vesper-branding/usr/share/icons/hicolor/scalable/apps
committed_bootloaders=config/bootloaders
finish=src/vesper-theme/wallpapers.sh
failed=0

run_case() {
    label=$1
    shift
    # Run each case with errexit outside an if condition so it stops at its first failure.
    set +e
    (set -e; "$@") >"$work/case.log" 2>&1
    status=$?
    set -e
    case $status in
        0) printf 'PASS: %s\n' "$label" ;;
        *) printf 'FAIL: %s\n' "$label"
           cat "$work/case.log"
           failed=1 ;;
    esac
}

gen_colors() {
    output=$1
    shift
    python3 tools/gen/colorschemes.py --out "$output" "$@"
}

gen_logo() {
    output=$1
    shift
    python3 -I -B tools/gen/logo.py --out "$output/design" --icons "$output/icons" --welcome "$output/welcome" "$@"
}

gen_wallpaper() {
    output=$1
    shift
    python3 tools/gen/wallpaper.py --out "$output" "$@"
}

gen_lookandfeel() {
    output=$1
    shift
    python3 tools/gen/lookandfeel.py --out "$output" "$@"
}

gen_plasmatheme() {
    output=$1
    shift
    python3 tools/gen/plasmatheme.py --out "$output" "$@"
}

gen_installer() {
    output=$1
    shift
    python3 tools/gen/installer.py --out "$output/branding" --icons "$output/icons" "$@"
}

gen_bootsplash() {
    output=$1
    shift
    python3 -I -B tools/gen/bootsplash.py --out "$output" "$@"
}

change_token() {
    python3 -I - "$tokens" "$@" <<'PY'
import json
import sys
from pathlib import Path

source, destination, *changes = sys.argv[1:]
tokens = json.loads(Path(source).read_text())
assert len(changes) % 2 == 0, 'expected a JSON value for each token path'
for key, value in zip(changes[::2], changes[1::2]):
    fields = key.split('.')
    target = tokens
    for field in fields[:-1]:
        target = target[field]
    target[fields[-1]] = json.loads(value)
Path(destination).write_text(json.dumps(tokens))
PY
}

compare_outputs() {
    python3 -I - "$@" <<'PY'
import sys
from pathlib import Path

left, right = map(Path, sys.argv[1:3])
pattern = sys.argv[3] if len(sys.argv) == 4 else '**/*'
assert left.is_dir() and right.is_dir(), f'expected directories: {left}, {right}'
left_paths = {path.relative_to(left) for path in left.glob(pattern)}
right_paths = {path.relative_to(right) for path in right.glob(pattern)}
assert left_paths == right_paths, (
    f'{left} only: {sorted(left_paths - right_paths)}; '
    f'{right} only: {sorted(right_paths - left_paths)}'
)
for relative in sorted(left_paths):
    a, b = left / relative, right / relative
    if not (a.is_dir() and b.is_dir()):
        assert a.is_file() and b.is_file(), f'expected files: {a}, {b}'
        assert a.read_bytes() == b.read_bytes(), f'different bytes: {a}, {b}'
PY
}

logo_generate() {
    gen_logo "$logo"
    logo_files "$logo" all
    # What the build of the vesper-branding package asks for: nothing of Welcome's.
    gen_logo "$work/logo-own" --skip-welcome
    logo_files "$work/logo-own" own
}

logo_files() { # FOLDER all|own
    python3 -I - "$@" <<'PY'
import sys
from pathlib import Path

out = Path(sys.argv[1])
files = {'design/vesper-light.svg', 'design/vesper-dark.svg',
         'design/vesper-icon.svg', 'icons/vesper.svg'}
if sys.argv[2] == 'all':
    files |= {'welcome/icons/hicolor/scalable/apps/vesper-welcome.svg',
              'welcome/vesper/welcome/mark-light.svg', 'welcome/vesper/welcome/mark-dark.svg'}
expected = files | {parent.as_posix() for path in files for parent in Path(path).parents} - {'.'}
actual = {path.relative_to(out).as_posix() for path in out.rglob('*')}
assert actual == expected, f'missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
assert all((out / path).is_file() for path in files), 'expected SVG files'
PY
}

logo_committed() {
    compare_outputs "$1" "$committed_logo"
    compare_outputs "$2" "$committed_logo_icon" 'vesper.svg'
    compare_outputs "$3/icons/hicolor/scalable/apps" "$committed_welcome/icons/hicolor/scalable/apps" 'vesper-welcome.svg'
    compare_outputs "$3/vesper/welcome" "$committed_welcome/vesper/welcome" 'mark-*.svg'
}

check_logo_svg() {
    python3 -I - "$@" <<'PY'
import json
import math
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

out, token_file = map(Path, sys.argv[1:])
logo = json.loads(token_file.read_text())['logo']
tile = logo['tile']
x, y, width, height = logo['view_box']
ns = 'http://www.w3.org/2000/svg'


def tags(parent):
    return [child.tag for child in parent]


for name, mode, pixels in (
    ('design/vesper-light.svg', 'light', None),
    ('design/vesper-dark.svg', 'dark', None),
    ('welcome/vesper/welcome/mark-light.svg', 'light', None),
    ('welcome/vesper/welcome/mark-dark.svg', 'dark', None),
    ('design/vesper-icon.svg', 'tile', 256),
    ('icons/vesper.svg', 'tile', 128),
    ('welcome/icons/hicolor/scalable/apps/vesper-welcome.svg', 'welcome_tile', 128),
):
    path = out / name
    svg = ET.parse(path).getroot()
    assert svg.tag == f'{{{ns}}}svg', path
    box = tuple(map(float, svg.attrib['viewBox'].split()))
    size = tuple(float(svg.attrib[key]) for key in ('width', 'height'))
    group = svg[-1]

    if mode in ('tile', 'welcome_tile'):
        assert box == (0, 0, 512, 512) and size == (pixels, pixels), path
        assert tags(svg) == [f'{{{ns}}}rect', f'{{{ns}}}g'], path
        rect = svg[0]
        assert tuple(float(rect.get(key, '0')) for key in ('x', 'y', 'width', 'height')) == box, path
        assert math.isclose(float(rect.attrib['rx']), 512 * tile['radius'], abs_tol=0.00005), path
        assert rect.get('fill') == logo[mode]['fill'], path
        center = (256, 256)
        expected_scale = 512 * tile['mark_width'] / width
    else:
        assert box == (x, y, width, height) and size == (2 * width, 2 * height), path
        assert tags(svg) == [f'{{{ns}}}title', f'{{{ns}}}g'] and svg[0].text == 'Vesper', path
        center = (x + width / 2, y + height / 2)
        expected_scale = 1

    transform = group.attrib['transform']
    match = re.fullmatch(r'translate\(([^ ]+) ([^ )]+)\) scale\(([^ )]+)\) translate\(([^ ]+) ([^ )]+)\)',
                         transform)
    assert match, (path, transform)
    tx, ty, scale, dx, dy = map(float, match.groups())
    assert math.isclose(scale, expected_scale, abs_tol=0.00005), (path, transform)
    assert (tx, ty) == center and (dx, dy) == (-x - width / 2, -y - height / 2), (path, transform)

    assert tags(group) == [f'{{{ns}}}path'] * 2, path
    root, star = group
    stroke = root.attrib.copy()
    assert float(stroke.pop('stroke-width')) == logo['root_width'], path
    assert stroke == {
        'd': logo['root'], 'fill': 'none', 'stroke': logo[mode]['root'],
        'stroke-linecap': 'butt', 'stroke-linejoin': 'miter', 'stroke-miterlimit': '4',
    }, (path, stroke)
    assert star.attrib == {'d': logo['star'], 'fill': logo[mode]['star']}, (path, star.attrib)
PY
}

logo_changed_tokens() {
    # Vary the view box, paths, stroke and tile dimensions. Each star is allowed
    # to match a background, even though this would fail a contrast check.
    change_token "$work/logo-changed.json" \
        logo.view_box '[-13, 5, 100, 80]' logo.root '"M0 30 L5 34 L10 10 L50 10"' \
        logo.star '"M52 8 L54 10 L52 12 Z"' logo.root_width '6.5' \
        logo.light.root '"#000000"' logo.dark.root '"#ffffff"' logo.tile.root '"#eeeeee"' \
        logo.light.star '"#ffffff"' modes.light.surface.view '"#ffffff"' \
        logo.dark.star '"#000000"' modes.dark.sky '"#000000"' \
        logo.tile.star '"#123456"' logo.tile.fill '"#123456"' \
        logo.tile.radius '0.18' logo.tile.mark_width '0.72' \
        logo.welcome_tile.fill '"#fedcba"' logo.welcome_tile.root '"#012345"' logo.welcome_tile.star '"#654321"'
    gen_logo "$work/logo-changed" --tokens "$work/logo-changed.json"
    check_logo_svg "$work/logo-changed" "$work/logo-changed.json"
}

logo_deterministic() {
    gen_logo "$work/logo-second"
    compare_outputs "$logo" "$work/logo-second"
}

logo_idempotent() {
    cp -R "$logo" "$work/logo-before-repeat"
    find "$logo" -type f -exec touch -t 200001010000 {} +
    gen_logo "$logo"
    compare_outputs "$logo" "$work/logo-before-repeat"
    python3 -I - "$logo" <<'PY'
import sys
from datetime import datetime
from pathlib import Path

for path in Path(sys.argv[1]).rglob('*.svg'):
    assert datetime.fromtimestamp(path.stat().st_mtime) == datetime(2000, 1, 1), f'{path}: rewritten'
PY
}

expect_logo_rejection() {
    generator=$1
    rejected=$2
    status=0
    "$generator" "$rejected" --tokens "$work/logo-invalid.json" 2>"$work/logo.stderr" || status=$?
    if [ "$status" -ne 1 ]; then
        printf '%s exited %s, expected 1\n' "$generator" "$status"
        cat "$work/logo.stderr"
        return 1
    fi
}

reject_logo_with_seeded_outputs() {
    fixture=$(mktemp -d "$work/seeded.XXXXXXXX")
    reference="$fixture/reference"
    seeded="$fixture/output"
    cp -R "$2" "$reference"
    # Seed every output with different bytes so even a write of valid output is visible.
    find "$reference" -type f -exec sh -c '
        for file do
            printf "existing output\000\377\n" >"$file" || exit 1
        done
    ' sh {} +
    cp -R "$reference" "$seeded"
    expect_logo_rejection "$1" "$seeded"
    compare_outputs "$seeded" "$reference"
    cat "$work/logo.stderr"
    if [ "$1" = gen_logo ]; then
        grep -Fxq 'logo check failed:' "$work/logo.stderr"
    fi
}

logo_reject_geometry() {
    change_token "$work/logo-invalid.json" "$1" "$2"
    reject_logo_with_seeded_outputs gen_logo "$logo"
    grep -Fq "$1:" "$work/logo.stderr"
}

logo_reject_nonfinite() {
    # 1e999 is valid JSON syntax and overflows to infinity when decoded.
    change_token "$work/logo-overflow.json" "$1" "$2"
    sed 's/"1e999"/1e999/g' "$work/logo-overflow.json" >"$work/logo-invalid.json"
    reject_logo_with_seeded_outputs gen_logo "$logo"
    grep -Fq "$1:" "$work/logo.stderr"
}

tile_contrast_failure='tile root #123456 on tile #123456: 1.00:1, needs 3.0:1'

logo_reports_independent_failures() {
    change_token "$work/logo-invalid.json" logo.dark.star '"#12345g"' \
        logo.tile.root '"#123456"' logo.tile.fill '"#123456"'
    reject_logo_with_seeded_outputs gen_logo "$logo"
    grep -Fq 'logo.dark.star:' "$work/logo.stderr"
    grep -Fq "$tile_contrast_failure" "$work/logo.stderr"
}

generator_rejects_logo() {
    entry_point=$1
    valid_outputs=$2
    expected=$3
    shift 3
    change_token "$work/logo-invalid.json" "$@"
    reject_logo_with_seeded_outputs "$entry_point" "$valid_outputs"
    grep -Fq "$expected" "$work/logo.stderr"
}

logo_reject_contrast() {
    # Change the background only so a failure isolates the named pair.
    python3 -I - "$tokens" "$work/logo-invalid.json" "$@" <<'PY'
import json
import sys
from pathlib import Path

source, destination, *pairs = sys.argv[1:]
tokens = json.loads(Path(source).read_text())
for pair in pairs:
    mode, background, _ = pair.split(':')
    target = tokens
    *parents, field = background.split('.')
    for key in parents:
        target = target[key]
    target[field] = tokens['logo'][mode]['root']
Path(destination).write_text(json.dumps(tokens))
PY
    expect_logo_rejection gen_logo "$work/logo-rejected"
    [ ! -e "$work/logo-rejected" ]
    for pair do
        mode=${pair%%:*}
        background=${pair##*:}
        grep -E "$mode root #[0-9a-fA-F]{6} on $background #[0-9a-fA-F]{6}: 1\.00:1, needs 3\.0:1" "$work/logo.stderr"
    done
    [ "$(grep -c 'needs 3\.0:1' "$work/logo.stderr")" -eq "$#" ]

    mkdir -p "$work/logo-seeded-reference/design" "$work/logo-seeded-reference/icons" "$work/logo-seeded-reference/welcome/vesper/welcome"
    for file in design/vesper-light.svg design/vesper-dark.svg design/vesper-icon.svg icons/vesper.svg icons/other.svg \
        welcome/vesper/welcome/mark-light.svg welcome/vesper/welcome/mark-dark.svg; do
        printf 'existing %s\000\377\n' "$file" >"$work/logo-seeded-reference/$file"
    done
    cp -R "$work/logo-seeded-reference" "$work/logo-seeded"
    expect_logo_rejection gen_logo "$work/logo-seeded"
    compare_outputs "$work/logo-seeded" "$work/logo-seeded-reference"
    rm -r "$work/logo-seeded"
}

logo_bad_hex() {
    # Every logo color, the unchecked-contrast stars included, must be #rrggbb.
    for key in light.root light.star dark.root dark.star tile.fill tile.root tile.star \
        welcome_tile.fill welcome_tile.root welcome_tile.star; do
        change_token "$work/logo-invalid.json" "logo.$key" '"#12345g"'
        expect_logo_rejection gen_logo "$work/logo-bad-hex"
        grep -F "logo.$key: not a #rrggbb color: '#12345g'" "$work/logo.stderr"
        [ ! -e "$work/logo-bad-hex" ]
    done
}

logo_contrast_threshold() {
    # On white, #949494 has just over 3:1 contrast and #959595 has just under it.
    change_token "$work/logo-just-passes.json" logo.light.root '"#949494"' \
        modes.light.surface.window '"#ffffff"' modes.light.surface.view '"#ffffff"'
    gen_logo "$work/logo-just-passes" --tokens "$work/logo-just-passes.json"
    change_token "$work/logo-invalid.json" logo.light.root '"#959595"' \
        modes.light.surface.window '"#ffffff"' modes.light.surface.view '"#ffffff"'
    expect_logo_rejection gen_logo "$work/logo-just-fails"
    grep -F 'light root #959595 on light window #ffffff:' "$work/logo.stderr"
    [ ! -e "$work/logo-just-fails" ]
}

colors_generate() {
    gen_colors "$colors"
    python3 - "$colors" <<'PY'
import sys
from pathlib import Path

out = Path(sys.argv[1])
expected = {f'Vesper{mode}{accent}.colors'
            for mode in ('Light', 'Dark')
            for accent in ('Neutral', 'Sage', 'Amber', 'Rose', 'Blue')}
actual = {path.name for path in out.iterdir()}
assert actual == expected, f'missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
assert all((out / name).is_file() for name in expected), 'expected regular .colors files'
PY
}

check_colors() {
    python3 -B - "$colors" "$tokens" "$1" <<'PY'
import configparser
import json
import re
import sys
from pathlib import Path

out, token_file = map(Path, sys.argv[1:3])
modes = json.loads(token_file.read_text())['modes']


def rgb(value, context):
    assert re.fullmatch(r'[0-9]{1,3}(,[0-9]{1,3}){2}', value), f'{context}: bad RGB {value!r}'
    channels = tuple(map(int, value.split(',')))
    assert all(0 <= channel <= 255 for channel in channels), f'{context}: RGB out of range {value!r}'
    return channels


def check_format(scheme, text, name, mode, accent):
    sections = {
        'ColorEffects:Disabled', 'ColorEffects:Inactive', 'Colors:Button',
        'Colors:Complementary', 'Colors:Header', 'Colors:Selection', 'Colors:Tooltip',
        'Colors:View', 'Colors:Window', 'General', 'KDE', 'WM',
    }
    missing = sections.difference(scheme.sections())
    assert not missing, f'{name}: missing sections {sorted(missing)}'
    assert 'AccentColor' not in text, f'{name}: contains AccentColor'
    assert scheme['General']['ColorScheme'] == name, f'{name}: wrong ColorScheme'
    display = f'Vesper {mode.title()} ({accent.title()})'
    assert scheme['General']['Name'] == display, f'{name}: expected Name={display!r}'
    for section in scheme.sections():
        for role, value in scheme[section].items():
            if section.startswith('Colors:') or section == 'WM' or role == 'Color':
                rgb(value, f'{name} [{section}] {role}')


def check_palette(scheme, name, mode, accent):
    palette = modes[mode]
    accent_color = palette['accent'][accent]
    surface = palette['surface']
    dark_surface = modes['dark']['surface']
    expected = {
        'Selection': {'BackgroundNormal': accent_color, 'BackgroundAlternate': accent_color,
                      'ForegroundNormal': palette['on_accent']},
        'Window': {'BackgroundNormal': surface['window'], 'ForegroundNormal': palette['text']},
        'Tooltip': {'BackgroundNormal': surface['tooltip'], 'BackgroundAlternate': surface['tooltip']},
        'Complementary': {'BackgroundNormal': dark_surface['window'],
                          'BackgroundAlternate': dark_surface['window_alt']},
    }
    for section in scheme.sections():
        prefix, _, group = section.partition(':')
        if prefix == 'Colors' and group not in ('Tooltip', 'Complementary'):
            expected.setdefault(group, {}).update(DecorationFocus=accent_color, DecorationHover=accent_color)
    for group, roles in expected.items():
        for role, value in roles.items():
            context = f'{name} [Colors:{group}] {role}'
            actual = rgb(scheme[f'Colors:{group}'][role], context)
            assert actual == tuple(bytes.fromhex(value[1:])), f'{context}: expected {value}, got {actual}'


def luminance(channels):
    srgb = [channel / 255 for channel in channels]
    linear = [v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in srgb]
    return sum(weight * value for weight, value in zip((0.2126, 0.7152, 0.0722), linear))


def check_contrast(scheme, name):
    text_roles = ('Normal', 'Inactive', 'Active', 'Link', 'Visited', 'Negative', 'Neutral', 'Positive')
    for section in scheme.sections():
        if not section.startswith('Colors:'):
            continue
        group = scheme[section]
        for background in ('BackgroundNormal', 'BackgroundAlternate'):
            bg = luminance(rgb(group[background], f'{name} [{section}] {background}'))
            for suffix in text_roles:
                role = f'Foreground{suffix}'
                context = f'{name} [{section}] {role}'
                fg = luminance(rgb(group[role], context))
                ratio = (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
                assert ratio >= 4.5, f'{context} on {background}: {ratio:.4f}:1 < 4.5:1'


def mark_contrast(scheme, name):
    mark = luminance(rgb(scheme['Colors:Button']['DecorationFocus'], name))
    backing = luminance(rgb(scheme['Colors:Window']['BackgroundNormal'], name))
    ratio = (max(mark, backing) + 0.05) / (min(mark, backing) + 0.05)
    status = 'PASS' if ratio >= 3 else 'FAIL'
    print(f'{status}: {name} focus mark on backing {ratio:.4f}:1 (need 3:1)')
    return ratio >= 3


passed = True
for mode in ('light', 'dark'):
    for accent in ('neutral', 'sage', 'amber', 'rose', 'blue'):
        name = f'Vesper{mode.title()}{accent.title()}'
        text = (out / f'{name}.colors').read_text()
        scheme = configparser.ConfigParser(interpolation=None)
        scheme.optionxform = str
        scheme.read_string(text, source=name)
        if sys.argv[3] == 'format':
            check_format(scheme, text, name, mode, accent)
        elif sys.argv[3] == 'palette':
            check_palette(scheme, name, mode, accent)
        elif sys.argv[3] == 'mark':
            if not mark_contrast(scheme, name):
                passed = False
        else:
            check_contrast(scheme, name)
sys.exit(0 if passed else 1)
PY
}

reject_low_contrast() {
    change_token "$work/low-contrast.json" modes.light.semantic.link '"#c8c8d0"'
    if gen_colors "$1" --tokens "$work/low-contrast.json" 2>"$work/contrast.stderr"; then
        echo 'colorschemes.py accepted the low-contrast link color'
        return 1
    fi
    if ! awk '/VesperLightNeutral/ && /Colors:View/ && /ForegroundLink/ { found = 1 }
              END { exit !found }' "$work/contrast.stderr"; then
        echo 'stderr did not identify VesperLightNeutral [Colors:View] ForegroundLink'
        cat "$work/contrast.stderr"
        return 1
    fi
}

colors_reject_empty() {
    mkdir "$work/rejected-empty" "$work/empty-reference"
    reject_low_contrast "$work/rejected-empty"
    compare_outputs "$work/rejected-empty" "$work/empty-reference"
}

colors_reject_seeded() {
    mkdir "$work/rejected-reference"
    printf 'existing scheme\000\377\n' >"$work/rejected-reference/VesperLightNeutral.colors"
    printf 'stale scheme\n' >"$work/rejected-reference/VesperOld.colors"
    printf 'unrelated scheme\n' >"$work/rejected-reference/Breeze.colors"
    cp -R "$work/rejected-reference" "$work/rejected-seeded"
    reject_low_contrast "$work/rejected-seeded"
    compare_outputs "$work/rejected-seeded" "$work/rejected-reference"
}

colors_prune() {
    mkdir "$work/colors-prune"
    printf 'stale\n' >"$work/colors-prune/VesperOld.colors"
    printf 'keep me\000\377\n' >"$work/Breeze.colors"
    cp "$work/Breeze.colors" "$work/colors-prune/"
    gen_colors "$work/colors-prune"
    [ ! -e "$work/colors-prune/VesperOld.colors" ] || { echo 'VesperOld.colors remains'; return 1; }
    cmp "$work/Breeze.colors" "$work/colors-prune/Breeze.colors"
}

colors_deterministic() {
    gen_colors "$work/colors-second"
    compare_outputs "$colors" "$work/colors-second"
}

colors_idempotent() {
    cp -R "$colors" "$work/colors-before-repeat"
    gen_colors "$colors"
    compare_outputs "$colors" "$work/colors-before-repeat"
}

colors_bad_hex() {
    change_token "$work/bad-hex.json" modes.light.accent.neutral "$1"
    if gen_colors "$work/bad-hex-output" --tokens "$work/bad-hex.json"; then
        printf 'colorschemes.py accepted %s as an accent\n' "$1"
        return 1
    fi
}

wallpaper_generate() {
    gen_wallpaper "$wallpapers"
    python3 - "$wallpapers" <<'PY'
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
sizes = ('1440x900', '1920x1080', '1920x1200', '2560x1440', '3840x2160')
expected = {'metadata.json'} | {f'contents/{folder}/{size}.svg'
                              for folder in ('images', 'images_dark') for size in sizes}
actual = {path.relative_to(out).as_posix() for path in out.rglob('*') if not path.is_dir()}
assert actual == expected, f'missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
plugin = json.loads((out / 'metadata.json').read_text())['KPlugin']
assert plugin.get('Id') == 'Vesper', f'wrong KPlugin.Id: {plugin.get("Id")!r}'
assert plugin.get('Name') == 'Vesper', f'wrong KPlugin.Name: {plugin.get("Name")!r}'
PY
}

check_wallpaper_geometry() {
    python3 - "$1" <<'PY'
import math
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

exact = {'1440x900': '0 0 1440 900', '1920x1080': '0 45 1440 810',
         '1920x1200': '0 0 1440 900', '1000x1000': '270 0 900 900'}
contents = Path(sys.argv[1]) / 'contents'
for folder in ('images', 'images_dark'):
    paths = sorted((contents / folder).glob('*.svg'))
    assert paths, f'no SVGs in {contents / folder}'
    for path in paths:
        root = ET.parse(path).getroot()
        assert root.tag == '{http://www.w3.org/2000/svg}svg', f'{path}: expected an SVG root'
        width, height = path.stem.split('x')
        assert (root.get('width'), root.get('height')) == (width, height), f'{path}: wrong dimensions'
        box = root.attrib['viewBox']
        x, y, w, h = map(float, box.split())
        assert 0 <= x and 0 < w and x + w <= 1440, f'{path}: viewBox exceeds canvas width: {box}'
        assert 0 <= y and 0 < h and y + h <= 900, f'{path}: viewBox exceeds canvas height: {box}'
        assert math.isclose(w / h, int(width) / int(height), rel_tol=0, abs_tol=1e-3), (
            f'{path}: wrong viewBox aspect ratio: {box}'
        )
        assert math.isclose(x, (1440 - w) / 2, rel_tol=0, abs_tol=1e-3), f'{path}: off-center x: {box}'
        assert math.isclose(y, (900 - h) / 2, rel_tol=0, abs_tol=1e-3), f'{path}: off-center y: {box}'
        if path.stem in exact:
            assert box == exact[path.stem], f'{path}: viewBox {box!r}, expected {exact[path.stem]!r}'
PY
}

wallpaper_square_crop() {
    change_token "$work/square.json" wallpaper.sizes '[[1000,1000]]'
    gen_wallpaper "$work/square" --tokens "$work/square.json"
    for folder in images images_dark; do
        [ -f "$work/square/contents/$folder/1000x1000.svg" ] || {
            echo "missing $folder/1000x1000.svg"
            return 1
        }
    done
    check_wallpaper_geometry "$work/square"
}

wallpaper_scene() {
    python3 -I -B - "$wallpapers" "$tokens" <<'PY'
import json
import sys
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path('tools/gen').resolve()))
import wallpaper

out, token_file = map(Path, sys.argv[1:])
tokens = json.loads(token_file.read_text())
modes = tokens['modes']
ns = {'svg': 'http://www.w3.org/2000/svg'}

for mode, folder in (('light', 'images'), ('dark', 'images_dark')):
    paths = sorted((out / 'contents' / folder).glob('*.svg'))
    assert paths, f'no SVGs in {folder}'
    for path in paths:
        root = ET.parse(path).getroot()
        palette = modes[mode]
        ridges = root.findall('.//svg:path', ns)
        assert len(ridges) == 3, f'{path}: expected three ridge paths, got {len(ridges)}'
        assert [ridge.get('fill') for ridge in ridges] == palette['ridge'], f'{path}: wrong ridge fills'
        assert any(rect.get('fill') == palette['sky']
                   and (rect.get('width'), rect.get('height')) == ('1440', '900')
                   for rect in root.findall('.//svg:rect', ns)), f'{path}: missing sky rectangle'

        circles = root.findall('.//svg:circle', ns)
        moons = [circle for circle in circles if
                 (circle.get('cx'), circle.get('cy'), circle.get('r'), circle.get('fill'))
                 == ('1090', '230', '70', palette['moon'])]
        assert len(moons) == 1, f'{path}: expected one moon with the specified position, size and fill'
        stars = set(circles) - set(moons)
        if mode == 'light':
            assert not stars, f'{path}: found {len(stars)} star circles in light mode'
        else:
            assert len(stars) == 5, f'{path}: expected five star circles, got {len(stars)}'
            assert any(group.get('fill-opacity') == '0.5' and
                       set(group.findall('.//svg:circle', ns)) == stars
                       for group in root.findall('.//svg:g', ns)), f'{path}: missing star group with opacity 0.5'

scene = ET.fromstring('<svg>' + '\n'.join(wallpaper.scene(tokens, 'dark', keep_star=None)) + '</svg>')
stars = Counter(tuple(float(circle.attrib[attr]) for attr in ('cx', 'cy', 'r'))
                for circle in scene.findall('.//g/circle'))
assert stars == Counter(map(tuple, tokens['wallpaper']['stars'])), (
    f'wallpaper.scene(keep_star=None): expected every token star, got {stars}'
)
PY
}

wallpaper_prune() {
    images="$work/wallpaper-prune/contents/images"
    mkdir -p "$images"
    printf 'stale\n' >"$images/1024x768.svg"
    printf 'keep me\000\377\n' >"$work/notes.txt"
    cp "$work/notes.txt" "$images/"
    gen_wallpaper "$work/wallpaper-prune"
    [ ! -e "$images/1024x768.svg" ] || { echo '1024x768.svg remains'; return 1; }
    cmp "$work/notes.txt" "$images/notes.txt"
}

wallpaper_bad_size() {
    change_token "$work/zero-size.json" wallpaper.sizes '[[0,100]]'
    if gen_wallpaper "$work/zero-size-output" --tokens "$work/zero-size.json"; then
        echo 'wallpaper.py accepted 0x100 as a wallpaper size'
        return 1
    fi
}

wallpaper_bad_hex() {
    change_token "$work/bad-sky.json" modes.dark.sky '"#3f3f+6"'
    if gen_wallpaper "$work/bad-sky-output" --tokens "$work/bad-sky.json"; then
        echo 'wallpaper.py accepted #3f3f+6 as the dark sky color'
        return 1
    fi
}

wallpaper_deterministic() {
    gen_wallpaper "$work/wallpaper-second"
    compare_outputs "$wallpapers" "$work/wallpaper-second"
}

lookandfeel_generate() {
    gen_lookandfeel "$lookandfeel"
    python3 - "$lookandfeel" <<'PY'
import sys
from pathlib import Path

out = Path(sys.argv[1])
expected = {Path(package) / name
            for package in ('org.vesper.desktop.light', 'org.vesper.desktop')
            for name in ('metadata.json', 'contents/defaults',
                         'contents/layouts/org.kde.plasma.desktop-layout.js',
                         'contents/splash/Splash.qml')}
actual = {path.relative_to(out) for path in out.rglob('*') if not path.is_dir()}
assert actual == expected, f'missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
assert all((out / name).is_file() for name in expected), 'expected eight regular files'
PY
}

lookandfeel_metadata() {
    python3 - "$lookandfeel" <<'PY'
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
for package, name in (('org.vesper.desktop.light', 'Vesper Light'), ('org.vesper.desktop', 'Vesper Dark')):
    path = out / package / 'metadata.json'
    data = json.loads(path.read_text())
    assert data['KPackageStructure'] == 'Plasma/LookAndFeel', f'{path}: wrong KPackageStructure'
    assert data['KPlugin']['Id'] == package, f'{path}: wrong KPlugin.Id'
    assert data['KPlugin']['Name'] == name, f'{path}: expected KPlugin.Name={name!r}'
    assert data['X-Plasma-APIVersion'] == '2', f'{path}: expected string X-Plasma-APIVersion="2"'
PY
}

lookandfeel_defaults() {
    python3 -I - "$lookandfeel" "$theme" "$committed_lookandfeel" <<'PY'
import re
import sys
from pathlib import Path

out, share, committed = map(Path, sys.argv[1:])


def read_settings(path):
    settings = {}
    section = None
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith(('#', ';')):
            continue
        if line.startswith('[') and line.endswith(']'):
            section = line
        else:
            key, separator, value = line.partition('=')
            assert section and separator, f'{path}: invalid setting {line!r}'
            settings[section, key.strip()] = value.strip()
    return settings


for package, scheme, icons in (
    ('org.vesper.desktop.light', 'VesperLightNeutral', 'Fluent-light'),
    ('org.vesper.desktop', 'VesperDarkNeutral', 'Fluent-dark'),
):
    path = out / package / 'contents/defaults'
    settings = read_settings(path)
    expected = {
        ('[kdeglobals][General]', 'ColorScheme'): scheme,
        ('[kdeglobals][Icons]', 'Theme'): icons,
        ('[plasmarc][Theme]', 'name'): 'Vesper',
        ('[Wallpaper]', 'Image'): 'Vesper',
        ('[KSplash]', 'Theme'): package,
    }
    for (section, key), value in expected.items():
        actual = settings.get((section, key))
        assert actual == value, f'{path} {section}: expected {key}={value!r}, got {actual!r}'
    scheme_file = share / 'color-schemes' / f'{scheme}.colors'
    wallpaper = share / 'wallpapers' / settings['[Wallpaper]', 'Image']
    assert scheme_file.is_file(), f'missing committed color scheme: {scheme_file}'
    assert wallpaper.is_dir(), f'missing committed wallpaper package: {wallpaper}'

etc = Path('config/includes.chroot/etc')
path = etc / 'xdg/plasmarc'
assert read_settings(path).get(('[Theme]', 'name')) == 'Vesper', f'{path}: expected [Theme] name=Vesper'

skel = etc / 'skel/.config/kdeglobals'
if skel.exists():
    pinned = re.search(r'^\s*(?:(?:ColorScheme|AccentColor|widgetStyle)\s*=|\[Icons\])',
                       skel.read_text(), re.MULTILINE)
    assert pinned is None, f'{skel}: pins appearance with {pinned.group().strip()!r}'

path = etc / 'xdg/kdeglobals'
settings = read_settings(path)
for key, package in (
    ('LookAndFeelPackage', 'org.vesper.desktop.light'),
    ('DefaultLightLookAndFeel', 'org.vesper.desktop.light'),
    ('DefaultDarkLookAndFeel', 'org.vesper.desktop'),
):
    actual = settings.get(('[KDE]', key))
    assert actual == package, f'{path} [KDE]: expected {key}={package!r}, got {actual!r}'
    assert (committed / package).is_dir(), f'missing committed look-and-feel package: {committed / package}'
font = settings.get(('[General]', 'font'), '')
assert font.startswith('Inter,'), f"{path} [General]: expected font to start with 'Inter,', got {font!r}"
PY
}

check_layout() {
    python3 - "$tokens" "$@" <<'PY'
import ast
import json
import re
import subprocess
import sys
from pathlib import Path

token_file, out = map(Path, sys.argv[1:3])
mode = sys.argv[3]
size = json.loads(token_file.read_text())['size']
bar_height, dock_height = (
    (40, 80) if mode == 'resized' else (size['top_bar'], size['dock_button'] + 2 * size['dock_padding'])
)
properties = {
    'bar': {'location': 'top', 'height': bar_height, 'floating': False, 'lengthMode': 'fill'},
    'dock': {'location': 'bottom', 'height': dock_height, 'floating': True, 'lengthMode': 'fit',
             'alignment': 'center'},
}
bar_widgets = ['org.kde.plasma.panelspacer', 'org.vesper.searchbutton',
               'org.kde.plasma.systemtray', 'org.kde.plasma.digitalclock']
dock_widgets = ['org.vesper.launcher', 'org.kde.plasma.icontasks']
tasks = dock_widgets[1]
expected_launchers = [
    'applications:org.kde.dolphin.desktop',
    'preferred://browser',
    'applications:org.kde.konsole.desktop',
    'applications:org.kde.marknote.desktop',
    'applications:org.vesper.settings.qml.desktop',
]
paths = [out / package / 'contents/layouts/org.kde.plasma.desktop-layout.js'
         for package in ('org.vesper.desktop.light', 'org.vesper.desktop')]


def check_widgets(path, bar, dock):
    assert bar == bar_widgets, f'{path}: expected bar widgets {bar_widgets!r}, got {bar!r}'
    assert dock == dock_widgets, f'{path}: expected dock widgets {dock_widgets!r}, got {dock!r}'


if mode == 'node':
    stubs = """
const panels = [];
function currentActivity() { return "test-activity"; }
function desktopsForActivity(activity) { return [{}]; }
function Panel() {
    this.widgets = [];
    panels.push(this);
}
Panel.prototype.addWidget = function (id) {
    const widget = {
        id,
        currentConfigGroup: [],
        writes: [],
        writeConfig(key, value) {
            this.writes.push({group: this.currentConfigGroup.slice(), key, value});
        }
    };
    this.widgets.push(widget);
    return widget;
};
"""
    for path in paths:
        result = subprocess.run(
            ['node', '-'], input=stubs + path.read_text() + '\nconsole.log(JSON.stringify(panels));\n',
            text=True, stdout=subprocess.PIPE,
        )
        assert result.returncode == 0, f'{path}: node exited with status {result.returncode}'
        panels = json.loads(result.stdout)
        assert len(panels) == 2, f'{path}: expected two panels, got {len(panels)}'
        by_location = {panel.get('location'): panel for panel in panels}
        for expected in properties.values():
            panel = by_location.get(expected['location'], {})
            for key, value in expected.items():
                actual = panel.get(key)
                assert type(actual) is type(value) and actual == value, (
                    f'{path}: {expected["location"]} panel {key}: expected {value!r}, got {actual!r}'
                )
        top = by_location['top']['widgets']
        bottom = by_location['bottom']['widgets']
        check_widgets(path, [widget['id'] for widget in top], [widget['id'] for widget in bottom])
        clock = top[-1]['writes']
        expected_clock = [{'group': ['Appearance'], 'key': key, 'value': value} for key, value in (
            ('showDate', True), ('dateFormat', 'custom'), ('customDateFormat', 'ddd d MMM'),
            ('dateDisplayFormat', 1), ('use24hFormat', 0),
        )]
        # JSON distinguishes boolean writes from numbers, which compare equal in Python.
        assert json.dumps(clock, sort_keys=True) == json.dumps(expected_clock, sort_keys=True), (
            f'{path}: expected clock writes {expected_clock!r}, got {clock!r}'
        )
        launchers = [write for write in bottom[-1]['writes'] if write['key'] == 'launchers']
        assert launchers == [{'group': ['General'], 'key': 'launchers', 'value': expected_launchers}], (
            f'{path}: wrong icontasks launchers write: {launchers!r}'
        )
    sys.exit(0)

if mode == 'static':
    assert paths[0].read_bytes() == paths[1].read_bytes(), 'light and dark layouts differ'

for path in paths:
    script = path.read_text()
    assert 'org.kde.plasma.kickoff' not in script, f'{path}: contains Kickoff'
    for panel, expected in properties.items():
        for key, value in expected.items():
            if mode == 'resized' and key != 'height':
                continue
            matches = re.findall(rf'^\s*{panel}\.{key}\s*=\s*([^;\n]+);', script, re.MULTILINE)
            actual = [match.strip() for match in matches]
            assert actual == [json.dumps(value)], f'{path}: {panel}.{key}: expected {value!r}, got {actual!r}'
    if mode == 'resized':
        continue
    assert 'org.kde.plasma.appmenu' not in script, f'{path}: contains appmenu'
    widgets = [[ast.literal_eval(argument.strip())
                for argument in re.findall(rf'\b{panel}\s*\.\s*addWidget\s*\(([^)]*)\)', script)]
               for panel in ('bar', 'dock')]
    check_widgets(path, *widgets)
    task_widgets = re.findall(rf'\b([\w$]+)\s*=\s*dock\.addWidget\(\s*"{re.escape(tasks)}"\s*\)', script)
    writes = re.findall(r'\b([\w$]+)\.writeConfig\(\s*"launchers"\s*,\s*(\[[^\]]*\])\s*\)', script)
    assert len(writes) == 1, f'{path}: expected one launchers JSON array, got {writes!r}'
    receiver, array = writes[0]
    assert receiver in task_widgets, f'{path}: launchers must be written to the dock icontasks widget'
    launchers = json.loads(array)
    assert launchers == expected_launchers, f'{path}: wrong dock launchers: {launchers!r}'

if mode == 'static':
    packages = {line.partition('#')[0].strip()
                for path in Path('config/package-lists').glob('*.list.chroot')
                for line in path.read_text().splitlines()}
    providers = {
        'org.kde.dolphin.desktop': {'dolphin'},
        'org.kde.konsole.desktop': {'konsole'},
        'org.kde.marknote.desktop': {'marknote'},
    }
    for launcher in launchers:
        scheme, _, desktop_id = launcher.partition(':')
        if desktop_id == 'org.vesper.settings.qml.desktop':
            assert (Path('src/vesper-settings/usr/share/applications') / desktop_id).is_file(), (
                f'{launcher}: missing desktop file in its package'
            )
        elif scheme == 'applications':
            assert providers[desktop_id] & packages, f'{launcher}: no provider in package lists'
    required = {'dolphin', 'konsole', 'marknote', 'kde-plasma-desktop'}
    assert required <= packages, f'missing package list entries: {sorted(required - packages)}'
PY
}

lookandfeel_resize() {
    change_token "$work/panel-sizes.json" size.top_bar 40 size.dock_button 60
    gen_lookandfeel "$work/look-and-feel-resized" --tokens "$work/panel-sizes.json"
    check_layout "$work/look-and-feel-resized" resized
}

# The start screen between the login screen and the desktop: Vesper's pictures and colors, no
# text or logo of anybody, and the way from dark to light only in the light theme.
lookandfeel_splash() {
    change_token "$work/splash.json" modes.dark.sky '"#010203"' modes.light.sky '"#fdfcfb"'
    gen_lookandfeel "$work/look-and-feel-splash" --tokens "$work/splash.json"
    python3 -I - "$tokens" "$lookandfeel" "$work/splash.json" "$work/look-and-feel-splash" <<'PY'
import json
import re
import sys
from pathlib import Path

for token_file, out in (sys.argv[1:3], sys.argv[3:5]):
    modes = json.loads(Path(token_file).read_text())['modes']
    for package, scenes in (('org.vesper.desktop.light', ('dark', 'light')), ('org.vesper.desktop', ('dark',))):
        path = Path(out) / package / 'contents/splash/Splash.qml'
        text = path.read_text()
        code = re.sub(r'//.*', '', text.replace('file://', 'file:'))
        used = re.findall(r'picture: "(\w+)"\s+sky: "(#\w{6})"\s+ink: "(#\w{6})"', code)
        assert used == [(m, modes[m]['sky'], modes[m]['text']) for m in scenes], f'{path}: scenes {used}'
        assert set(re.findall(r'#[0-9a-fA-F]{6}', code)) == {c for _, *colors in used for c in colors}, \
            f'{path}: colors that are not from the tokens'
        assert code.count('OpacityAnimator') == len(scenes) - 1, f'{path}: way from dark to light'
        # Bound to the stage itself, it would start again with every step.
        assert ('running: light.canStart' in code) == (len(scenes) > 1), f'{path}: when the light comes'
        assert not re.search(r'\b(Text|Label|BusyIndicator)\b|kde\.svg|plasma\.svg', code), f'{path}: text or logo'
        assert re.search(r'property int stage\b', code), f'{path}: ksplashqml sets "stage"'
        assert '"file:/usr/share/vesper/start-screen/"' in code, f'{path}: folder of the pictures'
        assert '"-16x9" : "-16x10"' in code, f'{path}: names of the pictures'
PY
}

lookandfeel_deterministic() {
    gen_lookandfeel "$work/look-and-feel-second"
    compare_outputs "$lookandfeel" "$work/look-and-feel-second"
}

plasmatheme_generate() {
    gen_plasmatheme "$plasmatheme"
    python3 -I - "$plasmatheme" <<'PY'
import configparser
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
expected = {
    'metadata.json', 'plasmarc', 'widgets/panel-background.svg',
    'solid/widgets/panel-background.svg', 'widgets/tasks.svg', 'dialogs/background.svg',
}
actual = {path.relative_to(out).as_posix() for path in out.rglob('*') if not path.is_dir()}
assert actual == expected, f'{out}: missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
assert all((out / path).is_file() for path in expected), f'{out}: expected six regular files'

metadata = json.loads((out / 'metadata.json').read_text())
assert metadata['KPackageStructure'] == 'Plasma/Theme', 'wrong KPackageStructure'
assert metadata['KPlugin']['Id'] == out.name == 'Vesper', 'KPlugin.Id must match the Vesper directory'
assert metadata['X-Plasma-API'] == '5.0', 'expected string X-Plasma-API="5.0"'
settings = configparser.ConfigParser()
settings.read_string((out / 'plasmarc').read_text())
for section in ('AdaptiveTransparency', 'BlurBehindEffect'):
    assert settings[section].get('enabled') == 'true', f'plasmarc [{section}]: expected enabled=true'
PY
}

plasmatheme_deterministic() {
    gen_plasmatheme "$work/plasma-theme-second"
    compare_outputs "$plasmatheme" "$work/plasma-theme-second"
}

check_plasmatheme_svg() {
    python3 -I -B - "$plasmatheme" "$tokens" "$lookandfeel" "$@" <<'PY'
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

out, token_file, lookandfeel = map(Path, sys.argv[1:4])
check = sys.argv[4]
tokens = json.loads(token_file.read_text())
radius, size = tokens['radius'], tokens['size']
svg = '{http://www.w3.org/2000/svg}'
sides = ('top', 'bottom', 'left', 'right')
corners = ('topleft', 'topright', 'bottomleft', 'bottomright')
pieces = ('center',) + sides + corners
panel_paths = ('widgets/panel-background.svg', 'solid/widgets/panel-background.svg')


def style(element):
    return dict(tuple(part.strip() for part in rule.split(':', 1))
                for rule in element.get('style', '').split(';') if rule.strip())


def has_color_class(element):
    return any(name.startswith('ColorScheme-') for name in element.get('class', '').split())


def read_svg(path):
    root = ET.parse(path).getroot()
    assert root.tag == svg + 'svg', f'{path}: expected an SVG root'
    ids = {}
    for element in root.iter():
        ident = element.get('id')
        if ident is not None:
            assert ident not in ids, f'{path}: duplicate id {ident}'
            ids[ident] = element
    schemes = [element for element in root.iter(svg + 'style')
               if element.get('id') == 'current-color-scheme']
    assert len(schemes) == 1, f'{path}: expected one current-color-scheme style'
    colored = [element for element in root.iter() if has_color_class(element)]
    assert colored, f'{path}: expected ColorScheme-* classes'
    for element in colored:
        assert style(element).get('fill') == 'currentColor', f'{path}: expected fill:currentColor on {element.attrib}'
    return root, ids


def bounds(element):
    if element.tag == svg + 'rect':
        x, y, width, height = (float(element.get(attr, '0')) for attr in ('x', 'y', 'width', 'height'))
        return x, y, x + width, y + height
    if element.tag == svg + 'path':
        commands = re.split(r'([MALZ])', element.attrib['d'])
        assert not commands[0].strip(), f'unexpected path data: {element.attrib["d"]}'
        points = []
        for command, args in zip(commands[1::2], commands[2::2]):
            numbers = tuple(map(float, args.replace(',', ' ').split()))
            if command == 'Z':
                assert not numbers, 'unexpected arguments to closepath'
                continue
            if command == 'A':
                rx, ry, rotation, large_arc, _, x, y = numbers
                px, py = points[-1]
                # The emitted axis-aligned quarter arcs have their extrema at the endpoints.
                assert (rotation, large_arc, abs(x - px), abs(y - py)) == (0, 0, rx, ry), (
                    f'expected a quarter arc in {element.attrib["d"]}'
                )
            else:
                x, y = numbers
            points.append((x, y))
        xs, ys = zip(*points)
        return min(xs), min(ys), max(xs), max(ys)
    assert element.tag == svg + 'g' and len(element), f'expected a rect, path or nonempty group: {element.tag}'
    left, top, right, bottom = zip(*(bounds(child) for child in element))
    return min(left), min(top), max(right), max(bottom)


def dimensions(element):
    left, top, right, bottom = bounds(element)
    return right - left, bottom - top


def tile_depth(ids, ident, side):
    width, height = dimensions(ids[ident])
    return height if side in ('top', 'bottom') else width


def check_size(ids, ident, expected):
    actual = dimensions(ids[ident])
    assert actual == expected, f'{ident}: size {actual}, expected {expected}'


def check_tiles(ids, prefix, r):
    for piece in pieces:
        assert prefix + piece in ids, f'missing {prefix + piece}'
    for corner in corners:
        check_size(ids, prefix + corner, (r, r))
    for side in sides:
        ident = prefix + side
        assert tile_depth(ids, ident, side) == r, f'{ident}: expected depth {r}'


def margins(ids, prefix):
    result = {}
    for side in sides:
        ident = f'{prefix}hint-{side}-margin'
        assert ids[ident].tag == svg + 'rect', f'{ident}: expected a rect'
        result[side] = tile_depth(ids, ident, side)
    return result


def check_frame(ids, prefix, r):
    check_tiles(ids, prefix, r)
    return margins(ids, prefix)


def check_shadows(ids, r):
    padding = margins(ids, 'shadow-')
    for side, depth in padding.items():
        assert tile_depth(ids, f'shadow-{side}', side) == depth > 0, (
            f'shadow-{side}: expected depth equal to its positive hint margin ({depth})'
        )
    for corner in corners:
        for side in sides:
            if side in corner:
                length = r + padding[side]
                check_size(ids, f'shadow-{corner}', (length, length))
    return padding


if check == 'recolor':
    for rel in (*panel_paths, 'widgets/tasks.svg', 'dialogs/background.svg'):
        read_svg(out / rel)
elif check == 'panels':
    for rel in panel_paths:
        _, ids = read_svg(out / rel)
        for prefix, r in (('south-', radius['dock']), ('north-', radius['button']), ('', radius['button'])):
            padding = check_frame(ids, prefix, r)
            check_tiles(ids, 'mask-' + prefix, r)
            if prefix == 'south-':
                assert padding == dict.fromkeys(sides, size['dock_padding']), f'{rel}: wrong south margins {padding}'
            if prefix == 'north-':
                bar_padding = (size['top_bar'] - 24) // 2
                assert padding['top'] == padding['bottom'] == bar_padding, f'{rel}: wrong north margins {padding}'
        assert 'floating-center' in ids, f'{rel}: missing floating-center'
        assert margins(ids, 'floating-') == dict.fromkeys(sides, size['dock_margin']), f'{rel}: wrong floating gap'
        check_shadows(ids, radius['dock'])

    for package in ('org.vesper.desktop.light', 'org.vesper.desktop'):
        layout = lookandfeel / package / 'contents/layouts/org.kde.plasma.desktop-layout.js'
        heights = re.findall(r'^\s*dock\.height\s*=\s*(\d+)\s*;', layout.read_text(), re.MULTILINE)
        dock_height = size['dock_button'] + 2 * size['dock_padding']
        assert dock_height == 72 and heights == [str(dock_height)], (
            f'{layout}: expected 72 px from dock_button plus twice dock_padding; got {dock_height}, {heights}'
        )
elif check == 'opacity':
    normalized = []
    for rel, opacity in zip(panel_paths, (tokens['modes']['light']['panel']['alpha'], 1)):
        root, ids = read_svg(out / rel)
        for prefix in ('south-', 'north-', ''):
            for piece in pieces:
                ident = prefix + piece
                fills = [element for element in ids[ident].iter()
                         if 'ColorScheme-Background' in element.get('class', '').split()]
                assert fills, f'{rel}: missing background fill in {ident}'
        for element in root.iter():
            if 'ColorScheme-Background' in element.get('class', '').split():
                properties = style(element)
                actual = float(properties.pop('fill-opacity', '1'))
                assert actual == opacity, f'{rel}: background opacity {actual}, expected {opacity}'
                element.set('style', ';'.join(f'{name}:{value}' for name, value in sorted(properties.items())))
        normalized.append(ET.canonicalize(ET.tostring(root), strip_text=True))
    assert normalized[0] == normalized[1], 'translucent and solid panel SVGs differ beyond background fill-opacity'
elif check == 'tasks':
    sys.path.insert(0, 'tools/gen')
    from plasmatheme import TASK_STATES

    _, ids = read_svg(out / 'widgets/tasks.svg')
    assert TASK_STATES['focus'][0] == 'ColorScheme-Text', 'focus fill must use the window text color'
    normal_x, normal_y = bounds(ids['normal-topleft'])[:2]
    focused = ('focus', 'focus-hover')
    marks = {key for key in ids if key.endswith(('-mark', '-mark-backing'))}
    assert marks == {f'{state}-{part}' for state in focused for part in ('mark', 'mark-backing')}, marks
    assert TASK_STATES['focus-hover'] == ('ColorScheme-Text', 0.16), 'wrong focus-hover fill'
    opacity = {}
    for state in ('normal', 'hover', 'focus', 'focus-hover', 'minimized', 'attention', 'progress'):
        prefix = state + '-'
        check_frame(ids, prefix, radius['button'])
        x, y = bounds(ids[prefix + 'topleft'])[:2]
        dx, dy = x - normal_x, y - normal_y
        for piece in pieces:
            ident = prefix + piece
            group = ids[ident]
            marked = state in focused and piece == 'bottom'
            expected_count = 3 if marked else 1
            assert group.tag == svg + 'g' and len(group) == expected_count, f'{ident}: unexpected shapes'
            fill = group[0]
            assert fill.tag == svg + ('path' if piece in corners else 'rect'), f'{ident}: wrong shape'
            alpha = float(style(fill)['fill-opacity'])
            assert (fill.get('class'), alpha) == TASK_STATES[state], f'{ident}: wrong state fill'
            opacity[state] = alpha
            if state in focused:
                # All nine base pieces retain the normal frame geometry, translated as a unit.
                left, top, right, bottom = bounds(ids['normal-' + piece][0])
                assert bounds(fill) == (left + dx, top + dy, right + dx, bottom + dy), ident
            if marked:
                backing, mark = group[1:]
                for element, suffix, color in ((backing, 'mark-backing', 'ColorScheme-Background'),
                                               (mark, 'mark', 'ColorScheme-ButtonFocus')):
                    key = prefix + suffix
                    assert element is ids[key] and element.tag == svg + 'rect', f'{ident}: expected {key}'
                    assert element.get('class') == color, f'{key}: expected {color}'
                    assert float(style(element)['fill-opacity']) == 1, f'{key}: must be opaque'
                left, _, right, bottom = bounds(fill)
                assert bounds(mark) == (left, bottom - 4, right, bottom - 1), f'{ident}: wrong bar geometry'
                assert bounds(backing) == (left, bottom - 5, right, bottom), f'{ident}: wrong backing geometry'
    assert opacity['normal'] == 0, f'normal task opacity must be zero: {opacity}'
    assert 0 < opacity['minimized'] < opacity['hover'] < opacity['focus'] <= 1, f'wrong task opacities: {opacity}'
elif check == 'dialogs':
    _, ids = read_svg(out / 'dialogs/background.svg')
    check_frame(ids, '', radius['window'])
    check_tiles(ids, 'mask-', radius['window'])
    for piece in sides + corners:
        assert 'shadow-' + piece in ids, f'missing shadow-{piece}'
elif check == 'mutation':
    mutated = Path(sys.argv[5])
    for rel in panel_paths:
        _, original_ids = read_svg(out / rel)
        _, ids = read_svg(mutated / rel)
        for corner in corners:
            check_size(ids, 'south-' + corner, (30, 30))
        assert check_shadows(ids, 30) == check_shadows(original_ids, radius['dock']), (
            f'{rel}: shadow side depth changed with dock radius'
        )
else:
    raise AssertionError(f'unknown SVG check: {check}')
PY
}

plasmatheme_resize() {
    change_token "$work/dock-radius.json" radius.dock 30
    gen_plasmatheme "$work/plasma-theme-resized" --tokens "$work/dock-radius.json"
    check_plasmatheme_svg mutation "$work/plasma-theme-resized"
}

installer_generate() {
    gen_installer "$installer"
    cmp "$installer/branding/logo.svg" "$logo/design/vesper-icon.svg"
    # The installer's icon is the app icon with a badge drawn last, on top.
    python3 -I - "$installer/icons/vesper-installer.svg" "$logo/icons/vesper.svg" <<'PY'
import sys
from pathlib import Path

icon, plain = (Path(p).read_text().splitlines() for p in sys.argv[1:])
assert [line for line in icon if line not in plain], "no badge: the same icon as the launcher's"
assert icon[:-2] + icon[-1:] == plain, "more than one line was added"
assert icon[-2].startswith("<circle ") and "<path " in icon[-2], icon[-2]
PY
    python3 -I -B - "$installer" "$tokens" <<'PY'
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path("tools/gen").resolve()))
from installer import SLIDES

out, token_file = map(Path, sys.argv[1:])
expected = {
    "branding/branding.desc", "branding/show.qml", "branding/logo.svg", "branding/welcome.svg",
    "icons/vesper-installer.svg",
}
expected_paths = expected | {"branding", "icons"}
actual = {path.relative_to(out).as_posix() for path in out.rglob("*")}
assert actual == expected_paths, (
    f"missing {sorted(expected_paths - actual)}, extra {sorted(actual - expected_paths)}"
)
assert all((out / path).is_file() for path in expected), "expected branding and icon files"

tokens = json.loads(token_file.read_text())
light = tokens["modes"]["light"]
description = (out / "branding/branding.desc").read_text()
expected_keys = {
    "componentName": "vesper",
    "bootloaderEntryName": "Vesper",
    "productLogo": "logo.png",
    "productIcon": "logo.png",
    "productWelcome": "welcome.png",
    "slideshowAPI": "2",
    "SidebarBackground": light["surface"]["window_alt"],
    "SidebarText": light["text"],
    "SidebarBackgroundCurrent": light["accent"][tokens["default_accent"]],
    "SidebarTextCurrent": light["on_accent"],
}
for key, value in expected_keys.items():
    matches = re.findall(rf"^ *{key}: *([^\n]+)$", description, re.MULTILINE)
    assert len(matches) == 1 and matches[0].strip().strip('"\'') == value, (key, value, matches)

qml = (out / "branding/show.qml").read_text()
assert re.search(r"^import calamares\.slideshow 1\.0$", qml, re.MULTILINE)
slides = re.split(r"^\s*Slide\s*\{", qml, flags=re.MULTILINE)[1:]
assert len(slides) == len(SLIDES), f"expected {len(SLIDES)} Slide blocks, got {len(slides)}"
# Encryption is on by default, so this warning must be there, whatever SLIDES says.
assert any("passphrase" in slide and "Nobody can recover it" in slide for slide in slides), "no slide warns about the passphrase"
for slide, (title, body) in zip(slides, SLIDES):
    assert all(f'qsTr("{text}")' in slide for text in (title, body)), f"missing content for {title}"
PY
}

installer_committed() {
    compare_outputs "$1" "$committed_branding"
    compare_outputs "$2" "$committed_icons" 'vesper-installer.svg'
}

installer_deterministic() {
    gen_installer "$work/installer-second"
    compare_outputs "$installer" "$work/installer-second"
}

installer_reject_low_contrast() {
    background=$(python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)["modes"]["light"]["surface"]["window_alt"]))' <"$tokens")
    change_token "$work/installer-low-contrast.json" modes.light.text "$background"
    rejected=$work/installer-rejected
    mkdir -p "$rejected/branding" "$rejected/icons" "$work/installer-empty"
    status=0
    gen_installer "$rejected" --tokens "$work/installer-low-contrast.json" \
        2>"$work/installer.stderr" || status=$?
    if [ "$status" -ne 1 ]; then
        printf 'installer.py exited %s for low contrast, expected 1\n' "$status"
        cat "$work/installer.stderr"
        return 1
    fi
    grep -E 'SidebarText .*1\.00:1.*4\.5:1' "$work/installer.stderr"
    compare_outputs "$rejected/branding" "$work/installer-empty"
    compare_outputs "$rejected/icons" "$work/installer-empty"
}

bootsplash_committed() {
    python3 -I - "$1" "$committed_bootloaders" <<'PY'
import sys
from pathlib import Path

out, committed = map(Path, sys.argv[1:])
files = {'splash.svg', 'grub-pc/live-theme/theme.txt', 'isolinux/stdmenu.cfg'}
directories = {'grub-pc', 'grub-pc/live-theme', 'isolinux'}
expected = files | directories
actual = {path.relative_to(out).as_posix() for path in out.rglob('*')}
assert actual == expected, f'missing {sorted(expected - actual)}, extra {sorted(actual - expected)}'
assert all((out / path).is_dir() for path in directories), f'{out}: expected bootloader directories'
for path in sorted(files):
    assert (out / path).is_file(), f'{out / path}: expected a file'
    assert (out / path).read_bytes() == (committed / path).read_bytes(), f'{out / path}: differs from committed file'
PY
}

bootsplash_generate() {
    gen_bootsplash "$bootsplash"
    bootsplash_committed "$bootsplash"
}

bootsplash_deterministic() {
    gen_bootsplash "$work/bootsplash-second"
    compare_outputs "$bootsplash" "$work/bootsplash-second"
}

check_bootsplash_svg() {
    python3 -I -B - "$@" <<'PY'
import json
import math
import re
import sys
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path('tools/gen').resolve()))
import wallpaper

svg, token_file = map(Path, sys.argv[1:])
tokens = json.loads(token_file.read_text())
wp = tokens['wallpaper']
dark = tokens['modes']['dark']
logo = tokens['logo']
ns = {'svg': 'http://www.w3.org/2000/svg'}
root = ET.parse(svg).getroot()
assert root.tag == f'{{{ns["svg"]}}}svg', f'{svg}: missing SVG root'
size = (800, 600)
assert (root.get('width'), root.get('height')) == ('800', '600'), f'{svg}: wrong dimensions'
box = tuple(map(float, root.attrib['viewBox'].split()))
expected_box = wallpaper.viewbox(wp['canvas'], size)
assert box == expected_box, f'{svg}: viewBox {box}, expected {expected_box}'
x, y, width, height = box

assert any(rect.get('fill') == dark['sky'] and
           tuple(float(rect.attrib[attr]) for attr in ('width', 'height')) == tuple(wp['canvas'])
           for rect in root.findall('.//svg:rect', ns)), f'{svg}: missing dark sky'
ridge_paths = root.findall('svg:path', ns)
assert [(path.get('d'), path.get('fill')) for path in ridge_paths] == list(zip(wp['ridges'], dark['ridge'])), (
    f'{svg}: wrong dark ridge paths or fills'
)
groups = root.findall('svg:g[svg:path]', ns)
assert len(groups) == 1, f'{svg}: expected one group with mark paths'
mark_paths = groups[0].findall('svg:path', ns)
assert root.findall('.//svg:path', ns) == ridge_paths + mark_paths and len(mark_paths) == 2, (
    f'{svg}: expected the ridges followed by the root and star'
)
mark_root, star = mark_paths
assert mark_root.get('d') == logo['root'] and mark_root.get('fill') == 'none', f'{svg}: wrong logo root'
assert mark_root.get('stroke') == logo['dark']['root'], f'{svg}: wrong logo stroke color'
assert float(mark_root.attrib['stroke-width']) == logo['root_width'], f'{svg}: wrong logo stroke width'
assert star.attrib == {'d': logo['star'], 'fill': logo['dark']['star']}, f'{svg}: wrong logo star'

transform = groups[0].attrib['transform']
match = re.fullmatch(r'translate\(([^ ]+) ([^ )]+)\) scale\(([^ )]+)\) translate\(([^ ]+) ([^ )]+)\)',
                     transform)
assert match, f'{svg}: wrong logo transform {transform}'
tx, ty, scale, dx, dy = map(float, match.groups())
lx, ly, lw, lh = logo['view_box']
s = width / size[0]
logo_width = 64 * lw / lh
expected_transform = (x + (64 + logo_width / 2) * s, y + 102 * s, 64 * s / lh,
                      -lx - lw / 2, -ly - lh / 2)
assert all(math.isclose(actual, expected, abs_tol=0.00005)
           for actual, expected in zip((tx, ty, scale, dx, dy), expected_transform)), (
    f'{svg}: wrong logo position or scale: {transform}'
)

circles = root.findall('.//svg:circle', ns)
moon = tuple(wp['moon'][attr] for attr in ('cx', 'cy', 'r'))
positions = {circle: tuple(float(circle.attrib[attr]) for attr in ('cx', 'cy', 'r'))
             for circle in circles}
moons = [circle for circle in circles if positions[circle] == moon and circle.get('fill') == dark['moon']]
assert len(moons) == 1, f'{svg}: expected one moon with token geometry and dark fill'

texts = root.findall('.//svg:text', ns)
assert Counter(text.text for text in texts) == Counter(('Vesper', '@VERSION@')), f'{svg}: wrong title or version'
fills = {'Vesper': dark['text'], '@VERSION@': dark['sub']}
title_x = 64 + logo_width + 18
positions_px = {'Vesper': (title_x, 120), '@VERSION@': (title_x + 2, 156)}
for text in texts:
    assert text.get('font-family') == tokens['font']['family'], f'{svg}: wrong font for {text.text}'
    assert text.get('fill') == fills[text.text], f'{svg}: wrong fill for {text.text}'
    px, py = positions_px[text.text]
    assert math.isclose(float(text.attrib['x']), x + px * s, abs_tol=0.00005), f'{svg}: wrong x for {text.text}'
    assert math.isclose(float(text.attrib['y']), y + py * s, abs_tol=0.00005), f'{svg}: wrong y for {text.text}'


def in_title_box(star):
    sx, sy, _ = star
    px, py = (sx - x) * size[0] / width, (sy - y) * size[1] / height
    return 48 <= px <= 400 and 56 <= py <= 172


stars = Counter(positions[circle] for circle in circles if circle not in moons)
inside = [star for star in stars if in_title_box(star)]
assert not inside, f'{svg}: star centers in the title box: {inside}'
expected = Counter(tuple(star) for star in wp['stars'] if not in_title_box(star))
assert stars == expected, f'{svg}: missing stars {expected - stars}, extra stars {stars - expected}'
PY
}

bootsplash_title_edges() {
    # For the default canvas, the title box spans x=192..720 and y=84..258.
    # Put one star on each edge and one just outside each edge.
    change_token "$work/title-edges.json" wallpaper.stars \
        '[[192,150,2],[720,150,2],[300,84,2],[300,258,2],[191,150,2],[721,150,2],[300,83,2],[300,259,2]]'
    gen_bootsplash "$work/bootsplash-edges" --tokens "$work/title-edges.json"
    check_bootsplash_svg "$work/bootsplash-edges/splash.svg" "$work/title-edges.json"
}

bootsplash_grub_theme() {
    # live-build 1:20250505+deb13u1, share/bootloaders/grub-pc/live-theme/theme.txt
    cat >"$work/upstream-theme.txt" <<'GRUB'
desktop-image: "../splash.png"
title-color: "#ffffff"
title-font: "Unifont Regular 16"
title-text: "Live Boot Menu with GRUB"
message-font: "Unifont Regular 16"
terminal-font: "Unifont Regular 16"

#help bar at the bottom
+ label {
        top = 100%-50
        left = 0
        width = 100%
        height = 20
        text = "@KEYMAP_SHORT@"
        align = "center"
        color = "#ffffff"
	font = "Unifont Regular 16"
}

#boot menu
+ boot_menu {
        left = 10%
        width = 80%
        top = 52%
        height = 48%-80
        item_color = "#a8a8a8"
	item_font = "Unifont Regular 16"
        selected_item_color= "#ffffff"
	selected_item_font = "Unifont Regular 16"
        item_height = 16
        item_padding = 0
        item_spacing = 4
	icon_width = 0
	icon_heigh = 0
	item_icon_space = 0
}

#progress bar
+ progress_bar {
        id = "__timeout__"
        left = 15%
        top = 100%-80
        height = 16
        width = 70%
        font = "Unifont Regular 16"
        text_color = "#000000"
        fg_color = "#ffffff"
        bg_color = "#a8a8a8"
        border_color = "#ffffff"
        text = "@TIMEOUT_NOTIFICATION_LONG@"
}
GRUB
    python3 -I - "$bootsplash/grub-pc/live-theme/theme.txt" "$work/upstream-theme.txt" "$tokens" <<'PY'
import json
import re
import sys
from itertools import dropwhile
from pathlib import Path

theme, reference, token_file = map(Path, sys.argv[1:])
dark = json.loads(token_file.read_text())['modes']['dark']
palette = {dark[role] for role in ('text', 'sub', 'sky')}
colors = {'title-color', 'color', 'item_color', 'selected_item_color',
          'text_color', 'fg_color', 'bg_color', 'border_color'}
expected = reference.read_bytes().decode('utf-8').splitlines(keepends=True)
actual = list(dropwhile(lambda line: line.startswith('#'),
                        theme.read_bytes().decode('utf-8').splitlines(keepends=True)))
assert len(actual) == len(expected), f'{theme}: expected {len(expected)} template lines, got {len(actual)}'
values = {}
for number, (before, after) in enumerate(zip(expected, actual), 1):
    key = re.match(r'^\s*([\w-]+)\s*[:=]', before)
    key = key[1] if key else None
    context = f'{theme}: template line {number}'
    if key in colors or key == 'title-text':
        prefix, _, rest = before.partition('"')
        old_value, _, suffix = rest.partition('"')
        match = re.fullmatch(re.escape(prefix) + r'"([^"]*)"' + re.escape(suffix), after)
        assert match, f'{context}: expected only the {key} value to change, got {after!r}'
        value = match[1]
        assert value != old_value, f'{context}: upstream {key} value remains'
        if key == 'title-text':
            assert value == '', f'{context}: expected an empty title, got {value!r}'
        else:
            assert re.fullmatch(r'#[0-9a-fA-F]{6}', value) and value in palette, (
                f'{context}: {key} must use a dark text, sub or sky color, got {value!r}'
            )
            values[key] = value
    else:
        assert after == before, f'{context}: expected {before!r}, got {after!r}'
assert values['selected_item_color'] != values['item_color'], f'{theme}: selection matches regular text'
PY
}

bootsplash_isolinux_menu() {
    # live-build 1:20250505+deb13u1, share/bootloaders/syslinux_common/stdmenu.cfg
    cat >"$work/upstream-stdmenu.cfg" <<'ISOLINUX'
menu background splash.png
menu color title	* #FFFFFFFF *
menu color border	* #00000000 #00000000 none
menu color sel		* #ffffffff #76a1d0ff *
menu color hotsel	1;7;37;40 #ffffffff #76a1d0ff *
menu color tabmsg	* #ffffffff #00000000 *
menu color help		37;40 #ffdddd00 #00000000 none
menu vshift 12
menu rows 10
menu helpmsgrow 15
# The command line must be at least one line from the bottom.
menu cmdlinerow 16
menu timeoutrow 16
menu tabmsgrow 18
menu tabmsg Press ENTER to boot or TAB to edit a menu entry
ISOLINUX
    python3 -I - "$bootsplash/isolinux/stdmenu.cfg" "$work/upstream-stdmenu.cfg" "$tokens" <<'PY'
import json
import re
import sys
from itertools import dropwhile
from pathlib import Path

menu, reference, token_file = map(Path, sys.argv[1:])
dark = json.loads(token_file.read_text())['modes']['dark']
text = menu.read_bytes().decode('utf-8')
assert '76a1d0' not in text.lower(), f'{menu}: Debian blue remains'
expected = reference.read_bytes().decode('utf-8').splitlines(keepends=True)
actual = list(dropwhile(lambda line: line.startswith('#'), text.splitlines(keepends=True)))
assert len(actual) == len(expected), f'{menu}: expected {len(expected)} template lines, got {len(actual)}'
argb = re.compile(r'#[0-9a-fA-F]{8}(?=\s|$)')
for number, (before, after) in enumerate(zip(expected, actual), 1):
    context = f'{menu}: template line {number}'
    if before.startswith('menu color '):
        assert argb.sub('#AARRGGBB', after) == argb.sub('#AARRGGBB', before), (
            f'{context}: expected the template with #AARRGGBB colors, got {after!r}'
        )
        colors = argb.findall(after)
        assert len(colors) == len(argb.findall(before)), f'{context}: malformed #AARRGGBB color'
        role = before.split()[2]
        if role in ('sel', 'hotsel'):
            background = '#33' + dark['text'][1:].lower()
            assert colors[1].lower() == background, f'{context}: expected {role} background {background}'
    else:
        assert after == before, f'{context}: expected {before!r}, got {after!r}'
PY
}

launcher_tokens() {
    output="$work/Tokens.qml"
    python3 -B tools/gen/launcher.py --tokens "$tokens" --out "$output" --skip-welcome
    cmp "$output" "src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.launcher/contents/ui/Tokens.qml"
    check_launcher_tokens "$tokens" "$output"

    # Distinct fixture values catch hardcoded literals and swapped equal-valued tokens.
    python3 - "$tokens" "$work/launcher.json" <<'PY'
import json
import sys
from pathlib import Path

source, dest = map(Path, sys.argv[1:])
data = json.loads(source.read_text())
for i, mode in enumerate(('dark', 'light')):
    for j, key in enumerate(('panel_solid', 'text', 'sub', 'border', 'hover', 'scrim', 'shadow')):
        n = 10 * i + j + 1
        color = f'#{n:02x}{2*n:02x}{3*n:02x}'
        data['modes'][mode][key] = color if key in ('text', 'sub') else {'hex': color, 'alpha': n / 20}
data['selection_alpha'] = 0.39
data['radius'].update(launcher=31, button=23, row=19, keycap=8)
dest.write_text(json.dumps(data))
PY
    python3 -B tools/gen/launcher.py --tokens "$work/launcher.json" --out "$output" --skip-welcome
    check_launcher_tokens "$work/launcher.json" "$output"
}

check_launcher_tokens() {
    python3 - "$@" <<'PY'
import json
import re
import sys
from pathlib import Path

source, output = map(Path, sys.argv[1:])
data = json.loads(source.read_text())
properties = dict(re.findall(r'^\s*readonly property \w+ (\w+):\s*(.+)$', output.read_text(), re.M))


def rgba(token, opaque=False):
    color = token['hex'] if isinstance(token, dict) else token
    alpha = token['alpha'] if isinstance(token, dict) and not opaque else 1
    channels = [f'{channel / 255:.4f}' for channel in bytes.fromhex(color[1:])]
    return 'Qt.rgba(' + ', '.join([*channels, f'{alpha:g}']) + ')'


for name in ('panel', 'text', 'sub', 'border', 'hover', 'scrim', 'shadow'):
    key = 'panel_solid' if name == 'panel' else name
    # The launcher panel is drawn opaque (no blur behind its window).
    dark, light = [rgba(data['modes'][mode][key], name == 'panel') for mode in ('dark', 'light')]
    assert properties[name] == f'dark ? {dark} : {light}', (source, name, properties[name])
expected = dict(selectionAlpha=data['selection_alpha'], panelWidth=760, panelTop=120, columns=6, maxResults=7)
# The panel stops above the floating dock: its height from the tokens plus 40 px.
size = data['size']
expected['dockReserve'] = size['dock_button'] + 2 * size['dock_padding'] + 40
for name, radius in [('panel', 'launcher'), ('tile', 'button'), ('row', 'row'), ('keycap', 'keycap')]:
    expected[name + 'Radius'] = data['radius'][radius]
for name, value in expected.items():
    assert properties[name] == str(value), (source, name, properties[name], value)
PY
}

welcome_tokens() {
    # The Welcome app's Tokens.qml comes out of the same generator as the launcher's.
    output="$work/welcome-Tokens.qml"
    python3 -B tools/gen/launcher.py --tokens "$tokens" --out "$work/launcher-Tokens.qml" --welcome-out "$output" >/dev/null
    cmp "$output" "$committed_welcome/vesper/welcome/Tokens.qml"
    python3 - "$tokens" "$output" <<'PY'
import json
import re
import sys
from pathlib import Path

source, output = map(Path, sys.argv[1:])
data = json.loads(source.read_text())
text = output.read_text()
properties = dict(re.findall(r'^\s*readonly property \w+ (\w+):\s*(.+)$', text, re.M))


def rgba(color):
    channels = [f'{channel / 255:.4f}' for channel in bytes.fromhex(color[1:])]
    return 'Qt.rgba(' + ', '.join([*channels, '1']) + ')'


dark, light = data['modes']['dark'], data['modes']['light']
assert properties['text'] == f"dark ? {rgba(dark['text'])} : {rgba(light['text'])}", properties['text']
assert properties['sub'] == f"dark ? {rgba(dark['sub'])} : {rgba(light['sub'])}", properties['sub']
assert properties['window'] == (
    f"dark ? {rgba(dark['surface']['window'])} : {rgba(light['surface']['window'])}"), properties['window']
# One swatch per accent, in order, dark and light from the tokens.
swatches = re.findall(r'^\s*"(\w+)": dark \? (Qt\.rgba\([^)]*\)) : (Qt\.rgba\([^)]*\))', text, re.M)
assert [name for name, _, _ in swatches] == data['accents'], swatches
for name, d, l in swatches:
    assert d == rgba(dark['accent'][name]) and l == rgba(light['accent'][name]), name
assert properties['cardRadius'] == str(data['radius']['launcher'])
assert properties['buttonRadius'] == str(data['radius']['button'])
PY
    # Text under 4.5:1 or a swatch under 3:1 on the window is refused, and nothing is written.
    # Values just under the limits pin them (4.46:1 text, 2.64:1 swatch); values just over
    # (4.73:1, 3.09:1) must still be accepted.
    python3 - "$tokens" "$work" <<'PY'
import json
import sys
from pathlib import Path

source, out = Path(sys.argv[1]), Path(sys.argv[2])
def variant(name, mode, key, value, accent=False):
    data = json.loads(source.read_text())
    if accent:
        data['modes'][mode]['accent'][key] = value
    else:
        data['modes'][mode][key] = value
    (out / f'{name}.json').write_text(json.dumps(data))
variant('low-text', 'light', 'sub', '#9a9ca3')
variant('low-main-text', 'light', 'text', '#747478')
variant('low-swatch', 'dark', 'sage', '#2a3a2e', accent=True)
variant('near-swatch', 'dark', 'sage', '#506454', accent=True)
variant('ok-text', 'light', 'sub', '#707074')
variant('ok-swatch', 'dark', 'sage', '#5c6e60', accent=True)
PY
    for good in ok-text ok-swatch; do
        python3 -B tools/gen/launcher.py --tokens "$work/$good.json" --out "$work/launcher-Tokens.qml" \
            --welcome-out "$work/accepted.qml" >"$work/accepted.out" 2>&1 || { echo "$good: refused"; return 1; }
    done
    for bad in low-text low-main-text low-swatch near-swatch; do
        rm -f "$work/refused.qml"
        if python3 -B tools/gen/launcher.py --tokens "$work/$bad.json" --out "$work/launcher-Tokens.qml" \
            --welcome-out "$work/refused.qml" >"$work/refused.out" 2>&1; then
            echo "$bad: accepted"
            return 1
        fi
        grep -q 'welcome tokens refused' "$work/refused.out"
        [ ! -e "$work/refused.qml" ]
    done
}

make_gen_outputs() {
    staging=$work/make-gen
    mkdir -p "$staging/tools/gen" "$staging/design"
    cp Makefile "$staging/"
    cp tools/gen/*.py "$staging/tools/gen/"
    cp "$tokens" "$staging/design/"
    (cd "$staging" && make --no-print-directory gen) >"$work/make-gen.log" 2>"$work/make-gen.stderr" || {
        cat "$work/make-gen.log" "$work/make-gen.stderr"
        return 1
    }
    logo_committed "$staging/$committed_logo" "$staging/$committed_logo_icon" "$staging/$committed_welcome"
    installer_committed "$staging/$committed_branding" "$staging/$committed_icons"
    # All the theme package's generated files, where the package takes them from.
    for part in color-schemes plasma wallpapers; do
        compare_outputs "$staging/$theme/$part" "$theme/$part"
    done
    bootsplash_committed "$staging/$committed_bootloaders"
}

python39_generators() {
    /usr/bin/python3 -I -B tools/gen/logo.py --out "$work/py39-logo" --icons "$work/py39-icons" --welcome "$work/py39-welcome"
    /usr/bin/python3 tools/gen/colorschemes.py --out "$work/py39-colors"
    /usr/bin/python3 tools/gen/wallpaper.py --out "$work/py39-wallpapers"
    /usr/bin/python3 tools/gen/lookandfeel.py --out "$work/py39-look-and-feel"
    /usr/bin/python3 tools/gen/installer.py --out "$work/py39-branding" --icons "$work/py39-icons"
    /usr/bin/python3 tools/gen/plasmatheme.py --out "$work/py39-plasma-theme"
    /usr/bin/python3 -I -B tools/gen/bootsplash.py --out "$work/py39-bootsplash"
    compare_outputs "$work/py39-colors" "$theme/color-schemes" 'Vesper*.colors'
    compare_outputs "$work/py39-wallpapers" "$theme/wallpapers/Vesper"
    compare_outputs "$work/py39-look-and-feel" "$committed_lookandfeel"
    logo_committed "$work/py39-logo" "$work/py39-icons" "$work/py39-welcome"
    installer_committed "$work/py39-branding" "$work/py39-icons"
    compare_outputs "$work/py39-plasma-theme" "$committed_plasmatheme"
    bootsplash_committed "$work/py39-bootsplash"
}

# The package's script on a wallpaper whose contents/ is the given folder, without pictures
# from default-wallpapers/ (tests/shell/default_wallpapers_test.sh has those).
finish_wallpaper() {
    package=$(mktemp -d "$work/package.XXXXXXXX")
    mkdir -p "$package/share/wallpapers/Vesper" "$package/share/sddm/themes/vesper" "$package/pictures"
    ln -s "$1" "$package/share/wallpapers/Vesper/contents"
    sh "$finish" "$package/share" "$package/pictures"
}

check_png_size() {
    header=$(od -A n -t x1 -N 24 "$1")
    python3 -I - "$header" "$@" <<'PY'
import struct
import sys

header, path, width, height = sys.argv[1:]
data = bytes.fromhex(header)
assert data[:16] == b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR', f'{path}: missing PNG signature or IHDR'
actual = struct.unpack('>II', data[16:24])
expected = (int(width), int(height))
assert actual == expected, f'{path}: pixel dimensions {actual}, expected {expected}'
PY
}

bootsplash_render() {
    sed 's/@VERSION@/0.1/g' "$bootsplash/splash.svg" >"$work/boot-version.svg"
    rsvg-convert -w 800 -h 600 -o "$work/boot-grub.png" "$work/boot-version.svg"
    check_png_size "$work/boot-grub.png" 800 600
    rsvg-convert -w 640 -h 480 -o "$work/boot-isolinux.png" "$work/boot-version.svg"
    check_png_size "$work/boot-isolinux.png" 640 480
}

plasmatheme_render() {
    panel="$work/panel-light.svg"
    python3 -I - "$plasmatheme/widgets/panel-background.svg" "$panel" >"$work/panel-size" <<'PY'
import sys
import xml.etree.ElementTree as ET

namespace = 'http://www.w3.org/2000/svg'
ET.register_namespace('', namespace)
source, destination = sys.argv[1:]
tree = ET.parse(source)
scheme = tree.find(f'.//{{{namespace}}}style[@id="current-color-scheme"]')
assert scheme is not None, f'{source}: missing current-color-scheme style'
scheme.text = '.ColorScheme-Background{color:#fafafb}.ColorScheme-Text{color:#17181b}'
tree.write(destination, encoding='utf-8')
root = tree.getroot()
print(root.attrib['width'], root.attrib['height'])
PY
    read -r width height <"$work/panel-size"
    rsvg-convert -o "$work/panel-light.png" "$panel"
    check_png_size "$work/panel-light.png" "$width" "$height"
}

finish_render() {
    for folder in images images_dark; do
        mkdir -p "$work/rendered/$folder"
        cp "$wallpapers/contents/$folder/1440x900.svg" \
           "$wallpapers/contents/$folder/1920x1080.svg" "$work/rendered/$folder/"
    done
    finish_wallpaper "$work/rendered"
    for folder in images images_dark; do
        set -- "$work/rendered/$folder/"*
        [ "$#" -eq 2 ] && [ "$1" = "$work/rendered/$folder/1440x900.png" ] &&
            [ "$2" = "$work/rendered/$folder/1920x1080.png" ] || {
            printf 'expected two rendered PNGs in %s, found: %s\n' "$folder" "$*"
            return 1
        }
        check_png_size "$1" 1440 900
        check_png_size "$2" 1920 1080
    done
}

finish_idempotent() {
    cp -R "$work/rendered" "$work/finish-before-repeat"
    finish_wallpaper "$work/rendered"
    compare_outputs "$work/rendered" "$work/finish-before-repeat"
}

reject_wallpaper() {
    if finish_wallpaper "$1" 2>"$work/finish.stderr"; then
        printf 'wallpapers.sh accepted %s\n' "$1"
        return 1
    fi
    if ! grep -F -- "$2" "$work/finish.stderr"; then
        printf 'the stderr of wallpapers.sh did not mention %s\n' "$2"
        cat "$work/finish.stderr"
        return 1
    fi
}

finish_empty_dark() {
    mkdir -p "$work/empty-dark/images" "$work/empty-dark/images_dark"
    cp "$work/rendered/images/1440x900.png" "$work/empty-dark/images/"
    reject_wallpaper "$work/empty-dark" images_dark
}

finish_mismatched_sizes() {
    cp -R "$work/rendered" "$work/mismatched-sizes"
    rm "$work/mismatched-sizes/images_dark/1920x1080.png"
    reject_wallpaper "$work/mismatched-sizes" 'different sizes'
}

finish_empty_png() {
    cp -R "$work/rendered" "$work/truncated-png"
    : >"$work/truncated-png/images/1920x1080.png"
    reject_wallpaper "$work/truncated-png" empty
}

finish_space_in_name() {
    change_token "$work/small.json" wallpaper.sizes '[[64,40]]'
    gen_wallpaper "$work/small" --tokens "$work/small.json"
    cp -R "$work/rendered" "$work/finish-space"
    for folder in images images_dark; do
        cp "$work/small/contents/$folder/64x40.svg" "$work/finish-space/$folder/a b.svg"
    done
    finish_wallpaper "$work/finish-space"
    for folder in images images_dark; do
        [ ! -e "$work/finish-space/$folder/a b.svg" ] || { echo "$folder/a b.svg remains"; return 1; }
        check_png_size "$work/finish-space/$folder/a b.png" 64 40
    done
}

# Collect failures across cases while keeping errexit enabled inside each case.
set +e
run_case 'logo: generates exactly seven named SVGs' logo_generate
run_case 'logo: matches the committed design and hicolor SVGs' logo_committed "$logo/design" "$logo/icons" "$logo/welcome"
run_case 'logo: SVG geometry, stroke, title and token colors' check_logo_svg "$logo" "$tokens"
run_case 'logo: responds to changed tokens and allows low-contrast stars' logo_changed_tokens
run_case 'logo: deterministic across output directories' logo_deterministic
run_case 'logo: repeat generation preserves bytes and mtimes' logo_idempotent
set -- 'light:modes.light.surface.window:light window' 'light:modes.light.surface.view:light view' \
    'dark:modes.dark.surface.window:dark window' 'dark:modes.dark.sky:dark sky' 'tile:logo.tile.fill:tile' \
    'welcome_tile:logo.welcome_tile.fill:welcome tile'
for pair do
    run_case "logo: rejects low contrast on ${pair##*:} without writing" logo_reject_contrast "$pair"
done
run_case 'logo: reports all six failures and preserves outputs' logo_reject_contrast "$@"
run_case 'logo: enforces the 3:1 threshold' logo_contrast_threshold
run_case 'logo: rejects malformed hex in any logo color without writing' logo_bad_hex
while IFS='|' read -r key value; do
    run_case "logo: rejects $key = $value and preserves outputs" logo_reject_geometry "$key" "$value"
done <<'EOF'
logo.view_box|[0, 0, 100]
logo.view_box|["0", 0, 100, 100]
logo.view_box|[0, 0, 0, 100]
logo.view_box|[0, 0, -1, 100]
logo.view_box|[0, 0, 100, 0]
logo.view_box|[0, 0, 100, -1]
logo.root_width|0
logo.root_width|-1
logo.root_width|true
logo.root|""
logo.star|""
logo.tile.radius|-0.01
logo.tile.radius|0.51
logo.tile.mark_width|0
logo.tile.mark_width|-0.01
logo.tile.mark_width|1.01
logo.root_width|10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
logo.dark.star|["#a08be8"]
logo.tile.fill|null
EOF
run_case 'logo: rejects a nonfinite view box coordinate' logo_reject_nonfinite logo.view_box '["1e999", 0, 100, 100]'
run_case 'logo: rejects a nonfinite root width' logo_reject_nonfinite logo.root_width '"1e999"'
run_case 'logo: reports an invalid dark star and independent tile contrast failure' logo_reports_independent_failures

run_case 'colors: generates exactly ten named schemes' colors_generate
run_case 'colors: scheme names, sections and RGB values' check_colors format
run_case 'colors: palettes and exact accent fills and decorations' check_colors palette
run_case 'colors: every text role has 4.5:1 contrast on both backgrounds' check_colors contrast
check_colors mark || failed=1
run_case 'colors: low contrast reports roles and leaves an empty output directory empty' colors_reject_empty
run_case 'colors: low contrast preserves existing outputs byte-for-byte' colors_reject_seeded
run_case 'colors: prunes stale Vesper schemes and preserves Breeze' colors_prune
run_case 'colors: deterministic across output directories' colors_deterministic
run_case 'colors: idempotent in the same output directory' colors_idempotent
run_case 'colors: matches the committed schemes' compare_outputs "$colors" "$theme/color-schemes" 'Vesper*.colors'
run_case 'colors: rejects a five-digit hex accent' colors_bad_hex '"#12345"'
run_case 'colors: rejects a hex accent with an embedded plus sign' colors_bad_hex '"#3f3f+6"'
run_case 'colors: rejects a hex accent with leading whitespace' colors_bad_hex '" #3f3f46"'

run_case 'wallpaper: generates ten SVGs and valid Plasma metadata' wallpaper_generate
run_case 'wallpaper: SVG dimensions and centered viewBoxes' check_wallpaper_geometry "$wallpapers"
run_case 'wallpaper: square output crops the sides' wallpaper_square_crop
run_case 'wallpaper: sky, moon, ridges, mode-specific stars and unfiltered scene' wallpaper_scene
run_case 'wallpaper: prunes stale SVGs and preserves unrelated files' wallpaper_prune
run_case 'wallpaper: rejects a zero-width size' wallpaper_bad_size
run_case 'wallpaper: rejects a dark sky color with an embedded plus sign' wallpaper_bad_hex
run_case 'wallpaper: matches the committed package' compare_outputs "$wallpapers" "$theme/wallpapers/Vesper"
run_case 'wallpaper: deterministic across output directories' wallpaper_deterministic

run_case 'look-and-feel: generates exactly eight package files' lookandfeel_generate
run_case 'look-and-feel: valid Plasma metadata for both themes' lookandfeel_metadata
run_case 'look-and-feel: appearance defaults, Vesper Plasma theme selection, installed assets and skel' lookandfeel_defaults
run_case 'look-and-feel: identical layouts with expected panels, widgets and packaged launchers' check_layout "$lookandfeel" static
run_case 'look-and-feel: size overrides produce panel heights of 40 and 80' lookandfeel_resize
if command -v node >/dev/null 2>&1; then
    run_case 'look-and-feel: both layouts create the expected panels and widget settings in Node' check_layout "$lookandfeel" node
else
    echo 'SKIP: node not installed'
fi
run_case 'look-and-feel: start screen with the pictures and colors of the mode, without text' lookandfeel_splash
run_case 'look-and-feel: matches the committed packages' compare_outputs "$lookandfeel" "$committed_lookandfeel"
run_case 'look-and-feel: deterministic across output directories' lookandfeel_deterministic

run_case 'Plasma theme: exactly six files, package metadata and effect settings' plasmatheme_generate
run_case 'Plasma theme: matches the committed package' compare_outputs "$plasmatheme" "$committed_plasmatheme"
run_case 'Plasma theme: deterministic across output directories' plasmatheme_deterministic
run_case 'Plasma theme: valid SVGs, unique ids and currentColor styling' check_plasmatheme_svg recolor
run_case 'Plasma theme: panel frames, masks, margins, dock layout height and shadows' check_plasmatheme_svg panels
run_case 'Plasma theme: solid and translucent panels differ only in background opacity' check_plasmatheme_svg opacity
run_case 'Plasma theme: task state frames, margins and highlight opacities' check_plasmatheme_svg tasks
run_case 'Plasma theme: dialog frame, margins, masks and shadow tiles' check_plasmatheme_svg dialogs
run_case 'Plasma theme: a 30 px dock radius resizes the frame and shadow corners' plasmatheme_resize

run_case 'launcher: committed Tokens.qml, palette, radii and geometry' launcher_tokens
run_case 'welcome: committed Tokens.qml, accents and radii; low contrast is refused' welcome_tokens

run_case 'installer: exact output files, shared app icons, branding fields and slideshow' installer_generate
run_case 'installer: branding and icon match the committed files' installer_committed "$installer/branding" "$installer/icons"
run_case 'installer: deterministic across output directories' installer_deterministic
run_case 'installer: rejects low sidebar text contrast without writing files' installer_reject_low_contrast

run_case 'boot splash: exactly three files that match the committed outputs' bootsplash_generate
run_case 'boot splash: deterministic across output directories' bootsplash_deterministic
run_case 'boot splash: SVG geometry, dark scene, title, version and stars' check_bootsplash_svg "$bootsplash/splash.svg" "$tokens"
run_case 'boot splash: excludes star centers on all four title box edges' bootsplash_title_edges
run_case 'boot splash: GRUB template changes only the title and dark palette colors' bootsplash_grub_theme
run_case 'boot splash: ISOLINUX template changes only ARGB colors and uses translucent selection' bootsplash_isolinux_menu
for entry in installer bootsplash; do
    case $entry in
        installer) valid_outputs=$installer ;;
        bootsplash) valid_outputs=$bootsplash ;;
    esac
    run_case "$entry: rejects 1:1 logo tile contrast and preserves outputs" \
        generator_rejects_logo "gen_$entry" "$valid_outputs" "$tile_contrast_failure" \
        logo.tile.root '"#123456"' logo.tile.fill '"#123456"'
    run_case "$entry: rejects an invalid dark star and preserves outputs" \
        generator_rejects_logo "gen_$entry" "$valid_outputs" 'logo.dark.star:' logo.dark.star '"#12345g"'
    run_case "$entry: rejects a bad logo view box and preserves outputs" \
        generator_rejects_logo "gen_$entry" "$valid_outputs" 'logo.view_box:' logo.view_box '[0, 0, 0, 100]'
done
run_case 'make gen: reproduces logo, installer, theme package and boot splash' make_gen_outputs

if [ -x /usr/bin/python3 ] && /usr/bin/python3 -c 'import sys; sys.exit(sys.version_info[:2] != (3, 9))' >/dev/null 2>&1; then
    run_case 'generators: /usr/bin/python3 outputs match the committed files' python39_generators
else
    echo 'SKIP: no Python 3.9 at /usr/bin/python3'
fi

if command -v rsvg-convert >/dev/null 2>&1; then
    export HOME="$work/home" XDG_CACHE_HOME="$work/cache"
    mkdir -p "$HOME" "$XDG_CACHE_HOME"
    run_case 'boot splash: renders with a version at 800x600 and 640x480' bootsplash_render
    run_case 'Plasma theme: recolored light panel renders at the SVG dimensions' plasmatheme_render
    run_case 'wallpapers.sh: renders both modes to correctly sized PNGs and removes SVGs' finish_render
    run_case 'wallpapers.sh: second run preserves the rendered outputs' finish_idempotent
    run_case 'wallpapers.sh: rejects empty images_dark and names the directory' finish_empty_dark
    run_case 'wallpapers.sh: rejects different PNG names in images and images_dark' finish_mismatched_sizes
    run_case 'wallpapers.sh: rejects an empty PNG in images' finish_empty_png
    run_case 'wallpapers.sh: renders a filename containing a space' finish_space_in_name
else
    echo 'SKIP: rsvg-convert not installed'
fi

exit "$failed"
