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

## Adding a photo (on a Mac)

In a terminal, in the project folder:

```sh
python3 tools/default-wallpapers.py --add ~/Pictures/lake.heic --name light
```

This copies any photo your Mac can open, iPhone HEIC files too. The copy is upright, the
right size, in standard colors, and holds nothing hidden. Your original isn't touched. Use
`dark` or any other name in place of `light`.

You can also put a finished JPG or PNG here by hand. Then run
`python3 tools/default-wallpapers.py --clean` **before you commit it**.

## Good to know

- **Privacy:** photos hold where and when they were taken. This repository is public, and what
  is pushed stays in its history for good, even if it is removed later. So don't upload photos
  through GitHub's web page; that skips the clean-up.
- **Colors:** sRGB or Display P3. A picture says how its colors are meant in a color profile, and
  that can name your monitor. `--clean` swaps it for a neutral one of the same colors, and any
  other kind is refused. `--add` converts the colors for you; without a Mac, convert the picture
  to sRGB in a photo program (in GIMP: Image, Color Management) and save it again.
- **Size:** 3840 x 2160 is best; a default must be at least 1920 x 1080. At most 15 MB each.
  Pictures are scaled to fill the screen, so edges can be cut off on other shapes.
- **Rights:** Vesper is public and may be sold, so only add pictures you made or may give out
  that way. For someone else's, add a line below with the author, the source and the license.

## Credits

None yet.
