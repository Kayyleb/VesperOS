// Dock.qml
//
// Vesper Settings: the Dock page. Where the dock is, and how large its icons are. The dock is a panel of
// Plasma's: a script in plasmashell's own language, sent over D-Bus, changes that panel's edge and height
// and nothing else, so its apps stay as they are. Plasma keeps both. Everything else about the dock is in
// Plasma's edit mode, a button away.
//
// Main.qml shows it; the frame is OwnPage.qml.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

OwnPage {
    id: page

    title: "Dock"

    // Plasma draws an icon below 64 pixels only at 32 or 48, so steps of 16 are those that can be seen.
    readonly property int smallest: 32
    readonly property int largest: 96
    readonly property int step: 16
    // What the dock is thicker than its icons, with Vesper's style.
    readonly property int frame: 8

    // What Plasma says of each dock: { location, height }. More than one, if somebody has one on a second
    // screen. null while it isn't known.
    property var docks: null
    // Picked, and not there yet: a location, a height; "" and 0 for none.
    property string wantedLocation: ""
    property int wantedHeight: 0
    // "" and 0 if there is no dock, or they differ.
    readonly property string location: wantedLocation || common("location", "")
    readonly property int thickness: wantedHeight || common("height", 0)

    // The size of the icons in a dock of this height, as Plasma draws them.
    readonly property int iconSize: {
        const room = thickness - frame;
        return room >= 64 ? room : room >= 48 ? 48 : 32;
    }

    // What went wrong with a change.
    property string error: ""

    function common(key, otherwise) {
        return docks && docks.length > 0 && docks.every(dock => dock[key] === docks[0][key]) ? docks[0][key] : otherwise;
    }

    onCurrentChanged: if (current) {
        error = "";
        refresh();
    }
    // Back from Plasma's edit mode.
    readonly property bool windowActive: Window.active
    onWindowActiveChanged: if (current && windowActive)
        refresh();

    PlasmaShell {
        id: plasma
    }
    readonly property alias inFlight: plasma.inFlight // for the tests

    // The dock is the panel with the apps' icons. If there is none, the one with Vesper's launcher.
    readonly property string script: `
        function having(types) {
            return panels().filter(panel => panel.widgets().some(widget => types.includes(widget.type)));
        }
        let docks = having(["org.kde.plasma.icontasks", "org.kde.plasma.taskmanager"]);
        if (docks.length === 0)
            docks = having(["org.vesper.launcher"]);
        CHANGE
        print(JSON.stringify(docks.map(dock => ({ location: dock.location, height: dock.height }))));`

    // Runs change, a line for the script, and shows what is then.
    function run(change) {
        plasma.next();
        plasma.call("evaluateScript", [script.replace("CHANGE", change)], "(s)", reply => {
            let said = null;
            try {
                said = JSON.parse(reply.value);
            } catch (error) {
                // No Plasma, or none that takes scripts.
            }
            docks = Array.isArray(said) ? said : [];
            const well = (!wantedLocation || common("location", "") === wantedLocation)
                         && (!wantedHeight || common("height", 0) === wantedHeight);
            wantedLocation = "";
            wantedHeight = 0;
            if (!well)
                error = "The dock could not be changed.";
        });
    }
    function refresh() {
        // A change that is on its way says itself what became of it.
        if (!wantedLocation && !wantedHeight)
            run("");
    }

    // Both that are wanted, for only the last answer counts.
    function change() {
        error = "";
        run((wantedLocation ? `docks.forEach(dock => dock.location = "${wantedLocation}");` : "")
            + (wantedHeight ? `docks.forEach(dock => dock.height = ${wantedHeight});` : ""));
    }
    function move(location) {
        wantedLocation = location;
        change();
    }
    function resize(iconSize) {
        wantedHeight = Math.round(iconSize) + frame;
        change();
    }

    ColumnLayout {
        spacing: Kirigami.Units.gridUnit

        Kirigami.InlineMessage {
            id: note
            visible: text !== ""
            type: page.error ? Kirigami.MessageType.Error : Kirigami.MessageType.Information
            text: page.error ? page.error
                : page.docks === null ? ""
                : page.docks.length === 0 ? "There is no dock now."
                : page.location === "" || page.thickness === 0 ? "Your docks differ now. A choice here goes for all of them." : ""
            Layout.fillWidth: true
        }

        RowLayout {
            enabled: page.docks !== null && page.docks.length > 0
            spacing: Kirigami.Units.gridUnit
            Layout.margins: Kirigami.Units.largeSpacing
            Layout.bottomMargin: 0

            Words {
                name: "Position"
                about: "Where the dock is on the screen."
            }
            Segments {
                name: "Position"
                prefix: "position-"
                options: [{ id: "bottom", name: "Bottom" }, { id: "left", name: "Left" }]
                picked: page.location
                onReached: item => page.show(item)
                onChosen: id => page.move(id)
            }
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        RowLayout {
            enabled: page.docks !== null && page.docks.length > 0
            spacing: Kirigami.Units.gridUnit
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing

            Words {
                name: "Icon size"
                about: page.thickness === 0 ? "How large the apps' icons are." : "How large the apps' icons are. Now " + page.iconSize + " pixels."
            }
            QQC2.Slider {
                id: slider
                objectName: "size"
                from: page.smallest
                to: page.largest
                stepSize: page.step
                snapMode: QQC2.Slider.SnapAlways
                value: page.iconSize
                implicitWidth: Kirigami.Units.gridUnit * 10
                Accessible.name: "Icon size"
                // Its value is Plasma's again, once that is known.
                onMoved: {
                    page.resize(value);
                    value = Qt.binding(() => page.iconSize);
                }
                onVisualFocusChanged: if (visualFocus)
                    page.show(slider)
            }
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        ColumnLayout {
            spacing: Kirigami.Units.smallSpacing
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
            Layout.bottomMargin: Kirigami.Units.largeSpacing

            Words {
                name: "More"
                about: "To keep an app in the dock, right-click its icon there. To change the order, drag the icons. Hiding the dock, and all the rest, is in Plasma's edit mode, behind the gear at the dock's end."
            }
            QQC2.Button {
                id: edit
                text: "Edit Mode"
                icon.name: "document-edit"
                onClicked: plasma.edit()
                onVisualFocusChanged: if (visualFocus)
                    page.show(edit)
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
        }
    }
}
