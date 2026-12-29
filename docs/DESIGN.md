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

The files the look is made of are in `src/vesper-theme/usr`, which becomes the `vesper-theme`
package; the logo icon is in `src/vesper-branding/usr`, the `vesper-branding` package.

- `tools/gen/logo.py` writes the logo (below): the mark for light and dark backgrounds and
  the app icon, in `design/logo/` and as the `vesper` icon (os-release `LOGO`, the dock's
  launcher button), and Welcome's own icon and marks (below). The other generators draw the
  mark from the same tokens. Only the `vesper` icon belongs to `vesper-branding`; Welcome's
  pictures are in its own package, `vesper-welcome`.
- `tools/gen/colorschemes.py` writes ten Plasma color schemes,
  `Vesper{Light,Dark}{Neutral,Sage,Amber,Rose,Blue}.colors`, and refuses to write any if a
  text color falls under 4.5:1 contrast against its background.
- `tools/gen/wallpaper.py` writes the `Vesper` wallpaper package as SVGs, one per screen
  size for light and dark; the build of the `vesper-theme` package renders them to PNG. Pictures in
  `default-wallpapers/` take its place as the default (see the README there).
- `tools/gen/lookandfeel.py` writes the Vesper Light and Vesper Dark global themes and
  their desktop layout (top bar and dock).
- `tools/gen/installer.py` writes the installer (Calamares) branding: sidebar colors,
  slideshow, logo (the app icon) and welcome image.
- `tools/gen/plasmatheme.py` writes the `Vesper` Plasma theme: the translucent dock and top
  bar frames (with an opaque variant for when a window covers them), task highlights and
  popup frames. Their colors follow the active color scheme. The top bar as Vesper sets it up shows
  none of its frame, only its icons and the clock: its search button (`org.vesper.searchbutton`)
  asks Plasma for a panel without a background. On a wallpaper that isn't one of Vesper's own
  (`/usr/share/wallpapers/Vesper*`), it draws a soft veil in the window color behind the icons and
  the clock (`Veil.qml`), from the button to the end of the bar and nowhere else, so that they keep
  4.5:1 on any picture. Vesper's own have to give that without it, at the top right, in both modes. Set to Opaque in Plasma's panel settings, the bar has a background again: for somebody who
  puts widgets elsewhere in it.
- `tools/gen/bootsplash.py` writes the boot menu splash (dark scene, logo, "Vesper", version) and
  the GRUB and isolinux menu colors.

CI fails if `make gen` would change a committed file.

## Switch

On: the track is filled with the accent and the knob sits at the end of it in the on-accent
color. Off: a faint track (the text color at 0.18 in light mode, 0.16 in dark:
`switch_off` in the tokens) with a white knob at the start. Every accent keeps on and off
at least 3:1 apart; Amber in light mode is the closest (3.13:1). Drawn by
`src/vesper-settings/usr/share/vesper/settings/VesperSwitch.qml`.

## Logo

A square-root sign, which is the V of Vesper, with the evening star at the end of its
bar. The owner's design, subject to change.

| Where | Square root | Star | Background |
|---|---|---|---|
| Light backgrounds (`design/logo/vesper-light.svg`; Welcome's first page) | `#4e3d7e` | `#a08be8` | none |
| Dark backgrounds (`design/logo/vesper-dark.svg`; Welcome's first page, boot splash) | `#cbbef7` | `#a08be8` | none |
| App icon (`design/logo/vesper-icon.svg`, `vesper`; dock, About this System) | `#cbbef7` | `#e4dcff` | `#4e3d7e` rounded tile |
| Welcome's icon (`vesper-welcome`; dock, title bar) | `#4e3d7e` | `#a08be8` | `#e4dcff` rounded tile |

The installer's icon (`vesper-installer`) is the app icon with a badge: an arrow onto a line.
They keep the launcher, Welcome and the installer apart in the dock.

The star keeps one color on light and dark backgrounds. Each square-root color reaches
3:1 against its backgrounds, WCAG's rule for graphics; `logo.py` refuses to write if one
falls short.

Type: Inter. Icons: the Fluent icon theme
([vinceliuice/Fluent-icon-theme](https://github.com/vinceliuice/Fluent-icon-theme),
GPL-3.0) is the default: `Fluent-light` (dark panel icons, for a light wallpaper) in
light mode and `Fluent-dark` in dark mode. It isn't packaged in Debian, so Vesper makes a
package of a pinned upstream release (`src/vesper-icons-fluent`, `tools/build/fetch-fluent.sh`), and
it inherits Breeze for icons it doesn't draw. It replaced Papirus (Milestone 1's first
choice) on 2026-12-16.
