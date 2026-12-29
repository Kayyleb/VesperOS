// OwnPage.qml
//
// Vesper Settings: the frame of Vesper's own pages in its window. A Back button and the title at the
// top, Escape and Alt+Left to go back, and a view that the keyboard can move when the window is
// smaller than the page.
//
// Main.qml pushes such a page from its tile and pops it on back(). FileSearch.qml is older and longer,
// and does this in its own way.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Kirigami.ScrollablePage {
    id: page

    // Main.qml pops the page; and opens a KDE settings page by id.
    signal back()
    signal openSettingsPage(string id)

    // Bound by Main.qml: whether this is the window's current page.
    property bool current: false

    function focusBack() {
        backButton.forceActiveFocus();
    }

    Keys.onEscapePressed: page.back()

    // In a small window it is longer than the view. The keyboard moves it: Back shows the
    // beginning, the buttons the end, and the arrows and Page keys everything between.
    function scroll(by) {
        const view = page.flickable;
        const top = view.originY - view.topMargin;
        const end = view.originY + view.contentHeight + view.bottomMargin - view.height;
        view.contentY = Math.max(top, Math.min(end, view.contentY + by));
    }
    Keys.onPressed: event => {
        const line = Kirigami.Units.gridUnit * 2;
        const by = {
            [Qt.Key_Up]: -line,
            [Qt.Key_Down]: line,
            [Qt.Key_PageUp]: line - page.flickable.height,
            [Qt.Key_PageDown]: page.flickable.height - line
        }[event.key];
        if (by === undefined)
            return;
        page.scroll(by);
        event.accepted = true;
    }
    // Scrolls until item can be seen whole, or its beginning.
    function show(item) {
        const view = page.flickable;
        const top = item.mapToItem(view.contentItem, 0, 0).y - Kirigami.Units.gridUnit;
        const bottom = top + item.height + Kirigami.Units.gridUnit * 2;
        if (top < view.contentY)
            page.scroll(top - view.contentY);
        else if (bottom > view.contentY + view.height)
            page.scroll(Math.min(top - view.contentY, bottom - view.contentY - view.height));
    }
    // Kirigami's own Back (Alt+Left, a mouse's back button) goes the same way as ours.
    onBackRequested: event => {
        event.accepted = true;
        page.back();
    }

    header: QQC2.ToolBar {
        contentItem: RowLayout {
            QQC2.ToolButton {
                id: backButton
                text: "Back"
                icon.name: "go-previous"
                display: QQC2.AbstractButton.TextBesideIcon
                onClicked: page.back()
                onVisualFocusChanged: if (visualFocus)
                    page.scroll(-Infinity)
                Keys.onReturnPressed: page.back()
                Keys.onEnterPressed: page.back()
            }
            Kirigami.Heading {
                text: page.title
                level: 2
                Layout.fillWidth: true
            }
        }
    }
}
