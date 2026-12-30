// Office.qml
//
// The card on Welcome's page about apps that installs LibreOffice from Flathub in one click, and
// shows how far that is. The helper welcome-libreoffice does the work, in a unit of its own, so it
// goes on when Welcome closes; this only asks it for the state. Without Flathub there is no card.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

Rectangle {
    id: office

    required property int unit // Main.qml's, which follows the font.
    required property Tokens colors // The window's.
    required property string helper

    // The helper's words: available, installing, installed, failed or unavailable; "" until it
    // has answered.
    property string stage: ""
    property int percent: 0
    property string reason: "" // offline, space, refused or other
    property string asking: "" // The command at work.
    // From the click until the installation runs by itself: Welcome's end would stop it.
    readonly property bool pending: asking.startsWith(helper + " install;")

    // The keyboard focus is in the card: it has to be in view, also in a small window.
    signal reached(Item item)

    readonly property string words: {
        switch (stage) {
        case "installing": return "Downloading and installing. It goes on when you close Welcome.";
        case "installed": return "Installed. You'll find it in the launcher.";
        case "failed":
            switch (reason) {
            // In the past tense: it may have been hours ago.
            case "offline": return "Flathub couldn't be reached. Connect to the internet, then try again.";
            case "space": return "There wasn't enough room on the disk. It needs about 3 GB.";
            case "refused": return "Not installed. That needs an administrator's password.";
            default: return "That didn't work. Discover can install it too.";
            }
        default: return "Documents, spreadsheets and slides. A download of about 1 GB.";
        }
    }

    function ask(command) {
        asking = command;
        helperRuns.connectSource(command);
    }

    function refresh() {
        if (visible && asking === "")
            ask(helper + " state");
    }

    // Shown at once; what was asked before says nothing any more.
    function install() {
        if (stage === "installing")
            return;
        const focused = button.activeFocus;
        if (asking !== "")
            helperRuns.disconnectSource(asking);
        percent = 0;
        stage = "installing";
        // The button is gone, so the focus moves to the words that take its place.
        if (focused)
            status.forceActiveFocus();
        ask(helper + " install; " + helper + " state");
    }

    function answered(text) {
        const said = text.trim().split(" ");
        asking = "";
        // Never back: an answer can fall into the moment in which the helper writes the next one.
        percent = said[0] === "installing" ? Math.max(percent, Number(said[1]) || 0) : 0;
        reason = said[0] === "failed" ? said[1] || "" : "";
        stage = ["available", "installing", "installed", "failed"].includes(said[0]) ? said[0] : "unavailable";
    }

    P5Support.DataSource {
        id: helperRuns
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            office.answered(data.stdout);
        }
    }

    Timer {
        interval: 1000
        repeat: true
        running: office.visible && office.stage === "installing"
        onTriggered: office.refresh()
    }

    // Also when the page comes back: it goes on meanwhile.
    onVisibleChanged: refresh()
    Component.onCompleted: refresh()

    // Its place is kept while the helper hasn't answered, so the page doesn't jump.
    opacity: stage === "" || stage === "unavailable" ? 0 : 1
    enabled: opacity > 0
    implicitWidth: unit * 26
    // As high with the progress as without it, so the words above stay where they are.
    implicitHeight: Math.max(row.implicitHeight + 2 * unit, unit * 5.6)
    radius: colors.cardRadius
    color: colors.hover
    border.color: colors.border
    Accessible.role: Accessible.Grouping
    Accessible.name: "LibreOffice"
    Accessible.ignored: opacity === 0

    GridLayout {
        id: row
        visible: office.opacity > 0 // Else a screen reader would still find what is in it.
        anchors.fill: parent
        anchors.margins: office.unit
        columnSpacing: office.unit
        rowSpacing: office.unit * 0.6
        // The button goes below the words where there is no room beside them.
        readonly property bool narrow: office.width < office.unit * 22
        columns: narrow ? 2 : 3

        Kirigami.Icon {
            source: "x-office-document"
            Layout.preferredWidth: office.unit * 2.5
            Layout.preferredHeight: office.unit * 2.5
            Accessible.ignored: true
        }

        ColumnLayout {
            spacing: Math.round(office.unit * 0.2)
            Layout.fillWidth: true
            QQC2.Label {
                text: "LibreOffice"
                color: office.colors.text
                font.weight: Font.DemiBold
                Layout.fillWidth: true
                Accessible.ignored: true // The card's name.
            }
            QQC2.Label {
                id: status
                objectName: "officeStatus"
                text: office.words
                color: office.colors.sub
                wrapMode: Text.Wrap
                Layout.fillWidth: true
                Accessible.role: office.stage === "failed" ? Accessible.AlertMessage : Accessible.StaticText
                Accessible.name: text
                onActiveFocusChanged: {
                    if (activeFocus)
                        office.reached(office);
                }
            }
            RowLayout {
                visible: office.stage === "installing"
                spacing: office.unit * 0.6
                Rectangle {
                    objectName: "officeProgress"
                    implicitHeight: Math.round(office.unit * 0.35)
                    radius: height / 2
                    color: office.colors.border
                    Layout.fillWidth: true
                    Accessible.role: Accessible.ProgressBar
                    Accessible.name: "LibreOffice, " + office.percent + " percent"
                    Rectangle {
                        height: parent.height
                        radius: parent.radius
                        width: Math.max(height, parent.width * office.percent / 100)
                        color: Kirigami.Theme.highlightColor
                    }
                }
                QQC2.Label {
                    objectName: "officePercent"
                    text: office.percent + "%"
                    color: office.colors.sub
                    Accessible.ignored: true // The bar's name.
                }
            }
        }

        // It says where it goes: only this contacts Flathub.
        QQC2.Button {
            id: button
            objectName: "officeButton"
            visible: office.stage === "available" || office.stage === "failed" || office.stage === ""
            text: "Install from Flathub"
            Layout.columnSpan: row.narrow ? 2 : 1
            Layout.fillWidth: row.narrow
            horizontalPadding: office.unit * 0.8
            verticalPadding: office.unit * 0.4
            Accessible.name: text
            Accessible.description: "LibreOffice"
            contentItem: QQC2.Label {
                text: button.text
                color: office.colors.text
                horizontalAlignment: Text.AlignHCenter
                elide: Text.ElideRight
            }
            background: Rectangle {
                radius: Math.min(office.colors.buttonRadius, height / 2)
                color: button.hovered || button.down ? office.colors.hover : "transparent"
                border.width: button.visualFocus ? 2 : 1
                border.color: button.visualFocus ? office.colors.text : office.colors.sub
            }
            onVisualFocusChanged: {
                if (visualFocus)
                    office.reached(office);
            }
            onClicked: office.install()
            Keys.onReturnPressed: event => press(event)
            Keys.onEnterPressed: event => press(event)
            function press(event) {
                if (!event.isAutoRepeat)
                    click();
            }
        }
    }
}
