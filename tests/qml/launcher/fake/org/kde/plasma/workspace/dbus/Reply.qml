// Reply.qml
//
// A stand-in for what a call on the session bus gives back (DBusPendingReply).
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    property var message
    property bool isFinished: false
    property bool isError: false
    property var value
    // The module hands over each value as { value: x }.
    property var values
    signal finished

    // It is there now.
    function answer(what, error = false) {
        value = what;
        values = Array.isArray(what) ? what.map(v => ({ value: v })) : [{ value: what }];
        isError = error;
        isFinished = true;
        finished();
    }
}
