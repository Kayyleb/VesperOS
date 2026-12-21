pragma Singleton
import QtQuick

// What the fake plasma-nm reports; tests change it. 4 is Full, as in the real module.
QtObject {
    property int connectivity: 4
}
