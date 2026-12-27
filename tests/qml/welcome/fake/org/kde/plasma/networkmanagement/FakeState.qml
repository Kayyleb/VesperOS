// FakeState.qml
//
// What the fake plasma-nm reports; tests change it. 4 is Full, as in the real module.
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

pragma Singleton
import QtQuick

QtObject {
    property int connectivity: 4
}
