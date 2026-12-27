// main.qml
//
// Top bar search button: opens the Vesper launcher the way the Meta key does, by asking
// plasmashell to activate its launcher applet (org.vesper.launcher in the dock).
//
// Author: Kayyleb
// Created: 2026-12-10
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Layouts

import org.kde.kirigami as Kirigami
import org.kde.plasma.plasmoid
import org.kde.plasma.workspace.dbus as DBus

PlasmoidItem {
    id: root

    preferredRepresentation: fullRepresentation
    compactRepresentation: null
    toolTipMainText: i18n("Search")

    function openLauncher() {
        DBus.SessionBus.asyncCall({
            service: "org.kde.plasmashell",
            path: "/PlasmaShell",
            iface: "org.kde.PlasmaShell",
            member: "activateLauncherMenu",
        });
    }

    fullRepresentation: MouseArea {
        id: area
        // A panel sizes an applet from its minimum, so the minimum carries the padding.
        Layout.minimumWidth: Kirigami.Units.iconSizes.small + Kirigami.Units.smallSpacing * 2
        Layout.minimumHeight: Kirigami.Units.iconSizes.small
        Layout.preferredWidth: Layout.minimumWidth
        hoverEnabled: true
        activeFocusOnTab: true
        Accessible.name: root.toolTipMainText
        Accessible.role: Accessible.Button
        onClicked: root.openLauncher()
        Keys.onPressed: event => {
            if ([Qt.Key_Space, Qt.Key_Enter, Qt.Key_Return, Qt.Key_Select].includes(event.key)) {
                root.openLauncher();
                event.accepted = true;
            }
        }

        Kirigami.Icon {
            anchors.centerIn: parent
            width: Kirigami.Units.iconSizes.small
            height: Kirigami.Units.iconSizes.small
            source: "search"
            active: area.containsMouse
        }
    }
}
