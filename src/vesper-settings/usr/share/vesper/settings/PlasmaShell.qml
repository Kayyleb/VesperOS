// PlasmaShell.qml
//
// Vesper Settings: what the pages ask Plasma's desktop, plasmashell, over D-Bus. Appearance.qml has it for
// the wallpaper, Dock.qml for the dock and for Plasma's edit mode.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import org.kde.plasma.workspace.dbus as DBus

QtObject {
    id: plasma

    // Replies still on their way, kept so they aren't collected before they finish.
    property var inFlight: []
    // Only the last question's answers count.
    property int round: 0

    // Something newer is asked from now on.
    function next() {
        round++;
    }

    // Plasma's edit mode: panels and widgets can be moved, added and set up.
    function edit() {
        DBus.SessionBus.asyncCall({
            service: "org.kde.plasmashell", path: "/PlasmaShell", iface: "org.freedesktop.DBus.Properties",
            member: "Set", arguments: ["org.kde.PlasmaShell", "editMode", new DBus.variant(true)], signature: "(ssv)"
        });
    }

    // member(args), then done(reply) unless something newer was asked for.
    function call(member, args, signature, done) {
        const now = round;
        const reply = DBus.SessionBus.asyncCall({
            service: "org.kde.plasmashell", path: "/PlasmaShell", iface: "org.kde.PlasmaShell",
            member: member, arguments: args, signature: signature
        });
        inFlight.push(reply);
        let handled = false;
        const finish = () => {
            if (handled)
                return;
            handled = true;
            inFlight.splice(inFlight.indexOf(reply), 1);
            if (now === round)
                done(reply);
        };
        reply.finished.connect(finish);
        if (reply.isFinished)
            finish();
    }
}
