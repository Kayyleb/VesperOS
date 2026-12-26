#!/usr/bin/env python3
# wallpaper.py
"""Generate the Vesper wallpaper package from design/tokens.json.

Usage: python3 tools/gen/wallpaper.py [--tokens FILE] [--out DIR]

Writes DIR/metadata.json, DIR/contents/images/WxH.svg (light) and
DIR/contents/images_dark/WxH.svg (dark), one per size in tokens.wallpaper.sizes.
Each SVG is the 1440x900 prototype scene cropped like CSS "xMidYMid slice"
(scaled to cover, centered) so it renders at exactly WxH with no stretching.
The vesper-theme package's build turns each SVG into WxH.png (src/vesper-theme/wallpapers.sh);
Plasma then picks images_dark by itself when the color scheme is dark.
Stale WxH.svg files in those directories are removed.
"""
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tokens as T  # noqa: E402

OUT = os.path.join(T.ROOT, "src", "vesper-theme", "usr", "share", "wallpapers", "Vesper")
SIZE_NAME = re.compile(r"^\d+x\d+\.svg$")


def num(x):
    """Short, stable decimal text for SVG coordinates."""
    text = f"{x:.4f}".rstrip("0").rstrip(".")
    return "0" if text in ("", "-0") else text


def viewbox(canvas, size):
    """Canvas region (x, y, w, h) that "slice" shows in a size-shaped frame."""
    cw, ch = canvas
    w, h = size
    if w <= 0 or h <= 0:
        raise ValueError(f"bad wallpaper size {size!r}")
    scale = max(w / cw, h / ch)
    vw, vh = w / scale, h / scale
    return (cw - vw) / 2, (ch - vh) / 2, vw, vh


def scene(tokens, mode_name, keep_star=None):
    """The prototype scene's elements (sky, moon, stars, ridges) in canvas coordinates.
    keep_star(x, y, r), if given, decides which stars are drawn."""
    wp = tokens["wallpaper"]
    mode = tokens["modes"][mode_name]
    cw, ch = wp["canvas"]
    moon = wp["moon"]
    for color in [mode["sky"], mode["moon"], *mode["ridge"]]:
        T.rgb(color)  # raises ValueError on anything but #rrggbb
    lines = [
        f'<rect width="{cw}" height="{ch}" fill="{mode["sky"]}"/>',
        f'<circle cx="{num(moon["cx"])}" cy="{num(moon["cy"])}" r="{num(moon["r"])}" fill="{mode["moon"]}"/>',
    ]
    if mode["stars_opacity"] > 0:
        lines.append(f'<g fill="{mode["moon"]}" fill-opacity="{num(mode["stars_opacity"])}">')
        lines += [f'<circle cx="{num(sx)}" cy="{num(sy)}" r="{num(r)}"/>' for sx, sy, r in wp["stars"]
                  if keep_star is None or keep_star(sx, sy, r)]
        lines.append("</g>")
    if len(wp["ridges"]) != len(mode["ridge"]):
        raise ValueError(f"{mode_name}: {len(wp['ridges'])} ridge paths but {len(mode['ridge'])} ridge colors")
    for d, fill in zip(wp["ridges"], mode["ridge"]):
        lines.append(f'<path d="{d}" fill="{fill}"/>')
    return lines


def svg(tokens, mode_name, size):
    x, y, vw, vh = viewbox(tokens["wallpaper"]["canvas"], size)
    lines = ['<svg xmlns="http://www.w3.org/2000/svg" '
             f'width="{size[0]}" height="{size[1]}" viewBox="{num(x)} {num(y)} {num(vw)} {num(vh)}">']
    lines += scene(tokens, mode_name)
    lines.append("</svg>")
    return "\n".join(lines) + "\n"


def metadata():
    data = {"KPlugin": {"Authors": [{"Name": "Vesper project"}], "Id": "Vesper", "License": "GPL-3.0-or-later",
                        "Name": "Vesper"}}
    return json.dumps(data, indent=4, sort_keys=True) + "\n"


def build(tokens):
    """Return {relative path: text}."""
    files = {"metadata.json": metadata()}
    for mode_name, folder in (("light", "images"), ("dark", "images_dark")):
        for w, h in tokens["wallpaper"]["sizes"]:
            files[f"contents/{folder}/{w}x{h}.svg"] = svg(tokens, mode_name, (w, h))
    return files


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--tokens", default=T.TOKENS)
    p.add_argument("--out", default=OUT)
    args = p.parse_args(argv)
    files = build(T.load(args.tokens))
    for rel, text in files.items():
        T.write(os.path.join(args.out, rel), text)
    removed = []
    for folder in ("images", "images_dark"):
        keep = {os.path.basename(r) for r in files if r.startswith(f"contents/{folder}/")}
        removed += T.prune(os.path.join(args.out, "contents", folder), keep,
                           lambda n: SIZE_NAME.match(n) is not None)
    print(f"wallpaper: {len(files) - 1} images written to {os.path.relpath(args.out, T.ROOT)}"
          + (f", removed {', '.join(removed)}" if removed else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
