# Plan: "Welcome to Vesper"

Status: draft v2, 2026-12-19, revised after a critique standing in for Codex's (Codex was
at its usage limit). Milestone 5: a welcome app for the live session and the first login
after install. KDE's Welcome Center stays off (`/etc/xdg/plasma-welcomerc`) until this
ships.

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
  started by `/usr/local/bin/vesper-welcome`. No compiled code. Taken from KDE's Welcome
  Center as design, written anew: its modes (live, first login), its footer (Skip or
  Back, page dots, Next or Finish), its page layout (heading, one paragraph, content), its
  use of plasma-nm's QML module (`org.kde.plasma.networkmanagement`, `NetworkStatus`,
  behind a Loader with a fallback) and the live installer button. No KDE file is copied
  unless the owner agrees (open question 8).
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
  root `Kirigami.ApplicationWindow` has `visible: false`, and `Component.onCompleted` sets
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
  second launch doesn't start a second window: it raises the first through KWin's
  scripting interface (`dbus-send` to `org.kde.KWin /Scripting`, a short script that
  activates the window whose class is `org.vesper.welcome.qml`), and exits.
- **When it shows:** `/etc/xdg/autostart/vesper-welcome.desktop` runs
  `vesper-welcome --autostart` at every login (`OnlyShowIn=KDE`). It shows once per
  user: in the live session at each boot (the live home is in RAM), and at each user's
  first login on an installed system, including users added later.
- **How "seen" is stored:** `~/.config/vesper-welcomerc`, `[General] Shown=1`, written
  with `kwriteconfig6` just before the window opens, as KDE's daemon does. A page that
  fails can't then trap a user in it at every login. Deleting the file shows it again.
- **How to reopen it:** "Welcome to Vesper" in the launcher (keywords: welcome, tour,
  install, getting started), in the live session too. Reopened, it shows every page,
  including the Network page when connected.
- **Commands are fixed strings**, run as in Settings (Plasma's executable engine); nothing
  typed reaches them. Accent names come from `vesper-appearance --list`, and each must
  match `^[a-z]+$` before it is used; the number of swatches is the number of names.

## Pages

Each page: a heading, one or two short paragraphs, at most two buttons. English only, as
Settings is today.

### Live session

1. **Try or install.** "Welcome to Vesper. You're running it from the USB stick: try it,
   or install it on this computer." **Install Vesper** (the same launcher as the desktop
   icon, `calamares-install-debian.desktop`, which runs `vesper-install`) and **Keep
   trying** (next page). The installer opens above Welcome, which stays open. If the
   launcher is missing, the button is hidden and the page points to the desktop icon.
2. **Network and offline.** Connection state from plasma-nm, updated live, and **Wi-Fi &
   Network settings** (`kcmshell6 kcm_networkmanagement`). Then what works offline:
   installing Vesper, every preinstalled app, the launcher and Settings; and what needs
   the internet: Discover and Flathub, updates, the web. Changes made in the live session
   are lost at shutdown. **Finish** closes it.

No AI page, no appearance page and no app store page in the live session (M4: nothing AI
runs there).

### First login after install

1. **Welcome.** "Welcome to Vesper", one line on what it is, and that every step can be
   changed later in Settings.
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
   equal card. Nothing is preselected. **Next** without a choice is allowed and keeps AI
   unchosen (nothing runs, Settings asks later). Choosing a tier records it through M4's
   command; M4 then checks the GPU backend and downloads when there is a network, and the
   page says so. On an unencrypted disk the page says the AI index is as readable as the
   files. If the choice was already made (another user, or Settings), the page shows it
   and points to Settings. Welcome only shows and records; tiers, downloads and state
   belong to M4.
6. **Apps.** Discover is the app store, with Flathub; what's preinstalled; installing
   needs the internet. **Open Discover**.
7. **Updates.** Until the Vesper repository exists (`docs/plans/updates.md`): Debian's,
   Brave's and Flathub's updates come through Discover; Vesper's own parts update by
   reinstalling from a newer ISO (the README's wording). Once
   `/etc/apt/sources.list.d/vesper.sources` exists: everything updates in Discover,
   installed at the next restart; the security-updates sentence follows the owner's
   decision in the updates plan.
8. **Tour.** The launcher (Meta, or the dock's first button; search apps, files and
   settings), the dock, the top bar (tray and clock), Settings (**Open Settings** runs
   `vesper-settings`) and File Search. **Finish** closes it.

### The privacy statement

What Vesper does: no telemetry or usage data; the firewall blocks incoming connections;
AppArmor is on; whether this computer's disk is encrypted (below); AI off until chosen.

What goes to the network without the user asking, as the image ships today (checked in
the Debian packages, 2026-12-19):

| What | When | Where |
|---|---|---|
| apt's daily update check (`apt-daily.timer`) | daily | Debian's mirrors and security server, Brave's apt repository |
| Discover's update notifier (`/etc/xdg/autostart/org.kde.discover.notifier.desktop`, from `plasma-discover`, with its PackageKit and Flatpak plugins) | at login, then periodically | the same apt sources through PackageKit, and Flathub |
| Clock (`systemd-timesyncd`) | when a network comes up | Debian's NTP pool |
| Firmware metadata (`fwupd`, if `plasma-discover`'s Recommends bring it in) | to confirm in step 3 | the LVFS |
| Live session only: the installer's time-zone guess (Calamares' default `locale.conf`, which Debian doesn't override: `geoip.kde.org`) | when the installer opens | KDE's GeoIP server |
| After an AI choice (M4) | when the model downloads | the manifest's mirrors |

And when the user asks: Brave (its own services, as Brave documents them), Discover when
browsing, any link they open. There is no connectivity check: Debian's
`network-manager-config-connectivity-debian` is a separate package that Vesper doesn't
install, and the build fails if it or any NetworkManager `[connectivity]` URI is present.

The rows are one list, `claims` in `Privacy.qml`. They are kept true three ways:

- **Build hook** (`0450`): the files behind each row exist (the timers, the notifier's
  autostart file, timesyncd), the connectivity package is absent, no
  `popularity-contest`, KDE's usage-data feedback is left at its default (off),
  `plasma-welcomerc` is still off. `0100-privacy` stops hiding failures: `systemctl
  enable ufw` and `apparmor` only write symlinks and work in the chroot, so their
  `|| true` goes, and the hook checks the symlinks and `ENABLED=yes` in `ufw.conf`.
- **Runtime, in the boot test:** the guest reports `sudo -n ufw status` ("Status: active")
  and `aa-enabled` ("Yes") on the UART.
- **Network capture:** a second QEMU boot of the same ISO, with user-mode networking and
  `-object filter-dump`, logs in, sits idle for 10 minutes, and fails on any DNS name
  queried that isn't covered by a row (patterns kept with `claims`). It runs as its own CI
  job beside the boot test, which stays offline (`-nic none`, so it also shows the live
  pages work offline). An omission from the list then fails CI instead of shipping.

### Disk encryption

`vesper-welcome --disk-state` prints `encrypted`, `partly` or `unencrypted` (or
`unknown`), and the page words itself from that. For `/`, `$HOME` and each active swap
device that isn't zram: `findmnt -nvo SOURCE -T PATH` (`-v` drops the `[/@]` btrfs
subvolume suffix; `btrfs-progs` and `snapper` are in the image), then
`lsblk -nso TYPE SOURCE`, which lists the device and every device under it; `crypt`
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
  belong to the accent and tier choices); on a page change focus moves to its heading.
  Escape does nothing, so a key press can't skip the first login.
- **Screen reader:** every control has `Accessible.name`; swatches and tier cards are
  radio buttons with names ("Sage, selected"); headings use the heading role. Checked by
  a QML test that walks every page. Orca isn't in the image today (an open question).
- **Contrast and color:** colors come from the Vesper color schemes (Kirigami.Theme),
  which `make gen` already checks at 4.5:1. Preview cards and swatches come from a
  `Tokens.qml` written by the launcher's generator (`tools/gen/launcher.py`, extended
  with the accent colors and a second output in `/usr/share/vesper/welcome/`), not a new
  generator; it refuses a text pair under 4.5:1 or a swatch outline under 3:1. Selection
  is never shown by color alone (a check mark and the accessible name).
- **Light and dark:** follows the color scheme, including a change made on the Look page.
- **Motion:** only Kirigami's durations, so turning animations off in Plasma turns them
  off here.
- **Size:** 36 by 30 grid units, clamped to 90% of `Screen.desktopAvailableWidth` and
  `Screen.desktopAvailableHeight`; at least 22 by 20. On 1280x720 at 125% (1024x576
  logical, less the top bar and dock) the window is about 920 by 410 and each page
  scrolls. A QML test loads every page at 920 by 410 and checks that the footer and the
  page's buttons stay inside the window.

## Steps (one PR each, each updating the README with what it ships)

1. **The window, no autostart.** `vesper-welcome`, `Main.qml` (modes, page list, footer,
   keyboard, the app id), `Tokens.qml`, the launcher entry, package list additions, and
   `0450-vesper-welcome.hook.chroot` (files, programs and QML modules; Main.qml loaded
   offscreen with `timeout`, as `0420` does, since the chroot has no system bus for
   plasma-nm). Tests:
   - `tests/welcome_test.sh`: modes from a fake command line; no arguments never reads
     or writes `Shown`; `--autostart` writes it once and exits when it is set; a second
     copy calls the fake `dbus-send` to raise the first and exits; accent names that fail
     `^[a-z]+$` are dropped; the desktop files' keys; the app id, as `settings_test.sh`'s
     `test_app_id`: the domain set once, reversed plus `.qml`, equals the desktop file's
     name, and the window stays hidden until the domain is set.
   - `tests/welcome_qml_test.sh` with `tests/welcome_qml/` (qmltestrunner, offscreen, in
     CI's settings-qml job with `VESPER_REQUIRE_QML_TESTS=1`, a fake
     `org.kde.plasma.networkmanagement` module on the import path): page lists per mode
     and per network state; footer at first and last page; Alt+arrows; focus on headings;
     every control named; the small-window check above.
2. **Live pages and autostart.** Try or install, Network and offline. In this step
   `--autostart` shows Welcome only in the live session and exits at once otherwise, so an
   install made from this step's ISO shows nothing; tested in `welcome_test.sh`. The hook
   also checks the installer launcher, `vesper-install` and plasma-nm's QML module, and
   loads Main.qml in live mode. Boot test: see below.
3. **First-login pages, without AI.** Welcome, Privacy, Network, Look, Apps, Updates,
   Tour; `--autostart` on installed systems; `--disk-state`. The privacy checks above:
   the hook, `0100-privacy` without `|| true`, the UART checks and the network-capture
   job. QML tests with fakes on `PATH`: Look sends `--accent sage` and shows the state the
   fake reports, with as many swatches as the fake lists; the Network page is left out for
   Full and kept for every other state; Updates picks its text from a fake sources file;
   Privacy words itself from each `--disk-state` answer. Checked by hand once in QEMU on
   an installed disk: shown at first login, not at the second, shown for a second user.
4. **AI page**, with M4's "tier detection and the AI choice at first login". M4 defines
   the detector's output and the command that records a choice; QML tests feed fake
   detector output: no preselection, Off always offered, unknown hardware (Off and Basic
   only), a failing detector (Off and "decide later" only), the detector not run before
   the page is reached and only with `--files-only`, no other AI command run before a
   pick.
5. **KDE's Welcome Center:** removed or kept reachable (owner's decision); README
   screenshots (live and first login), ROADMAP ticked.

The Updates page switches to its repository text in the updates plan's step 4, with a
QML test for each text.

## Boot test (`tests/boot/boot-smoke.sh`)

From step 2 the live session opens Welcome at login, which covers the desktop the
current checks measure. The test then:

- waits for the window (a guest observer reports `vesper-welcome` running in live mode
  on the UART, and a screenshot differs from the settled desktop) and keeps
  `welcome-live.png`;
- presses Enter on **Install Vesper** (it has focus) and waits for the guest to report a
  `calamares` process. Calamares runs as root (Debian's `calamares-install-debian` starts
  it with `pkexec`), so the screenshot must show its window above Welcome
  (`welcome-installer.png` differs from `welcome-live.png` over at least the installer's
  size), and the guest ends it with `sudo -n pkill -x calamares` (the live user has
  passwordless sudo, which `vesper-install` and Debian's wrapper already use), then
  waits until `vesper-install`'s lock in `$XDG_RUNTIME_DIR` is free again, so the
  wrapper has restored `/etc/fstab`;
- Tab to **Keep trying**, Enter, then **Finish**, and checks that desktop recovery
  passes as after the launcher;
- reports `sudo -n ufw status` and `aa-enabled` on the UART (privacy, above);
- later, starts `vesper-welcome --first-login` through KRunner, moves to the Look page
  with Alt+Right, picks an accent with the keyboard, has the guest confirm
  `vesper-appearance`'s state on the UART, and closes it with Alt+F4. Then
  `vesper-appearance --accent neutral` through KRunner, before the dark-mode step and the
  final screenshot, so their color checks see the default accent.

All of it shares the boot deadline (420 s in CI). If time runs short, the first-login
part moves to the installed-system gate of the updates plan, which also checks that
Welcome opens at the first login of an installed disk and not at the second.

## Risks

- **Focus at login:** KWin may not focus a window opened during startup, and the boot
  test needs focus for its keys. Checked in step 2; if so, the window asks for
  activation once shown, and the test fails with a clear message when its keys don't
  reach the window.
- **Autostart order:** Plasma 6 starts autostart entries through systemd, so Welcome may
  appear before the panels; checked in step 2.
- **plasma-nm's QML module isn't a public API.** Loaded behind a Loader with a fallback
  ("Open Wi-Fi settings" only), and checked by the hook.
- **Raising through KWin scripting** depends on KWin's script API (`workspace.windowList()`,
  `workspace.activeWindow` in Plasma 6); the hook can't run it, so the boot test opens
  the launcher entry while Welcome is open and checks that no second window appears.
- **The network capture** sees DNS names, not every connection (an address used without
  DNS would pass); good enough for the list's purpose, and said so in the job.
- **Boot-test time:** the extra steps add about 60 s to a test that already shares one
  deadline.

## Open questions for the owner

1. **Own app instead of KDE's hooks.** The roadmap says "built from the core of KDE's
   Welcome Center". This plan builds a Vesper app from its design, not KDE's binary with
   distro pages. Confirm, or choose `plasma-welcome --pages` (KDE's name, icon and window;
   Vesper's order).
2. **KDE's Welcome Center afterwards:** remove the package (trixie's `plasma-desktop` lists
   it, most likely as a Recommends: to confirm) or keep it in the launcher next to Vesper's.
3. **"Seen":** at first show (suggested, as KDE does) or only on Finish.
4. **AI left unchosen:** Settings only (suggested), or one reminder later.
5. **Every new user** gets the first-login pages (suggested), or only the first account.
6. **Orca** (screen reader) in the image, so the live session can be used without sight.
7. **Privacy wording:** the statement is the project's promise; the owner approves the
   text, and whether the website repeats it. Its table follows from it:
   - keep Discover's notifier refreshing Flathub and the apt sources at login, or start
     it only once the user has opened Discover;
   - keep or turn off the installer's GeoIP time-zone guess (`geoip.kde.org`) in the
     live session;
   - keep `fwupd` if it is in the image, and whether it refreshes by itself.
8. **Copying KDE's GPL files.** Reimplementing from the design (suggested) keeps
   Vesper's license open; copying pages (`GPL-2.0-only OR GPL-3.0-only OR
   LicenseRef-KDE-Accepted-GPL`) would make those files GPL whatever Vesper chooses.
