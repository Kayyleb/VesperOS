// tst_Updates.qml
//
// Vesper Settings' Updates page: it says whether security updates install by themselves and when that
// was last done, turns it off and on, tells what went wrong, and leads to Discover. Without the
// package vesper-updates the tile is Discover, as before. vesper-security-updates is a stand-in
// (tests/shell/settings_qml_test.sh): it says what is in $SETTINGS_TEST_DIR/security, and `on` and
// `off` end with the number in $SETTINGS_TEST_DIR/security-code, changing the first line if it is 0.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtTest
import org.kde.plasma.plasma5support as P5Support

Item {
    Main {
        id: app
        width: 960
        height: 720

        P5Support.DataSource {
            id: shell
            engine: "executable"
            property bool done: false
            onNewData: source => {
                disconnectSource(source)
                done = true
            }
        }

        TestCase {
            id: test
            name: "Updates"
            when: windowShown
            parent: app.contentItem

            readonly property string toggleText: "Install security updates automatically"
            readonly property string discover: "Show Updates in Discover"
            readonly property var page: app.ownPages.updates

            function find(item, wanted) {
                if (wanted(item))
                    return item
                for (let i = 0; i < item.children.length; i++) {
                    const found = find(item.children[i], wanted)
                    if (found)
                        return found
                }
                return null
            }
            function shown(text) {
                return page.current ? find(page, item => item.visible && item.text === text) : null
            }
            function starts(text) {
                return page.current ? find(page, item => item.visible && typeof item.text === "string"
                                                         && item.text.startsWith(text)) : null
            }
            function run(command) {
                shell.done = false
                shell.connectSource(command)
                tryVerify(() => shell.done, 5000, command)
            }
            function given(on, done, restart, code) {
                run("cd $SETTINGS_TEST_DIR; printf 'security-updates: " + on + "\\nlast-done: " + done + "\\nrestart-needed: "
                    + restart + "\\n' >security; echo " + code + " >security-code; : >security-asked")
            }
            function openPage() {
                app.open("updates")
                tryVerify(() => shown("Back") && shown("Back").activeFocus, 5000, "the page with Back in focus")
                tryVerify(() => page.known !== null || page.failed, 5000, "an answer")
            }

            function init() {
                app.argv = ["qml6", "Main.qml"]
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null, 5000, "window active")
            }
            function cleanup() {
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000, "still on the page")
                // Read anew by the next test; an answer still on its way doesn't count.
                page.asked++
                page.known = null
                page.failed = false
            }

            function test_1_on() {
                given("on", "2026-12-29", "no", 0)
                openPage()
                const toggle = shown(toggleText)
                verify(toggle.enabled && toggle.checked)
                verify(starts("Debian's fixes for security problems install"))
                verify(shown("Last done: " + new Date(2026, 11, 29).toLocaleDateString(Qt.locale(), Locale.LongFormat)))
                verify(!starts("An update is waiting"))
                given("on", "never", "yes", 0)
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                openPage()
                tryVerify(() => shown("Not done yet."), 5000, "read again on the next visit")
                verify(starts("An update is waiting for the next restart."))
            }

            function test_2_off_and_on_by_keyboard() {
                given("on", "2026-12-29", "no", 0)
                openPage()
                // The tiles slide out of the window, and until then Tab finds them.
                const tiles = find(app.contentItem, item => item.cellWidth !== undefined)
                tryVerify(() => !tiles.enabled, 5000)
                keyClick(Qt.Key_Tab)
                const toggle = shown(toggleText)
                verify(toggle.activeFocus, "Tab goes to the switch, not to " + app.activeFocusItem)
                keyClick(Qt.Key_Space)
                verify(!toggle.checked, "it shows at once what was asked for")
                verify(starts("Debian's fixes for security problems install"), "says it before it is so")
                tryVerify(() => page.setting === "" && page.known !== null && !page.known.on, 5000)
                verify(!toggle.checked)
                verify(toggle.activeFocus, "and keeps the keyboard")
                verify(starts("Debian's fixes for security problems don't install by themselves"))
                verify(!starts("Last done"))
                compare(page.note, "")
                keyClick(Qt.Key_Space)
                tryVerify(() => page.setting === "" && page.known.on, 5000)
                verify(toggle.checked)
            }

            function test_3_not_changed_data() {
                return [{ tag: "closed question", code: 126, says: "Nothing was changed: that needs an administrator's password." },
                        { tag: "not allowed", code: 127, says: "Nothing was changed: that needs an administrator's password." },
                        { tag: "went wrong", code: 1, says: "Security updates could not be turned off." }]
            }
            function test_3_not_changed(row) {
                given("on", "2026-12-29", "no", row.code)
                openPage()
                const toggle = shown(toggleText)
                toggle.toggle()
                toggle.toggled()
                tryVerify(() => shown(row.says), 5000)
                tryVerify(() => page.setting === "", 5000)
                verify(toggle.checked, "it shows what is")
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                openPage()
                verify(!shown(row.says), "still there on the next visit")
            }

            // While the question for the password is open, another click asks nothing more.
            function test_4_one_question() {
                given("on", "2026-12-29", "no", "slow")
                openPage()
                const toggle = shown(toggleText)
                // Its answer, still from before, comes while the question is open.
                page.read()
                for (let i = 0; i < 3; i++) {
                    toggle.toggle()
                    toggle.toggled()
                    verify(!toggle.checked)
                }
                tryVerify(() => page.setting === "", 12000)
                verify(!toggle.checked)
                run("[ \"$(cat $SETTINGS_TEST_DIR/security-asked)\" = off ] || touch $SETTINGS_TEST_DIR/more")
                run("[ ! -e $SETTINGS_TEST_DIR/more ] || rm $SETTINGS_TEST_DIR/security")
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                openPage()
                tryVerify(() => page.known !== null && !page.known.on, 5000, "asked more than once")
            }

            // Somebody goes back while the question is open, and comes again before and after the answer.
            function test_4b_away_meanwhile() {
                given("on", "2026-12-29", "no", "slow")
                openPage()
                shown(toggleText).toggle()
                shown(toggleText).toggled()
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                openPage()
                compare(page.setting, "off", "answered already, nothing to test")
                verify(!shown(toggleText).checked, "forgot what was asked")
                tryVerify(() => page.setting === "", 12000)
                verify(!page.known.on && !shown(toggleText).checked, "the answer didn't count")
            }

            // Refused meanwhile: the page says so on return, also once it has read the state again.
            function test_4d_refused_meanwhile_data() { return [{ tag: "on" }, { tag: "off" }] }
            function test_4d_refused_meanwhile(row) {
                given(row.tag, "2026-12-29", "no", "slowly refused")
                openPage()
                shown(toggleText).toggle()
                shown(toggleText).toggled()
                keyClick(Qt.Key_Escape)
                tryVerify(() => page.setting === "", 12000)
                given(row.tag, "2026-12-29", "yes", "slowly refused")
                verify(!page.known.restart)
                openPage()
                tryVerify(() => page.known.restart, 5000, "didn't read again")
                verify(shown("Nothing was changed: that needs an administrator's password."), "no word about it")
            }

            // The command says no, but it is as asked for; and there is no command any more.
            function test_4c_said_too_soon() {
                given("off", "never", "no", "turned")
                openPage()
                shown(toggleText).toggle()
                shown(toggleText).toggled()
                tryVerify(() => page.setting === "", 5000)
                verify(page.known.on && shown(toggleText).checked)
                compare(page.note, "")
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                given("on", "never", "no", "gone")
                openPage()
                tryVerify(() => page.known.on, 5000)
                shown(toggleText).toggle()
                shown(toggleText).toggled()
                tryVerify(() => page.failed, 5000)
                compare(page.note, "")
            }

            function test_5_nothing_known() {
                run("rm $SETTINGS_TEST_DIR/security")
                openPage()
                tryVerify(() => starts("Vesper could not find out"), 5000)
                verify(!shown(toggleText).enabled)
                verify(!shown("Not done yet."))
                verify(!starts("Debian's fixes"), "says something about what it doesn't know")
                given("perhaps", "2026-12-29", "no", 0)
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                page.failed = false
                openPage()
                tryVerify(() => starts("Vesper could not find out"), 5000, "a word it doesn't know")
            }

            function test_6_discover() {
                given("on", "2026-12-29", "no", 0)
                const says = "Discover could not be opened. It may have been removed, or be broken."
                const said = () => find(app.contentItem.parent, item => item.visible && item.text === says) !== null
                app.argv = ["qml6", "Main.qml", "--", "--installed", "securityupdates", "updates"]
                openPage()
                verify(!shown(discover), "a button for a program that isn't there")
                app.argv = ["qml6", "Main.qml", "--", "--installed", "discover", "securityupdates", "updates"]
                shown(discover).clicked()
                // The stand-in for Discover fails.
                tryVerify(said, 8000)
                tryVerify(() => !said(), 15000)
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                // Without the package, the tile opens Discover and not the page.
                app.argv = ["qml6", "Main.qml", "--", "--installed", "discover", "updates"]
                app.open("updates")
                tryVerify(said, 8000)
                verify(!page.current)
            }
        }
    }
}
