#!/usr/bin/env python3
"""Turn the pictures in default-wallpapers/ into Plasma wallpaper packages.

Usage: python3 tools/default-wallpapers.py [--source DIR] [--out DIR]
       python3 tools/default-wallpapers.py --clean [--source DIR]
       python3 tools/default-wallpapers.py --check [--source DIR]

`make iso` runs the first form. It writes one package per picture for the image build
(config/hooks/live/0152-default-wallpapers.hook.chroot installs them): "Vesper" from light.*
and dark.*, and one named after each other picture. Without light and dark there is no
"Vesper" here, and the generated moon and ridges (tools/gen/wallpaper.py) stay the default.

--clean removes hidden data (place, time, camera, comments) from the pictures themselves;
--check only says what is wrong. default-wallpapers/README.md is the guide for people.
Python's standard library only.
"""
import argparse
import json
import re
import shutil
import struct
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "default-wallpapers"
OUT = ROOT / "config/includes.chroot/usr/src/vesper/wallpapers"
MAX_BYTES = 15 * 1000 * 1000
MIN_SIZE = (1920, 1080)
MAX_SIDE = 16384
PNG = b"\x89PNG\r\n\x1a\n"
# What a picture needs to look right. Everything else that isn't image data is dropped.
PNG_KEEP = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP", b"cICP", b"sBIT", b"pHYs"}
HINT = "run: python3 tools/default-wallpapers.py --clean"


class Bad(Exception):
    """A picture that can't be used, with the reason for its owner."""


def png_chunks(data):
    at = len(PNG)
    while at < len(data):
        if at + 12 > len(data):
            raise Bad("the file is cut off")
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        end = at + 12 + length
        if end > len(data):
            raise Bad("the file is cut off")
        body = data[at + 8:end - 4]
        if zlib.crc32(kind + body) != struct.unpack(">I", data[end - 4:end])[0]:
            raise Bad("the file is damaged")
        yield kind, body, data[at:end]
        at = end
        if kind == b"IEND":
            if data[at:].strip(b"\0"):
                yield b"trailing data", b"", b""
            return
    raise Bad("the file is cut off")


def jpeg_parts(data):
    """(marker, body, raw) up to the image data, then (None, b"", the rest)."""
    at = 2
    while True:
        if data[at:at + 1] != b"\xff":
            raise Bad("the file is damaged")
        while data[at + 1:at + 2] == b"\xff":  # padding
            at += 1
        if at + 4 > len(data):
            raise Bad("the file is cut off")
        marker = data[at + 1]
        length = struct.unpack(">H", data[at + 2:at + 4])[0]
        end = at + 2 + length
        if length < 2 or end > len(data):
            raise Bad("the file is cut off")
        yield marker, data[at + 4:end], data[at:end]
        at = end
        if marker == 0xDA:  # the image data; what follows its end isn't picture
            stop = data.find(b"\xff\xd9", at)
            if stop < 0:
                raise Bad("the file is cut off")
            yield None, b"", data[at:stop + 2]
            if data[stop + 2:].strip(b"\0"):
                yield 0xFE, b"trailing data", b""
            return


def orientation(exif):
    """The EXIF orientation (1: upright), or 1 when there is none."""
    tiff = exif[6:]
    order = {b"II": "<", b"MM": ">"}.get(tiff[:2])
    if not order:
        return 1
    try:
        at = struct.unpack(order + "I", tiff[4:8])[0]
        for n in range(struct.unpack(order + "H", tiff[at:at + 2])[0]):
            entry = tiff[at + 2 + 12 * n:at + 14 + 12 * n]
            if struct.unpack(order + "H", entry[:2])[0] == 0x0112:
                return struct.unpack(order + "H", entry[8:10])[0]
    except struct.error:
        pass
    return 1


def read(path):
    """(extension, width, height, names of hidden data, the picture without it)."""
    data = path.read_bytes()
    hidden, size = [], None
    if data.startswith(PNG):
        extension, kept = "png", [PNG]
        for kind, body, raw in png_chunks(data):
            if kind == b"IHDR":
                size = struct.unpack(">II", body[:8])
            if kind == b"acTL":
                raise Bad("it is an animation")
            if kind in PNG_KEEP:
                kept.append(raw)
            else:
                hidden.append(kind.decode("latin-1"))
    elif data.startswith(b"\xff\xd8"):
        extension, kept = "jpg", [b"\xff\xd8"]
        for marker, body, raw in jpeg_parts(data):
            if marker is None:
                kept.append(raw)
                continue
            # Start of frame: every kind but the tables that share its numbers.
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                size = struct.unpack(">HH", body[1:5])[::-1]
            if marker == 0xE1 and body.startswith(b"Exif\0\0") and orientation(body) not in (0, 1):
                raise Bad("it is stored turned; open it, save it upright and add it again")
            # APP0 (JFIF), APP2 with a color profile and APP14 (Adobe's color transform) matter.
            if not (0xE0 <= marker <= 0xEF or marker == 0xFE) or marker in (0xE0, 0xEE) \
                    or (marker == 0xE2 and body.startswith(b"ICC_PROFILE\0")):
                kept.append(raw)
            else:
                name = re.sub(r"[^\x20-\x7e]", "", body.split(b"\0")[0][:24].decode("latin-1"))
                hidden.append("comment" if marker == 0xFE and body != b"trailing data" else name or "unknown data")
    else:
        raise Bad("it is not a JPG or PNG picture, whatever its name says; save it as one")
    if not size:
        raise Bad("its size can't be read")
    if not all(0 < side <= MAX_SIDE for side in size):
        raise Bad(f"it is {size[0]} x {size[1]}")
    return extension, size[0], size[1], hidden, b"".join(kept)


def pictures(source):
    """The picture files, by name. Anything else but the README is an error."""
    found = []
    for path in sorted(source.iterdir()) if source.is_dir() else []:
        if path.name.startswith(".") or path.name == "README.md":
            continue
        if not path.is_file() or path.is_symlink() or path.suffix.lower() not in (".jpg", ".jpeg", ".png"):
            sys.exit(f"default-wallpapers: {path.name}: only .jpg and .png files belong here")
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 _-]*", path.stem):
            sys.exit(f"default-wallpapers: {path.name}: use letters, digits, spaces, - and _ in the name")
        found.append(path)
    return found


def identity(path):
    return re.sub(r"[ _-]+", "-", path.stem.lower()).strip("-")


def load(source):
    """{identity: (path, extension, width, height, hidden, data)}, checked."""
    loaded, wrong = {}, []
    for path in pictures(source):
        name = identity(path)
        try:
            if path.stat().st_size > MAX_BYTES:
                raise Bad(f"it is over {MAX_BYTES // 1000000} MB; save it as a JPG")
            if name in loaded:
                raise Bad(f"there is also {loaded[name][0].name}; keep one")
            picture = read(path)
            if name in ("light", "dark") and (picture[1] < MIN_SIZE[0] or picture[2] < MIN_SIZE[1]):
                raise Bad(f"it is {picture[1]} x {picture[2]}; a default needs at least {MIN_SIZE[0]} x {MIN_SIZE[1]}")
            loaded[name] = (path, *picture)
        except Bad as reason:
            wrong.append(f"default-wallpapers: {path.name}: {reason}")
    if wrong:
        sys.exit("\n".join(wrong))
    return loaded


def package(out, identifier, name, light, dark=None):
    for sub, picture in (("images", light), ("images_dark", dark)):
        if picture:
            _, extension, width, height, _, data = picture
            folder = out / identifier / "contents" / sub
            folder.mkdir(parents=True)
            (folder / f"{width}x{height}.{extension}").write_bytes(data)
    metadata = {"KPlugin": {"Authors": [{"Name": "Vesper project"}], "Id": identifier, "Name": name}}
    (out / identifier / "metadata.json").write_text(json.dumps(metadata, indent=4) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--source", type=Path, default=SOURCE)
    parser.add_argument("--out", type=Path, default=OUT)
    parser.add_argument("--clean", action="store_true")
    parser.add_argument("--check", action="store_true")
    options = parser.parse_args()
    loaded = load(options.source)
    if options.clean:
        for path, _, _, _, hidden, data in loaded.values():
            if hidden:
                path.write_bytes(data)
                print(f"{path.name}: removed {', '.join(sorted(set(hidden)))}")
        return
    dirty = [f"default-wallpapers: {picture[0].name} holds hidden data ({', '.join(sorted(set(picture[4])))}); {HINT}"
             for picture in loaded.values() if picture[4]]
    if dirty:
        sys.exit("\n".join(dirty))
    if options.check:
        return
    # The last run's packages. Only a folder this script made: they all have metadata.json.
    if options.out.is_dir():
        if any(not (entry / "metadata.json").is_file() for entry in options.out.iterdir()):
            sys.exit(f"default-wallpapers: {options.out} holds something else; not touching it")
        shutil.rmtree(options.out)
    options.out.mkdir(parents=True)
    light, dark = loaded.pop("light", None), loaded.pop("dark", None)
    if light or dark:
        package(options.out, "Vesper", "Vesper", light or dark, dark or light)
    for name, picture in loaded.items():
        words = [word[:1].upper() + word[1:] for word in re.split(r"[ _-]+", picture[0].stem) if word]
        package(options.out, f"Vesper-{name}", " ".join(words), picture)
    default = "default-wallpapers/" if light or dark else "the generated moon and ridges"
    print(f"default-wallpapers: the default is {'from ' if light or dark else ''}{default}; "
          f"{len(loaded)} more to choose from")


if __name__ == "__main__":
    main()
