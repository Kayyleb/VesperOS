// Vesper launcher: the dock's first button. It opens one full-screen launcher window
// (LauncherWindow.qml); the button, the Meta key (plasmashell's activateLauncherMenu,
// routed here because metadata.json provides org.kde.plasma.launchermenu) and the top
// bar's search button all toggle the same window.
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
    // every enabled runner.
    Kicker.RunnerModel {
        id: runnerModel
        appletInterface: launcher
        mergeResults: true
        runners: ["krunner_services", "krunner_systemsettings", "baloosearch", "calculator",
                  "krunner_sessions", "krunner_powerdevil"]
    }

    property LauncherWindow window: null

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
            Layout.minimumWidth: Kirigami.Units.iconSizes.small
            Layout.minimumHeight: Kirigami.Units.iconSizes.small
            Layout.maximumWidth: Kirigami.Units.iconSizes.huge
            Layout.maximumHeight: Kirigami.Units.iconSizes.huge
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

            Kirigami.Icon {
                anchors.fill: parent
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

    Component.onCompleted: {
        // Meta and activateLauncherMenu call Plasmoid.activated; it must not also expand a
        // popup.
        if (Plasmoid.hasOwnProperty("activationTogglesExpanded")) {
            Plasmoid.activationTogglesExpanded = false;
        }
    }
}
