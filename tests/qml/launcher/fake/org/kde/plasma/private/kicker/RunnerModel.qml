// RunnerModel.qml
//
// A stand-in for Kicker's search (KRunner). Answers every query at once with one row that says which query it is for.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    property var appletInterface
    property bool mergeResults
    property var runners
    property string query
    property int count: 0
    readonly property Results results: Results {}

    function modelForRow(row) {
        return row === 0 ? results : null;
    }

    onQueryChanged: {
        count = 1;
        results.clear();
        if (query.trim() !== "")
            results.append({ display: "found: " + query, decoration: "", description: "", group: "Files" });
        results.queryString = query;
    }
}
