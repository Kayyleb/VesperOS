// main.qml
//
// Top bar search button: opens the Vesper launcher the way the Meta key does, by asking
// plasmashell to activate its launcher applet (org.vesper.launcher in the dock).
//
// It also takes the bar's background away (see the Binding below), and puts a veil behind the icons and
// the clock instead if the wallpaper isn't one of Vesper's (Veil.qml, Wallpaper.qml).
//
// Author: Kayyleb
// Created: 2026-12-10
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Layouts

import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.workspace.dbus as DBus

PlasmoidItem {
    id: root

    preferredRepresentation: fullRepresentation
    compactRepresentation: null
    toolTipMainText: i18n("Search")

    // The top bar is only its icons and the clock, right on the wallpaper: no fill, no edge, no
    // shadow, no blur. The theme can't say so, because all panels share its shadow, and the dock
    // keeps that. A bar without this button, or at another edge, has Plasma's usual background,
    // and so has one that was set to Opaque in its settings: 1 is that in Plasma's PanelView, the
    // bar's window, whose names are in a module that only plasmashell has. A button that was
    // removed is kept for a while, for Undo, but has no window.
    readonly property bool clear: !gone && Plasmoid.location === PlasmaCore.Types.TopEdge
        && Window.window !== null && Window.window.opacityMode !== 1
    Binding {
        target: Plasmoid.containment
        property: "backgroundHints"
        value: PlasmaCore.Types.NoBackground
        when: root.clear
    }
    // As Vesper sets the bar up, the button is the first of its widgets, after the empty space. One that
    // somebody puts before it has no veil.
    Veil {
        parent: root.Window.window ? root.Window.window.contentItem : null
        visible: root.clear && !wallpaper.vesper
        beside: root
    }
    Wallpaper {
        id: wallpaper
        screen: Plasmoid.containment.screen
    }
    // A Binding gives the old value back when its condition ends, but not when it is deleted.
    property bool gone: false
    Component.onDestruction: gone = true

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
