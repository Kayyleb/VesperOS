// Plasmoid.qml
//
// A stand-in for what an applet knows of itself (Plasma's `Plasmoid`). The real one is an attached object, which QML alone can't make.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

pragma Singleton
import QtQuick

QtObject {
    property int formFactor
    property string icon
    signal activated
}
