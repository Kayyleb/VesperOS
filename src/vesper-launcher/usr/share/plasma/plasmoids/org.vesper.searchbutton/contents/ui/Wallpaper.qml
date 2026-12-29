// Wallpaper.qml
//
// Knows whether the desktop's picture is one of Vesper's own. main.qml asks it, for the veil.
//
// Plasma says which picture a screen has when it is asked (org.kde.PlasmaShell.wallpaper). It has a
// signal for a new one too, but not for one from the desktop's own dialog, and QML can't listen to it.
// Each new picture is written to Plasma's settings file though, so this asks again when that changes.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtCore
import QtQuick
import Qt.labs.folderlistmodel

import org.kde.plasma.workspace.dbus as DBus

Item {
    id: wallpaper

    // Whose picture is asked for: the number of the bar's screen, as Plasma counts them. Below 0: none yet.
    required property int screen
    onScreenChanged: ask()

    // Vesper's own, until Plasma says something else: a new desktop has it.
    property bool vesper: true

    // Plasma's answer. Without a picture it is the look's, which is Vesper's.
    function read(plugin, image) {
        vesper = plugin === "org.kde.image" && (image === "" || /^(file:\/\/)?\/usr\/share\/wallpapers\/Vesper[^\/]*(\/|$)/.test(image));
    }

    // The answer on its way, kept so that it isn't collected before it is there. Only the last one counts.
    property var reply: null
    function ask() {
        if (screen < 0)
            return;
        const mine = DBus.SessionBus.asyncCall({
            service: "org.kde.plasmashell",
            path: "/PlasmaShell",
            iface: "org.kde.PlasmaShell",
            member: "wallpaper",
            arguments: [screen],
            signature: "(u)",
        });
        reply = mine;
        const done = () => {
            if (reply !== mine)
                return;
            reply = null;
            if (!mine.isError)
                read(String(mine.value.wallpaperPlugin ?? ""), String(mine.value.Image ?? ""));
        };
        mine.finished.connect(done);
        if (mine.isFinished)
            done();
    }

    FolderListModel {
        id: settings
        folder: StandardPaths.writableLocation(StandardPaths.ConfigLocation)
        nameFilters: ["plasma-org.kde.plasma.desktop-appletsrc"]
        showDirs: false
        onDataChanged: soon.restart()
        onRowsInserted: soon.restart()
    }
    // One change is several signals.
    Timer {
        id: soon
        interval: 200
        onTriggered: wallpaper.ask()
    }
    Component.onCompleted: ask()
}
