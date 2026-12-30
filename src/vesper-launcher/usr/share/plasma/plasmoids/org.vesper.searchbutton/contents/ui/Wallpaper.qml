// Wallpaper.qml
//
// Knows whether the desktop's picture is Vesper's own, on which the top bar's text can be read in both
// modes. main.qml asks it, for the veil.
//
// Plasma says which picture a screen has when it is asked (org.kde.PlasmaShell.wallpaper). It has a
// signal for a new one too, but in Plasma 6.3 QML can't listen to signals. Each new picture is written to
// Plasma's settings though, so this asks again when a file in the settings' folder is written: Qt notices
// any of them there, not only the one that is named below. That is needed, too: going to another activity
// writes another one, and so does another look.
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

    // Plasma's answer. Without a picture it is the look's. Not every Vesper* there: a picture that somebody
    // adds to default-wallpapers/ can be a dark or a light one for both modes.
    function read(plugin, image) {
        look.sync();
        vesper = plugin === "org.kde.image" && (image === ""
            ? String(look.value("LookAndFeelPackage", "org.vesper.desktop")).startsWith("org.vesper.desktop")
            : /^(file:\/\/)?\/usr\/share\/wallpapers\/Vesper(Moon)?(\/|$)/.test(image));
    }
    // Only read. Vesper's look is in /etc/xdg, which this doesn't see, so nothing here means Vesper's.
    // Declare no property in it: Qt would write that to the file, and all of the file in its own way.
    Settings {
        id: look
        location: StandardPaths.writableLocation(StandardPaths.ConfigLocation) + "/kdeglobals"
        category: "KDE"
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
            // Nothing in it: Plasma has no desktop for this screen at this moment.
            if (!mine.isError && mine.value?.wallpaperPlugin)
                read(String(mine.value.wallpaperPlugin), String(mine.value.Image ?? ""));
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
