// NetworkStatus.qml
//
// A stand-in for plasma-nm's NetworkStatus (the real one needs NetworkManager on the bus).
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    readonly property int connectivity: FakeState.connectivity
}
