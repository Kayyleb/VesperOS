// tst_Settings.qml
//
// Vesper Settings' tiles: the ones whose page isn't installed are left out, also of the search,
// and a page that doesn't open says so. The programs are stand-ins (tests/shell/settings_qml_test.sh):
// kcmshell6 stays open for kcm_mouse, ends well for kcm_users and fails for kcm_colors, and
// plasma-discover can't be started at all.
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

            function init() {
                app.argv = ["qml6", "Main.qml"]
                search("")
            }

            function test_every_tile_unless_told() {
                compare(tiles(), app.tiles.map(tile => tile.id))
            }

            function test_only_what_is_installed() {
                app.argv = ["qml6", "Main.qml", "--", "--installed", "kcm_kded", "kcm_mouse", "kcm_colors", "filesearch", "all"]
                compare(tiles(), ["kcm_colors", "kcm_mouse", "filesearch", "all"])
                // Its page is Vesper's own, but the command it runs is vesper-search's.
                app.argv = ["qml6", "Main.qml", "--", "--installed", "kcm_kded", "kcm_mouse", "kcm_colors", "all"]
                compare(tiles(), ["kcm_colors", "kcm_mouse", "all"])
                search("bluetooth")
                compare(tiles(), [])
                search("mouse")
                compare(tiles(), ["kcm_mouse"])
                search("upgrade") // a keyword of Updates
                compare(tiles(), [])
            }

            // A selected tile is filled with the accent color: its name has to be readable on that.
            function test_name_of_the_selected_tile() {
                function label(name) { return find(app.contentItem, item => item.text === name && item.horizontalAlignment === Text.AlignHCenter) }
                app.requestActivate()
                tryVerify(() => app.active && label("Bluetooth") !== null, 5000)
                app.pageStack.currentItem.focusTile("kcm_networkmanagement")
                const first = label("Wi-Fi & Network"), second = label("Bluetooth")
                tryVerify(() => first.parent.parent.highlighted, 5000)
                verify(!Qt.colorEqual(first.Kirigami.Theme.highlightedTextColor, first.Kirigami.Theme.textColor))
                compare(first.color, first.Kirigami.Theme.highlightedTextColor)
                compare(second.color, second.Kirigami.Theme.textColor)
                keyClick(Qt.Key_Right)
                compare(first.color, first.Kirigami.Theme.textColor)
                compare(second.color, second.Kirigami.Theme.highlightedTextColor)
                app.pageStack.currentItem.focusSearch()
                compare(second.color, second.Kirigami.Theme.textColor)
                mousePress(second)
                compare(second.color, second.Kirigami.Theme.highlightedTextColor)
                mouseMove(second, 0, 400)
                mouseRelease(second, 0, 400)
                compare(second.color, second.Kirigami.Theme.textColor)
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
                return [{ tag: "ends with an error", id: "kcm_colors", name: "Colors & Accent" },
                        { tag: "no program", id: "updates", name: "Updates" }]
            }
            function test_page_that_fails(row) {
                app.open(row.id)
                tryVerify(() => says(row.name + failed), 8000, "nothing says that the page didn't open")
            }
        }
    }
}
