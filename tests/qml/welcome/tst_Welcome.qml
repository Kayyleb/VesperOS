// tst_Welcome.qml
//
// Welcome's window with a fake plasma-nm (tests/qml/welcome/fake): page lists, footer, keys,
// focus, names and the smallest window. Every test starts from reset().
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.plasma.networkmanagement as PlasmaNM
import "Schemes.js" as Schemes // Made by tests/shell/welcome_qml_test.sh from the shipped color schemes.

Item {
    Main {
        id: app
        width: 920
        height: 410

        TestCase {
            id: testCase
            name: "Welcome"
            when: windowShown
            parent: app.contentItem

            SignalSpy {
                id: ran
                target: app
                signalName: "ran"
            }

            readonly property var modes: ({
                live: ["--live", "--installer"],
                liveNoInstaller: ["--live"],
                first: [],
                noZone: ["--zone-unset"],
                reopened: ["--reopened"]
            })

            property font usualFont
            property color usualBase
            function initTestCase() {
                usualFont = app.textFont
                usualBase = app.base
            }

            // Before each test: nobody has picked a time zone, whatever this computer has. The
            // command is always the same, as in use; what it finds changes.
            function init() {
                setZone("Atlantic/St_Helena")
                app.zoneCommand = "readlink \"$WELCOME_TEST_DIR/localtime\""
                app.zoneSet = false
            }
            function setZone(zone) {
                app.run("ln -sfn /usr/share/zoneinfo/" + zone + " \"$WELCOME_TEST_DIR/localtime\"")
                wait(200)
            }

            // Also after a failure, so one test's font or colors don't fail the next.
            function cleanup() {
                app.textFont = usualFont
                app.base = usualBase
            }

            function reset(argumentsList, connectivity) {
                PlasmaNM.FakeState.connectivity = connectivity === undefined ? 4 : connectivity
                app.argv = ["qml6", "Main.qml"].concat(argumentsList)
                app.go(app.pages[0])
                settle()
                ran.clear()
                // Key events reach the window only once it is active and has a focus item.
                app.requestActivate()
                tryVerify(() => app.active && app.activeFocusItem !== null, 5000, "window active")
                app.width = 920
                app.height = 410
                settle()
            }

            // Let the layout finish after a change, so clicks land where the items are.
            function settle() {
                wait(100)
            }

            function find(item, name) {
                if (item.objectName === name)
                    return item
                const kids = item.children
                for (let i = 0; i < kids.length; i++) {
                    const found = find(kids[i], name)
                    if (found)
                        return found
                }
                return null
            }

            function findAll(item, test, out) {
                if (test(item))
                    out.push(item)
                for (let i = 0; i < item.children.length; i++)
                    findAll(item.children[i], test, out)
                return out
            }

            function root() { return app.contentItem }
            function button(name) { return find(root(), name) }
            function isButton(item) { return item.hasOwnProperty("clicked") && item.hasOwnProperty("text") && item.hasOwnProperty("highlighted") }
            function allButtons() { return findAll(root(), item => isButton(item) && item.visible, []) }

            // The page as someone reads it.
            function spoken() { return app.page.lines.concat(app.page.note || []).join(" ") }

            function pageIds() { return app.pages.slice() }

            function test_window_sets_domain_and_shows() {
                compare(Qt.application.domain, "welcome.vesper.org")
                verify(app.visible)
                compare(app.title, "Welcome to Vesper")
            }

            function test_page_lists_by_mode_and_network_state() {
                reset(modes.live, 4)
                compare(pageIds(), ["live", "network"], "live keeps the Network page even when connected")
                reset(modes.first, 4)
                compare(app.mode, "first-login")
                compare(pageIds(), ["welcome", "look", "apps", "tour"], "connected first login leaves the Network page out")
                for (const state of [0, 1, 2, 3]) {
                    reset(modes.first, state)
                    compare(pageIds(), ["welcome", "network", "look", "apps", "tour"], "connectivity " + state)
                }
                reset(modes.reopened, 4)
                compare(pageIds(), ["welcome", "network", "look", "apps", "tour"], "reopened by hand shows every page")
                reset(modes.first, 4)
                compare(app.reopened, false)
            }

            function test_connectivity_changes_live() {
                reset(modes.first, 4)
                compare(pageIds(), ["welcome", "look", "apps", "tour"])
                PlasmaNM.FakeState.connectivity = 1
                compare(pageIds(), ["welcome", "network", "look", "apps", "tour"])
                app.go("network")
                PlasmaNM.FakeState.connectivity = 4
                compare(pageIds(), ["welcome", "network", "look", "apps", "tour"], "the page isn't taken from under the reader")
                compare(app.currentId, "network")
                app.go("tour")
                compare(pageIds(), ["welcome", "look", "apps", "tour"], "and goes once left")
            }

            function test_buttons_move_between_pages() {
                reset(modes.first, 1)
                const back = button("backButton")
                verify(!back.visible, "nothing to go back to on the first page")
                mouseClick(button("pageButton0"))
                compare(app.currentId, "network")
                verify(back.visible)
                compare(back.text, "Back")
                settle()
                mouseClick(button("pageButton0"))
                compare(app.currentId, "look")
                settle()
                mouseClick(button("pageButton0"))
                compare(app.currentId, "apps")
                settle()
                mouseClick(button("pageButton0"))
                compare(app.currentId, "tour")
                settle()
                mouseClick(back)
                compare(app.currentId, "apps")
                mouseClick(back)
                compare(app.currentId, "look")
                mouseClick(back)
                compare(app.currentId, "network")
                mouseClick(back)
                compare(app.currentId, "welcome")
                verify(!back.visible)
            }

            function test_closing_buttons_close_the_window() {
                // The page and the button that closes Welcome from it.
                for (const c of [[modes.first, "welcome", "pageButton1"], [modes.first, "tour", "pageButton0"],
                                 [modes.live, "network", "pageButton0"], [modes.liveNoInstaller, "network", "pageButton0"]]) {
                    reset(c[0], 4)
                    app.go(c[1])
                    settle()
                    mouseClick(button(c[2]))
                    verify(!app.visible, c[1] + ": " + c[2] + " closes the window")
                    compare(ran.count, 0)
                    app.visible = true
                }
            }

            // On every page: no two controls that do the same, one main button, and always a way on.
            function test_every_control_does_something_else() {
                for (const setup of [modes.live, modes.liveNoInstaller, modes.first, modes.reopened]) {
                    reset(setup, 1)
                    for (const id of app.pages) {
                        app.go(id)
                        settle()
                        const does = app.page.buttons.map(b => b.command)
                        if (!app.first)
                            does.push("back")
                        if (button("officeButton") && button("officeButton").visible)
                            does.push("office")
                        compare(new Set(does).size, does.length, id + ": " + does)
                        const labels = allButtons().map(b => b.text)
                        compare(labels.length, does.length, id + ": a button for each, and no other: " + labels)
                        compare(new Set(labels).size, labels.length, id + ": " + labels)
                        compare(allButtons().filter(b => b.main).length, 1, id + ": one main button")
                        verify(button("pageButton0").main, id + ": the first one")
                        verify(does.indexOf(app.last ? "close" : "next") >= 0, id + ": a way on")
                    }
                }
            }

            // The main button is where it was, whichever page it is.
            function test_main_button_stays_in_place() {
                for (const setup of [modes.live, modes.reopened]) {
                    reset(setup, 1)
                    const places = app.pages.map(id => {
                        app.go(id)
                        settle()
                        const b = button("pageButton0"), at = b.mapToItem(root(), b.width / 2, 0)
                        return Math.round(at.x) + "," + Math.round(at.y)
                    })
                    compare(new Set(places).size, 1, places.join(" "))
                }
            }

            function test_words_and_buttons_are_centered() {
                reset(modes.live, 1)
                for (const id of app.pages) {
                    app.go(id)
                    settle()
                    for (const name of ["picture", "heading", "line", "pageButton0", "pageButton1", "note", "dots"]) {
                        const item = button(name)
                        const middle = item.mapToItem(root(), item.width / 2, 0).x
                        verify(Math.abs(middle - root().width / 2) <= 1, id + "/" + name + " at " + middle)
                    }
                }
            }

            function test_dots_follow_the_pages() {
                reset(modes.first, 1)
                compare(button("dots").Accessible.name, "Page 1 of 5")
                app.next()
                compare(button("dots").Accessible.name, "Page 2 of 5")
                reset(modes.first, 4)
                compare(button("dots").Accessible.name, "Page 1 of 4")
            }

            function test_alt_arrows() {
                reset(modes.first, 1)
                tryVerify(() => app.heading.activeFocus, 2000, "focus starts on the heading")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "network")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "look")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "apps")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "tour")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "tour", "no page after the last")
                keyClick(Qt.Key_Left, Qt.AltModifier)
                keyClick(Qt.Key_Left, Qt.AltModifier)
                keyClick(Qt.Key_Left, Qt.AltModifier)
                compare(app.currentId, "network")
                keyClick(Qt.Key_Left, Qt.AltModifier)
                keyClick(Qt.Key_Left, Qt.AltModifier)
                compare(app.currentId, "welcome", "no page before the first")
                // Plain arrows belong to the choices on later pages.
                keyClick(Qt.Key_Right)
                compare(app.currentId, "welcome")
            }

            function test_alt_arrows_from_a_button() {
                reset(modes.first, 1)
                button("pageButton1").forceActiveFocus()
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "network", "keys pressed on a button still move the page")
            }

            function test_escape_does_nothing() {
                reset(modes.first, 1)
                keyClick(Qt.Key_Escape)
                verify(app.visible)
                compare(app.currentId, "welcome")
            }

            function test_focus_moves_to_the_heading() {
                reset(modes.first, 1)
                button("pageButton0").forceActiveFocus()
                verify(!app.heading.activeFocus)
                app.next()
                tryVerify(() => app.heading.activeFocus, 2000, "heading focused on the next page")
                compare(app.heading.text, "With or without internet")
                button("backButton").forceActiveFocus()
                app.back()
                tryVerify(() => app.heading.activeFocus, 2000, "heading focused after Back")
                compare(app.heading.text, "Welcome to Vesper")
            }

            // Started at login: "seen" is recorded at the window's first frame, once. Without
            // --report-shown, never.
            function test_reports_its_first_frame_once() {
                reset(modes.live, 4)
                app.requestUpdate()
                settle()
                compare(ran.count, 0, "started by hand: nothing recorded")
                compare(app.reported, false)
                app.argv = ["qml6", "Main.qml", "--live", "--report-shown"]
                compare(ran.count, 0, "not before a frame is drawn")
                app.requestUpdate()
                tryCompare(ran, "count", 1, 5000, "recorded at a frame")
                compare(ran.signalArguments[0][0], "vesper-welcome --shown")
                app.go("network")
                app.requestUpdate()
                settle()
                compare(ran.count, 1, "once")
                app.reported = false
            }

            // The boot test (tests/boot/boot-smoke.sh) presses these keys blind.
            function test_tab_order_on_the_live_pages() {
                reset(modes.live, 1)
                tryVerify(() => app.heading.activeFocus)
                for (const name of ["pageButton0", "pageButton1", "pageButton0"]) {
                    keyClick(Qt.Key_Tab)
                    compare(app.activeFocusItem.objectName, name, "live page")
                }
                // Alt+Left and Alt+Right start over from the heading, wherever the focus was.
                keyClick(Qt.Key_Left, Qt.AltModifier)
                compare(app.currentId, "live")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "network")
                tryVerify(() => app.heading.activeFocus)
                for (const name of ["pageButton0", "pageButton1", "backButton", "pageButton0"]) {
                    keyClick(Qt.Key_Tab)
                    compare(app.activeFocusItem.objectName, name, "network page")
                }
                keyClick(Qt.Key_Return)
                verify(!app.visible, "the main button closes the window")
                app.visible = true
            }

            function test_keys_press_the_focused_button() {
                for (const key of [Qt.Key_Space, Qt.Key_Return, Qt.Key_Enter]) {
                    reset(modes.live, 4)
                    button("pageButton0").forceActiveFocus()
                    keyClick(key)
                    compare(ran.count, 1, "page button, key " + key)
                    compare(app.currentId, "live")
                    button("pageButton1").forceActiveFocus()
                    keyClick(key)
                    compare(app.currentId, "network", "the alternative, key " + key)
                    button("backButton").forceActiveFocus()
                    keyClick(key)
                    compare(app.currentId, "live", "Back, key " + key)
                }
                // On the heading Enter does nothing.
                reset(modes.live, 4)
                tryVerify(() => app.heading.activeFocus)
                keyClick(Qt.Key_Return)
                compare(app.currentId, "live")
                compare(ran.count, 0)
            }

            function luminance(c) {
                const f = v => v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4)
                return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b)
            }

            function contrast(a, b) {
                const la = luminance(a), lb = luminance(b)
                return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
            }

            // A color as it looks on the background, with its transparency.
            function over(c, opacity) {
                const o = c.a * opacity
                return Qt.rgba(c.r * o + app.base.r * (1 - o), c.g * o + app.base.g * (1 - o), c.b * o + app.base.b * (1 - o), 1)
            }

            function test_text_is_readable_in_light_and_dark() {
                reset(modes.live, 4)
                const before = app.base
                const texts = findAll(root(), item => ["heading", "line", "note"].indexOf(item.objectName) >= 0, [])
                compare(texts.length, 4, "heading, two lines and the note")
                for (const background of ["#fafafb", "#eceef1", "#1f2024", "#17181b"]) {
                    app.base = background
                    compare(app.color.toString(), background)
                    for (const item of texts)
                        verify(contrast(over(item.color, item.opacity), app.base) >= 4.5, item.text + " on " + background)
                    verify(contrast(button("heading").color, app.base) >= 7, "heading on " + background)
                    const quiet = button("pageButton1")
                    verify(contrast(quiet.contentItem.color, app.base) >= 7, "the alternative on " + background)
                    const dots = findAll(button("dots"), item => item.hasOwnProperty("radius"), [])
                    compare(dots.length, 2)
                    const seen = over(dots[1].color, dots[1].opacity)
                    verify(contrast(seen, app.base) >= 3, "inactive dot on " + background + ": " + contrast(seen, app.base))
                }
                app.base = before
                // The main button takes its colors from the scheme; it must not look like the other.
                const main = button("pageButton0")
                // (Whether this pair is readable is the next test's: the test's own style isn't Vesper's.)
                compare(main.contentItem.color.toString(), app.contentItem.Kirigami.Theme.highlightedTextColor.toString())
                compare(main.background.color.toString(), app.contentItem.Kirigami.Theme.highlightColor.toString())
                compare(button("pageButton1").background.color.a, 0, "the alternative has no fill")
            }

            // tools/gen/colorschemes.py holds the text at 4.5:1 on the scheme's own fill only. The
            // shades under the pointer and while pressed are Welcome's, so they are checked here,
            // in all ten schemes and as they look on the window.
            function test_main_button_is_readable_in_every_scheme() {
                reset(modes.live, 4)
                const before = app.base
                compare(Schemes.list.length, 10)
                compare(new Set(Schemes.list.map(s => s.fill + s.window)).size, 10, "ten different ones")
                const main = button("pageButton0"), label = main.contentItem, fill = main.background
                main.hoverEnabled = true // As on a desktop; the test's platform has it off.
                for (const scheme of Schemes.list) {
                    app.base = scheme.window
                    main.fill = scheme.fill
                    main.fillText = scheme.text
                    const looks = state => {
                        const under = over(fill.color, fill.opacity * main.opacity)
                        const o = label.color.a * label.opacity * main.opacity, c = label.color
                        const text = Qt.rgba(c.r * o + under.r * (1 - o), c.g * o + under.g * (1 - o), c.b * o + under.b * (1 - o), 1)
                        const ratio = contrast(text, under)
                        verify(ratio >= 4.5, scheme.name + ", " + state + ": " + ratio.toFixed(2) + ":1 on " + under)
                        return under
                    }
                    mouseMove(root(), 1, 1)
                    tryVerify(() => !main.hovered)
                    const normal = looks("normal")
                    compare(normal.toString(), Qt.color(scheme.fill).toString(), scheme.name + ": the scheme's accent")
                    mouseMove(main, main.width / 2, main.height / 2)
                    tryVerify(() => main.hovered)
                    const hovered = looks("hover")
                    mousePress(main)
                    verify(main.down)
                    const pressed = looks("pressed")
                    // Let go outside the button, so nothing is run.
                    mouseMove(root(), 1, 1)
                    mouseRelease(root(), 1, 1)
                    const differs = (a, b) => Math.max(Math.abs(a.r - b.r), Math.abs(a.g - b.g), Math.abs(a.b - b.b)) >= 0.03
                    verify(differs(normal, hovered) && differs(hovered, pressed), scheme.name + ": each state shows: " + [normal, hovered, pressed])
                }
                compare(ran.count, 0)
                app.base = before
                // New buttons, with the theme's own colors again.
                app.go("network")
                app.go("live")
                settle()
                compare(button("pageButton0").fill.toString(), app.contentItem.Kirigami.Theme.highlightColor.toString())
            }

            // Vesper's pages show the mark alone, in the colors for the background, with nothing
            // behind it; the others show an icon. Screen readers pass over both.
            function test_logo_follows_light_and_dark() {
                reset(modes.reopened, 1)
                app.width = app.unit * 34
                app.height = app.unit * 28
                const colors = { "#fafafb": ["mark-light.svg", "#4e3d7e"], "#1c1d21": ["mark-dark.svg", "#cbbef7"] }
                const picture = button("picture"), logo = button("pictureLogo"), icon = button("pictureIcon")
                for (const item of [picture, logo, icon])
                    verify(item.Accessible.ignored, item.objectName)
                for (const background of ["#fafafb", "#1c1d21", "#fafafb"]) {
                    app.base = background
                    settle()
                    verify(picture.visible && logo.visible && !icon.visible, background)
                    compare(String(logo.source).split("/").pop(), colors[background][0])
                    compare(logo.status, Image.Ready)
                    fuzzyCompare(logo.paintedWidth / logo.paintedHeight, 122 / 108, 0.02, "its shape")
                    compare(logo.height, picture.height)
                    verify(logo.implicitHeight >= logo.height, "sharp: drawn at " + logo.implicitHeight + " for " + logo.height)
                    const shot = grabImage(root()), at = logo.mapToItem(root(), 0, 0)
                    const pixel = (x, y) => shot.pixel(Math.floor(at.x + x), Math.floor(at.y + y)).toString()
                    let mark = 0
                    for (let x = 0; x < logo.width; x++)
                        for (let y = 0; y < logo.height; y++)
                            if (pixel(x, y) === colors[background][1])
                                mark++
                    const share = mark / (logo.width * logo.height)
                    verify(share > 0.04 && share < 0.2, background + ": the mark's color covers " + share)
                    for (const x of [1, logo.width - 2])
                        for (const y of [1, logo.height - 2])
                            compare(pixel(x, y), background, "nothing behind it")
                }
                for (const id of ["network", "tour"]) {
                    app.go(id)
                    settle()
                    verify(!logo.visible && icon.visible, id)
                    compare(icon.source, app.page.icon)
                }
                reset(modes.live, 1)
                app.width = app.unit * 34
                app.height = app.unit * 28
                settle()
                verify(logo.visible && !icon.visible, "the live session's first page too")
            }

            function test_keyboard_focus_shows() {
                reset(modes.live, 4)
                const main = button("pageButton0"), ring = main.background.children[0]
                verify(!ring.visible)
                tryVerify(() => app.heading.activeFocus)
                keyClick(Qt.Key_Tab)
                verify(main.activeFocus && ring.visible, "a ring around the focused button")
                keyClick(Qt.Key_Tab)
                verify(!ring.visible && button("pageButton1").background.children[0].visible, "and it moves on")
            }

            function test_every_page_is_named() {
                for (const setup of [[modes.live, 1], [modes.liveNoInstaller, 1], [modes.first, 1], [modes.noZone, 1], [modes.reopened, 4]]) {
                    reset(setup[0], setup[1])
                    for (const id of app.pages) {
                        app.go(id)
                        settle()
                        verify(app.heading.text !== "", id + ": heading text")
                        compare(app.heading.Accessible.role, Accessible.Heading)
                        compare(app.heading.Accessible.name, app.heading.text)
                        compare(app.heading.Accessible.description, spoken())
                        const buttons = allButtons()
                        verify(buttons.length >= 1, id + ": buttons found")
                        for (const b of buttons) {
                            verify(b.text !== "", id + ": button without text")
                            compare(b.Accessible.name, b.text, id + ": button name")
                        }
                        const page = app.page
                        verify(page.buttons.length <= 2, id + ": at most two page buttons")
                        verify(page.lines.length >= 1 && page.lines.length <= 2, id + ": one or two lines")
                        for (const line of page.lines)
                            verify(line.length <= 110, id + ": short: " + line)
                        compare(page.icon === "", id === "look" || id === "apps", id + ": a picture, or the cards")
                        for (const dead of ["USB", "stick"])
                            verify(spoken().indexOf(dead) < 0, id + ": it may be a virtual machine")
                    }
                }
            }

            // Buttons, note and dots inside the window, and every word reachable by scrolling:
            // a small screen, the window's minimum, and the usual size, each also with a font
            // 1.6 times the size.
            function test_small_window_keeps_everything_inside_data() {
                return [{ tag: "usual font", scale: 1 }, { tag: "large font", scale: 1.6 }]
            }

            function test_small_window_keeps_everything_inside(data) {
                const usual = app.textFont, usualUnit = app.unit
                app.textFont = Qt.font({ family: usual.family, pointSize: usual.pointSize * data.scale })
                if (data.scale > 1)
                    verify(app.unit > usualUnit * 1.2, "the window's sizes follow the font: " + app.unit)
                const unit = app.unit
                for (const size of [[920, 410], [unit * 22, unit * 20], [unit * 34, unit * 28]]) {
                    for (const setup of [modes.live, modes.liveNoInstaller, modes.first, modes.noZone, modes.reopened]) {
                        reset(setup, 1)
                        app.width = size[0]
                        app.height = size[1]
                        for (const id of app.pages) {
                            app.go(id)
                            settle()
                            const win = root(), where = id + " at " + size + ": "
                            for (const b of allButtons().concat([button("dots"), button("note")])) {
                                const p = b.mapToItem(win, 0, 0)
                                verify(p.x >= 0 && p.y >= 0 && p.x + b.width <= win.width && p.y + b.height <= win.height,
                                       where + (b.text || b.objectName) + " at " + p.x + "," + p.y + " size " + b.width + "x" + b.height)
                            }
                            // The words don't run under the buttons: they fit, or they scroll.
                            const block = button("pageContent"), scroll = block.parent
                            verify(block.y >= 0 && block.y + block.height <= scroll.height, where + "the words fit what scrolls")
                            verify(block.width <= win.width, where + "and the width")
                        }
                    }
                }
                reset(modes.live, 1)
                app.width = unit * 34
                app.height = unit * 28
                settle()
                const flick = button("pageContent").parent.parent.parent
                verify(button("picture").visible, "the picture shows at the usual size")
                verify(button("pageContent").parent.height <= flick.height + 1, "and nothing needs scrolling")
                app.height = unit * 20
                settle()
                verify(!button("picture").visible, "it gives way to the words in a low window")
                // Too low even for the words: they scroll, all of them, and the buttons stay.
                app.go("network")
                app.width = unit * 22
                app.height = unit * 13
                settle()
                const block = button("pageContent")
                verify(block.height > flick.height, "this window is too low for the words")
                verify(block.y >= 0 && block.y + block.height <= block.parent.height, "all of them can be scrolled to")
                const main = button("pageButton0"), at = main.mapToItem(root(), 0, 0)
                verify(at.y >= 0 && at.y + main.height <= root().height, "the main button still shows")
                app.textFont = usual
            }

            // A page that was scrolled doesn't leave the next one scrolled: its heading has the
            // focus and must be in view.
            function test_every_page_starts_at_the_top() {
                const usual = app.textFont
                app.textFont = Qt.font({ family: usual.family, pointSize: usual.pointSize * 1.6 })
                reset(modes.reopened, 1)
                app.width = app.unit * 22
                app.height = app.unit * 11
                settle()
                const flick = button("pageContent").parent.parent.parent
                const turns = [() => app.next(), () => app.next(), () => app.back(), () => app.back()]
                for (const turn of turns) {
                    const room = flick.contentHeight - flick.height
                    verify(room > 20, app.currentId + " has to scroll here: " + room)
                    flick.contentY = room
                    settle()
                    verify(flick.contentY > 20)
                    turn()
                    settle()
                    compare(flick.contentY, 0, app.currentId + " starts at its top")
                    verify(app.heading.activeFocus)
                    verify(app.heading.mapToItem(flick, 0, 0).y >= 0, app.currentId + ": the heading shows")
                }
                app.textFont = usual
            }

            // Longer labels (translations): the buttons stay in the window and the words end in
            // an ellipsis; a screen reader still gets them all.
            function test_long_labels_stay_inside() {
                const label = "Seventy characters of label, as a translation into German might need.."
                compare(label.length, 70)
                reset(modes.live, 1)
                for (const width of [app.unit * 22, app.unit * 34]) {
                    for (const name of ["pageButton0", "pageButton1"]) {
                        app.width = width
                        app.height = app.unit * 28
                        app.go("network")
                        app.go("live")
                        settle()
                        const other = button(name === "pageButton0" ? "pageButton1" : "pageButton0"), b = button(name)
                        b.text = label
                        settle()
                        const x = b.mapToItem(root(), 0, 0).x, where = name + " at " + width + ": "
                        verify(x > 4 && x + b.width < root().width - 4, where + "inside, its focus ring too: " + x + " + " + b.width)
                        verify(Math.abs(x + b.width / 2 - root().width / 2) <= 1, where + "centered")
                        compare(other.width, b.width, where + "both as wide")
                        verify(b.contentItem.width <= b.width, where + "the label is inside the button")
                        compare(b.contentItem.truncated, b.contentItem.implicitWidth > b.contentItem.width + 1, where + "cut only if it must be")
                        if (width === app.unit * 22)
                            verify(b.contentItem.truncated, where + "too long for this window")
                        compare(b.Accessible.name, label)
                    }
                }
            }

            function test_installer_page() {
                reset(modes.live, 4)
                compare(app.page.title, "Welcome to Vesper")
                compare(button("pageButton0").text, "Install Vesper")
                compare(button("pageButton1").text, "Try it first")
                verify(spoken().indexOf("lost when you shut down") >= 0, "said before anyone starts")
                mouseClick(button("pageButton0"))
                compare(ran.count, 1)
                compare(ran.signalArguments[0][0], "kioclient exec /usr/share/applications/calamares-install-debian.desktop")
                compare(app.currentId, "live", "Install doesn't leave the page")
                mouseClick(button("pageButton1"))
                compare(app.currentId, "network")
                compare(ran.count, 1, "Try it first runs no command")
            }

            function test_live_page_names_the_screen_reader_keys() {
                for (const mode of [modes.live, modes.liveNoInstaller]) {
                    reset(mode, 4)
                    verify(app.page.note.indexOf("Screen reader: Meta+Alt+S") >= 0, mode)
                    // Read out with the heading, which has the focus at login.
                    verify(app.heading.Accessible.description.indexOf("Meta+Alt+S") >= 0, mode)
                }
            }

            function test_no_installer_launcher() {
                reset(modes.liveNoInstaller, 4)
                compare(button("pageButton0").text, "Try it")
                verify(button("pageButton1") === null || !button("pageButton1").visible)
                verify(spoken().indexOf("installer wasn't found") >= 0)
                verify(spoken().indexOf("lost when you shut down") >= 0)
                for (const b of allButtons())
                    verify(b.text !== "Install Vesper")
            }

            function test_network_page_and_commands() {
                reset(modes.live, 4)
                app.go("network")
                settle()
                compare(app.page.lines[0], "You can install Vesper and use its apps without internet. Discover, updates and the web need it.")
                compare(app.page.lines[1], "This computer is connected to a network.")
                compare(button("pageButton0").text, "Start using Vesper")
                mouseClick(button("pageButton1"))
                compare(ran.signalArguments[0][0], "kcmshell6 kcm_networkmanagement")
                PlasmaNM.FakeState.connectivity = 1
                verify(app.page.lines[1].indexOf("isn't connected") >= 0)
                verify(app.page.lines[1].indexOf("online") < 0, "never says online")
                for (const state of [2, 3]) {
                    PlasmaNM.FakeState.connectivity = state
                    verify(app.page.lines[1].indexOf("is on a network, but it may not reach the internet") >= 0, "state " + state)
                }
                PlasmaNM.FakeState.connectivity = 0
                compare(app.page.lines.length, 1, "unknown: no claim either way")
                reset(modes.reopened, 4)
                app.go("network")
                verify(spoken().indexOf("install Vesper") < 0, "nothing to install at a first login")
                compare(button("pageButton0").text, "Continue")
            }

            function test_time_zone_nobody_picked() {
                reset(modes.noZone, 4)
                verify(app.zoneUnset)
                verify(spoken().indexOf("The clock shows UTC") >= 0)
                compare(button("pageButton0").text, "Show me around")
                compare(button("pageButton1").text, "Set the time zone")
                mouseClick(button("pageButton1"))
                compare(ran.signalArguments[0][0], "kcmshell6 kcm_clock")
                // Back from the settings page, with nothing picked and then with a zone.
                app.activeChanged()
                wait(500)
                verify(app.zoneUnset, "still nobody picked one")
                app.run("rm \"$WELCOME_TEST_DIR/localtime\"")
                wait(200)
                app.activeChanged()
                wait(500)
                verify(app.zoneUnset, "a failed look says nothing")
                setZone("Europe/Berlin")
                app.activeChanged()
                tryCompare(app, "zoneUnset", false, 5000, "somebody picked one")
                verify(spoken().indexOf("UTC") < 0)
                compare(button("pageButton1").text, "Set the time zone", "no other button under the pointer")
                tryVerify(() => app.activeFocusItem === app.heading, 1000, "the page has changed, so it is read again")
                // On another page nothing changes, so the focus stays where it is.
                setZone("Atlantic/St_Helena")
                app.zoneSet = false
                app.go("tour")
                settle()
                button("pageButton1").forceActiveFocus()
                setZone("Europe/Berlin")
                app.activeChanged()
                tryCompare(app, "zoneUnset", false, 5000)
                wait(100)
                compare(app.activeFocusItem.objectName, "pageButton1")
                reset(modes.first, 4)
                verify(!app.zoneUnset)
                compare(button("pageButton1").text, "Not now")
            }

            // The Look page's own content, with vesper-appearance's word on what is set. The
            // stand-in (tests/shell/welcome_qml_test.sh) takes a moment for each change.
            property var look: null
            SignalSpy {
                id: asked
                signalName: "asked"
            }
            function settled() { return look !== null && !look.busy && look.wantedMode === "" && look.wantedAccent === "" }
            function openLook(mode, accent) {
                reset(modes.reopened, 4)
                app.go("look")
                look = button("choices").item
                asked.target = look
                tryVerify(() => settled() && look.mode !== "", 5000, "it says what is set")
                look.choose("mode", mode)
                look.choose("accent", accent)
                tryVerify(() => settled(), 5000)
                compare(look.mode + " " + look.accent, mode + " " + accent)
                settle()
                asked.clear()
            }
            function changes() { return asked.signalArguments.map(a => a[0]) }
            function picked(group) {
                return findAll(button(group), item => item.hasOwnProperty("picked") && item.picked, []).map(item => item.text)
            }

            function test_look_shows_what_there_is_and_what_is_set() {
                openLook("light", "rose")
                const swatches = findAll(button("accents"), item => item.hasOwnProperty("picked"), [])
                // Ours in our order, then one it doesn't know; a line that is no name is left out.
                compare(swatches.map(item => item.text), ["Neutral", "Sage", "Amber", "Rose", "Blue", "Teal"])
                compare(picked("modes"), ["Light"])
                compare(picked("accents"), ["Rose"])
                compare(button("accentName").text, "Rose")
                for (const item of swatches.concat(findAll(button("modes"), i => i.hasOwnProperty("picked"), []))) {
                    compare(item.Accessible.role, Accessible.RadioButton)
                    compare(item.Accessible.name, item.text)
                    compare(item.Accessible.checked, item.picked, item.text)
                    // Not by color alone.
                    compare(find(item, "mark-" + item.modelData).visible, item.picked, item.text + ": the check mark")
                }
            }

            function test_look_changes_what_is_clicked() {
                openLook("light", "neutral")
                mouseClick(button("mode-dark"))
                compare(picked("modes"), ["Dark"], "a choice shows at once")
                compare(look.mode, "light", "though it isn't set yet")
                tryVerify(() => settled(), 5000)
                compare(look.mode, "dark")
                mouseClick(button("accent-sage"))
                tryVerify(() => settled(), 5000)
                compare(look.accent, "sage")
                compare(changes(), ["--mode dark", "--accent sage"], "each asks only for what changes")
                mouseClick(button("mode-dark"))
                mouseClick(button("accent-sage"))
                compare(asked.count, 2, "what is set already isn't asked for")
                compare(look.failed, false)
            }

            function test_look_takes_the_last_of_several_wishes() {
                openLook("light", "neutral")
                mouseClick(button("accent-rose"))
                mouseClick(button("accent-amber"))
                mouseClick(button("mode-dark"))
                mouseClick(button("accent-blue"))
                compare(picked("accents"), ["Blue"])
                app.go("tour") // It goes on when the page is left.
                tryVerify(() => settled(), 5000)
                compare(look.mode + " " + look.accent, "dark blue")
                compare(changes(), ["--accent rose", "--mode dark --accent blue"])
            }

            function test_look_with_the_keyboard() {
                openLook("light", "neutral")
                const at = () => app.activeFocusItem.objectName
                tryVerify(() => app.heading.activeFocus)
                keyClick(Qt.Key_Tab)
                compare(at(), "mode-light", "Tab goes to what is picked")
                keyClick(Qt.Key_Right)
                compare(at(), "mode-dark")
                compare(picked("modes"), ["Dark"])
                keyClick(Qt.Key_Down)
                compare(at(), "mode-light", "after the last comes the first")
                keyClick(Qt.Key_Tab)
                compare(at(), "accent-neutral", "one stop for each group")
                keyClick(Qt.Key_Left)
                compare(at(), "accent-teal")
                keyClick(Qt.Key_Up)
                compare(at(), "accent-blue")
                keyClick(Qt.Key_Tab)
                compare(at(), "pageButton0")
                keyClick(Qt.Key_Backtab)
                compare(at(), "accent-blue")
                button("accent-sage").forceActiveFocus()
                keyClick(Qt.Key_Return)
                compare(picked("accents"), ["Sage"], "Enter picks too")
                button("accent-amber").forceActiveFocus()
                keyClick(Qt.Key_Space)
                compare(picked("accents"), ["Amber"], "and Space")
                tryVerify(() => settled(), 5000)
                compare(look.mode + " " + look.accent, "light amber")
                compare(app.currentId, "look", "the arrows don't leave the page")
            }

            // In a low window the keyboard brings what it is on into view.
            function test_look_scrolls_to_the_focus() {
                openLook("light", "neutral")
                app.width = app.unit * 22
                app.height = app.unit * 13
                settle()
                const flick = button("pageContent").parent.parent.parent
                const inView = item => {
                    const y = item.mapToItem(flick, 0, 0).y
                    return y >= 0 && y + item.height <= flick.height
                }
                verify(!inView(button("accent-neutral")), "this window is too low for the swatches")
                keyClick(Qt.Key_Tab)
                keyClick(Qt.Key_Tab)
                verify(inView(button("accent-neutral")), "scrolled to the swatches")
                keyClick(Qt.Key_Backtab)
                verify(button("mode-light").mapToItem(flick, 0, 0).y >= 0, "and back to the cards")
            }

            function test_look_says_when_a_change_fails_data() {
                return [{ tag: "with an error", how: "exit 1", is: "Neutral" },
                        { tag: "without saying so", how: "exit 0", is: "Neutral" },
                        { tag: "after it was half done", how: "echo $mode $accent >$state; exit 1", is: "Sage" }]
            }
            function test_look_says_when_a_change_fails(data) {
                openLook("light", "neutral")
                app.run("{ echo '" + data.how + "' >\"$WELCOME_TEST_DIR/look.broken\"; }")
                wait(500)
                mouseClick(button("accent-sage"))
                compare(picked("accents"), ["Sage"])
                tryVerify(() => settled(), 5000)
                verify(look.failed)
                compare(picked("accents"), [data.is], "it shows what is set")
                verify(button("accentName").text.indexOf("didn't work") >= 0)
                compare(asked.count, 1, "and doesn't try for ever")
                app.run("rm \"$WELCOME_TEST_DIR/look.broken\"")
                wait(500)
                mouseClick(button("accent-rose"))
                compare(button("accentName").text, "Rose")
                tryVerify(() => settled(), 5000)
                compare(look.accent, "rose")
            }

            // One change fails while another waits, and that one works: the first isn't forgotten.
            function test_look_remembers_a_failure() {
                openLook("light", "neutral")
                app.run("{ echo 'case $accent in *rose) exit 1 ;; esac' >\"$WELCOME_TEST_DIR/look.broken\"; }")
                wait(500)
                mouseClick(button("accent-rose"))
                mouseClick(button("mode-dark"))
                tryVerify(() => settled(), 5000)
                compare(look.mode + " " + look.accent, "dark neutral")
                verify(look.failed)
                // One that a newer wish has replaced doesn't matter.
                mouseClick(button("accent-rose"))
                mouseClick(button("accent-sage"))
                tryVerify(() => settled(), 5000)
                compare(look.accent, "sage")
                verify(!look.failed)
                app.run("rm \"$WELCOME_TEST_DIR/look.broken\"")
                wait(300)
            }

            function test_look_waits_only_so_long() {
                openLook("light", "neutral")
                app.run("{ echo 'sleep 20' >\"$WELCOME_TEST_DIR/look.broken\"; }")
                wait(500)
                look.patience = 1
                mouseClick(button("accent-rose"))
                tryVerify(() => settled(), 4000)
                verify(look.failed)
                look.patience = 30
                app.run("rm \"$WELCOME_TEST_DIR/look.broken\"")
                wait(300)
            }

            // Closed with a change running and more wishes waiting: all of them come true.
            function test_look_finishes_when_welcome_closes() {
                openLook("light", "neutral")
                let quits = 0
                app.quit = () => quits++
                mouseClick(button("accent-rose"))
                mouseClick(button("accent-amber"))
                mouseClick(button("mode-dark"))
                app.close()
                verify(!app.visible, "the window goes at once")
                compare(quits, 0, "the program doesn't")
                tryVerify(() => quits === 1, 5000)
                compare(look.mode + " " + look.accent, "dark amber")
                app.leaving = false
                app.visible = true
                settle()
                // With nothing left to do it closes as usual.
                app.close()
                verify(!app.visible && !app.leaving)
                app.visible = true
            }

            // After a minute the program ends anyway: Qt.quit() closes the window once more, and
            // that has to be accepted, though a choice is still pending.
            function test_look_ends_at_the_limit() {
                openLook("light", "neutral")
                app.quit = () => {}
                const answers = []
                const listen = event => answers.push(event.accepted)
                app.closing.connect(listen)
                mouseClick(button("accent-rose"))
                app.close()
                verify(look.pending && app.leaving)
                app.close()
                app.closing.disconnect(listen)
                compare(answers.join(), "false,true")
                tryVerify(() => !look.pending, 5000)
                app.leaving = false
                app.visible = true
                settle()
            }

            // The check mark can be seen on each color, in light and dark.
            function test_look_check_mark_shows() {
                openLook("light", "neutral")
                const light = c => {
                    const part = v => v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4)
                    return 0.2126 * part(c.r) + 0.7152 * part(c.g) + 0.0722 * part(c.b)
                }
                for (const background of ["#fafafb", "#1c1d21"]) {
                    app.base = background
                    settle()
                    for (const name of ["neutral", "sage", "amber", "rose", "blue"]) {
                        const on = light(look.colors.accents[name]), ink = light(find(button("accent-" + name), "mark-" + name).ink)
                        const contrast = (Math.max(on, ink) + 0.05) / (Math.min(on, ink) + 0.05)
                        verify(contrast >= 4.5, name + " on " + background + ": " + contrast)
                    }
                }
            }

            // Asked again, with the same answer, the keyboard focus stays where it is.
            function test_look_keeps_the_focus() {
                openLook("light", "rose")
                button("accent-rose").forceActiveFocus()
                look.refresh()
                verify(look.busy)
                tryVerify(() => settled(), 5000)
                compare(app.activeFocusItem.objectName, "accent-rose")
            }

            // Qt gives a screen reader that is turned on later the button's own state.
            function test_look_tells_a_late_screen_reader() {
                openLook("dark", "sage")
                for (const item of findAll(button("modes"), i => i.hasOwnProperty("picked"), [])
                     .concat(findAll(button("accents"), i => i.hasOwnProperty("picked"), []))) {
                    verify(item.checkable, item.text)
                    compare(item.checked, item.picked, item.text)
                }
                mouseClick(button("accent-sage"))
                verify(button("accent-sage").checked, "a second click takes nothing away")
            }

            // The message wraps in the smallest window, and pushes nothing out of it.
            function test_look_failure_fits() {
                openLook("light", "neutral")
                app.width = app.unit * 22
                app.height = app.unit * 20
                settle()
                const wide = button("choices").width
                look.failed = true
                settle()
                compare(button("choices").width, wide)
                verify(button("accentName").width <= wide)
                verify(button("accentName").lineCount > 1)
                const at = app.heading.mapToItem(root(), 0, 0).x
                verify(at >= 0 && at + app.heading.width <= root().width, "the heading is inside")
                look.failed = false
            }

            function test_look_without_an_answer() {
                openLook("light", "neutral")
                look.answered("sh: vesper-appearance: not found")
                compare(look.accents.length, 0)
                verify(!button("accents").visible)
                compare(picked("modes"), [])
                verify(!button("accentName").visible)
                look.failed = true
                verify(button("accentName").visible, "a failure is said here too")
                look.failed = false
                button("mode-dark").forceActiveFocus()
                app.focusHeading()
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "mode-light", "Tab still gets there")
                look.refresh()
                tryCompare(look, "mode", "light", 5000)
            }

            // The page about apps, with a stand-in for welcome-libreoffice: what it says is in a
            // file, and "install" makes that what is in another one.
            property Item office: null
            function officeSays(now, after) {
                app.run("{ echo '" + now + "' >\"$WELCOME_TEST_DIR/office.now\"; echo '" + (after || now) + "' >\"$WELCOME_TEST_DIR/office.after\"; }")
                wait(300)
            }
            function openApps(now, after, args) {
                app.officeHelper = "\"$WELCOME_TEST_DIR/office\""
                officeSays(now, after)
                reset(args || modes.reopened, 4)
                app.height = app.unit * 28
                app.go("apps")
                office = button("office").item
                tryCompare(office, "asking", "", 5000)
                office.refresh()
                tryCompare(office, "asking", "", 5000)
                settle()
            }

            function test_apps_page_words() {
                openApps("available")
                compare(app.page.title, "Apps and updates")
                verify(spoken().indexOf("Vesper's own parts don't update this way yet") > 0)
                mouseClick(button("pageButton1"))
                compare(ran.signalArguments[0][0], "plasma-discover")
                // Once Vesper's packages have a software source.
                openApps("available", "", modes.reopened.concat("--vesper-updates"))
                verify(spoken().indexOf("don't update") < 0)
                verify(spoken().indexOf("Vesper's own updates") > 0)
            }

            function test_office_installs() {
                openApps("available", "installing 12")
                const install = button("officeButton"), status = button("officeStatus"), bar = button("officeProgress")
                verify(office.opacity === 1 && install.visible && !bar.visible)
                verify(install.text.indexOf("Flathub") > 0, "it says what it contacts")
                verify(status.text.indexOf("1 GB") > 0, "and how much that is")
                mouseClick(install)
                compare(office.stage, "installing", "shown at once")
                verify(!install.visible && bar.visible)
                tryCompare(office, "percent", 12, 5000)
                compare(bar.Accessible.role, Accessible.ProgressBar)
                compare(bar.Accessible.name, "LibreOffice, 12 percent")
                const earlier = bar.children[0].width
                officeSays("installing 63")
                tryCompare(office, "percent", 63, 5000, "it asks again by itself")
                verify(bar.children[0].width > earlier * 3)
                office.answered("installing 0")
                compare(office.percent, 63, "never back")
                // On another page nobody asks; back here, it is up to date.
                app.go("tour")
                officeSays("installed")
                wait(1500)
                compare(office.stage, "installing")
                app.go("apps")
                tryCompare(office, "stage", "installed", 5000)
                verify(!install.visible && !bar.visible)
                verify(status.text.indexOf("launcher") > 0)
            }

            function test_office_says_what_went_wrong_data() {
                return [{ tag: "offline", word: "Flathub couldn't be reached" }, { tag: "space", word: "room on the disk" },
                        { tag: "refused", word: "administrator" }, { tag: "other", word: "Discover" }]
            }
            function test_office_says_what_went_wrong(data) {
                openApps("available", "failed " + data.tag)
                mouseClick(button("officeButton"))
                tryCompare(office, "stage", "failed", 5000)
                const status = button("officeStatus")
                verify(status.text.indexOf(data.word) >= 0, status.text)
                compare(status.Accessible.role, Accessible.AlertMessage)
                verify(button("officeButton").visible, "and it can be tried again")
                officeSays("failed " + data.tag, "installing 5")
                mouseClick(button("officeButton"))
                tryCompare(office, "percent", 5, 5000)
                compare(status.Accessible.role, Accessible.StaticText)
            }

            function test_office_with_the_keyboard() {
                openApps("available", "installing 7")
                app.height = app.unit * 20
                app.focusHeading()
                settle()
                const flick = office.parent.parent.parent.parent.parent
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "officeButton")
                const top = office.mapToItem(flick, 0, 0).y
                verify(top >= 0 && top + office.height <= flick.height, "scrolled to the card")
                keyClick(Qt.Key_Return)
                compare(app.activeFocusItem.objectName, "officeStatus", "the focus isn't lost with the button")
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "pageButton0")
            }

            // Closed right after the click: the program stays until the installation has started.
            function test_office_starts_when_welcome_closes() {
                openApps("available", "installing 4")
                let quits = 0
                app.quit = () => quits++
                mouseClick(button("officeButton"))
                app.close()
                verify(!app.visible, "the window goes at once")
                compare(quits, 0, "the program doesn't")
                tryVerify(() => quits === 1, 5000)
                compare(office.percent, 4, "it had started by then")
                app.leaving = false
                app.visible = true
                settle()
                // From then on it goes on by itself.
                app.close()
                verify(!app.visible && !app.leaving)
                app.visible = true
            }

            function test_office_without_flathub() {
                openApps("unavailable")
                compare(office.opacity, 0)
                verify(!office.enabled && office.Accessible.ignored)
                verify(!button("officeStatus").visible, "a screen reader doesn't find its words")
                app.focusHeading()
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "pageButton0", "Tab passes it by")
                office.answered("sh: welcome-libreoffice: not found")
                compare(office.opacity, 0)
            }

            // An answer from before the click must not bring the button back.
            function test_office_takes_no_late_answer() {
                openApps("available", "installing 3")
                office.refresh()
                office.install()
                for (let i = 0; i < 20; i++) {
                    verify(office.stage === "installing")
                    wait(50)
                }
                compare(office.percent, 3)
            }

            // The page about AI, with a stand-in for vesper-ai that says what these two files have.
            property Item ai: null
            readonly property var someTiers: ({ recommended: "standard", disk: "encrypted", uses: ["find files by what they mean"], tiers: [
                { tier: "basic", fits: "yes", why: "on the processor", size: 1919986432, download: 1919986432, room: true, newest: false },
                { tier: "standard", fits: "yes", why: "on the graphics chip", size: 3380088480, download: 3380088480, room: true, newest: false },
                { tier: "performance", fits: "unknown", why: "the NVIDIA card's memory is checked after you choose", size: 6319673056, download: 6319673056, room: false, newest: false },
                { tier: "plus", fits: "no", why: "needs 32 GB of memory", size: 22773679584, download: 22773679584, room: true, newest: false }] })
            function aiState(changes) {
                return Object.assign({ choice: "", ready: "", kept: 0, step: "", done: 0, total: 0, tier: "", why: "" }, changes)
            }
            function put(name, what) {
                const text = (typeof what === "string" ? what : JSON.stringify(what)).replace(/'/g, "'\\''")
                app.run("{ printf '%s\\n' '" + text + "' >\"$WELCOME_TEST_DIR/" + name + "\"; }")
                wait(150)
            }
            function openAi(tiers, state, after) {
                put("ai.tiers", tiers)
                put("ai.state", typeof state === "string" ? state : aiState(state))
                put("ai.after", aiState(after))
                app.aiHelper = "\"$WELCOME_TEST_DIR/ai\""
                app.aiReached = false
                reset(modes.reopened.concat("--ai"), 4)
                app.height = app.unit * 28
                app.go("ai")
                ai = button("aiCards").item
                tryVerify(() => ai.known, 5000)
                settle()
            }
            function words(tier) { return button("words-ai-" + tier).text }

            function test_ai_page_is_only_there_when_something_uses_it() {
                reset(modes.reopened, 4)
                verify(!pageIds().includes("ai"))
                reset(modes.reopened.concat("--ai"), 4)
                compare(pageIds(), ["welcome", "network", "look", "ai", "apps", "tour"])
                reset(modes.live.concat("--ai"), 4)
                compare(pageIds(), ["live", "network"])
            }

            function test_ai_asks_nothing_before_its_page() {
                app.aiReached = false
                app.aiHelper = "\"$WELCOME_TEST_DIR/ai\""
                reset(modes.reopened.concat("--ai"), 4)
                for (const id of app.pages.filter(id => id !== "ai")) {
                    app.go(id)
                    compare(button("aiCards").item, null, id)
                }
            }

            function test_ai_nothing_is_picked_in_advance() {
                openAi(someTiers, {})
                for (const tier of ["off", "basic", "standard", "performance"]) {
                    const card = button("ai-" + tier)
                    verify(card.visible && !card.picked && !card.Accessible.checked, tier)
                    compare(card.Accessible.role, Accessible.RadioButton)
                }
                compare(button("ai-plus"), null, "what this computer can't run isn't offered")
                compare(button("ai-off").width, button("ai-basic").width, "Off is as large as the others")
                verify(Math.abs(button("ai-off").height - button("ai-basic").height) < 2)
                compare(button("pageButton0").text, "Continue")
                verify(spoken().indexOf("Nothing you write or ask leaves it") > 0)
                verify(spoken().indexOf("It helps to find files by what they mean.") > 0)
                verify(spoken().indexOf("Hugging Face") > 0)
                verify(button("ai-standard").Accessible.description.startsWith("Recommended"))
                verify(button("ai-basic").Accessible.description.indexOf("Recommended") < 0)
                verify(button("ai-basic").Accessible.description.indexOf("Download: 1.9 GB") > 0)
                verify(spoken().indexOf("encrypted") < 0, "nothing to say about an encrypted disk")
                // Going on without one chooses nothing.
                mouseClick(button("pageButton0"))
                compare(app.currentId, "apps")
                compare(ai.asking, "")
                compare(ai.now.choice, "")
            }

            function test_ai_choose_a_tier() {
                openAi(someTiers, {}, { choice: "basic", step: "downloading", done: 30, total: 200, tier: "basic" })
                mouseClick(button("ai-standard"))
                mouseClick(button("ai-basic"))
                verify(button("ai-basic").picked && !button("ai-standard").picked)
                verify(button("mark-ai-basic").border.width === 0 && button("mark-ai-standard").border.width === 1)
                compare(ai.asking, "", "a click only marks it")
                compare(button("pageButton0").text, "Download and continue")
                settle()
                mouseClick(button("pageButton0"))
                compare(app.currentId, "apps")
                verify(ai.asking.indexOf(" choose basic; ") > 0)
                verify(ai.pending)
                tryVerify(() => !ai.pending, 5000)
                app.go("ai")
                verify(button("ai-basic").picked, "and is shown when the page comes back")
                compare(button("pageButton0").text, "Continue")
                compare(words("basic"), "Downloading, 15%. It goes on when you close Welcome.")
                put("ai.state", aiState({ choice: "basic", step: "downloading", done: 199, total: 200, tier: "basic" }))
                tryVerify(() => words("basic").startsWith("Downloading, 99%"), 5000, "it asks again by itself")
                put("ai.state", aiState({ choice: "basic", ready: "basic" }))
                tryVerify(() => words("basic") === "It is on.", 5000)
                wait(1500)
                compare(ai.asking, "", "and then no more")
            }

            function test_ai_off() {
                openAi(someTiers, { choice: "basic", ready: "basic" }, { choice: "off", ready: "basic" })
                verify(button("ai-basic").picked)
                mouseClick(button("ai-off"))
                compare(button("pageButton0").text, "Continue without AI")
                settle()
                mouseClick(button("pageButton0"))
                verify(ai.asking.indexOf(" choose off; ") > 0)
                tryVerify(() => !ai.pending, 5000)
                app.go("ai")
                verify(button("ai-off").picked && !button("ai-basic").picked)
                compare(words("basic"), "The smallest and quickest.")
            }

            // Its models are here: nothing to download, whatever the disk has room for.
            function test_ai_that_is_here() {
                const some = JSON.parse(JSON.stringify(someTiers))
                Object.assign(some.tiers[0], { download: 0, newest: true })
                some.tiers[1].download = 2740000000
                openAi(some, { choice: "off", ready: "basic" }, { choice: "basic", ready: "basic" })
                verify(button("ai-basic").Accessible.description.indexOf("Download") < 0)
                verify(button("ai-standard").Accessible.description.indexOf("Download: 2.7 GB") > 0, "only what is still to come")
                mouseClick(button("ai-basic"))
                compare(button("pageButton0").text, "Switch on and continue")
                // In use, and a newer one that there is no room for.
                Object.assign(some.tiers[0], { download: 1900000000, newest: false, room: false })
                openAi(some, { choice: "basic", ready: "basic" })
                compare(words("basic"), "It is on.")
                verify(button("ai-basic").enabled && button("ai-basic").activeFocusOnTab)
            }

            // What it says about the chosen one stays when somebody clicks it, or another and back.
            function test_ai_clicks_on_the_chosen_one() {
                openAi(someTiers, { choice: "basic", step: "downloading", done: 30, total: 200, tier: "basic" })
                mouseClick(button("ai-basic"))
                verify(words("basic").startsWith("Downloading, 15%"))
                mouseClick(button("ai-standard"))
                verify(words("basic").startsWith("Downloading, 15%"))
                compare(button("pageButton0").text, "Download and continue")
                mouseClick(button("ai-basic"))
                compare(ai.picked, "")
                put("ai.state", aiState({ choice: "basic", step: "failed", tier: "basic" }))
                tryVerify(() => words("basic").indexOf("didn't work") > 0, 5000)
                compare(button("pageButton0").text, "Continue", "it doesn't change by itself")
            }

            function test_ai_keyboard_when_the_chosen_one_is_gone_data() {
                return [{ tag: "no room", tier: { room: false }, first: "ai-basic" },
                        { tag: "it doesn't run here", tier: { fits: "no" }, first: "ai-off" }]
            }
            function test_ai_keyboard_when_the_chosen_one_is_gone(data) {
                const some = JSON.parse(JSON.stringify(someTiers))
                Object.assign(some.tiers[0], data.tier)
                openAi(some, { choice: "basic", step: "space", tier: "basic" })
                app.focusHeading()
                settle()
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, data.first)
                keyClick(Qt.Key_Backtab)
                verify(!app.activeFocusItem.objectName.startsWith("ai-"), "one stop for Tab")
            }

            // The end of a download changes what the cards say; the one with the keyboard stays.
            function test_ai_new_numbers_keep_the_keyboard() {
                openAi(someTiers, { choice: "basic", step: "downloading", done: 30, total: 200, tier: "basic" })
                app.focusHeading()
                keyClick(Qt.Key_Tab)
                const card = button("ai-basic")
                verify(card.activeFocus)
                const some = JSON.parse(JSON.stringify(someTiers))
                Object.assign(some.tiers[0], { download: 0, newest: true })
                put("ai.tiers", some)
                put("ai.state", aiState({ choice: "basic", ready: "basic" }))
                tryVerify(() => ai.tiers[0].download === 0 && words("basic") === "It is on.", 5000)
                verify(card.activeFocus && app.activeFocusItem === card)
                verify(card.Accessible.description.indexOf("Download") < 0)
            }

            // Settings has the same choice.
            function test_ai_changed_elsewhere() {
                openAi(someTiers, { choice: "basic", ready: "basic" })
                put("ai.state", aiState({ choice: "off", ready: "basic" }))
                const fewer = JSON.parse(JSON.stringify(someTiers))
                fewer.tiers[0].download = 0
                put("ai.tiers", fewer)
                app.go("look")
                app.go("ai")
                tryVerify(() => button("ai-off").picked && ai.offer.tiers[0].download === 0, 5000)
                put("ai.state", aiState({ choice: "basic", ready: "basic" }))
                ai.inFrontChanged() // As when the window is active again.
                tryVerify(() => ai.now.choice === "basic", 5000)
            }

            function test_ai_what_is_wrong_data() {
                return [
                    { tag: "offline", state: { choice: "basic", step: "offline", tier: "basic" }, word: "goes on by itself" },
                    { tag: "waiting", state: { choice: "basic", step: "waiting", tier: "basic" }, word: "goes on by itself" },
                    { tag: "checking", state: { choice: "basic", step: "checking", tier: "basic" }, word: "Getting ready", fine: true },
                    { tag: "space", state: { choice: "basic", step: "space", tier: "basic" }, word: "enough room" },
                    { tag: "failed", state: { choice: "basic", step: "failed", tier: "basic" }, word: "didn't work" },
                    { tag: "unfit", state: { choice: "", step: "unfit", tier: "basic", why: "needs more" }, word: "can't run it after all: needs more." }
                ]
            }
            function test_ai_what_is_wrong(data) {
                openAi(someTiers, data.state)
                verify(words("basic").indexOf(data.word) >= 0, words("basic"))
                compare(words("standard"), "Better answers.")
                compare(button("pageButton0").text, "Continue")
                // The same again tries again, if there is anything to try.
                mouseClick(button("ai-basic"))
                compare(button("pageButton0").text, data.tag === "checking" || data.tag === "waiting" ? "Continue" : "Download and continue")
                if (data.tag !== "offline")
                    return
                // The connection is back before the button is pressed: nothing to do any more.
                put("ai.state", aiState({ choice: "basic", step: "downloading", done: 1, total: 10, tier: "basic" }))
                tryVerify(() => words("basic").startsWith("Downloading"), 5000)
                compare(button("pageButton0").text, "Continue")
            }

            function test_ai_off_did_not_work() {
                openAi(someTiers, { choice: "off", step: "failed", tier: "off" })
                verify(button("aiSentence").text.indexOf("couldn't be switched off") > 0)
                mouseClick(button("ai-off"))
                compare(button("pageButton0").text, "Continue without AI")
            }

            function test_ai_state_that_cannot_be_read() {
                openAi(someTiers, "sh: something went wrong")
                verify(button("ai-off").visible && !button("ai-off").picked)
                compare(button("pageButton0").text, "Continue")
            }

            function test_ai_no_room() {
                openAi(someTiers, {})
                const card = button("ai-performance")
                verify(!card.enabled)
                compare(words("performance"), "There isn't enough room on the disk for it.")
                mouseClick(card)
                compare(ai.picked, "")
                const roomy = JSON.parse(JSON.stringify(someTiers))
                roomy.tiers[2].room = true
                openAi(roomy, {})
                compare(words("performance"), "On your graphics card, if it has enough memory.")
            }

            function test_ai_what_an_open_disk_means() {
                for (const [disk, word] of [["unencrypted", "isn't encrypted"], ["partly", "isn't all encrypted"]]) {
                    openAi(Object.assign({}, someTiers, { disk: disk }), {})
                    const note = button("note"), at = note.mapToItem(root(), 0, 0).y
                    verify(note.text.indexOf(word) > 0 && note.text.indexOf("Hugging Face") > 0, note.text)
                    verify(at > 0 && at + note.height <= app.height, "in view without scrolling")
                }
                openAi(Object.assign({}, someTiers, { disk: "unknown" }), {})
                verify(spoken().indexOf("encrypted") < 0, "nothing is claimed")
                compare(button("aiSentence").text, " ")
                verify(button("aiSentence").Accessible.ignored)
            }

            function test_ai_nothing_to_choose() {
                const weak = JSON.parse(JSON.stringify(someTiers))
                for (const tier of weak.tiers) {
                    tier.fits = "no"
                    tier.why = "the processor lacks AVX2"
                }
                openAi(weak, {})
                compare(button("ai-off"), null)
                verify(!button("aiSentence").Accessible.ignored)
                compare(button("aiSentence").text, "This computer can't run it: the processor lacks AVX2.")
                verify(spoken().indexOf("Hugging Face") < 0)
                verify(spoken().indexOf("It runs on this computer") < 0)
                verify(spoken().indexOf("Everything in Vesper works without it.") >= 0)
                // Unless it is on: then there is Off.
                openAi(weak, { choice: "basic", ready: "basic" })
                mouseClick(button("ai-off"))
                compare(button("pageButton0").text, "Continue without AI")
                // It couldn't be switched off: that is said, and can be tried again.
                openAi(weak, { choice: "off", step: "failed", tier: "off" })
                verify(button("aiSentence").text.indexOf("couldn't be switched off") > 0)
                mouseClick(button("ai-off"))
                compare(button("pageButton0").text, "Continue without AI")
                openAi("", { choice: "basic", ready: "basic" })
                verify(button("ai-off").visible && button("aiSentence").text.indexOf("nothing else to choose") > 0)
                for (const broken of ["", "sh: vesper-ai: not found", "[]", "null", { tiers: [], disk: "unknown", recommended: "off" }]) {
                    openAi(broken, {})
                    compare(button("ai-off"), null)
                    verify(button("aiSentence").text.indexOf("couldn't be looked at") > 0, JSON.stringify(broken))
                    compare(button("pageButton0").text, "Continue")
                }
            }

            function test_ai_with_the_keyboard() {
                openAi(someTiers, {}, { choice: "standard", step: "checking", tier: "standard" })
                app.height = app.unit * 20
                app.focusHeading()
                settle()
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "ai-off")
                compare(ai.picked, "", "getting there picks nothing")
                keyClick(Qt.Key_Down)
                keyClick(Qt.Key_Down)
                compare(app.activeFocusItem.objectName, "ai-standard")
                compare(ai.picked, "standard")
                const flick = ai.parent.parent.parent.parent
                const card = button("ai-standard"), top = card.mapToItem(flick, 0, 0).y
                verify(top >= 0 && top + card.height <= flick.height, "scrolled to it")
                keyClick(Qt.Key_Down)
                compare(app.activeFocusItem.objectName, "ai-off", "past the one there is no room for")
                keyClick(Qt.Key_Up)
                compare(ai.picked, "standard")
                compare(ai.asking, "", "and nothing is downloaded on the way")
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, "pageButton0")
                keyClick(Qt.Key_Return)
                verify(ai.asking.indexOf(" choose standard; ") > 0)
                tryVerify(() => !ai.pending, 5000)
            }

            // Closed right after the choice: the program stays until it is written down.
            function test_ai_choice_when_welcome_closes() {
                openAi(someTiers, {}, { choice: "basic", step: "checking", tier: "basic" })
                let quits = 0
                app.quit = () => quits++
                mouseClick(button("ai-basic"))
                settle()
                mouseClick(button("pageButton0"))
                app.close()
                verify(!app.visible && quits === 0)
                tryVerify(() => quits === 1, 5000)
                compare(ai.now.choice, "basic")
                app.leaving = false
                app.visible = true
                settle()
            }

            // An answer from before the click must not undo what the page shows.
            function test_ai_takes_no_late_answer() {
                openAi(someTiers, {}, { choice: "basic", step: "checking", tier: "basic" })
                ai.picked = "basic"
                tryVerify(() => ai.asking === "", 5000)
                ai.refresh()
                verify(ai.asking !== "")
                ai.choose()
                for (let i = 0; i < 20; i++) {
                    verify(ai.now.choice === "basic" && ai.now.step === "checking")
                    wait(50)
                }
            }

            function test_tour_page() {
                reset(modes.reopened, 4)
                app.go("tour")
                compare(app.page.title, "Finding your way")
                settle()
                mouseClick(button("pageButton1"))
                compare(ran.signalArguments[0][0], "vesper-settings")
            }

            function test_commands_are_fixed_strings() {
                const allowed = /^(kioclient exec \/usr\/share\/applications\/calamares-install-debian\.desktop|kcmshell6 kcm_networkmanagement|kcmshell6 kcm_clock|vesper-settings|plasma-discover)$/
                for (const setup of [[modes.live, 1], [modes.reopened, 1], [modes.noZone, 1]]) {
                    reset(setup[0], setup[1])
                    for (const id of ["live", "network", "welcome", "look", "ai", "apps", "tour"]) {
                        app.currentId = id
                        for (const b of app.page.buttons)
                            verify(b.command === "next" || b.command === "choose" || b.command === "close" || allowed.test(b.command), id + ": " + b.command)
                    }
                }
            }
        }
    }
}
