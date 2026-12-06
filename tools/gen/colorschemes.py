#!/usr/bin/env python3
"""Generate the Plasma color schemes Vesper{Light,Dark}{Accent}.colors from design/tokens.json.

Usage: python3 tools/gen/colorschemes.py [--tokens FILE] [--out DIR]

Every scheme sets its own selection, focus and on-accent colors, so nothing needs an
AccentColor override in kdeglobals. Every text role is contrast-checked (WCAG 2): at least
4.5:1 against both backgrounds of its group. Where an accent is too light for text on a
background (light Amber on buttons), its text color is the accent darkened toward the
text color just enough to pass; fills and focus lines keep the exact accent.
A failing check prints every failure and writes nothing.
Stale Vesper*.colors files in the output directory are removed.
"""
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tokens as T  # noqa: E402

OUT = os.path.join(T.ROOT, "config", "includes.chroot", "usr", "share", "color-schemes")

TEXT_MIN = 4.5

# Plasma's defaults for disabled and inactive effects, as in Breeze.
EFFECTS = """[ColorEffects:Disabled]
Color=56,56,56
ColorAmount=0
ColorEffect=0
ContrastAmount=0.65
ContrastEffect=1
IntensityAmount=0.1
IntensityEffect=2

[ColorEffects:Inactive]
ChangeSelectionColor=true
Color=112,111,110
ColorAmount=0.025
ColorEffect=2
ContrastAmount=0.1
ContrastEffect=2
Enable=false
IntensityAmount=0
IntensityEffect=0
"""


def kde(hex_color):
    return ",".join(str(c) for c in T.rgb(hex_color))


def readable(color, toward, backgrounds):
    """color, moved toward `toward` in 5% steps until it has TEXT_MIN contrast on every background."""
    for step in range(21):
        candidate = T.mix(color, toward, step / 20)
        if all(T.contrast(candidate, bg) >= TEXT_MIN for bg in backgrounds):
            return candidate
    return T.mix(color, toward, 1)


def group(bg, bg_alt, mode, accent):
    """Roles of one color group on the given backgrounds, using a mode's text palette."""
    s = mode["semantic"]
    accent_text = readable(accent, mode["text"], (bg, bg_alt))
    return {
        "BackgroundAlternate": bg_alt,
        "BackgroundNormal": bg,
        "DecorationFocus": accent,
        "DecorationHover": accent,
        "ForegroundActive": accent_text,
        "ForegroundInactive": mode["sub"],
        "ForegroundLink": s["link"],
        "ForegroundNegative": s["negative"],
        "ForegroundNeutral": s["neutral"],
        "ForegroundNormal": mode["text"],
        "ForegroundPositive": s["positive"],
        "ForegroundVisited": s["visited"],
    }


def scheme(tokens, mode_name, accent_name):
    mode = tokens["modes"][mode_name]
    dark = tokens["modes"]["dark"]
    accent = mode["accent"][accent_name]
    dark_accent = dark["accent"][accent_name]
    sf, dsf = mode["surface"], dark["surface"]
    on = mode["on_accent"]

    groups = {
        "Window": group(sf["window"], sf["window_alt"], mode, accent),
        "View": group(sf["view"], sf["view_alt"], mode, accent),
        "Button": group(sf["button"], sf["button_alt"], mode, accent),
        "Header": group(sf["window"], sf["window_alt"], mode, accent),
        # Tooltips are dark in both modes; they use the dark palette.
        "Tooltip": dict(group(sf["tooltip"], sf["tooltip"], dark, dark_accent),
                        ForegroundNormal=sf["tooltip_text"]),
        # Complementary (OSDs, lock screen parts) is dark in both modes, as in Breeze.
        "Complementary": group(dsf["window"], dsf["window_alt"], dark, dark_accent),
        "Selection": {
            "BackgroundAlternate": accent,
            "BackgroundNormal": accent,
            "DecorationFocus": accent,
            "DecorationHover": accent,
            "ForegroundActive": on,
            "ForegroundInactive": readable(T.mix(on, accent, 0.25), on, (accent,)),
            "ForegroundLink": on,
            "ForegroundNegative": on,
            "ForegroundNeutral": on,
            "ForegroundNormal": on,
            "ForegroundPositive": on,
            "ForegroundVisited": on,
        },
    }
    wm = {
        "activeBackground": sf["window"],
        "activeBlend": mode["text"],
        "activeForeground": mode["text"],
        "inactiveBackground": sf["window"],
        "inactiveBlend": mode["sub"],
        "inactiveForeground": mode["sub"],
    }
    return groups, wm


def check(name, groups):
    """Return a list of contrast failures for one scheme."""
    failures = []
    text_roles = ["ForegroundNormal", "ForegroundInactive", "ForegroundLink", "ForegroundVisited",
                  "ForegroundNegative", "ForegroundNeutral", "ForegroundPositive"]
    for gname, g in groups.items():
        for bg_role in ("BackgroundNormal", "BackgroundAlternate"):
            bg = g[bg_role]
            roles = ["ForegroundNormal", "ForegroundInactive"] if gname == "Selection" \
                else text_roles + ["ForegroundActive"]
            for role in roles:
                minimum = TEXT_MIN
                ratio = T.contrast(g[role], bg)
                if ratio < minimum:
                    failures.append(f"{name} [Colors:{gname}] {role} {g[role]} on {bg_role} {bg}: "
                                    f"{ratio:.2f}:1, needs {minimum}:1")
    return failures


def render(file_id, display, groups, wm):
    out = [EFFECTS]
    for gname in sorted(groups):
        out.append(f"[Colors:{gname}]")
        out += [f"{k}={kde(v)}" for k, v in sorted(groups[gname].items())]
        out.append("")
    out += ["[General]", f"ColorScheme={file_id}", f"Name={display}", "shadeSortColumn=true", "",
            "[KDE]", "contrast=4", "",
            "[WM]"]
    out += [f"{k}={kde(v)}" for k, v in sorted(wm.items())]
    return "\n".join(out) + "\n"


def build(tokens):
    """Return ({file name: text}, [failures])."""
    files, failures = {}, []
    for mode_name in ("light", "dark"):
        for accent_name in tokens["accents"]:
            file_id = f"Vesper{mode_name.capitalize()}{accent_name.capitalize()}"
            display = f"Vesper {mode_name.capitalize()} ({accent_name.capitalize()})"
            groups, wm = scheme(tokens, mode_name, accent_name)
            failures += check(file_id, groups)
            files[file_id + ".colors"] = render(file_id, display, groups, wm)
    return files, failures


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--tokens", default=T.TOKENS)
    p.add_argument("--out", default=OUT)
    args = p.parse_args(argv)
    files, failures = build(T.load(args.tokens))
    if failures:
        print("contrast check failed:", *failures, sep="\n  ", file=sys.stderr)
        return 1
    for name, text in files.items():
        T.write(os.path.join(args.out, name), text)
    removed = T.prune(args.out, files, lambda n: n.startswith("Vesper") and n.endswith(".colors"))
    print(f"color schemes: {len(files)} written to {os.path.relpath(args.out, T.ROOT)}"
          + (f", removed {', '.join(removed)}" if removed else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
