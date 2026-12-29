// tst_SearchButton.qml
//
// The search button in the top bar: it takes the background away from the bar at the top and
// from no other panel, puts a veil behind the bar's widgets instead, and opens the launcher.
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

        // The bar's layout around the button: an item that moves, as Plasma's does.
        function place(button, x) {
            const cell = Qt.createQmlObject("import QtQuick; Item { width: 20; height: 32 }", bar.contentItem);
            cell.x = x;
            button.parent = cell;
            button.width = 20;
            return cell;
        }
        function veil() {
            return Array.prototype.find.call(bar.contentItem.children, item => item.strength !== undefined);
        }

        function test_veil_behind_the_widgets() {
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 0;
            bar.width = 400;
            const button = make(bar.contentItem);
            const cell = place(button, 300);
            const behind = veil();
            verify(behind, "no veil");
            verify(behind.visible && behind.z < 0);
            tryCompare(bar.contentItem, "width", 400);
            behind.place();
            compare(behind.x, 300 - behind.softSide);
            compare(behind.x + behind.width, 400);
            compare(behind.height, 32);
            // Another icon in the tray, a larger screen.
            cell.x = 280;
            tryCompare(behind, "x", 280 - behind.softSide);
            compare(behind.x + behind.width, 400);
            bar.width = 500;
            tryVerify(() => behind.x + behind.width === 500);
            // From right to left the widgets are at the left.
            cell.x = 100;
            tryCompare(behind, "x", 0);
            compare(behind.width, 120 + behind.softSide);
            // Where the bar has its background there is none.
            bar.opacityMode = 1;
            verify(!behind.visible);
            bar.opacityMode = 0;
            verify(behind.visible);
            Plasmoid.location = PlasmaCore.Types.BottomEdge;
            verify(!behind.visible);
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            button.destroy();
            tryVerify(() => !veil(), 5000, "the veil outlives the button");
            cell.destroy();
            bar.width = 100;
        }

        // Strong behind the text, soft at its two ends, and of the color scheme's background.
        function test_veil_as_drawn() {
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 0;
            bar.width = 400;
            const button = make(bar.contentItem);
            const cell = place(button, 300);
            const behind = veil();
            tryCompare(bar.contentItem, "width", 400);
            behind.place();
            // On black, what is seen is the veil's color times its strength.
            bar.color = "#000000";
            const share = (x, y) => grabImage(behind).red(x, y) / 255 / behind.veilColor.r;
            tryVerify(() => Math.abs(share(200 - behind.x + 150, 10) - behind.strength) < 0.02, 5000, "as strong as it says");
            verify(Math.abs(share(300 - behind.x, 23) - behind.strength) < 0.02, "down to the letters' feet");
            verify(share(0, 10) < 0.05);
            verify(share(300 - behind.x, 31) < 0.15);
            button.destroy();
            cell.destroy();
            bar.width = 100;
            bar.color = "#ffffff";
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
