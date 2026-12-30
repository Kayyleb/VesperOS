// tst_Ai.qml
//
// Vesper Settings' page about AI: Off and what this computer can run, what is chosen, how far a download is,
// what is wrong, and deleting what was downloaded. A click only marks one; the button chooses it. vesper-ai is
// a stand-in (tests/shell/settings_qml_test.sh): it says what is in ai.tiers and ai.state in
// $SETTINGS_TEST_DIR, writes down what it was asked in ai-asked, and a choice makes ai.after the state.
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
        height: 900

        P5Support.DataSource {
            id: shell
            engine: "executable"
            property bool done: false
            property string said: ""
            onNewData: (source, data) => {
                disconnectSource(source)
                said = data.stdout
                done = true
            }
        }

        TestCase {
            id: test
            name: "Ai"
            when: windowShown
            parent: app.contentItem

            readonly property var page: app.ownPages.ai
            readonly property var someTiers: ({ recommended: "standard", disk: "encrypted", uses: ["find files by what they mean", "answer questions"], tiers: [
                { tier: "basic", fits: "yes", why: "on the processor", size: 1919986432, download: 1919986432, room: true, newest: false },
                { tier: "standard", fits: "yes", why: "on the graphics chip", size: 3380088480, download: 3380088480, room: true, newest: false },
                { tier: "performance", fits: "unknown", why: "", size: 6319673056, download: 6319673056, room: false, newest: false },
                { tier: "plus", fits: "no", why: "needs 32 GB of memory", size: 22773679584, download: 22773679584, room: true, newest: false }] })

            function withBasic(changes) {
                const tiers = JSON.parse(JSON.stringify(someTiers))
                Object.assign(tiers.tiers[0], { download: 0, newest: true }, changes)
                return tiers
            }
            function aiState(changes) {
                return Object.assign({ choice: "", ready: "", kept: 0, step: "", done: 0, total: 0, tier: "", why: "" }, changes)
            }
            function find(item, name) {
                if (item.objectName === name)
                    return item
                for (let i = 0; i < item.children.length; i++) {
                    const found = find(item.children[i], name)
                    if (found)
                        return found
                }
                return null
            }
            function part(name) { return find(page, name) }
            function texts(item) {
                let all = item.visible && typeof item.text === "string" ? item.text + "\n" : ""
                for (let i = 0; i < item.children.length; i++)
                    all += item.children[i].visible ? texts(item.children[i]) : ""
                return all
            }
            property int runs: 0
            function run(command) {
                shell.done = false
                shell.connectSource(command + " # " + ++runs)
                tryVerify(() => shell.done, 5000, command)
                return shell.said
            }
            function put(name, what) {
                const text = typeof what === "string" ? what : JSON.stringify(what)
                run("{ printf '%s\\n' '" + text.replace(/'/g, "'\\''") + "' >\"$SETTINGS_TEST_DIR/" + name + "\"; }")
            }
            function asked() {
                return run("cat \"$SETTINGS_TEST_DIR/ai-asked\"").trim().split("\n")
            }
            function openPage(tiers, state, after) {
                put("ai.tiers", tiers)
                put("ai.state", typeof state === "string" ? state : aiState(state))
                put("ai.after", aiState(after))
                run("{ : >\"$SETTINGS_TEST_DIR/ai-asked\"; }")
                app.open("ai")
                tryVerify(() => page.current && app.activeFocusItem?.text === "Back", 5000, "the page with Back in focus")
                tryVerify(() => !page.busy, 5000, "an answer")
                const tiles = app.pageStack.get(0)
                tryVerify(() => !tiles.visible || !tiles.enabled || app.pageStack.columnView.contentX > 0, 5000)
                wait(400)
            }

            function init() {
                app.argv = ["qml6", "Main.qml"]
                app.height = 900
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null, 5000, "window active")
            }
            function cleanup() {
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000, "still on the page")
                page.asked++
                page.busy = false
                page.now = null
                page.offer = null
            }

            function test_never_chosen() {
                openPage(someTiers, {})
                verify(part("ai-off").checked, "nothing runs, and that is what it says")
                for (const tier of ["basic", "standard", "performance"])
                    verify(part("ai-" + tier).visible && !part("ai-" + tier).checked, tier)
                compare(part("ai-plus"), null, "what this computer can't run isn't offered")
                verify(part("ai-standard").text.indexOf("Recommended") > 0 && part("ai-basic").text.indexOf("Recommended") < 0)
                verify(part("ai-basic").text.indexOf("1.9 GB") > 0)
                verify(!part("ai-performance").enabled)
                verify(part("ai-performance").Accessible.description.indexOf("enough room") > 0)
                verify(!part("aiApply").enabled)
                verify(!part("aiRemove").visible)
                const all = texts(page)
                verify(all.indexOf("Nothing you write or ask leaves it. It helps to find files by what they mean, and to answer questions.") > 0)
                verify(all.indexOf("Hugging Face") > 0)
                verify(all.indexOf("encrypted") < 0)
                verify(!page.failed && page.trouble === "")
                compare(asked(), ["tiers", "state"], "and starts nothing")
            }

            function test_choose_with_the_keyboard() {
                openPage(someTiers, {}, { choice: "standard", step: "downloading", done: 1000000000, total: 3380088480, tier: "standard" })
                part("ai-off").forceActiveFocus(Qt.TabFocusReason)
                keyClick(Qt.Key_Down)
                keyClick(Qt.Key_Down)
                compare(app.activeFocusItem.objectName, "ai-standard")
                verify(part("ai-standard").activeFocus && part("ai-standard").checked && !part("ai-off").checked)
                compare(page.picked, "standard")
                compare(part("aiApply").text, "Download Standard and Switch It On")
                compare(asked().length, 2, "the arrows only mark it")
                keyClick(Qt.Key_Tab)
                verify(part("aiApply").activeFocus)
                keyClick(Qt.Key_Return)
                verify(page.now.choice === "standard" && page.atWork)
                tryVerify(() => page.step === "downloading", 5000)
                verify(asked().includes("choose standard"))
                compare(part("aiProgress").text, "Downloading Standard: 1.0 GB of 3.4 GB")
                verify(!part("aiApply").enabled)
                compare(app.activeFocusItem.objectName, "ai-standard", "the keyboard isn't lost with the button")
                const marked = app.activeFocusItem
                // It asks again by itself until it is done, then once more what is here, and no more.
                put("ai.tiers", withBasic({}))
                put("ai.state", aiState({ choice: "standard", ready: "standard", kept: 3380088480 }))
                tryVerify(() => !page.atWork, 5000)
                tryVerify(() => !page.busy && page.offer.tiers[0].download === 0, 5000)
                verify(marked.activeFocus, "nor with the new numbers")
                const before = asked().length
                wait(1500)
                compare(asked().length, before)
                verify(part("ai-standard").checked && !part("aiProgress").visible)
            }

            function test_off_and_delete() {
                openPage(withBasic({}), { choice: "basic", ready: "basic", kept: 1919986432 }, { choice: "off", ready: "basic", kept: 1919986432 })
                verify(part("ai-basic").checked && !part("aiRemove").visible, "what is in use can't be deleted")
                verify(part("ai-basic").text.indexOf("GB") < 0, "it is here already")
                mouseClick(part("ai-off"))
                compare(part("aiApply").text, "Switch AI Off")
                verify(!asked().includes("choose off"))
                mouseClick(part("aiApply"))
                tryVerify(() => !page.busy, 5000)
                verify(part("ai-off").checked && !part("aiApply").enabled)
                mouseClick(part("ai-basic"))
                compare(part("aiApply").text, "Switch On Basic", "nothing to download")
                mouseClick(part("ai-off"))
                verify(!part("aiApply").enabled)
                verify(part("aiRemove").text.indexOf("1.9 GB") > 0)
                // The first time it doesn't work.
                mouseClick(part("aiRemove"))
                tryVerify(() => !page.busy, 5000)
                compare(page.trouble, "The files couldn't be deleted.")
                put("ai.after", aiState({ choice: "off" }))
                put("ai.tiers", someTiers)
                part("aiRemove").forceActiveFocus(Qt.TabFocusReason)
                keyClick(Qt.Key_Return)
                compare(app.activeFocusItem.objectName, "ai-off")
                tryVerify(() => !page.busy, 5000)
                verify(asked().includes("remove") && !part("aiRemove").visible)
                compare(page.trouble, "")
                verify(part("ai-basic").text.indexOf("1.9 GB") > 0, "to be downloaded again")
                compare(app.activeFocusItem.objectName, "ai-off")
            }

            function test_a_newer_model() {
                openPage(withBasic({ download: 2000000000, newest: false }), { choice: "basic", ready: "basic", kept: 1919986432 })
                compare(part("aiApply").text, "Download the Newer Version")
                mouseClick(part("ai-off"))
                compare(part("aiApply").text, "Switch AI Off")
                mouseClick(part("ai-basic"))
                mouseClick(part("aiApply"))
                tryVerify(() => !page.busy, 5000)
                verify(asked().includes("choose basic"))
            }

            function test_what_is_wrong_data() {
                return [{ tag: "offline", state: { choice: "basic", step: "offline", tier: "basic" }, says: "The download can't be reached right now. It goes on by itself.", button: "Try Again" },
                        { tag: "space", state: { choice: "basic", step: "space", tier: "basic" }, says: "There wasn't enough room on the disk for Basic.", button: "Try Again" },
                        { tag: "failed", state: { choice: "basic", step: "failed", tier: "basic" }, says: "Basic couldn't be set up.", button: "Try Again" },
                        { tag: "off failed", state: { choice: "off", step: "failed", tier: "off" }, says: "AI couldn't be switched off.", button: "Try Again" },
                        { tag: "unfit", state: { step: "unfit", tier: "basic", why: "needs more" }, says: "This computer can't run Basic after all: needs more.", button: "Nothing to Change" }]
            }
            function test_what_is_wrong(row) {
                openPage(someTiers, row.state)
                tryVerify(() => part("aiTrouble").visible, 5000)
                compare(part("aiTrouble").text, row.says)
                compare(part("aiApply").text, row.button)
                verify(!part("aiProgress").visible)
                if (row.button === "Try Again") {
                    mouseClick(part("aiApply"))
                    tryVerify(() => !page.busy, 5000)
                    verify(asked().includes("choose " + row.state.tier))
                }
                mouseClick(part("ai-standard"))
                compare(part("aiApply").text, "Download Standard and Switch It On")
            }

            function test_what_an_open_disk_means() {
                openPage(Object.assign({}, someTiers, { disk: "unencrypted" }), {})
                verify(part("aiNote").text.indexOf("This disk isn't encrypted") > 0)
            }

            function test_nothing_to_choose() {
                const weak = JSON.parse(JSON.stringify(someTiers))
                for (const tier of weak.tiers)
                    Object.assign(tier, { fits: "no", why: "the processor lacks AVX2" })
                openPage(weak, {})
                verify(texts(page).indexOf("This computer can't run it: the processor lacks AVX2.") > 0)
                verify(part("ai-off").checked && !part("aiNote").visible)
            }

            function test_it_does_not_answer() {
                openPage("", "")
                verify(page.failed && !part("aiApply").visible)
                verify(texts(page).indexOf("could not find out what was chosen") > 0)
            }

            // Marked, then left: it is not chosen, and not marked on return.
            function test_one_stop_for_tab_data() {
                return [{ tag: "chosen", state: { choice: "standard", ready: "standard" }, stop: "ai-standard" },
                        { tag: "never chosen", state: {}, stop: "ai-off" },
                        { tag: "it doesn't run here any more", state: { choice: "plus", ready: "plus" }, stop: "ai-off" },
                        { tag: "no room any more", state: { choice: "performance", step: "space", tier: "performance" }, stop: "ai-performance" }]
            }
            function test_one_stop_for_tab(row) {
                openPage(someTiers, row.state)
                keyClick(Qt.Key_Tab)
                compare(app.activeFocusItem.objectName, row.stop)
                keyClick(Qt.Key_Tab)
                verify(!(app.activeFocusItem.objectName ?? "").startsWith("ai-"), app.activeFocusItem.objectName)
            }

            function test_left_without_the_button() {
                openPage(someTiers, {})
                mouseClick(part("ai-basic"))
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
                app.open("ai")
                tryVerify(() => page.current && !page.busy, 5000)
                verify(part("ai-off").checked && !part("ai-basic").checked)
                verify(!asked().includes("choose basic"))
            }

            function test_the_last_of_two_choices_counts() {
                openPage(someTiers, {}, { choice: "off" })
                put("ai.basic", aiState({ choice: "basic", ready: "basic" }))
                page.choose("basic")
                page.choose("off")
                for (let i = 0; i < 40; i++) {
                    compare(page.now.choice, "off")
                    wait(50)
                }
                verify(asked().includes("choose basic"))
                run("{ rm \"$SETTINGS_TEST_DIR/ai.basic\"; }")
            }

            function test_what_could_not_be_saved() {
                openPage(someTiers, { choice: "off" }, { choice: "off" })
                page.choose("basic")
                compare(page.trouble, "")
                tryVerify(() => part("aiTrouble").visible, 5000)
                compare(part("aiTrouble").text, "The choice couldn't be saved. Is the disk full?")
                verify(part("ai-off").checked)
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
                compare(page.trouble, "", "not said again on return")
                // While a download goes on, it stays there to be read.
                const downloading = { choice: "basic", step: "downloading", done: 10, total: 100, tier: "basic" }
                openPage(someTiers, downloading, downloading)
                page.choose("off")
                tryVerify(() => part("aiTrouble").visible, 5000)
                for (let i = 0; i < 40; i++) {
                    verify(part("aiTrouble").visible, "gone after " + i)
                    wait(50)
                }
                verify(page.atWork)
                // Nor does an older one that didn't fit hide it.
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
                openPage(someTiers, { step: "unfit", tier: "standard", why: "x" }, { step: "unfit", tier: "standard", why: "x" })
                page.choose("basic")
                tryVerify(() => page.trouble.startsWith("The choice couldn't be saved"), 5000)
            }

            // A download that was stopped halfway, for one that then didn't fit.
            function test_what_is_left_can_be_deleted() {
                openPage(someTiers, { choice: "", kept: 900000000, step: "unfit", tier: "standard", why: "needs more" })
                verify(part("aiRemove").visible && part("aiRemove").text.indexOf("0.9 GB") > 0)
            }

            // Chosen before, and what used AI is gone: nobody should download anything for nothing.
            function test_nothing_uses_it() {
                openPage(Object.assign(withBasic({ newest: false, download: 1000000000 }), { uses: [] }), { choice: "basic", ready: "basic" })
                compare(part("aiApply").text, "Nothing to Change")
                verify(part("ai-basic").checked && part("ai-off").visible && part("ai-standard") === null)
                verify(texts(page).indexOf("Nothing in Vesper uses it at the moment.") > 0)
                verify(texts(page).indexOf("can't run it") < 0)
                keyClick(Qt.Key_Escape)
                tryVerify(() => !page.current, 5000)
                openPage(Object.assign(withBasic({}), { uses: [] }), { choice: "off", ready: "basic" })
                compare(part("ai-basic"), null)
            }

            function test_no_room_for_a_newer_one() {
                openPage(withBasic({ download: 2000000000, newest: false, room: false }), { choice: "off", ready: "basic" })
                verify(!part("ai-basic").enabled && part("ai-basic").Accessible.description.indexOf("enough room") > 0)
            }

            function test_one_answer_that_cannot_be_read() {
                openPage(someTiers, { choice: "basic", step: "downloading", done: 1000000000, total: 1919986432, tier: "basic" })
                put("ai.state", "")
                wait(1500)
                verify(page.atWork && !page.failed && part("ai-basic").checked)
                put("ai.state", aiState({ choice: "basic", ready: "basic" }))
                tryVerify(() => !page.atWork, 5000, "it goes on asking")
            }

            function test_the_computer_cannot_be_looked_at() {
                openPage("", { choice: "off" })
                verify(!page.failed && part("ai-off").checked)
                verify(texts(page).indexOf("couldn't be looked at") > 0)
            }

            function test_a_small_window() {
                app.height = app.minimumHeight
                openPage(withBasic({}), { choice: "off", kept: 1919986432, ready: "basic" })
                part("aiRemove").forceActiveFocus(Qt.TabFocusReason)
                const view = page.flickable
                function inView(name) {
                    const at = part(name).mapToItem(view, 0, 0).y
                    return at >= 0 && at + part(name).height <= view.height
                }
                verify(inView("aiRemove"), "scrolled to it")
                part("ai-off").forceActiveFocus(Qt.TabFocusReason)
                verify(inView("ai-off"))
                keyClick(Qt.Key_Down)
                keyClick(Qt.Key_Down)
                verify(inView("ai-standard"))
                keyClick(Qt.Key_Down)
                compare(app.activeFocusItem.objectName, "ai-standard", "the last one there is room for")
            }
        }
    }
}
