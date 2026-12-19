# Plan: "Welcome to Vesper"

Status: draft, 2026-12-19, for Codex's critique before step 1. Milestone 5: a welcome app
for the live session and the first login after install. KDE's Welcome Center stays off
(`/etc/xdg/plasma-welcomerc`) until this ships.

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
  window on `qml6` and Kirigami, like Vesper Settings, at
  `/usr/share/vesper/welcome/`, started by `/usr/local/bin/vesper-welcome`. No compiled
  code. Taken from KDE's Welcome Center: its modes (live, first login, named pages), its
  footer (Skip or Back, page dots, Next or Finish), its page layout (heading, one
  paragraph, content), its network status from plasma-nm's QML module
  (`org.kde.plasma.networkmanagement`, `NetworkStatus`, loaded with a fallback the way
  KDE's `PlasmaNM.qml` does) and the live installer button. Any file copied from it keeps
  its SPDX header and license.
  - *Why not KDE's hooks:* extra pages come after KDE's tour, so the privacy statement and
    the AI choice would come last, in a window named Welcome Center. `--pages` fixes the
    order, but Vesper's pages would then depend on an internal QML module that can't be
    loaded outside KDE's binary (so not in `qmltestrunner`), and the name and icon stay
    KDE's. Vesper's pages would also show up in KDE's own tour.
  - *What we give up:* KDE's C++ (a settings page inside a page, single-instance, its own
    Wayland app id) and KDE keeping the pages current. None of the pages below needs a
    settings page inside it; each opens one with `kcmshell6`, as Settings does.
- **The app id.** `qml6` windows get the Wayland app id `org.qt-project.qml` (Qt 6.8.2
  takes the reversed organization domain, `qt-project.org`, plus the executable's name,
  `qml`), the same as Settings. PR #32 fixes Settings' icon with a KWin rule on that
  class. Welcome needs its own icon and its own dock entry, so step 1 tries, in order:
  (a) set `Qt.application.domain` before the window exists (a non-visual root that
  creates the window afterwards): the app id would become that domain reversed plus
  `qml` (for example `org.vesper.welcome.qml`, with a desktop file of that name), giving
  Welcome, and later Settings, their own; (b) a KWin rule matching the class and the exact title "Welcome to
  Vesper", placed before Settings' rule. The first that gives the right icon and a
  separate dock entry in a real session wins.
- **One `vesper-welcome` command:** `--live`, `--first-login`, and `--autostart` (picks
  the mode, then exits at once if this user has seen it). Live means `boot=live` on the
  kernel command line (`VESPER_CMDLINE` overrides it in tests), so nothing has to be
  removed from installed systems. One copy at a time (`flock`, as `vesper-install`).
- **When it shows:** `/etc/xdg/autostart/vesper-welcome.desktop` runs
  `vesper-welcome --autostart` at every login, after the panels
  (`X-KDE-autostart-phase=2`, `OnlyShowIn=KDE`). It shows once per user: in the live
  session at each boot (the live home is in RAM), and at each user's first login on an
  installed system, including users added later.
- **How "seen" is stored:** `~/.config/vesper-welcomerc`, `[General] Shown=1`, written
  with `kwriteconfig6` just before the window opens, as KDE's daemon does. A page that
  fails can't then trap a user in it at every login. Deleting the file shows it again.
- **How to reopen it:** "Welcome to Vesper" in the launcher (keywords: welcome, tour,
  install, getting started), in the live session too. Reopened, it shows every page,
  including the Network page when online.
- **Commands are fixed strings**, run as in Settings (Plasma's executable engine); nothing
  typed reaches them, and accent names come from `vesper-appearance --list`.

## Pages

Each page: a heading, one or two short paragraphs, at most two buttons. English only, as
Settings is today.

### Live session (`--live`)

1. **Try or install.** "Welcome to Vesper. You're running it from the USB stick: try it,
   or install it on this computer." **Install Vesper** (the same launcher as the desktop
   icon, `calamares-install-debian.desktop`, which runs `vesper-install`) and **Keep
   trying** (next page). The window stays open behind the installer. If the launcher is
   missing, the button is hidden and the page says how to use the desktop icon.
2. **Network and offline.** Connection status from plasma-nm (live, not a one-off check),
   and **Wi-Fi & Network settings** (`kcmshell6 kcm_networkmanagement`). Then what works
   offline: installing Vesper, every preinstalled app, the launcher and Settings; and what
   needs the internet: Discover and Flathub, updates, the web. Changes made in the live
   session are lost at shutdown. **Finish** closes it.

No AI page, no appearance page and no app store page in the live session (M4: nothing AI
runs there).

### First login after install (`--first-login`)

1. **Welcome.** "Welcome to Vesper", one line on what it is, and that every step can be
   changed later in Settings.
2. **Privacy.** What Vesper does: no telemetry or usage data; the firewall blocks incoming
   connections; AppArmor; whether this disk is encrypted (read from the system: an
   encrypted root or not); AI off until chosen. What goes to the network and when: update
   checks (apt's daily timer and Discover: Debian, Brave, Flathub), the clock (time servers), Brave's own
   services as Brave documents them, Flathub when the user browses apps. Each claim is
   one entry in `claims` in `Privacy.qml` and has a matching check in the build hook
   (below), so the page can't say what the image doesn't do.
3. **Network** (only when not fully connected when the page list is built): the live
   session's page 2 without the live-only lines.
4. **Look.** Light and Dark as two preview cards, and the five accents as named
   swatches; picking one applies it at once (`vesper-appearance --mode`, `--accent`), and
   the window follows. The current state comes from `vesper-appearance` (light and
   Neutral on a new account).
5. **AI** (lands with M4, step 4 below). The tiers this computer can run, from
   `vesper-ai-tier`, each with what it does, its download and its disk space, and **Off**
   as an equal card. Nothing is preselected. **Next** without a choice is allowed and
   keeps AI unchosen (nothing runs, Settings asks later). Choosing a tier records it
   through M4's command; the download waits for the network and the page says so. On an
   unencrypted disk the page says the AI index is as readable as the files. If the choice
   was already made (another user, or Settings), the page shows it and points to Settings.
   Welcome only shows and records; tiers, downloads and state belong to M4.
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

## Offline, AI off, accessibility, design

- **Offline:** every page works with no network. Nothing is fetched: no remote images,
  no web requests, links open only when clicked. A check fails the build on
  `XMLHttpRequest` or `http(s)://` in the QML outside an allowlist of clickable links.
- **AI off:** with AI off or unchosen, every page works the same and no AI process runs.
  Before a choice, only the detector runs (it reads `/proc` and `/sys`, no model).
- **Keyboard:** everything reachable with Tab and Shift+Tab, Space and Enter activate;
  Alt+Right and Alt+Left move between pages (not plain arrows as in KDE's footer: those
  belong to the accent and tier choices); on a page change focus moves to its heading.
  Escape does nothing, so a key press can't skip the first login.
- **Screen reader:** every control has `Accessible.name`; swatches and tier cards are
  radio buttons with names ("Sage, selected"); headings use the heading role. Checked by
  a QML test that walks every page. Orca isn't in the image today (an open question).
- **Contrast and color:** colors come from the Vesper color schemes (Kirigami.Theme),
  which `make gen` already checks at 4.5:1. Preview cards and swatches come from
  `Tokens.qml`, generated from `design/tokens.json` like the launcher's; the generator
  refuses a text pair under 4.5:1 or a swatch outline under 3:1. Selection is never shown
  by color alone (a check mark and the accessible name).
- **Light and dark:** follows the color scheme, including a change made on the Look page.
- **Motion:** only Kirigami's durations, so turning animations off in Plasma turns them
  off here.
- **Size:** 40 by 32 grid units, at least 24 by 26, so it fits a 1280x720 screen at 125%
  with the top bar and dock.

## Steps (one PR each)

1. **The window, no autostart.** `vesper-welcome`, `Main.qml` (modes, page list, footer,
   keyboard), `Tokens.qml` from `tools/gen/welcome.py`, the launcher entry, the app-id
   choice above, package list additions, and `0450-vesper-welcome.hook.chroot`.
   Tests: `tests/welcome_test.sh` (the command: modes from a fake command line, `Shown`
   written once, `--autostart` exits when shown, forced modes ignore it, a second copy
   exits; desktop files' keys; the app id or KWin rule matches the desktop file);
   `tests/welcome_qml_test.sh` with `tests/welcome_qml/` (qmltestrunner, offscreen, in
   CI's settings-qml job with `VESPER_REQUIRE_QML_TESTS=1`: page lists per mode, footer
   at first and last page, Alt+arrows, focus on headings, every control named).
2. **Live pages and autostart in the live session.** Try or install, Network and offline.
   The hook checks the installer launcher and `vesper-install`, plasma-nm's QML module, and
   loads Main.qml offscreen in live mode. Boot test: see below.
3. **First-login pages, without AI.** Welcome, Privacy, Network, Look, Apps, Updates,
   Tour; autostart on installed systems. The hook checks each privacy claim (ufw enabled
   and denying incoming, AppArmor enabled, no `popularity-contest`, KDE's usage-data
   feedback left at its default, off, `plasma-welcomerc` still off), and loads Main.qml
   in first-login mode. QML tests with fakes on `PATH`: Look sends `--accent sage` and
   shows the state the fake reports; Network is left out when the fake status is
   connected; Updates picks its text from a fake sources file. Checked by hand once in QEMU on an installed disk: shown at
   first login, not at the second, shown for a second user.
4. **AI page**, with M4's "tier detection and the AI choice at first login". M4 defines
   the detector's output and the command that records a choice; QML tests feed fake
   detector output: no preselection, Off always offered, unknown hardware (Off and Basic
   only), a failing detector (Off and "decide later" only), no AI command run before a
   pick.
5. **KDE's Welcome Center:** removed or kept reachable (owner's decision); README (what
   works, two screenshots: live and first login), ROADMAP ticked.

The Updates page switches to its repository text in the updates plan's step 4, with a
QML test for each text.

## Boot test (`tests/boot/boot-smoke.sh`)

From step 2 the live session opens Welcome at login, which covers the desktop the
current checks measure. The test then:

- waits for the window (a guest observer reports `vesper-welcome --live` on the UART,
  plus a screenshot that differs from the settled desktop) and keeps `welcome-live.png`;
- presses Enter on **Install Vesper** (it has focus) and waits for the guest to report a
  `calamares` process, keeps `welcome-installer.png`, then ends Calamares from the guest
  (`pkill`, through KRunner as the test already does);
- Tab to **Keep trying**, Enter, then **Finish**, and checks that desktop recovery
  passes as after the launcher;
- later in the run, starts `vesper-welcome --first-login` through KRunner, moves to the
  Look page with Alt+Right, picks an accent with the keyboard, and has the guest confirm
  `vesper-appearance`'s state on the UART before the existing dark-mode step; Alt+F4.

All of it shares the boot deadline (420 s in CI). If time runs short, the first-login
part moves to the installed-system gate of the updates plan, which also checks that
Welcome opens at the first login of an installed disk and not at the second.

## Risks

- **Focus at login:** KWin may not focus a window opened during startup, and the boot
  test needs focus for its keys. Checked in step 2; if so, the window asks for
  activation once shown, and the test fails with a clear message when its keys don't
  reach the window.
- **Autostart order:** Plasma 6 starts autostart entries through systemd; whether
  `X-KDE-autostart-phase` still orders Welcome after the panels is checked in step 2.
- **plasma-nm's QML module isn't a public API.** Loaded behind a Loader with a fallback
  ("Open Wi-Fi settings" only), and checked by the hook, as KDE's own page does.
- **The app id:** if neither (a) nor (b) works, Welcome and Settings share a dock entry;
  the fallback is a small PySide6 host (in trixie, 6.8.2) that sets the desktop file name,
  for both apps. Not planned unless needed.
- **Privacy claims drifting:** each claim has a check in the hook.
- **Boot-test time:** the extra steps add about 60 s to a test that already shares one
  deadline.
- **License:** files copied from KDE's Welcome Center stay GPL while Vesper's license is
  open; kept few and marked.

## Open questions for the owner

1. **Own app instead of KDE's hooks.** The roadmap says "built from the core of KDE's
   Welcome Center". This plan builds a Vesper app from its design and parts, not
   KDE's binary with distro pages. Confirm, or choose `plasma-welcome --pages` (KDE's
   name, icon and window; Vesper's order).
2. **KDE's Welcome Center afterwards:** remove the package (trixie's `plasma-desktop` lists
   it, most likely as a Recommends: to confirm) or keep it in the launcher next to Vesper's.
3. **"Seen":** at first show (suggested, as KDE does) or only on Finish.
4. **AI left unchosen:** Settings only (suggested), or one reminder later.
5. **Every new user** gets the first-login pages (suggested), or only the first account.
6. **Orca** (screen reader) in the image, so the live session can be used without sight.
7. **Privacy wording:** the statement is the project's promise; the owner approves the
   text, and whether the website repeats it.
