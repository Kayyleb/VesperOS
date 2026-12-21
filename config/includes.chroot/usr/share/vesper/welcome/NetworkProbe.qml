// The network state from plasma-nm's QML module (org.kde.plasma.networkmanagement). Main.qml
// loads this file through a Loader, so a module that is missing or renamed leaves Welcome
// working without the connection state.
import QtQuick
import org.kde.plasma.networkmanagement as PlasmaNM

QtObject {
    readonly property int connectivity: status.connectivity
    property QtObject status: PlasmaNM.NetworkStatus {}
}
