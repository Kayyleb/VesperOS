// Updates.qml
//
// Vesper Settings: the Updates page. A switch for Debian's security updates, which install by
// themselves (package vesper-updates), when that was last done, and the way to Discover, where
// all other updates wait. It asks and changes with vesper-security-updates, which has polkit ask
// for an administrator's password.
//
// Main.qml shows it; the frame is OwnPage.qml.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

OwnPage {
    id: page

    title: "Updates"

    // Bound by Main.qml.
    property bool discoverInstalled: true

    readonly property string program: "vesper-security-updates"
    // What it said: { on, done (a day like 2026-12-29, or "never"), restart }, or null.
    property var known: null
    property bool failed: false
    // "on" or "off" while that is being set, the password question included.
    property string setting: ""
    // What came of the last change, if not simply that.
    property string note: ""
    property bool noteIsError: false

    onCurrentChanged: {
        // Cleared on leaving: what comes of a question answered meanwhile is there on return.
        if (!current) {
            note = "";
            return;
        }
        // A password question may still be open from the last visit; it is read again after that.
        if (setting === "")
            read();
    }

    // Each run has a number, for the shell a comment: only the last one's answer counts. One from
    // before a change would show the old state.
    property int asked: 0

    function read() {
        asked++;
        source.connectSource(program + " # " + asked);
    }

    function set(on) {
        note = "";
        setting = on ? "on" : "off";
        asked++;
        source.connectSource(program + " " + setting + " # " + asked);
    }

    // Its lines, "name: value".
    function parse(text) {
        const said = {};
        for (const line of text.split("\n")) {
            const at = line.indexOf(": ");
            if (at > 0)
                said[line.slice(0, at)] = line.slice(at + 2);
        }
        if (!["on", "off"].includes(said["security-updates"]))
            return null;
        return { on: said["security-updates"] === "on", done: said["last-done"] || "never",
                 restart: said["restart-needed"] === "yes" };
    }

    function day(text) {
        const date = Date.fromLocaleString(Qt.locale("C"), text, "yyyy-MM-dd");
        return isNaN(date) ? text : date.toLocaleDateString(Qt.locale(), Locale.LongFormat);
    }

    P5Support.DataSource {
        id: source
        engine: "executable"
        onNewData: (command, data) => {
            disconnectSource(command);
            if (!command.endsWith(" # " + page.asked))
                return;
            const code = data["exit code"];
            if (command.startsWith(page.program + " # ")) {
                page.known = code === 0 ? page.parse(data.stdout) : null;
                page.failed = page.known === null;
                // Said too soon, if it is as asked for all the same, or if nothing is known: then
                // the command is gone, which the shell reports like a missing permission. Without
                // a change (setting is empty), what was said for somebody's return stays.
                if (page.failed || page.setting !== "" && page.known.on === (page.setting === "on"))
                    page.note = "";
                // Now the switch shows what is, whatever was asked for.
                page.setting = "";
                return;
            }
            // pkexec: 126 for a closed password question, 127 for no permission.
            page.noteIsError = code !== 0 && code !== 126 && code !== 127;
            if (code !== 0)
                page.note = page.noteIsError ? "Security updates could not be turned " + page.setting + "."
                                             : "Nothing was changed: that needs an administrator's password.";
            page.read();
        }
    }

    ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        Kirigami.InlineMessage {
            visible: page.failed
            type: Kirigami.MessageType.Error
            text: "Vesper could not find out whether security updates install by themselves."
            Layout.fillWidth: true
        }
        Kirigami.InlineMessage {
            visible: page.note !== ""
            type: page.noteIsError ? Kirigami.MessageType.Error : Kirigami.MessageType.Information
            text: page.note
            Layout.fillWidth: true
        }
        Kirigami.InlineMessage {
            visible: page.known !== null && page.known.restart
            type: Kirigami.MessageType.Information
            text: "An update is waiting for the next restart. Restart the computer when it suits you."
            Layout.fillWidth: true
        }

        Kirigami.Heading {
            text: "Security updates"
            level: 3
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.topMargin: Kirigami.Units.largeSpacing
        }
        VesperSwitch {
            id: toggle
            text: "Install security updates automatically"
            enabled: page.known !== null
            leftPadding: 0
            Layout.leftMargin: Kirigami.Units.largeSpacing
            readonly property bool shown: page.setting !== "" ? page.setting === "on" : page.known !== null && page.known.on
            checked: shown
            onToggled: {
                const on = checked;
                checked = Qt.binding(() => shown);
                // One at a time: the password question of the last one may still be open.
                if (page.setting === "")
                    page.set(on);
            }
            onVisualFocusChanged: if (visualFocus)
                page.scroll(-Infinity)
        }
        QQC2.Label {
            // What is, also while the password question is open; nothing when it isn't known.
            visible: page.known !== null
            text: page.known !== null && page.known.on ? "Debian's fixes for security problems install in the background once a day, while the computer is plugged in and not on a metered connection."
                                                       : "Debian's fixes for security problems don't install by themselves. Look for them often, and install them soon."
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }
        QQC2.Label {
            visible: page.known !== null && page.known.on
            text: page.known === null || page.known.done === "never" ? "Not done yet."
                                                                      : "Last done: " + page.day(page.known.done)
            textFormat: Text.PlainText
            color: Kirigami.Theme.disabledTextColor
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }

        Kirigami.Separator {
            Layout.fillWidth: true
            Layout.topMargin: Kirigami.Units.largeSpacing
        }
        Kirigami.Heading {
            text: "All other updates"
            level: 3
            Layout.leftMargin: Kirigami.Units.largeSpacing
        }
        QQC2.Label {
            text: page.discoverInstalled ? "New versions of the system and of your apps wait in Discover until you install them."
                                         : "Discover, which shows them, isn't installed."
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }
        QQC2.Button {
            text: "Show Updates in Discover"
            icon.name: "system-software-update"
            visible: page.discoverInstalled
            Layout.leftMargin: Kirigami.Units.largeSpacing
            onClicked: page.openSettingsPage("discover")
            onVisualFocusChanged: if (visualFocus)
                page.scroll(Infinity)
            Keys.onReturnPressed: page.openSettingsPage("discover")
            Keys.onEnterPressed: page.openSettingsPage("discover")
        }
    }
}
