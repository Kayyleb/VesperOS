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
    readonly property int count: 0
    signal refreshed

    function refresh() {
        refreshed();
    }
}
