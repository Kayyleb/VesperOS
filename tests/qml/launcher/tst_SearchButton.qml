// tst_SearchButton.qml
//
// The search button in the top bar: it takes the background away from the bar at the top and
// from no other panel, puts a veil behind the bar's widgets instead unless the wallpaper is
// Vesper's, and opens the launcher.
//
// Author: Kayyleb
// Created: 2026-12-27
// License: GPL-3.0-or-later

import QtCore
import QtQuick
import QtTest

import org.kde.kirigami as Kirigami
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

        function init() {
            DBus.SessionBus.calls = [];
            DBus.SessionBus.replies = [];
            Plasmoid.containment.screen = 0;
        }

        // The questions about the wallpaper, and an answer to the last one.
        function asked() {
            return DBus.SessionBus.replies.filter(reply => reply.message.member === "wallpaper");
        }
        function wallpaper(image, plugin = "org.kde.image") {
            asked().pop().answer({ wallpaperPlugin: plugin, Image: image });
        }

        // On somebody's own picture, unless another one is said.
        function make(parent = root, image = "file:///home/somebody/beach.jpg") {
            const component = Qt.createComponent("searchbutton/main.qml");
            compare(component.status, Component.Ready, component.errorString());
            const button = component.createObject(parent);
            verify(button);
            wallpaper(image);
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
            compare(behind.x, 300 - behind.softSide);
            compare(behind.x + behind.width, 400);
            compare(behind.height, 32);
            // Another icon in the tray, a larger screen.
            cell.x = 280;
            compare(behind.x, 280 - behind.softSide);
            compare(behind.x + behind.width, 400);
            bar.width = 500;
            tryVerify(() => behind.x + behind.width === 500);
            // A narrow bar, where the widgets take more than half: still to the end.
            cell.x = 100;
            compare(behind.x, 100 - behind.softSide);
            compare(behind.x + behind.width, 500);
            // From right to left the widgets are at the left.
            behind.mirrored = true;
            compare(behind.x, 0);
            compare(behind.width, 120 + behind.softSide);
            behind.mirrored = false;
            // Something around it moves, which its own cell doesn't tell.
            const around = Qt.createQmlObject("import QtQuick; Item { x: 30 }", bar.contentItem);
            cell.parent = around;
            compare(behind.x, 130 - behind.softSide);
            around.x = 40;
            compare(behind.x, 140 - behind.softSide);
            cell.parent = bar.contentItem;
            around.destroy();
            // Removed in Plasma's menu, and Undo.
            button.parent = null;
            tryVerify(() => !behind.visible);
            button.parent = cell;
            tryVerify(() => behind.visible && behind.parent === bar.contentItem);
            compare(behind.x, 100 - behind.softSide);
            // Where the bar has its background there is none.
            bar.opacityMode = 1;
            verify(!behind.visible);
            bar.opacityMode = 0;
            verify(behind.visible);
            Plasmoid.location = PlasmaCore.Types.BottomEdge;
            verify(!behind.visible);
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            verify(behind.visible);
            button.destroy();
            tryVerify(() => !veil(), 5000, "the veil outlives the button");
            cell.destroy();
            bar.width = 100;
        }

        function test_veil_only_on_other_wallpapers_data() {
            const own = [["", "org.kde.image"], ["file:///usr/share/wallpapers/Vesper/", "org.kde.image"], ["/usr/share/wallpapers/VesperMoon", "org.kde.image"],
                         ["file:///usr/share/wallpapers/Vesper/contents/images/1920x1080.png", "org.kde.image"]];
            const others = [["file:///usr/share/wallpapers/Next/", "org.kde.image"], ["file:///usr/share/wallpapers/Vesper-misty-lake/", "org.kde.image"], ["file:///home/a/usr/share/wallpapers/Vesper/", "org.kde.image"],
                            ["file:///home/a/Vesper.png", "org.kde.image"], ["", "org.kde.color"], ["file:///usr/share/wallpapers/Vesper/", "org.kde.slideshow"]];
            return own.map(([image, plugin]) => ({ tag: plugin + " " + image, image: image, plugin: plugin, veil: false }))
                .concat(others.map(([image, plugin]) => ({ tag: plugin + " " + image, image: image, plugin: plugin, veil: true })));
        }

        function test_veil_only_on_other_wallpapers(data) {
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 0;
            const button = make(bar.contentItem, "");
            compare(asked().length, 1);
            const message = asked()[0].message;
            compare(message.service + message.path + " " + message.iface, "org.kde.plasmashell/PlasmaShell org.kde.PlasmaShell");
            compare(message.signature, "(u)");
            compare(message.arguments, [0]);
            verify(!veil().visible, "on Vesper's own");
            // Its screen has another number: asked again. Until the answer it stays.
            Plasmoid.containment.screen = 1;
            compare(asked().length, 2);
            compare(asked()[1].message.arguments, [1]);
            wallpaper(data.image, data.plugin);
            compare(veil().visible, data.veil);
            // No screen: nothing to ask.
            Plasmoid.containment.screen = -1;
            compare(asked().length, 2);
            // An error changes nothing, and an answer that comes after a newer question doesn't count.
            Plasmoid.containment.screen = 0;
            asked()[2].answer(undefined, true);
            compare(veil().visible, data.veil);
            // Nor does an empty one: Plasma has no desktop there yet.
            Plasmoid.containment.screen = 2;
            asked().pop().answer({});
            compare(veil().visible, data.veil);
            DBus.SessionBus.replies.pop();
            Plasmoid.containment.screen = 1;
            Plasmoid.containment.screen = 0;
            asked()[3].answer({ wallpaperPlugin: "org.kde.image", Image: data.veil ? "" : "file:///other.png" });
            compare(veil().visible, data.veil);
            wallpaper(data.veil ? "" : "file:///other.png");
            compare(veil().visible, !data.veil);
            button.destroy();
            tryVerify(() => !veil());
        }

        // Without a picture of its own the desktop has the look's.
        Settings {
            id: kdeglobals
            location: StandardPaths.writableLocation(StandardPaths.ConfigLocation) + "/kdeglobals"
            category: "KDE"
        }
        function test_veil_on_another_look() {
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 0;
            const button = make(bar.contentItem, "");
            verify(!veil().visible, "nothing set");
            for (const [name, there] of [["org.kde.breeze.desktop", true], ["org.vesper.desktop.light", false], ["org.kde.breezedark.desktop", true], ["org.vesper.desktop", false]]) {
                kdeglobals.setValue("LookAndFeelPackage", name);
                kdeglobals.sync();
                Plasmoid.containment.screen++;
                wallpaper("");
                compare(veil().visible, there, name);
            }
            button.destroy();
            tryVerify(() => !veil());
        }

        // Plasma writes its settings anew for each new picture: launcher_qml_test.sh does it here.
        function test_a_new_wallpaper_is_noticed() {
            Plasmoid.location = PlasmaCore.Types.TopEdge;
            bar.opacityMode = 0;
            const button = make(bar.contentItem, "");
            // The first look at the file, and then the changes: at least two more.
            const before = asked().length;
            tryVerify(() => asked().length >= before + 3, 10000, "asked " + asked().length + " times");
            wallpaper("file:///other.png");
            verify(veil().visible);
            button.destroy();
            tryVerify(() => !veil());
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
            // On black, what is seen is the veil's color times its strength.
            bar.color = "#000000";
            const share = (x, y) => grabImage(behind).red(x, y) / 255 / behind.veilColor.r;
            const middle = 100;
            tryVerify(() => Math.abs(share(middle, 10) - behind.strength) < 0.02, 5000, "as strong as it says");
            // The bar's widgets are from 4 to 28.
            verify(Math.abs(share(behind.softSide, 27) - behind.strength) < 0.02, "down to the letters' feet");
            verify(share(0, 10) < 0.05);
            verify(share(middle, 31) < 0.15);
            // Another color scheme.
            behind.Kirigami.Theme.backgroundColor = "#400000";
            tryVerify(() => Math.abs(grabImage(behind).red(middle, 10) - 64 * behind.strength) < 3, 5000, "the old color");
            // Wider while the bar is opaque: soft where the new end is, once it is seen again.
            behind.Kirigami.Theme.backgroundColor = "#ff0000";
            tryVerify(() => Math.abs(share(middle, 10) - behind.strength) < 0.02);
            bar.opacityMode = 1;
            cell.x = 200;
            wait(50);
            bar.opacityMode = 0;
            tryVerify(() => Math.abs(share(behind.softSide, 10) - behind.strength) < 0.02 && share(0, 10) < 0.05);
            // And from right to left.
            behind.mirrored = true;
            tryVerify(() => Math.abs(share(1, 10) - behind.strength) < 0.02 && share(behind.width - 1, 10) < 0.05);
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
