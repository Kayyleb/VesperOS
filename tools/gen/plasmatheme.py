#!/usr/bin/env python3
# plasmatheme.py
"""Generate the Vesper Plasma desktop theme from design/tokens.json.

Usage: python3 tools/gen/plasmatheme.py [--tokens FILE] [--out DIR]

Writes DIR (/usr/share/plasma/desktoptheme/Vesper in the vesper-theme package):
  metadata.json, plasmarc
  widgets/panel-background.svg        translucent panels (the dock and top bar)
  solid/widgets/panel-background.svg  the same frames, opaque (Plasma uses it while a
                                      window covers the panel, "adaptive" opacity)
  widgets/tasks.svg                   task manager item highlights; the active app also
                                      gets an accent bar along its bottom edge
  dialogs/background.svg              popups (launcher, tray, calendar)
Every other SVG falls back to Breeze, file by file.

Colors are not fixed: shapes use the current-color-scheme classes, so the theme
follows the active Vesper{Light,Dark}{Accent} color scheme. There is no `colors` file.

Each frame is the usual Plasma nine-slice (center, top, ..., bottomright, under a
prefix), one prefix per panel location: Plasma picks `south-` for the bottom dock,
`north-` for the top bar, and the bare prefix for any other panel. Corner radii,
margins and sizes come from the tokens. Pieces are plain .svg (no .svgz) so a reader
can diff them; ksvg accepts both.
"""
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
import argparse
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tokens as T  # noqa: E402
from wallpaper import num as n  # noqa: E402

OUT = os.path.join(T.ROOT, "src", "vesper-theme", "usr", "share", "plasma", "desktoptheme",
                   "Vesper")

SIDE = 32        # length of the stretchable edge and center pieces in the SVG (any value works)
SHADOW = 16      # shadow depth outside a frame, px
SHADOW_ALPHA = 0.22  # black; between the light (0.2) and dark (0.45) prototype shadows

# The quarter of a circle each corner draws, clockwise in SVG (y down) degrees,
# and where its circle's center sits inside an R x R cell (as multiples of R).
CORNERS = {
    "topleft": (180, 270, (1, 1)),
    "topright": (270, 360, (0, 1)),
    "bottomright": (0, 90, (0, 0)),
    "bottomleft": (90, 180, (1, 0)),
}


def point(cx, cy, r, degrees):
    a = math.radians(degrees)
    return f"{n(cx + r * math.cos(a))},{n(cy + r * math.sin(a))}"


def corner_fill(x, y, r, name):
    """Path filling the inside of a rounded corner whose R x R cell starts at x, y."""
    a0, a1, (fx, fy) = CORNERS[name]
    cx, cy = x + fx * r, y + fy * r
    return (f"M{point(cx, cy, r, a0)} A{n(r)},{n(r)} 0 0 1 {point(cx, cy, r, a1)} "
            f"L{n(cx)},{n(cy)} Z")


def corner_ring(x, y, r, name, width=1):
    """Path of the outline (width px, inside the shape) along a rounded corner."""
    a0, a1, (fx, fy) = CORNERS[name]
    cx, cy = x + fx * r, y + fy * r
    ri = r - width
    return (f"M{point(cx, cy, r, a0)} A{n(r)},{n(r)} 0 0 1 {point(cx, cy, r, a1)} "
            f"L{point(cx, cy, ri, a1)} A{n(ri)},{n(ri)} 0 0 0 {point(cx, cy, ri, a0)} Z")


def rect(x, y, w, h, attrs, ident=None):
    i = f'id="{ident}" ' if ident else ""
    return f'<rect {i}x="{n(x)}" y="{n(y)}" width="{n(w)}" height="{n(h)}" {attrs}/>'


def path(d, attrs):
    return f'<path d="{d}" {attrs}/>'


def fill_attrs(cls, opacity):
    return f'class="{cls}" style="fill:currentColor;fill-opacity:{n(opacity)}"'


def pieces(x, y, r):
    """Cells of a nine-slice frame with corner r placed at x, y: {name: (x, y, w, h)}."""
    c0, c1, c2 = x, x + r, x + r + SIDE
    r0, r1, r2 = y, y + r, y + r + SIDE
    return {
        "topleft": (c0, r0, r, r), "top": (c1, r0, SIDE, r), "topright": (c2, r0, r, r),
        "left": (c0, r1, r, SIDE), "center": (c1, r1, SIDE, SIDE), "right": (c2, r1, r, SIDE),
        "bottomleft": (c0, r2, r, r), "bottom": (c1, r2, SIDE, r), "bottomright": (c2, r2, r, r),
    }


EDGE_LINE = {  # where the 1 px outline sits inside each straight piece
    "top": lambda x, y, w, h: (x, y, w, 1),
    "bottom": lambda x, y, w, h: (x, y + h - 1, w, 1),
    "left": lambda x, y, w, h: (x, y, 1, h),
    "right": lambda x, y, w, h: (x + w - 1, y, 1, h),
}


def frame(prefix, x, y, r, fill, line=None, extra=None):
    """SVG elements of one nine-slice frame: `<prefix>-<piece>` groups with an optional
    1 px outline (cls, opacity) inside the shape. `extra` maps a piece name to a function
    (x, y, w, h) -> list of more shapes drawn on top in that piece."""
    p = f"{prefix}-" if prefix else ""
    out = []
    for name, (px, py, w, h) in pieces(x, y, r).items():
        shapes = []
        if name in CORNERS:
            shapes.append(path(corner_fill(px, py, r, name), fill_attrs(*fill)))
            if line:
                shapes.append(path(corner_ring(px, py, r, name), fill_attrs(*line)))
        else:
            shapes.append(rect(px, py, w, h, fill_attrs(*fill)))
            if line and name in EDGE_LINE:
                shapes.append(rect(*EDGE_LINE[name](px, py, w, h), fill_attrs(*line)))
        if extra and name in extra:
            shapes += extra[name](px, py, w, h)
        out.append(f'<g id="{p}{name}">' + "".join(shapes) + "</g>")
    return out


def mask(prefix, x, y, r):
    """Opaque `mask-<prefix>-<piece>` shapes matching a frame: the blur and contrast region."""
    p = f"{prefix}-" if prefix else ""
    out = []
    for name, (px, py, w, h) in pieces(x, y, r).items():
        ident = f'id="mask-{p}{name}" style="fill:#000000"'
        out.append(f'<path {ident} d="{corner_fill(px, py, r, name)}"/>' if name in CORNERS
                   else rect(px, py, w, h, 'style="fill:#000000"', f"mask-{p}{name}"))
    return out


def margins(prefix, x, y, size, name="hint"):
    """`<prefix>-hint-<side>-margin` rects: their thickness is the content margin."""
    p = f"{prefix}-" if prefix else ""
    hidden = 'style="fill:none"'
    return [
        rect(x, y, SIDE, size["top"], hidden, f"{p}{name}-top-margin"),
        rect(x + SIDE + 4, y, SIDE, size["bottom"], hidden, f"{p}{name}-bottom-margin"),
        rect(x + 2 * (SIDE + 4), y, size["left"], SIDE, hidden, f"{p}{name}-left-margin"),
        rect(x + 3 * (SIDE + 4), y, size["right"], SIDE, hidden, f"{p}{name}-right-margin"),
    ]


def shadows(x, y, r):
    """KWin shadow tiles around a frame with corner radius r, `shadow-*` ids.

    Sides fade from SHADOW_ALPHA at the frame edge to 0 at SHADOW px out. Corner tiles
    are (r + SHADOW) square and reach r px under the frame, so the shadow follows the
    rounded corner; inside the rounded corner they are clear, so a translucent panel
    shows no darker corners.
    """
    s, a = SHADOW, SHADOW_ALPHA
    defs, out = [], []
    stops_out = (f'<stop offset="0" stop-opacity="{n(a)}"/><stop offset="0.5" stop-opacity="{n(a * 0.35)}"/>'
                 '<stop offset="1" stop-opacity="0"/>')
    for side, (x1, y1, x2, y2) in {"top": (0, 1, 0, 0), "bottom": (0, 0, 0, 1),
                                   "left": (1, 0, 0, 0), "right": (0, 0, 1, 0)}.items():
        defs.append(f'<linearGradient id="g-{side}" x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}">'
                    + stops_out.replace("<stop ", '<stop stop-color="#000000" ') + "</linearGradient>")
    size = r + s
    hard = n(r / size)
    mid = n((r + s * 0.5) / size)
    centers = {"topleft": (size, size), "topright": (0, size), "bottomright": (0, 0), "bottomleft": (size, 0)}
    cells = {"topleft": (0, 0), "topright": (size + SIDE, 0),
             "bottomleft": (0, size + SIDE), "bottomright": (size + SIDE, size + SIDE)}
    for name, (cx, cy) in centers.items():
        ox, oy = x + cells[name][0], y + cells[name][1]
        defs.append(
            f'<radialGradient id="g-{name}" gradientUnits="userSpaceOnUse" cx="{n(ox + cx)}" cy="{n(oy + cy)}" '
            f'r="{n(size)}">'
            f'<stop offset="0" stop-color="#000000" stop-opacity="0"/>'
            f'<stop offset="{hard}" stop-color="#000000" stop-opacity="0"/>'
            f'<stop offset="{hard}" stop-color="#000000" stop-opacity="{n(a)}"/>'
            f'<stop offset="{mid}" stop-color="#000000" stop-opacity="{n(a * 0.35)}"/>'
            f'<stop offset="1" stop-color="#000000" stop-opacity="0"/></radialGradient>')
        out.append(rect(ox, oy, size, size, f'style="fill:url(#g-{name})"', f"shadow-{name}"))
    out += [
        rect(x + size, y + size - s, SIDE, s, 'style="fill:url(#g-top)"', "shadow-top"),
        rect(x + size, y + size + SIDE, SIDE, s, 'style="fill:url(#g-bottom)"', "shadow-bottom"),
        rect(x + size - s, y + size, s, SIDE, 'style="fill:url(#g-left)"', "shadow-left"),
        rect(x + size + SIDE, y + size, s, SIDE, 'style="fill:url(#g-right)"', "shadow-right"),
    ]
    out += margins("shadow", x + 2 * size + SIDE + 8, y, {k: s for k in ("top", "bottom", "left", "right")})
    return defs, out


def document(width, height, body, defs=()):
    return "\n".join([
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{n(width)}" height="{n(height)}">',
        "<!-- Generated by tools/gen/plasmatheme.py from design/tokens.json; edit those, then `make gen`. -->",
        "<defs>",
        # ksvg replaces this element's text with the active color scheme's .ColorScheme-* rules.
        '<style type="text/css" id="current-color-scheme">'
        ".ColorScheme-Text{color:#232629;}.ColorScheme-Background{color:#eff0f1;}"
        ".ColorScheme-Highlight{color:#3daee9;}.ColorScheme-NeutralText{color:#f67400;}"
        "</style>",
        *defs,
        "</defs>",
        *body,
        "</svg>",
    ]) + "\n"


def panel_frames(tokens):
    """(prefix, corner radius, content margins) for each panel location."""
    size, radius = tokens["size"], tokens["radius"]
    dock = size["dock_padding"]
    bar = max(0, (size["top_bar"] - 24) // 2)  # 24 px of content in the top bar
    return [
        ("south", radius["dock"], dict(top=dock, bottom=dock, left=dock, right=dock)),
        ("north", radius["button"], dict(top=bar, bottom=bar, left=8, right=8)),
        ("", radius["button"], dict(top=4, bottom=4, left=4, right=4)),
    ]


def panel_background(tokens, opacity):
    alpha = tokens["modes"]["light"]["panel"]["alpha"] if opacity is None else opacity
    border = tokens["modes"]["light"]["border"]["alpha"]
    body, y = [], 0
    for prefix, r, margin in panel_frames(tokens):
        height = 2 * r + SIDE
        body += frame(prefix, 0, y, r, ("ColorScheme-Background", alpha), ("ColorScheme-Text", border))
        body += margins(prefix, 0, y + height + 8, margin)
        y += height + SIDE + 24
    # Masks (the blur and contrast region): opaque copies of every frame.
    for prefix, r, _ in panel_frames(tokens):
        body += mask(prefix, 0, y, r)
        y += 2 * r + SIDE + 16
    # Gap between a floating panel and the screen edge.
    gap = tokens["size"]["dock_margin"]
    body.append(rect(0, y, SIDE, SIDE, 'style="fill:none"', "floating-center"))
    body += margins("floating", SIDE + 8, y, dict(top=gap, bottom=gap, left=gap, right=gap))
    y += SIDE + gap + 24
    # One set of shadow tiles serves every panel, so it follows the dock's corners (the
    # only floating panel by default). A floating panel with smaller corners (a floated
    # top bar) gets a small unshadowed wedge at each corner.
    defs, shadow = shadows(0, y, tokens["radius"]["dock"])
    body += shadow
    y += 2 * (tokens["radius"]["dock"] + SHADOW) + SIDE + 8
    return document(4 * (SIDE + 4) + 2 * (tokens["radius"]["dock"] + SHADOW) + SIDE + 8, y, body, defs)


# The active app's mark: a bar along the bottom edge of the focus frame, in the full
# accent color (ksvg maps ColorScheme-ButtonFocus to the scheme's DecorationFocus, which
# the Vesper schemes set to the accent). It sits in the stretchable bottom piece, so it
# spans the button minus its rounded corners (24 px on the 52 px dock button) and is
# centered. A faint accent fill alone was too weak: Neutral at 30 % is 1.7:1 on the
# light panel. The dock is translucent, so what is behind the bar depends on the
# wallpaper; a 1 px backing in the window color (opaque) sits under it, so the bar always
# meets 3:1 against its own edge, in every scheme, whatever the wallpaper
# (tests/shell/gen_test.sh). The bar is on the focus frame and on focus-hover, which Plasma
# uses for the active app under the pointer (before hover and focus).
FOCUS_MARK = {"class": "ColorScheme-ButtonFocus", "opacity": 1, "height": 3, "gap": 1,
              "backing": "ColorScheme-Background", "backing_width": 1}

TASK_STATES = {  # prefix: (color class, opacity)
    "normal": ("ColorScheme-Text", 0),
    "hover": ("ColorScheme-Text", 0.08),
    "focus": ("ColorScheme-Text", 0.12),
    "focus-hover": ("ColorScheme-Text", 0.16),
    "minimized": ("ColorScheme-Text", 0.04),
    "attention": ("ColorScheme-NeutralText", 0.25),
    "progress": ("ColorScheme-Highlight", 0.30),
}


def tasks(tokens):
    r = tokens["radius"]["button"]
    body, y = [], 0
    m = FOCUS_MARK

    def marker(state):
        def mark(x, y, w, h):
            top, b = y + h - m["gap"] - m["height"], m["backing_width"]
            return [rect(x, top - b, w, m["height"] + 2 * b, fill_attrs(m["backing"], 1),
                         state + "-mark-backing"),
                    rect(x, top, w, m["height"], fill_attrs(m["class"], m["opacity"]), state + "-mark")]
        return mark

    for state, fill in TASK_STATES.items():
        marked = state in ("focus", "focus-hover")
        body += frame(state, 0, y, r, fill, extra={"bottom": marker(state)} if marked else None)
        body += margins(state, 2 * r + SIDE + 8, y, dict(top=4, bottom=4, left=4, right=4))
        y += 2 * r + SIDE + 8
    return document(2 * r + SIDE + 8 + 4 * (SIDE + 4), y, body)


def dialog(tokens):
    r = tokens["radius"]["window"]
    solid = tokens["modes"]["light"]["panel_solid"]["alpha"]
    border = tokens["modes"]["light"]["border"]["alpha"]
    body = frame("", 0, 0, r, ("ColorScheme-Background", solid), ("ColorScheme-Text", border))
    y = 2 * r + SIDE + 8
    body += margins("", 0, y, dict(top=8, bottom=8, left=8, right=8))
    y += SIDE + 8
    body += mask("", 0, y, r)
    y += 2 * r + SIDE + 8
    defs, shadow = shadows(0, y, r)
    body += shadow
    y += 2 * (r + SHADOW) + SIDE + 8
    return document(2 * (r + SHADOW) + SIDE + 8 + 4 * (SIDE + 4), y, body, defs)


def metadata():
    data = {
        "KPackageStructure": "Plasma/Theme",
        "KPlugin": {
            "Authors": [{"Name": "Vesper project"}],
            "Description": "Vesper: translucent floating dock and top bar, colors from the active scheme",
            "EnabledByDefault": True,
            "Id": "Vesper",
            "License": "GPL-3.0-or-later",
            "Name": "Vesper",
            "Version": "0.1",
        },
        "X-Plasma-API": "5.0",
    }
    return json.dumps(data, indent=4, sort_keys=True) + "\n"


PLASMARC = """# Generated by tools/gen/plasmatheme.py; edit it, then `make gen`.
# Adaptive transparency: panels are translucent, and opaque (solid/) while a window
# covers them. Without this group Plasma forces every panel to translucent.
[AdaptiveTransparency]
enabled=true

# Ask KWin to blur behind panels and popups. KWin decides the strength, and turns blur
# off on software rendering, so the panels are readable without it.
[BlurBehindEffect]
enabled=true
"""


def build(tokens):
    return {
        "metadata.json": metadata(),
        "plasmarc": PLASMARC,
        "widgets/panel-background.svg": panel_background(tokens, None),
        "solid/widgets/panel-background.svg": panel_background(tokens, 1),
        "widgets/tasks.svg": tasks(tokens),
        "dialogs/background.svg": dialog(tokens),
    }


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--tokens", default=T.TOKENS)
    p.add_argument("--out", default=OUT)
    args = p.parse_args(argv)
    files = build(T.load(args.tokens))
    for rel, text in files.items():
        T.write(os.path.join(args.out, rel), text)
    print(f"plasma theme: {len(files)} files written to {os.path.relpath(args.out, T.ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
