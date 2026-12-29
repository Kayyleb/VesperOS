// Look.qml
//
// Vesper Settings: light or dark mode and the accent color, for the switch in the window's header and
// for the Appearance page. Both change them here, with vesper-appearance: one change at a time, and of
// several quick wishes only the last. Nothing to see itself.
//
// Main.qml has the one there is.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import org.kde.plasma.plasma5support as P5Support

Item {
    id: look

    // Bound by Main.qml to the window's own colors. They say which mode it is, so this is right however
    // the mode was changed, and with any color scheme.
    property bool dark: false
    // The accent's name; "" if it isn't known, or the color scheme isn't Vesper's.
    property string accent: ""

    // What was asked for last. It stays until it is there, or failed: until then the wish is shown, for
    // the colors of the change before may still arrive.
    property string wantedMode: ""
    property string wantedAccent: ""
    readonly property string shownMode: wantedMode || (dark ? "dark" : "light")
    readonly property string shownAccent: wantedAccent || accent

    // What is being set now.
    property string settingMode: ""
    property string settingAccent: ""
    readonly property bool busy: settingMode !== "" || settingAccent !== ""
    // The mode is only set along with an accent (see change()): nobody asked for it, or it is there already.
    property bool carried: false

    // A change didn't take: "mode" or "accent".
    signal failed(string kind)
    // All that was asked for has been tried.
    signal ended()

    function choose(kind, value) {
        // It becomes part of a command.
        if (!/^[a-z]+$/.test(value))
            return;
        if (kind === "mode") {
            wantedMode = value;
            carried = false;
        } else
            wantedAccent = value;
        if (!busy)
            change();
    }

    property int asked: 0

    function change() {
        settled.stop();
        // The command takes a color scheme that isn't Vesper's for a light one.
        if (wantedAccent !== "" && wantedMode === "" && accent === "") {
            wantedMode = shownMode;
            carried = true;
        }
        settingMode = wantedMode;
        settingAccent = wantedAccent;
        asked++;
        // In the background, so that closing the window doesn't stop it halfway. The number makes each
        // change a command of its own; the shell takes it for a comment.
        changer.connectSource("timeout 30 vesper-appearance" + (settingMode ? " --mode " + settingMode : "")
                              + (settingAccent ? " --accent " + settingAccent : "") + " >/dev/null 2>&1 & wait $! # " + asked);
    }

    P5Support.DataSource {
        id: changer
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            look.changed(data["exit code"] === 0);
        }
    }

    function changed(well) {
        const mode = settingMode;
        const color = settingAccent;
        settingMode = "";
        settingAccent = "";
        if (well && color !== "")
            accent = color;
        if (well && mode !== "" && wantedMode === mode)
            carried = true;
        if (wantedAccent === color) {
            wantedAccent = "";
            if (!well && color !== "")
                failed("accent");
        }
        // A wish that came meanwhile is next, whatever became of this one.
        if (wantedAccent !== "" || wantedMode !== mode) {
            change();
            return;
        }
        // The new colors arrive a moment after the command has ended.
        if (well && mode !== "")
            settled.restart();
        else
            wantedMode = "";
        if (!well && mode !== "" && !carried)
            failed("mode");
        ended();
    }

    Timer {
        id: settled
        interval: 2000
        onTriggered: {
            // From now on it shows what is, whatever was asked for.
            const there = look.wantedMode === (look.dark ? "dark" : "light");
            look.wantedMode = "";
            if (!there)
                look.failed("mode");
        }
    }
}
