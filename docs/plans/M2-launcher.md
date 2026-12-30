# Plan: Milestone 2, launcher and search

Status: v2, revised after Codex's review against the Plasma 6.3.6 and KF6 6.13 sources. Visual target: `docs/PROTOTYPE-SPEC.md` section 3.
Facts are from the Plasma 6.3.6 source that trixie ships.

## Goal

The dock's first button (and the Meta key) opens a Vesper launcher that matches the
prototype: a centered panel over a dimmed screen, with a search field, category chips and
an app grid. Typing switches to a results list of apps, files, settings and actions from
KRunner, with files from Baloo. It works with AI off; no AI row in M2.

Roadmap items: launcher widget, wired to Baloo and KRunner, search latency measured on a
real home folder.

## Approach: a QML plasmoid on Plasma's own models, no C++

`org.vesper.launcher`, a Plasma applet in `/usr/share/plasma/plasmoids/`, replaces Kickoff
in the dock. All of it is QML. The models come from Plasma's `org.kde.plasma.private.kicker`
module (in `plasma-workspace`, already installed), the same one Kickoff, Kicker and the
Application Dashboard use:

| Need | From |
|---|---|
| Full-screen window with the scrim, keyboard focus, closes on focus loss | `Kicker.DashboardWindow` (Application Dashboard uses it) |
| All apps, A to Z, deduplicated, and KDE's categories | `Kicker.RootModel` as Kickoff sets it up: `showAllApps: true`, `showAllAppsCategorized: false`, recent apps/docs, power/session and favorites placeholder off. Its first row is the all-apps list; the other rows are categories. (`AppsModel.entryPath` is a constructor argument, not settable from QML.) |
| Search results | `Kicker.RunnerModel` with `mergeResults: true`: one merged child, `modelForRow(0)`, rows triggered with `trigger(row, "", null)`; roles `display`, `decoration`, `description`, `group` (localized runner category) |
| User name and picture for the footer | `org.kde.coreaddons` `KUser` |
| Power button (log out / restart / shut down chooser) | `org.kde.plasma.private.sessions` `SessionManagement.requestLogoutPrompt()` |
| Top bar button | `org.kde.plasma.workspace.dbus` `SessionBus.asyncCall` (in `plasma-workspace`) |

`metadata.json` declares `"X-Plasma-Provides": ["org.kde.plasma.launchermenu"]`, which is
how plasmashell routes the Meta key and `activateLauncherMenu` to a launcher applet.

Risk: `private.kicker` is a private API. Third-party launchers use it widely, and trixie
holds Plasma at 6.3, but a backport could change it. The build hook checks the types we
use exist (see Tests), so a change fails the build instead of shipping a broken dock.

## Behaviour (from the prototype, adapted)

- **Open/close:** dock button and Meta toggle it. Esc, a click on the dimmed area, or
  running an item closes it. Opening clears the query and selection, keeps the chip.
- **Panel:** 760 px wide (less on small screens: `min(760, screen - 64)`), 120 px from
  the top, radius 22, solid panel color, 1 px border, drawn shadow. Scrim from the tokens.
- **Search field:** accent search icon, placeholder "Search apps, files, settings…", an
  `esc` keycap on the right. Autofocused.
- **Grid mode (empty query):** chips All apps, Productivity, Developing, Multimedia, Games,
  Social; 6 columns; real app icons (not letters); selected tile tinted with the accent at
  0.24. Footer: user picture and name on the left; on the right a Files button (Dolphin)
  and a Power button. The prototype's "list view" button is dropped (it does nothing).
- **Chips are KDE's own app categories** ("All apps", then Development, Graphics,
  Internet, Office, System, Utilities and so on, only those with apps, in the user's
  language), in one row that scrolls if needed. Codex's review showed the category rows
  carry only a translated name and an icon, so the prototype's five fixed chips
  (Productivity, Developing, ...) would need either matching translated names (breaks in
  other languages) or a C++ helper. KDE's categories are correct for every app, including
  Flatpaks installed later. Owner chose KDE's categories (2026-12-10).
- **List mode (query):** up to 7 rows (display and keyboard both capped; KRunner's limit is
  only advisory), each with icon, title, subtitle and, on the right, the runner's category
  as KRunner names it (Applications, System Settings, Files, ...), instead of the
  prototype's App/Setting/File/Action, which the model doesn't provide. Footer: "↑ ↓ to
  move · Enter to open" and "N results · X ms".
  Runners (an explicit list; an empty list would allow every enabled runner):
  `krunner_services` (apps), `krunner_systemsettings` (KDE settings pages), `baloosearch`
  (files; KRunner asks it only from 3 characters), `calculator`, `krunner_sessions` and
  `krunner_powerdevil` (actions). Order: KRunner's merged ranking.
- **Empty state:** `No matches for "<q>"`, once every source has answered.
- **Slow sources (#125):** rows are shown and can be opened as they arrive. With a source that
  is still at work KRunner hands out the first rows after 250 ms, then what comes later. The
  selection stays on its result, also when a later one lands above it. KRunner shares its few
  rows out among the categories, so a late one can take the selected result's row; the launcher
  then asks for all rows until the text changes, and the result is back (late files may then
  stay out of sight: a list that keeps still is better than one that jumps). A chosen result
  that can't be shown any more leaves nothing selected, and Enter does nothing. A space before
  or after the text changes nothing. "Searching…" appears after 120 ms, in the list while it is
  empty and in the footer after that.
- **Keyboard:** handled in the search field, because `DashboardWindow.keyEventProxy` does
  not forward arrows, Enter or Tab. Enter runs the selection, only if the results belong to
  the current text (no stale match after fast typing) and there is one, or as soon as there
  is; grid: arrows move (Up/Down a row), clamped; list: Up/Down with wrap; Left/Right stay
  with the text caret while there is text; input methods (composition) are left alone.
  Typing resets the selection; hovering selects. Esc closes at once (Plasma's dashboard
  clears the text on the first Esc; the prototype closes).
- **Window:** one `DashboardWindow` (full screen on the dock's output, scrim as its
  background), `visualParent` the dock button, one `toggle()` shared by the button and
  `Plasmoid.activated` (Meta). It does not close on focus loss by itself, so the launcher
  closes when the window stops being active, on a click outside the panel, and on Esc. The
  field gets focus on every open; when it closes, KWin picks the window to focus (normally
  the previous one; with focus-follows-mouse settings, the one under the pointer).
- **Multiple screens:** the window opens on the output of the dock that owns it. Vesper has
  one dock (on the primary screen), so Meta opens the launcher there. A launcher per
  screen is out of scope.
- **Colors:** from the active scheme (Kirigami theme), so light/dark and the accent follow
  `vesper-appearance` with no extra code.

## Top bar search button

The prototype also has a search icon in the top bar. A tiny second applet
(`org.vesper.searchbutton`, QML) calls `org.kde.PlasmaShell.activateLauncherMenu()` on
`/PlasmaShell` at `org.kde.plasmashell` with the workspace D-Bus QML module (no
subprocess). Plasmashell routes it, like Meta, to the launcher applet on the active output,
falling back to any output; the dock's launcher is the only provider in our layout. It also takes
the bar's background away and, on wallpapers other than Vesper's, draws a veil behind the bar's
widgets instead (`docs/DESIGN.md`).

## Privacy

- No recent apps or recent documents in the launcher.
- KRunner keeps a history of queries whose results were opened (up to 50). For Kicker's
  models it goes to `~/.local/state/plasmashellstaterc`, group `[KickerRunnerManager]`,
  key `History` (KRunner itself uses `~/.local/share/krunnerstaterc`). The launcher turns
  it off for its own runner manager (`runnerManager.historyEnabled = false` on the merged
  child), so nothing typed in the launcher is stored. Checked in the VM: neither file
  gained a query after opening results.
- Debug logs: Baloo's query parser logs the whole search text with plain `qDebug()` for
  some queries (for example one starting with ":"), and Plasma's output goes to the
  journal. Vesper's `/etc/xdg/QtProject/qtlogging.ini` turns uncategorized debug output
  off for all Qt apps (users can override it). KRunner's own debug category, which can
  print job ids containing the query, is off unless a user turns it on.
- Known gap (as in Kickoff): KRunner's run() also counts launches per match id and saves
  them every 5 launches in `~/.local/state/plasmashellstaterc` (`[KickerRunnerManager]`
  `LaunchCounts`). For file results the id is the file's URL, so paths of opened files
  are kept there, locally, next to Baloo's own index of the same paths. The query text is
  not, except that a calculator result's id may be its expression (not verified for
  Plasma 6.3.6). KRunner has no switch for it. Owner accepted this (2026-12-10).
- File results come from Baloo, so they follow its settings: indexing off means no file
  results; files in excluded folders are not indexed (checked in the VM). A folder
  excluded after its files were indexed can still show results until Baloo has removed
  them from its index (KRunner's Baloo runner does not recheck the exclusions). Debian ships Baloo with
  indexing off; Vesper's `/etc/xdg/baloofilerc` turns it on for file names only, not
  contents (found in the VM: without it, file search found nothing). Users can change it
  in System Settings. Owner confirmed (2026-12-10), with an easy way to turn it off: the
  File Search tile in Vesper Settings.
- Screenshots and benchmarks use synthetic files; benchmark output records only timings.

## Measuring latency (roadmap item)

- In the launcher: time from the keystroke to the first visible result and to
  `queryFinished` (which carries no query id and also fires when the text is cleared, so
  timings are matched to the text they belong to). The footer shows the result count and
  the time to the end of the query; with `QT_LOGGING_RULES="qml.debug=true"` both timings
  and the result count (never the text) are also logged. The first-result time is
  approximate: while KRunner replaces rows, an old row can briefly count. Enter pressed
  before the query finishes runs the first match when it does; a click on a row from an
  earlier query does nothing (the row it showed is about to be replaced).
- `tools/bench/search-bench.sh`, for the owner's laptop: times the Baloo runner over D-Bus
  (`org.kde.runners.baloo`, `/runner`, `Match`; the apps runner is in-process and has no
  D-Bus endpoint), cold (after `balooctl6` restarts) and warm, over a fixed query list, and
  prints aggregates only. Results go in this plan.

## Layout and files

- Since 2026-12-23 both applets are the package `vesper-launcher` (`src/vesper-launcher`).
- `src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.launcher/`
  (`metadata.json`, `contents/ui/main.qml`, `LauncherPanel.qml`, `AppGrid.qml`,
  `ResultsList.qml`, `Footer.qml`, `contents/config/main.xml`)
- `.../org.vesper.searchbutton/`
- `tools/gen/lookandfeel.py`: dock uses `org.vesper.launcher` instead of Kickoff; top bar
  gets the search button before the tray.
- Sizes and colors that are not in the scheme (radii, scrim, panel width) come from
  `design/tokens.json` through a generated `contents/ui/Tokens.qml` (`make gen`).
- `config/hooks/live/0430-vesper-launcher.hook.chroot`: checks below.

## Tests

- **Static (`tests/shell/launcher_test.sh`, Codex):** metadata (id, provides launchermenu, API
  version), imports limited to modules we ship, the explicit runners list, recent
  apps/docs off, history off, the 7-row cap, generated Tokens.qml matches the tokens.
  `tests/shell/gen_test.sh` (which pins both panels' widget lists) updated: the launcher first
  in the dock, the search button in the top bar, no Kickoff.
- **Build hook:** `private/kicker` (with the types we use, checked in its `qmltypes` or by
  loading a tiny QML file offscreen that instantiates `AppsModel` and `RunnerModel`),
  `coreaddons`, `private/sessions` and the runners' plugins are present; the plasmoid
  files are installed.
- **CI boot test:** press Meta in the booted live ISO, screenshot; type a query,
  screenshot. Added to the existing boot-smoke screenshots.
- **VM, on a real KWin Wayland session, before the PR is ready:** first keystroke lands
  in the field; Meta opens and a second Meta closes; focus goes back to the previous
  window; Enter after fast edits opens the right result; clicks inside the panel keep it
  open and on the scrim close it; a short screen (1280x720) with enough apps to scroll; a
  seeded included and excluded file (only the included one is found); Power opens the
  chooser; neither `krunnerstaterc` nor `plasmashellstaterc` has launcher queries; light/dark and an accent. Two screens
  with different scales and unplugging one: checked if the VM allows, otherwise noted.

## Out of scope

AI row and AI note (M4), our own index (M3), the "Search and index" settings page (M3),
dock icon-size setting, a launcher per screen.

## Existing users

The layout script runs for new profiles only (first login, or when a user reapplies the
global theme's layout). The live session and every fresh install start new profiles; there
are no installs to migrate yet. Later updates that change the layout will need a Plasma
update script; noted for M5.

## Open questions for the owner

1. ~~Chips~~: decided 2026-12-10, KDE's own categories.
2. Keep Kickoff reachable (right-click "Alternatives" on the button)? Recommendation: yes,
   Plasma offers that by default.
