// tst_Appearance.qml
//
// Vesper Settings' Appearance page: it shows the mode, the accent and the wallpaper as they are, changes
// them at once, and says when a change didn't take. vesper-appearance is a stand-in
// (tests/shell/settings_qml_test.sh) that ends with the number in $SETTINGS_TEST_DIR/look-code; Plasma's
// desktop is one too (service.py). settings-looks has a test of its own (tests/shell/settings_test.sh);
// here a file says what it would.
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

Item {
    Main {
        id: app
        width: 960
        height: 900

        P5Support.DataSource {
            id: shell
            engine: "executable"
            property string said: ""
            property bool done: false
            onNewData: (source, data) => {
                disconnectSource(source)
                said = data.stdout
                done = true
            }
        }

        SignalSpy {
            id: failures
            target: app.look
            signalName: "failed"
        }

        TestCase {
            id: test
            name: "Appearance"
            when: windowShown
            parent: app.contentItem

            readonly property var page: app.ownPages.appearance
            readonly property string vesper: "/usr/share/wallpapers/Vesper"
            readonly property string lake: "/usr/share/wallpapers/Lake"
            readonly property string failure: "The wallpaper could not be changed."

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
            function choice(name) {
                return find(page, item => item.visible && item.objectName === name)
            }
            function shown(text) {
                return find(page, item => item.visible && item.text === text)
            }
            function says(text) {
                return find(app.contentItem.parent, item => item.visible && item.text === text) !== null
            }
            // The number makes each a command of its own.
            property int runs: 0
            function run(command) {
                shell.done = false
                shell.connectSource("cd $SETTINGS_TEST_DIR; " + command + " # " + ++runs)
                tryVerify(() => shell.done, 5000, command)
                return shell.said
            }
            // accent: what is set; screens: what Plasma shows on each, "kind picture".
            function given(accent, screens) {
                const looks = {
                    accent: accent,
                    accents: [{ id: "neutral", light: "#3f3f46", dark: "#e4e4e7" }, { id: "sage", light: "#2f7a47", dark: "#8fc79a" },
                              { id: "rose", light: "#b8325b", dark: "#f2789f" }],
                    wallpapers: [{ image: vesper, name: "Vesper", light: "/nowhere/l.png", dark: "/nowhere/d.png" },
                                 { image: lake, name: "Lake", light: "/nowhere/l.png", dark: "/nowhere/l.png" }]
                }
                run("printf '%s' '" + JSON.stringify(looks) + "' >looks; printf '%s\\n' '" + screens.join("' '") + "' >plasma; "
                    + "echo 0 >look-code; rm -f plasma-stuck; : >look-asked; : >plasma-asked")
                page.screenCount = screens.length
            }
            function openPage() {
                app.open("appearance")
                tryVerify(() => page.current && page.known && shown("Back").activeFocus, 5000, "the page with Back in focus")
                tryVerify(() => page.inFlight.length === 0, 5000, "Plasma's answers")
                // It slides in: a click has to meet what it aims at.
                tryVerify(() => !app.pageStack.columnView.moving && Math.abs(page.mapToItem(app.contentItem, 0, 0).x) < 1, 5000, "the page still moves")
                waitForRendering(page, 500)
            }
            function asked(file) {
                return run("cat " + file).trim()
            }

            function initTestCase() {
                page.command = "cat $SETTINGS_TEST_DIR/looks"
            }
            function init() {
                app.look.dark = false
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null, 5000, "window active")
            }
            function cleanup() {
                tryVerify(() => !app.look.busy && app.look.wantedMode === "", 8000, "a change is still on its way")
                app.closeOwn(page)
                tryVerify(() => !page.current, 5000, "still on the page")
                page.known = false
                page.ownPicture = ""
                app.width = 960
                app.height = 900
            }
            // The other files' tests have the stand-in for themselves.
            function cleanupTestCase() {
                run("rm look-code look-asked")
            }

            function test_01_shows_what_is() {
                given("sage", ["org.kde.image "])
                openPage()
                verify(choice("mode-light").picked && !choice("mode-dark").picked)
                verify(choice("accent-sage").picked && !choice("accent-neutral").picked)
                verify(shown("For selections, switches and highlights. Now Sage."))
                // Nobody has chosen one: that is the look's own.
                verify(choice("wallpaper-Vesper").picked && !choice("wallpaper-Lake").picked)
                compare(page.note, "")
                // As it looks in the mode that is.
                compare(String(find(choice("wallpaper-Vesper"), item => item.source !== undefined && item.sourceSize !== undefined).source), "file:///nowhere/l.png")
                app.look.dark = true
                verify(choice("mode-dark").picked)
                compare(String(find(choice("wallpaper-Vesper"), item => item.source !== undefined && item.sourceSize !== undefined).source), "file:///nowhere/d.png")
            }

            function test_02_reads_what_plasma_says_data() {
                return [{ tag: "a path", image: lake }, { tag: "an address", image: "file://" + lake },
                        { tag: "a folder's", image: "file://" + lake + "/" },
                        { tag: "a bare path after file://", image: "file:///home/100% lake.png", is: "/home/100% lake.png", name: "100% lake" }]
            }
            function test_02_reads_what_plasma_says(row) {
                given("neutral", ["org.kde.image " + row.image])
                openPage()
                compare(page.picture, row.is || lake)
                verify(choice("wallpaper-" + (row.name || "Lake")).picked)
            }

            function test_03_accent() {
                given("neutral", ["org.kde.image "])
                openPage()
                mouseClick(choice("accent-sage"))
                verify(choice("accent-sage").picked && !choice("accent-neutral").picked, "seen at once")
                // Of two more meanwhile the last counts, and the mode comes with it.
                mouseClick(choice("accent-neutral"))
                mouseClick(choice("accent-rose"))
                mouseClick(choice("mode-dark"))
                verify(choice("mode-dark").picked)
                run("sed -i 's/\"accent\":\"neutral\"/\"accent\":\"rose\"/' looks") // what is there when all is done
                tryCompare(app.look, "settingMode", "dark", 5000)
                app.look.dark = true
                tryVerify(() => !app.look.busy, 5000)
                compare(asked("look-asked"), "--accent sage\n--mode dark --accent rose")
                verify(choice("accent-rose").picked)
                compare(app.look.accent, "rose")
            }

            // The command takes a scheme that isn't Vesper's for a light one, so the page tells it the mode.
            function test_04_accent_after_another_scheme() {
                given("", ["org.kde.image "])
                app.look.dark = true
                openPage()
                verify(shown("For selections, switches and highlights. Now another color scheme is set."))
                verify(!choice("accent-sage").picked && !choice("accent-neutral").picked)
                verify(choice("accent-neutral").activeFocusOnTab, "Tab finds no accent")
                mouseClick(choice("accent-sage"))
                tryVerify(() => !app.look.busy, 5000)
                compare(asked("look-asked"), "--mode dark --accent sage")
            }

            function test_05_accent_that_fails() {
                given("neutral", ["org.kde.image "])
                run("echo 1 >look-code")
                openPage()
                mouseClick(choice("accent-sage"))
                tryVerify(() => says("The accent color could not be changed."), 5000, "says nothing")
                verify(choice("accent-neutral").picked && !choice("accent-sage").picked)
                // Also if a mode was asked for meanwhile, which then works.
                run("echo 1 >look-code")
                failures.clear()
                mouseClick(choice("accent-sage"))
                mouseClick(choice("mode-dark"))
                tryVerify(() => failures.count > 0, 5000, "says nothing")
                run("echo 0 >look-code")
                app.look.dark = true
                tryVerify(() => !app.look.busy, 5000)
                compare(failures.signalArguments.map(one => one[0])[0], "accent")
            }

            // With another scheme the mode is set along with the accent; what was asked for is what failed.
            function test_05_accent_that_fails_after_another_scheme() {
                given("", ["org.kde.image "])
                run("echo 1 >look-code")
                openPage()
                failures.clear()
                mouseClick(choice("accent-sage"))
                tryVerify(() => failures.count > 0 && !app.look.busy, 5000, "says nothing")
                compare(failures.signalArguments.map(one => one[0]), ["accent"])
            }

            // A mode that is there already isn't what failed, though it goes along with the accent again.
            function test_05_accent_that_fails_after_the_mode() {
                given("neutral", ["org.kde.image "])
                openPage()
                failures.clear()
                mouseClick(choice("mode-dark"))
                mouseClick(choice("accent-sage"))
                tryCompare(app.look, "settingAccent", "sage", 5000)
                run("echo 1 >look-code")
                app.look.dark = true
                tryVerify(() => failures.count > 0 && !app.look.busy, 5000, "says nothing")
                compare(failures.signalArguments.map(one => one[0]), ["accent"])
            }

            // The command sets one of Vesper's schemes, with an accent, when only the mode is asked for.
            function test_05_mode_brings_an_accent() {
                given("", ["org.kde.image "])
                openPage()
                compare(app.look.accent, "")
                run("sed -i 's/\"accent\":\"\"/\"accent\":\"neutral\"/' looks")
                mouseClick(choice("mode-dark"))
                app.look.dark = true
                tryVerify(() => choice("accent-neutral").picked, 5000, "the page doesn't look again")
            }

            function test_06_wallpaper_on_every_screen() {
                given("neutral", ["org.kde.image ", "org.kde.image "])
                openPage()
                mouseClick(choice("wallpaper-Lake"))
                verify(choice("wallpaper-Lake").picked && !choice("wallpaper-Vesper").picked, "seen at once")
                tryCompare(page, "wantedPicture", "", 5000)
                compare(page.picture, lake)
                compare(page.note, "")
                compare(asked("plasma-asked"), "0 org.kde.image file://" + lake + "\n1 org.kde.image file://" + lake)
            }

            function test_07_wallpaper_that_does_not_take() {
                given("neutral", ["org.kde.image "])
                run(": >plasma-stuck")
                openPage()
                mouseClick(choice("wallpaper-Lake"))
                tryVerify(() => shown(failure), 5000, "says nothing")
                verify(page.noteIsError)
                verify(choice("wallpaper-Vesper").picked && !choice("wallpaper-Lake").picked)
                // It is still there when the page only looks again, and gone with the next that works.
                page.refresh()
                tryVerify(() => page.inFlight.length === 0, 5000)
                verify(shown(failure))
                run("rm plasma-stuck")
                mouseClick(choice("wallpaper-Lake"))
                tryCompare(page, "picture", lake, 5000)
                verify(!shown(failure))
            }

            function test_08_own_picture() {
                const path = "/home/a b/See #1 100% \u00e9.v2.png"
                given("neutral", ["org.kde.image "])
                openPage()
                page.setPicture(path)
                tryCompare(page, "picture", path, 5000)
                compare(asked("plasma-asked"), "0 org.kde.image file:///home/a%20b/See%20%231%20100%25%20%C3%A9.v2.png")
                compare(page.pictures.map(one => one.name), ["See #1 100% \u00e9.v2", "Vesper", "Lake"])
                verify(choice("wallpaper-See #1 100% \u00e9.v2").picked)
                // It stays, to come back to, and the choices are the same ones: the keyboard keeps its place.
                const other = choice("wallpaper-Lake")
                mouseClick(other)
                tryCompare(page, "picture", lake, 5000)
                compare(choice("wallpaper-Lake"), other)
                compare(page.pictures.length, 3)
            }

            function test_09_not_one_picture_data() {
                return [{ tag: "different", screens: ["org.kde.image " + lake, "org.kde.image "], note: "Your screens have different wallpapers now. A picture chosen here goes on all of them." },
                        { tag: "slideshow", screens: ["org.kde.slideshow " + lake], note: "The desktop shows something other than a picture now, a slideshow for example." }]
            }
            function test_09_not_one_picture(row) {
                given("neutral", row.screens)
                openPage()
                verify(shown(row.note))
                verify(!page.noteIsError)
                verify(!choice("wallpaper-Lake").picked && !choice("wallpaper-Vesper").picked)
                verify(choice("wallpaper-Vesper").activeFocusOnTab && !choice("wallpaper-Lake").activeFocusOnTab, "Tab finds no wallpaper")
                compare(page.pictures.length, 2)
                mouseClick(choice("wallpaper-Lake"))
                tryCompare(page, "picture", lake, 5000)
                compare(page.note, "")
            }

            // Tab finds the wallpapers also when the desktop shows one that isn't in the list.
            function test_09_not_in_the_list_data() {
                return [{ tag: "a folder", image: "/opt/wallpapers/Gone" }, { tag: "no ending", image: "/home/picture" }]
            }
            function test_09_not_in_the_list(row) {
                given("neutral", ["org.kde.image " + row.image])
                openPage()
                compare(page.picture, row.image)
                compare(page.pictures.length, 2)
                verify(choice("wallpaper-Vesper").activeFocusOnTab && !choice("wallpaper-Lake").activeFocusOnTab)
            }

            // From a phone or the network: the desktop would stay empty.
            function test_09_picture_from_elsewhere() {
                given("neutral", ["org.kde.image "])
                openPage()
                page.take("smb://nas/pictures/a.png")
                verify(page.noteIsError && shown(page.note))
                compare(page.wantedPicture, "")
                compare(asked("plasma-asked"), "")
                page.take("file:///home/a%20b.png")
                tryCompare(page, "picture", "/home/a b.png", 5000)
                compare(page.note, "")
            }

            // A screen that Plasma doesn't know (it mirrors another) doesn't count; without Plasma nothing is picked.
            function test_10_screens_plasma_does_not_know() {
                given("neutral", ["org.kde.image " + lake])
                page.screenCount = 2
                openPage()
                compare(page.picture, lake)
                compare(page.note, "")
                mouseClick(choice("wallpaper-Vesper"))
                tryCompare(page, "wantedPicture", "", 5000)
                compare(page.picture, vesper)
                compare(page.note, "")
                run(": >plasma")
                page.refresh()
                tryVerify(() => shown("Plasma doesn't say which wallpaper it shows."), 5000)
                compare(page.picture, "")
            }

            function test_11_without_the_list() {
                given("neutral", ["org.kde.image "])
                run("echo broken >looks")
                openPage()
                compare(page.accents.length, 0)
                compare(page.pictures.length, 0)
                compare(choice("accent-neutral"), null)
                mouseClick(choice("mode-dark"))
                verify(choice("mode-dark").picked)
                app.look.dark = true
                verify(shown("Color Schemes") && shown("Wallpaper Options"))
            }

            function test_12_keyboard() {
                given("neutral", ["org.kde.image "])
                app.width = 460
                app.height = 360
                openPage()
                const inView = item => {
                    const y = item.mapToItem(app.contentItem, 0, 0).y
                    return y >= 0 && y + item.height <= app.contentItem.height
                }
                keyClick(Qt.Key_Tab)
                verify(choice("mode-light").activeFocus)
                keyClick(Qt.Key_Tab)
                verify(choice("accent-neutral").activeFocus)
                keyClick(Qt.Key_Right)
                verify(choice("accent-sage").activeFocus && choice("accent-sage").picked)
                keyClick(Qt.Key_Right)
                keyClick(Qt.Key_Right) // round to the first
                verify(choice("accent-neutral").activeFocus && choice("accent-neutral").picked)
                keyClick(Qt.Key_Tab)
                verify(shown("Choose a Picture\u2026").activeFocus)
                keyClick(Qt.Key_Tab)
                verify(choice("wallpaper-Vesper").activeFocus)
                verify(inView(choice("wallpaper-Vesper")), "not in view")
                keyClick(Qt.Key_Left)
                verify(choice("wallpaper-Lake").activeFocus && choice("wallpaper-Lake").picked)
                tryCompare(page, "picture", lake, 5000)
                verify(choice("wallpaper-Lake").activeFocus, "the keyboard lost its place")
                keyClick(Qt.Key_Tab)
                verify(shown("Color Schemes").activeFocus)
                verify(inView(shown("Color Schemes")), "not in view")
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
            }

            function test_13_read_aloud() {
                given("sage", ["org.kde.image "])
                openPage()
                for (const [name, words, picked] of [["mode-light", "Light", true], ["mode-dark", "Dark", false], ["accent-sage", "Sage", true],
                                                     ["accent-neutral", "Neutral", false], ["wallpaper-Vesper", "Vesper", true], ["wallpaper-Lake", "Lake", false]]) {
                    const one = choice(name)
                    compare(one.Accessible.role, Accessible.RadioButton, name)
                    compare(one.Accessible.name, words)
                    compare(one.Accessible.checked, picked, name)
                    compare(one.checked, picked, name)
                }
                // Chosen by a screen reader's own command.
                choice("accent-neutral").Accessible.pressAction()
                verify(choice("accent-neutral").Accessible.checked && !choice("accent-sage").Accessible.checked)
                compare(choice("accent-sage").checked, false)
            }

            // The same change from the switch in the header.
            function test_14_the_header_s_switch() {
                given("neutral", ["org.kde.image "])
                app.look.choose("mode", "dark")
                openPage()
                verify(choice("mode-dark").picked)
                verify(choice("accent-neutral").picked, "the accent isn't known although nobody changes it")
                app.look.dark = true
            }
        }
    }
}
