// RootModel.qml
//
// A stand-in for Kicker's list of apps: there are none.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    property bool autoPopulate
    property var appletInterface
    property bool flat
    property bool sorted
    property bool showSeparators
    property bool showTopLevelItems
    property bool showAllApps
    property bool showAllAppsCategorized
    property bool showRecentApps
    property bool showRecentDocs
    property bool showPowerSession
    property bool showFavoritesPlaceholder
    /// How many apps each category has; the first one is "All apps". Set by the test.
    property var apps: []
    readonly property int count: apps.length
    signal refreshed

    property var made: []
    readonly property Component category: AppsModel {}
    function modelForRow(row) {
        if (!made[row]) {
            made[row] = category.createObject(this, { description: row === 0 ? "KICKER_ALL_MODEL" : "" });
            for (let i = 0; i < apps[row]; ++i)
                made[row].append({ display: `app ${row}.${i}`, decoration: "" });
        }
        return made[row];
    }
    function labelForRow(row) {
        return "category " + row;
    }

    function refresh() {
        refreshed();
    }
}
