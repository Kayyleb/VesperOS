import QtQuick

ListModel {
    property bool querying: false
    property string queryString
    property int limit
    property var runnerManager: null
    property var triggered: []
    signal requestUpdateQueryString(string term)

    function trigger(row, action, argument) {
        triggered = [...triggered, get(row).display];
        return true;
    }
}
