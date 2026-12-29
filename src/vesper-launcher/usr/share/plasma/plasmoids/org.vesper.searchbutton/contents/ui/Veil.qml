// Veil.qml
//
// What is behind the top bar's icons and clock: the desktop's background color, not quite solid, with soft
// ends to the side and below. On a wallpaper as light or as dark as the mode, like Vesper's own, it can
// hardly be seen. On any other it keeps the text readable, also dark text on a black picture and light
// text on a white one (at least 4.5:1, tests/shell/launcher_test.sh).
//
// main.qml puts it into the bar's window, from its button to the end of the bar.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import org.kde.kirigami as Kirigami

Canvas {
    id: veil

    // The item it begins at.
    required property Item beside

    // The strongest it gets, and how long its ends are.
    readonly property real strength: 0.7
    readonly property int softSide: 72
    readonly property int softBelow: 8

    Kirigami.Theme.inherit: false
    Kirigami.Theme.colorSet: Kirigami.Theme.Window
    readonly property color veilColor: Kirigami.Theme.alternateBackgroundColor
    onVeilColorChanged: requestPaint()

    // To the end that beside is nearer to: the left one where the script goes from right to left.
    property bool toLeft: false
    onToLeftChanged: requestPaint()
    // Where beside is: its parents move, and don't tell it.
    function place() {
        if (!parent || !beside)
            return;
        const from = beside.mapToItem(parent, 0, 0).x;
        toLeft = from + beside.width / 2 < parent.width / 2;
        x = toLeft ? 0 : from - softSide;
        width = toLeft ? from + beside.width + softSide : Math.max(1, parent.width - x);
    }
    Component.onCompleted: place()
    onParentChanged: place()
    Connections {
        target: veil.beside.parent
        function onXChanged() { Qt.callLater(veil.place) }
    }
    Connections {
        target: veil.parent
        function onWidthChanged() { Qt.callLater(veil.place) }
    }

    z: -1
    height: parent ? parent.height : 1

    onPaint: {
        const ctx = getContext("2d");
        ctx.reset();
        // Down to the last few pixels, then away.
        const down = ctx.createLinearGradient(0, 0, 0, height);
        down.addColorStop(0, Qt.alpha(veilColor, strength));
        down.addColorStop(1 - softBelow / height, Qt.alpha(veilColor, strength));
        down.addColorStop(1, Qt.alpha(veilColor, 0));
        ctx.fillStyle = down;
        ctx.fillRect(0, 0, width, height);
        // Its end to the empty side comes gradually.
        ctx.globalCompositeOperation = "destination-in";
        const across = toLeft ? ctx.createLinearGradient(width, 0, width - softSide, 0) : ctx.createLinearGradient(0, 0, softSide, 0);
        across.addColorStop(0, "rgba(0, 0, 0, 0)");
        across.addColorStop(1, "rgba(0, 0, 0, 1)");
        ctx.fillStyle = across;
        ctx.fillRect(0, 0, width, height);
    }
}
