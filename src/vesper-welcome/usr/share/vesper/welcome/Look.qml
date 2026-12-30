// Look.qml
//
// Welcome's page for light or dark mode and the accent color: two preview cards and a swatch for
// each accent. vesper-appearance says what there is and what is set, and makes every change at
// once; the window's own colors follow by themselves. Changes run one after the other, and of
// several quick ones only the last wish counts.
//
// Two groups of radio buttons: Tab goes to the group, the arrow keys choose in it.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

ColumnLayout {
    id: look

    required property int unit // Main.qml's, which follows the font.
    required property Tokens colors // The window's.

    // What is set, by vesper-appearance's word; "" until it has answered.
    property string mode: ""
    property string accent: ""
    property var accents: []
    // What somebody has picked and is not set yet.
    property string wantedMode: ""
    property string wantedAccent: ""
    // What the page shows: a choice is seen at once.
    readonly property string shownMode: wantedMode || mode
    readonly property string shownAccent: wantedAccent || accent
    // The last change didn't take.
    property bool failed: false

    // A choice still has to be set, or is being set.
    readonly property bool pending: wantedMode !== "" || wantedAccent !== ""

    // What the running command was asked for.
    property string askedMode: ""
    property string askedAccent: ""
    property bool busy: false
    // Seconds a change may take (tests set less).
    property int patience: 30

    // A choice has the keyboard focus: it has to be in view, also in a small window.
    signal reached(Item choice)
    // Emitted with each change it asks for (tests listen).
    signal asked(string change)

    // Also when the page comes back: the colors may have been changed elsewhere.
    onVisibleChanged: refresh()
    Component.onCompleted: refresh()

    function refresh() {
        if (visible && !busy)
            start("");
    }

    function choose(kind, value) {
        failed = false;
        if (kind === "mode")
            wantedMode = value;
        else
            wantedAccent = value;
        if (!busy)
            apply();
    }

    // Only what changes: with a mode, vesper-appearance also sets that mode's icons.
    function apply() {
        if (wantedMode === mode)
            wantedMode = "";
        if (wantedAccent === accent)
            wantedAccent = "";
        const change = (wantedMode ? " --mode " + wantedMode : "") + (wantedAccent ? " --accent " + wantedAccent : "");
        if (change !== "") {
            asked(change.trim());
            start(change);
        }
    }

    // Welcome's program stays until it is done, also when the window is closed (Main.qml).
    function start(change) {
        askedMode = wantedMode;
        askedAccent = wantedAccent;
        busy = true;
        appearance.connectSource((change ? "timeout " + patience + " vesper-appearance" + change + " >/dev/null 2>&1; echo status=$?; " : "")
                                 + "timeout 10 vesper-appearance --list; timeout 10 vesper-appearance");
    }

    // The accents' names, a line each, and "mode=light accent=sage"; before them, after a change,
    // its "status=0".
    function answered(text) {
        const state = text.match(/^mode=(light|dark) accent=([a-z]+)$/m);
        const names = text.split("\n").filter(line => /^[a-z]+$/.test(line));
        // In our own order; one we don't know comes last.
        const known = Object.keys(colors.accents);
        accents = known.filter(name => names.includes(name)).concat(names.filter(name => !known.includes(name)));
        mode = state ? state[1] : "";
        accent = state ? state[2] : "";
        busy = false;
        // A failure stays until the next choice, also when another change works meanwhile. One that
        // a newer wish has replaced doesn't matter any more.
        const error = /^status=[1-9]/m.test(text);
        failed = failed || (askedMode !== "" && wantedMode === askedMode && (error || askedMode !== mode))
                        || (askedAccent !== "" && wantedAccent === askedAccent && (error || askedAccent !== accent));
        // Done, or it won't be; a wish that came meanwhile is next.
        if (wantedMode === askedMode)
            wantedMode = "";
        if (wantedAccent === askedAccent)
            wantedAccent = "";
        if (wantedMode || wantedAccent)
            apply();
    }

    P5Support.DataSource {
        id: appearance
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            look.answered(data.stdout);
        }
    }

    spacing: Kirigami.Units.largeSpacing

    // One of a group: the arrow keys choose the neighbor, Tab leaves the group.
    component Choice: QQC2.AbstractButton {
        id: choice
        property bool picked: false
        property bool only: false // Nothing is picked yet: Tab goes to the first one.
        property real radius: 0
        // Qt tells a screen reader these itself when one is turned on, so they have to be right too.
        checkable: true
        autoExclusive: true
        checked: picked
        Accessible.onToggleAction: click()
        onVisualFocusChanged: {
            if (visualFocus)
                look.reached(choice);
        }
        activeFocusOnTab: picked || only || activeFocus
        Accessible.role: Accessible.RadioButton
        Accessible.name: text
        Accessible.checkable: true
        Accessible.checked: picked
        Accessible.onPressAction: click()
        Keys.onReturnPressed: event => pressOnce(event)
        Keys.onEnterPressed: event => pressOnce(event)
        function pressOnce(event) {
            if (!event.isAutoRepeat)
                click();
        }
        Keys.onLeftPressed: neighbor(-1)
        Keys.onUpPressed: neighbor(-1)
        Keys.onRightPressed: neighbor(1)
        Keys.onDownPressed: neighbor(1)
        function neighbor(step) {
            const all = Array.prototype.filter.call(parent.children, item => item instanceof Choice);
            const next = all[(all.indexOf(choice) + step + all.length) % all.length];
            next.forceActiveFocus(Qt.TabFocusReason);
            next.click();
        }
        // Keyboard focus: a ring clear of what it is about, as around Welcome's buttons.
        Rectangle {
            anchors.fill: parent
            anchors.margins: -5
            radius: choice.radius + 5
            color: "transparent"
            border.width: 2
            border.color: look.colors.text
            visible: choice.visualFocus
        }
    }

    // The check mark of what is picked, so that it isn't shown by color alone. Two strokes and no
    // icon: some themes' check mark is a filled disc, which in one color is a dot.
    component Mark: Rectangle {
        id: mark
        property color fill
        property color ink
        width: look.unit
        height: width
        radius: width / 2
        color: fill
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

    Row {
        objectName: "modes"
        Layout.alignment: Qt.AlignHCenter
        spacing: look.unit
        Accessible.role: Accessible.Grouping
        Accessible.name: "Light or dark"

        Repeater {
            model: ["light", "dark"]
            Choice {
                id: card
                required property string modelData
                required property int index
                objectName: "mode-" + modelData
                text: modelData === "light" ? "Light" : "Dark"
                picked: look.shownMode === modelData
                only: look.shownMode === "" && index === 0
                radius: 10
                implicitWidth: look.unit * 9
                implicitHeight: preview.height + label.implicitHeight + Kirigami.Units.smallSpacing
                onClicked: look.choose("mode", modelData)

                // This mode's own colors, whatever the window has.
                Tokens {
                    id: own
                    dark: card.modelData === "dark"
                }

                // The desktop in small: the top bar's words, a window, the dock.
                Rectangle {
                    id: preview
                    width: parent.width
                    height: look.unit * 5
                    radius: card.radius
                    color: own.window
                    border.width: card.picked ? 2 : 1
                    border.color: card.picked || card.hovered ? look.colors.text : look.colors.sub

                    Rectangle {
                        anchors { top: parent.top; right: parent.right; margins: look.unit * 0.4 }
                        width: look.unit * 1.5
                        height: look.unit * 0.2
                        radius: height / 2
                        color: own.sub
                    }
                    Rectangle {
                        anchors { horizontalCenter: parent.horizontalCenter; top: parent.top; topMargin: look.unit }
                        width: look.unit * 5
                        height: look.unit * 2.5
                        radius: 5
                        color: own.hover
                        border.width: 1
                        border.color: own.border
                        Column {
                            anchors { left: parent.left; top: parent.top; margins: look.unit * 0.4 }
                            spacing: look.unit * 0.3
                            Rectangle { width: look.unit * 2.5; height: look.unit * 0.25; radius: height / 2; color: own.text }
                            Rectangle { width: look.unit * 3.5; height: look.unit * 0.2; radius: height / 2; color: own.sub }
                            Rectangle {
                                width: look.unit * 1.6
                                height: look.unit * 0.6
                                radius: height / 2
                                color: own.accents[look.shownAccent] ?? own.sub
                            }
                        }
                    }
                    Rectangle {
                        anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom; bottomMargin: look.unit * 0.3 }
                        width: look.unit * 3
                        height: look.unit * 0.7
                        radius: height / 3
                        color: own.hover
                        border.width: 1
                        border.color: own.border
                    }
                    Mark {
                        objectName: "mark-" + card.modelData
                        visible: card.picked
                        anchors { right: parent.right; bottom: parent.bottom; margins: look.unit * 0.3 }
                        fill: own.text
                        ink: own.window
                    }
                }
                QQC2.Label {
                    id: label
                    anchors { horizontalCenter: parent.horizontalCenter; bottom: parent.bottom }
                    text: card.text
                    color: look.colors.text
                    font.weight: card.picked ? Font.DemiBold : Font.Normal
                    Accessible.ignored: true
                }
            }
        }
    }

    Row {
        objectName: "accents"
        Layout.alignment: Qt.AlignHCenter
        visible: look.accents.length > 0
        spacing: Math.round(look.unit * 0.7)
        Accessible.role: Accessible.Grouping
        Accessible.name: "Accent color"

        Repeater {
            model: look.accents
            Choice {
                id: swatch
                required property string modelData
                required property int index
                objectName: "accent-" + modelData
                text: modelData.charAt(0).toUpperCase() + modelData.slice(1)
                picked: look.shownAccent === modelData
                only: !look.accents.includes(look.shownAccent) && index === 0
                radius: width / 2
                implicitWidth: Math.round(look.unit * 1.6)
                implicitHeight: implicitWidth
                onClicked: look.choose("accent", modelData)
                background: Rectangle {
                    radius: width / 2
                    color: look.colors.accents[swatch.modelData] ?? look.colors.sub
                    border.width: swatch.hovered ? 2 : 0
                    border.color: look.colors.text
                }
                Mark {
                    objectName: "mark-" + swatch.modelData
                    visible: swatch.picked
                    anchors.centerIn: parent
                    fill: "transparent"
                    ink: look.colors.window
                }
            }
        }
    }

    // The picked color by name, for whom the colors look alike.
    QQC2.Label {
        objectName: "accentName"
        Layout.alignment: Qt.AlignHCenter
        visible: look.failed || look.accents.length > 0
        // As wide as the page's cards, not as its words.
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        text: look.failed ? "That didn't work. Colors & Accent in Settings can do it too."
                          : look.shownAccent.charAt(0).toUpperCase() + look.shownAccent.slice(1) || " "
        color: look.colors.sub
        Accessible.role: look.failed ? Accessible.AlertMessage : Accessible.StaticText
        Accessible.name: text
    }
}
