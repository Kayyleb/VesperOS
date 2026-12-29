// AppsModel.qml
//
// The apps of one category, as Kicker's RootModel hands them out.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick

ListModel {
    property string description
    property var triggered: []

    function trigger(row, action, argument) {
        triggered = [...triggered, get(row).display];
        return true;
    }
}
