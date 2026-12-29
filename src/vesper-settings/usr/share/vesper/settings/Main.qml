// Main.qml
//
// Vesper Settings: a short list of everyday settings pages, as tiles. Each tile opens one
// KDE settings page on its own (kcmshell6, no sidebar); "All settings" opens KDE's full
// System Settings, unchanged; File Search, Updates and About open Vesper's own pages
// (FileSearch.qml, Updates.qml, About.qml) in this window. A switch beside the search changes
// between light and dark mode (vesper-appearance). Nothing in KDE is hidden or patched.
//
// Run by Qt's qml runtime (/usr/bin/vesper-settings). Commands are fixed strings
// below, run by Plasma's "executable" engine; nothing the user types reaches them.
// The page ids are checked against the image at build time
// (config/hooks/live/0420-vesper-settings.hook.chroot). On an installed system a page's package
// can be removed; its tile is then left out.
//
// Author: Kayyleb
// Created: 2026-12-10
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

Kirigami.ApplicationWindow {
    id: root

    // The Wayland app id comes from the organization domain and the binary (qml6):
    // "settings.vesper.org" makes it org.vesper.settings.qml, which names this app's desktop
    // file, so KWin shows its icon and the dock groups the window with its launcher. Qt
    // reads it when the window is first shown, so the window waits for it.
    visible: false
    Component.onCompleted: {
        Qt.application.domain = "settings.vesper.org";
        root.visible = true;
    }

    title: "Settings"
    width: Kirigami.Units.gridUnit * 40
    height: Kirigami.Units.gridUnit * 30
    minimumWidth: Kirigami.Units.gridUnit * 22
    minimumHeight: Kirigami.Units.gridUnit * 18
    pageStack.globalToolBar.style: Kirigami.ApplicationHeaderStyle.None
    // One page at a time, also in a wide window: Vesper's own pages replace the tiles.
    pageStack.columnView.columnResizeMode: Kirigami.ColumnView.SingleColumn

    // id: a KDE settings page (kcm_*) opened with kcmshell6, a special command, or
    // "filesearch", "updates" and "about" (Vesper's pages, in this window).
    // keywords: other words people search for. One tile per line (the build hook reads it).
    readonly property var tiles: [
        { id: "kcm_networkmanagement", name: "Wi-Fi & Network", icon: "preferences-system-network", keywords: "wifi wireless internet ethernet vpn hotspot" },
        { id: "kcm_bluetooth", name: "Bluetooth", icon: "preferences-system-bluetooth", keywords: "devices headphones pairing" },
        { id: "kcm_kscreen", name: "Display", icon: "preferences-desktop-display", keywords: "screen monitor resolution scale orientation" },
        { id: "kcm_pulseaudio", name: "Sound", icon: "preferences-desktop-sound", keywords: "audio volume speakers microphone headphones" },
        { id: "kcm_colors", name: "Colors & Accent", icon: "preferences-desktop-color", keywords: "accent theme dark mode light mode appearance" },
        { id: "kcm_wallpaper", name: "Wallpaper", icon: "preferences-desktop-wallpaper", keywords: "background desktop picture" },
        { id: "kcm_keyboard", name: "Keyboard", icon: "preferences-desktop-keyboard", keywords: "layout typing input" },
        { id: "kcm_mouse", name: "Mouse", icon: "preferences-desktop-mouse", keywords: "pointer cursor scrolling" },
        { id: "kcm_touchpad", name: "Touchpad", icon: "input-touchpad", keywords: "trackpad tap gestures scrolling" },
        { id: "kcm_powerdevilprofilesconfig", name: "Power", icon: "preferences-system-power-management", keywords: "battery sleep suspend energy screen off" },
        { id: "kcm_users", name: "Users", icon: "system-users", keywords: "account password login" },
        { id: "kcm_clock", name: "Date & Time", icon: "preferences-system-time", keywords: "clock time zone timezone" },
        { id: "kcm_regionandlang", name: "Region & Language", icon: "preferences-desktop-locale", keywords: "language locale formats units" },
        { id: "kcm_componentchooser", name: "Default Apps", icon: "preferences-desktop-default-applications", keywords: "browser email applications open with" },
        { id: "kcm_notifications", name: "Notifications", icon: "preferences-desktop-notification", keywords: "alerts do not disturb" },
        { id: "filesearch", name: "File Search", icon: "preferences-desktop-baloo", keywords: "search indexing index files documents text content launcher baloo vesper privacy" },
        { id: "updates", name: "Updates", icon: "system-software-update", keywords: "upgrade software packages security automatic discover" },
        { id: "about", name: "About", icon: "help-about", keywords: "system version build information hardware processor memory bug report" },
        { id: "all", name: "All settings", icon: "preferences-system", keywords: "more advanced kde system settings" }
    ]

    // What vesper-settings found: words after "--installed". Without that word every tile shows.
    property var argv: Qt.application.arguments
    // Qt gives a list that is not a JS array, so it is copied first.
    readonly property var words: Array.prototype.slice.call(argv)
    readonly property int installedAt: words.indexOf("--installed")
    readonly property var shownTiles: tiles.filter(t => has(t.id))
    onShownTilesChanged: page.refill()

    function has(word) {
        return installedAt < 0 || words.indexOf(word, installedAt + 1) > 0;
    }

    function command(id) {
        if (id === "all")
            return "systemsettings";
        if (id === "discover")
            return "plasma-discover --mode update";
        return "kcmshell6 " + id;
    }

    function open(id) {
        // The page is about the package vesper-updates. Without it, Updates is Discover.
        if (id === "updates" && !has("securityupdates"))
            id = "discover";
        if (id in ownPages)
            return showOwn(ownPages[id]);
        // Detached, so the page stays when this window closes. The shell looks again after three
        // seconds: a program that ended by then with an error (127: there is none) didn't open,
        // and onNewData says so. The number makes each click a command of its own, so a tile can
        // be opened again meanwhile; the shell takes it and the id for a comment.
        opened++;
        launcher.connectSource(command(id) + " >/dev/null 2>&1 & sleep 3; kill -0 $! 2>/dev/null || wait $! # " + opened + " " + id);
    }
    property int opened: 0

    // Vesper's own pages, by their tile's id.
    readonly property var ownPages: ({ filesearch: fileSearch, updates: updates, about: about })

    function showOwn(own) {
        if (pageStack.currentItem === own)
            return;
        // Never twice in the row (Kirigami's Back moves back without removing the page).
        if (pageStack.depth > 1)
            pageStack.pop(page);
        pageStack.push(own);
    }

    // Back from one of them (its Back button, Escape, or Kirigami's Back: Alt+Left).
    function closeOwn(own) {
        if (pageStack.currentItem === own)
            pageStack.pop(page);
    }

    // Once the page is shown, Back has focus; on leaving it, focus returns to its tile.
    function ownMoved(id, shown) {
        if (shown)
            Qt.callLater(ownPages[id].focusBack);
        else
            Qt.callLater(page.focusTile, id);
    }

    // Made once and kept: replies still on their way after Back reach a live page, which
    // drops them.
    FileSearch {
        id: fileSearch
        visible: false
        // From the page row itself, so every way of leaving or reaching the page runs the
        // page's start and stop the same way.
        current: root.pageStack.currentItem === fileSearch
        onCurrentChanged: root.ownMoved("filesearch", current)
        onBack: root.closeOwn(fileSearch)
        onOpenSettingsPage: id => root.open(id)
    }

    Updates {
        id: updates
        visible: false
        current: root.pageStack.currentItem === updates
        discoverInstalled: root.has("discover")
        onCurrentChanged: root.ownMoved("updates", current)
        onBack: root.closeOwn(updates)
        onOpenSettingsPage: id => root.open(id)
    }

    About {
        id: about
        visible: false
        current: root.pageStack.currentItem === about
        moreInstalled: root.has("kcm_about-distro")
        onCurrentChanged: root.ownMoved("about", current)
        onBack: root.closeOwn(about)
        onOpenSettingsPage: id => root.open(id)
    }

    // The search field has focus when the window opens. It asks for it (focus: true), but
    // Kirigami 6.13's ScrollablePage then hands focus to its grid if the page already had
    // it (seen in a real Plasma session: the grid focused, typing lost), so the window
    // gives it back once, when it is first active: after that page's own deferred call,
    // and after anything else deferred in the same turn (a callLater inside a callLater
    // runs on the next one).
    property bool searchFocused: false
    onActiveChanged: {
        if (active && !searchFocused) {
            searchFocused = true;
            Qt.callLater(() => Qt.callLater(() => {
                if (pageStack.currentItem === page)
                    page.focusSearch();
            }));
        }
    }

    // Light or dark mode. The window's own colors say which it is, so the switch is right
    // however the mode was changed, and with any color scheme.
    property bool dark: Kirigami.ColorUtils.brightnessForColor(Kirigami.Theme.backgroundColor)
                        === Kirigami.ColorUtils.Dark
    // One change at a time: the mode being set now, and the last one asked for. Until that is
    // there, or failed, the switch shows the wish: colors of the change before may still arrive.
    property string settingMode: ""
    property string wantedMode: ""
    readonly property bool darkShown: wantedMode === "" ? dark : wantedMode === "dark"

    function setDark(on) {
        wantedMode = on ? "dark" : "light";
        if (settingMode === "")
            changeMode();
    }

    function changeMode() {
        settled.stop();
        settingMode = wantedMode;
        opened++;
        // In the background, so that closing this window doesn't stop it halfway.
        modeChanger.connectSource("timeout 30 vesper-appearance --mode " + settingMode + " >/dev/null 2>&1 & wait $! # " + opened);
    }

    P5Support.DataSource {
        id: modeChanger
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            const failed = data["exit code"] !== 0;
            const again = root.wantedMode !== root.settingMode;
            root.settingMode = "";
            if (failed)
                root.modeSettled(false);
            else if (again)
                root.changeMode();
            else
                settled.restart();
        }
    }

    // The new colors arrive a moment after the command has ended.
    Timer {
        id: settled
        interval: 2000
        onTriggered: root.modeSettled(root.dark === (root.wantedMode === "dark"))
    }

    // From now on the switch shows what is, whatever was asked for.
    function modeSettled(changed) {
        wantedMode = "";
        if (!changed)
            showPassiveNotification("The mode could not be changed.", "long");
    }

    P5Support.DataSource {
        id: launcher
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            if (data["exit code"] === 0)
                return;
            const id = source.slice(source.lastIndexOf(" ") + 1);
            const tile = id === "discover" ? { name: "Discover" } : root.tiles.find(t => t.id === id);
            root.showPassiveNotification((tile ? tile.name : "The settings page")
                                         + " could not be opened. It may have been removed, or be broken.", "long");
        }
    }

    pageStack.initialPage: Kirigami.ScrollablePage {
        id: page
        title: root.title

        header: QQC2.ToolBar {
            contentItem: RowLayout {
                spacing: Kirigami.Units.largeSpacing
                Kirigami.SearchField {
                    id: search
                    focus: true
                    Layout.fillWidth: true
                    placeholderText: "Search settings"
                    // Kirigami's SearchField accepts by itself after a pause and when cleared;
                    // only a key press opens the first match.
                    autoAccept: false
                    onTextChanged: page.refill()
                    Keys.onReturnPressed: page.openFirst()
                    Keys.onEnterPressed: page.openFirst()
                    Keys.onDownPressed: grid.forceActiveFocus()
                }
                VesperSwitch {
                    text: "Dark mode"
                    checked: root.darkShown
                    onToggled: root.setDark(checked)
                }
            }
        }

        ListModel {
            id: visibleTiles
        }

        // Letters and digits only, so "wifi" finds "Wi-Fi" and "date time" finds "Date & Time".
        function squash(text) {
            return text.toLowerCase().replace(/[^a-z0-9]+/g, "");
        }

        function refill() {
            visibleTiles.clear();
            const q = squash(search.text);
            for (const t of root.shownTiles) {
                if (q === "" || squash(t.name).includes(q) || squash(t.keywords).includes(q))
                    visibleTiles.append({ tileId: t.id, tileName: t.name, tileIcon: t.icon });
            }
        }

        function focusTile(id) {
            for (let i = 0; i < visibleTiles.count; i++) {
                if (visibleTiles.get(i).tileId === id) {
                    grid.currentIndex = i;
                    grid.forceActiveFocus();
                    return;
                }
            }
            search.forceActiveFocus();
        }

        function focusSearch() {
            search.forceActiveFocus();
        }

        function openFirst() {
            if (grid.count > 0)
                root.open(visibleTiles.get(0).tileId);
        }

        Component.onCompleted: refill()

        GridView {
            id: grid
            model: visibleTiles
            keyNavigationEnabled: true

            Kirigami.PlaceholderMessage {
                anchors.centerIn: parent
                width: parent.width - Kirigami.Units.gridUnit * 4
                visible: grid.count === 0
                icon.name: "search"
                text: "No settings match \u201c" + search.text.trim() + "\u201d"
                helpfulAction: Kirigami.Action {
                    text: "Open All Settings"
                    icon.name: "preferences-system"
                    onTriggered: root.open("all")
                }
            }
            readonly property int columns: Math.max(2, Math.floor(width / (Kirigami.Units.gridUnit * 9)))
            cellWidth: Math.floor(width / columns)
            cellHeight: Kirigami.Units.gridUnit * 7

            delegate: QQC2.ItemDelegate {
                width: grid.cellWidth
                height: grid.cellHeight
                highlighted: GridView.isCurrentItem && grid.activeFocus
                Accessible.name: tileName
                onClicked: root.open(tileId)
                Keys.onReturnPressed: root.open(tileId)
                Keys.onEnterPressed: root.open(tileId)

                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: tileIcon
                        Layout.alignment: Qt.AlignHCenter
                        Layout.preferredWidth: Kirigami.Units.iconSizes.large
                        Layout.preferredHeight: Kirigami.Units.iconSizes.large
                    }
                    QQC2.Label {
                        text: tileName
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.Wrap
                        Layout.fillWidth: true
                    }
                }
            }
        }
    }
}
