// Veil.qml
//
// What is behind the top bar's icons and clock: the desktop's background color, not quite solid, with soft
// ends to the side and below. It keeps the text readable on any picture, also dark text on a black one and
// light text on a white one (at least 4.5:1, tests/shell/launcher_test.sh). Vesper's own wallpapers are as
// light or as dark as the mode, so there it isn't shown: nothing but icons and a clock is at the top.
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

    // From right to left the widgets are at the left end.
    property bool mirrored: Qt.application.layoutDirection === Qt.RightToLeft
    onMirroredChanged: requestPaint()

    // The strongest it gets, and how long its ends are. Below it is the bar's margin, where no text is.
    readonly property real strength: 0.7
    readonly property int softSide: 72
    readonly property int softBelow: 4

    Kirigami.Theme.inherit: false
    Kirigami.Theme.colorSet: Kirigami.Theme.Window
    readonly property color veilColor: Kirigami.Theme.backgroundColor
    onVeilColorChanged: requestPaint()
    // Canvas doesn't paint again by itself if its size changed while it was hidden.
    onVisibleChanged: if (visible) requestPaint()

    // Where beside is in the window: the sum of all x above it, so that this changes with each of them.
    // (mapToItem() wouldn't, and would count Plasma's animations of a moved widget too.)
    readonly property real from: {
        let sum = 0;
        for (let item = beside; item && item !== parent; item = item.parent)
            sum += item.x;
        return sum;
    }

    z: -1
    x: mirrored ? 0 : from - softSide
    width: mirrored ? from + beside.width + softSide : Math.max(1, (parent ? parent.width : 0) - x)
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
        const across = mirrored ? ctx.createLinearGradient(width, 0, width - softSide, 0) : ctx.createLinearGradient(0, 0, softSide, 0);
        across.addColorStop(0, "rgba(0, 0, 0, 0)");
        across.addColorStop(1, "rgba(0, 0, 0, 1)");
        ctx.fillStyle = across;
        ctx.fillRect(0, 0, width, height);
    }
}
