#!/bin/sh
# startup_screen_test.sh
#
# The startup screen (src/vesper-startup-screen): its pictures and colors come from
# design/tokens.json, the build draws each picture in each size its script asks for, and the
# install test looks where the script puts things. tests/packages/vesper-startup-screen.sh
# tries the package, and the install test the screen itself.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
fail() { echo "FAIL: $*" >&2; exit 1; }
package=src/vesper-startup-screen
theme=$package/usr/share/plymouth/themes/vesper
gen() { python3 tools/gen/startupscreen.py --out "$work/out" "$@" >"$work/said" 2>&1; }

gen || fail "the generator: $(cat "$work/said")"
for file in "$work/out"/*; do
	cmp "$file" "$theme/${file##*/}" || fail "${file##*/} is not what make gen writes"
done
[ "$(ls "$work/out" | tr '\n' ' ')" = 'dot.svg field.svg root.svg star.svg vesper.script ' ] || fail "wrote $(ls "$work/out")"
# Another color in the tokens reaches the script; unreadable text is refused.
sed 's/"sky": "#17181b"/"sky": "#330000"/' design/tokens.json >"$work/tokens.json"
gen --tokens "$work/tokens.json" || fail "another background: $(cat "$work/said")"
grep -qx 'back\[0\] = 0.2000;' "$work/out/vesper.script" && grep -qx 'back\[1\] = 0.0000;' "$work/out/vesper.script" ||
	fail 'another background did not reach the script'
sed 's/"sky": "#17181b"/"sky": "#c0c0c0"/' design/tokens.json >"$work/tokens.json"
if gen --tokens "$work/tokens.json"; then fail 'took a background its text is hard to read on'; fi
grep -q 'hard to read' "$work/said" || fail "another reason: $(cat "$work/said")"
echo 'PASS: pictures and colors come from the design tokens'

mkdir "$work/bin"
cat >"$work/bin/rsvg-convert" <<'SH'
#!/bin/sh
[ "$1 $3" = '-z -o' ] && [ -f "$5" ] && echo "$2 of ${5##*/}" >"$4"
SH
chmod +x "$work/bin/rsvg-convert"
draw() { rm -rf "$work/theme"; cp -R "$theme" "$work/theme"; }
draw
PATH="$work/bin:$PATH" sh $package/pictures.sh "$work/theme" || fail 'pictures.sh'
for name in dot field root star; do
	for size in 1 1.5 2 3; do
		[ "$(cat "$work/theme/$name-$size.png")" = "$size of $name.svg" ] || fail "no $name-$size.png"
	done
done
[ "$(find "$work/theme" -type f | wc -l)" -eq 18 ] || fail "files: $(ls "$work/theme")"
draw
rm "$work/theme/star.svg"
if PATH="$work/bin:$PATH" sh $package/pictures.sh "$work/theme" 2>"$work/said"; then fail 'a missing picture passes'; fi
grep -q 'no star.svg' "$work/said" || fail "another reason: $(cat "$work/said")"
draw
echo '<svg/>' >"$work/theme/moon.svg"
if PATH="$work/bin:$PATH" sh $package/pictures.sh "$work/theme" 2>"$work/said"; then fail 'an unused picture passes'; fi
echo 'PASS: each picture is drawn in each size the script asks for'

# Where the install test looks for the field and the note (frame_color.py --question).
python3 -I - "$theme" <<'PY' || exit 1
import re
import sys
from pathlib import Path

theme = Path(sys.argv[1])
script = (theme / "vesper.script").read_text()
reader = Path("tests/boot/frame_color.py").read_text()


def one(pattern, text):
    found = re.findall(pattern, text)
    assert len(found) == 1, (pattern, found)
    return found[0]


assert one(r"field_top = height \* ([\d.]+) \+ (\d+) \* size;", script) == ("0.4", "118")
assert one(r"int\(height \* ([\d.]+) \+ (\d+)\)", reader) == ("0.4", "118")
assert one(r"place\(note, field_top \+ (\d+) \* size\)", script) == "62"
assert 'width="320" height="44"' in (theme / "field.svg").read_text()
# Above this the script takes bigger pictures, which the reader doesn't know.
assert one(r"room >= ([\d.]+)\) size = 1\.5;", script) == "1.3"
assert one(r"height / 900 >= ([\d.]+)", reader) == "1.3"
# Plymouth says nothing about a script with a mistake: it shows an empty screen. So look for the
# usual ones. A name must be known where it is used, and one that is set only inside a function
# is forgotten when that ends.
code = re.sub(r'"[^"\n]*"', '""', re.sub(r"^\s*#.*$", "", script, flags=re.M))
for pair in ("{}", "()", "[]"):
    assert code.count(pair[0]) == code.count(pair[1]), f"{pair} don't match"
functions = {name: (params, body) for name, params, body in
             re.findall(r"^fun (\w+)\((.*?)\) \{\n(.*?)^\}$", code, re.M | re.S)}
assert len(functions) == code.count("fun "), "a function that this test can't read"
top = re.sub(r"^fun .*?^\}$", "", code, flags=re.M | re.S)


def names_set(text):
    return set(re.findall(r"(?<![.\w])(\w+)(?:\[[^]]*\])* = ", text)) | set(re.findall(r"(\w+)\+\+", text))


def names_used(text):
    return set(re.findall(r"(?<![.\w])[A-Za-z]\w*", text))


language = {"if", "else", "for", "return", "fun", "Window", "Image", "Sprite", "Math", "Plymouth", "String"}
known = language | names_set(top) | set(functions)
assert not names_used(top) - known, names_used(top) - known
for name, (params, body) in functions.items():
    unknown = names_used(body) - known - names_set(body) - set(re.findall(r"\w+", params))
    assert not unknown, f"{name} uses {unknown}, which nobody set"
    for own in names_set(body) - known:
        assert len(re.findall(rf"\b{own}\b", body)) > 1, f"{name} sets {own} and doesn't use it"
calls = dict(re.findall(r"^Plymouth\.Set(\w+)Function\((\w+)\);$", top, re.M))
assert calls == {"Refresh": "refresh", "DisplayPassword": "ask", "DisplayNormal": "back_to_normal",
                 "DisplayMessage": "say", "HideMessage": "take_back", "DisplayHotplug": "lay_out"}, calls
PY
echo 'PASS: the script has no unknown names, and the install test looks where it puts the field'
