// SessionBus.qml
//
// A stand-in for the session bus: it keeps the calls.
//
// Author: Kayyleb
// Created: 2026-12-27
// License: GPL-3.0-or-later

pragma Singleton
import QtQuick

QtObject {
    property var calls: []

    function asyncCall(message) {
        calls.push(message);
    }
}
