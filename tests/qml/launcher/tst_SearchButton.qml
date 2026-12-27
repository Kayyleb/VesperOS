// tst_SearchButton.qml
//
// The search button in the top bar: it takes the background away from the bar at the top and
// from no other panel, and opens the launcher.
//
// Author: Kayyleb
// Created: 2026-12-27
// License: GPL-3.0-or-later

import QtQuick
import QtTest

import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.workspace.dbus as DBus

Item {
    id: root
    width: 100
    height: 100

    // The bar's window, as Plasma's PanelView: 0 adaptive, 1 opaque, 2 translucent.
    Window {
        id: bar
        property int opacityMode: 0
        width: 100
        height: 32
        visible: true
    }

    TestCase {
        name: "SearchButton"
        when: windowShown

        function make(parent = root) {
            const component = Qt.createComponent("searchbutton/main.qml");
            compare(component.status, Component.Ready, component.errorString());
            const button = component.createObject(parent);
            verify(button);
            return button;
        }

        function test_only_the_top_bar_has_no_background_data() {
            return [
                { tag: "top", location: PlasmaCore.Types.TopEdge, hints: PlasmaCore.Types.NoBackground },
                { tag: "bottom", location: PlasmaCore.Types.BottomEdge, hints: PlasmaCore.Types.DefaultBackground },
            ];
        }

        function test_only_the_top_bar_has_no_background(data) {
            const panel = Plasmoid.containment;
            panel.backgroundHints = PlasmaCore.Types.DefaultBackground;
            Plasmoid.location = data.location;
            const button = make();
            compare(panel.backgroundHints, data.hints);
            // Moved to the other edge, the panel follows.
            Plasmoid.location = PlasmaCore.Types.BottomEdge;
            compare(panel.backgroundHints, PlasmaCore.Types.DefaultBackground);
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            compare(panel.backgroundHints, PlasmaCore.Types.NoBackground);
            // Without the button the bar is as Plasma has it.
            button.destroy();
            tryCompare(panel, "backgroundHints", PlasmaCore.Types.DefaultBackground);
        }

        function test_a_bar_set_to_opaque_has_its_background() {
            const panel = Plasmoid.containment;
            panel.backgroundHints = PlasmaCore.Types.DefaultBackground;
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 1;
            const button = make(bar.contentItem);
            compare(panel.backgroundHints, PlasmaCore.Types.DefaultBackground);
            for (const [mode, hints] of [[2, PlasmaCore.Types.NoBackground], [1, PlasmaCore.Types.DefaultBackground],
                                         [0, PlasmaCore.Types.NoBackground]]) {
                bar.opacityMode = mode;
                compare(panel.backgroundHints, hints, "opacity " + mode);
            }
            // Removed in Plasma's menu it is only taken out of the bar, until Undo puts it back.
            for (const [mode, hints] of [[0, PlasmaCore.Types.NoBackground], [1, PlasmaCore.Types.DefaultBackground]]) {
                bar.opacityMode = mode;
                button.parent = null;
                compare(panel.backgroundHints, PlasmaCore.Types.DefaultBackground, "removed, opacity " + mode);
                button.parent = bar.contentItem;
                compare(panel.backgroundHints, hints, "back, opacity " + mode);
            }
            button.destroy();
            tryCompare(panel, "backgroundHints", PlasmaCore.Types.DefaultBackground);
        }

        function test_it_opens_the_launcher() {
            const button = make();
            DBus.SessionBus.calls = [];
            button.openLauncher();
            compare(DBus.SessionBus.calls.length, 1);
            compare(DBus.SessionBus.calls[0].service, "org.kde.plasmashell");
            compare(DBus.SessionBus.calls[0].member, "activateLauncherMenu");
            button.destroy();
        }
    }
}
