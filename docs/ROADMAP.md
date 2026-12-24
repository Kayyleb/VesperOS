# Roadmap

## Milestone 0: first boot
- [x] `make iso` succeeds on a clean machine (GitHub Actions runner)
- [x] ISO boots in QEMU with UEFI (CI boot test with screenshots)
- [x] ISO boots on one real laptop (UEFI): Lenovo, Ryzen 6000 with Radeon 680M; Wi-Fi,
      Bluetooth, sound, video, USB and brightness work
- [x] Live session reaches the Plasma desktop with the Vesper Dark scheme (about 60 s in QEMU)
- [x] Calamares installs to disk, with encryption (QEMU: UEFI, Secure Boot, offline)

## Milestone 1: look and feel
- [x] Look-and-feel package (light and dark) built from `docs/DESIGN.md`
- [x] Wallpaper set (moon and ridges, light and dark)
- [x] Floating dock configured through Plasma panel defaults
- [x] Settings: accent color picker works from System Settings (Colors page, ten schemes)
- [x] Fluent icon theme as the default (replaces Papirus): a pinned upstream release built
      into the ISO, light and dark variants following the mode

## Milestone 2: launcher and search
- [x] Launcher widget (QML): search bar, category chips, app grid, results list
- [x] Wired to Baloo and KRunner
- [ ] Measure search latency on a real home folder (`tools/bench/search-bench.sh` on the owner's laptop)

## Milestone 3: own index
- [ ] Rust indexing daemon, incremental, idle and plugged-in only
  - [x] Store, crawler, ranking and CLI (step 1)
  - [x] Live index from file events, policy file (step 2a)
  - [x] KRunner runner and control over D-Bus, `ctl` (2b)
  - [x] Service, sandbox, power and idle, ISO (2c)
  - [x] Search filters (`ext:`, `folder:`, `in:`, file type), acronym matching, ranking
        by files opened, opt-in (2d; ideas credited in `docs/INSPIRATION.md`)
- [ ] D-Bus interface used by the launcher
- [x] Settings page for what gets indexed (Settings, File Search: folders, options, status; step 3a)

## Milestone 4: optional AI
Plan (draft, tiers to be confirmed by tests): `docs/plans/M4-ai.md`.
- [ ] Measure the tiers on real machines (the plan's test table; `tools/bench/ai-bench.py`)
- [ ] Tier detection and the AI choice at first login after install (nothing runs before it)
- [ ] Model manager (signed manifest; download, verify, swap, remove)
- [ ] Semantic search and file tagging, from the Basic tier up
- [ ] Search inside documents (their text), optional and off by default; works with AI off
      (plan, draft: `docs/plans/content-search.md`)
- [ ] Opt-in cloud mode with a visible indicator

## Milestone 5: public release
- [x] License chosen: GPL-3.0-or-later
- [ ] Matching source published with every ISO (the GPL asks for it): Debian's source packages
      in the exact versions, Fluent, vesper-search's crates and the Vesper commit, which the
      image should record (plan, draft: `docs/plans/sources.md`)
- [x] Brave Origin isn't in the ISO (its terms don't clearly allow that): it installs from
      Brave's own repository the first time the browser is opened
- [ ] Docs site, issue templates, contribution guide (project page, issue forms and
      `CONTRIBUTING.md` done; user docs to come)
- [ ] "Welcome to Vesper" app for first login and the live session: Vesper's own, after the
      design of KDE's Welcome Center (install button in the live session, network, privacy,
      look, apps, settings tour); plan in `docs/plans/welcome.md`
  - [x] The window, and the live session's pages, which open at login (steps 1 and 2)
  - [x] What the privacy page will promise: known timers and login programs only, no location
        lookup in the installer; and a screen reader (step 3a)
  - [ ] The first-login pages (steps 3b to 5)
- [ ] Signed APT repo for project packages, update path tested (plan, draft:
      `docs/plans/updates.md`; meant to land before v1, for the testers)
- [ ] Notes that link: a current Marknote, then backlinks, tags and a graph
      (`docs/plans/marknote.md`)
- [ ] Dual-boot with Debian on the same disk (Debian's signed GRUB reads `EFI/debian`
      first; see `docs/plans/M1-look-and-feel.md` item 14)
