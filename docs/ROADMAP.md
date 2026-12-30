# Roadmap

What works today is in the [README](../README.md), how it fits together in
[ARCHITECTURE.md](ARCHITECTURE.md). Nearly everything that is still to do is an
[issue on GitHub](https://github.com/Kayyleb/VesperOS/issues), in one of the groups and one of the
steps below. GitHub calls the steps *milestones*, and shows how far each one is.

## Steps

1. **[First test release](https://github.com/Kayyleb/VesperOS/milestone/1):** what has to work before testers
   get an image. Installed systems get updates for Vesper's own parts, Welcome greets each new
   user, the complete source code is beside the image, and it was tried on real laptops.
2. **[Version 1](https://github.com/Kayyleb/VesperOS/milestone/2):** the base, with all of Vesper's core
   features: its own search, Settings pages, linked notes, optional AI, and an installation that
   anybody gets through.
3. **[Later](https://github.com/Kayyleb/VesperOS/milestone/3):** good ideas that version 1 doesn't wait for.

There are no dates. A step is done when its issues are.

## Groups

| Group | Works | Still to do | Plans |
|---|---|---|---|
| [Search](https://github.com/Kayyleb/VesperOS/issues/101) | Launcher for apps, settings and files. Vesper's own search, by name and by what documents say, off by default | Making it the default | [launcher](plans/M2-launcher.md), [search](plans/M3-search-daemon.md), [documents](plans/content-search.md) |
| [Welcome and first login](https://github.com/Kayyleb/VesperOS/issues/102) | The window, and its pages in the live session | The pages for each new user after installing | [welcome](plans/welcome.md) |
| [Settings and look](https://github.com/Kayyleb/VesperOS/issues/103) | Light and dark, five accents, wallpaper, dock, top bar, icons; Settings as tiles | Pages of our own for appearance, dock and about | [look](plans/M1-look-and-feel.md), [settings](plans/settings-and-accent.md) |
| [Installing and starting up](https://github.com/Kayyleb/VesperOS/issues/104) | Installing with encryption, on an empty disk and beside another system, tested in a virtual machine | Real laptops, beside Windows with BitLocker, a passphrase screen of our own | [other systems](plans/dual-boot.md), [passphrase](plans/disk-unlock.md), [speed](plans/speed.md) |
| [Packages and updates](https://github.com/Kayyleb/VesperOS/issues/105) | Seven of Vesper's parts are packages, each installed and updated in a test | The rest as packages, the signed repository, tested updates | [updates](plans/updates.md) |
| [First public release](https://github.com/Kayyleb/VesperOS/issues/106) | The website, the license, and a list of the exact source of everything in an image | A download, with its source code | [sources](plans/sources.md) |
| [Apps and notes](https://github.com/Kayyleb/VesperOS/issues/107) | Marknote, Brave Origin, KDE's apps, Flathub | Links between notes, also shown from the other side (backlinks), tags and a map | [notes](plans/marknote.md) |
| [Optional AI](https://github.com/Kayyleb/VesperOS/issues/108) | Nothing yet. `vesper-ai-tier` only guesses what a computer could run | The choice at first login, models that run on the computer, search by meaning | [AI](plans/M4-ai.md) |
| [Accessibility and languages](https://github.com/Kayyleb/VesperOS/issues/109) | A screen reader with a shortcut, in the live session too | The login screen, all of the launcher by keyboard, translations | |
| [Contributing and project care](https://github.com/Kayyleb/VesperOS/issues/96) | [Contribution guide](../CONTRIBUTING.md), templates, tests on every push that changes more than docs or the website | A guide for setting up a computer | |

## The milestones in the plans

The plans and older pull requests have milestone numbers of their own, from before the groups. They
have nothing to do with GitHub's:

| Milestone | Was about | Today |
|---|---|---|
| 0 | First boot | Done, also on one real laptop as a live system (Lenovo, Ryzen 6000) |
| 1 | Look and feel | Done; what is left is in "Settings and look" |
| 2 | Launcher | Done, except [measuring it on a real home folder](https://github.com/Kayyleb/VesperOS/issues/122) |
| 3 | Vesper's own search | Built; [not the default yet](https://github.com/Kayyleb/VesperOS/issues/124) |
| 4 | Optional AI, and search inside documents | The search is built: off by default, and works without AI. The AI isn't started, but for a script that measures models |
| 5 | Public release | Now the groups "First public release", "Packages and updates", "Welcome and first login", "Apps and notes" and, for Debian on the same disk, "Installing and starting up" |
