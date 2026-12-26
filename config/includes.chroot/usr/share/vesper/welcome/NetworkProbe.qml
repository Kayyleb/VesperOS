// NetworkProbe.qml
//
// The network state from plasma-nm's QML module (org.kde.plasma.networkmanagement). Main.qml
// loads this file through a Loader, so a module that is missing or renamed leaves Welcome
// working without the connection state.
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import org.kde.plasma.networkmanagement as PlasmaNM

QtObject {
    readonly property int connectivity: status.connectivity
    property QtObject status: PlasmaNM.NetworkStatus {}
}
