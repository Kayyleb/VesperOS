#!/bin/sh
# default-wallpapers/: the pictures there now, tools/default-wallpapers.py on made-up ones, the
# hook that installs them, and the live session's switch for the boot test. All writes go to a
# temporary directory.
set -eu
cd "$(dirname "$0")/.."
tool=tools/default-wallpapers.py
hook=config/hooks/live/0152-default-wallpapers.hook.chroot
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
import struct, sys, zlib
path, kind, width, height, *extra = sys.argv[1:]
width, height = int(width), int(height)


def chunk(name, body):
    return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))


def part(marker, body):
    return bytes([0xFF, marker]) + struct.pack(">H", len(body) + 2) + body


def exif(turn):
    entry = struct.pack("<HHIHH", 0x0112, 3, 1, turn, 0)
    return b"Exif\0\0II*\0" + struct.pack("<IH", 8, 1) + entry + b"\0" * 4 + b"GPS 52.1 4.3"


if kind == "png":
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 1, 0, 0, 0, 0))
    if "text" in extra:
        data += chunk(b"tEXt", b"Author\0Somebody Secret")
    if "exif" in extra:
        data += chunk(b"eXIf", exif(1)[6:])
    if "profile" in extra:
        data += chunk(b"iCCP", b"p\0\0" + zlib.compress(b"profile"))
    if "animation" in extra:
        data += chunk(b"acTL", bytes(8))
    data += chunk(b"IDAT", zlib.compress((b"\0" + bytes((width + 7) // 8)) * height)) + chunk(b"IEND", b"")
else:
    data = b"\xff\xd8" + part(0xE0, b"JFIF\0" + bytes(9))
    if "exif" in extra:
        data += part(0xE1, exif(1))
    if "turned" in extra:
        data += part(0xE1, exif(6))
    if "comment" in extra:
        data += part(0xFE, b"taken by Somebody Secret")
    if "profile" in extra:
        data += part(0xE2, b"ICC_PROFILE\0\1\1profile")
    data += part(0xC4, bytes(20)) + part(0xC2, struct.pack(">BHHB", 8, height, width, 1) + bytes(3))
    data += part(0xDA, bytes(6)) + b"\x12\xff\x00\x34" + part(0xC4, bytes(20)) + part(0xDA, bytes(6)) + b"\x56\xff\xd9"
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
want='./Vesper-misty-lake-2/contents/images/800x600.jpg ./Vesper-misty-lake-2/metadata.json ./Vesper/contents/images/3840x2160.jpg ./Vesper/contents/images_dark/1920x1200.png ./Vesper/metadata.json '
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
if run; then fail 'must not empty a folder it did not make'; fi
[ -d "$out/somebody" ] && [ -d "$out/Vesper" ] || fail 'emptied a folder it did not make'

for only in light dark; do
	folder
	make_picture "$src/$only.png" png 1920 1080
	run || fail "only $only: $(cat "$work/log")"
	cmp -s "$out/Vesper/contents/images/1920x1080.png" "$out/Vesper/contents/images_dark/1920x1080.png" ||
		fail "only $only: both modes must use it"
done

for case in 'png text' 'png exif' 'png trailing' 'jpg exif' 'jpg comment' 'jpg trailing'; do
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

folder; make_picture "$src/light.jpg" jpg 1920 1080 turned; refused 'a turned photo' 'stored turned'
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

# ---- the hook ----
image() { # a new image root with the generated wallpaper
	n=$((n + 1))
	root=$work/root$n
	mkdir -p "$root/usr/share/wallpapers" "$root/usr/src/vesper"
	cp -R config/includes.chroot/usr/share/wallpapers/Vesper "$root/usr/share/wallpapers/"
	for svg in "$root"/usr/share/wallpapers/Vesper/contents/images*/*.svg; do
		mv "$svg" "${svg%.svg}.png" # as the 0150 hook leaves them
	done
}
install_them() { VESPER_ROOT="$root" sh "$hook" >"$work/log" 2>&1; }
login() { (cd "$root/usr/share/vesper" && readlink login-background); }

image
mkdir "$root/usr/src/vesper/wallpapers"
install_them || fail "hook, empty folder: $(cat "$work/log")"
[ "$(ls "$root/usr/share/wallpapers")" = Vesper ] || fail 'hook, empty folder: the wallpapers changed'
[ "$(login)" = ../wallpapers/Vesper/contents/images_dark/3840x2160.png ] || fail "hook, empty folder: login screen $(login)"
[ -s "$root/usr/share/vesper/login-background" ] || fail 'hook, empty folder: the login link leads nowhere'

folder
make_picture "$src/light.jpg" jpg 3840 2160
make_picture "$src/dark.jpg" jpg 2560 1600
make_picture "$src/lake.png" png 100 100
image
out=$root/usr/src/vesper/wallpapers
run || fail 'hook: cannot make packages'
install_them || fail "hook, own pictures: $(cat "$work/log")"
[ "$(ls "$root/usr/share/wallpapers" | tr '\n' ' ')" = 'Vesper Vesper-lake VesperMoon ' ] || fail "hook, own pictures: $(ls "$root/usr/share/wallpapers")"
[ "$(login)" = ../wallpapers/Vesper/contents/images_dark/2560x1600.jpg ] || fail "hook, own pictures: login screen $(login)"
cmp -s "$src/light.jpg" "$root/usr/share/wallpapers/Vesper/contents/images/3840x2160.jpg" || fail 'hook: the default is not the picture'
python3 -I - "$root/usr/share/wallpapers/VesperMoon" <<'PY' || fail 'hook: the generated wallpaper'
import json, pathlib, sys
moon = pathlib.Path(sys.argv[1])
plugin = json.load(open(moon / "metadata.json"))["KPlugin"]
assert (plugin["Id"], plugin["Name"]) == ("VesperMoon", "Vesper Moon"), plugin
assert (moon / "contents/images_dark/3840x2160.png").is_file()
PY
before=$(cd "$root" && find . | sort)
install_them || fail "hook, second run: $(cat "$work/log")"
[ "$(cd "$root" && find . | sort)" = "$before" ] || fail 'hook, second run: something changed'

image
if install_them; then fail 'hook: accepted a build without tools/default-wallpapers.py'; fi
grep -q 'make iso runs' "$work/log" || fail 'hook: must say what is missing'

# ---- the wiring ----
awk '/^iso:/ { on = 1; next } /^[^[:space:]#]/ { on = 0 }
	on && /default-wallpapers\.py$/ { made = 1 }
	on && /build-id\.sh$/ { exit !made }' Makefile || fail 'make iso must run default-wallpapers.py before build-id.sh'
for later in 0155 0160; do
	[ -e "$(echo config/hooks/live/$later-*)" ] || fail "no $later hook: check the order again"
done
grep -qx 'Image=Vesper' config/includes.chroot/usr/share/plasma/look-and-feel/org.vesper.desktop/contents/defaults ||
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
