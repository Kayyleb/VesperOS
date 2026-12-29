// tst_FileSearch.qml
//
// Vesper Settings' File Search page, against a made-up search service (service.py).
//
// Author: Kayyleb
// Created: 2026-12-18
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Dialogs as Dialogs
import QtQuick.Templates as T
import QtTest
import org.kde.kirigami as Kirigami
import org.kde.plasma.workspace.dbus as DBus

Item {
    Main {
        id: app
        visible: true
        width: 960
        height: 720

        TestCase {
            name: "FileSearch"
            when: windowShown
            parent: app.contentItem

            readonly property string service: "org.vesper.Search"
            readonly property string prefix: "org.vesper.Search1.Error."
            readonly property string privatePath: "/private/reply-path"
            property var tilesPage
            property var page
            property string owner
            property string home

            // A separate fixture interface configures replies. Assertions use
            // the messages received on the wire, including their signatures.
            function fixture(command) {
                const reply = DBus.SessionBus.asyncCall({
                    service: "org.vesper.SettingsTest", path: "/fixture",
                    iface: "org.vesper.SettingsTest", member: "Request",
                    arguments: [JSON.stringify(command)], signature: "(s)"
                })
                tryVerify(() => reply.isFinished, 5000, "fixture control timed out")
                verify(!reply.isError, reply.isError ? reply.error.message : "")
                let raw = reply.value
                while (typeof raw === "object" && raw !== null && "value" in raw)
                    raw = raw.value
                return JSON.parse(raw)
            }

            function events() { return fixture({}).events }

            function helper(target) {
                return {member: "helper", args: target === undefined ? [] : [target]}
            }

            function call(member, destination, signature, args) {
                return {member: member, destination: destination, signature: signature || "", args: args || []}
            }

            function reads() { return [call("Policy", owner), call("Status", owner)] }

            function traffic(start, expected) {
                const found = events().slice(start)
                compare(found.map(e => e.member).join(","), expected.map(e => e.member).join(","),
                        JSON.stringify(found))
                for (let i = 0; i < expected.length; ++i) {
                    const e = expected[i]
                    compare(JSON.stringify(found[i].args), JSON.stringify(e.args), e.member)
                    if (e.destination !== undefined) {
                        compare(found[i].signature, e.signature, e.member)
                        compare(found[i].interface, "org.vesper.Search1", e.member)
                        compare(found[i].path, "/org/vesper/Search", e.member)
                        compare(found[i].destination, e.destination, e.member)
                    }
                }
            }

            function visual(root, predicate) {
                if (!root || !root.visible)
                    return null
                if (predicate(root))
                    return root
                for (const child of root.children || []) {
                    const found = visual(child, predicate)
                    if (found)
                        return found
                }
                return null
            }

            function buttonAt(root, text) {
                return visual(root, item => item instanceof T.AbstractButton && item.text === text)
            }

            // The page is longer than the window: scrolls to item, as a user would.
            function reveal(item) {
                const view = page.flickable
                if (!visual(view.contentItem, i => i === item))
                    return  // In the header.
                // A button that has just appeared has no place yet.
                if (isPolishScheduled(app))
                    verify(waitForPolish(app))
                const y = item.mapToItem(view.contentItem, 0, 0).y
                if (y < view.contentY || y + item.height > view.contentY + view.height)
                    view.contentY = Math.max(0, Math.min(y - view.height / 2, view.contentHeight - view.height))
                waitForRendering(app.contentItem)
            }

            function press(text, root) {
                const button = buttonAt(root || page, text)
                verify(!!button && button.enabled, "missing or disabled button: " + text)
                if (!root)
                    reveal(button)
                // A real click: emitting clicked() doesn't trigger a button's Action.
                mouseClick(button)
            }

            function toggle(text) {
                const control = buttonAt(page, text)
                verify(!!control && control.enabled, text)
                // The page may move focus once after a switch (Qt.callLater): take it back.
                tryVerify(() => { control.forceActiveFocus(); return control.activeFocus }, 5000, text)
                keyClick(Qt.Key_Space)
            }

            function inlineAction(label) {
                const message = visual(page, item => item instanceof Kirigami.InlineMessage
                    && Array.from(item.actions).some(a => a.text === label && a.visible))
                if (!message)
                    return null
                return Array.from(message.actions).find(a => a.text === label)
            }

            function action(label) {
                const a = inlineAction(label)
                verify(!!a && a.enabled, "missing or disabled action: " + label)
                a.trigger()
            }

            function shown(text) {
                return !!visual(app.contentItem, item => typeof item.text === "string" && item.text.includes(text))
            }

            function asked(text) {
                return !!visual(Controls.Overlay.overlay, item => typeof item.text === "string" && item.text.includes(text))
            }

            function settled() {
                tryVerify(() => page.idle && !page.reading, 5000, "page did not finish its request")
            }

            function tile() {
                return visual(tilesPage, item => item instanceof T.ItemDelegate
                              && item.Accessible.name === "File Search")
            }

            function openPage() {
                const target = tile()
                verify(!!target && target.enabled, "File Search tile")
                target.clicked()
                tryVerify(() => app.pageStack.currentItem !== tilesPage)
                page = app.pageStack.currentItem
                tryCompare(page, "current", true)
                settled()
            }

            function back() {
                press("Back")
                tryCompare(app.pageStack, "currentItem", tilesPage)
                tryVerify(() => tile() && tile().highlighted, 5000, "focus returned to File Search")
            }

            function initTestCase() {
                app.requestActivate()
                tryVerify(() => app.active && app.pageStack.currentItem !== null)
                tilesPage = app.pageStack.currentItem
                const state = fixture({reset: true})
                owner = state.owner
                // A fresh window: typing goes to the search field, also once everything
                // deferred at activation has run (Kirigami's page focused its grid).
                wait(300)
                verify(search().activeFocus, "the search field has focus in a fresh window")
                for (const c of "file search")
                    keyClick(c)
                compare(search().text, "file search")
                tryVerify(() => !!tile())
                keyClick(Qt.Key_Return)
                tryVerify(() => app.pageStack.currentItem !== tilesPage, 5000, "Return opened File Search")
                page = app.pageStack.currentItem
                tryCompare(page, "current", true)
                tryCompare(page, "checking", false)
                compare(page.choice, "baloo")
                const backButton = buttonAt(page, "Back")
                tryCompare(backButton, "activeFocus", true)
                keyClick(Qt.Key_Tab)
                tryCompare(buttonAt(page, "Use Vesper's Search"), "activeFocus", true)
                keyClick(Qt.Key_Space)
                tryCompare(page, "choice", "vesper")
                // Focus follows the read to the button now in place of the one pressed.
                tryVerify(() => { const b = buttonAt(page, "Use Baloo"); return !!b && b.activeFocus },
                          5000, "focus on Use Baloo after the switch")
                settled()
                // And back: Tab from Back reaches the choice button shown.
                backButton.forceActiveFocus()
                keyClick(Qt.Key_Tab)
                tryCompare(buttonAt(page, "Use Baloo"), "activeFocus", true)
                keyClick(Qt.Key_Space)
                tryCompare(page, "choice", "baloo")
                settled()
                tryCompare(page, "checking", false)
                traffic(0, [helper(), helper("vesper"), helper(), ...reads(), helper("baloo"), helper()])
                // All cases except the polling tests control when a read occurs.
                page.windowActive = false
                back()
            }

            function init() {
                // A folder dialog from an earlier case can leave the window inactive.
                app.requestActivate()
                tryVerify(() => app.active, 5000, "window active")
                const state = fixture({reset: true})
                owner = state.owner
                home = state.home
                verify(owner.startsWith(":"))
                // The page lives as long as the window, and a turn-off's outcome is kept
                // across Back by design: start each case without one.
                page.deleteUnconfirmed = false
            }

            function cleanup() {
                if (page && page.current)
                    app.closeFileSearch()
                if (page)
                    page.windowActive = false
                fixture({release: true})
                if (page)
                    tryVerify(() => !page.inFlight.length)
                tryCompare(app.pageStack, "currentItem", tilesPage)
            }

            function vesper(options) {
                options = options || {}
                options.choice = "vesper"
                fixture(options)
                openPage()
                compare(page.choice, "vesper")
                traffic(0, [helper(), ...reads()])
            }

            function checkAction(member, activate, signature, args, before) {
                const start = events().length
                activate()
                settled()
                traffic(start, [...(before || []), call(member, service, signature, args), ...reads()])
            }

            function search() { return tilesPage.header.contentItem }

            // Kirigami's own Back: its PageRow's StandardKey.Back shortcut.
            function altLeft() {
                keyClick(Qt.Key_Left, Qt.AltModifier)
                tryCompare(page, "current", false)
                tryCompare(app.pageStack, "depth", 1)
                compare(app.pageStack.currentItem, tilesPage)
                tryVerify(() => tile() && tile().highlighted, 5000, "focus returned to File Search")
            }

            function dialogClosed() {
                tryVerify(() => !buttonAt(Controls.Overlay.overlay, "Turn Off")
                          && !buttonAt(Controls.Overlay.overlay, "Turn On")
                          && !buttonAt(Controls.Overlay.overlay, "Reset"), 3000, "confirmation closed")
            }

            function plainLabel(text) {
                return visual(page, item => item instanceof T.Label && item.text === text)
            }

            function confirm(label) {
                const overlay = Controls.Overlay.overlay
                // Its buttons stay disabled until the dialog has finished opening.
                tryVerify(() => { const b = buttonAt(overlay, label); return !!b && b.enabled }, 3000,
                          "confirmation: " + label)
                press(label, overlay)
            }

            function test_navigation() {
                // This filter also matches Wi-Fi. Restoring focus to the first
                // tile unconditionally must not satisfy the Back check.
                tilesPage.header.contentItem.text = "fi"
                // The grid refills as the filter changes: let it render, then look the tile up.
                waitForRendering(app.contentItem)
                tryVerify(() => { const t = tile(); if (!t) return false; t.forceActiveFocus(); return t.activeFocus },
                          5000, "File Search tile focused")
                keyClick(Qt.Key_Return)
                tryVerify(() => app.pageStack.currentItem === page)
                settled()
                const backButton = buttonAt(page, "Back")
                verify(!!backButton)
                tryCompare(backButton, "activeFocus", true)
                keyClick(Qt.Key_Space)
                tryCompare(page, "current", false)
                tryVerify(() => tile() && tile().highlighted)
                openPage()
                tryCompare(backButton, "activeFocus", true)
                keyClick(Qt.Key_Escape)
                tryCompare(page, "current", false)
                tryCompare(app.pageStack, "currentItem", tilesPage)
                tryVerify(() => tile() && tile().highlighted)
                traffic(0, [helper(), helper()])
                tilesPage.header.contentItem.text = "file search"
            }

            function test_balooThenSwitch() {
                page.windowActive = true
                openPage()
                compare(page.choice, "baloo")
                wait(20500) // Also cover two ticks of the slow (10 s) interval.
                traffic(0, [helper()])
                compare(fixture({}).ownerQueries.length, 0)
                press("Use Vesper's Search")
                settled()
                compare(page.choice, "vesper")
                compare(page.owner, owner)
                traffic(0, [helper(), helper("vesper"), helper(), ...reads()])
                const switched = fixture({})
                verify(switched.ownerQueries.some(t => t >= switched.events[2].time),
                       "GetNameOwner after the helper confirmed Vesper")
                press("Use Baloo")
                settled()
                compare(page.choice, "baloo")
                wait(2200)
                traffic(0, [helper(), helper("vesper"), helper(), ...reads(), helper("baloo"), helper()])
            }

            function test_policyAndControls() {
                vesper({status: {unwatched: 1}})
                verify(page.policy.hidden)
                compare(page.policy.rememberOpens, false)
                compare(page.status.onAc, false)
                compare(page.status.idle, false)
                compare(page.status.entries, 0)
                compare(page.status.folders, 0)
                verify(shown("0 items, including 0 folders"))
                verify(shown("No folders") && shown("No skipped folders"))
                compare(buttonAt(page, "Rank files you open higher").checked, false)
                compare(buttonAt(page, "Include hidden files and folders").checked, true)
                const rank = "Rank files you open higher"
                checkAction("SetHidden", () => toggle("Include hidden files and folders"), "b", [false])
                checkAction("SetRememberOpens", () => toggle(rank), "b", [true])
                checkAction("ForgetOpens", () => { press("Forget Opened Files…"); confirm("Forget") })
                verify(shown("Opened files forgotten."))
                checkAction("SetRememberOpens", () => toggle(rank), "b", [false])
                checkAction("SetEnabled", () => { toggle("File search"); confirm("Turn Off") }, "b", [false])
                checkAction("SetEnabled", () => toggle("File search"), "b", [true])
                checkAction("Pause", () => press("Pause"))
                checkAction("Resume", () => press("Resume"))
                checkAction("Reindex", () => press("Rescan Now"))
                checkAction("ResetPolicy", () => { press("Reset to Defaults…"); confirm("Reset") })
                verify(page.note && page.note.text === "Settings reset to defaults.")
            }

            // Vesper's switch (VesperSwitch.qml): on and off differ in fill, not just outline.
            function test_switchesDrawTheirState() {
                vesper({status: {unwatched: 1}})
                const on = buttonAt(page, "Include hidden files and folders")
                const off = buttonAt(page, "Rank files you open higher")
                for (const control of [on, off, buttonAt(page, "File search")]) {
                    verify(!!control, "missing switch")
                    verify(control.trackOnColor !== undefined, "not a VesperSwitch: " + control.text)
                }
                compare(on.checked, true)
                compare(off.checked, false)
                const track = s => s.indicator
                const knob = s => s.indicator.children[0]
                verify(Qt.colorEqual(track(on).color, on.trackOnColor), "on: track is not the accent")
                verify(Qt.colorEqual(track(off).color, off.trackOffColor), "off: track is not the off colour")
                verify(!Qt.colorEqual(on.trackOnColor, on.trackOffColor), "on and off tracks are the same colour")
                verify(Qt.colorEqual(knob(on).color, on.knobOnColor), "on: knob is not the on-accent colour")
                verify(Qt.colorEqual(knob(off).color, off.knobOffColor), "off: knob is not white")
                verify(knob(on).x + knob(on).width / 2 > track(on).width / 2, "on: knob is not on the right")
                verify(knob(off).x + knob(off).width / 2 < track(off).width / 2, "off: knob is not on the left")
                // The text still sits beside the track, not under it.
                verify(on.contentItem.x + on.contentItem.leftPadding >= track(on).x + track(on).width,
                       "the label overlaps the track")
            }

            function test_unwatchedOnlyWhenExpanded() {
                vesper({status: {unwatched: 1}})
                const start = events().length
                action("Show Folders")
                tryVerify(() => shown("/unwatched"))
                const list = events().slice(start)
                compare(list.length, 1)
                compare(list[0].member, "UnwatchedFolders")
                compare(list[0].signature, "")
                compare(JSON.stringify(list[0].args), "[]")
                // A read: it goes to the running daemon's unique name, never starting one.
                compare(list[0].destination, owner)
                action("Hide Folders")
                verify(!shown("/unwatched"))
                traffic(start + 1, [])
            }

            function test_wrappedValues() {
                // Exercise nested variants and a list-like object in addition to
                // the actual Plasma unmarshalling exercised by the other tests.
                const wrap = value => ({value: value})
                const p = page.normalisePolicy(wrap({enabled: wrap(false), hidden: wrap(true),
                    remember_opens: wrap(false), roots: wrap({length: 1, 0: wrap("/a")}), excludes: wrap([])}))
                verify(p !== null)
                compare(p.enabled, false)
                compare(p.hidden, true)
                compare(JSON.stringify(p.roots), '["/a"]')
                compare(p.excludes.length, 0)
                const s = page.normaliseStatus({state: wrap("off"), entries: wrap(wrap(0)), idle: wrap(false)})
                compare(s.entries, 0)
                compare(s.idle, false)
            }

            function test_removeOriginalTokens() {
                const root = home + "/name\\xFF"
                const exclude = home + "/excluded\\x5C"
                vesper({policy: {roots: [root], excludes: [exclude]}})
                for (const row of [[root, "RemoveRoot"], [exclude, "RemoveExclude"]]) {
                    const label = "~" + row[0].slice(home.length)
                    verify(shown(label))
                    const remove = visual(page, item => item instanceof T.AbstractButton
                        && item.Accessible.name === "Remove " + label)
                    verify(!!remove && remove.enabled)
                    checkAction(row[1], () => remove.clicked(), "s", [row[0]])
                }
            }

            function test_folderUrls_data() {
                return [
                    {tag: "space", url: "file:///tmp/a%20b", path: "/tmp/a b"},
                    {tag: "hash", url: "file:///tmp/a%23b", path: "/tmp/a#b"},
                    {tag: "percent", url: "file:///tmp/a%25b", path: "/tmp/a%b"},
                    {tag: "once", url: "file:///tmp/%2523", path: "/tmp/%23"},
                    {tag: "unicode", url: "file:///tmp/caf%C3%A9雪", path: "/tmp/café雪"},
                    {tag: "backslash", url: "file:///tmp/a%5Cb", path: "/tmp/a\\b"},
                    {tag: "host", url: "file://server/share"},
                    {tag: "query", url: "file:///private/url-path?q"},
                    {tag: "fragment", url: "file:///private/url-path#f"},
                    {tag: "invalid-utf8", url: "file:///private/url-path%FF"},
                    {tag: "http", url: "http://server/private/url-path"},
                    {tag: "relative", url: "file:relative"}
                ]
            }

            function test_folderUrls(row) {
                vesper()
                const parsed = page.folderFromUrl(row.url)
                // Deliver the selection as a real QUrl through onAccepted as
                // well. This catches extra escaping or decoding at that boundary.
                const dialog = folderDialog()
                verify(!!dialog, "find the production FolderDialog")
                dialog.member = "AddRoot"
                dialog.selectedFolder = row.url
                if (row.path !== undefined) {
                    compare(parsed.path, row.path)
                    checkAction("AddRoot", () => dialog.accepted(), "s", [row.path], [helper()])
                } else {
                    const message = row.tag === "invalid-utf8"
                        ? "That folder's name can't be used here (it isn't valid UTF-8)."
                        : "Choose a folder on this computer."
                    compare(parsed.error, message)
                    const start = events().length
                    dialog.accepted()
                    verify(shown(message))
                    verify(!shown(row.url) && !shown("/private/url-path"))
                    traffic(start, [])
                }
            }

            function folderDialog() {
                // FolderDialog is a nonvisual QObject. Include resources and
                // contentData as well as the visual children of ScrollablePage.
                const queue = [page]
                const seen = new Set()
                while (queue.length) {
                    const item = queue.shift()
                    if (!item || seen.has(item))
                        continue
                    if (item instanceof Dialogs.FolderDialog)
                        return item
                    seen.add(item)
                    for (const key of ["data", "resources", "contentData", "children"]) {
                        if (item[key] && typeof item[key].length === "number") {
                            for (const child of Array.from(item[key]))
                                queue.push(child)
                        }
                    }
                }
                return null
            }

            function test_folderDialogAccept() {
                vesper()
                for (const spec of [["Add a folder to search", "AddRoot"], ["Add a folder to skip", "AddExclude"]]) {
                    const add = visual(page, item => item instanceof T.AbstractButton
                        && item.Accessible.name === spec[0])
                    verify(!!add && add.enabled)
                    checkAction(spec[1], () => {
                        add.clicked()
                        const dialog = folderDialog()
                        verify(!!dialog, "find the production FolderDialog")
                        tryCompare(dialog, "visible", true)
                        dialog.selectedFolder = "file://" + home + "/chosen%20folder"
                        dialog.accepted()
                        dialog.close()
                    }, "s", [home + "/chosen folder"], [helper()])
                }
            }

            function test_namedErrors_data() {
                const bus = "org.freedesktop.DBus.Error."
                return [
                    {tag: "NotRunning", name: prefix + "NotRunning", text: "File search is off, so that can't be done now."},
                    {tag: "PolicyError", name: prefix + "PolicyError", text: "Vesper's search settings have an error. Reset them to fix it."},
                    {tag: "NotAbsolute", name: prefix + "NotAbsolute", text: "That folder can't be used: it needs a full path."},
                    {tag: "SystemFolder", name: prefix + "SystemFolder", text: "That's a system folder, which can't be searched."},
                    {tag: "NotAFolder", name: prefix + "NotAFolder", text: "That isn't a folder, or it no longer exists."},
                    {tag: "NoReply", name: bus + "NoReply", text: "Vesper's search didn't answer in time, so the change may or may not have been made."},
                    {tag: "Timeout", name: bus + "Timeout", text: "Vesper's search didn't answer in time, so the change may or may not have been made."},
                    {tag: "ServiceUnknown", name: bus + "ServiceUnknown", text: "Vesper's search isn't running."},
                    {tag: "UnknownType", name: prefix + "UnknownType", text: "Vesper's search can't read that type of document."},
                    {tag: "Failed", name: prefix + "Failed", text: "Vesper's search couldn't do that."},
                    {tag: "unknown", name: prefix + "Unexpected", text: "Couldn't change the setting."}
                ]
            }

            function test_namedErrors(row) {
                vesper({errors: {Reindex: [row.name, "failed at " + privatePath]}})
                checkAction("Reindex", () => press("Rescan Now"))
                verify(shown(row.text), row.name)
                verify(!shown(privatePath), row.name)
            }

            function test_policyErrorReason() {
                vesper({errors: {Policy: [prefix + "PolicyError", "invalid setting on line 4"]}})
                // The reason is in a plain-text label of its own, not the InlineMessage
                // (which would show markup as rich text).
                const reason = plainLabel("The error: invalid setting on line 4")
                verify(!!reason, "the reason's label")
                compare(reason.textFormat, Text.PlainText)
                const message = visual(page, item => item instanceof Kirigami.InlineMessage
                                       && item.text.includes("settings have an error"))
                verify(!!message)
                verify(!message.text.includes("invalid setting"))
                verify(!buttonAt(page, "File search"))
                verify(!!buttonAt(page, "Reset to Defaults…"))
            }

            function test_replyPathPrivacy_data() {
                return [{tag: "policy", policy: true}, {tag: "status", policy: false}]
            }

            function test_replyPathPrivacy(row) {
                const reason = "failed at " + privatePath
                vesper(row.policy ? {errors: {Policy: [prefix + "PolicyError", reason]}}
                                  : {status: {state: "error", reason: reason}})
                verify(shown(row.policy ? "Vesper's search settings have an error" : "Status: Error"))
                verify(!shown(privatePath), "a reply path appeared in message text")
                verify(shown("details hidden"))
            }

            function test_deleteRetry() {
                vesper()
                const failure = {SetEnabled: [prefix + "Failed", privatePath]}
                fixture({errors: failure, policy: {enabled: false}})
                checkAction("SetEnabled", () => { toggle("File search"); confirm("Turn Off") }, "b", [false])
                verify(shown("Couldn't delete the index."))
                verify(!shown(privatePath))
                compare(buttonAt(page, "File search").checked, false)
                const retry = "Retry Deleting the Index"
                checkAction("SetEnabled", () => action(retry), "b", [false])
                verify(!!inlineAction(retry))
                fixture({errors: {}})
                checkAction("SetEnabled", () => action(retry), "b", [false])
                verify(!inlineAction(retry))
                verify(shown("File search is off, and its index is deleted."))
            }

            function test_delayedRead_data() {
                return [{tag: "Policy-Back", member: "Policy", leave: "back"},
                        {tag: "Policy-AltLeft", member: "Policy", leave: "altLeft"},
                        {tag: "Policy-switch", member: "Policy", leave: ""},
                        {tag: "Status-Back", member: "Status", leave: "back"},
                        {tag: "Status-AltLeft", member: "Status", leave: "altLeft"},
                        {tag: "Status-switch", member: "Status", leave: ""}]
            }

            function test_delayedRead(row) {
                vesper()
                fixture({hold: row.member, policy: {hidden: false}, status: {entries: 12345}})
                const start = events().length
                page.refresh()
                tryVerify(() => events().slice(start).some(e => e.member === row.member))
                traffic(start, row.member === "Policy" ? [helper(), reads()[0]] : [helper(), ...reads()])
                if (row.leave === "back") {
                    back()
                } else if (row.leave === "altLeft") {
                    altLeft()
                } else {
                    press("Use Baloo")
                    settled()
                    compare(page.choice, "baloo")
                }
                const snapshot = () => JSON.stringify([page.choice, page.owner, page.policy, page.status,
                    page.readError, page.policyError, page.note, page.switchNote, page.reading])
                const before = snapshot()
                const mark = events().length
                verify(page.inFlight.length > 0)
                fixture({release: true})
                tryVerify(() => !page.inFlight.length)
                compare(snapshot(), before)
                traffic(mark, [])
            }

            function test_pollWhileIndexing() {
                page.windowActive = true
                vesper({status: {state: "indexing"}})
                const mark = events().length
                tryVerify(() => events().length >= mark + 2, 6500, "two indexing polls")
                traffic(mark, [call("Status", owner), call("Status", owner)])
                const samples = events().filter(e => e.member === "Status")
                for (let i = 1; i < samples.length; ++i) {
                    const seconds = samples[i].time - samples[i - 1].time
                    verify(seconds >= 1.6 && seconds <= 3.5, "indexing poll interval: " + seconds)
                }
                settled()
                page.windowActive = false
                const inactive = events().length
                wait(10500)
                traffic(inactive, [])
                page.windowActive = true
                settled()
                traffic(inactive, [helper(), ...reads()])
            }

            function test_stoppedPolling_data() { return [{tag: "off"}, {tag: "error"}] }

            function test_stoppedPolling(row) {
                page.windowActive = true
                vesper({status: {state: row.tag}})
                const mark = events().length
                wait(10500)
                traffic(mark, [])
            }

            function test_daemonGoneAndStart() {
                page.windowActive = true
                vesper({status: {state: "indexing"}})
                fixture({drop: true})
                tryVerify(() => page.ownerKnown && page.owner === "" && !page.reading, 5000)
                verify(shown("Vesper's search isn't running."))
                traffic(0, [helper(), ...reads()])
                const mark = events().length
                press("Start")
                settled()
                const restarted = fixture({})
                verify(restarted.owner.startsWith(":") && restarted.owner !== owner)
                owner = restarted.owner
                traffic(mark, [{member: "activate", args: []}, call("Status", service), ...reads()])
            }

            function test_helperFailures_data() {
                return [
                    {tag: "service", code: 3, text: "The launcher now uses Vesper's search, but its service couldn't be started."},
                    {tag: "launcher not told", code: 6,
                     text: "Vesper's search is selected, but the launcher couldn't be told. It uses it from your next login."},
                    {tag: "write", code: 1, text: "Couldn't switch the launcher's file search."},
                    {tag: "lock", code: 4, text: "Another switch is in progress. Try again in a moment."},
                    {tag: "incomplete", code: 5,
                     text: "The switch didn't finish, and the launcher's file search may not be as it was. Try it again."}
                ]
            }

            function test_helperFailures(row) {
                fixture({helper: {switchCode: row.code}})
                openPage()
                press("Use Vesper's Search")
                settled()
                verify(shown(row.text))
                verify(!shown("/private/helper-"))
                const retry = [3, 5, 6].includes(row.code)
                compare(page.switchNote.type, retry ? Kirigami.MessageType.Warning : Kirigami.MessageType.Error)
                // The fake helper switches only for 0, 3 and 6.
                const switched = [3, 6].includes(row.code)
                compare(page.choice, switched ? "vesper" : "baloo")
                traffic(0, [helper(), helper("vesper"), helper()].concat(switched ? reads() : []))
                verify(!!inlineAction("Retry") === retry, "Retry offered for " + row.code)
                if (retry) {
                    const mark = events().length
                    fixture({helper: {switchCode: 0}})
                    action("Retry")
                    settled()
                    traffic(mark, [helper("vesper"), helper(), ...reads()])
                    verify(!inlineAction("Retry") && !shown("/private/helper-"))
                }
            }

            function test_textsMayBeLeft() {
                vesper({helper: {switchCode: 7}})
                press("Use Baloo")
                settled()
                compare(page.choice, "baloo")
                verify(shown("The launcher uses Baloo again, but the text of your documents may still be in Vesper's search."))
                compare(page.switchNote.type, Kirigami.MessageType.Warning)
                const mark = events().length
                fixture({helper: {switchCode: 0}})
                action("Retry")
                settled()
                traffic(mark, [helper("baloo"), helper()])
                verify(!inlineAction("Retry"))
            }

            function test_unreadableHelper() {
                fixture({choice: "/private/helper-garbage"})
                openPage()
                compare(page.choice, "unreadable")
                verify(shown("Couldn't tell which file search the launcher uses."))
                verify(!shown("/private/helper-"))
                traffic(0, [helper()])
                fixture({choice: "vesper", helper: {readCode: 1}})
                press("Try Again")
                settled()
                compare(page.choice, "unreadable")
                traffic(0, [helper(), helper()])
            }

            function test_reactivateDuringAction() {
                vesper({policy: {remember_opens: true}})
                fixture({hold: "ForgetOpens"})
                const start = events().length
                press("Forget Opened Files…")
                confirm("Forget")
                tryVerify(() => events().slice(start).some(e => e.member === "ForgetOpens"), 5000, "ForgetOpens sent")
                // The window comes back while the action is in flight: the read waits for it.
                page.windowActive = false
                page.windowActive = true
                verify(page.refreshQueued)
                verify(!page.confirmed)
                verify(!page.canAct)
                verify(buttonAt(page, "Use Baloo").enabled)
                traffic(start, [call("ForgetOpens", service)])
                fixture({release: true})
                settled()
                traffic(start, [call("ForgetOpens", service), helper(), ...reads()])
                verify(!page.refreshQueued)
                verify(page.canAct, "controls work again after the action settles")
                verify(page.note && page.note.text === "Opened files forgotten.")
                verify(shown("Opened files forgotten."))
            }

            function test_externalSwitchDuringRead() {
                vesper()
                // A failed turn-off leaves a Retry to try while the read is held.
                fixture({errors: {SetEnabled: [prefix + "Failed", privatePath]}})
                checkAction("SetEnabled", () => { toggle("File search"); confirm("Turn Off") }, "b", [false])
                const retry = "Retry Deleting the Index"
                verify(!!inlineAction(retry) && inlineAction(retry).enabled)
                verify(page.deleteUnconfirmed)
                // Switched to Baloo elsewhere while the window was away.
                fixture({errors: {}, choice: "baloo", holdHelper: true})
                const start = events().length
                page.windowActive = false
                page.windowActive = true
                tryVerify(() => events().length > start, 5000, "the helper read started")
                verify(page.checking)
                verify(!page.confirmed && !page.canAct)
                compare(page.choice, "vesper")
                const enabledSwitch = buttonAt(page, "File search")
                verify(!!enabledSwitch && !enabledSwitch.enabled, "the switch is disabled during the read")
                verify(!buttonAt(page, "Reset to Defaults…").enabled)
                verify(!buttonAt(page, "Rescan Now").enabled)
                // Qt ignores a click and trigger() on a disabled control, so these two
                // only show nothing slips through; the page's own guard is tested by the
                // direct handler calls below.
                mouseClick(enabledSwitch)
                const retryAction = inlineAction(retry)
                verify(!!retryAction && !retryAction.enabled)
                retryAction.trigger()
                // Even a handler reached some other way sends nothing.
                verify(!page.setEnabled(false))
                verify(!page.simple("Reindex", ""))
                // A call sent by mistake reaches the fake on another connection: give it
                // time to be logged before checking that none was.
                wait(200)
                traffic(start, [helper()])
                verify(page.deleteUnconfirmed)
                fixture({release: true})
                tryCompare(page, "choice", "baloo")
                tryVerify(() => !page.checking && !page.reading)
                compare(page.pending, null)
                traffic(start, [helper()])
                verify(page.deleteUnconfirmed)
            }

            function test_confirmAcrossRead_data() {
                return [{tag: "baloo", choice: "baloo"}, {tag: "vesper", choice: "vesper"}]
            }

            function test_confirmAcrossRead(row) {
                vesper()
                press("Reset to Defaults…")
                const overlay = Controls.Overlay.overlay
                tryVerify(() => { const b = buttonAt(overlay, "Reset"); return !!b && b.enabled }, 3000, "dialog open")
                fixture({choice: row.choice, holdHelper: true})
                const start = events().length
                page.revalidate()
                verify(!page.canAct)
                tryVerify(() => events().length > start, 5000, "the helper read started")
                confirm("Reset")
                dialogClosed()
                // Nothing goes out before the read says which search is in use.
                traffic(start, [helper()])
                fixture({release: true})
                tryCompare(page, "choice", row.choice)
                if (row.choice === "baloo") {
                    tryVerify(() => !page.checking && !page.reading)
                    wait(200)  // As above: let a mistaken call arrive before checking.
                    traffic(start, [helper()])
                    verify(!page.note)
                } else {
                    settled()
                    traffic(start, [helper(), call("ResetPolicy", service), ...reads()])
                    verify(page.note && page.note.text === "Settings reset to defaults.")
                }
                compare(page.pending, null)
            }

            function test_deletePendingAcrossBack_data() {
                return [{tag: "failed", failed: true}, {tag: "succeeded", failed: false}]
            }

            function test_deletePendingAcrossBack(row) {
                vesper()
                const warning = "The index may not have been deleted."
                const retry = "Retry Deleting the Index"
                fixture({hold: "SetEnabled", errors: row.failed ? {SetEnabled: [prefix + "Failed", privatePath]} : {}})
                const start = events().length
                toggle("File search")
                confirm("Turn Off")
                dialogClosed()
                tryVerify(() => events().slice(start).some(e => e.member === "SetEnabled"), 5000, "SetEnabled sent")
                verify(page.deleteUnconfirmed)
                // Not while it is in flight.
                verify(!shown(warning))
                back()
                fixture({release: true})
                tryVerify(() => !page.inFlight.length)
                compare(page.deleteUnconfirmed, row.failed)
                openPage()
                traffic(start, [call("SetEnabled", service, "b", [false]), helper(), ...reads()])
                compare(shown(warning), row.failed)
                compare(!!inlineAction(retry), row.failed)
                verify(!shown(privatePath))
                if (row.failed) {
                    verify(inlineAction(retry).enabled)
                    fixture({errors: {}})
                    checkAction("SetEnabled", () => action(retry), "b", [false])
                    verify(!inlineAction(retry) && !shown(warning))
                }
            }

            function test_turnOnRetiresRetry() {
                vesper()
                const warning = "The index may not have been deleted."
                const retry = "Retry Deleting the Index"
                fixture({errors: {SetEnabled: [prefix + "Failed", privatePath]}})
                checkAction("SetEnabled", () => { toggle("File search"); confirm("Turn Off") }, "b", [false])
                verify(!!inlineAction(retry) && shown(warning))
                // Off after all (as the daemon saves it before deleting): turn it back on.
                fixture({errors: {}, policy: {enabled: false}})
                page.refresh()
                settled()
                compare(buttonAt(page, "File search").checked, false)
                checkAction("SetEnabled", () => toggle("File search"), "b", [true])
                verify(!page.deleteUnconfirmed)
                verify(!inlineAction(retry) && !shown(warning))
            }

            function test_altLeft() {
                vesper()
                altLeft()
                openPage()
                traffic(0, [helper(), ...reads(), helper(), ...reads()])
                compare(app.pageStack.depth, 2)
            }

            function test_unwatchedCleared() {
                vesper({status: {unwatched: 1}})
                action("Show Folders")
                tryVerify(() => shown("/unwatched"))
                const add = visual(page, item => item instanceof T.AbstractButton
                    && item.Accessible.name === "Add a folder to skip")
                verify(!!add && add.enabled)
                checkAction("AddExclude", () => {
                    add.clicked()
                    const dialog = folderDialog()
                    tryCompare(dialog, "visible", true)
                    dialog.selectedFolder = "file://" + home + "/chosen%20folder"
                    dialog.accepted()
                    dialog.close()
                }, "s", [home + "/chosen folder"], [helper()])
                // The list was for the old settings; the note (still one unwatched) stays.
                compare(page.unwatched, null)
                verify(!shown("/unwatched"))
                verify(!!inlineAction("Show Folders"))
                action("Show Folders")
                tryVerify(() => shown("/unwatched"))
                fixture({status: {unwatched: 0}})
                const mark = events().length
                page.poll()
                tryVerify(() => !page.reading && page.unwatched === null, 5000, "the list cleared")
                traffic(mark, [call("Status", owner)])
                verify(!page.unwatchedShown)
                verify(!shown("/unwatched"))
            }

            // Whoever uses the keyboard sees where they are; the mouse doesn't move the page.
            function test_keyboardFocusIsInView() {
                documents()
                const view = page.flickable
                verify(view.contentHeight > 1.3 * view.height, "longer than the window")
                compare(view.contentY, 0)
                const inView = item => {
                    const y = item.mapToItem(view.contentItem, 0, 0).y
                    return y >= view.contentY && y + item.height <= view.contentY + view.height
                }
                const last = buttonAt(page, "Reset to Defaults…")
                verify(!inView(last))
                last.forceActiveFocus(Qt.MouseFocusReason)
                compare(view.contentY, 0)
                buttonAt(page, "Back").forceActiveFocus(Qt.TabFocusReason)
                const seen = []
                for (let i = 0; i < 40 && !last.activeFocus; ++i) {
                    keyClick(Qt.Key_Tab)
                    const item = app.activeFocusItem
                    if (!visual(view.contentItem, x => x === item))
                        continue
                    seen.push(item.text)
                    verify(inView(item), item.text + " at " + view.contentY)
                }
                verify(last.activeFocus && seen.includes(inside), seen.join())
                verify(view.contentY > 0)
                // The result of an action takes some room: still in view.
                const height = view.height
                const rescan = buttonAt(page, "Rescan Now")
                view.contentY = rescan.mapToItem(view.contentItem, 0, 0).y + rescan.height + 10 - view.height
                rescan.forceActiveFocus(Qt.TabFocusReason)
                keyClick(Qt.Key_Space)
                settled()
                tryVerify(() => view.height < height - 30, 5000, "the result")
                wait(500)  // It unfolds.
                verify(inView(rescan), "in view above the result")
                // Scrolled away by the user: a new height (a resized window) doesn't move it back.
                view.contentY = 0
                app.height -= 40
                wait(300)
                compare(view.contentY, 0)
                app.height += 40
                // Nor does it move under the mouse: a control that the keyboard had, half in view.
                buttonAt(page, "Back").forceActiveFocus(Qt.TabFocusReason)
                rescan.forceActiveFocus(Qt.TabFocusReason)
                verify(inView(rescan))
                buttonAt(page, "Pause").forceActiveFocus(Qt.MouseFocusReason)
                view.contentY = rescan.mapToItem(view.contentItem, 0, 0).y + 10 - view.height
                const before = view.contentY
                rescan.forceActiveFocus(Qt.MouseFocusReason)
                compare(view.contentY, before)
                buttonAt(page, "Use Baloo").forceActiveFocus(Qt.BacktabFocusReason)
                verify(inView(buttonAt(page, "Use Baloo")))
            }

            readonly property string inside: "Search inside documents"
            readonly property string mayBeLeft: "The text of your documents may not have been deleted."

            // Vesper's search with search inside documents on.
            function documents(status, policy) {
                vesper({policy: Object.assign({content: true}, policy || {}),
                        status: Object.assign({content: "current", content_docs: 0, content_pending: 0, content_failed: 0,
                                               content_bytes: 0, content_max_bytes: 1073741824}, status || {})})
            }

            function test_documentsConsent() {
                vesper()
                const start = events().length
                compare(buttonAt(page, inside).checked, false)
                verify(!shown("Show matching text in results"))
                verify(!shown("If you go back to Baloo"))
                toggle(inside)
                const overlay = Controls.Overlay.overlay
                tryVerify(() => buttonAt(overlay, "Turn On") && buttonAt(overlay, "Turn On").enabled, 3000, "the dialog")
                // What is read, where the copy is, and what that means.
                for (const said of ["text, code, office files, PDFs, EPUB books and saved web pages", "~/.local/state/vesper/search", "can't recognize every secret",
                                    "Nothing leaves this computer", "If your disk isn't encrypted"])
                    verify(asked(said), said)
                // Nothing is turned on before the user says so, nor after Cancel.
                compare(buttonAt(page, inside).checked, false)
                confirm("Cancel")
                dialogClosed()
                traffic(start, [])
                compare(buttonAt(page, inside).checked, false)
                checkAction("SetContent", () => { toggle(inside); confirm("Turn On") }, "b", [true])
                compare(buttonAt(page, inside).checked, true)
                verify(shown("Show matching text in results") && shown("If you go back to Baloo"))
                dialogClosed()
                checkAction("SetContent", () => { toggle(inside); confirm("Turn Off") }, "b", [false])
                compare(buttonAt(page, inside).checked, false)
                verify(shown("the copy of their text is deleted.") && !shown(mayBeLeft))
            }

            function test_documentsControls() {
                documents()
                checkAction("SetContentSnippets", () => toggle("Show matching text in results"), "b", [false])
                compare(buttonAt(page, "Show matching text in results").checked, false)
                checkAction("SetContentSnippets", () => toggle("Show matching text in results"), "b", [true])
                checkAction("ReadContentNow", () => press("Read Documents Now"))
                // In sight, though the button is far down the page.
                const said = visual(page, i => i instanceof Kirigami.InlineMessage && i.text.includes("only while it's plugged in"))
                verify(!!said, "the result")
                tryVerify(() => { const y = said.mapToItem(app.contentItem, 0, 0).y
                                  return said.height > 0 && y >= 0 && y + said.height <= app.contentItem.height + 1 }, 3000)
                const text = "Text files and code"
                const office = "Word, Excel, PowerPoint and LibreOffice documents"
                checkAction("SetContentTypes", () => toggle("EPUB books"), "as", [["text", "office", "html", "pdf"]])
                checkAction("SetContentTypes", () => toggle("Saved web pages"), "as", [["text", "office", "pdf"]])
                checkAction("SetContentTypes", () => toggle("PDF documents"), "as", [["text", "office"]])
                checkAction("SetContentTypes", () => toggle(text), "as", [["office"]])
                compare(buttonAt(page, text).checked, false)
                // The last one stays: to read none, there is the switch.
                compare(buttonAt(page, office).checked, true)
                compare(buttonAt(page, office).enabled, false)
                checkAction("SetContentTypes", () => toggle(text), "as", [["office", "text"]])
                compare(buttonAt(page, office).enabled, true)
            }

            // A newer daemon may read types that this page has no name for.
            function test_unknownTypeIsKept() {
                documents({}, {content_types: ["text", "mail"]})
                checkAction("SetContentTypes", () => toggle("Text files and code"), "as", [["mail"]])
                checkAction("SetContentTypes", () => toggle("Word, Excel, PowerPoint and LibreOffice documents"), "as", [["mail", "office"]])
            }

            function test_documentsFolders() {
                const skipped = home + "/<b>Diary</b>"
                documents({}, {content_excludes: [skipped]})
                compare(plainLabel("~/<b>Diary</b>").textFormat, Text.PlainText)
                const named = name => visual(page, i => i instanceof T.AbstractButton && i.Accessible.name === name)
                checkAction("RemoveContentExclude", () => named("Remove ~/<b>Diary</b>").clicked(), "s", [skipped])
                checkAction("AddContentExclude", () => {
                    named("Add a folder whose documents aren't read").clicked()
                    const dialog = folderDialog()
                    tryCompare(dialog, "visible", true)
                    dialog.selectedFolder = "file://" + home + "/chosen%20folder"
                    dialog.accepted()
                    dialog.close()
                }, "s", [home + "/chosen folder"], [helper()])
            }

            function test_documentsStatus_data() {
                const some = {content_docs: 1234, content_pending: 1, content_failed: 2, content_bytes: 5 * 1073741824,
                              content_max_bytes: 10 * 1073741824}
                const counts = "1,234 documents, 5.0 GiB of 10.0 GiB · 1 waits to be read · 2 couldn't be read"
                return [
                    {tag: "waiting", state: "waiting", more: some, text: "Status: Waiting to read documents, because the computer is on battery and you're using the computer", counts: counts},
                    {tag: "reading", state: "reading", more: some, text: "Status: Reading documents", counts: counts},
                    {tag: "current", state: "current", more: {content_docs: 1}, text: "Status: Up to date", counts: "1 document, 0 bytes of 1.0 GiB"},
                    {tag: "full", state: "full", more: some, text: "Status: Full, so some documents can't be found by their text", counts: counts},
                    {tag: "paused", state: "paused", more: some, text: "Status: Paused", counts: counts},
                    {tag: "error", state: "error", more: {content_reason: "the helper that reads documents can't be started"}, text: "Status: Error (the helper that reads documents can't be started)", counts: ""},
                    {tag: "path", state: "error", more: {content_reason: "failed at " + privatePath}, text: "Status: Error (details hidden", counts: ""},
                    {tag: "new", state: "dreaming", more: {}, text: "Status: Unknown", counts: "0 documents"}
                ]
            }

            function test_documentsStatus(row) {
                documents(Object.assign({state: "paused", content: row.state}, row.more))
                verify(shown(row.text), JSON.stringify(page.documentsStatus) + page.documentsText(page.status))
                compare(shown(" of 1"), row.counts !== "" , "counts")
                verify(row.counts === "" || shown(row.counts), page.documentsCount(page.documentsStatus))
                verify(!shown(privatePath))
            }

            readonly property string showUnread: "Show Files That Couldn't Be Read"
            readonly property string hideUnread: "Hide Files That Couldn't Be Read"

            function test_unreadListed() {
                documents({content_unread: 5, content_failed: 1})
                verify(shown("5 couldn't be read"), page.documentsCount(page.documentsStatus))
                verify(!shown("a.pdf"))
                fixture({unread: {paths: [home + "/<b>a</b>.pdf", "/data/b.odt", "/data/c.txt", "/data/d.docx", "/data/e.txt", "/data/f"],
                                  reasons: ["locked", "no-text", "too-big", "no-room", "broken", "a new one"], more: 1200, unnamed: 1}})
                const start = events().length
                buttonAt(page, showUnread).clicked()
                tryVerify(() => shown("~/<b>a</b>.pdf"))
                const list = events().slice(start)
                compare(list.length, 1)
                compare(list[0].member, "UnreadDocuments")
                compare(list[0].signature, "")
                // A read: it goes to the running daemon's unique name, never starting one.
                compare(list[0].destination, owner)
                for (const text of ["Has a password", "/data/b.odt", "No text in it, only pictures perhaps", "Too big",
                                    "No room left for its text", "The file may be damaged", "Couldn't be read",
                                    "And 1,200 more files.", "1 file isn't named here: "])
                    verify(shown(text), text)
                buttonAt(page, hideUnread).clicked()
                verify(!shown("/data/b.odt"))
                verify(!shown("isn't named"))
                traffic(start + 1, [])
            }

            // Hundreds of files don't make the page long, and don't have to be passed one by one.
            function test_unreadByKeyboard() {
                documents({content_unread: 300})
                const paths = [...Array(300).keys()].map(i => "/data/" + String(i).padStart(3, "0") + ".pdf")
                fixture({unread: {paths: paths, reasons: paths.map(() => "locked"), more: 0, unnamed: 2}})
                const button = buttonAt(page, showUnread)
                button.clicked()
                tryVerify(() => shown("/data/000.pdf"))
                verify(shown("2 files aren't named here: they"))
                const list = findChild(page, "unreadList")
                const view = page.flickable
                const inView = item => {
                    const y = item.mapToItem(view.contentItem, 0, 0).y
                    return y >= view.contentY && y + item.height <= view.contentY + view.height
                }
                compare(list.count, 300)
                verify(list.height < 400, "height " + list.height)
                verify(!shown("/data/200.pdf"))
                button.forceActiveFocus(Qt.TabFocusReason)
                keyClick(Qt.Key_Tab)
                verify(list.activeFocus, "Tab stops at the list")
                compare(list.currentItem.Accessible.name, "/data/000.pdf, Has a password")
                verify(list.currentItem.activeFocus, "a screen reader hears of the file")
                verify(inView(list) && inView(list.currentItem), "the page follows")
                for (let i = 0; i < 40; i++)
                    keyClick(Qt.Key_Down)
                compare(list.currentItem.Accessible.name, "/data/040.pdf, Has a password")
                tryVerify(() => list.currentItem.y + list.currentItem.height <= list.contentY + list.height + 1, 3000, "it is in view")
                tryVerify(() => inView(list.currentItem), 3000)
                keyClick(Qt.Key_Tab)
                verify(!list.activeFocus)
                verify(buttonAt(page, "Read Documents Now").activeFocus, "and goes on behind it")
                buttonAt(page, hideUnread).clicked()
                compare(list.count, 0)
            }

            function test_unreadFollowsTheCount() {
                documents({content: "reading", content_unread: 2})
                buttonAt(page, showUnread).clicked()
                tryVerify(() => shown("/home/x/a.pdf"))
                verify(!shown("more file"))
                verify(!shown("named"))
                page.windowActive = true
                fixture({status: {content_unread: 1}, unread: {paths: ["/home/x/c.pdf"], reasons: ["locked"], more: 0, unnamed: 0}})
                tryVerify(() => shown("/home/x/c.pdf") && !shown("/home/x/a.pdf"), 4000, "asked again")
                fixture({status: {content_unread: 0}})
                tryVerify(() => !shown("/home/x/c.pdf"), 4000, "nothing is left")
                compare(page.unread, null)
                verify(!buttonAt(page, hideUnread) && !buttonAt(page, showUnread))
                page.windowActive = false
            }

            // A new count doesn't throw anybody back to the first file.
            function test_unreadKeepsItsPlace() {
                documents({content: "reading", content_unread: 100})
                const paths = [...Array(101).keys()].map(i => "/data/" + String(i).padStart(3, "0") + ".pdf")
                const some = from => ({paths: paths.slice(from), reasons: paths.slice(from).map(() => "locked"), more: 0, unnamed: 0})
                fixture({unread: some(1)})
                buttonAt(page, showUnread).clicked()
                const list = findChild(page, "unreadList")
                tryCompare(list, "count", 100)
                page.windowActive = true
                list.forceActiveFocus(Qt.TabFocusReason)
                for (let i = 0; i < 30; i++)
                    keyClick(Qt.Key_Down)
                compare(list.currentIndex, 30)
                fixture({status: {content_unread: 101}, unread: some(0)})
                tryVerify(() => page.documentsStatus.unread === 101, 4000)
                settled()
                compare(list.count, 100, "not while the keyboard is in it")
                compare(list.currentIndex, 30)
                verify(list.currentItem.activeFocus)
                const at = list.contentY
                verify(at > 0)
                buttonAt(page, hideUnread).forceActiveFocus(Qt.TabFocusReason)
                tryCompare(list, "count", 101, 4000, "but after that")
                compare(list.contentY, at + list.rowHeight)
                compare(list.currentItem.Accessible.name, "/data/031.pdf, Has a password", "the same file, one place on")
                buttonAt(page, hideUnread).clicked()
                page.windowActive = false
            }

            function test_unreadNotReady() {
                documents({content_unread: 2})
                fixture({unread: {paths: [], reasons: [], more: 0, unnamed: 0}})
                buttonAt(page, showUnread).clicked()
                tryVerify(() => shown("The list isn't ready yet"))
                verify(buttonAt(page, showUnread), "and can be asked again")
            }

            function test_unreadOfAnOlderDaemon() {
                documents({content_failed: 2})
                verify(shown("2 couldn't be read"))
                verify(!buttonAt(page, showUnread))
            }

            function test_unreadOdd() {
                documents({content_unread: 2})
                fixture({unread: {paths: ["/a"], reasons: [], more: 0, unnamed: 0}})
                buttonAt(page, showUnread).clicked()
                tryVerify(() => shown("sent a reply this page doesn't understand"))
                compare(page.unread, null)
                fixture({errors: {UnreadDocuments: ["org.vesper.Search1.Error.Failed", "can't list " + privatePath]}})
                buttonAt(page, showUnread).clicked()
                tryVerify(() => page.note !== null && !page.note.text.includes("understand"))
                verify(!shown(privatePath))
                compare(page.unread, null)
            }

            function test_documentsPolledWhileReading() {
                documents({content: "reading"})
                page.windowActive = true
                settled()
                const start = events().length
                fixture({status: {content_docs: 7}})
                tryVerify(() => shown("7 documents"), 4000, "read again within seconds")
                verify(events().length > start)
                page.windowActive = false
            }

            function test_documentsNotDeleted() {
                documents()
                const retry = "Retry Deleting the Text"
                const start = events().length
                fixture({hold: "SetContent", policy: {content: false}, errors: {SetContent: [prefix + "Failed", privatePath]}})
                toggle(inside)
                confirm("Turn Off")
                dialogClosed()
                tryVerify(() => events().slice(start).some(e => e.member === "SetContent"), 5000, "SetContent sent")
                verify(!shown(mayBeLeft))
                // It outlives Back.
                back()
                fixture({release: true})
                tryVerify(() => !page.inFlight.length)
                openPage()
                verify(shown(mayBeLeft) && !shown(privatePath))
                checkAction("SetContent", () => action(retry), "b", [false])
                verify(shown("Couldn't delete the text of your documents.") && shown(mayBeLeft))
                fixture({errors: {}})
                checkAction("SetContent", () => action(retry), "b", [false])
                verify(!shown(mayBeLeft) && !inlineAction(retry))
            }

            // What the daemon says counts too: the page may be a new one.
            function test_documentsLeftFromBefore() {
                vesper({status: {content: "error", content_reason: "the text of documents can't be deleted; turn it off again"}})
                verify(shown(mayBeLeft))
                checkAction("SetContent", () => action("Retry Deleting the Text"), "b", [false])
                verify(!shown(mayBeLeft))
            }

            // Turned off with file search: its own setting stays on.
            function test_documentsLeftWithSearchOff() {
                vesper({policy: {enabled: false, content: true},
                        status: {state: "off", content: "error", content_reason: "the text of documents can't be deleted; turn it off again"}})
                verify(shown(mayBeLeft))
                checkAction("SetContent", () => action("Retry Deleting the Text"), "b", [false])
                verify(!shown(mayBeLeft))
            }

            // Turned on elsewhere, and in trouble: the settings here are the old ones until read again.
            function test_errorWhileOnElsewhereIsNoWarning() {
                vesper()
                fixture({policy: {content: true}, status: {content: "error", content_docs: 0,
                         content_reason: "the helper that reads documents can't be started"}})
                page.poll()
                tryVerify(() => !page.reading && page.documentsStatus.state === "error")
                verify(!shown(mayBeLeft))
            }

            // An error from before isn't one about deleting.
            function test_oldErrorIsNoWarning_data() { return [{tag: "held"}, {tag: "failed"}] }

            function test_oldErrorIsNoWarning(row) {
                documents({content: "error", content_reason: "the helper that reads documents can't be started"})
                verify(!shown(mayBeLeft))
                const start = events().length
                fixture(row.tag === "held" ? {hold: "Status"} : {errors: {Status: [prefix + "Failed", ""]}})
                toggle(inside)
                confirm("Turn Off")
                tryVerify(() => events().slice(start).some(e => e.member === "Status"), 5000, "Status asked")
                tryVerify(() => !page.documents.on)
                wait(200)
                verify(shown("the copy of their text is deleted.") && !shown(mayBeLeft))
                fixture({release: true})
                settled()
                verify(!shown(mayBeLeft))
            }

            function test_textsMayBeLeftAfterBack() {
                vesper({helper: {switchCode: 7}})
                press("Use Baloo")
                settled()
                const said = "The text of your documents may still be in Vesper's search."
                // Once: the switch says it itself.
                verify(!shown(said))
                back()
                openPage()
                compare(page.choice, "baloo")
                verify(shown(said))
                // Another switch is running: the Retry stays.
                fixture({helper: {switchCode: 4}})
                action("Retry Deleting the Text")
                settled()
                verify(shown("Another switch is in progress") && shown(said))
                const mark = events().length
                fixture({helper: {switchCode: 6}})
                action("Retry Deleting the Text")
                settled()
                traffic(mark, [helper("baloo"), helper()])
                // The launcher couldn't be told, but the texts are gone.
                verify(!page.textsUnconfirmed && !shown(said))
            }

            // The page says what happens to the texts also where it can't know whether there are any.
            function test_textsMayBeDeletedUnknown_data() { return [{tag: "both"}, {tag: "none"}, {tag: "damaged"}, {tag: "stopped"}, {tag: "silent"}, {tag: "older"}] }

            function test_textsMayBeDeletedUnknown(row) {
                const said = "If search inside documents is on, using only Baloo turns it off"
                if (row.tag === "both" || row.tag === "none") {
                    fixture({choice: row.tag})
                    openPage()
                } else if (row.tag === "silent") {
                    vesper({errors: {Policy: ["org.freedesktop.DBus.Error.NoReply", ""]}})
                } else if (row.tag === "older") {
                    vesper({policy: {content: true}, without: ["content_snippets"]})
                    press("Reset to Defaults…")
                    tryVerify(() => asked("any copy of their text is deleted"), 3000)
                    confirm("Cancel")
                    dialogClosed()
                } else if (row.tag === "damaged") {
                    vesper({errors: {Policy: [prefix + "PolicyError", "invalid setting on line 4"]}})
                    press("Reset to Defaults…")
                    tryVerify(() => asked("any copy of their text is deleted"), 3000)
                    confirm("Cancel")
                    dialogClosed()
                } else {
                    fixture({choice: "vesper", drop: true})
                    openPage()
                    verify(shown("isn't running"))
                }
                verify(shown(said))
                // And all the while it is read again: the button below stays where it is.
                const use = buttonAt(page, "Use Baloo")
                const top = () => use.mapToItem(page, 0, 0).y
                const before = top()
                let still = true
                const look = () => still = still && shown(said) && top() === before
                page.readingChanged.connect(look)
                page.refresh()
                verify(page.reading)
                tryVerify(() => { look(); return !page.reading && !page.checking }, 3000)
                page.readingChanged.disconnect(look)
                verify(still)
            }

            function test_turnOffSaysTheTextsGo() {
                documents()
                toggle("File search")
                tryVerify(() => asked("with the text of your documents") && asked("documents are read again too"), 3000)
                confirm("Cancel")
                dialogClosed()
            }

            function test_readNowWhileOff() {
                documents()
                fixture({errors: {ReadContentNow: [prefix + "NotRunning", ""]}})
                checkAction("ReadContentNow", () => press("Read Documents Now"))
                verify(shown("Search inside documents is off, so none are read."))
            }

            function test_whatElseDeletesTheText_data() {
                return [{tag: "reset"}, {tag: "off"}, {tag: "baloo"}]
            }

            function test_whatElseDeletesTheText(row) {
                documents()
                page.textsUnconfirmed = true
                verify(shown(mayBeLeft))
                if (row.tag === "reset") {
                    press("Reset to Defaults…")
                    tryVerify(() => asked("Search inside documents is turned off, and any copy"), 3000, "said in the dialog")
                    confirm("Reset")
                } else if (row.tag === "off") {
                    toggle("File search")
                    confirm("Turn Off")
                } else {
                    press("Use Baloo")
                }
                tryCompare(page, "textsUnconfirmed", false)
                settled()
            }

            // The keys came one after the other.
            function test_olderDaemon_data() {
                return [{tag: "none", without: ["content", "content_types", "content_snippets", "content_excludes"]},
                        {tag: "first", without: ["content_types", "content_snippets", "content_excludes"]},
                        {tag: "0.1.15", without: ["content_snippets"]}]
            }

            function test_olderDaemon(row) {
                vesper({without: row.without})
                verify(!buttonAt(page, inside) && !shown(mayBeLeft))
                verify(!!buttonAt(page, "File search"))
                press("Reset to Defaults…")
                tryVerify(() => asked("go back to Vesper's defaults."), 3000)
                verify(!asked("inside documents"))
                confirm("Cancel")
                dialogClosed()
            }

            function test_noDocumentsWhileOff() {
                vesper({policy: {enabled: false}, status: {state: "off"}})
                verify(!buttonAt(page, inside))
            }

            function test_plainTextNames() {
                const root = home + "/<b>bold</b>"
                vesper({policy: {roots: [root]}, status: {unwatched: 1}, unwatched: [home + "/<i>it</i>"]})
                const row = plainLabel("~/<b>bold</b>")
                verify(!!row, "the folder's label shows the name as it is")
                compare(row.textFormat, Text.PlainText)
                action("Show Folders")
                tryVerify(() => !!plainLabel("~/<i>it</i>"), 5000, "the unwatched folder's label")
                compare(plainLabel("~/<i>it</i>").textFormat, Text.PlainText)
            }
        }
    }
}
