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
    // The panel or desktop that holds the applet, and where that is.
    property int location
    property QtObject containment: QtObject {
        property int backgroundHints: 1
        property int screen: 0
    }
    signal activated
}
