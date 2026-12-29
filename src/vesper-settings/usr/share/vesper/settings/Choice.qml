// Choice.qml
//
// Vesper Settings: one choice of a group, a radio button that looks like whatever it stands for. Tab
// goes to the group, the arrow keys choose in it, and a screen reader hears a radio button. All of a
// group have the same parent.
//
// Appearance.qml and Segments.qml use it. Welcome has the same in its Look.qml.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

QQC2.AbstractButton {
    id: choice

    property bool picked: false
    // Nothing is picked: Tab goes to this one, the first.
    property bool first: false
    property real radius: 0

    // It has the keyboard focus now: it has to be in view, also in a small window.
    signal reached()

    // Qt tells a screen reader these itself when one is turned on, so they have to be right too.
    checkable: true
    checked: picked
    // A click checks it for Qt; what is picked is for the page to say.
    onClicked: checked = Qt.binding(() => picked)

    Accessible.role: Accessible.RadioButton
    Accessible.name: text
    Accessible.checkable: true
    Accessible.checked: picked
    Accessible.onPressAction: click()
    Accessible.onToggleAction: click()

    activeFocusOnTab: picked || first || activeFocus
    onVisualFocusChanged: if (visualFocus)
        reached()

    Keys.onReturnPressed: event => pressOnce(event)
    Keys.onEnterPressed: event => pressOnce(event)
    function pressOnce(event) {
        if (!event.isAutoRepeat)
            click();
    }
    Keys.onLeftPressed: neighbor(mirrored ? 1 : -1)
    Keys.onUpPressed: neighbor(-1)
    Keys.onRightPressed: neighbor(mirrored ? -1 : 1)
    Keys.onDownPressed: neighbor(1)
    function neighbor(step) {
        const all = Array.prototype.filter.call(parent.children, item => item instanceof Choice && item.visible);
        const next = all[(all.indexOf(choice) + step + all.length) % all.length];
        next.forceActiveFocus(Qt.TabFocusReason);
        next.click();
    }

    // Keyboard focus: a ring clear of what it is about.
    Rectangle {
        anchors.fill: parent
        anchors.margins: -4
        radius: choice.radius + 4
        color: "transparent"
        border.width: 2
        border.color: Kirigami.Theme.focusColor
        visible: choice.visualFocus
        z: 1
    }
}
