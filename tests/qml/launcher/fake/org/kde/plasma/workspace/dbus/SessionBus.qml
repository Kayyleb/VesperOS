// SessionBus.qml
//
// A stand-in for the session bus: it keeps the calls, and a test answers them.
//
// Author: Kayyleb
// Created: 2026-12-27
// License: GPL-3.0-or-later

pragma Singleton
import QtQuick

QtObject {
    property var calls: []

    property var replies: []

    function asyncCall(message) {
        calls.push(message);
        const it = Qt.createComponent("Reply.qml").createObject(null, { message: message });
        replies.push(it);
        return it;
    }
}
