// Appearance.qml
//
// Vesper Settings: the Appearance page. Light or dark, the accent color and the wallpaper. Mode and
// accent are changed by Look.qml, which the switch in the window's header uses too. The wallpaper is
// Plasma's: its desktop says over D-Bus what it shows, and takes another picture. What there is to choose
// from says /usr/lib/vesper/settings-looks. Everything else (other color schemes, a slideshow, a
// picture for each screen) is on KDE's pages, a button away.
//
// Main.qml shows it; the frame is OwnPage.qml.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtCore
import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Dialogs
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support
import org.kde.plasma.workspace.dbus as DBus

OwnPage {
    id: page

    title: "Appearance"

    // Bound by Main.qml.
    required property Look look

    readonly property string program: "/usr/lib/vesper/settings-looks"
    property string command: program // Tests have another one.

    // { id, light, dark }: a color each.
    property var accents: []
    // { image, name, light, dark }: what Plasma takes, and the pictures to show here.
    property var wallpapers: []
    // The picture on the desktop, a path; "" if it is something else, or not known.
    property string picture: ""
    // One that somebody has picked and is not there yet.
    property string wantedPicture: ""
    readonly property string shownPicture: wantedPicture || picture
    // Why no picture is picked, or what went wrong.
    property string note: ""
    property bool noteIsError: false

    // Plasma says "" for a wallpaper that nobody has changed: the look's own (its "defaults" file).
    readonly property string standard: "/usr/share/wallpapers/Vesper"

    onCurrentChanged: if (current) {
        note = "";
        noteIsError = false;
        refresh();
    }
    // Back from KDE's pages, which are windows of their own.
    readonly property bool windowActive: Window.active
    onWindowActiveChanged: if (current && windowActive)
        refresh();

    function refresh() {
        asked++;
        source.connectSource("timeout 10 " + command + " # " + asked);
        readPicture();
    }

    // --- What there is ----------------------------------------------------------------

    // Each run has a number, for the shell a comment: only the last one's answer counts.
    property int asked: 0

    P5Support.DataSource {
        id: source
        engine: "executable"
        onNewData: (command, data) => {
            disconnectSource(command);
            if (!command.endsWith(" # " + page.asked))
                return;
            let said = null;
            try {
                said = JSON.parse(data.stdout);
            } catch (error) {
                // The mode is still there to change, and KDE's pages.
                said = { accent: "", accents: [], wallpapers: [] };
            }
            // Only if they differ: a new list makes every choice anew, and the keyboard loses its place.
            if (JSON.stringify(page.accents) !== JSON.stringify(said.accents))
                page.accents = said.accents;
            if (JSON.stringify(page.wallpapers) !== JSON.stringify(said.wallpapers))
                page.wallpapers = said.wallpapers;
            page.known = true;
            // While one is being set, that one counts.
            if (page.look.wantedAccent === "" && page.look.settingAccent === "")
                page.look.accent = said.accent;
        }
    }

    // --- The wallpaper ----------------------------------------------------------------

    // Replies still on their way, kept so they aren't collected before they finish.
    property var inFlight: []
    // Only the last question's answers count.
    property int round: 0

    property int screenCount: Qt.application.screens.length
    function screens() {
        return Array.from({ length: Math.max(1, screenCount) }, (_, i) => i);
    }

    // Plasma's desktop: member(args), then done(reply) unless something newer was asked for.
    function call(member, args, signature, done) {
        const now = round;
        const reply = DBus.SessionBus.asyncCall({
            service: "org.kde.plasmashell", path: "/PlasmaShell", iface: "org.kde.PlasmaShell",
            member: member, arguments: args, signature: signature
        });
        inFlight.push(reply);
        let handled = false;
        const finish = () => {
            if (handled)
                return;
            handled = true;
            inFlight.splice(inFlight.indexOf(reply), 1);
            if (now === round)
                done(reply);
        };
        reply.finished.connect(finish);
        if (reply.isFinished)
            finish();
    }

    // A path, from what Plasma has: a path or a file's address, a folder's with or without "/" at the end.
    function pathOf(image) {
        let path = String(image);
        if (path.startsWith("file://")) {
            path = path.slice(7);
            try {
                path = decodeURIComponent(path);
            } catch (error) {
                // KDE's plasma-apply-wallpaperimage writes "file://" and the bare path: a "%" is one.
            }
        }
        return path === "" ? standard : path.replace(/\/+$/, "");
    }

    function addressOf(path) {
        return "file://" + path.split("/").map(encodeURIComponent).join("/");
    }

    function readPicture() {
        round++;
        const shown = [];
        let open = screens().length;
        for (const screen of screens()) {
            call("wallpaper", [screen], "(u)", reply => {
                // Nothing for a screen that Plasma doesn't have, for example one that mirrors another.
                if (!reply.isError && reply.value && reply.value.wallpaperPlugin)
                    shown.push(reply.value);
                if (--open === 0)
                    page.pictureRead(shown);
            });
        }
    }

    function pictureRead(shown) {
        const wanted = wantedPicture;
        const plugins = shown.map(one => String(one.wallpaperPlugin.value));
        const paths = shown.map(one => one.Image ? pathOf(one.Image.value) : "");
        const same = shown.length > 0 && plugins.every(plugin => plugin === "org.kde.image")
                     && paths.every(path => path === paths[0]);
        picture = same ? paths[0] : "";
        wantedPicture = "";
        if (wanted !== "") {
            noteIsError = picture !== wanted;
            note = noteIsError ? "The wallpaper could not be changed." : "";
        } else if (!noteIsError) {
            note = same ? "" : shown.length === 0 ? "Plasma doesn't say which wallpaper it shows."
                 : plugins.every(plugin => plugin === "org.kde.image") ? "Your screens have different wallpapers now. A picture chosen here goes on all of them."
                                                                       : "The desktop shows something other than a picture now, a slideshow for example.";
        }
    }

    function setPicture(path) {
        round++;
        noteIsError = false;
        note = "";
        wantedPicture = path;
        let open = screens().length;
        for (const screen of screens()) {
            // Whether it is there, Plasma says when it is asked.
            call("setWallpaper", ["org.kde.image", { Image: addressOf(path) }, screen], "(sa{sv}u)", () => {
                if (--open === 0)
                    page.readPicture();
            });
        }
    }

    // A picture from somewhere else, the last one that was chosen here or on the desktop. It stays in
    // the list when another is picked, as long as the window is open: that is the way back to it.
    property string ownPicture: ""
    readonly property string strange: !known || wallpapers.some(one => one.image === shownPicture) ? "" : shownPicture
    // Only a file: a folder is a wallpaper that settings-looks couldn't read, with no picture to show.
    onStrangeChanged: if (/\.[^/.]+$/.test(strange))
        ownPicture = strange
    // The list of wallpapers is there.
    property bool known: false

    // It comes first, before the wallpapers.
    readonly property var pictures: {
        const path = ownPicture;
        if (path === "")
            return wallpapers;
        const file = path.slice(path.lastIndexOf("/") + 1);
        return [{ image: path, name: file.replace(/(.)\.[^.]*$/, "$1"), light: path, dark: path }].concat(wallpapers);
    }

    FileDialog {
        id: dialog
        title: "Choose a Picture"
        currentFolder: StandardPaths.writableLocation(StandardPaths.PicturesLocation)
        nameFilters: ["Pictures (*.png *.jpg *.jpeg *.webp *.avif *.jxl *.svg *.svgz)"]
        onAccepted: page.take(selectedFile)
    }
    // Plasma's dialog also offers what is on a phone or in the network. The desktop can't show that.
    function take(file) {
        if (String(file).startsWith("file:///")) {
            setPicture(pathOf(file));
            return;
        }
        note = "Only a picture on this computer can be the wallpaper. Copy it here first.";
        noteIsError = true;
    }

    // --- The page ---------------------------------------------------------------------

    // Scrolls until item can be seen whole, or its beginning.
    function show(item) {
        const view = page.flickable;
        const top = item.mapToItem(view.contentItem, 0, 0).y - Kirigami.Units.gridUnit;
        const bottom = top + item.height + Kirigami.Units.gridUnit * 2;
        if (top < view.contentY)
            page.scroll(top - view.contentY);
        else if (bottom > view.contentY + view.height)
            page.scroll(Math.min(top - view.contentY, bottom - view.contentY - view.height));
    }

    // A check mark on a round field: what is picked isn't shown by color alone.
    component Mark: Rectangle {
        id: mark
        property color ink
        width: Kirigami.Units.gridUnit
        height: width
        radius: width / 2
        Item {
            readonly property real stroke: mark.width * 0.11
            anchors.centerIn: parent
            anchors.verticalCenterOffset: -mark.width * 0.07
            width: mark.width * 0.54
            height: mark.width * 0.3
            rotation: -45
            Rectangle {
                width: parent.stroke
                height: parent.height
                radius: width / 2
                color: mark.ink
                antialiasing: true
            }
            Rectangle {
                anchors.bottom: parent.bottom
                width: parent.width
                height: parent.stroke
                radius: height / 2
                color: mark.ink
                antialiasing: true
            }
        }
    }

    // What a row is about, at its left.
    component Words: ColumnLayout {
        property alias name: name.text
        property alias about: about.text
        spacing: 0
        Layout.fillWidth: true
        QQC2.Label {
            id: name
            font.weight: Font.Medium
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }
        QQC2.Label {
            id: about
            color: Kirigami.Theme.disabledTextColor
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }
    }

    ColumnLayout {
        spacing: Kirigami.Units.gridUnit

        RowLayout {
            spacing: Kirigami.Units.gridUnit
            Layout.margins: Kirigami.Units.largeSpacing
            Layout.bottomMargin: 0

            Words {
                name: "Mode"
                about: "Light or dark, for the whole desktop."
            }
            Rectangle {
                implicitWidth: modes.implicitWidth + 6
                implicitHeight: modes.implicitHeight + 6
                radius: 11
                color: Qt.alpha(Kirigami.Theme.textColor, 0.06)
                border.width: 1
                border.color: Qt.alpha(Kirigami.Theme.textColor, 0.13)
                Row {
                    id: modes
                    anchors.centerIn: parent
                    spacing: 2
                    Accessible.role: Accessible.Grouping
                    Accessible.name: "Mode"
                    Repeater {
                        model: ["light", "dark"]
                        Choice {
                            id: half
                            required property string modelData
                            objectName: "mode-" + modelData
                            text: modelData === "light" ? "Light" : "Dark"
                            picked: page.look.shownMode === modelData
                            radius: 8
                            leftPadding: Kirigami.Units.gridUnit
                            rightPadding: leftPadding
                            topPadding: Kirigami.Units.smallSpacing + 2
                            bottomPadding: topPadding
                            onReached: page.show(half)
                            onClicked: page.look.choose("mode", modelData)
                            background: Rectangle {
                                radius: half.radius
                                color: half.picked ? Kirigami.Theme.highlightColor
                                                   : Qt.alpha(Kirigami.Theme.textColor, half.hovered ? 0.08 : 0)
                            }
                            contentItem: QQC2.Label {
                                text: half.text
                                color: half.picked ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                                horizontalAlignment: Text.AlignHCenter
                                Accessible.ignored: true
                            }
                        }
                    }
                }
            }
        }

        Kirigami.Separator {
            visible: page.accents.length > 0
            Layout.fillWidth: true
        }

        RowLayout {
            visible: page.accents.length > 0
            spacing: Kirigami.Units.gridUnit
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing

            Words {
                name: "Accent color"
                // By name too, for whom the colors look alike.
                about: page.look.shownAccent === "" ? "For selections, switches and highlights. Now another color scheme is set."
                     : "For selections, switches and highlights. Now " + page.look.shownAccent.charAt(0).toUpperCase() + page.look.shownAccent.slice(1) + "."
            }
            Row {
                spacing: Math.round(Kirigami.Units.gridUnit * 0.7)
                Accessible.role: Accessible.Grouping
                Accessible.name: "Accent color"
                Repeater {
                    model: page.accents
                    Choice {
                        id: swatch
                        required property var modelData
                        required property int index
                        objectName: "accent-" + modelData.id
                        text: modelData.id.charAt(0).toUpperCase() + modelData.id.slice(1)
                        picked: page.look.shownAccent === modelData.id
                        first: index === 0 && !page.accents.some(one => one.id === page.look.shownAccent)
                        implicitWidth: Math.round(Kirigami.Units.gridUnit * 1.6)
                        implicitHeight: implicitWidth
                        radius: width / 2
                        onReached: page.show(swatch)
                        onClicked: page.look.choose("accent", modelData.id)
                        QQC2.ToolTip.text: text
                        QQC2.ToolTip.visible: hovered
                        QQC2.ToolTip.delay: Kirigami.Units.toolTipDelay
                        background: Rectangle {
                            radius: swatch.radius
                            color: swatch.modelData[page.look.shownMode]
                            border.width: swatch.hovered && !swatch.picked ? 2 : 0
                            border.color: Kirigami.Theme.textColor
                        }
                        Mark {
                            visible: swatch.picked
                            anchors.centerIn: parent
                            color: "transparent"
                            // White or nearly black, whichever can be seen on it.
                            ink: Kirigami.ColorUtils.brightnessForColor(swatch.modelData[page.look.shownMode]) === Kirigami.ColorUtils.Dark ? "#ffffff" : "#111113"
                        }
                    }
                }
            }
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        RowLayout {
            spacing: Kirigami.Units.gridUnit
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing

            Words {
                name: "Wallpaper"
                about: "The picture behind your windows, on every screen."
            }
            QQC2.Button {
                id: choose
                text: "Choose a Picture…"
                icon.name: "document-open"
                onClicked: dialog.open()
                onVisualFocusChanged: if (visualFocus)
                    page.show(choose)
                Keys.onReturnPressed: dialog.open()
                Keys.onEnterPressed: dialog.open()
            }
        }

        Kirigami.InlineMessage {
            visible: page.note !== ""
            type: page.noteIsError ? Kirigami.MessageType.Error : Kirigami.MessageType.Information
            text: page.note
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }

        Flow {
            id: grid
            visible: page.pictures.length > 0
            spacing: Kirigami.Units.gridUnit
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
            Accessible.role: Accessible.Grouping
            Accessible.name: "Wallpaper"
            readonly property int columns: Math.max(2, Math.floor((width + spacing) / (Kirigami.Units.gridUnit * 9)))
            readonly property int cell: Math.floor((width - spacing * (columns - 1)) / columns)

            Repeater {
                model: page.pictures
                Choice {
                    id: tile
                    required property var modelData
                    required property int index
                    objectName: "wallpaper-" + modelData.name
                    text: modelData.name
                    picked: page.shownPicture === modelData.image
                    first: index === 0 && !page.pictures.some(one => one.image === page.shownPicture)
                    radius: 10
                    width: grid.cell
                    padding: 0
                    onReached: page.show(tile)
                    onClicked: page.setPicture(modelData.image)
                    contentItem: ColumnLayout {
                        spacing: Kirigami.Units.smallSpacing
                        Kirigami.ShadowedImage {
                            // As the desktop shows it in this mode.
                            source: page.addressOf(tile.modelData[page.look.shownMode])
                            sourceSize.width: 640
                            asynchronous: true
                            fillMode: Image.PreserveAspectCrop
                            radius: tile.radius
                            color: Qt.alpha(Kirigami.Theme.textColor, 0.06)
                            border.width: tile.picked ? 2 : 1
                            border.color: tile.picked || tile.hovered ? Kirigami.Theme.textColor : Qt.alpha(Kirigami.Theme.textColor, 0.13)
                            Layout.fillWidth: true
                            Layout.preferredHeight: Math.round(grid.cell * 10 / 16)
                            Mark {
                                visible: tile.picked
                                anchors { right: parent.right; bottom: parent.bottom; margins: Kirigami.Units.smallSpacing * 2 }
                                color: Kirigami.Theme.textColor
                                ink: Kirigami.Theme.backgroundColor
                            }
                        }
                        QQC2.Label {
                            text: tile.modelData.name
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                            horizontalAlignment: Text.AlignHCenter
                            font.weight: tile.picked ? Font.Medium : Font.Normal
                            Accessible.ignored: true
                            Layout.fillWidth: true
                        }
                    }
                }
            }
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        ColumnLayout {
            spacing: Kirigami.Units.largeSpacing
            Layout.margins: Kirigami.Units.largeSpacing
            Layout.topMargin: 0
            Words {
                name: "More"
                about: "Other color schemes, a slideshow, or a picture for each screen are on Plasma's own pages."
            }
            Flow {
                spacing: Kirigami.Units.largeSpacing
                Layout.fillWidth: true
                Repeater {
                    model: [{ id: "kcm_colors", name: "Color Schemes", icon: "preferences-desktop-color" },
                            { id: "kcm_wallpaper", name: "Wallpaper Options", icon: "preferences-desktop-wallpaper" }]
                    QQC2.Button {
                        required property var modelData
                        text: modelData.name
                        icon.name: modelData.icon
                        onClicked: page.openSettingsPage(modelData.id)
                        onVisualFocusChanged: if (visualFocus)
                            page.scroll(Infinity)
                        Keys.onReturnPressed: page.openSettingsPage(modelData.id)
                        Keys.onEnterPressed: page.openSettingsPage(modelData.id)
                    }
                }
            }
        }
    }
}
