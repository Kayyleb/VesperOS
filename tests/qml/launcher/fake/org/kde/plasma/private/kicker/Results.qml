// Results.qml
//
// A stand-in for the results Kicker hands the launcher: an empty list.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick

ListModel {
    property bool querying: false
    property string queryString
    /// How many rows KRunner hands over, shared out among the categories; 0: all.
    property int limit
    property var runnerManager: null
    property var triggered: []
    signal requestUpdateQueryString(string term)

    function trigger(row, action, argument) {
        triggered = [...triggered, get(row).display];
        return true;
    }
}
