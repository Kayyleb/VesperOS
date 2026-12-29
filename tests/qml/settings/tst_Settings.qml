// tst_Settings.qml
//
// Vesper Settings' tiles: the ones whose page isn't installed are left out, also of the search,
// and a page that doesn't open says so. The switch for dark mode. The programs are stand-ins (tests/shell/settings_qml_test.sh):
// kcmshell6 stays open for kcm_mouse, ends well for kcm_users and fails for kcm_colors, and
// plasma-discover can't be started at all. vesper-appearance notes how it was called, and fails
// the fourth time.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtTest
import org.kde.kirigami as Kirigami

Item {
    Main {
        id: app
        width: 960
        height: 720

        TestCase {
            name: "Settings"
            when: windowShown
            parent: app.contentItem

            readonly property string failed: " could not be opened. It may have been removed, or be broken."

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

            function tiles() {
                const grid = find(app.contentItem, item => item.cellWidth !== undefined && item.model !== undefined)
                verify(grid, "the grid of tiles")
                const ids = []
                for (let i = 0; i < grid.model.count; i++)
                    ids.push(grid.model.get(i).tileId)
                return ids
            }

            function search(text) {
                const field = find(app.contentItem, item => item.placeholderText === "Search settings")
                verify(field, "the search field")
                field.text = text
            }

            function says(text) {
                const shows = item => item.visible && item.text === text
                return find(app.contentItem, shows) !== null || find(app.Controls.Overlay.overlay, shows) !== null
            }

            function initTestCase() {
                app.requestActivate()
                tryVerify(() => app.active && app.activeFocusItem !== null, 5000, "the window has no focus")
            }

            function init() {
                app.argv = ["qml6", "Main.qml"]
                search("")
            }

            function darkSwitch() {
                const found = find(app.contentItem, item => item.text === "Dark mode" && item.checked !== undefined)
                verify(found, "the switch")
                return found
            }

            // Before the tests below, which write look.dark themselves.
            function test_dark_mode_goes_by_the_colors() {
                const control = darkSwitch()
                app.Kirigami.Theme.inherit = false
                for (const color of ["#1c1d21", "#fafafb", "#1c1d21", "#fafafb"]) {
                    app.Kirigami.Theme.backgroundColor = color
                    tryCompare(control, "checked", color === "#1c1d21", 2000, color)
                }
            }

            // Made up as if the colors had changed: with no Plasma here they don't.
            function test_dark_mode_shows_what_is() {
                const control = darkSwitch()
                for (const dark of [true, false, true, false]) {
                    app.look.dark = dark
                    compare(control.checked, dark)
                }
            }

            function test_dark_mode_switches() {
                const control = darkSwitch()
                app.look.dark = false
                compare(control.checked, false)
                mouseClick(control)
                compare(control.checked, true)
                compare(app.look.settingMode, "dark")
                // Three more clicks meanwhile: only the last wish is carried out, after the first. The
                // first one's colors arrive in between, and the switch still shows the last wish.
                mouseClick(control)
                app.look.dark = true
                compare(control.checked, false)
                mouseClick(control)
                compare(control.checked, true)
                mouseClick(control)
                compare(control.checked, false)
                compare(app.look.settingMode, "dark")
                tryCompare(app.look, "settingMode", "light", 5000)
                compare(control.checked, false)
                app.look.dark = false
                tryCompare(app.look, "settingMode", "", 5000)
                verify(!says("The mode could not be changed."))
                // With the keyboard; the colors follow, and the switch with them from then on.
                control.forceActiveFocus()
                tryCompare(control, "activeFocus", true)
                keyClick(Qt.Key_Space)
                compare(control.checked, true)
                app.look.dark = true
                tryCompare(app.look, "settingMode", "", 5000)
                wait(2300)
                compare(control.checked, true)
                verify(!says("The mode could not be changed."))
                app.look.dark = false
                compare(control.checked, false)
            }

            function test_dark_mode_that_fails() {
                const control = darkSwitch()
                app.look.dark = true
                compare(control.checked, true)
                // The stand-in's fourth call, after the three above: it fails.
                mouseClick(control)
                compare(control.checked, false)
                tryVerify(() => says("The mode could not be changed."), 5000, "says nothing")
                tryCompare(control, "checked", true, 1000, "the switch doesn't go back")
            }

            // The command says that all is well, but the colors stay.
            function test_dark_mode_without_new_colors() {
                tryVerify(() => !says("The mode could not be changed."), 20000, "the last test's message stays")
                const control = darkSwitch()
                app.look.dark = true
                mouseClick(control)
                compare(control.checked, false)
                tryVerify(() => says("The mode could not be changed."), 8000, "says nothing")
                compare(control.checked, true)
            }

            function test_every_tile_unless_told() {
                compare(tiles(), app.tiles.map(tile => tile.id))
            }

            function test_only_what_is_installed() {
                app.argv = ["qml6", "Main.qml", "--", "--installed", "kcm_kded", "kcm_mouse", "kcm_clock", "filesearch", "all"]
                compare(tiles(), ["kcm_mouse", "kcm_clock", "filesearch", "all"])
                // Its page is Vesper's own, but the command it runs is vesper-search's.
                app.argv = ["qml6", "Main.qml", "--", "--installed", "kcm_kded", "kcm_mouse", "kcm_clock", "all"]
                compare(tiles(), ["kcm_mouse", "kcm_clock", "all"])
                search("bluetooth")
                compare(tiles(), [])
                search("mouse")
                compare(tiles(), ["kcm_mouse"])
                search("upgrade") // a keyword of Updates
                compare(tiles(), [])
            }

            // The name's color is the window's, so what is behind it may only be a tint, whatever Qt's style draws.
            function test_name_of_a_tile_on_the_keyboard_s_way() {
                app.pageStack.initialPage.focusSearch()
                keyClick(Qt.Key_Down)
                const tile = find(app.contentItem, item => item.visible && item.highlighted === true && item.background)
                verify(tile, "no tile is marked")
                verify(tile.background.color.a > 0.1 && tile.background.color.a < 0.3, "the tint is " + tile.background.color.a)
            }

            function test_page_that_opens_data() {
                return [{ tag: "stays open", id: "kcm_mouse", name: "Mouse" }, { tag: "closed soon", id: "kcm_users", name: "Users" }]
            }
            function test_page_that_opens(row) {
                app.open(row.id)
                wait(4500)
                verify(!says(row.name + failed), "a page that opened is reported as failed")
            }

            function test_page_that_fails_data() {
                return [{ tag: "ends with an error", id: "kcm_clock", name: "Date & Time" },
                        { tag: "a button's page", id: "kcm_colors", name: "Color Schemes" },
                        { tag: "no program", id: "discover", name: "Discover" }]
            }
            function test_page_that_fails(row) {
                app.open(row.id)
                tryVerify(() => says(row.name + failed), 8000, "nothing says that the page didn't open")
            }
        }
    }
}
