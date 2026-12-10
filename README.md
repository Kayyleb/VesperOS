# VesperOS

A fast, private, good-looking desktop built on Debian. Inside the system it is simply
called **Vesper**.

<p>
  <img src="docs/screenshots/desktop-light.png" alt="Vesper desktop in light mode" width="49%">
  <img src="docs/screenshots/desktop-dark.png" alt="Vesper desktop in dark mode" width="49%">
</p>

> **Status: early development.** The live ISO is built and booted to the desktop in CI on
> every push that changes more than docs. Installing has been tested in a VM (UEFI,
> Secure Boot, encrypted, offline), not yet on real hardware. Dual-booting with Debian
> on the same disk does not work yet.

## What works now

- **Debian 13 "trixie"** with **KDE Plasma 6** on Wayland, as a live image for USB or DVD (UEFI boot is tested in CI).
- **The Vesper look:** light mode by default and dark mode, five accent colors, a
  wallpaper with light and dark versions, a translucent top bar with tray and clock, and
  a floating dock that marks the active app with a bar in the accent color. Neutral is
  the default accent. The boot menu, login screen and installer are themed to match.
- **Settings:** a Vesper Settings window in the dock, with search and tiles for everyday
  settings (Wi-Fi, display, sound, colors and accent, power, users, updates and more).
  Each tile opens KDE's page for it; "All settings" opens KDE System Settings.
- **Switching appearance:** the accent from Settings, Colors & Accent (pick the Vesper
  scheme for the current mode), and light or dark mode (colors and icons together) from a
  terminal or KRunner:
  `vesper-appearance --mode dark` (or `light`, `toggle`), `--accent sage`, `--list`.

<p align="center">
  <img src="docs/screenshots/vesper-settings.png" alt="Vesper Settings, with the accent bar under its dock icon" width="60%">
</p>

- **Apps:** Brave Origin as the only browser, Marknote for notes, Dolphin, Konsole, and
  Discover with Flathub.
- **Privacy:** no telemetry, a firewall that blocks incoming connections, AppArmor, and
  disk encryption offered in the installer.
- **Installer:** "Install Vesper" on the live desktop (Calamares).

Planned next: a Spotlight-style launcher with local search, then optional on-device AI.
See [`docs/ROADMAP.md`](docs/ROADMAP.md).

## Try it

Every push to GitHub that changes more than docs runs the **Build ISO** workflow; download the ISO from the run's
artifacts. Or build it yourself (Docker and about 15 GB of free disk):

```sh
make iso      # build vesper-*.iso (10-40 minutes the first time)
make run      # boot the newest ISO in QEMU (UEFI; slow on Apple Silicon)
make test     # run the tests (also: make lint)
```

## Layout

| Path | What it is |
|---|---|
| `auto/config` | live-build settings |
| `config/` | Package lists, build hooks, and files copied into the image |
| `design/tokens.json` | Colors, radii and sizes; `make gen` turns them into themes, wallpaper and artwork |
| `tools/` | Generators and helper scripts |
| `tests/` | Tests (`make test`) and the QEMU boot check |
| `docs/` | Design, roadmap and plans |

## License

Not chosen yet; it will be decided before the first public release.
