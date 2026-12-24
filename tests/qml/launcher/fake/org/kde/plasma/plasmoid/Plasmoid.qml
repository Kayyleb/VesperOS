pragma Singleton
import QtQuick

// The real one is an attached object, which QML alone can't make.
QtObject {
    property int formFactor
    property string icon
    signal activated
}
