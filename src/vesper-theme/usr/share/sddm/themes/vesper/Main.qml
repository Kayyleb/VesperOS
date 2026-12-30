/*
 * Main.qml
 *
 * The login screen: Breeze's (BreezeMain.qml, a link to its Main.qml), which a screen reader can
 * read. Meta+Alt+S turns Orca on and off here, as on the desktop
 * (/usr/lib/vesper/login-screen-reader). Breeze's page alone doesn't say whose password it asks
 * for, that the password was wrong, or, to Orca, where the keyboard is.
 *
 * Author: Kayyleb
 * Created: 2026-12-29
 * License: GPL-3.0-or-later
 */
import QtQuick
import org.kde.plasma.plasma5support as Plasma5Support

BreezeMain {
    id: page

    readonly property Item focused: Window.activeFocusItem
    // Breeze's list of people, once the keyboard has been on its page. Without a list (many
    // accounts) the name is typed, and there is nobody to announce.
    property Item people: null
    readonly property string person: people?.currentItem?.name ?? ""

    function describe() {
        let list = null;
        for (let up = focused?.parent; up; up = up.parent) {
            // Qt also calls everything around the focused item focused, and Orca stays with that.
            if (up.activeFocus) {
                up.Accessible.ignored = true;
            }
            if (!list && up.showUserList && up.userList) {
                list = up.userList;
            }
        }
        // While a password is checked the keyboard is nowhere.
        if (list) {
            people = list;
        }
        if (focused && focused.echoMode === TextInput.Password) {
            // Qt gives a password field no name; this is what is read out in its place.
            const field = focused.placeholderText;
            focused.Accessible.description = list && person ? person + ", " + field : field;
        }
    }

    function reader(what) {
        command.connectSource("/usr/lib/vesper/login-screen-reader " + what);
    }

    // The first thing read out: the window's title.
    Window.onWindowChanged: {
        if (Window.window) {
            Window.window.title = "Vesper";
        }
    }
    onFocusedChanged: describe()
    // Another one was picked with the arrow keys, and the keyboard stayed in the password field.
    onPersonChanged: describe()
    Component.onCompleted: reader("start")

    // Qt writes its own description when a screen reader connects.
    Connections {
        target: page.focused?.Accessible ?? null

        function onDescriptionChanged() {
            page.describe();
        }
    }

    Connections {
        target: sddm

        function onLoginFailed() {
            failed.restart();
        }
    }

    // After Breeze has put the keyboard back into the field, which Orca reads out first.
    Timer {
        id: failed

        interval: 300
        onTriggered: page.focused?.Accessible.announce(page.notificationMessage, Accessible.Assertive)
    }

    Shortcut {
        context: Qt.ApplicationShortcut
        sequence: "Meta+Alt+S"
        onActivated: page.reader("toggle")
    }

    Plasma5Support.DataSource {
        id: command

        engine: "executable"
        onNewData: source => disconnectSource(source)
    }
}
