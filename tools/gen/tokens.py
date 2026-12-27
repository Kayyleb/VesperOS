# tokens.py
"""Shared helpers for the generators: load design/tokens.json, color math, file output.

Python 3 standard library only; works with Python 3.9 (macOS's /usr/bin/python3) and newer.
"""
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
import json
import os
import re

HEX = re.compile(r"#[0-9a-fA-F]{6}")

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOKENS = os.path.join(ROOT, "design", "tokens.json")


def load(path=TOKENS):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def rgb(hex_color):
    """'#rrggbb' -> (r, g, b) ints. Raises ValueError on anything else."""
    if not isinstance(hex_color, str) or not HEX.fullmatch(hex_color):
        raise ValueError(f"not a #rrggbb color: {hex_color!r}")
    return tuple(int(hex_color[i:i + 2], 16) for i in (1, 3, 5))


def mix(a, b, t):
    """Blend color a toward b by t (0..1), both '#rrggbb'; returns '#rrggbb'."""
    ca, cb = rgb(a), rgb(b)
    return "#" + "".join(f"{round(x + (y - x) * t):02x}" for x, y in zip(ca, cb))


def luminance(hex_color):
    def channel(c):
        c /= 255
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (channel(c) for c in rgb(hex_color))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a, b):
    """WCAG 2 contrast ratio between two opaque colors."""
    la, lb = sorted((luminance(a), luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def write(path, text):
    """Write text with LF endings only if it changed, so mtimes stay quiet."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    try:
        with open(path, encoding="utf-8", newline="") as f:
            if f.read() == text:
                return False
    except FileNotFoundError:
        pass
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return True


def prune(directory, keep, match):
    """Delete files in directory for which match(name) is true and name is not in keep."""
    if not os.path.isdir(directory):
        return []
    removed = []
    for name in sorted(os.listdir(directory)):
        if match(name) and name not in keep:
            os.remove(os.path.join(directory, name))
            removed.append(name)
    return removed
