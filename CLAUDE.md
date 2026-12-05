# CLAUDE.md

Context for working on this repo in a Claude Code session.

## What this is

A Debian-based desktop OS (working name "YourOS", rename with `./tools/rename.sh`).
Goals: fast, private, good design, optional on-device AI. Inspired in structure by
LunariaOS (Debian base, launcher with search, category chips and app grid, Settings
with an Index page) plus Fedora's defaults and macOS-style polish. The look is our own.

## Decisions already made

- Base: Debian 13 "trixie" stable. Newer Plasma or Mesa via Backports if needed.
- Desktop: KDE Plasma 6 on Wayland. Chosen over GNOME for easier dock and launcher theming.
- Image build: live-build inside a `debian:trixie` container (`make iso`) and GitHub Actions.
- Installer: Calamares, with encryption offered.
- Theme: one neutral zinc scale, mirrored light and dark. Accent is a user setting, Neutral
  is the default. Tokens are in `docs/DESIGN.md` and implemented in
  `config/includes.chroot/usr/share/color-schemes/`.
- Search: phase 1 Baloo + KRunner behind a custom QML launcher; phase 2 a Rust indexing
  daemon (Tantivy or SQLite FTS5) as a systemd user service over D-Bus.
- AI: optional and off the critical path. `youros-ai-tier` picks low, mid or high. Local
  models via llama.cpp. Cloud only by opt-in with a visible indicator.
- Privacy: no telemetry, ufw deny-incoming, AppArmor, LUKS.

## Status

Scaffold only. Nothing has been built or booted yet. Expect fixes to package names and
live-build options on the first real build. The first job is Milestone 0 in
`docs/ROADMAP.md`: get `make iso` to succeed, boot it in QEMU, and reach the desktop.

## Useful commands

```sh
make lint   # sh -n over all scripts
make iso    # build the ISO in a trixie container (needs Docker, ~15 GB disk)
make run    # boot the newest ISO in QEMU
```

## Conventions

- Keep scripts POSIX `sh` unless there is a reason not to.
- Hooks in `config/hooks/live/` run inside the chroot; they must be idempotent and must
  not need a running init system or working iptables.
- Anything user-visible must work with AI turned off.
- Do not claim features that are not implemented in `README.md`.

## Design reference

An interactive desktop prototype (launcher, dock, settings, light and dark, accent
colors) exists as a Claude artifact: https://claude.ai/artifact/8otZgeGEU6XJA9jCxBehmH
Use it as the visual target for the launcher and Settings layouts.
