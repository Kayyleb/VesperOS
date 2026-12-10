// Vesper Settings: a short list of everyday settings pages, as tiles. Each tile opens one
// KDE settings page on its own (kcmshell6, no sidebar); "All settings" opens KDE's full
// System Settings, unchanged. Nothing in KDE is hidden or patched.
//
// Run by Qt's qml runtime (/usr/local/bin/vesper-settings). Commands are fixed strings
// below, run by Plasma's "executable" engine; nothing the user types reaches them.
// The page ids are checked against the image at build time
// (config/hooks/live/0420-vesper-settings.hook.chroot).
import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

Kirigami.ApplicationWindow {
    id: root

    title: "Settings"
    width: Kirigami.Units.gridUnit * 40
    height: Kirigami.Units.gridUnit * 30
    minimumWidth: Kirigami.Units.gridUnit * 22
    minimumHeight: Kirigami.Units.gridUnit * 18
    pageStack.globalToolBar.style: Kirigami.ApplicationHeaderStyle.None

    // id: a KDE settings page (kcm_*) opened with kcmshell6, or a special command.
    readonly property var tiles: [
        { id: "kcm_networkmanagement", name: "Wi-Fi & Network", icon: "preferences-system-network" },
        { id: "kcm_bluetooth", name: "Bluetooth", icon: "preferences-system-bluetooth" },
        { id: "kcm_kscreen", name: "Display", icon: "preferences-desktop-display" },
        { id: "kcm_pulseaudio", name: "Sound", icon: "preferences-desktop-sound" },
        { id: "kcm_colors", name: "Colors & Accent", icon: "preferences-desktop-color" },
        { id: "kcm_wallpaper", name: "Wallpaper", icon: "preferences-desktop-wallpaper" },
        { id: "kcm_keyboard", name: "Keyboard", icon: "preferences-desktop-keyboard" },
        { id: "kcm_mouse", name: "Mouse", icon: "preferences-desktop-mouse" },
        { id: "kcm_touchpad", name: "Touchpad", icon: "input-touchpad" },
        { id: "kcm_powerdevilprofilesconfig", name: "Power", icon: "preferences-system-power-management" },
        { id: "kcm_users", name: "Users", icon: "system-users" },
        { id: "kcm_clock", name: "Date & Time", icon: "preferences-system-time" },
        { id: "kcm_regionandlang", name: "Region & Language", icon: "preferences-desktop-locale" },
        { id: "kcm_componentchooser", name: "Default Apps", icon: "preferences-desktop-default-applications" },
        { id: "kcm_notifications", name: "Notifications", icon: "preferences-desktop-notification" },
        { id: "updates", name: "Updates", icon: "system-software-update" },
        { id: "kcm_about-distro", name: "About", icon: "help-about" },
        { id: "all", name: "All settings", icon: "preferences-system" }
    ]

    function command(id) {
        if (id === "all")
            return "systemsettings";
        if (id === "updates")
            return "plasma-discover --mode update";
        return "kcmshell6 " + id;
    }

    function open(id) {
        // Detached, so the same tile can be opened again and the engine never waits.
        launcher.connectSource(command(id) + " >/dev/null 2>&1 &");
    }

    P5Support.DataSource {
        id: launcher
        engine: "executable"
        onNewData: (source, data) => disconnectSource(source)
    }

    pageStack.initialPage: Kirigami.ScrollablePage {
        id: page
        title: root.title

        header: QQC2.ToolBar {
            contentItem: Kirigami.SearchField {
                id: search
                focus: true
                placeholderText: "Search settings"
                onTextChanged: page.refill()
                onAccepted: if (grid.count > 0) root.open(visibleTiles.get(0).tileId)
            }
        }

        ListModel {
            id: visibleTiles
        }

        function refill() {
            visibleTiles.clear();
            const q = search.text.trim().toLowerCase();
            for (const t of root.tiles) {
                if (q === "" || t.name.toLowerCase().includes(q))
                    visibleTiles.append({ tileId: t.id, tileName: t.name, tileIcon: t.icon });
            }
        }

        Component.onCompleted: refill()

        GridView {
            id: grid
            model: visibleTiles
            keyNavigationEnabled: true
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
