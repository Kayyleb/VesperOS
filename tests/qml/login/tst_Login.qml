/*
 * tst_Login.qml
 *
 * Vesper's login page on a stand-in of Breeze's: what a screen reader is told, and when the
 * helper that starts the screen reader is called.
 *
 * Author: Kayyleb
 * Created: 2026-12-29
 * License: GPL-3.0-or-later
 */
import QtQuick
import QtTest

TestCase {
    id: test

    readonly property string helper: "/usr/lib/vesper/login-screen-reader "
    property var page

    name: "Login"
    when: windowShown
    width: 400
    height: 300
    visible: true

    Item {
        id: elsewhere
    }

    Component {
        id: main

        Main {
            anchors.fill: parent
        }
    }
    Component {
        id: secondScreen

        Window {
            property alias page: page

            // On its own, as SDDM's are, not a dialog of the test's window.
            transientParent: null
            width: 200
            height: 200
            visible: true

            Main {
                id: page

                anchors.fill: parent
                primaryScreen: false
            }
        }
    }
    SignalSpy {
        id: said

        signalName: "said"
    }

    function init() {
        page = createTemporaryObject(main, test);
        page.password.forceActiveFocus();
        tryCompare(page, "focused", page.password);
    }

    function test_the_field_says_whose_password() {
        compare(page.password.Accessible.description, "Kim, Password");
        page.list.currentIndex = 1;
        compare(page.password.Accessible.description, "Sam, Password");
    }

    function test_the_name_is_put_back() {
        // Qt does this when a screen reader connects.
        page.password.Accessible.description = "Password";
        compare(page.password.Accessible.description, "Kim, Password");
    }

    function test_without_a_list_there_is_no_name() {
        page.typedPassword.forceActiveFocus();
        compare(page.typedPassword.Accessible.description, "Password");
    }

    function test_other_things_keep_their_description() {
        page.button.forceActiveFocus();
        compare(page.button.Accessible.description, "");
        compare(page.person, "Kim");
    }

    function test_the_person_stays_while_the_password_is_checked() {
        elsewhere.forceActiveFocus();
        tryCompare(page, "focused", elsewhere);
        compare(page.person, "Kim");
        page.password.forceActiveFocus();
        compare(page.password.Accessible.description, "Kim, Password");
    }

    function test_what_is_around_the_field_is_left_out() {
        verify(page.stack.Accessible.ignored);
        verify(!page.Accessible.ignored);
        verify(!page.password.Accessible.ignored);
        verify(!page.list.Accessible.ignored);
    }

    function test_the_window_has_a_name() {
        compare(page.Window.window.title, "Vesper");
    }

    function test_the_shortcut() {
        compare(page.commands, [helper + "start"]);
        for (let times = 1; times <= 3; times++) {
            keyClick(Qt.Key_S, Qt.MetaModifier | Qt.AltModifier);
            tryCompare(page.commands, "length", 1 + times);
            compare(page.commands[times], helper + "toggle");
            wait(0);
        }
        compare(page.password.text, "");
    }

    // That it is spoken can only be heard with a screen reader; here, that it is said, without an
    // error.
    function test_a_wrong_password() {
        failOnWarning(/./);
        said.target = page;
        said.clear();
        page.notificationMessage = "Login Failed";
        page.sddm.loginFailed();
        tryCompare(said, "count", 1);
        compare(said.signalArguments[0][0], "Login Failed");
    }

    function test_two_screens() {
        const other = createTemporaryObject(secondScreen, test);
        const here = test.Window.window;
        here.requestActivate();
        tryCompare(here, "active", true);
        tryCompare(other, "active", false);
        compare(other.page.commands, []); // One screen reader is enough.

        keyClick(Qt.Key_S, Qt.MetaModifier | Qt.AltModifier);
        tryCompare(page.commands, "length", 2);
        compare(page.commands[1], helper + "toggle");
        compare(other.page.commands, []);

        // The one without the keyboard says nothing.
        said.target = other.page;
        said.clear();
        other.page.sddm.loginFailed();
        wait(400);
        compare(said.count, 0);

        // It can be the one with the keyboard.
        other.requestActivate();
        tryCompare(other, "active", true);
        other.page.sddm.loginFailed();
        tryCompare(said, "count", 1);
    }
}
