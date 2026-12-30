// Choice.qml
//
// One of a group of which one is picked, on Welcome's pages: the arrow keys choose the neighbor that
// can be chosen, Tab leaves the group.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2

QQC2.AbstractButton {
    id: choice

    required property Tokens colors // The window's.
    property bool picked: false
    property bool only: false // Nothing is picked yet: Tab goes to the first one.
    property real radius: 0
    // The keyboard focus is here: it has to be in view.
    signal reached(Item choice)

    // Qt tells a screen reader these itself when one is turned on, so they have to be right too.
    checkable: true
    autoExclusive: true
    checked: picked
    Accessible.onToggleAction: click()
    onVisualFocusChanged: {
        if (visualFocus)
            reached(choice);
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
        const all = Array.prototype.filter.call(parent.children, item => item instanceof Choice && item.enabled);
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
        border.color: choice.colors.text
        visible: choice.visualFocus
    }
}
