// tst_Dock.qml
//
// Vesper Settings' Dock page: it shows where the dock is and how large its icons are, changes both at
// once, and says when a change didn't take. Plasma's desktop is a stand-in (service.py) that knows only the
// lines that change something. The script itself runs here too, on made-up panels.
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
        height: 720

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

        TestCase {
            name: "Dock"
            when: windowShown
            parent: app.contentItem

            readonly property var page: app.ownPages.dock
            readonly property string failure: "The dock could not be changed."
            readonly property string differ: "Your docks differ now, or one is on a screen that isn't connected. A choice here goes for all of them."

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
            // The number makes each a command of its own.
            property int runs: 0
            function run(command) {
                shell.done = false
                shell.connectSource("cd $SETTINGS_TEST_DIR; " + command + " # " + ++runs)
                tryVerify(() => shell.done, 5000, command)
                return shell.said
            }
            function asked() {
                return run("cat docks-asked").trim()
            }
            function settle() {
                tryVerify(() => page.inFlight.length === 0, 5000, "Plasma's answers")
            }
            function openPage(docks) {
                run("echo '" + JSON.stringify(docks) + "' >docks; rm -f docks-stuck; : >docks-asked")
                app.open("dock")
                tryVerify(() => page.current && shown("Back").activeFocus, 5000, "the page with Back in focus")
                settle()
                // It slides in: a click has to meet what it aims at.
                tryVerify(() => !app.pageStack.columnView.moving && Math.abs(page.mapToItem(app.contentItem, 0, 0).x) < 0.01, 5000, "the page still moves")
                waitForRendering(page, 500)
            }

            function init() {
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null, 5000, "window active")
            }
            function cleanup() {
                settle()
                app.closeOwn(page)
                tryVerify(() => !page.current, 5000, "still on the page")
                page.docks = null
                app.width = 960
                app.height = 720
            }

            function test_1_shows_what_is_data() {
                return [{ tag: "Vesper's", location: "bottom", height: 72, size: 64 }, { tag: "small", location: "left", height: 40, size: 32 },
                        // Plasma draws an icon only at 32, at 48, or at 64 and more.
                        { tag: "between", location: "left", height: 60, size: 48 }, { tag: "larger", location: "bottom", height: 84, size: 76 },
                        { tag: "thinner than here", location: "left", height: 32, size: 22, slider: 32 }]
            }
            function test_1_shows_what_is(row) {
                openPage([{ location: row.location, height: row.height }])
                compare(choice("position-bottom").picked, row.location === "bottom")
                compare(choice("position-left").picked, row.location === "left")
                compare(choice("size").value, row.slider || row.size)
                verify(shown("How large the apps' icons are, as far as there is room. Now " + row.size + " pixels."))
                compare(asked(), "", "looking changes nothing")
            }

            function test_2_changes() {
                openPage([{ location: "bottom", height: 72 }])
                mouseClick(choice("position-left"))
                verify(choice("position-left").picked && !choice("position-bottom").picked, "seen at once")
                settle()
                verify(choice("position-left").picked)
                compare(page.wantedLocation, "")
                const size = choice("size")
                mouseClick(size, size.width - 2, size.height / 2)
                compare(size.value, 96)
                settle()
                compare(size.value, 96)
                compare(asked(), 'location "left"\nheight 104')
                compare(run("cat docks").trim(), '[{"location": "left", "height": 104}]')
                verify(!shown(failure))
            }

            // At the bottom Plasma makes the dock 48 thick when asked for 40. The icons are as small as asked.
            function test_2_smallest_data() {
                return [{ tag: "bottom", docks: [{ location: "bottom", height: 72 }] },
                        { tag: "both", docks: [{ location: "bottom", height: 72 }, { location: "left", height: 72 }] }]
            }
            function test_2_smallest(row) {
                openPage(row.docks)
                const size = choice("size")
                mouseClick(size, 2, size.height / 2)
                settle()
                compare(size.value, 32)
                compare(page.iconSize, 32)
                compare(JSON.parse(run("cat docks")).map(dock => dock.height), row.docks.map(dock => dock.location === "bottom" ? 48 : 40))
                verify(!shown(failure))
            }

            // One right after the other: the second must not take the first back.
            function test_3_two_at_once() {
                openPage([{ location: "bottom", height: 72 }])
                page.move("left")
                page.resize(48)
                verify(choice("position-left").picked)
                compare(choice("size").value, 48)
                settle()
                compare(run("cat docks").trim(), '[{"location": "left", "height": 56}]')
                verify(!shown(failure))
            }

            function test_4_that_does_not_take() {
                openPage([{ location: "bottom", height: 72 }])
                run(": >docks-stuck")
                mouseClick(choice("position-left"))
                tryVerify(() => shown(failure), 5000, "says nothing")
                verify(choice("position-bottom").picked && !choice("position-left").picked)
                const size = choice("size")
                mouseClick(size, 2, size.height / 2)
                compare(size.value, 32)
                settle()
                compare(size.value, 64, "the slider stays where nothing is")
                run("rm docks-stuck")
                mouseClick(choice("position-left"))
                settle()
                verify(choice("position-left").picked)
                verify(!shown(failure))
            }

            // Plasma starts again, for example. What was known stays, and so does the way to try again.
            function test_4_no_answer_to_a_change() {
                openPage([{ location: "bottom", height: 72 }])
                run("mv docks docks.away")
                mouseClick(choice("position-left"))
                tryVerify(() => shown(failure), 5000, "says nothing")
                verify(choice("position-bottom").picked && choice("position-left").enabled && choice("size").enabled)
                run("mv docks.away docks")
                mouseClick(choice("position-left"))
                settle()
                verify(choice("position-left").picked && !shown(failure))
            }

            // On two screens, say.
            function test_5_docks_that_differ() {
                openPage([{ location: "bottom", height: 72 }, { location: "left", height: 72 }])
                verify(shown(differ))
                verify(!choice("position-bottom").picked && !choice("position-left").picked)
                verify(choice("position-bottom").activeFocusOnTab, "Tab finds no position")
                compare(choice("size").value, 64)
                mouseClick(choice("position-bottom"))
                settle()
                verify(!shown(differ))
                compare(run("cat docks").trim(), '[{"location": "bottom", "height": 72}, {"location": "bottom", "height": 72}]')
            }

            function test_6_without_a_dock_data() {
                return [{ tag: "none", docks: [], says: "There is no dock now." }, { tag: "nonsense", docks: "broken", says: "Plasma doesn't say where the dock is." }, { tag: "an error", says: "Plasma doesn't say where the dock is." }]
            }
            function test_6_without_a_dock(row) {
                openPage(row.docks)
                verify(shown(row.says))
                verify(!choice("position-left").enabled && !choice("size").enabled)
                verify(shown("Edit Mode").enabled)
            }

            // Changed in Plasma's edit mode meanwhile.
            function test_7_looks_again() {
                openPage([{ location: "bottom", height: 72 }])
                run("echo '[{\"location\": \"left\", \"height\": 88}]' >docks")
                page.refresh()
                settle()
                verify(choice("position-left").picked)
                compare(choice("size").value, 80)
            }

            // Plasma was starting again, and answers now.
            function test_7_answers_again() {
                openPage()
                verify(shown("Plasma doesn't say where the dock is."))
                run("echo '[{\"location\": \"left\", \"height\": 88}]' >docks")
                page.refresh()
                settle()
                verify(!shown("Plasma doesn't say where the dock is."))
                verify(choice("position-left").picked && choice("size").enabled)
            }

            // A size that isn't one of the slider's, from the edit mode: the keys go to one that is.
            function test_8_keyboard_from_between_data() {
                return [{ tag: "smaller", key: Qt.Key_Left, size: 64 }, { tag: "larger", key: Qt.Key_Right, size: 96 }]
            }
            function test_8_keyboard_from_between(row) {
                openPage([{ location: "bottom", height: 84 }])
                const size = choice("size")
                size.forceActiveFocus()
                keyClick(row.key)
                settle()
                compare(size.value, row.size)
                compare(page.iconSize, row.size)
                verify(!shown(failure))
            }

            function test_8_keyboard() {
                app.width = 460
                app.height = 360
                openPage([{ location: "bottom", height: 72 }])
                const inView = item => {
                    const y = item.mapToItem(app.contentItem, 0, 0).y
                    return y >= 0 && y + item.height <= app.contentItem.height
                }
                keyClick(Qt.Key_Tab)
                verify(choice("position-bottom").activeFocus)
                keyClick(Qt.Key_Right)
                verify(choice("position-left").activeFocus && choice("position-left").picked)
                keyClick(Qt.Key_Tab)
                const size = choice("size")
                verify(size.activeFocus)
                compare(size.Accessible.name, "Icon size")
                keyClick(Qt.Key_Right)
                compare(size.value, 80)
                settle()
                keyClick(Qt.Key_Left)
                keyClick(Qt.Key_Left)
                compare(size.value, 48)
                settle()
                compare(size.value, 48)
                keyClick(Qt.Key_Tab)
                verify(shown("Edit Mode").activeFocus)
                verify(inView(shown("Edit Mode")), "not in view")
                keyClick(Qt.Key_Return)
                tryVerify(() => asked().endsWith("height 56\norg.kde.PlasmaShell editMode True"), 5000, "no edit mode")
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
            }

            // The script as Plasma gets it, with Plasma's panels made up.
            function test_9_script_data() {
                const bar = ["org.vesper.searchbutton", "org.kde.plasma.systemtray"], dock = ["org.vesper.launcher", "org.kde.plasma.icontasks"]
                return [{ tag: "Vesper's", panels: [bar, dock], docks: [1] }, { tag: "two docks", panels: [dock, bar, dock], docks: [0, 2] },
                        { tag: "classic task manager", panels: [bar, ["org.kde.plasma.taskmanager"]], docks: [1] },
                        { tag: "launcher in the bar", panels: [["org.vesper.launcher"], ["org.kde.plasma.icontasks"]], docks: [1] },
                        { tag: "launcher only", panels: [bar, ["org.vesper.launcher"]], docks: [1] }, { tag: "none", panels: [bar], docks: [] }]
            }
            function test_9_script(row) {
                const panels = row.panels.map(types => ({ location: "top", height: 32, widgets: () => types.map(type => ({ type: type })) }))
                let said = ""
                const play = change => new Function("panels", "print", page.script.replace("CHANGE", change))(() => panels, text => said += text)
                play("")
                compare(JSON.parse(said), row.docks.map(() => ({ location: "top", height: 32 })))
                verify(panels.every(panel => panel.location === "top" && panel.height === 32))
                said = ""
                play('docks.forEach(dock => dock.location = "left");docks.forEach(dock => dock.height = 88);')
                compare(JSON.parse(said), row.docks.map(() => ({ location: "left", height: 88 })))
                compare(panels.map((panel, i) => panel.location === "left" ? i : -1).filter(i => i >= 0), row.docks)
            }
        }
    }
}
