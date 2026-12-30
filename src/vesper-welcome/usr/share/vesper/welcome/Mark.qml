// Mark.qml
//
// The check mark of what is picked, so that it isn't shown by color alone. Two strokes and no icon: some
// themes' check mark is a filled disc, which in one color is a dot.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick

Rectangle {
    id: mark
    required property int unit // Main.qml's, which follows the font.
    property color fill
    property color ink
    width: unit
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
