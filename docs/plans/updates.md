# Updates: packages, the Vesper repository, and the update path

Draft v2, 2026-12-17, after an Opus critique of v1 (Codex critiques it next). For
Milestone 5 ("Signed APT repo for project packages, update path tested"), but meant to
land before v1, so the testers get real updates and the path is tested on real machines.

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
- The launcher and the top bar's search button (plasmoids), Vesper Settings,
  `vesper-appearance`, `vesper-file-search`, `vesper-ai-tier` (in `/usr/local/bin`).
- Defaults in `/etc/xdg` (`kdeglobals`, `plasmarc`, `baloofilerc`, `mimeapps.list`, ...)
  and privacy settings (ufw enabled and denying incoming, AppArmor).
- Third-party sources: Brave's repo, the Flathub remote.
- The packages all of this needs (Inter, the QML modules, the KDE settings pages behind
  Settings' tiles, Discover's backend, flatpak, ufw...).
- Live-session and installer files: Calamares branding and modules, `vesper-install`,
  live-config, the USB stick's boot menu and splash (`config/bootloaders`). These matter
  only on the USB stick; installed systems have no boot splash.

A fix to any of these reaches only new installs. Until this plan is done, testers
reinstall from a new ISO to get one (said in the README).

## The plan

### 1. Vesper's parts become packages

Built from this repo (no separate repos), each a plain `.deb` like `vesper-search` is
today (`tools/build-deb.sh`, reproducible, network off):

| Package | Holds | Depends on (examples) |
|---|---|---|
| `vesper-search` | Already a package | as now |
| `vesper-theme` | Color schemes, global themes, Plasma theme, wallpapers (rendered at build), login screen background and font | `fonts-inter`, `sddm-theme-breeze`, `vesper-icons-fluent` |
| `vesper-icons-fluent` | The pinned Fluent release, versioned by that pin, so a theme release doesn't download the icons again; its source archive is published beside it (GPL-3.0) | `breeze-icon-theme` (inherited) |
| `vesper-branding` | Logo icons, the os-release divert and `LOGO=`, GRUB settings | `base-files` |
| `vesper-launcher` | The launcher and search-button plasmoids | `plasma-workspace`, the QML modules it imports |
| `vesper-settings` | Vesper Settings, `vesper-appearance` | the KDE settings pages its tiles open |
| `vesper-defaults` | `/etc/xdg` defaults, privacy (ufw, AppArmor), default apps, Vesper's and Brave's apt sources, the Flathub remote, Discover's settings | `ufw`, `apparmor`, `flatpak`, `plasma-discover-backend-packagekit`; Conflicts `popularity-contest` |
| `vesper-ai` | `vesper-ai-tier` now; the model manager later (M4) | |
| `vesper-desktop` | Nothing itself. Depends on all of the above and the desktop's core packages; Recommends the apps (Marknote, Kate, Brave...) | |
| `vesper-archive-keyring` | The repository's signing keys, so a key can be added or rotated by an update | |

Every package declares the packages it really needs (`Depends`), so a new requirement
reaches installed machines with the update. `config/package-lists` shrinks to what only
the live session and the installer need. Removing `vesper-desktop` makes `apt autoremove`
offer to remove the desktop it pulled in, as with Debian's own task packages; documented.

Rules:
- Programs move from `/usr/local/bin` to `/usr/bin` or `/usr/lib/vesper` (packages never
  own `/usr/local`).
- Files go under `/usr` wherever the program reads them from there; `/etc` only for what
  has to be there (dpkg then treats them as conffiles, see 3).
- **No file another package owns, and no editing other packages' files.**
  - Brave's keyring belongs to Brave's `brave-keyring` package: Vesper ships only the
    `.sources` file (checked with `dpkg -S` that no Brave package owns it), and the image
    keeps the first copy of the keyring until `brave-keyring` takes it over, as now.
  - ufw: no `sed` on ufw's files. Debian's ufw already denies incoming; Vesper only
    enables it (ufw's debconf question, preseeded), and checks it in the build.
  - The login screen: no file in Breeze's theme folder. Either a small `vesper` SDDM
    theme that inherits Breeze, or settings in `/usr/lib/sddm/sddm.conf.d/`, which the
    login-screen settings page (writing `/etc/sddm.conf.d/kde_settings.conf`) overrides.
    (Today's `/etc/sddm.conf.d/vesper.conf` sorts after `kde_settings.conf` and wins over
    a user's choice: a bug to fix now, separately.)
  - GRUB: only `/etc/default/grub.d/vesper.cfg`, then `update-grub` in `postinst` when
    `/boot/grub/grub.cfg` exists. Never `GRUB_DISTRIBUTOR`: the installer sets it, and
    grub's own postinst picks the EFI folder from it.
- os-release: diverted by the package, not `--local`: `dpkg-divert --package
  vesper-branding --rename --divert /usr/lib/os-release.debian --add /usr/lib/os-release`
  in `preinst` (before the file is unpacked), removed in `postrm` on remove (not only on
  purge), so removing the package gives Debian's file back.
- The Flathub remote ships as `/etc/flatpak/remotes.d/flathub.flatpakrepo`: no network
  in a maintainer script.
- What a hook does at build time moves into the package build (rendering, fetching) or
  its maintainer scripts. Scripts must be idempotent and work with no running init system
  (they run in the image chroot too).
- The live-session and installer files stay in the image: the installed system removes
  them already (`shellprocess_vesper_cleanup`).

The image then installs `vesper-desktop` from the packages built in the same CI run
(`config/packages.chroot`, as `vesper-search` is today), and the hooks shrink to checks.
A build check fails if a file in `config/includes.chroot` is also owned by a package
(`dpkg -S`): includes are copied after packages and would silently win.

### 2. The Vesper repository

- An APT repository with two distributions: **`trixie-testing`** (every release, for the
  owner and testers) and **`trixie`** (a release that has been on testing for a week or
  more without problems; everyone from v1). `Origin: Vesper`, `Label: Vesper`, so apt
  pinning and unattended-upgrades can tell it from Debian (plain `stable`/`testing` names
  would look like Debian's own). Debian 14 later gets `forky-testing` and `forky`.
- Versions: every Vesper package carries the release's version with the base in a suffix,
  `0.4.0-1+deb13` (later `+deb14`, which sorts higher), so one number says what a machine
  runs. Pre-releases use `~rc1`. Promotion to `trixie` copies the same `.deb` files,
  never a rebuild.
- Signing: an Ed25519 OpenPGP signing subkey with an expiry, used for the repository
  metadata (`InRelease`). An offline primary key makes and revokes subkeys; apt itself
  only checks the subkey against `vesper-archive-keyring`, so rotation works only through
  that package (a new subkey added there before the old one expires).
  - `Valid-Until` in `InRelease` (about 21 days), so a mirror or attacker can't keep
    serving old, signed metadata forever. That means re-signing on a schedule (a
    weekly job that only re-signs); GitHub turns off scheduled workflows after 60 days
    without activity, so the job is checked from the release checklist too.
  - Building and signing are separate jobs. The build runs unprivileged. The signing job
    runs in a protected GitHub environment that holds only the exported signing subkey
    (`--export-secret-subkeys`), allowed only for `v*` tags (deployment policy, plus a tag
    ruleset so only the owner can make them) and for the scheduled re-sign; it downloads
    the build's artifacts, checks their hashes, makes the metadata
    (`apt-ftparchive`), signs and publishes. No third-party actions in it except ones
    pinned by commit hash; never `pull_request_target`.
- The AI model manifest (M4) could ship as a `.deb` from this repository instead of a
  separately signed file: apt's check then covers it, and the key has one use. To
  decide in M4.
- Hosting: static files. GitHub Pages works to start (1 GB per site, about 100 GB a month,
  100 MB per file: old versions are pruned, keeping the previous one), behind a project
  domain so the address never changes. The domain and key are fixed before the first
  tester install that uses them (they are written into every install).
- Every install's apt source names the key with `signed-by` (deb822 `.sources`), so the
  key can't sign for Debian's packages. The source file is made by `postinst` when
  missing, not shipped as a conffile, so a tester who edits it (testing to stable) is
  never asked about it again; `vesper-channel testing|stable` switches it.

### 3. Updates keep the user's choices

- Vesper's defaults are system-wide (`/usr/share`, `/etc/xdg`). A user's changes live in
  their home folder (`~/.config`) and always win, so a new default never undoes a choice.
- Files in `/etc` are conffiles: dpkg asks before replacing an edited one, which a desktop
  user must never see. So Vesper's `/etc` files are ones nobody edits by hand (and say so
  in their header), or drop-ins (`*.d/`) where the user adds their own file beside
  Vesper's. The upgrade test (5) fails on any prompt.
- Some defaults are copied into the user's config when applied: a color scheme's colors
  (into `~/.config/kdeglobals`) and a global theme's settings. A fixed file reaches no one
  who already applied it. So fixes that must reach existing users come with a
  **kconf_update** script (`/usr/share/kconf_update/vesper-*.upd`, run once per user by
  KDE at login), for example re-applying the current Vesper scheme, only if the user is
  still on one.
- The dock and top bar are made once per user, at first login, from the global theme's
  layout script. A change that must reach existing users (a new dock app, a fixed
  widget) comes with a Plasma update script
  (`/usr/share/plasma/shells/org.kde.plasma.desktop/contents/updates/vesper-*.js`), which
  Plasma runs once per user (the name is the key, recorded in `plasmashellrc`) and which
  edits the existing panels instead of replacing them. Written to do nothing on a layout
  that already has the change (a new user's).
- Updates never need to remove a package (PackageKit may hold back updates that do).
- Removing a Vesper package leaves the user's files alone. Purging removes only what the
  package made system-wide (the divert, its sources).

### 4. What the user sees

- Updates come through Discover like any other update (Discover reads apt through
  PackageKit), or `sudo apt update && sudo apt full-upgrade`.
- Discover's offline updates (installed at the next restart) are turned on
  (`/etc/xdg/discoverrc`, `[Software] UseOfflineUpdates=true`; off upstream), so a desktop
  isn't changed under a running session. Tested on Debian's PackageKit before relying on it.
- Security updates: see "Decisions".

### 5. Testing the update path

Every release, in CI:
1. **Package upgrade (main gate):** in a trixie container, install the previous release's
   packages, then the new ones, with `apt full-upgrade` and `DEBIAN_FRONTEND=noninteractive`.
   Fails on any error, conffile or debconf prompt. Also: remove, purge, reinstall, and a
   fresh install of the new release.
2. **Upgraded system boots:** unpack the previous release's `filesystem.squashfs` onto a
   disk image (as the installer's `unpackfs` step does), upgrade it, boot it in QEMU and run
   the boot test with screenshots (desktop, dock, launcher, a file search, dark mode). Check
   that a user's changed setting (accent color, a dock app removed) survived.
3. Each release's ISO and packages are kept as GitHub release assets (CI artifacts expire
   after days), so the next release has a previous one to upgrade from.

Weekly, without a release: the launcher and Settings checks (`0430`, `0420`) run against
current trixie, because the launcher uses Plasma's private `kicker` module and a Debian
point release could change it on installed machines.

### 6. Debian releases

- Point releases (13.x) and security updates come from Debian as now.
- Debian 14 (about mid-2027): Vesper's packages are rebuilt for it and published as
  `forky` and `forky-testing`. Discover and PackageKit can't do a Debian release upgrade, so
  `vesper-release-upgrade` is required: it switches Debian's sources (written by the
  installer) and Vesper's together, then runs the upgrade, keeping `VERSION_CODENAME`
  right throughout (unattended-upgrades reads it). Tested like step 5 (install 13,
  upgrade, boot test). Vesper says when it's safe.

## Order of work

1. Fix the login-screen settings bug (its own small PR).
2. Package the parts one at a time, the image installing each package in place of its
   files, with the boot test unchanged: `vesper-icons-fluent` and `vesper-theme` first,
   then `vesper-branding`, the launcher and Settings, then `vesper-defaults`. Each package
   gets its `Depends`, and the includes-vs-packages check from the first.
3. The owner decides hosting and the domain; the key is made (primary offline, signing
   subkey into the protected environment). Before anything below, since both are written
   into installs.
4. `vesper-desktop`, `vesper-archive-keyring`, the release workflow, the repository and
   `trixie-testing`.
5. The upgrade tests (5). **No update goes to testers until they pass.** Testers reinstall
   once, from an image that uses the repository; after that, they update.
6. `trixie` (stable), at v1.

## Decisions for the owner

1. **Security updates:** installed automatically (Debian's `unattended-upgrades`: Debian
   security, Brave, and Vesper's stable fixes) or offered in Discover like the rest?
   Suggested: automatic for security fixes, offered for the rest.
2. **Undo:** a snapshot of the system before each update to go back to if one breaks
   (Btrfs and Snapper, or similar). The installer uses Debian's default filesystem (ext4),
   so this changes the install layout. Suggested: later, not for v1.
3. **Hosting:** GitHub Pages behind a project domain, or another host. Needed before step 3.
4. **Release rhythm:** tags when ready, or a fixed rhythm (for example monthly to stable).

## Not in this plan

Image-based or atomic updates (OSTree and similar): Vesper stays a normal Debian system,
updated package by package, which keeps Debian's tools and documentation working.
