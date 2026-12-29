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

    // Plasma draws an icon below 64 pixels only at 48, 32, 22 or 16, so steps of 16 can all be seen.
    readonly property int smallest: 32
    readonly property int largest: 96
    readonly property int step: 16
    // What the dock is thicker than its icons, with Vesper's style.
    readonly property int frame: 8

    // What Plasma says of each dock: { location, size }. More than one, if somebody has one on a second
    // screen. null while it isn't known.
    property var docks: null
    // Picked, and not there yet; "" and 0 for none.
    property string wantedLocation: ""
    property int wantedSize: 0
    // "" and 0 if there is no dock, or they differ.
    readonly property string location: wantedLocation || common("location", "")
    readonly property int iconSize: wantedSize || common("size", 0)

    // The size of the icons in a dock of this height, as Plasma draws them. Heights that make the same size
    // are the same here: at the bottom Plasma makes no panel thinner than its two rounded edges, 48, so that
    // is what it has when it is asked for the 40 that would do for the smallest icons.
    function drawn(height) {
        const room = height - frame;
        return room >= 64 ? room : [48, 32, 22, 16].find(size => room >= size) || 16;
    }

    // What went wrong.
    property string error: ""
    // Plasma gave no answer when it was last asked.
    property bool silent: false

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
                // No Plasma, or none that takes scripts now.
            }
            const known = Array.isArray(said);
            silent = !known;
            if (known)
                docks = said.map(dock => ({ location: dock.location, size: drawn(dock.height) }));
            const well = known && (!wantedLocation || common("location", "") === wantedLocation)
                         && (!wantedSize || common("size", 0) === wantedSize);
            if (!well && (wantedLocation || wantedSize))
                error = "The dock could not be changed.";
            wantedLocation = "";
            wantedSize = 0;
        });
    }
    function refresh() {
        // A change that is on its way says itself what became of it.
        if (!wantedLocation && !wantedSize)
            run("");
    }

    // Both that are wanted, for only the last answer counts.
    function change() {
        error = "";
        run((wantedLocation ? `docks.forEach(dock => dock.location = "${wantedLocation}");` : "")
            + (wantedSize ? `docks.forEach(dock => dock.height = ${wantedSize + frame});` : ""));
    }
    function move(location) {
        wantedLocation = location;
        change();
    }
    // To the nearest of the slider's sizes: with the arrow keys it goes on from where it is, and somebody may
    // have set another one in Plasma's edit mode.
    function resize(size) {
        wantedSize = smallest + Math.round((size - smallest) / step) * step;
        change();
    }

    ColumnLayout {
        spacing: Kirigami.Units.gridUnit

        Kirigami.InlineMessage {
            id: note
            visible: text !== ""
            type: page.error || page.silent ? Kirigami.MessageType.Error : Kirigami.MessageType.Information
            text: page.error ? page.error
                  : page.silent ? "Plasma doesn't say where the dock is."
                : page.docks === null ? ""
                : page.docks.length === 0 ? "There is no dock now."
                : page.location === "" || page.iconSize === 0 ? "Your docks differ now, or one is on a screen that isn't connected. A choice here goes for all of them." : ""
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
                // A dock that is longer than its edge of the screen makes them smaller by itself.
                about: "How large the apps' icons are, as far as there is room." + (page.iconSize === 0 ? "" : " Now " + page.iconSize + " pixels.")
            }
            QQC2.Slider {
                id: slider
                objectName: "size"
                from: page.smallest
                to: page.largest
                stepSize: page.step
                snapMode: QQC2.Slider.SnapAlways
                value: page.iconSize || 64
                implicitWidth: Kirigami.Units.gridUnit * 10
                Accessible.name: "Icon size"
                onMoved: page.resize(value)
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
