import QtQuick

// A stand-in for plasma-nm's NetworkStatus (the real one needs NetworkManager on the bus).
QtObject {
    readonly property int connectivity: FakeState.connectivity
}
