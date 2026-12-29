// tst_About.qml
//
// Vesper Settings' About page: it opens from its tile, shows vesper-about's lines, copies them as
// they are, goes back to its tile, and says so when it can't find out anything. vesper-about and
// kcmshell6 are stand-ins (tests/shell/settings_qml_test.sh); the first says what is in
// $SETTINGS_TEST_DIR/about, and fails without that file.
//
// Author: Kayyleb
// Created: 2026-12-28
// License: GPL-3.0-or-later

import QtQuick
import QtTest

Item {
    Main {
        id: app
        width: 960
        height: 720

        TextEdit {
            id: pasted
            visible: false
        }

        TestCase {
            id: test
            name: "About"
            when: windowShown
            parent: app.contentItem

            readonly property string more: "More About This System"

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
            // On the page, and only while it is the window's: Main keeps it when it is left.
            readonly property var page: app.ownPages.about
            function shown(text) {
                return page.current ? find(page, item => item.visible && item.text === text) : null
            }
            function openAbout() {
                app.open("about")
                tryVerify(() => shown("Back") && shown("Back").activeFocus, 5000, "the page with Back in focus")
                tryVerify(() => shown("Processor") || page.failed, 5000, "an answer")
            }

            function init() {
                app.argv = ["qml6", "Main.qml"]
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null, 5000, "window active")
            }
            function cleanup() {
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000, "still on the page")
            }

            function test_1_lines_and_copy() {
                openAbout()
                tryVerify(() => shown("Processor") !== null, 5000, "the lines")
                verify(shown("Vesper 0.1"))
                verify(shown("Made up: with a colon, 4 threads"), "a value with a colon in it")
                verify(find(page, item => item.visible
                                          && item.Accessible.name === "Memory: 15.4 GiB usable"), "a row's name for a screen reader")
                const copy = shown("Copy for a Bug Report")
                copy.forceActiveFocus()
                keyClick(Qt.Key_Return)
                verify(shown("Copied"), "nothing says that it is copied")
                pasted.text = ""
                pasted.paste()
                compare(pasted.text, "Version: Vesper 0.1\nProcessor: Made up: with a colon, 4 threads\nMemory: 15.4 GiB usable")
            }

            function test_2_back_to_the_tile() {
                openAbout()
                verify(shown("Copy for a Bug Report"), "says Copied from the last visit")
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                const grid = find(app.contentItem, item => item.cellWidth !== undefined && item.model !== undefined)
                tryVerify(() => grid.activeFocus, 5000, "the tiles have the keyboard again")
                compare(grid.model.get(grid.currentIndex).tileId, "about")
                // And from here to the other page and back: never both in the row.
                app.open("filesearch")
                tryVerify(() => app.ownPages.filesearch.current, 5000)
                app.open("about")
                tryVerify(() => shown("Processor") !== null, 5000)
                compare(app.pageStack.depth, 2)
            }

            function test_3_more() {
                openAbout()
                verify(shown(more))
                app.argv = ["qml6", "Main.qml", "--", "--installed", "kcm_mouse", "about"]
                verify(!shown(more), "a button for a page that isn't there")
                app.argv = ["qml6", "Main.qml", "--", "--installed", "about", "kcm_about-distro"]
                const button = shown(more)
                verify(button)
                button.clicked()
                // The stand-in for kcmshell6 fails for it.
                const says = "The settings page could not be opened. It may have been removed, or be broken."
                tryVerify(() => find(app.contentItem.parent, item => item.visible && item.text === says) !== null, 8000)
            }

            // Little room, as with large letters: whatever has the keyboard can be seen.
            function test_3b_small_window() {
                app.width = app.minimumWidth
                app.minimumHeight = app.minimumHeight * 0.6
                app.height = app.minimumHeight
                openAbout()
                // As many lines as a real computer has.
                page.text = ["Version", "Build", "Based on", "Kernel", "Processor", "Graphics", "Memory"]
                    .map(name => name + ": some words").join("\n")
                const view = page.flickable
                tryVerify(() => view.contentHeight > view.height, 5000, "all of it fits, nothing to test")
                function inView(item) {
                    const y = item.mapToItem(view, 0, 0).y
                    return y >= 0 && y + item.height <= view.height
                }
                verify(inView(shown("Version")) && !inView(shown("Copy for a Bug Report")), "not at the beginning")
                keyClick(Qt.Key_Down)
                verify(!inView(shown("Copy for a Bug Report")), "one line is one line")
                keyClick(Qt.Key_PageDown)
                keyClick(Qt.Key_PageDown)
                verify(inView(shown("Copy for a Bug Report")) && view.atYEnd, "Page Down")
                keyClick(Qt.Key_PageUp)
                keyClick(Qt.Key_PageUp)
                verify(view.atYBeginning, "Page Up")
                for (const button of ["Copy for a Bug Report", more]) {
                    keyClick(Qt.Key_Tab)
                    verify(shown(button).activeFocus)
                    verify(inView(shown(button)), button + " has the keyboard, out of sight")
                }
                keyClick(Qt.Key_Backtab)
                keyClick(Qt.Key_Backtab)
                verify(shown("Back").activeFocus && view.atYBeginning, "Back shows the beginning")
                app.width = 960
                app.height = 720
            }

            function test_4_nothing_known() {
                // The page asks each time, and without the file the stand-in fails.
                openAbout()
                keyClick(Qt.Key_Escape)
                tryVerify(() => shown("Back") === null, 5000)
                const gone = Qt.createQmlObject('import org.kde.plasma.plasma5support as P; P.DataSource { engine: "executable"; property bool done: false; onNewData: done = true }', test)
                gone.connectSource("rm $SETTINGS_TEST_DIR/about")
                tryVerify(() => gone.done, 5000)
                openAbout()
                tryVerify(() => shown("Vesper could not find out about this system.") !== null, 5000)
                verify(!shown("Processor"), "old lines")
                verify(!shown("Copy for a Bug Report").enabled)
            }
        }
    }
}
