<picture>
  <source media="(prefers-color-scheme: dark)" srcset="design/logo/vesper-dark.svg">
  <img src="design/logo/vesper-light.svg" alt="The Vesper logo: a square-root sign with a star at the end of its bar" width="96">
</picture>

# VesperOS

A fast, private, good-looking desktop built on Debian. Inside the system it is simply
called **Vesper**.

<p>
  <img src="docs/screenshots/desktop-light.png" alt="Vesper desktop in light mode" width="49%">
  <img src="docs/screenshots/desktop-dark.png" alt="Vesper desktop in dark mode" width="49%">
</p>
<p>
  <img src="docs/screenshots/launcher.png" alt="The Vesper launcher: app grid with category chips" width="49%">
  <img src="docs/screenshots/launcher-search.png" alt="The Vesper launcher showing search results" width="49%">
</p>

> **Status: early development.** The live ISO is built and booted to the desktop in CI on
> every push that changes more than docs or the website. Installing has been tested in a VM (UEFI,
> Secure Boot, encrypted, offline), not yet on real hardware. Dual-booting beside Debian
> needs its own EFI partition (see below).

## What works now

- **Debian 13 "trixie"** with **KDE Plasma 6** on Wayland, as a live image for USB or DVD (UEFI boot is tested in CI).
- **The Vesper look:** light mode by default and dark mode, five accent colors, a
  wallpaper with light and dark versions, tray and clock right on the wallpaper at the top, and
  a floating dock that marks the active app with a bar in the accent color, and the
  [Fluent](https://github.com/vinceliuice/Fluent-icon-theme) icons. Neutral is
  the default accent. The boot menu, login screen, the start of the
  desktop and the installer are themed to match;
  a login theme picked in System Settings takes precedence.
- **Settings:** a Vesper Settings window in the dock, with search and tiles for everyday
  settings (Wi-Fi, display, sound, appearance, dock, power, users, updates and more).
  Most tiles open KDE's page for it; "All settings" opens KDE System Settings. Updates has the
  switch for automatic security updates and leads to Discover. About shows the
  version, the build and the hardware, and copies them for a bug report. File Search
  shows which search the launcher uses and lets you try Vesper's own.
- **The dock:** Settings, Dock moves it to the bottom or the left and changes the size of its
  icons. Its apps stay.
- **Switching appearance:** light or dark mode (colors, icons and Vesper's wallpaper together),
  the accent color and the wallpaper on one page, Settings, Appearance. The mode also with the
  switch at the top of Settings, and mode and accent from a terminal or KRunner:
  `vesper-appearance --mode dark` (or `light`, `toggle`), `--accent sage`, `--list`.

<p>
  <img src="docs/screenshots/vesper-settings.png" alt="Vesper Settings, with the accent bar under its dock icon" width="49%">
  <img src="docs/screenshots/file-search.png" alt="Settings, File Search: Vesper's search in use, its status, folders and options" width="49%">
</p>

- **Launcher:** press Meta, the dock's first button (the Vesper logo) or the search icon
  in the top bar to search apps, settings pages and files, with a calculator and power
  actions. With no query it shows an app grid with category chips. It keeps no search history. Files are
  found by name (KDE's indexer, file names only); turn that off in Settings, File Search,
  Baloo Settings.
- **Search inside documents (in progress, off by default):** Vesper's own search can also find
  text files, Word, Excel, PowerPoint and LibreOffice documents, PDFs, EPUB books and saved web
  pages by what they say, all on this computer. In Settings, File Search, choose Vesper's search, then
  turn on "Search inside documents". It first says what is read and where the copy is kept.
  The page also lists the documents that couldn't be read, and why.

<p>
  <img src="docs/screenshots/launcher-documents.png" alt="The launcher finds Trip notes.txt by the word sunscreen in its text" width="49%">
  <img src="docs/screenshots/file-search-documents.png" alt="Settings, File Search: search inside documents is on, with its status, types and skipped folders" width="49%">
</p>

- **Apps:** Brave Origin as the only browser (downloaded from Brave and installed the first
  time you open it, with no password; that takes an internet connection), Marknote for notes,
  Dolphin (hidden files shown), Konsole, Haruna for video, Elisa for music, and Discover
  with Flathub. Links between notes, backlinks and tags are planned ([plan](docs/plans/marknote.md)).
- **Welcome (in progress):** the live session opens "Welcome to Vesper" at login: install
  Vesper or keep trying it, the network, and what works without one. The launcher opens it
  again. On an installed system it opens once, at each account's first login: light or dark
  and the accent color, LibreOffice from Flathub in one click, and a short tour; if nobody picked a time zone while installing, it says so and opens the settings for it.
- **Screen reader:** Orca with espeak-ng's voices; Meta+Alt+S turns it on and off, in the
  live session too, and at the next login it is as you left it. Its limits: Orca's own key
  commands may not work in every app (Plasma 6.3 lacks the part they need on Wayland), and
  neither the question for the disk's passphrase nor the login screen speaks. Turned on while
  Vesper is installed, it is on at the first login too.
- **Privacy:** no telemetry, a firewall that blocks incoming connections, and nothing
  listening on the network by default (both checked in CI's boot). The build fails if a
  package brings something that starts by itself (at boot, at login or on a schedule) and that
  nobody has looked at. KDE Connect stays off
  until you open it and allow it; that opens its ports to local networks only, and its
  right-click menu turns it off again. AppArmor on installed systems (Debian doesn't load
  its profiles in a live session), and disk encryption, on by default in the installer (all
  but a small `/boot` with the kernel). It asks for the passphrase at startup in the keyboard layout
  you installed with. Vesper doesn't hibernate; sleep works as usual.
- **Updates:** Debian's security updates install by themselves, once a day, while the computer is
  plugged in and not on a metered connection. All others wait for you in Discover.
  A switch in Settings, Updates, leaves the security updates to you as well. An update never
  restarts the computer: a notification says when one is needed, and you choose when.
- **Installer:** "Install Vesper" on the live desktop (Calamares). Pick your time zone in it:
  it doesn't look up where you are, and starts on the one set in the live session, or else on
  an island in the Atlantic. It suggests
  `vesper` as the computer's name, not your own name and laptop model, which networks would
  see. It doesn't overwrite other systems' boot loaders (unless you choose to format their EFI
  partition), and warns before it starts if Vesper can't share an EFI partition with a system
  already there.

Planned next: a first test release, with updates for Vesper's own parts. They don't update on an
installed system yet (Debian's, Brave's and Flathub's do), so reinstall from a new ISO for now;
the plan is in [`docs/plans/updates.md`](docs/plans/updates.md). Optional on-device AI comes after
that. To help choose its hardware tiers, `python3 tools/bench/ai-bench.py` measures local models
on a Linux machine and writes a report that stays on the machine unless you share it.
The whole way to version 1: [`docs/ROADMAP.md`](docs/ROADMAP.md).

## Try it

There is no download yet; the first public release will come with its complete source. Until
then, build the ISO yourself (Docker, Python 3 and about 15 GB of free disk; `make iso`
first builds Vesper's own packages and runs `tools/build/stage-debs.sh dist` and
`tools/build/build-id.sh`, which a direct `lb build` needs run first, too):

```sh
make iso      # build vesper-*.iso, replacing the last one (compiles the installer too; slow on Apple Silicon)
make run      # boot the newest ISO in QEMU (UEFI; slow on Apple Silicon)
make sources  # find the exact source of every program in the newest ISO (also in CI)
make test     # run the tests (also: make lint)
make test-iso # the maintainers' own: fetch and decrypt a test ISO built on GitHub
make deb      # build Vesper's own packages (vesper-search is Rust; also: make rust-check)
```

[docs/SETUP.md](docs/SETUP.md) takes you from a fresh computer to passing tests in a virtual machine.

Wi-Fi works out of the box on most laptops. Many Broadcom Wi-Fi cards up to about 2013,
including 2011 and 2012 MacBook Pros, use the `b43` driver and need firmware Vesper may not
include: connect a cable or your phone's USB tethering once and run
`sudo apt update && sudo apt install firmware-b43-installer`. Broadcom's BCM43142, BCM4352 and
BCM4360 (about 2013 to 2015) have no working driver in the kernel; they need Debian's
`broadcom-sta-dkms` from `non-free`, which Vesper doesn't enable.

## Installing beside another system

Start the USB stick in UEFI mode (not "Legacy" or "CSM") so Vesper is added to the
computer's boot menu next to the other system.

- **Windows:** first end it with **Restart** in its Start menu, not "Shut down", which only
  puts it to sleep: Windows could then destroy its files. The installer stops before it
  changes anything if it sees that. With BitLocker on it can't see it, so always use Restart.
- **Windows, Ubuntu, Mint:** use "Install alongside", or shrink the disk in Windows first
  and choose "Replace a partition" on the free space. Vesper adds its own folder to the
  shared EFI partition and leaves Windows' fallback boot loader alone. Windows keeps the
  hardware clock in local time and Vesper in UTC; to stop the clock jumping after
  switching, run this once in an administrator Command Prompt in Windows:
  `reg add "HKLM\System\CurrentControlSet\Control\TimeZoneInformation" /v RealTimeIsUniversal /t REG_DWORD /d 1 /f`.
  If Windows uses BitLocker, have the recovery key ready before installing.
- **Debian (and systems that use Debian's boot loader):** Vesper needs its own EFI
  partition, because Debian's signed GRUB always opens Debian's menu. "Install Vesper"
  warns when it finds one, and the installer refuses to share it before it changes
  anything on the disk. In the installer choose **Manual partitioning**, create a
  512 MiB FAT32 partition with mount point `/boot/efi` and the `boot` flag, and leave the
  existing EFI partition unmounted and unformatted. If you encrypt Vesper's partition, also
  create an unencrypted 2 GiB ext4 partition with mount point `/boot`.
- Pick which system to start from the computer's boot menu (often F12, F11 or Esc).
- A few computers ignore that menu's entries and only start the fallback files on an EFI
  partition. If those belong to the other system, Vesper leaves them alone and can't start
  there; giving Vesper its own EFI partition, as described for Debian, avoids this.

<p>
  <img src="docs/screenshots/install-dualboot-warning.png" alt="Install Vesper warns that an EFI partition has a Debian boot loader" width="40%">
  <img src="docs/screenshots/install-own-efi-partition.png" alt="Manual partitioning: a new 512 MiB EFI partition for Vesper, Debian's left unmounted" width="58%">
</p>

## Layout

| Path | What it is |
|---|---|
| `auto/config` | live-build settings |
| `config/` | Package lists, build hooks, and files copied into the image |
| `src/vesper-search/` | Vesper's own file-name index, in Rust: a daemon that keeps it current (full rescans only on AC power while you are away) and answers the launcher (a KRunner runner; results keep their identity when a file is saved over, so the launcher learns what you open) and `vesper-search ctl` over D-Bus; searches take filters (`ext:pdf`, `type:image`, `file:`, `folder:`, `in:Projects`) and initials (`ir` finds `invoice-report.pdf`); files you open from search can rank higher, off unless you turn it on (`vesper-search ctl opens on`; `forget-opens` clears them). It can also read text, office documents, PDFs, EPUB books and web pages in the background, off unless you turn it on (in Settings, or `vesper-search ctl content on`; `content off` deletes what it kept): the launcher (with this search switched on, below) and `vesper-search query` then find them by what they say too (Milestone 3, in progress: in the ISO as a sandboxed user service; the launcher uses Baloo by default, and Settings, File Search or `vesper-file-search vesper` switches to it for a trial and starts the service) |
| `src/vesper-icons-fluent/` | How the [Fluent](https://github.com/vinceliuice/Fluent-icon-theme) icons become a package: upstream's release, pinned in `tools/build/fetch-fluent.sh`, with Vesper's changes |
| `src/calamares/` | The installer, [Calamares](https://calamares.io): Debian's package with a few changes of ours to the page where the disk is divided (`debian/patches`) |
| `src/vesper-theme/` | The look as a package: global themes, color schemes, the Plasma theme, wallpapers, the login screen and the start screen, mostly made by `make gen` |
| `src/vesper-launcher/` | The launcher and the top bar's search button as a package |
| `src/vesper-settings/` | Vesper Settings, `vesper-appearance` and `vesper-about` as a package |
| `src/vesper-welcome/` | Welcome to Vesper, the window that opens in the live session and at the first login, as a package |
| `src/vesper-kdeconnect/` | What keeps KDE Connect off until its user allows it, as a package |
| `src/vesper-browser/` | What installs Brave Origin the first time you open it, as a package |
| `src/vesper-updates/` | Debian's security updates install by themselves: a package with the settings, the command that turns it off and on, and the notice when a restart is needed |
| `src/vesper-defaults/` | Vesper's default settings as a package: the look, the fonts, the default browser, file search by name, and updates that keep a changed settings file without asking |
| `src/vesper-desktop/` | The package that brings in all the others and the desktop, so that a new part of Vesper reaches installed systems with an update, once there is a repository to update from |
| `src/vesper-startup/` | What helps an installed system start, as a package: drivers and keyboards for the first moments, and the boot loader's spare copy |
| `src/vesper-branding/` | Vesper's name and logo as a package: os-release, the logo icon and a boot menu setting |
| [`default-wallpapers/`](default-wallpapers/README.md) | Put `light.jpg` and `dark.jpg` here and they become the default backgrounds; other pictures become extra choices |
| `design/tokens.json` | Colors, radii and sizes; `make gen` turns them into themes, wallpaper and artwork |
| `tools/` | `build/` makes the packages and the ISO, `gen/` the colors and pictures, `repo/` makes the update repository, `vm/` starts an ISO or a Debian virtual machine for the tests, `bench/` measures |
| `tests/` | `shell/` runs with `make test`, `qml/` has the window tests, `packages/` and `boot/` run in CI, `fixtures/` is test data |
| `docs/` | Design, roadmap, plans and measurements |
| `site/` | The project website, https://kayyleb.github.io/VesperOS/: static pages with no trackers, published from `main` by GitHub Pages (preview: `python3 -m http.server -d site`) |

## License

Vesper's own code and artwork are free software under the GNU General Public License,
version 3 or (at your option) any later version (`GPL-3.0-or-later`); the full text is in
[LICENSE](LICENSE). It comes with no warranty.

- Debian, KDE Plasma, the Fluent icons and everything else in the image keep their own
  licenses. Brave isn't in the image; its icon is redrawn here, and the lion is Brave's
  trademark. The boot menu files in `config/bootloaders/` start from live-build's
  templates, also GPL-3.0-or-later.
- The license covers the code and artwork, not the right to use the Vesper name or logo as
  the brand of another product.
- Contributions are donations: they give no ownership of Vesper, and the project may also
  use them in paid or closed-source versions. You keep the copyright to your own work. See
  the [contribution terms](CONTRIBUTING.md#contribution-terms).
