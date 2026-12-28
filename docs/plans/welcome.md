# Plan: "Welcome to Vesper"

Status: draft v3, 2026-12-22, revised after an independent review (Codex was at its usage
limit), the owner's decisions (at the end) and steps 1 (PR #41), 2 and 3a, which are built. Milestone
5: a welcome app for the live session and the first login after install. PR #45 removes
KDE's Welcome Center.

## KDE's Welcome Center in trixie (checked 2026-12-19)

Read in the source at invent.kde.org, branch `Plasma/6.3` (tag v6.3.6). Debian trixie
ships `plasma-welcome` 6.3.4-1; between v6.3.4 and v6.3.6 only version strings and
translations change, and Debian's one patch adds a build dependency.

- **Structure:** a C++ executable (`plasma-welcome`) with its QML pages compiled into it
  as the module `org.kde.plasma.welcome`. A C++ `Controller` gives the pages
  `launchApp(desktop name)`, `runCommand(command, callback)`, the distro's name, logo and
  URL from os-release, and the network check. `KCMPage` puts a KDE settings page
  inside a page. `KDBusService` makes it single-instance.
- **When it opens:** a KDE daemon module (`kded_plasma-welcome`) reads
  `plasma-welcomerc [General]`. With `LiveEnvironment=true` it opens the app at every
  login with `--live-environment`. Otherwise it opens it when `LastSeenVersion` is empty
  (first login), or with `--post-update` after a Plasma minor or major upgrade if
  `ShowUpdatePage` is true (default true). Then it writes the current version to
  `LastSeenVersion`, so "seen" is set as soon as the app opens. Vesper sets
  `LastSeenVersion=6.3.6` and `ShowUpdatePage=false` system-wide, so it never opens itself.
- **Pages:** in Welcome mode: Welcome (Plasma and KDE), Network (only when offline),
  Simple by Default, Powerful When Needed (Activities, Vaults, KDE Connect, KRunner),
  Discover, Feedback (KDE's usage-data page, when `kcm_feedback` is installed), the
  distro's pages, then Enjoy (donating to KDE). Live mode puts a Live page first,
  with the installer's icon (`LiveInstaller=` a desktop file name), and drops Feedback.
- **Distro hooks:** QML files in `/usr/share/plasma/plasma-welcome/extra-pages/`
  (`01-Name.qml`), inserted before Enjoy; `intro-customization.desktop` for the
  first page's text and image; `--pages A,B,C` shows only the named pages, KDE's or the
  distro's, in that order. The docs ask distro pages to be "safely skippable". Pages can't
  reorder or remove KDE's pages except through `--pages`, and the module can only be
  loaded inside the `plasma-welcome` binary.
- **What doesn't fit Vesper:** the Network page tells people the tray "lives in the
  bottom-right corner" and draws a bottom panel (Vesper's tray is in the top bar); the
  tour is about Plasma features Vesper doesn't put forward; the window, dock entry and
  About dialog say "Welcome Center" with KDE's icon; Enjoy asks for donations to KDE.
- **License:** code `GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL`, build
  files BSD-2-Clause, Konqi images CC-BY-SA-4.0, two app images GPL-3.0-only.

## Decided in this plan

- **Build a Vesper app, from KDE's design, not a fork or KDE's distro hooks.** One QML
  window on `qml6` and Kirigami, like Vesper Settings, at `/usr/share/vesper/welcome/`,
  started by `/usr/bin/vesper-welcome`. No compiled code. Taken from KDE's Welcome
  Center as design, written anew: its modes (live, first login), its page dots, its
  use of plasma-nm's QML module (`org.kde.plasma.networkmanagement`, `NetworkStatus`,
  behind a Loader with a fallback) and the live installer button. No KDE file is copied
  (owner decision 8).
  - *Why not KDE's hooks:* extra pages come after KDE's tour, so the privacy statement and
    the AI choice would come last, in a window named Welcome Center. `--pages` fixes the
    order, but Vesper's pages would then depend on an internal QML module that can't be
    loaded outside KDE's binary (so not in `qmltestrunner`), and the name and icon stay
    KDE's. Vesper's pages would also show up in KDE's own tour.
  - *What we give up:* KDE's C++ (a settings page inside a page, single-instance) and
    KDE keeping the pages current. None of the pages below needs a settings page inside
    it; each opens one with `kcmshell6`, as Settings does.
- **The app id: Settings' mechanism.** `qml6` builds the Wayland app id from the
  organization domain, reversed, plus its own name (`qml`). As in Vesper Settings (PR #32,
  commit 30ad1a6, checked under a headless KWin with `WAYLAND_DEBUG` on Qt 6.8.2), the
  root window (a plain `QQC2.ApplicationWindow`: Kirigami's takes Alt+arrows for its page
  row) has `visible: false`, and `Component.onCompleted` sets
  `Qt.application.domain = "welcome.vesper.org"` and then shows the window. The app id is
  `org.vesper.welcome.qml`, and the desktop file is
  `/usr/share/applications/org.vesper.welcome.qml.desktop`, so KWin shows its icon and the
  dock gives it its own entry. No KWin rule.
- **One `vesper-welcome` command:**
  - no arguments (the launcher entry's `Exec=vesper-welcome`): shows the pages for this
    session's mode; never reads or writes "seen";
  - `--autostart` (the autostart entry): exits at once if this user has seen it,
    otherwise records it and shows the pages;
  - `--live` and `--first-login`: force a mode (tests, the boot test).
  Live means `boot=live` on the kernel command line (`VESPER_CMDLINE` overrides it in
  tests), so nothing has to be removed from installed systems.
- **One window at a time.** The command holds a `flock` (as `vesper-install` does). A
  second launch doesn't start a second window: it raises the first through
  `/usr/lib/vesper/raise-window` (a short KWin script that activates the window whose class
  is `org.vesper.welcome.qml`), and exits.
- **When it shows:** `/etc/xdg/autostart/org.vesper.welcome.qml.desktop` runs
  `vesper-welcome --autostart` at every login (`OnlyShowIn=KDE`). It shows once per
  user: in the live session at each boot (the live home is in RAM), and at each user's
  first login on an installed system, including users added later. The file has the window's app
  id for a reason: Plasma restores the last session's windows at login by running their
  desktop entries, and leaves out apps whose entry has the same name as an autostart one.
  Under another name, logging out with Welcome open would bring it back, "seen" or not.
- **How "seen" is stored:** `~/.config/vesper-welcomerc`, `[General] Shown=1`, written
  with `kwriteconfig6`. Step 1 writes it just before the window opens, as KDE's daemon
  does, so a page that fails can't trap a user in it at every login. But then a window that
  never opens counts as seen too, and that user never gets the privacy page. Step 2 changes
  it: `--autostart` writes `Tried=1` before the window opens, and the window runs
  `vesper-welcome --shown` at its first frame, which writes `Shown=1`. An autostart that finds
  `Tried` without `Shown` writes `Shown` itself before it opens, so a broken Welcome is tried
  twice and not forever, whatever became of the first try (a crash, a hang, a logout). If it can't be written
  (a full or read-only home), Welcome opens anyway. Deleting the file shows it again.
- **Arriving as an update:** once Welcome is in the Vesper repository, people who installed
  before it existed have no "seen" file and would get the first-login pages at their next
  login. That is wanted once (the privacy page is news to them too); its package needs a
  row in `docs/plans/updates.md`.
- **How to reopen it:** "Welcome to Vesper" in the launcher (keywords: welcome, tour,
  install, getting started), in the live session too. Reopened, it shows every page,
  including the Network page when connected.
- **Commands are fixed strings**, run as in Settings (Plasma's executable engine); nothing
  typed reaches them. Accent names come from `vesper-appearance --list`, and each must
  match `^[a-z]+$` before it is used; the number of swatches is the number of names.

## Pages

Every page has one layout, centered: a picture (the logo, or the icon of what the page is
about), a large heading, one or two short lines, the page's own content if it has any (step
3b's cards and swatches go here, between the lines and the buttons), then one main button in
the accent color and at most one quiet alternative, which is only text. Below them Back (not
on the first page) and the page dots. No two controls on a page do the same thing, so there is
no Skip or Next beside a page's own buttons; a QML test checks that. The window is as large as
its pages need and stays the same size, and the main button stays in place. English only, as
Settings is today.

### Live session

1. **Try or install.** "Welcome to Vesper. Try it for as long as you like, or install it on
   this computer. Changes you make now are lost when you shut down." (No "USB stick": it may be
   a virtual machine.) **Install Vesper** (the same launcher as the desktop
   icon, `calamares-install-debian.desktop`, which runs `vesper-install`), and quietly **Try
   it first** (next page). In small print, how to turn the screen reader on. The installer opens above Welcome, which stays open. If the
   launcher is missing, the button is hidden and the page says the installer wasn't found
   (the desktop icon is a copy of the same launcher, so it would be missing too).
2. **With or without internet.** "You can install Vesper and use its apps without internet.
   Discover, updates and the web need it", and the connection state from plasma-nm, updated
   live. **Start using Vesper** closes it; quietly, **Wi-Fi & Network settings** (`kcmshell6
   kcm_networkmanagement`).

No AI page, no appearance page and no app store page in the live session (M4: nothing AI
runs there).

### First login after install

1. **Welcome.** "Welcome to Vesper", one line on what it is, and how to open it again. When
   nobody picked a time zone while installing, it asks about that instead, and its second
   button opens the settings page for it.
2. **Privacy.** See "The privacy statement" below.
3. **Network**, when the page list is built and the state isn't Full (below): the live
   session's page 2 without the live-only lines.
4. **Look.** Light and Dark as two preview cards, and one named swatch per accent from
   `vesper-appearance --list`; picking one applies it at once (`--mode`, `--accent`), and
   the window follows. The current state comes from `vesper-appearance` (light and
   Neutral on a new account).
5. **AI** (lands with M4, step 4 below). Runs the detector only when this page is
   reached, and only `vesper-ai-tier --files-only` (M4 plan, "Before the choice, files
   only"): `/proc` and `/sys`, no llama.cpp, Vulkan or CUDA code. It shows each tier this
   computer can run, with what it does, its download and its disk space, and **Off** as an
   equal card. Nothing is preselected. **Continue** without a choice is allowed and keeps AI
   unchosen (nothing runs; Settings offers it, without reminders). Choosing a tier records it through M4's
   command; M4 then checks the GPU backend and downloads when there is a network, and the
   page says so. On an unencrypted disk the page says the AI index is as readable as the
   files. If the choice was already made (another user, or Settings), the page shows it
   and points to Settings. Welcome only shows and records; tiers, downloads and state
   belong to M4.
6. **Apps and updates** (built). Discover is the app store, with Flathub; what's preinstalled;
   installing needs the internet. **Open Discover** and LibreOffice with
   **Install from Flathub** (owner decision). `welcome-libreoffice` installs it for everyone, as
   Discover does, which then updates it; an administrator isn't asked for a password, others are.
   It runs in a unit of its own and goes on when Welcome closes. The card shows the progress, or
   that Flathub can't be reached, the disk is full, or it wasn't allowed. No Flathub, no card.
   Updates: until the Vesper repository exists (`docs/plans/updates.md`): Debian's,
   Brave's and Flathub's updates come through Discover; Vesper's own parts update by
   reinstalling from a newer ISO (the README's wording). Once
   `/etc/apt/sources.list.d/vesper.sources` exists: everything updates in Discover,
   installed at the next restart; the security-updates sentence follows the owner's
   decision in the updates plan.
7. **Tour.** The launcher (Meta, or the dock's first button; search apps, files and
   settings), the dock, the top bar (tray and clock), Settings (**Open Settings** runs
   `vesper-settings`) and File Search. **Start using Vesper** closes it.

### The privacy statement

What Vesper does: no telemetry or usage data; the firewall blocks incoming connections;
AppArmor is on; whether this computer's disk is encrypted (below); AI off until chosen.

What goes to the network without the user asking, as the image ships today (from the
packages' source and CI's build log, corrected 2026-12-22; the first version had rows that
were wrong in both directions):

| What | When | Where |
|---|---|---|
| Discover's update notifier (`/etc/xdg/autostart/org.kde.discover.notifier.desktop`) through PackageKit | 5 minutes after login (PR #45), then every 24 h | Debian's mirrors and security server, Brave's apt repository |
| Security updates (`apt-daily.timer`, `apt-daily-upgrade.timer`) through apt | once a day, usually about 10 minutes after the start, plugged in and not on a metered connection; not in the live session; `vesper-security-updates off` stops it (#172) | the same |
| The same notifier's Flatpak part | after login, and after waking from sleep | Flathub |
| Clock (`systemd-timesyncd`) | when a network comes up | Debian's NTP pool |
| Firmware metadata (`fwupd-refresh.timer`) | hourly, with up to an hour's delay; **off from PR #45** (owner decision 7) | the LVFS |
| After an AI choice (M4) | when the model downloads | the manifest's mirrors |

The installer isn't in the list: an earlier version had its time-zone guess from KDE's GeoIP
server, but that is in Calamares' sample `locale.conf`, which Debian doesn't ship (checked
in the 3.3.14-1 package and by watching its connections). The `0400` hook keeps it so.
Crash reports (`drkonqi-sentry-postman.timer`) go to KDE only once the user has sent one or
turned automatic reports on; the page should say so in its "when you ask" part.

Not in the list on purpose: KDE Connect would
announce the computer on every network at login; from PR #45 it is off until its user
allows it, so step 3 needs that PR, and "the firewall blocks incoming connections" gets
"except KDE Connect's, if you allowed it".

And when the user asks: Brave (its download from Brave's apt repository the first time the
browser is opened, then its own services, as Brave documents them), Discover when
browsing, any link they open. There is no connectivity check: Debian's
`network-manager-config-connectivity-debian` is a separate package that Vesper doesn't
install, and the build fails if it or any NetworkManager `[connectivity]` URI is present.

The rows are one list, `claims` in `Privacy.qml`. They are kept true three ways:

- **Build hook** (`0470-network-claims`, a hook of its own), the main one: everything the
  image starts at boot, at login or on a schedule must be on an allowlist: units of every type
  that a `.wants`, `.requires` or `.upholds` folder or a drop-in starts (system and user, new
  users' home included), autostart entries, cron jobs, init scripts without a unit, and the
  scripts run when a network connects (NetworkManager's dispatcher, ifupdown) or at login
  (Plasma's env and shutdown folders, `Xsession.d`, `profile.d`). Each is marked "contacts no
  server", "only after the user asked", or tied to a row of `claims` (`claim:updates` and
  `claim:clock` so far; step 3b names its rows the same, and checks that). A package that
  brings a new one fails the build until someone looks at it. It doesn't follow what those
  start in turn (a unit's own `Wants=`, D-Bus services, kded's modules). Also: the connectivity
  package and `popularity-contest` are absent, apt downloads nothing by itself, and KDE's usage
  data, automatic crash reports and time zone lookup (kded's `geotimezoned`, which asks
  `geoip.kde.org`) are left at their default (off).
- **Runtime, in the boot test:** the firewall's live rules, AppArmor and listening sockets
  (`tests/boot/check-privacy.sh`, PRs #39 and #45, done).
- **Network capture**, on an installed disk (the updates plan's gate), not the live ISO:
  the live session hides the update notifier, so it would miss the largest row. A QEMU boot
  with `-object filter-dump` sits idle and fails on any DNS name that no row covers. It
  can't prove a list complete (a timer may fire hours later), which is why the allowlist
  comes first.

### Disk encryption

`vesper-welcome --disk-state` prints `encrypted`, `partly` or `unencrypted` (or
`unknown`), and the page words itself from that. For `/`, `$HOME` and swap files:
`findmnt -nvo SOURCE -T PATH` (`-v` drops the `[/@]` btrfs subvolume suffix; `btrfs-progs`
and `snapper` are in the image). A swap partition that isn't zram is a device already
(`findmnt -T` on it would answer for `/dev` itself). Then `lsblk -nso TYPE SOURCE`, which lists the device and every device under it; `crypt`
anywhere counts as encrypted, so LVM on LUKS counts. All encrypted: `encrypted`; some:
`partly` (the page names which, for example a separate unencrypted `/home`); none:
`unencrypted`; a command failing or an unexpected source: `unknown`, and the page claims
nothing. Tested with fake `findmnt`, `lsblk` and `swapon` for ext4, btrfs with a
subvolume, LVM on LUKS, a separate `/home`, an unencrypted swap partition, zram, and a
failing command.

### Network state

The Network page reads plasma-nm's `NetworkStatus.connectivity`. Only Full hides it
(first login) or shows "Connected"; None, Limited, Portal and Unknown show it with
**Wi-Fi & Network settings**. With no connectivity check (above), NetworkManager reports
Full for an active device with a default route (`nm-device.c`, NetworkManager 1.52.1), so
the page says "connected to a network", never "online".

## Offline, AI off, accessibility, design

- **Offline:** every page works with no network. Nothing is fetched: no remote images,
  no web requests, links open only when clicked. A check fails the build on
  `XMLHttpRequest` or `http(s)://` in the QML outside an allowlist of clickable links.
- **AI off:** with AI off or unchosen, every page works the same and no AI process runs.
  Before a choice, only `vesper-ai-tier --files-only` runs, and only on the AI page.
- **Keyboard:** everything reachable with Tab and Shift+Tab, Space and Enter activate;
  Alt+Right and Alt+Left move between pages (not plain arrows as in KDE's footer: those
  belong to the accent and tier choices); on a page change focus moves to its heading, whose description is the page's text.
  Escape does nothing, so a key press can't skip the first login.
- **Screen reader:** every control has `Accessible.name`; swatches and tier cards are
  radio buttons with names ("Sage, selected"); headings use the heading role. Checked by
  a QML test that walks every page. Orca ships from step 3a (owner
  decision 6); in a VM it read Welcome's pages and buttons, and the installer's. The installer
  runs as root and is on the accessibility bus only because `vesper-install` hands its address
  over: by itself Qt finds it there only with `dbus-x11` installed, which the image doesn't have.
  Limits, which the README states: Orca's own key commands may not work in every app (KWin
  has the accessibility keyboard interface they need on Wayland only from Plasma 6.4; trixie
  has 6.3), and neither the question for the disk's passphrase nor the login screen speaks. On
  while Vesper is installed, it is on at the first login of the installed system
  (`keep-screen-reader`).
- **Contrast and color:** colors come from the Vesper color schemes (Kirigami.Theme),
  which `make gen` already checks at 4.5:1. Preview cards and swatches come from a
  `Tokens.qml` written by the launcher's generator (`tools/gen/launcher.py`, extended
  with the accent colors and a second output in `/usr/share/vesper/welcome/`), not a new
  generator; it refuses a text pair under 4.5:1 or a swatch outline under 3:1. Selection
  is never shown by color alone (a check mark and the accessible name).
- **Light and dark:** follows the color scheme, including a change made on the Look page.
- **Motion:** only Kirigami's durations, so turning animations off in Plasma turns them
  off here.
- **Size:** 34 by 28 grid units (or lines of text, once the font is larger than those), clamped to 90% of `Screen.desktopAvailableWidth` and
  `Screen.desktopAvailableHeight`; at least 22 by 20. On 1280x720 at 125% (1024x576
  logical, less the top bar and dock) the window is about 610 by 410. The words scroll when
  they don't fit, and the picture gives way to them; the buttons, Back and the dots are outside
  what scrolls. A QML test loads every page at three sizes, the minimum among them, and checks,
  with the usual font and a large one, that they stay inside the window.
- **Icon:** Welcome has its own (the logo's tile with its colors the other way round), and the
  installer's carries a badge, so the dock doesn't show the launcher's icon three times.

## Steps (one PR each, each updating the README with what it ships)

1. **The window, no autostart** (done: PR #41; accent-name tests moved to step 3).
   `vesper-welcome`, `Main.qml` (modes, page list, footer,
   keyboard, the app id), `Tokens.qml`, the launcher entry, package list additions, and
   `0450-vesper-welcome.hook.chroot` (files, programs and QML modules; Main.qml loaded
   offscreen with `timeout`, as `0420` does, since the chroot has no system bus for
   plasma-nm). Tests:
   - `tests/shell/welcome_test.sh`: modes from a fake command line; no arguments never reads
     or writes `Shown`; `--autostart` writes it once and exits when it is set; a second
     copy calls the fake `dbus-send` to raise the first and exits; accent names that fail
     `^[a-z]+$` are dropped; the desktop files' keys; the app id, as `settings_test.sh`'s
     `test_app_id`: the domain set once, reversed plus `.qml`, equals the desktop file's
     name, and the window stays hidden until the domain is set.
   - `tests/shell/welcome_qml_test.sh` with `tests/qml/welcome/` (qmltestrunner, offscreen, in
     CI's settings-qml job with `VESPER_REQUIRE_QML_TESTS=1`, a fake
     `org.kde.plasma.networkmanagement` module on the import path): page lists per mode
     and per network state; footer at first and last page; Alt+arrows; focus on headings;
     every control named; the small-window check above.
2. **Live pages and autostart** (done). Try or install, Network and offline. In this step
   `--autostart` shows Welcome only in the live session and exits at once otherwise, so an
   install made from this step's ISO shows nothing; tested in `welcome_test.sh`. The hook
   also checks the installer launcher, `vesper-install` and plasma-nm's QML module, and
   loads Main.qml in live mode. "Seen" is written when the window is visible (above). Tests
   also cover logging out and in with Welcome open. Boot test: see below.
3. **First-login pages, without AI**, in two PRs; needs PR #45.
   - **3a, what the pages promise** (done): the allowlist of what starts by itself; no lookup by
     the installer (there was none, see above); Orca and espeak-ng's voices in the image,
     with Meta+Alt+S on the live session's first page (a build hook checks that the voice makes
     sound); Discover's first refresh stays 5 minutes after login until the owner decides
     below. The installer can't be made to insist on a time zone by its settings: its Location page
     always has a zone and its Next button is always on, and with none configured it takes New
     York. So it starts on the zone set in the live session, if there is one (`vesper-install`
     passes it on), and else on St Helena (`etc/calamares/modules/locale.conf` says why): nobody
     takes that for their own, and left alone the clock shows UTC. The first login's first page
     points it out while `/etc/localtime` still leads to `Atlantic/St_Helena`.
   - **3b, the pages:** Welcome, Network, Look, Apps and updates, and Tour are there, and open at an account's first
     login on an installed system (the install test checks the first login, the second and that of
     a second account). Still to come: Privacy, `--disk-state`.
     QML tests with fakes on `PATH`: Look sends `--accent sage` and shows the state the fake reports,
     with as many swatches as the fake lists; the Network page is left out for Full and
     kept for every other state; Updates picks its text from a fake sources file; Privacy
     words itself from each `--disk-state` answer.
4. **AI page**, with M4's "tier detection and the AI choice at first login". M4 defines
   the detector's output and the command that records a choice; QML tests feed fake
   detector output: no preselection, Off always offered, unknown hardware (Off and Basic
   only), a failing detector (Off and "decide later" only), the detector not run before
   the page is reached and only with `--files-only`, no other AI command run before a
   pick.
5. **Finish:** README screenshots (live and first login), ROADMAP ticked. (KDE's Welcome
   Center is removed in PR #45.)

The Updates page switches to its repository text in the updates plan's step 4, with a
QML test for each text.

## Boot test (`tests/boot/boot-smoke.sh`)

From step 2 the live session opens Welcome at login, which covers the desktop the
current checks measure. The test then (built, except the last item, which needs step 3b's
Look page):

- waits until the guest's boot report (`/usr/lib/vesper/boot-profile`, section `welcome`)
  says the window drew a frame (`Shown=1`) in live mode: no key is needed for that. It keeps
  `welcome-live.png`. The other checks need a picture of the empty desktop, which
  no longer exists at login: Welcome is closed first (below), and only then is
  `baseline.png` taken;
- presses Alt+Right and Alt+Left, which must turn the page: Welcome has the keyboard at login;
- starts `vesper-welcome` again through KRunner, which must leave one window;
- Tab, then Enter on **Install Vesper** (the page's heading has focus; the QML tests fix
  the Tab order), and waits for the guest to report a
  `calamares` process. Calamares runs as root (Debian's `calamares-install-debian` starts
  it with `pkexec`), so the screenshot must show its window, and above Welcome:
  at least 20% of a strip beside Welcome changes, which only the wider installer reaches (30%
  measured, more with window shadows), and at least 1% of the middle of the screen, where Welcome is (14%
  measured; both windows are light, so most pixels stay alike). The guest ends it with `sudo -n pkill -x calamares` (the live user has
  passwordless sudo, which `vesper-install` and Debian's wrapper already use), then
  waits until `vesper-install`'s lock in `$XDG_RUNTIME_DIR` is free again, so the
  wrapper has restored `/etc/fstab`;
- Tab to **Try it first**, Enter, then Tab to **Start using Vesper**, Enter, and takes the baseline of
  the desktop;
- later, starts `vesper-welcome --first-login` through KRunner, moves to the Look page
  with Alt+Right, picks an accent with the keyboard, has the guest confirm
  `vesper-appearance`'s state on the UART, and closes it with Alt+F4. Then
  `vesper-appearance --accent neutral` through KRunner, before the dark-mode step and the
  final screenshot, so their color checks see the default accent.

All of it shares the boot deadline (420 s in CI). If time runs short, the first-login
part moves to the installed-system gate of the updates plan, which also checks that
Welcome opens at the first login of an installed disk and not at the second.

## Risks

- **Focus at login:** KWin gives a new window focus (unless focus-stealing prevention is
  set to its strictest), but another window opening just after takes it. The test fails
  with a clear message when its keys don't reach Welcome. Asking for focus again later
  isn't a way out: KWin refuses that without a token from a user's action.
- **Autostart order:** Plasma 6 starts autostart entries through systemd. In a VM Welcome
  opened up to a second before Plasma's splash closed, and still had the keyboard and its place
  between the panels afterwards.
- **plasma-nm's QML module isn't a public API.** Loaded behind a Loader with a fallback
  ("Open Wi-Fi settings" only), and checked by the hook.
- **Raising through KWin scripting** depends on KWin's script API (`workspace.windowList()`,
  `workspace.activeWindow` in Plasma 6); the hook can't run it, so the boot test opens
  the launcher entry while Welcome is open and checks that no second window appears.
- **The network capture** sees DNS names, not every connection (an address used without
  DNS would pass); good enough for the list's purpose, and said so in the job.
- **Boot-test time:** the extra steps take 64 s (measured against a real Plasma session) in a
  test that shares one deadline: about 335 of its 420 s when the desktop shows up at 60 s.

## Owner decisions (2026-12-21)

1. **Own app**, built from KDE's design, not `plasma-welcome --pages`.
2. **KDE's Welcome Center is removed** from the image.
3. **"Seen" at first show**, as KDE does.
4. **AI left unchosen:** offered in Settings only, no reminder.
5. **Every new user** gets the first-login pages.
6. **Orca** ships in the image.
7. **Privacy:** Discover refreshes Flathub and apt only after the user first opens
   Discover; the installer's GeoIP time-zone lookup is off (the user picks the zone);
   `fwupd` checks only when asked. The statement's wording comes to the owner for
   approval with the PR that adds the page.
8. **Reimplement** from the design; no KDE GPL files are copied.
Also decided: Haruna (video) and Elisa (music) ship as Debian packages; LibreOffice is
not preinstalled, and the Welcome app offers it as a one-click install from Flathub.
Implementation may start before Codex critiques this plan; Codex reviews plan and code
when it can.

## To confirm with the owner

1. **Discover's first refresh (decision 7).** Refreshing only after the user first opens
   Discover has a cost that wasn't spelled out: Discover's notifier is the only thing that
   tells people about updates, so someone who never opens Discover would never hear of
   Debian's or Brave's security fixes. PR #45 only delays the check to 5 minutes after
   login. Recommended: keep it that way, and say so on the Privacy page.
2. **English only** for the first release, the privacy statement included, although the
   installer offers other languages. The texts are wrapped for translation from step 3b, so
   adding languages later doesn't mean touching every page.
