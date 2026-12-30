# Prototype spec (Vesper visual target)

Source: Claude artifact "Debian-based OS: desktop prototype" (`project/Main.dc.html`, one 1440x900 board, interactive). Everything below is taken from its markup and script. The prototype has **no CSS transitions or animations at all**: every state change is instant. Any motion we add is our own choice, not a prototype value.

Legend: **[custom]** = Plasma cannot do this out of the box. **[conflict]** = disagrees with `docs/DESIGN.md`.

Font: Inter 400/500/600, fallback `system-ui`. Fractional sizes are used (12.5, 13.5, 21). Icons in the prototype are inline line icons (24px viewBox, stroke 1.7 to 2, round caps and joins), not taken from an icon theme.

## 0. Tokens (as used by the prototype)

All DESIGN.md tokens match the prototype exactly (sky, ridges, moon, panel, solid, text, sub, border, five accents, on-accent). Prototype-only tokens that DESIGN.md lacks:

| Token | Dark | Light | Use |
|---|---|---|---|
| Stars opacity | 0.5 | 0 | Star dots |
| Hover | `rgba(255,255,255,0.07)` | `rgba(23,24,27,0.06)` | Segmented-control track, icon tile bg, AI note bg |
| Scrim | `rgba(0,0,0,0.45)` | `rgba(30,32,38,0.25)` | Launcher backdrop |
| Switch off | `rgba(255,255,255,0.16)` | `rgba(23,24,27,0.2)` | Toggle track off |
| Ring bg | `#1c1d21` | `#fafafb` | Inner ring of selected swatch |
| Shadow | `rgba(0,0,0,0.45)` | `rgba(23,24,27,0.2)` | Window, launcher, toast shadows |
| Selection | accent at 0.24 alpha | same | Active dock button, active sidebar item, selected tile/row |

Accent value is chosen per mode (dark column or light column of DESIGN.md). Default accent key is `neutral`, default mode is dark.

## 1. Desktop composition

Canvas 1440x900; the SVG uses `viewBox 0 0 1440 900`, `preserveAspectRatio="xMidYMid slice"`. Base fill is Sky. Draw order: moon, stars, ridge1, ridge2, ridge3, then UI.

| Element | Geometry | Dark | Light |
|---|---|---|---|
| Moon | circle cx 1090, cy 230, r 70, flat fill, no glow | `#ececef` | `#ffffff` |
| Stars (Moon color, opacity 0.5 dark / 0 light) | (260,150) r2; (520,260) r1.6; (760,120) r2.2; (1280,140) r1.8; (150,330) r1.6 | visible | hidden |
| Ridge 1 (far) | `M0 640 C200 560 340 600 520 540 S860 470 1060 540 S1300 590 1440 520 L1440 900 L0 900Z` | `#222328` | `#dfe1e5` |
| Ridge 2 | `M0 720 C240 650 420 700 640 650 S1000 610 1200 660 S1380 700 1440 670 L1440 900 L0 900Z` | `#1b1c20` | `#d1d3d8` |
| Ridge 3 (near) | `M0 790 C300 740 500 790 760 750 S1150 720 1440 780 L1440 900 L0 900Z` | `#141518` | `#c1c4ca` |

All fills are flat; no gradients, no blur on the wallpaper. Positions are in 1440x900 units; scale proportionally with "slice" (cover) behavior. Ship as one SVG per mode (or one SVG plus a light/dark wallpaper pair in the look-and-feel package) rendered to PNG at target resolutions. Mode switch swaps wallpaper instantly.

**Top bar (menu bar)**: full width, 32px high, z above windows, padding 0 14px, 13px text, bg Panel (translucent), 1px bottom border (Border), `backdrop-filter: blur(24px)`. Left group (gap 20): moon-crescent logo 16px stroked in accent (path `M20 14.5A8.5 8.5 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5z`), bold-ish (600) app name "Files", then File, Edit, View, Go, Window, Help (400). Right group (gap 16): AI status pill, search icon button (16px, opens launcher), Wi-Fi icon 16px, battery icon 20x16, clock text `Sat 5 Dec  1:50 PM` (two nbsp between date and time, 12-hour). AI pill: padding 2px 10px, radius 999, 1px Border, 12px; 7px dot; text "On-device AI" (dot `#3ddc97`) or "Cloud AI allowed" (dot `#f2a33a`); hidden when AI is Off.
- Plasma: a top panel, 32px, with Application Menu / Global Menu, Wi-Fi, battery, digital clock applets is feasible. Blurred translucent panel needs a panel SVG theme with blur mask. The "app name + global menu" layout depends on apps exporting a global menu (works for KDE/Qt apps, not for GTK/Flatpak). The AI pill **[custom]** plasmoid. Showing menu text at 13px/Inter is theme/font config.

## 2. Dock

| Property | Value |
|---|---|
| Position | Bottom (default) or Left, user setting. Bottom: horizontally centered, 16px above screen edge. Left: 16px from left edge, vertically centered. Does not reserve space for the top bar; no relation to it. |
| Layout | Flex row (bottom) or column (left), gap 10, padding 10 |
| Container | radius 24, bg Panel translucent, 1px Border, `backdrop-filter: blur(24px)`, no shadow. Container is shrink-to-fit around buttons. |
| Button | square, side = icon size setting (default 52, range 40 to 72, step 2), radius 14, no border |
| Glyph | 50% of button side (26px at 52), line icon, color Text |
| Order | Search (launcher), Files, Browser, Terminal, Notes, Settings |
| Active/pressed look | bg accent at 0.24 alpha. Launcher button while launcher open; Settings button while Settings open; Files is always tinted (hard-coded in the prototype, treat as "running" example) |
| Others | transparent bg |
| Tooltips | native `title` = app name |

Not in the prototype: running-app dots/indicators, magnification, hover highlight, autohide/intellihide, drag reorder, separators, trash, bounce. Treat these as undefined; do not invent beyond Plasma defaults.
- Plasma: floating panel (Plasma 6 "Floating" panel mode) + Icon-only Task Manager, panel length "fit content", centered, thickness = icon size + 20. Left position is a panel-location setting. Radius 24 and blur come from the panel SVG (`widgets/panel-background`) and contrast/blur KWin effects. Per-button 14px rounded highlight comes from the task-manager item frame in the theme. Icon size slider 40-72 maps to panel thickness (needs a small settings bridge **[custom]** if exposed in our Settings app; otherwise the Plasma edit-mode UI). Dock separate from the 32px top bar and not reserving space is the default floating behavior only if the panel is set to "Dodge windows"/floating; verify.
- Magnify, active indicators: not requested; skip.

## 3. Launcher

**Open/close**: opens on dock Search button or top-bar search icon (toggle). Prototype starts with it open. Opening resets query, selection, AI note (category chip is kept). Closes on Esc, click on scrim, or running an item. Clicking inside the panel does not close it. Input is autofocused. No hotkey is defined in the prototype (assign Meta in our implementation).

**Geometry**: scrim covers the whole screen (Scrim token). Panel: width 760, left 340, top 120 (on 1440 wide this is centered horizontally; top is fixed 120, not vertically centered). Height auto (content driven; no max-height/scroll in the prototype). Radius 22, overflow hidden, bg Panel solid, 1px Border, shadow `0 30px 90px` Shadow, `backdrop-filter: blur(30px)`.

**Search bar**: row padding 18px 22px, gap 14, 1px bottom border. Leading search icon 22px, stroke 2, accent colored. Input: transparent, no border/outline, 21px, Text color; placeholder "Search apps, files, settings…" at 0.62 opacity of the text color; autocomplete and spellcheck off. Trailing `esc` keycap: 12px, Sub color, 1px Border, radius 6, padding 2px 7px.

**Grid mode (query empty)**
- Chips row: padding 14px 18px 4px, gap 8, wrap. Order: All apps, Productivity, Developing, Multimedia, Games, Social (6 chips). Default "All apps". Chip: pill radius 999, padding 6px 14px, 13px/500, 1px border. Inactive: transparent, Border color, Text. Active: bg accent, border accent, text On-accent. Choosing a chip resets selection to 0.
- Grid: padding 8px 14px 12px, 6 equal columns (`minmax(0,1fr)`), gap 4. Items sorted A-Z (locale compare), filtered by category. "System" category exists in data (Settings, Software Center) but has no chip; they appear only under All apps.
- Tile: column, centered, gap 8, padding 12px 4px 10px, radius 14, no border; selected tile bg accent 0.24. Icon square 50x50, radius 14, bg Hover, centered first letter of the title in accent, 22px/600 (placeholder for real icons). Label 12.5px, single line, ellipsis, max 100% width.
- Footer bar (grid mode only): padding 10px 20px, 1px top border. Left: 30px circle (bg Hover, accent user glyph 17px) + "You" 13.5px/500, gap 10. Right: three 34x34 radius-9 transparent icon buttons (18px icons): Power, Files, List view (toast placeholders).
- App set (20): Files, Browser, Terminal, Notes, Settings, Calculator, Clock, Calendar, Weather, Photos, Music, Video Player, Code Editor, Disk Imager, Task Manager, Software Center, Chat, Mail, Chess, Solitaire. Categories: Productivity (Files, Browser, Notes, Calculator, Clock, Calendar, Weather), Developing (Terminal, Code Editor, Disk Imager, Task Manager), Multimedia (Photos, Music, Video Player), System (Settings, Software Center), Social (Chat, Mail), Games (Chess, Solitaire). Demo data only.

**List mode (query non-empty)**: chips, grid, user footer are replaced.
- Container padding 10px 10px 6px. Heading "Results" 12px/500 Sub, padding 4px 12px 8px (the "Suggested" title in code is never shown because the empty query shows the grid; the `suggest` flags on items are unused in practice).
- Row: full width, flex, gap 14, padding 9px 12px, radius 13, left-aligned; selected bg accent 0.24. Leading icon tile 36x36 radius 10 bg Hover, 19px accent glyph by kind (App rounded square, File document, Setting sliders, Action bolt, AI sparkle). Title 15px/500, subtitle 12.5px Sub (margin-top 2), both single-line ellipsis. Trailing kind label 12px Sub: App, File, Setting, Action, AI.
- Max 7 results. Match: every whitespace-split token must be a substring of `title + keywords + subtitle` (lowercase). Score: title startsWith query 4, title contains query 3, all tokens in title 2, else 1; tie order App, Setting, Action, File.
- AI row appended last (unless AI is Off): title `Ask AI: <query>`, subtitle "Answered on this device" (On-device) or "On device first; cloud only with your approval" (cloud). Running it shows an inline note box (margin 8px 4px 6px, padding 14px 16px, radius 13, 13.5px, line-height 1.55, bg Hover) saying a small on-device model would answer; nothing leaves the machine (or cloud only if approved).
- Empty state: text `No matches for "<q>" in the index.` 14px Sub, padding 18px 14px 22px (AI row still shows below when AI is on).
- Footer: padding 11px 20px, 1px top border, 12px Sub, space-between. Left `↑ ↓ to move · Enter to open`. Right `N result(s) · X.X ms · M demo items indexed` (ms = filter timing, shown after first keystroke).

**Keyboard**: Enter runs the selected item. Esc closes. Grid mode: Left/Right +-1, Up/Down +-6 (one row), clamped, no wrap. List mode: Up/Down move with wrap. Mouse hover sets selection. Typing resets selection to 0. Tab and Shift+Tab go through the categories, then Files and Power, and round again; Down from the last row of apps reaches Files and Power too, Up goes back. PageUp/Down are undefined. Running a Setting opens Settings on the matching page; "Toggle dark mode" flips mode; other items show a toast.

**Toast** (prototype stub): top 46, centered, padding 10px 18px, pill, 13px, Panel solid, 1px Border, shadow `0 10px 30px`; auto-hides after 2400 ms. Not needed in production.

- Plasma: **[custom]** QML launcher (layer-shell/overlay window or plasmoid popup; Plasma's Kickoff/Kicker cannot be styled to this). Backend can reuse KRunner (apps, files via Baloo, settings, actions) plus our own scoring or the Index service; chips and the app grid need our own model (`KService` categories mapped to the 5 chip groups). Blur behind the panel via KWin blur effect with a blur-region hint; shadows require drawing in QML. The top-bar icon and dock button must both toggle.

## 4. Settings window

Window (see section 5 for chrome): 780x520. Body is a row: sidebar 190 + content.

**Sidebar**: width 190, padding 14px 10px, gap 4, 1px right border. Items (button, left-aligned): Appearance, Dock, Search and index, AI and privacy, About. Item: padding 10px 12px, radius 10, 14px/500, color Text; active bg accent 0.24, inactive transparent. Default page Appearance.

**Content**: flex 1, padding 8px 28px 24px, scrolls vertically. A "row" = flex space-between, align center, gap 24, padding 18px 0, 1px bottom border. Row label 14px/500; description 12.5px Sub, margin-top 3. Footnote text: 12.5px Sub, line-height 1.5, padding 18px 0.

**Controls**
- Segmented control: inline-flex, gap 2, padding 3, radius 11, bg Hover, 1px Border. Option padding 7px 16px (14 on the AI page), radius 8, 13px/500; active bg accent + On-accent text, inactive transparent + Text.
- Switch: 46x28 pill (radius 999), 1px border; on: track accent, border accent, knob On-accent at left 22px; off: track Switch-off, border Sub, knob `#ffffff` at left 3px; knob 20px circle at top 3px. Not animated.
- Swatch: 30px circle, no border, gap 12; selected has box-shadow `0 0 0 2px <ring bg>, 0 0 0 4px <Text>`.
- Range: 220px wide, native, `accent-color` = accent.

**Pages**
| Page | Contents |
|---|---|
| Appearance | Mode: "Light or dark, applied instantly." segmented Light / Dark. Accent color: "Used for selection, toggles and highlights." 5 swatches in order Neutral, Sage, Amber, Rose, Blue (shown in the current mode's value). Footnote "Presets and per-app layouts would live here too: one place to restyle the whole desktop." |
| Dock | Position: "Where the dock sits on screen." Bottom / Left. Icon size: slider min 40, max 72, step 2, live caption `NN px`. |
| Search and index (the Index page) | Three switches, each a row: **Index file contents** (on by default; "Lets search match words inside documents."), **Index only when idle and plugged in** (on; "Keeps the battery and the fans quiet."), **Include hidden folders** (off; "Off by default."). Footnote: "The index is stored on this device only and is rebuilt incrementally, so only changed files are re-read." |
| AI and privacy | "AI features" ("Off by default on low-spec hardware.") segmented Off / On-device / On-device + cloud (default On-device). Description paragraph per option (13px, line-height 1.55). Read-only rows (13px, Sub label left, value right, padding 14px 0): Detected hardware tier "Mid (demo value)", Local model "3B, 4-bit (demo value)", Telemetry "Off, nothing collected", Firewall "On". |
| About | 22px/600 title with 30px accent logo and the name "YourOS" (placeholder; use Vesper). Rows with top borders (13px, padding 14px 0): Device name, Base, Processor, Memory (all demo values). |

Settings are opened from the dock button, the launcher (Setting results open the matching page: Appearance, Dock, Search and index, AI and privacy), or the "Settings" app. Display and Network settings in the launcher have no page.

- Plasma: **[custom]** QML Settings app (Kirigami or plain QtQuick) is easiest for this layout. Mode and accent write to color scheme (`plasma-apply-colorscheme VesperDark/VesperLight`, `kdeglobals` AccentColor); Plasma 6 supports an accent color but applying our five fixed values needs our scheme files to be generated per accent (or a helper that rewrites `[Colors:*]` entries). Dock icon size = panel thickness via `plasmashell` scripting/D-Bus. The Index page needs a backing service (Baloo or custom) with the three options: content indexing, idle+AC-only (Baloo has a battery-aware behavior but no exact switch), hidden folders (Baloo `includeFolders`/exclude config). AI page is entirely custom.

## 5. Window chrome (Settings window only)

| Property | Value |
|---|---|
| Position/size | left 300, top 96 (not centered; 780x520) |
| Radius | 18, overflow hidden |
| Background | Panel solid, `backdrop-filter: blur(28px)` |
| Border | 1px Border |
| Shadow | `0 24px 70px` Shadow token |
| Titlebar | height 46, padding 0 12px 0 20px, 1px bottom border; title "Settings" 14px/600, left; only one button |
| Close button | 32x32, radius 8, transparent, X icon 16px stroke 2, right-aligned. No minimize/maximize, no traffic lights, no hover state |
| Stack | above desktop and dock (z 20 vs dock 30: the dock is above the window), below launcher (40/41) and top bar (60) |

Only one window exists; titlebar button layout for other apps is undefined (assume close only on the right for consistency, as a decision, not a prototype fact).
- Plasma: **[custom]**. KWin decorations are SVG/theme-based (Aurorae) and cannot give 18px radius plus a true 70px soft shadow plus a blurred body without a custom Aurorae/C++ decoration. Rounded corners 18 are not reachable via Breeze; Aurorae supports corner radius via SVG masks. Titlebar height 46 with a title left-aligned and a lone close button needs a custom decoration. If the app is our own QML app, it can draw its own header via client-side decorations.

## 6. Light vs dark; accent rules

- Mirrored design: same geometry, radii, blur values, panel opacity (0.72 translucent, 0.95 solid), only color tokens differ. Mode switch is instant and affects wallpaper, panels, text, borders, shadow, scrim.
- Stars exist only in dark (opacity 0.5). Moon is `#ececef` dark / `#ffffff` light (white on light grey sky is low contrast by design).
- Accent used for: top-bar logo; launcher search icon; tile letters, user glyph, row icon tiles; selection tint (accent at 0.24 alpha) on dock active buttons, sidebar item, launcher tile/row; chip, segmented option and switch-on fills (with On-accent text/knob); range thumb; About logo. Accent is **not** used for text of titles, borders, or the dock container.
- On-accent text: `#111113` dark, `#ffffff` light.
- Accent value differs per mode (light column is darker). The Neutral accent is the default and is near-white in dark, charcoal in light.
- Panel translucency is the same in both modes; the solid variant is used for windows, launcher, toast. The dock and top bar use the translucent one.

## 7. Items beyond DESIGN.md, and conflicts

Not covered by DESIGN.md:
- Prototype-only tokens (section 0), 24/22/18 radius scale (dock 24, launcher 22, window 18, buttons/tiles 14, rows 13, sidebar items 10, controls 8-11, chips/pills 999), blur values (24 bars/dock, 30 launcher, 28 window), shadows, font sizes and weights, selection alpha 0.24.
- Menu bar, dock, launcher, settings, AI status pill, toast layouts; wallpaper geometry (moon/stars/ridge paths).
- The AI status colors `#3ddc97` and `#f2a33a`.
- Desktop sizes assume 1440x900; no HiDPI or other resolution rules.

Conflicts or doubtful points:
1. **[conflict] Naming**: About page says "YourOS" and Base "Debian stable"; project is Vesper on Debian 13. Treat as placeholder.
2. **[conflict] Icons**: DESIGN.md names the Fluent icon theme (Papirus before 2026-12-16); prototype draws custom line glyphs (stroke 1.7-2) and letter-initial tiles for apps. Use Fluent; the dock/menu/launcher glyphs are a stylistic reference.
3. **[conflict-ish] Platform**: a macOS-style top menu bar (app name + File/Edit/...) plus a floating dock is a different model from default Plasma; the spec for Milestone 1 mentions a dock via Plasma panel but not a top bar. Confirm whether the top bar is in scope.
4. Accent set matches DESIGN.md exactly (Neutral, Sage, Amber, Rose, Blue; hex values identical): no conflict.
5. "System" app category has no chip; chip list is 6 entries (All apps + 5 categories) while the data has 6 categories (adds System).
6. Dock position setting offers only Bottom and Left (no Right or Top).
7. Hard-coded behaviors that look like demo artifacts: Files dock button always tinted; launcher initially open; Display and Network settings have no page; all other apps only toast; "Suggested" heading unreachable; footer ms timing and "demo items indexed" text are dev-only.
8. No motion specified anywhere; no focus-ring styling beyond browser defaults. Define focus and hover states ourselves.

## Needs custom work (summary)

QML launcher (UI, scoring, grid by category, AI row); Settings app and its Index/AI backends; translucent blurred panels with 24px radius (panel SVG plus KWin blur); window decoration with 18px radius and custom titlebar; AI status pill plasmoid; per-accent color scheme application; wallpaper SVGs per mode (and dynamic switch with mode); dock size slider bridge.
