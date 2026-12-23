import QtQuick
import QtTest
import org.kde.plasma.networkmanagement as PlasmaNM

// Welcome's window with a fake plasma-nm (tests/welcome_qml/fake): page lists, footer, keys,
// focus, names and the smallest window. Every test starts from reset().
Item {
    Main {
        id: app
        width: 920
        height: 410

        TestCase {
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
                reopened: ["--reopened"]
            })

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
            function allButtons() { return findAll(root(), isButton, []) }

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
                compare(pageIds(), ["welcome", "tour"], "connected first login leaves the Network page out")
                for (const state of [0, 1, 2, 3]) {
                    reset(modes.first, state)
                    compare(pageIds(), ["welcome", "network", "tour"], "connectivity " + state)
                }
                reset(modes.reopened, 4)
                compare(pageIds(), ["welcome", "network", "tour"], "reopened by hand shows every page")
                reset(modes.first, 4)
                compare(app.reopened, false)
            }

            function test_connectivity_changes_live() {
                reset(modes.first, 4)
                compare(pageIds(), ["welcome", "tour"])
                PlasmaNM.FakeState.connectivity = 1
                compare(pageIds(), ["welcome", "network", "tour"])
                app.go("network")
                PlasmaNM.FakeState.connectivity = 4
                compare(pageIds(), ["welcome", "network", "tour"], "the page isn't taken from under the reader")
                compare(app.currentId, "network")
                app.go("tour")
                compare(pageIds(), ["welcome", "tour"], "and goes once left")
            }

            function test_footer_buttons() {
                reset(modes.first, 1)
                const back = button("backButton")
                const next = button("nextButton")
                verify(back && next, "footer buttons exist")
                compare(back.text, "Skip")
                compare(next.text, "Next")
                mouseClick(next)
                compare(app.currentId, "network")
                compare(back.text, "Back")
                compare(next.text, "Next")
                mouseClick(next)
                compare(app.currentId, "tour")
                compare(next.text, "Finish")
                mouseClick(back)
                compare(app.currentId, "network")
                mouseClick(back)
                compare(app.currentId, "welcome")
                compare(back.text, "Skip")
            }

            function test_skip_and_finish_close_the_window() {
                reset(modes.first, 4)
                compare(button("backButton").text, "Skip")
                mouseClick(button("backButton"))
                verify(!app.visible, "Skip closes the window")
                app.visible = true
                reset(modes.first, 4)
                app.go("tour")
                settle()
                compare(button("nextButton").text, "Finish")
                mouseClick(button("nextButton"))
                verify(!app.visible, "Finish closes the window")
                app.visible = true
                reset(modes.first, 4)
                app.go("tour")
                settle()
                mouseClick(button("backButton"))
                verify(app.visible, "Back on the last page doesn't close the window")
            }

            function test_dots_follow_the_pages() {
                reset(modes.first, 1)
                compare(button("dots").Accessible.name, "Page 1 of 3")
                app.next()
                compare(button("dots").Accessible.name, "Page 2 of 3")
                reset(modes.first, 4)
                compare(button("dots").Accessible.name, "Page 1 of 2")
            }

            function test_alt_arrows() {
                reset(modes.first, 1)
                tryVerify(() => app.heading.activeFocus, 2000, "focus starts on the heading")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "network")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "tour")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "tour", "no page after the last")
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
                button("nextButton").forceActiveFocus()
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
                button("nextButton").forceActiveFocus()
                verify(!app.heading.activeFocus)
                app.next()
                tryVerify(() => app.heading.activeFocus, 2000, "heading focused after Next")
                compare(app.heading.text, "Network")
                button("nextButton").forceActiveFocus()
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
                for (const name of ["pageButton0", "pageButton1", "backButton", "nextButton"]) {
                    keyClick(Qt.Key_Tab)
                    compare(app.activeFocusItem.objectName, name, "live page")
                }
                // Alt+Left and Alt+Right start over from the heading, wherever the focus was.
                keyClick(Qt.Key_Left, Qt.AltModifier)
                compare(app.currentId, "live")
                keyClick(Qt.Key_Right, Qt.AltModifier)
                compare(app.currentId, "network")
                tryVerify(() => app.heading.activeFocus)
                for (const name of ["pageButton0", "backButton", "nextButton"]) {
                    keyClick(Qt.Key_Tab)
                    compare(app.activeFocusItem.objectName, name, "network page")
                }
                keyClick(Qt.Key_Return)
                verify(!app.visible, "Finish closes the window")
                app.visible = true
            }

            function test_tab_reaches_the_buttons() {
                reset(modes.live, 4)
                tryVerify(() => app.heading.activeFocus)
                const seen = []
                for (let i = 0; i < 6; i++) {
                    keyClick(Qt.Key_Tab)
                    const item = app.activeFocusItem
                    if (item && item.objectName)
                        seen.push(item.objectName)
                }
                verify(seen.indexOf("pageButton0") >= 0, "Tab reaches the page's buttons: " + seen)
                verify(seen.indexOf("pageButton1") >= 0, "Tab reaches the second button: " + seen)
                verify(seen.indexOf("backButton") >= 0 && seen.indexOf("nextButton") >= 0, "and the footer: " + seen)
            }

            function test_keys_press_the_focused_button() {
                for (const key of [Qt.Key_Space, Qt.Key_Return, Qt.Key_Enter]) {
                    reset(modes.live, 4)
                    button("pageButton0").forceActiveFocus()
                    keyClick(key)
                    compare(ran.count, 1, "page button, key " + key)
                    compare(app.currentId, "live")
                    button("nextButton").forceActiveFocus()
                    keyClick(key)
                    compare(app.currentId, "network", "footer button, key " + key)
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

            function test_text_is_readable_in_light_and_dark() {
                reset(modes.live, 4)
                const before = app.base
                const texts = findAll(root(), item => item.objectName === "heading" || item.objectName === "paragraph", [])
                verify(texts.length >= 2, "heading and paragraphs found")
                for (const background of ["#fafafb", "#eceef1", "#1f2024", "#17181b"]) {
                    app.base = background
                    compare(app.color.toString(), background)
                    for (const item of texts)
                        verify(contrast(item.color, app.base) >= 7, item.objectName + " on " + background)
                    const dots = findAll(button("dots"), item => item.hasOwnProperty("radius"), [])
                    compare(dots.length, 2)
                    const dot = dots[1], o = dot.opacity
                    const seen = Qt.rgba(dot.color.r * o + app.base.r * (1 - o), dot.color.g * o + app.base.g * (1 - o),
                                         dot.color.b * o + app.base.b * (1 - o), 1)
                    verify(contrast(seen, app.base) >= 3, "inactive dot on " + background + ": " + contrast(seen, app.base))
                }
                app.base = before
            }

            function test_every_page_is_named() {
                for (const setup of [[modes.live, 1], [modes.liveNoInstaller, 1], [modes.first, 1], [modes.reopened, 4]]) {
                    reset(setup[0], setup[1])
                    for (const id of app.pages) {
                        app.go(id)
                        settle()
                        verify(app.heading.text !== "", id + ": heading text")
                        compare(app.heading.Accessible.role, Accessible.Heading)
                        compare(app.heading.Accessible.name, app.heading.text)
                        compare(app.heading.Accessible.description, app.page.paragraphs.join(" "))
                        const buttons = allButtons()
                        verify(buttons.length >= 2, id + ": buttons found")
                        for (const b of buttons) {
                            verify(b.text !== "", id + ": button without text")
                            compare(b.Accessible.name, b.text, id + ": button name")
                        }
                        const page = app.page
                        verify(page.buttons.length <= 2, id + ": at most two page buttons")
                        verify(page.paragraphs.length <= 3, id + ": short")
                    }
                }
            }

            function test_small_window_keeps_everything_inside() {
                for (const setup of [[modes.live, 1], [modes.liveNoInstaller, 1], [modes.first, 1], [modes.reopened, 1]]) {
                    reset(setup[0], setup[1])
                    app.width = 920
                    app.height = 410
                    for (const id of app.pages) {
                        app.go(id)
                        settle()
                        const win = root()
                        const names = ["backButton", "nextButton", "pageButton0", "pageButton1"]
                        for (const name of names) {
                            const b = button(name)
                            if (!b)
                                continue
                            const p = b.mapToItem(win, 0, 0)
                            verify(p.x >= 0 && p.y >= 0 && p.x + b.width <= win.width && p.y + b.height <= win.height,
                                   id + "/" + name + " at " + p.x + "," + p.y + " size " + b.width + "x" + b.height
                                   + " in window " + win.width + "x" + win.height)
                        }
                    }
                }
            }

            function test_installer_page() {
                reset(modes.live, 4)
                compare(app.page.title, "Welcome to Vesper")
                compare(button("pageButton0").text, "Install Vesper")
                compare(button("pageButton1").text, "Keep trying")
                mouseClick(button("pageButton0"))
                compare(ran.count, 1)
                compare(ran.signalArguments[0][0], "kioclient exec /usr/share/applications/calamares-install-debian.desktop")
                compare(app.currentId, "live", "Install doesn't leave the page")
                mouseClick(button("pageButton1"))
                compare(app.currentId, "network")
                compare(ran.count, 1, "Keep trying runs no command")
            }

            function test_live_page_names_the_screen_reader_keys() {
                for (const mode of [modes.live, modes.liveNoInstaller]) {
                    reset(mode, 4)
                    verify(app.page.paragraphs.join(" ").indexOf("Screen reader: press Meta+Alt+S") >= 0, mode)
                    // Read out with the heading, which has the focus at login.
                    verify(app.heading.Accessible.description.indexOf("Meta+Alt+S") >= 0, mode)
                }
            }

            function test_no_installer_launcher() {
                reset(modes.liveNoInstaller, 4)
                compare(button("pageButton0").text, "Keep trying")
                verify(button("pageButton1") === null || !button("pageButton1").visible)
                verify(app.page.paragraphs.join(" ").indexOf("installer wasn't found") >= 0)
                for (const b of allButtons())
                    verify(b.text !== "Install Vesper")
            }

            function test_network_page_and_commands() {
                reset(modes.live, 4)
                app.go("network")
                settle()
                verify(app.page.paragraphs[0].indexOf("is connected to a network") >= 0)
                verify(app.page.paragraphs.join(" ").indexOf("lost when you shut down") >= 0, "live-only line")
                mouseClick(button("pageButton0"))
                compare(ran.signalArguments[0][0], "kcmshell6 kcm_networkmanagement")
                PlasmaNM.FakeState.connectivity = 1
                verify(app.page.paragraphs[0].indexOf("isn't connected") >= 0)
                verify(app.page.paragraphs[0].indexOf("online") < 0, "never says online")
                for (const state of [2, 3]) {
                    PlasmaNM.FakeState.connectivity = state
                    verify(app.page.paragraphs[0].indexOf("is on a network, but it may not reach the internet") >= 0, "state " + state)
                }
                PlasmaNM.FakeState.connectivity = 0
                verify(app.page.paragraphs[0].indexOf("Check or change") === 0, "unknown: no claim either way")
                reset(modes.reopened, 4)
                app.go("network")
                verify(app.page.paragraphs.join(" ").indexOf("lost when you shut down") < 0, "no live-only line at a first login")
            }

            function test_tour_page() {
                reset(modes.reopened, 4)
                app.go("tour")
                compare(app.page.title, "Finding your way")
                mouseClick(button("pageButton0"))
                compare(ran.signalArguments[0][0], "vesper-settings")
            }

            function test_commands_are_fixed_strings() {
                const allowed = /^(kioclient exec \/usr\/share\/applications\/calamares-install-debian\.desktop|kcmshell6 kcm_networkmanagement|vesper-settings)$/
                for (const setup of [[modes.live, 1], [modes.reopened, 1]]) {
                    reset(setup[0], setup[1])
                    for (const id of ["live", "network", "welcome", "tour"]) {
                        app.currentId = id
                        for (const b of app.page.buttons)
                            verify(b.command === "next" || allowed.test(b.command), id + ": " + b.command)
                    }
                }
            }
        }
    }
}
