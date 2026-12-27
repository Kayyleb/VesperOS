// Types.qml
//
// A stand-in for Plasma's names of places and backgrounds, with the numbers they have in
// libplasma (Plasma::Types).
//
// Author: Kayyleb
// Created: 2026-12-27
// License: GPL-3.0-or-later

import QtQuick

QtObject {
    enum Location {
        TopEdge = 3,
        BottomEdge = 4
    }
    enum BackgroundHints {
        NoBackground = 0,
        DefaultBackground = 1
    }
}
