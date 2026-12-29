# Plan: a calmer System Settings and a visible accent

Status: v2, revised after Codex's critique; owner decided 2026-12-09 (below). Comes after M1 (#2, #4).

## Why

From the owner's first real-hardware test (2026-12-07):

- "System Settings is pretty crowded." The other apps are fine.
- Changing the accent is "not noticeable".

## Part A: System Settings

What Plasma 6.3 offers without patches (verified in the 6.3.x and KDE Frameworks 6.13
sources), and why neither option is enough on its own:

- **Kiosk hiding:** `[KDE Control Module Restrictions][$i]` in `/etc/xdg/kdeglobals`, keyed
  by plugin id. It removes the page everywhere:
  - the sidebar, the search and KRunner;
  - `systemsettings kcm_foo`;
  - `kcmshell6`, which shows an authorization error;
  - users can't override it.

  That takes the page away rather than tidying it, so there is no "Advanced" escape hatch.
- **Custom categories:** shadowing category `.desktop` files can move whole subcategories
  under a new heading. But the 6.3 sidebar shows top-level categories as section headings,
  so the rows stay visible and the list is no shorter.
  - It also adds upgrade risk: a stale copy in `/usr/local/share` would keep hiding
    upstream changes.

Codex's review found both. So the plan for "too crowded" is a small front end, not changes
to KDE's settings:

**Vesper Settings (small).** One Kirigami (QML) window with about 14 tiles for everyday
pages:
- Wi-Fi & Network, Bluetooth, Display, Sound, Appearance (Colors, Wallpaper), Keyboard,
  Mouse & Touchpad, Power, Users, Region & Language, Default Apps, Notifications, Updates,
  About;
- each tile opens that page alone in its own window (`kcmshell6 kcm_…`), without KDE's
  sidebar;
- an **All settings…** tile opens KDE System Settings unchanged.

The dock's Settings icon opens Vesper Settings. Nothing is hidden or patched, so every page
stays reachable and searchable.

- Size: about 150 lines of QML, run by Qt's `qml` runtime from trixie (to confirm the
  package). No C++.
- It is the seed of the roadmap's Vesper Settings app. Later pages can be our own. Appearance
  is one since #140: mode and accent buttons that call `vesper-appearance`, and the wallpaper.
  KDE's two pages for these are a button away there, and in All settings as before. Dock (#141)
  sends plasmashell a small script that changes the panel's edge and height.
- Tests (Codex):
  - every tile's plugin id exists in the image's KCM list. Check this in the ISO build so a
    renamed page fails it;
  - the QML loads in an offscreen check (`QT_QPA_PLATFORM=offscreen`);
  - the boot test opens it in the VM and checks the screenshot.

No Kiosk hiding by default.

- Activities, KWin Scripts and User Feedback stay. Vesper's layout uses activities, and
  scripts must stay switchable.
- Plasma Style and Splash Screen stay. Each is a useful way to restore one part after
  experimenting.

## Part B: Accent

Findings:
- The accent drives the Selection colors, Decoration Focus and Hover, and Foreground
  Active. It shows in:
  - selections, focus rings and active text;
  - toggles, checkboxes and sliders.
- Our dock's task indicator is drawn in `ColorScheme-Text` (`tools/gen/plasmatheme.py`
  `TASK_STATES`).
- The default accent, **Neutral**, is grey (`#3f3f46` light, `#e4e4e7` dark). Switching to
  or from it changes little by design.

Items:
1. **Dock: an accent mark under the active app.** A short bar or dot in the full accent
   color (`ColorScheme-ButtonFocus`, opacity 1), drawn in the task's `focus` frame under
   the icon.
   - Keep today's subtle fill for hover.
   - A faint accent fill alone fails the contrast target: Neutral at 30 % is 1.7:1 on the
     light panel (Codex).
   - Tests (Codex): the mark meets 3:1 against the panel for all ten schemes, on the solid
     and translucent panel over the light and dark wallpaper; and the generator emits the
     class and geometry.
2. **Accent moon:** deferred. It would mean writing the wallpaper config on every accent
   change, and it only follows changes made through `vesper-appearance`.
3. **Login screen and boot menu:** stay neutral.
4. **Accent title bar:** not planned. Plasma's Colors page offers it for users who want it.

## Owner decisions (2026-12-09)

1. Vesper Settings as the dock's Settings button, with KDE's full settings one tile away:
   **yes**.
2. Default accent: **Neutral**. The aim is a neutral look; users choose a color if they
   want one.
3. Active-app mark: **a bar**.

## Out of scope

- Patching KDE packages.
- Custom C++ widget styles, such as an accent-filled default button.
- Vesper Settings' own pages beyond the tile launcher: the full app is a later milestone.
