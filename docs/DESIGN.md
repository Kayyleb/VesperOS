# Design tokens

One neutral zinc scale, mirrored between modes: same hue, same depth steps,
same radii, same panel opacity. Accent is a setting; Neutral is the default.

| Token | Dark | Light |
|---|---|---|
| Sky / base | `#17181b` | `#eceef1` |
| Ridge 1 (far) | `#222328` | `#dfe1e5` |
| Ridge 2 | `#1b1c20` | `#d1d3d8` |
| Ridge 3 (near) | `#141518` | `#c1c4ca` |
| Moon | `#ececef` | `#ffffff` |
| Panel (translucent) | `rgba(30,31,35,0.72)` | `rgba(255,255,255,0.72)` |
| Panel (solid) | `rgba(28,29,33,0.95)` | `rgba(250,250,251,0.95)` |
| Text | `#f2f3f5` | `#17181b` |
| Secondary text | `#a9abb3` | `#55575f` |
| Border | `rgba(255,255,255,0.12)` | `rgba(23,24,27,0.13)` |
| Accent: Neutral | `#e4e4e7` | `#3f3f46` |
| Accent: Sage | `#8fc79a` | `#2f7a47` |
| Accent: Amber | `#f0b45a` | `#a8620a` |
| Accent: Rose | `#ef7f9f` | `#b8325b` |
| Accent: Blue | `#7aa2f7` | `#2f5fd0` |

Text on an accent fill: `#111113` in dark mode, `#ffffff` in light mode.

The values live in `design/tokens.json`, which also holds the prototype-only tokens
(hover, scrim, shadow, selection alpha), the window surfaces and the semantic colors
(link, visited, negative, neutral, positive). Change a value there, then run `make gen`:

- `tools/gen/colorschemes.py` writes ten Plasma color schemes,
  `Vesper{Light,Dark}{Neutral,Sage,Amber,Rose,Blue}.colors`, and refuses to write any if a
  text color falls under 4.5:1 contrast against its background.
- `tools/gen/wallpaper.py` writes the `Vesper` wallpaper package as SVGs, one per screen
  size for light and dark; the image build renders them to PNG.
- `tools/gen/lookandfeel.py` writes the Vesper Light and Vesper Dark global themes and
  their desktop layout (top bar and dock).
- `tools/gen/installer.py` writes the installer (Calamares) branding: sidebar colors,
  slideshow, logo and welcome image. The logo is a placeholder, the dark wallpaper scene
  in a rounded square, until Vesper has a real mark.
- `tools/gen/plasmatheme.py` writes the `Vesper` Plasma theme: the translucent dock and top
  bar frames (with an opaque variant for when a window covers them), task highlights and
  popup frames. Their colors follow the active color scheme.
- `tools/gen/bootsplash.py` writes the boot menu splash (dark scene, "Vesper", version) and
  the GRUB and isolinux menu colors.

CI fails if `make gen` would change a committed file.

Type: Inter. Icons: the Fluent icon theme
([vinceliuice/Fluent-icon-theme](https://github.com/vinceliuice/Fluent-icon-theme),
GPL-3.0) is the default: `Fluent-light` (dark panel icons, for the light top bar) in
light mode and `Fluent-dark` in dark mode. It isn't packaged in Debian, so the ISO installs
a pinned upstream release system-wide (`tools/fetch-fluent.sh`, the 0155-icons hook), and
it inherits Breeze for icons it doesn't draw. It replaced Papirus (Milestone 1's first
choice) on 2026-12-16.
