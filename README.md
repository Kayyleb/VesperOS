# VesperOS

A fast, private, good-looking Debian-based desktop with optional on-device AI.
Inside the system it is simply called **Vesper**.

- **Base:** Debian 13 "trixie" (stable)
- **Desktop:** KDE Plasma 6 on Wayland, with a custom neutral light/dark theme
- **Signature feature:** a Spotlight-style launcher backed by a local search index
- **AI:** optional, on-device first, tiered by hardware, cloud only if you opt in
- **Privacy:** no telemetry, firewall on by default, encrypted installs

> Status: scaffold. The configuration has not been built or booted yet, so expect
> package-name or option fixes on the first real build. See `docs/ROADMAP.md`.

## Build an ISO

Requires Docker (or Podman with the same flags) and about 15 GB of free disk.

```sh
make iso      # builds vesper-*.iso in this folder (10-40 minutes the first time)
make run      # boots it in QEMU (needs qemu-system-x86_64)
make clean    # removes build output
make lint     # syntax-checks the shell scripts
```

No local Docker? Push to GitHub and the **Build ISO** workflow builds it and
attaches the ISO as a downloadable artifact.

## Layout

| Path | What it is |
|---|---|
| `auto/config` | live-build settings (distribution, installer, bootloader, ISO name) |
| `config/package-lists/` | What gets installed: base, desktop, privacy |
| `config/hooks/live/` | Scripts run inside the image build: privacy, branding, Flathub |
| `config/includes.chroot/` | Files copied into the image as-is: color schemes, default settings, tools |
| `tools/check-packages.sh` | Preflight: do all listed packages resolve on trixie? (`make check-packages`) |
| `tests/` | Tests for the scripts (`make test`) |
| `docs/` | Architecture, roadmap, design tokens |

## License

Not chosen yet. Suggested: GPL-3.0-or-later for code, CC BY-SA 4.0 for artwork.
Pick one before the first public release.
