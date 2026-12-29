// Segments.qml
//
// Vesper Settings: a few choices side by side in one frame, of which one is picked. Appearance.qml has it
// for the mode, Dock.qml for the position.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

Rectangle {
    id: segments

    // What it is a choice of, for a screen reader.
    property string name
    // { id, name } each.
    property var options: []
    // The id of the one that is; another word if it is none of them.
    property string picked: ""
    // Before each choice's id, for the tests.
    property string prefix: ""

    signal chosen(string id)
    // One of them has the keyboard focus and has to be in view.
    signal reached(var item)

    implicitWidth: row.implicitWidth + 6
    implicitHeight: row.implicitHeight + 6
    radius: 11
    color: Qt.alpha(Kirigami.Theme.textColor, 0.06)
    border.width: 1
    border.color: Qt.alpha(Kirigami.Theme.textColor, 0.13)

    Row {
        id: row
        anchors.centerIn: parent
        spacing: 2
        Accessible.role: Accessible.Grouping
        Accessible.name: segments.name
        Repeater {
            model: segments.options
            Choice {
                id: one
                required property var modelData
                required property int index
                objectName: segments.prefix + modelData.id
                text: modelData.name
                picked: segments.picked === modelData.id
                first: index === 0 && !segments.options.some(option => option.id === segments.picked)
                radius: 8
                leftPadding: Kirigami.Units.gridUnit
                rightPadding: leftPadding
                topPadding: Kirigami.Units.smallSpacing + 2
                bottomPadding: topPadding
                onReached: segments.reached(one)
                onClicked: segments.chosen(modelData.id)
                background: Rectangle {
                    radius: one.radius
                    color: one.picked ? Kirigami.Theme.highlightColor
                                      : Qt.alpha(Kirigami.Theme.textColor, one.hovered ? 0.08 : 0)
                }
                contentItem: QQC2.Label {
                    text: one.text
                    color: one.picked ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                    horizontalAlignment: Text.AlignHCenter
                    Accessible.ignored: true
                }
            }
        }
    }
}
