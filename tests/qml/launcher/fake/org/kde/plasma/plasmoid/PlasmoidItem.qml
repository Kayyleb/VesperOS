// PlasmoidItem.qml
//
// A stand-in for PlasmoidItem, as far as the launcher uses it.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick

Item {
    property var preferredRepresentation
    property var compactRepresentation
    property var fullRepresentation
    property bool activationTogglesExpanded
    property string toolTipMainText
    property string toolTipSubText

    function i18n(text) {
        return text;
    }
}
