// About.qml
//
// Vesper Settings: the About page. Which Vesper this is, what it is based on and what it runs
// on, with a button that copies it for a bug report. The lines come from vesper-about, which
// leaves out whose computer it is. KDE's own page, which shows more, is one button away.
//
// Main.qml shows it; the frame is OwnPage.qml.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

OwnPage {
    id: page

    title: "About"

    // Bound by Main.qml: whether KDE's page is there.
    property bool moreInstalled: true

    // What vesper-about said: its text, and its lines as { name, value }.
    property string text: ""
    readonly property var lines: text.split("\n").filter(line => line.includes(": ")).map(line => {
        const at = line.indexOf(": ");
        return { name: line.slice(0, at), value: line.slice(at + 2) };
    })
    property bool failed: false
    property bool copied: false

    // Read again on each visit: an update may have come in between.
    onCurrentChanged: {
        copied = false;
        if (current)
            source.connectSource("vesper-about");
    }

    function copy() {
        clipboard.text = page.text;
        clipboard.selectAll();
        clipboard.copy();
        copied = true;
    }

    P5Support.DataSource {
        id: source
        engine: "executable"
        onNewData: (command, data) => {
            disconnectSource(command);
            page.failed = data["exit code"] !== 0 || !data.stdout.includes(": ");
            page.text = page.failed ? "" : data.stdout.trim();
        }
    }

    // Only a text field can put something on the clipboard.
    TextEdit {
        id: clipboard
        visible: false
        textFormat: TextEdit.PlainText
    }

    ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        RowLayout {
            spacing: Kirigami.Units.largeSpacing
            Layout.topMargin: Kirigami.Units.largeSpacing
            Layout.bottomMargin: Kirigami.Units.largeSpacing
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Kirigami.Icon {
                source: "vesper"
                fallback: "help-about"
                Layout.preferredWidth: Kirigami.Units.iconSizes.huge
                Layout.preferredHeight: Kirigami.Units.iconSizes.huge
                Accessible.ignored: true
            }
            Kirigami.Heading {
                text: "Vesper"
                level: 1
                Layout.fillWidth: true
            }
        }

        Kirigami.InlineMessage {
            visible: page.failed
            type: Kirigami.MessageType.Error
            text: "Vesper could not find out about this system."
            Layout.fillWidth: true
        }

        Repeater {
            model: page.lines
            ColumnLayout {
                id: row
                required property var modelData
                spacing: Kirigami.Units.largeSpacing
                Layout.fillWidth: true
                // One line for a screen reader, not two.
                Accessible.role: Accessible.StaticText
                Accessible.name: row.modelData.name + ": " + row.modelData.value

                Kirigami.Separator {
                    Layout.fillWidth: true
                }
                RowLayout {
                    spacing: Kirigami.Units.largeSpacing
                    Layout.leftMargin: Kirigami.Units.largeSpacing
                    Layout.rightMargin: Kirigami.Units.largeSpacing
                    QQC2.Label {
                        text: row.modelData.name
                        color: Kirigami.Theme.disabledTextColor
                        Accessible.ignored: true
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 7
                        Layout.alignment: Qt.AlignTop
                    }
                    QQC2.Label {
                        text: row.modelData.value
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                        Accessible.ignored: true
                        Layout.fillWidth: true
                    }
                }
            }
        }

        Flow {
            spacing: Kirigami.Units.largeSpacing
            Layout.fillWidth: true
            Layout.topMargin: Kirigami.Units.largeSpacing
            Layout.leftMargin: Kirigami.Units.largeSpacing
            QQC2.Button {
                id: copyButton
                text: page.copied ? "Copied" : "Copy for a Bug Report"
                icon.name: page.copied ? "dialog-ok-apply" : "edit-copy"
                enabled: page.lines.length > 0
                onClicked: page.copy()
                onVisualFocusChanged: if (visualFocus)
                    page.scroll(Infinity)
                Keys.onReturnPressed: page.copy()
                Keys.onEnterPressed: page.copy()
            }
            QQC2.Button {
                text: "More About This System"
                icon.name: "help-about"
                visible: page.moreInstalled
                onClicked: page.openSettingsPage("kcm_about-distro")
                onVisualFocusChanged: if (visualFocus)
                    page.scroll(Infinity)
                Keys.onReturnPressed: page.openSettingsPage("kcm_about-distro")
                Keys.onEnterPressed: page.openSettingsPage("kcm_about-distro")
            }
        }
        QQC2.Label {
            text: "Your name, the computer's name, serial numbers and addresses are not read. Check the lines before you post them."
            color: Kirigami.Theme.disabledTextColor
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }
    }
}
