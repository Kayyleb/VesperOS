# Plan: Milestone 1, look and feel

Status: v2, revised after Codex's review (against the Plasma 6.3.6 source trixie ships) and the
owner's decisions. Visual target: `docs/PROTOTYPE-SPEC.md`.

## Goal

A fresh live session looks like the prototype as far as stock Plasma 6.3 allows, without
custom C++ or custom QML apps: Vesper wallpaper, colors, translucent panels, a top bar and a
floating dock, and light/dark plus five accents selectable in System Settings. The launcher
(M2) and our own Settings app come later.

## Owner decisions that shape M1

- **Light mode is the default** (the prototype starts dark). Neutral accent.
- **Top bar without app menus**: 32px, tray and clock only. No global menu.
- **Standard window buttons**: minimize, maximize, close on the right (Breeze defaults).
- **Notes app is Marknote** (in trixie main, `marknote`). Kate stays installed as the editor.
- **Browser**: Brave Origin is the only browser and the default (free on Linux, from Brave's
  apt repo, package `brave-origin`). No Firefox. Since 2026-12-22 it isn't in the image: it
  installs the first time it is opened (`vesper-browser`).
- **Flatpak apps** that Vesper ships are preinstalled in the ISO, so a fresh install works
  offline. That makes the ISO bigger, by about 1 GB if a runtime is needed.

## Approach: one token file, generated assets, committed outputs

1. **`design/tokens.json`**: the single source for every color, radius, blur and size in
   `DESIGN.md` and `PROTOTYPE-SPEC.md` section 0. `DESIGN.md` keeps the human table.
2. **`tools/gen/`** (Python 3 stdlib): generators that read the tokens and write assets into
   `config/includes.chroot/`. Text outputs (`.colors`, `.svg`, `.json`) are committed. `make
   gen` runs on the host (pure Python, deterministic), and CI fails if `git status
   --porcelain` shows any change, which also catches missing and unexpected outputs.
   PNGs are not committed: a chroot hook renders the wallpaper SVGs with trixie's
   `rsvg-convert` during the image build, so the repo holds no binaries and no container is
   needed to regenerate. Plain `.svg` (not `.svgz`) to avoid gzip timestamps.
3. Codex tests the generators in portable `tests/*.sh`, Claude reviews the tests.

## Work items

| # | Item | How (key facts from the review) |
|---|---|---|
| 1 | Tokens | All values into `design/tokens.json`, including prototype-only tokens (hover, scrim, switch-off, shadow, selection alpha 0.24, radius and blur scales). |
| 2 | Color schemes | **Ten generated schemes**, `Vesper{Light,Dark}{Neutral,Sage,Amber,Rose,Blue}.colors`. Each sets the exact selection, focus and on-accent roles itself. Semantic roles (links, visited, negative, positive) are mapped and contrast-checked, at least 4.5:1 for text roles (the current light link color is 2.2:1). Accent setting is left at "From current color scheme"; no `AccentColor` override anywhere. |
| 3 | Mode and accent switching | Users can pick any of the ten schemes in System Settings, Colors, which covers the roadmap's accent picker. Done: `/usr/local/bin/vesper-appearance` (`--mode light|dark|toggle`, `--accent NAME`, `--list`, no arguments prints the current state) derives mode and accent from the active scheme name and applies the matching scheme (`plasma-apply-colorscheme`), the icon theme named in the matching global theme's defaults (`plasma-changeicons`), and records `LookAndFeelPackage`. It does **not** run `plasma-apply-lookandfeel`: in 6.3.6 its appearance set includes the wallpaper, so it would overwrite a user's wallpaper. The Vesper wallpaper follows the scheme by itself; the layout is never touched. Still to check on a running desktop: dark Sage to light Sage, accent-only change, after a change made in System Settings, logout and login. |
| 4 | Wallpaper | Package `/usr/share/wallpapers/Vesper/` with `metadata.json` (`KPlugin.Id`, `Name`) and `contents/images/WxH.png` (light) plus `contents/images_dark/WxH.png` (dark), at 1440x900, 1920x1080, 1920x1200, 2560x1440, 3840x2160. Plasma's image wallpaper picks the dark set itself when the window color is dark, so mode switches never rewrite the wallpaper and a user's own wallpaper survives. Check the moon and ridges at 16:9 and 16:10. |
| 5 | Plasma theme | Done: `tools/gen/plasmatheme.py` writes desktop theme `Vesper` (plain .svg; anything not shipped falls back to Breeze file by file). `widgets/panel-background.svg`: nine-slice frames per location, `south-` (dock, 24 px corners, 10 px padding), `north-` (top bar; at the screen edge Plasma draws only its bottom edge), and bare (other panels, 14 px); 1 px outline; opaque `mask-*` copies for the blur region; `floating-hint-*-margin` 16 px gap; `shadow-*` tiles whose corners follow the 24 px curve and stay clear under the panel. `solid/widgets/panel-background.svg`: same frames, opaque (shown while a window covers a panel). `widgets/tasks.svg`: 14 px item highlights per state. `dialogs/background.svg`: 18 px popups with shadow. Colors come from the active scheme (`current-color-scheme` classes; no `colors` file). `plasmarc`: `[AdaptiveTransparency] enabled=true` (without it Plasma forces translucent), `[BlurBehindEffect] enabled=true`. Set for new users by `/etc/xdg/plasmarc` `[Theme] name=Vesper`: plasmashell reads plasmarc and falls back to Breeze, and applies the global theme's `[plasmarc]` only from System Settings. KWin turns blur off on software rendering (QEMU), so panels must stay readable unblurred. |
| 6 | Global themes and dock | Two look-and-feel packages, `org.vesper.desktop.light` (default) and `org.vesper.desktop` (dark): `metadata.json` with `KPackageStructure: "Plasma/LookAndFeel"` and matching `KPlugin.Id`; `contents/defaults` sets `[kdeglobals][General] ColorScheme`, `[plasmarc][Theme] name=Vesper`, `[Wallpaper] Image=Vesper`. Layout in `contents/layouts/org.kde.plasma.desktop-layout.js` (shared source): dock panel `location="bottom"`, `floating=true`, `lengthMode="fit"`, `alignment="center"`, `height=72`, visibility normal (to be tuned). Widgets: `org.kde.plasma.kickoff` (stand-in for the M2 launcher), then `org.kde.plasma.icontasks` with `launchers` = `applications:` URLs for Dolphin, the default browser, Konsole, Marknote, System Settings. |
| 7 | Top bar | Same layout script: non-floating top panel, `lengthMode="fill"`, `height=32`, an expanding `org.kde.plasma.panelspacer`, `org.kde.plasma.systemtray`, `org.kde.plasma.digitalclock` (`showDate=true`, `dateFormat=custom`, `customDateFormat=ddd d MMM`, `dateDisplayFormat=1`, `use24hFormat=0`). No `appmenu`. |
| 8 | Defaults | `/etc/xdg/kdeglobals`: `[KDE] LookAndFeelPackage=org.vesper.desktop.light`. Remove overlapping entries from `/etc/skel/.config/kdeglobals` (it currently pins `ColorScheme`, `AccentColor` and `Papirus-Dark`, which outrank the theme defaults); keep fonts. Icons follow the mode (Papirus / Papirus-Dark; Fluent-light / Fluent-dark since 2026-12-16). Tested with an empty home and with a home whose dock was rearranged. |
| 9 | Login screen | Done: `sddm-theme-breeze` (trixie, from plasma-desktop) in the package list. `/usr/lib/sddm/sddm.conf.d/vesper.conf` (the vendor folder, so System Settings' `/etc/sddm.conf.d/kde_settings.conf` overrides it; it first lived in `/etc/sddm.conf.d`, where it sorted after that file and undid the user's choice): `[Theme] Current=breeze`, `CursorTheme=breeze_cursors`, `Font=Inter`. `/usr/share/sddm/themes/breeze/theme.conf.user`: `type=image`, `background=` the **dark** 3840x2160 wallpaper PNG (not the light one planned: the greeter draws white text over the background). `0160-login.hook.chroot` fails the build if the theme or background is missing or another config's `Current=` wins (SDDM reads /usr/lib/sddm/sddm.conf.d, /etc/sddm.conf.d, then /etc/sddm.conf). The live session autologins (live-config writes only `[Autologin]` to /etc/sddm.conf), so only installed systems show it; a visual check with `sddm-greeter-qt6 --test-mode` is still to do. |
| 10 | Apps | Add `marknote` (done). Brave Origin (done): live-build's `config/archives/*.chroot` files are removed from the final image, so the source and keyring instead go in `includes.chroot` exactly as Brave documents them (`/etc/apt/sources.list.d/brave-browser-release.sources`, `Signed-By` `/usr/share/keyrings/brave-browser-archive-keyring.gpg`, three Brave Linux Release keys checked against brave.com/signing-keys), and installed systems keep getting updates. `0250-brave.hook.chroot` installs `brave-origin` (free on Linux; depends on `brave-keyring`, which then owns the keyring), pins `x-www-browser`, and fails if the desktop file or alternative is missing or `firefox-esr` is installed. Default browser: `/etc/xdg/mimeapps.list` (http, https, html) and kdeglobals `BrowserApplication`. `firefox-esr` dropped. Any Flatpak apps are installed into the image at build time (`flatpak install --system` in a chroot hook), not on first boot. |
| 12 | Boot menu splash | Done: `tools/gen/bootsplash.py` writes `config/bootloaders/splash.svg` (live-build renders it 800x600 for GRUB, 640x480 for isolinux): the **dark** wallpaper scene, not the light one planned, because both boot menus draw light text over the lower half; "Vesper" and `@VERSION@` (filled from os-release) top left, no stars behind them. Also live-build's GRUB `live-theme/theme.txt` and isolinux `stdmenu.cfg` with Vesper colors only (no "Live Boot Menu with GRUB" title; a translucent light selection bar instead of Debian blue). |
| 13 | Live session behavior | Seen in the first boot: the live session locked itself after 5 min idle, then turned the display off. Done: `/usr/lib/live/config/2000-vesper-session` runs at live boot (live-config, `boot=live` only) and appends to `/etc/xdg/kscreenlockerrc` (`[Daemon] Autolock=false`, `LockOnResume=false`) and `/etc/xdg/powerdevilrc` (AC and Battery: no dimming, no display off, `AutoSuspendAction=0`; LowBattery keeps Plasma's defaults). Those writes live in the RAM overlay, so installed systems keep Plasma's normal lock and power settings. KDE's Welcome Center is off everywhere (owner, 2026-12-06) through `/etc/xdg/plasma-welcomerc`; a Vesper welcome app replaces it later (ROADMAP). The CI boot test now also fails if the 420 s frame no longer shows the desktop. Calamares (item 14) should delete the live-config script from installed systems. |
| 14 | Installer branding | The desktop shows "Install Debian" (Calamares with `calamares-settings-debian` 13.0.13). Done: `tools/gen/installer.py` writes `/etc/calamares/branding/vesper` (sidebar colors from tokens, 4.5:1 checked; slideshow; placeholder logo and welcome image) and the `vesper-installer` icon. `0400-installer.hook.chroot` renders the images, fills the version from os-release and edits Debian's files in place: `branding: vesper`; a `shellprocess@vesper_cleanup` step before `umount` that deletes the live-session script (item 13) from the installed system; `efiBootloaderId: "vesper"` in `bootloader.conf` (owner's choice: Vesper branding in the boot menu and EFI folder). It matches `GRUB_DISTRIBUTOR=Vesper`, so Debian's GRUB updates reinstall into the same folder, and Debian's signed GRUB reads `grub.cfg` from its own folder when `EFI/debian` is absent. Limitation (VM-tested): if the ESP already has `EFI/debian/grub.cfg` (Debian on the same disk, or a leftover from an old Debian install reused through manual partitioning), GRUB reads that file and Vesper's menu is not reached; erase-disk installs make a new ESP. Verified in QEMU: encrypted, offline, Secure Boot on (Microsoft keys), boots via the `vesper` entry and via `EFI/BOOT`. Offline installs: `installer-efi.list.binary` and `installer-bios.list.binary` put the packages Calamares' `bootloader-config` installs (GRUB, shim, cryptsetup-initramfs) in the ISO's apt pool, which Debian's `sources-media` step uses. A `shellprocess@vesper_efi_fallback` step (UEFI only) runs `grub-install --force-extra-removable` and sets the matching debconf answer, so `EFI/BOOT` holds shim, GRUB and shim's fallback, which rebuilds the `EFI/vesper` boot entry if the firmware loses it (Calamares' own fallback copied only GRUB, which Secure Boot refuses and which finds no config outside `EFI/debian`); support, known-issues and release-notes buttons off (no pages yet); and the launcher renamed "Install Vesper". Every edit is checked, so a change in Debian's files fails the build. Encryption stays offered. Verifying the install itself is the remaining M0 item. |
| 11 | Boot check with a pass condition | The M0 harness boots and screenshots. M1 adds: wait until the frame shows the light Vesper sky color over most of the top half (desktop reached) or time out with the last frame and logs; then switch to dark as the logged-in user and wait for the dark sky color. A test-only guest probe over virtio-serial is the stronger option if color checks prove flaky; it must stay out of the release image. Also fix `make run`: probe `/dev/kvm` instead of forcing `-enable-kvm`, and boot with OVMF. Done: `boot-smoke.sh` waits for 10% light sky (top bar must still show at the end), then opens KRunner (Alt+F2), runs `vesper-appearance --mode dark` and waits up to 90 s (one retry) for the dark sky; color checks have been stable, so no guest probe. |

## Out of scope for M1

Custom window decoration (18px radius, 46px titlebar), QML launcher, our Settings app, AI pill
plasmoid, dock icon-size slider, custom icon set, Plymouth splash.

## Order

1. M0 first: an unthemed Plasma Wayland boot confirmed by the boot screenshots.
2. Items 1, 2, 4 (pure generators, testable without a VM).
3. Items 6, 7, 8 together, to prove one clean-profile light, dark, light round trip with
   wallpaper and dock (needs item 11's checks).
4. Items 5, 3, 9, 10, 12, 13, 14.

Each item is one or two commits; the milestone is one draft PR.
