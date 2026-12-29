// Words.qml
//
// Vesper Settings: what a row of a page is about, a name and a sentence, at the row's left.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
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
