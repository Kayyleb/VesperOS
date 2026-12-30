/*
 * DataSource.qml
 *
 * Notes the commands it is given in the page's "commands" and says each has ended. Like the real
 * one it starts nothing that is still connected.
 *
 * Author: Kayyleb
 * Created: 2026-12-29
 * License: GPL-3.0-or-later
 */
import QtQuick

Item {
    property string engine
    property var connected: []

    signal newData(string sourceName, var data)

    function connectSource(source) {
        if (engine !== "executable" || connected.includes(source)) {
            return;
        }
        connected.push(source);
        parent.commands.push(source);
        Qt.callLater(newData, source, {});
    }

    function disconnectSource(source) {
        connected = connected.filter(name => name !== source);
    }
}
