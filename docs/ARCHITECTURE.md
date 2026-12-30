# Architecture

## Stack

| Layer | Choice | Notes |
|---|---|---|
| Base | Debian 13 stable | Newer Plasma or Mesa from Backports when needed |
| Image build | live-build in a Debian container, run by GitHub Actions | `make iso` locally |
| Installer | Calamares | Disk encryption on by default |
| Desktop | KDE Plasma 6, Wayland | Built-in accent colors and light/dark |
| Shell | Custom Plasma look-and-feel, QML launcher widget, floating panel as dock | Qt 6, QML, some C++ |
| Search | Phase 1: Baloo + KRunner. Phase 2: Rust indexing daemon (Tantivy or SQLite FTS5) as a systemd user service | Exposed over D-Bus |
| AI | llama.cpp for local models, small embedding model for semantic search | Opt-in, tiered, see `vesper-ai-tier` |
| Apps | APT plus Flatpak (Flathub) | Discover as the store |
| Updates | Btrfs snapshots with Snapper for rollback | Atomic updates are a later option |
| Security | AppArmor, ufw (deny incoming), LUKS | No telemetry packages |
| Performance | zram, systemd-oomd, few background services | Measure before tuning the kernel |

## AI tiers

`vesper-ai-tier` says which of the five tiers (Off, Basic, Standard, Performance, Plus) a computer
can run, why not the others, and which is the largest that fits. It only looks at the hardware. What
each needs is in the M4 plan (`docs/plans/M4-ai.md`, "Tiers"); our own tests still have to confirm
the numbers.

Cloud models are never on by default. When enabled, a visible indicator shows
whenever data leaves the device.

## Design rules

- One neutral zinc scale, mirrored between light and dark. See `DESIGN.md`.
- Accent color is a user setting. Neutral is the default.
- Everything works without AI.
