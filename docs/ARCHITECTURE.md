# Architecture

How Vesper is put together today, and what is still an idea. The details are in the plans
([`plans/`](plans)); what comes next is in the [roadmap](ROADMAP.md).

## The parts

| Part | Today | Not yet |
|---|---|---|
| Base | Debian 13 "trixie", with its security updates. Backports is there to use; nothing in the image comes from it | |
| Desktop | KDE Plasma 6 on Wayland, with Vesper's themes, dock, top bar and launcher | |
| Vesper's own parts | Debian packages, built from `src/`. A few files are still copied into the image | The rest as packages, and a signed repository, so that installed systems get updates ([plan](plans/updates.md)) |
| Image | live-build in a Debian container. GitHub builds, starts and photographs it on every push that changes more than docs | A public download |
| Installer | Calamares, with one fix of ours. ext4, disk encryption on by default, beside other systems | Tests on real computers |
| Search | KDE's Baloo, by file name. Vesper's own search, by name and by what documents say, can be turned on in Settings | Vesper's own as the default ([plan](plans/M3-search-daemon.md)) |
| Settings | A window of tiles that open KDE's pages; File Search is Vesper's own page | More pages of our own |
| Apps | From Debian (apt) and Flathub (Flatpak), both in Discover. Brave comes from its own repository when it is first opened | |
| AI | None. `vesper-ai-tier` only guesses what a computer could run | A choice, off until somebody turns it on ([plan](plans/M4-ai.md)) |
| Going back after an update | An older kernel in the boot menu | Snapshots: Snapper is in the image, but can't use the ext4 disk ([#175](https://github.com/Kayyleb/VesperOS/issues/175)) |

## From source to desktop

1. **Packages.** `tools/build/stage-debs.sh` builds what is in `src/` in a clean Debian container.
   `make gen` has made the color schemes, themes and pictures before, from `design/tokens.json`.
2. **Image.** live-build (`auto/config`) installs Debian's packages (`config/package-lists/`) and ours,
   copies `config/includes.chroot/` over them, and runs the scripts in `config/hooks/live/`. Those check as
   much as they change: the build stops when a package brings something that starts by itself
   and that nobody has looked at.
3. **Tests.** `tests/boot/` starts the image in a virtual machine, uses the desktop and takes pictures.
   Changes to the installer or the startup also install it and start it from the disk.

## Search

`vesper-search` is one program in Rust with several jobs, each with only the rights it needs:

- **The service** runs for each user, keeps the index in SQLite and answers the launcher over D-Bus.
  It has no network, and never works out what is in a document itself.
- **The reader** gets documents from the service already opened, and hands back their text. It has no
  network and no way to open other files, and is replaced after 64 documents at most. PDFs have
  one of their own. It only runs when search inside documents is on.
- **The settings** are one text file, `~/.config/vesper/search.conf`, which Settings changes.

Which documents are never read, and how the text is kept and deleted, is in
[the plan for documents](plans/content-search.md).

## Rules

- **Everything works without AI.** Nothing is downloaded, loaded or sent before somebody chooses it.
- **No telemetry, and nothing listens on the network** until somebody allows it.
- **Settings are defaults, not locks.** They sit where the user's own choice comes first, and an
  update never overwrites that.
- **The look comes from one file,** `design/tokens.json`: one neutral scale, mirrored between light
  and dark, with the accent as a choice. See [`DESIGN.md`](DESIGN.md).
- **Old computers count.** Little runs in the background, and speed is measured before it is tuned
  ([`plans/speed.md`](plans/speed.md)).
