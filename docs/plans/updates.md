# Updates: packages, the Vesper repository, and the update path

Draft v3, 2026-12-17: v1 critiqued by Opus, v2 by Codex. For Milestone 5 ("Signed APT
repo for project packages, update path tested"), but meant to land before v1, so the
testers get real updates and the path is tested on real machines.

## The problem

An installed Vesper updates Debian's packages (apt, Discover), Brave (Brave's apt repo)
and Flatpak apps (Flathub). Vesper's own parts don't: apart from `vesper-search`, they
are copied into the image when it is built (`config/includes.chroot`) or made there by
the build hooks (`config/hooks/live`), and the packages the image needs are listed in
`config/package-lists`, which only new installs see:

- The look: color schemes, global themes (with the dock and top bar layout), the Plasma
  theme, wallpapers, the Fluent icons (fetched and pinned at build time).
- Branding: os-release (`LOGO=vesper`, diverted), the logo icon, the login screen's
  background and font, GRUB's menu settings (`/etc/default/grub.d/vesper.cfg`).
- The launcher and the top bar's search button (plasmoids), Vesper Settings and
  `vesper-settings`, `vesper-appearance`, `vesper-file-search`, `vesper-ai-tier` (the last
  in `/usr/local/bin`).
- Defaults in `/etc/xdg` (`kdeglobals`, `plasmarc`, `baloofilerc`, `mimeapps.list`, ...)
  and privacy settings (ufw enabled and denying incoming, AppArmor).
- Third-party sources: Brave's repo, the Flathub remote.
- The packages all of this needs (Inter, the QML modules, the KDE settings pages behind
  Settings' tiles, Discover, flatpak, ufw...).
- Live-session and installer files: Calamares branding and modules, `vesper-install`,
  live-config, the USB stick's boot menu and splash (`config/bootloaders`). These matter
  only on the USB stick; installed systems have no boot splash.

A fix to any of these reaches only new installs. Until this plan is done, testers
reinstall from a new ISO to get one (said in the README).

## Where updates start

Installs from today's ISOs are never updated in place: they have no Vesper source or key,
and their files aren't owned by packages, so moving them to packages would need a
one-off migration tool that checks every file. Not worth it for a few testers. Instead:

- The **first supported ISO** is the first one built from packages and pointing at the
  repository, named by its release number and signed checksum. Testers back up their
  home folder and reinstall from it once; from then on they update.
- Intermediate ISOs (partly packaged, built while step 2 of the order of work runs) are
  never published to the repository's channels.
- That first ISO is the oldest upgrade-test fixture, kept for as long as it is supported.
- Its build must not leave the old image-made state behind: no local os-release divert
  from the `0200-branding` hook, nothing in `/usr/local/bin`.

## The plan

### 1. Vesper's parts become packages

Built from this repo (no separate repos), each reproducible and with the network off, from a
`debian/` folder with `dpkg-buildpackage`, so it comes with a source package to publish
beside it (the GPL asks for it; `docs/plans/sources.md`). `vesper-search` is the first and the
pattern for the rest ("How a package is made", below):

| Package | Holds | Depends on (examples) |
|---|---|---|
| `vesper-search` | The daemon (already a package) and `vesper-file-search`, which switches the launcher between it and Baloo. Removing the package while its search is in use leaves no file search (#244) | as now |
| `vesper-theme` | Color schemes, global themes, Plasma theme, wallpapers (rendered at build, with the pictures of `default-wallpapers/`), a `vesper` SDDM theme | `breeze`, `fonts-inter`, `sddm-theme-breeze`, `vesper-icons-fluent` |
| `vesper-icons-fluent` | The pinned Fluent release, versioned by that pin only, so a theme release doesn't change it; the pinned archive is the `.orig` of its source package (GPL-3.0) | `kf6-breeze-icon-theme` (inherited; trixie's `breeze-icon-theme` is an empty package) |
| `vesper-branding` | Logo icon, the os-release divert and `LOGO=`, GRUB settings | `hicolor-icon-theme` (`base-files` is on every system, so Debian's rules leave it out) |
| `vesper-launcher` | The launcher and search-button plasmoids | `plasma-workspace`, the QML modules it imports, `baloo6` (the file index), `vesper-branding` (its icon) |
| `vesper-settings` | Vesper Settings, `vesper-settings`, `vesper-appearance`, `vesper-about` | `plasma-desktop` and `systemsettings` (most KDE settings pages its tiles open), `vesper-theme` (the color schemes). Only recommended: what costs a single tile when it is removed (`bluedevil`, `kscreen`, `plasma-discover`, `plasma-nm`, `plasma-pa`, `powerdevil`, `vesper-search`); Settings leaves that tile out. `vesper-updates` too, without which Updates is Discover. Also `kinfocenter` and `pciutils`, for a button and a line of the About page |
| `vesper-welcome` | Welcome to Vesper, with its icon and its copies of the logo, and `raise-window`, which the browser's first window uses too | `plasma-nm`, `vesper-settings`, the QML modules it imports. Its login entry is a conffile: programs that start at login are only read from `/etc` |
| `vesper-defaults` | The defaults in `/etc/xdg` (look, fonts, default apps, file search by name), no hibernation, when Discover first looks for updates, and that updates keep edited settings files without asking. Later Vesper's apt source and preferences | `vesper-theme`, `fonts-noto-mono`; later `vesper-archive-keyring` |
| `vesper-updates` | Debian's security updates install by themselves (#172): what, when, and `vesper-security-updates`, which turns it off and on. Finishes an update that was cut off, and keeps the boot menu from starting a kernel without its startup file (#171) | `unattended-upgrades`; `powermgmt-base` and `python3-gi`, with which it sees a battery and a metered connection |
| `vesper-ai` | `vesper-ai-tier` now; the model manager later (M4) | |
| `vesper-desktop` | Nothing itself. Depends on all of the above and the desktop's core packages; Recommends the apps (Marknote, Kate...), but not Brave, which must stay out of the image. Carries the product release number | |
| `vesper-archive-keyring` | The repository's public signing keys, so a key can be added or rotated by an update | |

Every package declares the packages it really needs (`Depends`), so a new requirement
reaches installed machines with the update. `config/package-lists` shrinks to what only
the live session and the installer need, so `make check-packages` grows to resolve the
built `vesper-desktop` against trixie plus the staged Vesper packages (today it reads only
the lists). The image installs `vesper-desktop` as the one manually installed package,
the rest marked automatic, checked on the installed disk with `apt-mark` and a simulated
`autoremove`. Removing `vesper-desktop` then makes `apt autoremove` offer to remove the
desktop it pulled in, as with Debian's task packages; documented.

Versions: each package has its own version, raised whenever its bytes change (Fluent
keeps its pin's version across Vesper releases; `vesper-search` gets a packaging revision
separate from `Cargo.toml`). Debian revisions end in `+deb13` (later `+deb14`, which sorts
higher); pre-releases use `~rc1`. The release number ("Vesper 0.4") lives in
`vesper-desktop` and a release manifest listing every package and version. Publishing
different bytes under an existing package, version and architecture is refused.

**How a package is made** (`src/PACKAGE/debian`, `tools/build/build-deb.sh`, `make deb`, which
builds every package with a `debian/` folder; the examples are `vesper-search`'s):

- **Format `3.0 (quilt)`:** an `.orig` archive with the program, a second one
  (`.orig-vendor`) with the 38 crates, and a small `debian.tar.xz` with the packaging.
  `3.0 (native)` would be one archive, but it allows no revision (`-1+deb13`) and would
  repeat the 12 MB of crates for every change to the packaging.
- **Versions** are Cargo's plus a revision: `0.1.0-1+deb13`, which apt sorts above the
  images' earlier `0.1.0`. New code raises the version in `Cargo.toml`, `Cargo.lock` and
  `debian/changelog`; a change only in `debian/` raises the revision. Cargo's pre-release
  `0.2.0-rc1` is `0.2.0~rc1` here, which apt sorts before `0.2.0`.
- **A published version's `.orig` archives are reused, never made again.** The repository
  refuses other bytes under the same name, and a newer `tar` or `xz` could give some. For
  a new revision, `make deb ORIG_DIR=<folder>` takes both archives from the published source
  package: their hashes must be the ones in its `.dsc`, and they must hold what the
  checkout does, or the build stops and asks for a new version.
- **Raising the version is checked three times.** On every push CI compares the branch with
  where it left `main` (`tools/build/deb-version.sh`; on `main`, with what it was before the push):
  changed code needs a higher version, changed packaging a higher revision, in Debian's order,
  one per pull request (only a warning until the first package is published). `ORIG_DIR` catches it when building.
  Publishing refuses different bytes under an existing version (step 4 of the order of
  work, not built yet); only that also sees a change that comes from the tools, such as a
  newer compiler.
- **Fluent's version** is its release's date (`2026.07.27-1+deb13`), from the pin in
  `tools/build/fetch-fluent.sh`: commit and SHA-256. A new pin needs a new version, a change to
  Vesper's patches or its extra icon a new revision.
- **`calamares`** is not ours: Debian's package with one patch (`src/calamares/debian/patches`). The
  installer removes it from installed systems, so it never goes into the update repository. Its
  version is Debian's with `+deb13`: above that one, below Debian's next, which
  `tests/packages/calamares.sh` and the source check notice. Then: Debian's new
  `debian/` folder, our patch on it, the new pin in `tools/build/fetch-calamares.sh`. Drop the
  package once Debian's has the fix.
- **`vesper-theme`'s source** also holds `design/tokens.json`, the generators and
  `default-wallpapers/`, which its files are made from; the build checks that they agree. So
  a new color or picture needs a new version of it (`sh tools/build/new-version.sh vesper-theme
  "What changed"` writes the entry).
- **A newer Breeze** could need a file that the `vesper` login theme doesn't link to. There is
  no upper version limit on `sddm-theme-breeze` for that: apt would then hold Plasma back, or
  remove `vesper-theme` and with it the whole look. Without the file, SDDM falls back
  to its plain built-in login screen (tried with the real greeter). Trixie keeps Plasma 6.3, and
  `tests/packages/vesper-theme.sh`, which compares the theme with Breeze's real files, fails
  before a rebuild for a newer Plasma (backports, Debian 14) is published.
- **Folders and links:** dpkg never turns a folder into a link, or a link into a folder, when
  it upgrades a package; it leaves what is there. Fluent is mostly links, so compare a new
  release's with the old one's. A change needs `debian/maintscript` (`dir_to_symlink`,
  `symlink_to_dir`). Before any package's second version is published, run
  `tests/packages/upgrade.sh NEW.deb OLD.deb` with the published one: it upgrades and compares
  every file, folder and link. Until then CI runs it with the new package under an older
  number, which tries the installation scripts.
- **What goes in:** only plain files that git tracks; an unknown file or a symbolic link in
  the folder stops the build, so a private file is never published. The crates are downloaded for every build and
  checked against `Cargo.lock`.
- **Dates come from the changelog**, not the clock or the commit, and the build folder's
  path is kept out of the program, so the same source gives the same bytes anywhere. CI
  unpacks the finished source package, builds it again with the network off and compares.
  A new entry needs a later date than the last one, even on the same day
  (`tests/shell/packages_test.sh`): Qt keeps compiled copies of QML files in the user's cache and
  goes on using the old one while the file's date is the same (tried on trixie).
- **Licenses:** `debian/copyright` lists every crate, and other people's code inside crates,
  with their notices as they wrote them. `make deb-copyright` writes it after `Cargo.lock`
  changes, and the build fails if it is out of date. An unknown license, a crate that names
  nobody or a file that says something else than its entry stops it, for a person to look
  at.
- **The Rust standard library** is inside the program too. `Static-Built-Using` names the
  Debian source it comes from, in the exact version (`rustc (= 1.85.1+dfsg1-1+deb13u1)`):
  `debian/rules` asks dpkg which package the library in use belongs to, and CI compares it
  with the build's `.buildinfo`.
- **Debug symbols** go into a package of their own, `vesper-search-dbgsym`, which nobody
  installs unless they look into a crash. The repository publishes it too.
- **Few overrides:** debhelper does the rest. The one that matters: its scripts for user
  services are left out, because they would turn the service on for everyone.
- **lintian** runs on every build, and an error fails it. No overrides so far.
- **Into the image:** `tools/build/stage-debs.sh` takes exactly the version each changelog names.
  The package build fails if `config/includes.chroot` has a file the package owns, also behind
  a link to a folder, and the 0970 hook fails the image if a package's files, folders or links
  aren't the ones in its `.deb`, or if `/usr/local/bin` has a command of the same name, which
  would win.
- **In CI** each package has a job that builds it, builds it again from its source, and tries
  it in a clean trixie (`tests/packages/PACKAGE.sh`); the ISO takes those files.

Rules:
- Programs move from `/usr/local/bin` to `/usr/bin` or `/usr/lib/vesper` (packages never
  own `/usr/local`).
- Files go under `/usr` wherever the program reads them from there. `/etc` only for what
  must be there, declared as conffiles (debhelper does that; so far GRUB's setting, Welcome's login entry and
  the defaults in `/etc/xdg`).
- **No file another package owns, and no editing other packages' files.** One exception:
  `/etc/xdg/kcm-about-distrorc` is also in Debian's `desktop-base`, which GNOME brings along;
  `vesper-defaults` declares `Replaces`, so dpkg keeps Vesper's in either order.
  - Brave: the image keeps bootstrapping Brave's source and key, as the `0250` hook does
    now, because apt needs both before it can resolve `brave-origin`. On the installed
    disk the key ends up owned by `brave-keyring` once the browser's first use installs it.
  - ufw: Debian's ufw already denies incoming; Vesper only enables it, by preseeding
    ufw's debconf question in the image before ufw is configured. A package's `postinst`
    would be too late for that.
  - The login screen: a `vesper` SDDM theme that inherits Breeze (Breeze's background
    is read from its own theme folder, which Vesper must not write to; SDDM has no
    inheritance, so the theme is links to Breeze's files and a `theme.conf` of its own),
    selected in `/usr/lib/sddm/sddm.conf.d/` so the login-screen settings page overrides it (done in
    PR #28 for today's settings). Tested with the real greeter: Vesper's background shows,
    and a theme the user picks wins.
  - GRUB (done): only `/etc/default/grub.d/vesper.cfg`, then `update-grub` in `postinst` when
    `/boot/grub/grub.cfg` exists, and again on purge. Never `GRUB_DISTRIBUTOR`: the
    installer sets it, and grub's postinst picks the EFI folder from it.
- **Another package's login entry** (`/etc/xdg/autostart`, a conffile) is never edited: with a
  changed one, that package's next change of it stops the update with a question. systemd makes a
  unit from each entry, so a drop-in beside it (`/usr/lib/systemd/user/app-NAME@autostart.service.d/`)
  changes what runs (done for Discover's notifier; tried on trixie). It also counts for a
  person's own entry of that name in `~/.config/autostart`: hiding it works, another command there
  needs a drop-in too. The names decide the order, so ours start with a low number (`10-`): then
  `override.conf`, which `systemctl --user edit` makes, comes after them and wins.
- **`/etc/skel` stays the image's:** what is there reaches new users only, never by an update, and
  Debian's rules keep packages out of it. It holds one file, for Dolphin to show hidden files.
- **State stays state:** ufw switched on, AppArmor's service, the masked firmware timer and the
  Flathub remote are set once in the image and are then the system's own, so no package holds them.
- os-release (done): diverted by the package: `dpkg-divert --package vesper-branding
  --no-rename --divert /usr/lib/os-release.debian --add /usr/lib/os-release` in `preinst`,
  kept on upgrade, removed in `postrm` on remove and on a failed first install
  (`abort-install`). Debian's file is copied aside, not renamed: dpkg warns against a rename
  for an essential package, and so there is an os-release at every moment.
  `/etc/os-release` (base-files' symlink) is left alone.
  - **`BUILD_ID`** names the image, not the package. So the package holds os-release without
    it (`/usr/share/vesper/os-release`), and `/usr/lib/vesper/write-os-release` writes the
    real file: that text plus the ID from `/usr/share/vesper/image.json`, which the image
    wrote and no package owns. `postinst` runs it, and the `0200` hook once in the image.
  - Tested on a booted system: the update of `base-files` from 13.8+deb13u7 to u8 leaves
    Vesper's file alone, an update of `vesper-branding` keeps `BUILD_ID`, and purging it
    restores the newest Debian file.
- No network in a maintainer script.
- What a hook does at build time moves into the package build (rendering, fetching) or
  its maintainer scripts. Scripts must be idempotent and work with no running init system
  (they run in the image chroot too). First-install policy stays in the image or
  installer: Brave's bootstrap, removing other browsers, the default-browser
  alternative, ufw's preseed. Routine package upgrades never purge packages, run
  `autoremove` or change the hostname.
- The live-session and installer files stay in the image. The installed disk is checked
  for leftovers (Calamares branding, the installer icon), which are removed at install.

The image installs `vesper-desktop` from the packages built in the same CI run, and the
hooks shrink to checks. Ownership is checked at each stage: package payloads against
`config/includes.chroot` before the build (includes are copied after packages and would
silently win), and owners and contents on the installed disk after an install (`dpkg -S`
misses files that maintainer scripts create).

### 2. The Vesper repository

- An APT repository with two distributions: **`trixie-testing`** (every release, for the
  owner and testers) and **`trixie`** (a release that has been on testing for a week or
  more without problems; everyone from v1). `Origin: Vesper`, `Label: Vesper`, so apt
  pinning and unattended-upgrades can tell it from Debian. Debian 14 later gets
  `forky-testing` and `forky`. A tester moving from testing to stable waits on the
  packages they have until stable catches up; switching sources never downgrades.
- **Package names are limited.** `signed-by` limits who can sign for the source, not
  which packages it may supply: a higher-versioned `libfoo` in Vesper's archive would win
  over Debian's. So publishing refuses any package not on an allowlist (`vesper-*`), and
  `vesper-defaults` ships apt preferences that give the Vesper origin priority only for
  `vesper-*`. Tested with `apt-cache policy` and a deliberately colliding name.
- **Signing.** An Ed25519 OpenPGP signing subkey with an expiry signs `InRelease`; an
  offline primary key makes and revokes subkeys. Installs trust what
  `vesper-archive-keyring` holds (in `/usr/share/keyrings`, readable by `_apt`), seeded
  by the ISO, and the source file names it with `signed-by`.
  - Rotation: the new public subkey ships in the keyring package and on new ISOs at least
    three months before the old one expires. A machine offline longer than that (the
    supported offline interval) recovers by installing the keyring `.deb` by hand from
    the project site, checking its fingerprint against the website and the README; or by
    reinstalling. Both tested, from the oldest supported ISO and from a machine that
    skipped the keyring update.
  - `Valid-Until` (about 21 days), so a mirror or attacker can't serve old metadata
    forever. It lives inside the signed `Release` contents, so the weekly job regenerates
    `Release` (new `Date` and `Valid-Until`) for every suite, signs it, publishes it,
    then runs an authenticated `apt-get update` against the public address. A separate
    check alerts the owner a week before expiry, so a disabled schedule (GitHub disables
    them after 60 days without activity) is caught without a release.
  - Building and signing are separate jobs. The build runs unprivileged. The signing job
    runs in a protected GitHub environment holding only the exported signing subkey
    (`--export-secret-subkeys`), allowed for `v*` tags (deployment policy, plus a tag
    ruleset so only the owner makes them) and for the refresh workflow on the default
    branch (scheduled runs only run there). No third-party actions except ones pinned by
    commit hash; never `pull_request_target`.
- **Publishing.** A release builds an immutable candidate: the packages plus a manifest
  binding them to the commit and to the passing test run of those exact bytes. Only a
  candidate whose tests passed goes to `trixie-testing`; promotion to `trixie` copies that
  same manifest's files. Publishing, promotion and the weekly refresh run one at a time
  (a shared concurrency group). Each publish uploads pool files and indexes first and
  switches the signed `InRelease` last; indexes are also served by hash
  (`Acquire-By-Hash`). Source packages are published with their packages (`deb-src`); a
  package without its source is refused. Pruning keeps every file that either channel, or
  any metadata still within its `Valid-Until`, refers to, and a source for three years
  after its package is gone (`docs/plans/sources.md`).
- The AI model manifest (M4) could ship as a `.deb` from this repository instead of a
  separately signed file: apt's check then covers it, and the key has one use. To decide
  in M4.
- **Hosting.** Static files behind a project domain, so the address never changes.
  GitHub Pages works for the repository to start (1 GB per site, about 100 GB a month).
  The ISOs need somewhere else: today's is 2.5 GB, over GitHub's 2 GiB limit per release
  file. The domain and key are fixed before any package that embeds them is built, and
  before the first supported ISO.
- **The source file.** deb822 `/etc/apt/sources.list.d/vesper.sources` with `signed-by`.
  `vesper-defaults` writes it on first install only (not as a conffile): if an admin
  edits or deletes it, upgrades leave it so; purge removes it. `vesper-channel
  testing|stable` switches it. Tested with an edited and a deleted file.

### 3. Updates keep the user's choices

- Vesper's defaults are system-wide (`/usr/share`, `/etc/xdg`). A user's changes live in
  their home folder (`~/.config`) and always win, so a new default never undoes a choice.
- Conffiles: dpkg asks before replacing an edited one, which a desktop user must never
  see. So Vesper's conffiles are ones nobody needs to edit, or drop-ins (`*.d/`) where
  the user adds their own file beside Vesper's. The upgrade test fails on any prompt
  (for `vesper-defaults` itself, which has the setting below, on a file that isn't the package's).
  For all others, Debian's too, `vesper-defaults` sets apt to keep the edited file and put the new
  one beside it as `.dpkg-dist` (#250; the setting's file says how to find them and how to be
  asked after all). Tried on Debian 13 with a file changed on both sides, before and with it: `apt` in a terminal asked, and without
  an answer stopped with the package half installed; `unattended-upgrade` left the package out and
  said so only in its log; PackageKit, and so Discover, kept the edited file by itself. With it, all
  three go through. `dpkg -i` by hand still asks. So does `ucf` in a terminal, which looks after a
  few files instead of dpkg, `/etc/default/grub` among them; without a terminal it keeps the file
  too (`.ucf-dist`). Tried as well. The price: a program whose new version can't read the old file
  is updated all the same and may not start, where an automatic update would have left it out.
- Some defaults are copied into the user's config when applied (a color scheme's colors
  into `~/.config/kdeglobals`, a global theme's settings), and the dock and top bar are
  made once per user at first login. Fixes that must reach existing users come as
  **migrations**: kconf_update scripts (`/usr/share/kconf_update/vesper-*.upd`) and Plasma
  update scripts (`.../org.kde.plasma.desktop/contents/updates/vesper-*.js`), each run
  once per user and named by a permanent id. A migration changes a value only when it
  still equals a known old Vesper default (for example the exact old dock launcher list),
  and leaves anything else alone: an item missing from the dock may be one the user
  removed. Tested on an untouched profile, a customized one and a fresh one, at a second
  login and after skipping a release.
- Removing a Vesper package leaves the user's files alone. Purging removes only what the
  package made system-wide (the divert, its sources).
- `popularity-contest` stays out of the image; packages don't conflict with it, so a user
  who installs it keeps it.

### 4. What the user sees

- Updates come through Discover (Discover reads apt through PackageKit), or
  `sudo apt update && sudo apt full-upgrade`.
- Discover's offline updates (installed at the next restart) are turned on
  (`/etc/xdg/discoverrc`, `[Software] UseOfflineUpdates=true`; off upstream), so a desktop
  isn't changed under a running session. Tested on Debian's PackageKit before relying on it.
- With `apt` in a terminal the session goes on running, so an update must not break it.
  Tried in a Plasma session on trixie:
  - The launcher: one that was opened before stays the old one until the next login; one
    that wasn't is the new one at its first use, opened by the old button. So what those two
    files pass each other doesn't change (`tests/shell/launcher_test.sh`).
  - Settings: an open window stays the old one, the next one is new.
- Security updates (#172, decided 2026-12-21): Debian's install by themselves, through Debian's
  `unattended-upgrades`, everything else waits in Discover. Settled:
  - only `trixie-security`. Debian's own setting has the point releases too, and one of these
    changes hundreds of packages at once. A security update that needs a new package from a point
    release waits until the user installs that;
  - about 10 minutes after the start and then every four hours, at most once a day, plugged in only,
    online and not on a metered connection (`updates-can-run`; apt itself looks on a metered one too,
    and counts a day without a network as done). A network whose login page isn't filled in yet can
    still cost a day. Debian's timers wait up to 12 hours at random and start again at every
    boot, so a computer that is on for two hours in the evening would often miss them;
  - looking for updates comes right before, from the same sources as Discover's (Debian, Brave);
  - not in the live session;
  - a change to the times themselves counts from the next start on: dpkg doesn't tell systemd;
  - a shutdown waits for the package that is just being installed, not for all of them;
  - on or off is Debian's own setting (`20auto-upgrades`), so `dpkg-reconfigure
    unattended-upgrades` and other programs see the same. `vesper-security-updates on|off` changes
    it after an administrator's password, and so does the switch in Settings, Updates;
  - it removes old kernels that are no longer needed, and what an update itself made unnecessary
    (unattended-upgrades' own setting), nothing else;
  - it never restarts the computer. `/run/reboot-required` says that an update counts from the next
    start on. A notification says so once in a session (`vesper-restart-notice`, #276) and stays until
    it is closed; its button opens Plasma's question, which restarts after 30 seconds unless it is
    canceled. Settings, Updates shows it too;
  - Debian leaves that file for a new kernel and for a few packages (D-Bus, for example), not for most
    libraries. Some libraries' packages restart the services that use them; apps that are open keep
    the old one until they are closed.
    `needrestart` would find these, but in the terminal, and it restarts services on its own. Left as
    it is: apps close at the latest when somebody logs out.

- An update that was cut off (#171), whatever installed it. Tried by taking the power from small
  Debian 13 machines in QEMU, 117 times, at different moments of an update with 95 packages (kernel, systemd, libc and GRUB
  among them), 1 to 40 seconds after it began (30 of them with the first version of what follows):
  - all but one started again, with the old kernel or the new one: the new one is only in the
    boot menu once its startup file is there. The one didn't, because between the packages `systemd` and
    `libsystemd-shared` there is a fraction of a second in which `init` finds a library of the other
    version, and the kernel stops;
  - packages stay half done, in 80 of the 87 without it. Then `apt` and Discover often install nothing until somebody
    types `dpkg --configure -a`, and programs can be half old and half new. unattended-upgrades helps
    itself, but only while dpkg's notes (`/var/lib/dpkg/updates`) are left, and once a day;
  - once, dpkg's list of triggers was full of zeros. After that dpkg does nothing at all, that
    command included.

  So `vesper-finish-updates.service` finishes it at the next start, before the login screen, without a
  network: `dpkg --configure -a`, `apt-get -f install` with what was downloaded, never removing a
  package. What it can't finish within 15 minutes is in the journal, and is tried again only once
  other packages are half done. The startup screen says why it takes longer, or the console where there is
  none. With it, 40 more machines whose power was cut 1.6 to 26 seconds after the update began all
  finished it by themselves at the next start, two of them in the startup files (below).

  It is wanted by `graphical.target`, not by `multi-user.target`: a package whose service starts after
  `multi-user.target` and is restarted here would otherwise wait for the repair, and the repair for it.

  If `init` itself can't run, the same happens a step earlier, in the startup files
  (`init-bottom/vesper-finish-updates`); otherwise that costs one call of `systemd --version`. It needs
  the C library and dpkg in one piece: a cut in the moment when the C library is exchanged is
  not covered, and neither is a system with `/var` on a partition of its own.
- A `/boot` that is too full for the startup file of a new kernel (#171). Debian leaves the kernel half
  installed, and as soon as anything makes the boot menu again, puts it first there all the same: the
  computer stops with a kernel panic. `/etc/grub.d/11_vesper_startable` lets the menu start the newest kernel
  that has its startup file. A check before the kernel is installed was tried and dropped: `apt`
  then stops in the middle and leaves everything else half done. Vesper's own `/boot` has 2 GB, so this is
  for disks somebody divided.
- A kernel that doesn't start: the one before stays installed, under "Advanced options" in the boot
  menu.
- Not covered: a power cut while GRUB itself is being written, on a computer without UEFI. There
  GRUB reads its parts from `/boot`, without the file system's journal, and may find them half
  written. A USB stick with Vesper is the way back (next point).
- A Vesper that doesn't start any more, whatever the reason: `vesper-repair` in the live session, "Repair
  Vesper" in the launcher (#280). It finishes the update, makes the startup files of every kernel, writes the
  boot loader and makes the menu. What it has to get
  right, and what people get wrong by hand:
  - an encrypted disk is opened under the name in the system's own `/etc/crypttab`. Under
    another name, `update-initramfs` leaves the passphrase question out of the startup files. It
    looks into each of them afterwards;
  - `/run` of the live session stays outside. With it, packages would start and stop the live
    session's services;
  - it runs `grub-install` itself. The packages (`dpkg-reconfigure`) say that all is well when the boot
    loader could not be written, and without UEFI they ask which disk it belongs on (#281). Without
    UEFI it writes where GRUB is already, whichever system's GRUB that is, as each update of the package
    does. Where something else is, for example Windows' start of the disk, it asks first;
  - nothing stops it in the middle, because half a boot loader is worse than an old one: not Ctrl+C, and
    not closing the window. The terminal kills what runs in it, so the repair runs as a service of its own
    (`systemd-run --pty`). Tried by closing the window; sending signals doesn't show it. While it runs a
    second one doesn't start, and switching off waits for it, for 15 minutes at most;
  - it looks for Vesper without writing anything, because another system on the computer may only
    be asleep. After a power cut `mount -o ro,noload` isn't enough for that: the kernel tidies up all the
    same, without the journal, and breaks the file system. A read-only loop device keeps it
    from that. What can't be read that way is only opened after a yes.

  It doesn't mend a damaged file system beyond what each start does (`fsck -p`), and says so.
  Tried on small Debian 13 machines in QEMU, repaired from a second system: encrypted ones (arm64, UEFI)
  whose systemd was half updated and whose startup files were gone, also under another name in
  crypttab; ones whose power was cut in an update and that nobody started in between; and one without
  UEFI (amd64) without its startup files, menu and GRUB's own files, also with a foreign start of the
  disk. All started again. Not tried:
  btrfs, beside Windows, and Vesper's own live session on a real computer.

### 5. Testing the update path

Every release, in CI:

1. **Package upgrade (fast gate):** in a trixie container with Vesper's signed indexes,
   install the previous release, then upgrade with `apt full-upgrade`, stdin closed and a
   timeout. Fails on any debconf or conffile prompt, an error, an unexpected removal or
   hold, or `dpkg --audit` output; checks the exact expected versions and that
   `vesper-desktop` is still installed. From the previous testing release, the previous
   stable one, and the oldest supported one (a skipped release). Also: remove, purge,
   reinstall, and a fresh install.
2. **Installed-system gate:** the previous release's ISO installed through Calamares onto
   a disk in QEMU (bootloader, final sources and user account included), booted, the user
   changes the accent and removes a dock app; that disk is saved as a fixture. One copy
   is upgraded with apt, another through Discover's offline update (prepare, reboot with
   the network off, check the result and versions). Both boot, log in, run the boot test
   with screenshots, and check the user's changes survived. The live-ISO boot test stays
   a separate gate.
3. **Failure tests (before v1):** done by hand (above, #171): an upgrade cut off at many moments, a
   full `/boot`, booting the previous kernel (apt keeps it), and repairing from the USB stick
   (#280). The steps go in the help pages. Releases can be stopped before promotion, and a broken
   release is fixed by publishing a higher version, never by deleting one.
4. **Evidence kept:** a manifest of every `amd64` and `all` package handed from build to
   publish (not one `vesper-search` file), `lintian`, two clean builds compared before
   calling them reproducible, and each release's packages, packaging sources and
   installed-disk fixture kept (CI artifacts expire after days), the first one before the
   second release needs it.

Weekly, without a release: the launcher and Settings checks (`0430`, `0420`) and
`tests/packages/vesper-theme.sh` run against current trixie, because the launcher uses
Plasma's private `kicker` module and the login screen Breeze's files, and a Debian point
release could change them on installed machines.

### 6. Debian releases

- Point releases (13.x) and security updates come from Debian as now.
- Debian 14 (about mid-2027): Vesper's packages are rebuilt for it and published as
  `forky` and `forky-testing`. Discover and PackageKit can't do a release upgrade, so
  `vesper-release-upgrade` is required, shipped to trixie machines (with any new keys)
  well before it is needed. Following Debian's forky release notes when they exist, it:
  checks package health and free space; backs up and rewrites every source (the
  installer's `/etc/apt/sources.list` with updates, security, backports and `deb-src`,
  any deb822 files, Brave's and Vesper's), reporting entries it doesn't know; simulates
  the upgrade and stops on unexpected removals; pauses Discover and unattended-upgrades;
  records its stages so an interrupted run resumes. After the reboot it checks the
  codename, Debian's security source, the Vesper channel, Brave updates and the
  bootloader. Tested like step 5, including an interrupted run.

## Order of work

1. Fix the login-screen settings bug (PR #28).
2. The owner decides hosting and the domain; the key is made (primary offline, signing
   subkey in the protected environment). First, because both are written into packages
   and installs.
3. `vesper-search` has a `debian/` folder and a source package (done; step 8 of
   `docs/plans/sources.md`); every later package follows that pattern. Now
   package the parts one at a time, the image installing each package in place of its
   files, with the boot test unchanged: `vesper-icons-fluent`, `vesper-theme`,
   `vesper-branding`, `vesper-launcher`, `vesper-settings`, `vesper-welcome`,
   `vesper-defaults` and `vesper-updates` first (done), then KDE Connect's permission check (#245), the browser's
   first-use install (#246) and the startup helpers (#247). Each gets its `Depends` and the ownership checks
   from the first.
4. `vesper-desktop`, `vesper-archive-keyring`, the release and refresh workflows, the
   repository and `trixie-testing`.
5. The upgrade and failure tests (5). **No update goes to testers until they pass.** Then
   the first supported ISO; testers reinstall once from it, and update after that.
6. `trixie` (stable), at v1.

## Decisions for the owner

1. **Security updates** (decided: Debian's, automatically; "What the user sees"): installed automatically (unattended-upgrades) or offered in
   Discover like the rest? Vesper's stable channel can't tell security fixes from other
   updates, and Brave's source doesn't either. So the choice is: all updates from Debian
   security, Brave and Vesper stable installed automatically; only Debian security
   automatic; or Vesper publishes urgent fixes to a separate `trixie-security` suite
   (with a fast path past the week on testing). Checked with `unattended-upgrade
   --dry-run --debug`. Suggested: Debian security automatic, the rest offered.
2. **Undo:** a snapshot before each update (Btrfs and Snapper, or similar) would change
   the install layout (the installer uses ext4). Suggested: later, not for v1; the
   failure tests and recovery docs cover v1.
3. **Hosting:** GitHub Pages for the repository behind a project domain, plus a host for
   ISOs (over GitHub's 2 GiB file limit), or one host for both. Needed first.
4. **Release rhythm:** tags when ready, or a fixed rhythm (for example monthly to stable).

## Not in this plan

Image-based or atomic updates (OSTree and similar): Vesper stays a normal Debian system,
updated package by package, which keeps Debian's tools and documentation working.
