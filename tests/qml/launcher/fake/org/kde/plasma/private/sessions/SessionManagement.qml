// SessionManagement.qml
//
// A stand-in for Plasma's SessionManagement: everything is allowed, nothing happens.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    property bool canShutdown: true
    property bool canLogout: true
    property bool canLock: true
    property int logoutPrompts: 0

    function requestLogoutPrompt() {
        ++logoutPrompts;
    }
}
