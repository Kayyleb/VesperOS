// main.qml
//
// Vesper launcher: the dock's first button. It opens one full-screen launcher window
// (LauncherWindow.qml); the button, the Meta key (plasmashell's activateLauncherMenu,
// routed here because metadata.json provides org.kde.plasma.launchermenu) and the top
// bar's search button all toggle the same window.
//
// Author: Kayyleb
// Created: 2026-12-10
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Layouts

import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.private.kicker as Kicker

PlasmoidItem {
    id: launcher

    // Plasma must not open a popup of its own: the button is the full representation,
    // and the launcher is a separate window.
    preferredRepresentation: fullRepresentation
    compactRepresentation: null
    fullRepresentation: button
    // Meta and activateLauncherMenu emit Plasmoid.activated (handled below); they must not
    // also toggle Plasma's own popup state.
    activationTogglesExpanded: false

    readonly property bool vertical: Plasmoid.formFactor === PlasmaCore.Types.Vertical

    Plasmoid.icon: Plasmoid.configuration.icon
    toolTipMainText: i18n("Search")
    toolTipSubText: i18n("Apps, files and settings")

    // All apps (row "KICKER_ALL_MODEL") and one row per app category, as Kickoff and the
    // Application Dashboard set it up. Recent apps and documents are off (privacy).
    Kicker.RootModel {
        id: rootModel
        autoPopulate: false
        appletInterface: launcher
        flat: true
        sorted: true
        showSeparators: false
        showTopLevelItems: false
        showAllApps: true
        showAllAppsCategorized: false
        showRecentApps: false
        showRecentDocs: false
        showPowerSession: false
        showFavoritesPlaceholder: false
        Component.onCompleted: refresh()
    }

    // KRunner, merged into one list. An explicit runner list: an empty one would allow
    // every enabled runner. Both file searches are allowed; krunnerrc turns exactly one
    // on (Baloo by default; vesper-file-search switches). KRunner reloads its runners
    // when that changes: the next search uses the new one, without a restart.
    Kicker.RunnerModel {
        id: runnerModel
        appletInterface: launcher
        mergeResults: true
        runners: ["krunner_services", "krunner_systemsettings", "baloosearch", "vesper-search",
                  "calculator", "krunner_sessions", "krunner_powerdevil"]
    }

    // Created on first use. "var", not LauncherWindow: a typed property would compile
    // LauncherWindow.qml with the applet, and an error there would take the button down too.
    // An update may come before the first use: this file, already running, then opens the new
    // LauncherWindow.qml. So these three properties and toggle() keep their names and meaning.
    property var window: null

    function toggle() {
        if (!window) {
            const component = Qt.createComponent(Qt.resolvedUrl("LauncherWindow.qml"));
            if (component.status !== Component.Ready) {
                console.warn("Vesper launcher:", component.errorString());
                return;
            }
            window = component.createObject(launcher, {
                visualParent: buttonItem,
                rootModel: rootModel,
                runnerModel: runnerModel,
            });
        }
        window.toggle();
    }

    property Item buttonItem: null

    Component {
        id: button

        MouseArea {
            id: area
            // Square, as tall as the dock (as wide in a vertical panel), like Kickoff.
            Layout.minimumWidth: launcher.vertical ? -1 : height
            Layout.minimumHeight: launcher.vertical ? width : -1
            Layout.preferredWidth: launcher.vertical ? -1 : height
            Layout.preferredHeight: launcher.vertical ? width : -1
            hoverEnabled: true
            activeFocusOnTab: true
            Accessible.name: launcher.toolTipMainText
            Accessible.description: launcher.toolTipSubText
            Accessible.role: Accessible.Button
            Component.onCompleted: launcher.buttonItem = area
            onClicked: launcher.toggle()
            Keys.onPressed: event => {
                if ([Qt.Key_Space, Qt.Key_Enter, Qt.Key_Return, Qt.Key_Select].includes(event.key)) {
                    launcher.toggle();
                    event.accepted = true;
                }
            }

            // As big as the dock allows, up to Kickoff's cap.
            Kirigami.Icon {
                anchors.centerIn: parent
                width: Math.min(parent.width, parent.height, Kirigami.Units.iconSizes.huge)
                height: width
                source: Plasmoid.icon
                active: area.containsMouse
            }
        }
    }

    Connections {
        target: Plasmoid
        function onActivated() {
            launcher.toggle();
        }
    }
}
