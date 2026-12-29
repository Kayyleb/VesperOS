#!/bin/sh
# default_wallpapers_test.sh
#
# default-wallpapers/: the pictures there now, tools/default-wallpapers.py on made-up ones, the
# script that adds them to the vesper-theme package, and the live session's switch for the
# boot test. All writes go to a
# temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
tool=tools/default-wallpapers.py
finish=src/vesper-theme/wallpapers.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export PYTHONDONTWRITEBYTECODE=1 LC_ALL=C
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}

# ---- the real folder ----
python3 "$tool" --check || fail 'default-wallpapers/ holds a picture that cannot be used (above)'

# ---- the tool ----
cat >"$work/make.py" <<'PY'
"""make.py FILE KIND WIDTH HEIGHT [EXTRA...]: a small but well-formed picture."""
import importlib.util, struct, sys, zlib
path, kind, width, height, *extra = sys.argv[1:]
spec = importlib.util.spec_from_file_location("tool", "tools/default-wallpapers.py")
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
width, height = int(width), int(height)


def chunk(name, body):
    return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))


def part(marker, body):
    return bytes([0xFF, marker]) + struct.pack(">H", len(body) + 2) + body


def exif(turn):
    entry = struct.pack("<HHIHH", 0x0112, 3, 1, turn, 0)
    return b"Exif\0\0II*\0" + struct.pack("<IH", 8, 1) + entry + b"\0" * 4 + b"GPS 52.1 4.3"


def icc(red, green, blue, curve):
    """A color profile as other programs write them: free text, and Apple's tag for the
    monitor's maker, model and serial number."""
    xyz = lambda values: b"XYZ " + bytes(4) + struct.pack(">3i", *(round(v * 65536) for v in values))
    points = b"curv" + struct.pack(">II", 0, 1024) + struct.pack(">1024H", *(round(curve(n / 1023) * 65535) for n in range(1024)))
    tags = {b"desc": b"desc" + bytes(4) + struct.pack(">I", 38) + b"Somebody Secret's calibrated display\0\0", b"rXYZ": xyz(red),
            b"mmod": b"mmod" + bytes(4) + b"Secret serial12", b"gXYZ": xyz(green), b"bXYZ": xyz(blue),
            b"rTRC": points, b"gTRC": points, b"bTRC": points}
    table, body, at = b"", b"", 132 + 12 * len(tags)
    for name, data in tags.items():
        data += bytes(-len(data) % 4)
        table += name + struct.pack(">II", at + len(body), len(data))
        body += data
    head = struct.pack(">I4sI", at + len(body), b"appl", 0x02100000) + b"mntrRGB XYZ " + bytes(12) + b"acspAPPL"
    return head.ljust(128, b"\0") + struct.pack(">I", len(tags)) + table + body


srgb = lambda x: x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4
# sRGB's numbers as HP's profile (the one in most programs) has them, Display P3's, and a
# monitor's own: nearly sRGB, but not quite.
hp = (0.43607, 0.22249, 0.01392), (0.38515, 0.71687, 0.09708), (0.14307, 0.06061, 0.7141)
p3 = (0.51512, 0.2412, -0.00105), (0.29198, 0.69225, 0.04189), (0.1571, 0.06657, 0.78407)
profiles = {
    "profile": tool.own_profile("sRGB"), "wideprofile": tool.own_profile("Display P3"),
    "theirs": icc(*hp, srgb), "wide": icc(*p3, srgb),
    "monitor": icc((0.4461, 0.2275, 0.0139), *hp[1:], srgb), "dull": icc(*hp, lambda x: x ** 1.8),
    "nonsense": b"profile",
}

if kind == "png":
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 1, 0, 0, 0, 0))
    if "text" in extra:
        data += chunk(b"tEXt", b"Author\0Somebody Secret")
    if "exif" in extra:
        data += chunk(b"eXIf", exif(1)[6:])
    if "turned" in extra:
        data += chunk(b"eXIf", exif(6)[6:])
    for name, body in ((b"iTXt", b"XML:com.adobe.xmp\0\0\0\0\0Somebody Secret"), (b"zTXt", b"a\0\0Secret"), (b"tIME", bytes(7))):
        if name.decode() in extra:
            data += chunk(name, body)
    for name, profile in profiles.items():
        if name in extra:
            data += chunk(b"iCCP", b"ICC profile\0\0" + zlib.compress(profile, 9))
    if "named" in extra:
        data += chunk(b"iCCP", b"Somebody Secret's display\0\0" + zlib.compress(profiles["profile"], 9))
    if "bomb" in extra:
        data += chunk(b"iCCP", b"p\0\0" + zlib.compress(profiles["profile"] + bytes(50_000_000)))
    if "unfinished" in extra:
        data += chunk(b"iCCP", b"p\0\0" + zlib.compress(profiles["profile"])[:-20])
    if "animation" in extra:
        data += chunk(b"acTL", bytes(8))
    data += chunk(b"IDAT", zlib.compress((b"\0" + bytes((width + 7) // 8)) * height)) + chunk(b"IEND", b"")
else:
    small = b"\1\1Secret" if "thumbnail" in extra else b"\0\0"
    data = b"\xff\xd8" + part(0xE0, b"JFIF\0" + bytes(7) + small)
    if "jfxx" in extra:
        data += part(0xE0, b"JFXX\0\x10Secret picture")
    if "adobe" in extra:
        data += part(0xEE, b"Adobe" + bytes(7))
    if "iptc" in extra:
        data += part(0xED, b"Photoshop 3.0\0Somebody Secret")
    if "mpf" in extra:
        data += part(0xE2, b"MPF\0Secret second picture")
    if "upsidedown" in extra:
        data += part(0xE1, exif(3))
    if "exif" in extra:
        data += part(0xE1, exif(1))
    if "turned" in extra:
        data += part(0xE1, exif(6))
    if "comment" in extra:
        data += part(0xFE, b"taken by Somebody Secret")
    for name, profile in profiles.items():
        if name in extra:
            data += part(0xE2, b"ICC_PROFILE\0\1\1" + profile)
    if "pieces" in extra:  # numbered, and not in order
        data += part(0xE2, b"ICC_PROFILE\0\2\2" + profiles["theirs"][400:])
        data += part(0xE2, b"ICC_PROFILE\0\1\2" + profiles["theirs"][:400])
    if "again" in extra:
        data += part(0xE2, b"ICC_PROFILE\0\1\1Secret") * 2
    data += part(0xC4, bytes(20)) + part(0xC2, struct.pack(">BHHB", 8, height, width, 1) + bytes(3))
    data += part(0xDA, bytes(6)) + b"\x12\xff\x00\x34\xff\xd3\x35" + part(0xC4, bytes(20))
    if "late" in extra:  # after the first scan
        data += part(0xE1, b"http://ns.adobe.com/xap/1.0/\0Somebody Secret")
    data += part(0xDA, bytes(6)) + b"\x56\xff\xd9"
if "trailing" in extra:
    data += b"Somebody Secret's second picture"
if "cut" in extra:
    data = data[:-9]
if "damaged" in extra:
    data = data[:20] + bytes([data[20] ^ 1]) + data[21:]
open(path, "wb").write(data)
PY
make_picture() { python3 -I "$work/make.py" "$@"; }
n=0
folder() { # a new, empty source folder in $src, and $out
	n=$((n + 1))
	src=$work/source$n
	out=$work/out$n/wallpapers
	mkdir -p "$src" "$work/out$n"
	echo guide >"$src/README.md"
}
run() { python3 "$tool" --source "$src" --out "$out" "$@" >"$work/log" 2>&1; }
refused() { # WHAT TEXT
	if run; then fail "accepted $1"; fi
	grep -q -- "$2" "$work/log" || fail "$1: the message should say \"$2\": $(cat "$work/log")"
	[ ! -d "$out" ] || fail "$1: wrote packages anyway"
}
files() { (cd "$out" && find . -type f | sort | tr '\n' ' '); }

folder
run || fail "an empty folder: $(cat "$work/log")"
[ -d "$out" ] && [ -z "$(ls "$out")" ] || fail 'an empty folder must give no packages'
grep -q 'generated moon and ridges' "$work/log" || fail 'an empty folder: must say what the default is'

folder
make_picture "$src/Light.JPG" jpg 3840 2160 profile
make_picture "$src/dark.png" png 1920 1200 profile
make_picture "$src/misty-lake 2.jpeg" jpg 800 600
run || fail "a full folder: $(cat "$work/log")"
want='./.made-by-default-wallpapers ./Vesper-misty-lake-2/contents/images/800x600.jpg ./Vesper-misty-lake-2/metadata.json ./Vesper/contents/images/3840x2160.jpg ./Vesper/contents/images_dark/1920x1200.png ./Vesper/metadata.json '
[ "$(files)" = "$want" ] || fail "a full folder: got $(files)"
cmp -s "$src/Light.JPG" "$out/Vesper/contents/images/3840x2160.jpg" || fail 'a clean picture must be copied as it is'
python3 -I - "$out" <<'PY' || fail 'metadata.json'
import json, sys
for folder, name in (("Vesper", "Vesper"), ("Vesper-misty-lake-2", "Misty Lake 2")):
    plugin = json.load(open(f"{sys.argv[1]}/{folder}/metadata.json"))["KPlugin"]
    assert (plugin["Id"], plugin["Name"]) == (folder, name), plugin
PY
# Run again after a picture is taken away: nothing of it may stay.
mv "$src/misty-lake 2.jpeg" "$work/"
run || fail 'second run'
[ ! -e "$out/Vesper-misty-lake-2" ] || fail 'a removed picture is still there'
mkdir "$out/somebody"
if run; then fail 'must not empty a folder with something else in it'; fi
[ -d "$out/somebody" ] && [ -d "$out/Vesper" ] || fail 'emptied a folder with something else in it'
rmdir "$out/somebody"
run || fail "after the other thing is gone: $(cat "$work/log")"
# Somebody's own wallpapers look just like ours, down to metadata.json and the name.
for theirs in Mountain Vesper; do
	folder
	make_picture "$src/light.png" png 1920 1080
	mkdir -p "$out/$theirs/contents"
	echo '{}' >"$out/$theirs/metadata.json"
	if run; then fail "deleted somebody's wallpapers ($theirs)"; fi
	grep -q "didn't make ($theirs)" "$work/log" || fail "somebody's wallpapers: must name $theirs: $(cat "$work/log")"
	[ "$(files)" = "./$theirs/metadata.json " ] || fail "changed somebody's wallpapers ($theirs): $(files)"
done

for only in light dark; do
	folder
	make_picture "$src/$only.png" png 1920 1080
	run || fail "only $only: $(cat "$work/log")"
	cmp -s "$out/Vesper/contents/images/1920x1080.png" "$out/Vesper/contents/images_dark/1920x1080.png" ||
		fail "only $only: both modes must use it"
done

for case in 'png text' 'png exif' 'png trailing' 'png iTXt' 'png zTXt' 'png tIME' 'jpg exif' 'jpg comment' \
	'jpg trailing' 'jpg iptc' 'jpg mpf' 'jpg late' 'jpg thumbnail' 'jpg jfxx'; do
	folder
	# shellcheck disable=SC2086  # the format and what is hidden in it
	set -- $case
	make_picture "$src/light.$1" "$1" 1920 1080 "$2" profile
	refused "hidden data ($case)" 'holds hidden data'
	run --clean || fail "--clean ($case): $(cat "$work/log")"
	! grep -q -a -e Secret -e GPS "$src/light.$1" || fail "--clean ($case) left it in"
	run || fail "after --clean ($case): $(cat "$work/log")"
	make_picture "$work/plain" "$1" 1920 1080 profile
	cmp -s "$work/plain" "$src/light.$1" || fail "--clean ($case) changed the picture itself or its color profile"
done

# A color profile's notes and name can say whose screen it is: ours takes its place, for the
# same colors. The numbers of a monitor's own are as telling, so those are refused.
for case in 'png theirs profile' 'png wide wideprofile' 'png named profile' 'jpg theirs profile' 'jpg wide wideprofile' 'jpg pieces profile'; do
	# shellcheck disable=SC2086  # the format, the profile, and which of ours it becomes
	set -- $case
	folder
	make_picture "$src/light.$1" "$1" 1920 1080 "$2"
	grep -q -a Secret "$src/light.$1" || [ "$1" = png ] || fail "$case: nothing to find"
	refused "a profile with notes ($case)" 'notes in its color profile'
	run --clean || fail "--clean ($case): $(cat "$work/log")"
	make_picture "$work/plain" "$1" 1920 1080 "$3"
	cmp -s "$work/plain" "$src/light.$1" || fail "--clean ($case) did not put our own profile in its place"
	run --check && run || fail "after --clean ($case): $(cat "$work/log")"
	cmp -s "$work/plain" "$out/Vesper/contents/images/1920x1080.$1" || fail "$case: the package holds something else"
done
for format in png jpg; do
	for profile in monitor dull nonsense; do
		folder
		make_picture "$src/light.$format" "$format" 1920 1080 "$profile"
		refused "a $format with a $profile profile" 'not sRGB or Display P3'
		if run --clean; then fail "--clean accepted a $format with a $profile profile"; fi
	done
done
folder; make_picture "$src/light.jpg" jpg 1920 1080 again; refused 'a JPG with two first pieces' 'damaged'
folder; make_picture "$src/light.png" png 1920 1080 unfinished; refused 'a PNG with a cut-off profile' 'damaged'
folder; make_picture "$src/light.png" png 1920 1080 bomb; refused 'a PNG with an enormous profile' 'not sRGB or Display P3'
# Profiles as other programs really ship them, where this computer has them, and that an
# enormous one is never unpacked whole.
python3 -I - <<'PY' || fail 'color profiles'
import importlib.util, pathlib, tracemalloc, zlib
spec = importlib.util.spec_from_file_location("tool", "tools/default-wallpapers.py")
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
for folder in ("/System/Library/ColorSync/Profiles", "/usr/share/color/icc", "/usr/share/color/icc/colord", "/usr/share/color/icc/ghostscript"):
    for file, space in (("sRGB Profile.icc", "sRGB"), ("sRGB.icc", "sRGB"), ("srgb.icc", "sRGB"), ("Display P3.icc", "Display P3"),
                        ("AdobeRGB1998.icc", None), ("ITU-709.icc", None), ("Rec709.icc", None)):
        path = pathlib.Path(folder, file)
        if path.is_file():
            try:
                got = tool.standard_profile(path.read_bytes())
            except tool.Bad:
                got = None
            assert got == (space and tool.own_profile(space)), path
packed = b"p\0\0" + zlib.compress(bytes(100_000_000))
tracemalloc.start()
tool.unpack(packed)
assert tracemalloc.get_traced_memory()[1] < 5_000_000, tracemalloc.get_traced_memory()
PY

folder; make_picture "$src/light.jpg" jpg 1920 1080 turned; refused 'a turned photo' 'stored turned'
folder; make_picture "$src/light.jpg" jpg 1920 1080 upsidedown; refused 'an upside-down photo' 'stored turned'
folder; make_picture "$src/light.png" png 1920 1080 turned; refused 'a turned PNG' 'stored turned'
if run --clean; then fail '--clean accepted a turned PNG: it would stay turned'; fi
folder; make_picture "$src/light.jpg" jpg 1920 1080 adobe; run || fail "Adobe's color note must stay: $(cat "$work/log")"
grep -q -a Adobe "$out/Vesper/contents/images/1920x1080.jpg" || fail "Adobe's color note is gone"
folder; printf '\377\330\377\300\000\003\010' >"$src/light.jpg"; refused 'a JPG with a broken size' 'cut off'
folder; printf '\211PNG\r\n\032\n\000\000\000\001IHDRx\203\157\145\000' >"$src/light.png"; refused 'a PNG with a broken size' 'default-wallpapers: light.png'
folder; make_picture "$src/light.png" png 1280 800; refused 'a small default' 'at least 1920 x 1080'
folder; make_picture "$src/light.png" png 1920 1080 cut; refused 'a cut-off PNG' 'cut off'
folder; make_picture "$src/light.jpg" jpg 1920 1080 cut; refused 'a cut-off JPG' 'cut off'
folder; make_picture "$src/light.png" png 1920 1080 damaged; refused 'a damaged PNG' 'damaged'
folder; make_picture "$src/light.png" png 1920 1080 animation; refused 'an animation' 'animation'
folder; echo 'RIFF....WEBP' >"$src/light.jpg"; refused 'a WebP named .jpg' 'not a JPG or PNG'
folder; echo x >"$src/light.heic"; refused 'a HEIC file' 'only .jpg and .png'
folder; make_picture "$src/a;b.png" png 10 10; refused 'a strange name' 'letters, digits'
folder; make_picture "$src/light.png" png 1920 1080; make_picture "$src/light.jpg" jpg 1920 1080; refused 'two lights' 'keep one'
folder; make_picture "$src/dark.png" png 1920 1080; python3 -c 'import sys; open(sys.argv[1], "ab").write(bytes(15000001))' "$src/dark.png"; refused 'a huge file' 'over 15 MB'

# ---- --add, where macOS is ----
if command -v sips >/dev/null 2>&1; then
	cat >"$work/bands.py" <<'PY'
"""bands.py write FILE: a 64x32 picture, left half red, right half blue.
bands.py read BMP: the colors at the four corners, as letters."""
import struct, sys, zlib
if sys.argv[1] == "write":
    row = b"\0" + b"\xff\0\0" * 32 + b"\0\0\xff" * 32
    chunk = lambda n, b: struct.pack(">I", len(b)) + n + b + struct.pack(">I", zlib.crc32(n + b))
    open(sys.argv[2], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 64, 32, 8, 2, 0, 0, 0))
                                  + chunk(b"IDAT", zlib.compress(row * 32)) + chunk(b"IEND", b""))
else:
    data = open(sys.argv[2], "rb").read()
    start, = struct.unpack("<I", data[10:14])
    width, height = struct.unpack("<ii", data[18:26])
    bytes_each = struct.unpack("<H", data[28:30])[0] // 8
    line = (width * bytes_each + 3) // 4 * 4
    corner = lambda x, y: data[start + (y if height < 0 else abs(height) - 1 - y) * line + x * bytes_each:][:3]
    x, y = width - 3, abs(height) - 3
    print("".join("R" if c[2] > c[0] else "B" for c in (corner(2, 2), corner(x, 2), corner(2, y), corner(x, y))))
PY
	python3 -I "$work/bands.py" write "$work/bands.png"
	sips -s format jpeg "$work/bands.png" --out "$work/bands.jpg" >/dev/null 2>&1
	# What each orientation shows, as top-left, top-right, bottom-left, bottom-right.
	for case in '1 RBRB' '3 BRBR' '6 RRBB' '8 BBRR'; do
		set -- $case
		python3 -I - "$work/bands.jpg" "$work/turned.jpg" "$1" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
exif = b"Exif\0\0II*\0" + struct.pack("<IHHHIHHI", 8, 1, 0x0112, 3, 1, int(sys.argv[3]), 0, 0)
open(sys.argv[2], "wb").write(data[:2] + b"\xff\xe1" + struct.pack(">H", len(exif) + 2) + exif + data[2:])
PY
		for format in jpeg heic; do
			sips -s format $format "$work/turned.jpg" --out "$work/turned.$format" >/dev/null 2>&1 || continue
			folder
			python3 "$tool" --source "$src" --add "$work/turned.$format" --name "my photo" >"$work/log" 2>&1 ||
				{ fail "--add ($format, orientation $1): $(cat "$work/log")"; continue; }
			# Its last line is the next command, as it must be typed here.
			(cd / && eval "set -- $(tail -n 1 "$work/log")" && cd "$OLDPWD" && [ "$1 $2" = 'git add' ] && [ -f "$3" ]) ||
				fail "--add doesn't end with the git add command: $(tail -n 1 "$work/log")"
			sips -s format bmp "$src/my photo.jpg" --out "$work/result.bmp" >/dev/null 2>&1
			[ "$(python3 -I "$work/bands.py" read "$work/result.bmp")" = "$2" ] ||
				fail "--add ($format, orientation $1) shows $(python3 -I "$work/bands.py" read "$work/result.bmp"), expected $2"
			run --check || fail "--add ($format, orientation $1) left something wrong: $(cat "$work/log")"
		done
	done
	if python3 "$tool" --source "$src" --add "$work/bands.png" --name "My-Photo" >"$work/log" 2>&1; then
		fail '--add replaced a picture that is there'
	fi
else
	echo 'SKIP: --add (it needs macOS)'
fi

# ---- the package ----
image() { # a new package root with the generated wallpaper
	n=$((n + 1))
	root=$work/root$n
	mkdir -p "$root/usr/share/wallpapers" "$root/pictures" "$root/usr/share/sddm/themes/vesper"
	cp -R src/vesper-theme/usr/share/wallpapers/Vesper "$root/usr/share/wallpapers/"
	for svg in "$root"/usr/share/wallpapers/Vesper/contents/images*/*.svg; do
		mv "$svg" "${svg%.svg}.png" # drawing them is in tests/shell/gen_test.sh
	done
}
install_them() { sh "$finish" "$root/usr/share" "$root/pictures" >"$work/log" 2>&1; }
login() { readlink "$root/usr/share/sddm/themes/vesper/login-background"; }
# What the start screen shows: every link must lead to a picture. "MODE-SHAPE:FILE" for each.
start() {
	for link in dark-16x10 dark-16x9 light-16x10 light-16x9; do
		[ -s "$root/usr/share/vesper/start-screen/$link" ] || { echo "$link leads nowhere"; return; }
		to=$(readlink "$root/usr/share/vesper/start-screen/$link")
		printf '%s:%s ' "$link" "${to#../../wallpapers/Vesper/contents/}"
	done
}

image
install_them || fail "package, empty folder: $(cat "$work/log")"
[ "$(ls "$root/usr/share/wallpapers")" = Vesper ] || fail 'package, empty folder: the wallpapers changed'
[ "$(login)" = ../../../wallpapers/Vesper/contents/images_dark/3840x2160.png ] || fail "package, empty folder: login screen $(login)"
[ -s "$root/usr/share/sddm/themes/vesper/login-background" ] || fail 'package, empty folder: the login link leads nowhere'
[ "$(start)" = 'dark-16x10:images_dark/1920x1200.png dark-16x9:images_dark/3840x2160.png light-16x10:images/1920x1200.png light-16x9:images/3840x2160.png ' ] ||
	fail "package, empty folder: start screen $(start)"

folder
make_picture "$src/light.jpg" jpg 3840 2160
make_picture "$src/dark.jpg" jpg 2560 1600
make_picture "$src/lake.png" png 100 100
image
out=$root/pictures
run || fail 'package: cannot make packages'
install_them || fail "package, own pictures: $(cat "$work/log")"
[ "$(ls "$root/usr/share/wallpapers" | tr '\n' ' ')" = 'Vesper Vesper-lake VesperMoon ' ] || fail "package, own pictures: $(ls "$root/usr/share/wallpapers")"
[ "$(login)" = ../../../wallpapers/Vesper/contents/images_dark/2560x1600.jpg ] || fail "package, own pictures: login screen $(login)"
# One picture of each: it serves every screen.
[ "$(start)" = 'dark-16x10:images_dark/2560x1600.jpg dark-16x9:images_dark/2560x1600.jpg light-16x10:images/3840x2160.jpg light-16x9:images/3840x2160.jpg ' ] ||
	fail "package, own pictures: start screen $(start)"
cmp -s "$src/light.jpg" "$root/usr/share/wallpapers/Vesper/contents/images/3840x2160.jpg" || fail 'package: the default is not the picture'
python3 -I - "$root/usr/share/wallpapers/VesperMoon" <<'PY' || fail 'package: the generated wallpaper'
import json, pathlib, sys
moon = pathlib.Path(sys.argv[1])
plugin = json.load(open(moon / "metadata.json"))["KPlugin"]
assert (plugin["Id"], plugin["Name"]) == ("VesperMoon", "Vesper Moon"), plugin
assert (moon / "contents/images_dark/3840x2160.png").is_file()
PY

# Two names must not collide, and sizes are numbers (3840 is more than 960).
image
mkdir -p "$root/pictures/Vesper-lake/contents" "$root/usr/share/wallpapers/Vesper-lake"
if install_them; then fail 'package: replaced a wallpaper that is there'; fi
grep -q 'named Vesper-lake already' "$work/log" || fail 'package: must name the wallpaper that is there'
image
for sub in images images_dark; do echo small >"$root/usr/share/wallpapers/Vesper/contents/$sub/960x540.png"; done
install_them || fail "package, sizes: $(cat "$work/log")"
[ "$(login)" = ../../../wallpapers/Vesper/contents/images_dark/3840x2160.png ] || fail "package, sizes: login screen $(login)"
case $(start) in *dark-16x9:images_dark/3840x2160.png*light-16x9:images/3840x2160.png*) ;; *) fail "package, sizes: start screen $(start)" ;; esac

# A wide and an upright picture: the nearest shape counts, before the size.
image
for sub in images images_dark; do
	rm "$root/usr/share/wallpapers/Vesper/contents/$sub"/*
	for size in 3440x1440 1366x768 2160x3840 1280x1024; do echo picture >"$root/usr/share/wallpapers/Vesper/contents/$sub/$size.png"; done
done
install_them || fail "package, shapes: $(cat "$work/log")"
[ "$(start)" = 'dark-16x10:images_dark/1366x768.png dark-16x9:images_dark/1366x768.png light-16x10:images/1366x768.png light-16x9:images/1366x768.png ' ] ||
	fail "package, shapes: start screen $(start)"

image
mv "$root/pictures" "$root/elsewhere"
if install_them; then fail 'package: accepted a build without tools/default-wallpapers.py'; fi
if python3 "$tool" >"$work/log" 2>&1; then fail 'no --out: must say so'; fi
grep -q -- '--out is needed' "$work/log" || fail 'no --out: must say so'

# ---- Qt opens every picture ----
mkdir "$work/qt"
cat >"$work/qt/qml6" <<'FAKE'
#!/bin/sh
file=$(sed -n 's|^ *source: "file://\(.*\)"$|\1|p' "$1")
echo "$file" >>"$OPENED"
if [ -f "$file" ] && ! grep -q broken "$file"; then echo 'qml: PICTURE ok'; else echo 'qml: PICTURE bad'; fi
FAKE
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$work/qt/timeout"
chmod +x "$work/qt/qml6" "$work/qt/timeout"
checks() { : >"$work/opened"; OPENED="$work/opened" PATH="$work/qt:$PATH" sh src/vesper-theme/check-pictures.sh "$1" >"$work/log" 2>&1; }
image
mkdir -p "$root/usr/share/wallpapers/Vesper-misty lake/contents/images"
echo fine >"$root/usr/share/wallpapers/Vesper-misty lake/contents/images/1x1.jpg"
checks "$root/usr/share" || fail "check-pictures refuses good pictures: $(cat "$work/log")"
(cd "$root/usr/share" && pwd && find wallpapers -name '*x*.*g' | sort) | sed '1h;1d;G;s|\(.*\)\n\(.*\)|\2/\1|' >"$work/want"
sort "$work/opened" | diff "$work/want" - >&2 || fail 'check-pictures must open every picture'
[ "$(wc -l <"$work/opened")" -eq 11 ] || fail "check-pictures opened $(wc -l <"$work/opened") pictures, not 11"
echo broken >"$root/usr/share/wallpapers/Vesper/contents/images_dark/1440x900.png"
if checks "$root/usr/share"; then fail 'check-pictures accepts a broken picture'; fi
grep -q 'open .*images_dark/1440x900.png' "$work/log" || fail 'check-pictures must name the broken picture'
mkdir -p "$work/none/wallpapers"
if checks "$work/none"; then fail 'check-pictures accepts a package without any picture'; fi

# ---- the wiring ----
rules=src/vesper-theme/debian/rules
awk '/^\tpython3 tools\/default-wallpapers\.py --source default-wallpapers --out debian\/pictures$/ { made = 1 }
	made && /^\tsh wallpapers\.sh \$\(share\) debian\/pictures$/ { finished = 1 }
	finished && /^\tsh check-pictures\.sh \$\(share\)$/ { checked = 1 }
	END { exit !checked }' $rules || fail 'the package must make the wallpapers, add them and let Qt open them'
grep -qx 'Image=Vesper' src/vesper-theme/usr/share/plasma/look-and-feel/org.vesper.desktop/contents/defaults ||
	fail 'the default wallpaper is not the Vesper package'

# The live session shows the generated wallpaper in the boot test, and only there.
mkdir "$work/bin"
printf '#!/bin/sh\necho "$*" >>"$MOUNTS"\n' >"$work/bin/mount"
chmod +x "$work/bin/mount"
session() { # NAME MOON(yes/no) SIGN(path or empty) WANT(yes/no)
	live=$work/live-$1
	mkdir -p "$live/usr/share/wallpapers/Vesper"
	[ "$2" = no ] || mkdir "$live/usr/share/wallpapers/VesperMoon"
	[ -z "$3" ] || { mkdir -p "$(dirname "$live/$3")"; : >"$live/$3"; }
	: >"$work/mounts"
	PATH="$work/bin:$PATH" MOUNTS="$work/mounts" VESPER_LIVE_ROOT="$live" \
		sh config/includes.chroot/usr/lib/live/config/2000-vesper-session >/dev/null || fail "live session ($1)"
	if [ -s "$work/mounts" ]; then got=yes; else got=no; fi
	[ "$got" = "$4" ] || fail "live session ($1): generated wallpaper shown: $got, expected $4"
}
session person yes '' no
session test-fwcfg yes sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.boot-profile/raw yes
[ "$(cat "$work/mounts")" = "--bind $work/live-test-fwcfg/usr/share/wallpapers/VesperMoon $work/live-test-fwcfg/usr/share/wallpapers/Vesper" ] ||
	fail "live session: mounted $(cat "$work/mounts")"
session test-credential yes run/credentials/@system/vesper.boot-profile yes
session test-without-pictures no run/credentials/@system/vesper.boot-profile no

[ "$failures" = 0 ] || exit 1
echo 'default_wallpapers_test: ok'
