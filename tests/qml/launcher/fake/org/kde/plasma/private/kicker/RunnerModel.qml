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
    /// The second line of the result for a query.
    readonly property var lines: ({
        "by name": "~/Documents/A folder/Another folder",
        "by text": "\u201cthe text around the word that was found\u201d \u00b7 ~/Documents"
    })
    readonly property Results results: Results {}
    /// Leaves the answer to the test: a query starts, and the rows stay as they were.
    property bool byHand: false
    /// And the start too: Kicker waits 10 ms for more letters.
    property bool notYet: false

    function start() {
        results.queryString = query;
        results.querying = true;
    }

    function modelForRow(row) {
        return row === 0 ? results : null;
    }

    onQueryChanged: {
        count = 1;
        if (byHand && query.trim() !== "") {
            // A space more or less is no new query.
            if (!notYet && query.trim() !== results.queryString.trim())
                start();
            return;
        }
        results.clear();
        if (query.trim() !== "")
            results.append({ display: "found: " + query, decoration: "", description: lines[query] || "", group: "Files", url: "" });
        results.queryString = query;
        results.querying = false;
    }
}
