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

Implemented so far as Plasma color schemes:
`config/includes.chroot/usr/share/color-schemes/YourOSDark.colors` and
`YourOSLight.colors`.

Type: Inter. Icons: Papirus for now; a custom set later.
