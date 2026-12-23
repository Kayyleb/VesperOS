# Default wallpapers

The pictures in this folder are Vesper's backgrounds.

| File | What it is |
|---|---|
| `light.jpg` or `light.png` | The default background in light mode |
| `dark.jpg` or `dark.png` | The default background in dark mode, also shown behind the login screen (its text is white, so pick a dark picture) |
| any other `.jpg` or `.png` | An extra choice in Settings, Wallpaper, under the file's name (`misty-lake.jpg` becomes "Misty Lake") |

With only one of `light` and `dark`, both modes use it. With neither, the default stays the
moon and ridges drawn from `design/tokens.json`; once there is a default here, that one is
offered as "Vesper Moon".

- **Size:** 3840 x 2160 is best; a default must be at least 1920 x 1080. At most 15 MB each.
  Pictures are scaled to fill the screen, so edges can be cut off on other shapes.
- **Rights:** this repository and Vesper are public and may be sold, so only add pictures you
  made or may give out that way. For someone else's, add a line below with the author, the
  source and the license.
- **Privacy:** photos can hold the place and time they were taken. After adding one, run
  `python3 tools/default-wallpapers.py --clean`, which removes that. The tests refuse
  pictures that still have it.

## Credits

None yet.
