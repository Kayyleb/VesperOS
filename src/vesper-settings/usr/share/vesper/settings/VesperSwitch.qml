// VesperSwitch.qml
//
// Vesper's switch (docs/DESIGN.md, "Switch"): on fills the track with the accent and
// puts the knob on the right in the on-accent colour; off is a faint track with a white
// knob on the left. KDE's desktop style only tints its track with the accent, so with the
// Neutral accent on and off looked almost the same (owner, 2026-12-21). Text, focus,
// keyboard and accessibility come from QQC2.Switch; only the indicator is drawn here.
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami

QQC2.Switch {
    id: control

    // Exposed for tests and for the indicator below.
    readonly property color trackOnColor: Kirigami.Theme.highlightColor
    // design/tokens.json switch_off: the text colour at 0.18 in light mode, 0.16 in dark.
    readonly property bool darkMode: Kirigami.ColorUtils.brightnessForColor(Kirigami.Theme.backgroundColor)
                                     === Kirigami.ColorUtils.Dark
    readonly property color trackOffColor: Qt.rgba(Kirigami.Theme.textColor.r, Kirigami.Theme.textColor.g,
                                                   Kirigami.Theme.textColor.b, darkMode ? 0.16 : 0.18)
    readonly property color knobOnColor: Kirigami.Theme.highlightedTextColor
    readonly property color knobOffColor: "#ffffff"

    indicator: Rectangle {
        objectName: "vesperSwitchTrack"
        implicitHeight: Math.round(Kirigami.Units.gridUnit * 1.1)
        implicitWidth: Math.round(implicitHeight * 1.65)
        // Placed as KDE's style places its indicator, so the text layout is unchanged.
        x: control.text ? (control.mirrored ? control.width - width - control.rightPadding : control.leftPadding)
                        : control.leftPadding + (control.availableWidth - width) / 2
        y: control.topPadding + Math.round((control.availableHeight - height) / 2)
        radius: height / 2
        color: control.checked ? control.trackOnColor : control.trackOffColor
        border.width: 1
        border.color: control.checked ? control.trackOnColor : Kirigami.Theme.disabledTextColor
        opacity: control.enabled ? 1 : 0.5

        Rectangle {
            objectName: "vesperSwitchKnob"
            readonly property int gap: 3
            width: parent.height - 2 * gap
            height: width
            radius: width / 2
            y: gap
            x: control.checked !== control.mirrored ? parent.width - width - gap : gap
            color: control.checked ? control.knobOnColor : control.knobOffColor
            border.width: control.checked ? 0 : 1
            border.color: Kirigami.Theme.disabledTextColor
        }

        // Keyboard focus: a ring outside the track, as KDE's controls draw it.
        Rectangle {
            anchors.fill: parent
            anchors.margins: -3
            radius: height / 2
            color: "transparent"
            border.width: 2
            border.color: Kirigami.Theme.focusColor
            visible: control.visualFocus
        }
    }
}
