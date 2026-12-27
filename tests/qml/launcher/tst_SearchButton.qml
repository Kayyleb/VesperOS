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

    TestCase {
        name: "SearchButton"
        when: windowShown

        function make() {
            const component = Qt.createComponent("searchbutton/main.qml");
            compare(component.status, Component.Ready, component.errorString());
            const button = component.createObject(root);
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
            button.destroy();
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
