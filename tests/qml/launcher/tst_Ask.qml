// tst_Ask.qml
//
// The launcher's last row, which asks the AI on this computer: when it is there, what chooses it, what it
// sends, and what is shown while the answer comes, at its end and when there is none. The bus is a stand-in.
//
// Author: Kayyleb
// Created: 2026-12-30
// License: GPL-3.0-or-later

import QtQuick
import QtTest
import org.kde.plasma.workspace.dbus as DBus

Item {
    id: root
    width: 100
    height: 100

    TestCase {
        name: "Ask"
        when: windowShown

        readonly property string waiting: "Waiting for the answer…"

        function init() {
            DBus.SessionBus.calls = [];
            DBus.SessionBus.replies = [];
        }

        function find(item, wanted) {
            if (wanted(item))
                return item;
            for (const child of item.children) {
                const found = find(child, wanted);
                if (found)
                    return found;
            }
            return null;
        }
        function shows(s, text) {
            return find(s.win.mainItem, i => i.text === text && i.visible) !== null;
        }
        function button(s, text) {
            return find(s.win.mainItem, i => i.text === text && i.clicked !== undefined && i.visible);
        }
        function row(name) {
            return { display: name, decoration: "", description: "", group: "", url: "" };
        }
        // The calls to one member, and the reply to the last of them.
        function calls(member) {
            return DBus.SessionBus.calls.filter(c => c.member === member);
        }
        function reply(member) {
            const all = DBus.SessionBus.replies.filter(r => r.message.member === member);
            return all[all.length - 1];
        }
        // What a screen reader is told from now on.
        function hears(s) {
            const heard = [];
            s.win.said.connect(what => heard.push(what));
            return heard;
        }
        // Right after the end it isn't taken.
        function patient(s) {
            const justEnded = Array.from(s.win.mainItem.data).find(o => o.interval === 500);
            tryVerify(() => !justEnded.running, 5000);
        }
        function askAgain(s) {
            patient(s);
            mouseClick(button(s, "Ask again"));
        }
        function press(s, ...keys) {
            for (const key of keys)
                keyClick(key);
        }
        function chosenRow(s) {
            return s.win.askSelected ? "AI" : s.rows.count ? s.rows.get(s.win.selected).display : "";
        }

        // The launcher with these results for the text, and AI on.
        function launcher(text, names, state = "active") {
            const it = createTemporaryObject(Qt.createComponent("main.qml"), root);
            const runner = Array.from(it.data).find(o => o.runners !== undefined);
            it.toggle();
            const win = it.window;
            win.requestActivate();
            tryVerify(() => win.active);
            const field = find(win.mainItem, i => i.placeholderText !== undefined);
            if (state !== "")
                reply("Get").answer({ value: state });
            field.text = "x";
            tryVerify(() => win.rowsCurrent);
            runner.byHand = true;
            field.text = text;
            const rows = runner.results;
            const s = { it, win, field, runner, rows };
            if (names.length > 0) {
                rows.append(names.map(row));
                rows.remove(0, rows.count - names.length);
                tryVerify(() => win.rowsCurrent);
            } else {
                rows.clear();
                rows.querying = false;
                tryVerify(() => win.resultsCurrent);
                wait(0);
            }
            return s;
        }
        // The same, with the question asked and taken.
        function asked(text = "why is the sky blue") {
            const s = launcher(text, ["Sky"]);
            press(s, Qt.Key_Down, Qt.Key_Return);
            compare(calls("Ask").length, 1);
            reply("Ask").answer([]);
            compare(calls("Read").length, 1);
            return s;
        }

        function test_no_row_with_AI_off_data() {
            return [{ tag: "inactive" }, { tag: "failed" }, { tag: "", }];
        }
        function test_no_row_with_AI_off(data) {
            const s = launcher("fire", ["Firefox"], data.tag);
            const get = calls("Get")[0];
            compare([get.service, get.path, get.arguments.join()], ["org.freedesktop.systemd1",
                "/org/freedesktop/systemd1/unit/vesper_2dai_2esocket", "org.freedesktop.systemd1.Unit,ActiveState"]);
            verify(!shows(s, "Ask AI: fire"));
            press(s, Qt.Key_Down);
            compare(chosenRow(s), "Firefox");
            press(s, Qt.Key_Return);
            compare(s.rows.triggered, ["Firefox"]);
            compare(DBus.SessionBus.calls.length, 1, "nothing but that look");
        }

        function test_an_error_means_off() {
            const s = launcher("fire", ["Firefox"]);
            verify(shows(s, "Ask AI: fire"));
            s.it.toggle();
            s.it.toggle();
            reply("Get").answer("org.freedesktop.DBus.Error.ServiceUnknown", true);
            s.field.text = "fire";
            verify(!shows(s, "Ask AI: fire"));
        }

        function test_typing_asks_nobody() {
            const s = launcher("fire", ["Firefox"]);
            verify(shows(s, "Ask AI: fire"));
            s.field.text = "fire  extinguisher ";
            verify(shows(s, "Ask AI: fire  extinguisher"));
            s.field.text = "";
            verify(!s.win.askShown);
            compare(DBus.SessionBus.calls.length, 1);
        }

        function test_the_row_takes_the_place_of_a_result() {
            const s = launcher("fire", ["Firefox"], "inactive");
            s.win.height = 500;
            tryCompare(s.win.mainItem, "height", 500);
            const without = s.win.visibleRows;
            reply("Get").value = null;
            s.it.toggle();
            s.it.toggle();
            reply("Get").answer({ value: "active" });
            s.field.text = "fire";
            verify(s.win.askShown);
            compare(s.win.visibleRows, without - 1);
        }

        function test_the_way_round() {
            const s = launcher("fire", ["Firefox", "Firewall"]);
            compare(chosenRow(s), "Firefox");
            const way = keys => keys.map(k => { press(s, k); return chosenRow(s); });
            compare(way([Qt.Key_Down, Qt.Key_Down, Qt.Key_Down]), ["Firewall", "AI", "Firefox"]);
            compare(way([Qt.Key_Up, Qt.Key_Up, Qt.Key_Up]), ["AI", "Firewall", "Firefox"]);
            const lit = () => ["Firefox", "Firewall", "Ask AI: fire"].filter(name => {
                const it = find(s.win.mainItem, i => i.Accessible.name === name && i.clicked !== undefined && i.visible);
                return it.background.color.a > 0;
            });
            compare(lit(), ["Firefox"]);
            press(s, Qt.Key_Up);
            compare(lit(), ["Ask AI: fire"], "one thing is selected at a time");
            press(s, Qt.Key_Down);
            compare(calls("Ask").length, 0);
            press(s, Qt.Key_Return);
            compare(s.rows.triggered, ["Firefox"]);
        }

        function test_enter_alone_never_asks() {
            const s = launcher("fjord", []);
            verify(shows(s, "No matches for “fjord”"));
            verify(shows(s, "Ask AI: fjord"));
            press(s, Qt.Key_Return, Qt.Key_Return);
            compare(calls("Ask").length, 0);
            verify(!s.win.askSelected);
            press(s, Qt.Key_Down);
            compare(chosenRow(s), "AI");
            press(s, Qt.Key_Return);
            compare(calls("Ask").length, 1);
        }

        function test_enter_held_down_does_not_ask() {
            const s = launcher("fjord", []);
            press(s, Qt.Key_Down);
            s.win.enter(true);
            compare(calls("Ask").length, 0);
            s.win.enter(false);
            compare(calls("Ask").length, 1);
        }

        function test_late_results_do_not_take_its_place() {
            const s = launcher("fire", ["Firefox"]);
            press(s, Qt.Key_Down);
            s.rows.insert(0, row("Campfire"));
            s.rows.append(row("Fireworks"));
            wait(20);
            compare(chosenRow(s), "AI");
            press(s, Qt.Key_Return);
            compare(s.rows.triggered, []);
            compare(calls("Ask").length, 1);
        }

        function test_chosen_before_the_first_result_it_stays_chosen() {
            const s = launcher("fire", ["Firefox"]);
            s.field.text = "fir";
            verify(!s.win.askSelected && !s.win.rowsCurrent);
            press(s, Qt.Key_Return);
            verify(s.win.enterPending);
            press(s, Qt.Key_Up);
            compare(chosenRow(s), "AI");
            s.rows.append(row("Fir"));
            s.rows.remove(0, 1);
            tryVerify(() => s.win.rowsCurrent);
            compare(chosenRow(s), "AI");
            compare(s.rows.triggered, [], "the Enter from before counts no longer");
        }

        function test_another_text_starts_at_the_first_result() {
            const s = launcher("fire", ["Firefox"]);
            press(s, Qt.Key_Down);
            compare(chosenRow(s), "AI");
            s.field.text = "fire ";
            compare(chosenRow(s), "AI", "a space is no other text");
            s.field.text = "fi";
            verify(!s.win.askSelected);
        }

        function test_the_pointer_chooses_and_a_click_asks() {
            const s = launcher("fire", ["Firefox"]);
            const it = button(s, "Ask AI: fire");
            tryVerify(() => it.y > 0, 2000, "in its place");
            s.win.lastPointer = Qt.point(-1, -1);
            const at = it.mapToItem(null, it.width / 2, it.height / 2);
            s.win.pointerAt(Qt.point(at.x, at.y));
            verify(!s.win.askSelected, "it lay there already");
            s.win.pointerAt(Qt.point(at.x + 1, at.y));
            verify(s.win.askSelected);
            s.win.pointerAt(Qt.point(at.x, at.y - it.height));
            compare(chosenRow(s), "Firefox");
            mouseClick(it);
            compare(calls("Ask")[0].arguments[1], "fire");
        }

        function test_what_is_sent_and_shown() {
            const s = launcher("  why is the sky blue? ", ["Sky"]);
            press(s, Qt.Key_Down, Qt.Key_Return);
            const ask = calls("Ask")[0];
            compare([ask.service, ask.path, ask.iface, ask.signature, ask.arguments[1]],
                    ["org.vesper.Ask", "/org/vesper/Ask", "org.vesper.Ask1", "(ss)", "why is the sky blue?"]);
            verify(shows(s, waiting));
            verify(!shows(s, "Sky") && !shows(s, "Results") && !s.win.askShown);
            verify(!button(s, "Copy") && button(s, "Stop"));
            compare(calls("Read").length, 0, "first it has to be taken");
            reply("Ask").answer([]);
            const name = ask.arguments[0];
            compare(calls("Read")[0].signature, "(su)");
            compare(calls("Read")[0].arguments, [name, 0]);
            reply("Read").answer(["", 0, "waiting", ""]);
            verify(shows(s, waiting));
            verify(!shows(s, "Written by AI on this computer. It can be wrong."), "nothing is written yet");
            // The service counts in its own way (an emoji is one for it, two here).
            reply("Read").answer(["\u{1f305} Air ", 6, "answering", ""]);
            verify(shows(s, "\u{1f305} Air ") && !shows(s, waiting));
            compare(calls("Read")[2].arguments, [name, 6]);
            reply("Read").answer(["<b>scatters</b> ![x](http://example.invalid/x.png)", 57, "answering", ""]);
            const text = find(s.win.mainItem, i => i.readOnly === true && i.visible);
            compare(text.textFormat, TextEdit.PlainText);
            compare(text.text, "\u{1f305} Air <b>scatters</b> ![x](http://example.invalid/x.png)");
            const heard = hears(s);
            reply("Read").answer(["", 57, "done", ""]);
            compare(heard, [text.text]);
            compare(calls("Read").length, 4, "that was all");
            verify(shows(s, "Written by AI on this computer. It can be wrong."));
            verify(button(s, "Copy") && button(s, "Ask again") && !button(s, "Stop"));
            press(s, Qt.Key_Return);
            compare(calls("Ask").length, 1);
            compare(s.rows.triggered, []);
            verify(s.win.visible);
            compare(calls("Stop").length, 0);
        }

        function test_failures_data() {
            return [
                { tag: "off", says: "AI has been switched off." },
                { tag: "no_model", says: "There is no AI model on this computer." },
                { tag: "low_memory", says: "There isn't enough free memory for the AI model. Close something big, then try again." },
                { tag: "too_long", says: "The question is too long." },
                { tag: "failed", says: "The AI on this computer didn't answer." },
                { tag: "something new", says: "The AI on this computer didn't answer." },
            ];
        }
        function test_failures(data) {
            const s = asked();
            const heard = hears(s);
            reply("Read").answer(["", 0, "failed", data.tag]);
            verify(shows(s, data.says));
            compare(heard, [data.says]);
            verify(!shows(s, waiting) && !button(s, "Copy"));
            compare(calls("Read").length, 1);
            mouseClick(button(s, "Ask again"));
            compare(calls("Ask").length, 1, "that may have been meant for Stop");
            askAgain(s);
            compare(heard, [data.says, waiting]);
            compare(calls("Ask").length, 2);
            verify(calls("Ask")[1].arguments[0] !== calls("Ask")[0].arguments[0], "under a name of its own");
            compare(calls("Ask")[1].arguments[1], "why is the sky blue");
            verify(shows(s, waiting) && !shows(s, data.says));
            compare(calls("Stop").length, 0);
        }

        // The service ends by itself after a while, and AI may just have been switched off.
        function test_a_service_that_was_just_ending_is_asked_once_more() {
            const s = asked();
            const heard = hears(s);
            reply("Read").answer(["", 0, "failed", "gone"]);
            compare(heard, [waiting], "no failure is told");
            compare(calls("Ask").length, 2);
            compare(calls("Ask")[1].arguments[1], "why is the sky blue");
            verify(calls("Ask")[1].arguments[0] !== calls("Ask")[0].arguments[0]);
            verify(shows(s, waiting));
            compare(calls("Stop").length, 0);
            reply("Ask").answer([]);
            reply("Read").answer(["", 0, "failed", "gone"]);
            compare(calls("Ask").length, 2, "not for ever");
            verify(shows(s, "AI has been switched off."));
        }

        function test_an_answer_that_ends_early_data() {
            return [
                { tag: "broken", reply: ["", 3, "failed", "broken"], says: "The answer broke off here." },
                { tag: "gone", reply: ["", 3, "failed", "gone"], says: "The answer broke off here." },
                { tag: "no service", reply: null, says: "The answer broke off here." },
                { tag: "too long", reply: ["", 3, "cut", ""], says: "The answer got too long and ends here." },
            ];
        }
        function test_an_answer_that_ends_early(data) {
            const s = asked();
            const heard = hears(s);
            reply("Read").answer(["Air", 3, "answering", ""]);
            compare(heard, [], "not each word");
            reply("Read").answer(data.reply ?? "org.freedesktop.DBus.Error.NoReply", data.reply === null);
            verify(shows(s, "Air") && shows(s, data.says));
            compare(heard, ["Air\n" + data.says]);
            verify(button(s, "Copy"));
        }

        function test_an_answer_without_a_word() {
            const s = asked();
            reply("Read").answer(["", 0, "done", ""]);
            verify(shows(s, "The AI on this computer didn't answer."));
        }

        function test_AI_switched_off_while_the_row_is_chosen() {
            const s = launcher("fire", ["Firefox"]);
            press(s, Qt.Key_Down);
            verify(s.win.askSelected);
            const asker = Array.from(s.win.mainItem.data).find(o => o.progress !== undefined);
            asker.look();
            reply("Get").answer({ value: "inactive" });
            compare(chosenRow(s), "Firefox");
            press(s, Qt.Key_Return);
            compare(calls("Ask").length, 0);
            compare(s.rows.triggered, ["Firefox"]);
        }

        function test_a_service_that_does_not_know_the_question() {
            const s = launcher("fire", ["Firefox"]);
            press(s, Qt.Key_Down, Qt.Key_Return);
            reply("Ask").answer("org.freedesktop.DBus.Error.NoReply", true);
            compare(calls("Ask").length, 2, "it may have been ending just then");
            verify(shows(s, waiting));
            reply("Ask").answer("org.freedesktop.DBus.Error.ServiceUnknown", true);
            compare(calls("Ask").length, 2, "not for ever");
            verify(shows(s, "The AI on this computer didn't answer."));
            compare(calls("Read").length, 0);
        }

        function test_other_text_ends_it_and_a_late_reply_does_not_count() {
            const s = asked();
            const late = reply("Read");
            s.field.text += " ";
            verify(shows(s, waiting), "a space is no other text");
            press(s, Qt.Key_Backspace, Qt.Key_Backspace);
            compare(s.field.text, "why is the sky blu");
            verify(!s.win.answering && s.win.askShown);
            compare(calls("Stop").length, 1);
            compare(calls("Stop")[0].arguments, [calls("Ask")[0].arguments[0]]);
            late.answer(["Air", 3, "answering", ""]);
            verify(!shows(s, "Air"));
            compare(calls("Read").length, 1);
        }

        function test_closed_before_the_question_was_taken() {
            const s = launcher("fire", ["Firefox"]);
            press(s, Qt.Key_Down, Qt.Key_Return);
            const late = reply("Ask");
            press(s, Qt.Key_Escape);
            verify(!s.win.visible);
            compare(calls("Stop")[0].arguments, [calls("Ask")[0].arguments[0]]);
            late.answer([]);
            compare(calls("Read").length, 0);
        }

        function test_escape_ends_it() {
            const s = asked();
            press(s, Qt.Key_Escape);
            verify(!s.win.visible);
            compare(calls("Stop").length, 1);
            s.it.toggle();
            compare(s.field.text, "");
            verify(!s.win.answering);
        }

        function test_stop_brings_the_results_back() {
            const s = asked();
            mouseClick(button(s, "Stop"));
            compare(calls("Stop").length, 1);
            verify(s.win.visible && !s.win.answering && shows(s, "Sky"));
            verify(s.field.activeFocus);
            press(s, Qt.Key_Return);
            compare(s.rows.triggered, ["Sky"]);
        }

        // A click elsewhere closes the launcher, and the answer still comes.
        function test_closed_and_opened_again() {
            const s = asked();
            s.win.dismiss();
            compare(calls("Stop").length, 0);
            reply("Read").answer(["Air", 3, "answering", ""]);
            compare(calls("Read").length, 2);
            const heard = hears(s);
            s.it.toggle();
            compare(s.field.text, "why is the sky blue");
            verify(shows(s, "Air"));
            compare(heard, [], "it is still being written");
            s.win.dismiss();
            reply("Read").answer(["", 3, "done", ""]);
            compare(heard, [], "nobody is there");
            s.it.toggle();
            tryCompare(heard, "length", 1);
            compare(heard, ["Air"]);
            s.win.dismiss();
            const patience = find(s.win.mainItem, () => false) || Array.from(s.win.mainItem.data).find(o => o.interval === 120000);
            verify(patience.running);
            patience.triggered();
            compare(s.field.text, "", "and KRunner has forgotten it too");
            compare(s.runner.query, "");
            s.it.toggle();
            verify(!s.win.answering);
        }

        function test_typing_after_opening_again_is_another_text() {
            const s = asked();
            s.win.dismiss();
            s.it.toggle();
            tryVerify(() => s.win.active);
            keyClick("f");
            keyClick("i");
            compare(s.field.text, "fi");
            verify(!s.win.answering);
            compare(calls("Stop").length, 1);
        }

        function test_two_minutes_after_closing_it_ends() {
            const s = asked();
            const patience = Array.from(s.win.mainItem.data).find(o => o.interval === 120000);
            verify(!patience.running, "not while it is open");
            s.win.dismiss();
            verify(patience.running);
            patience.triggered();
            compare(calls("Stop").length, 1);
        }

        function test_the_buttons_by_keyboard() {
            const s = asked();
            compare(s.win.keyEventProxy, s.field);
            press(s, Qt.Key_Tab);
            verify(button(s, "Stop").activeFocus);
            compare(s.win.keyEventProxy, null, "Kicker's window would send the space bar to the field");
            reply("Read").answer(["Air", 3, "done", ""]);
            verify(button(s, "Ask again").activeFocus, "the end of the answer leaves the keyboard where it is");
            press(s, Qt.Key_Tab);
            verify(s.field.activeFocus);
            press(s, Qt.Key_Tab);
            verify(button(s, "Copy").activeFocus);
            press(s, Qt.Key_Return);
            s.field.selectAll();
            const box = createTemporaryQmlObject("import QtQuick; TextEdit {}", root);
            box.paste();
            compare(box.text, "Air");
            press(s, Qt.Key_Right);
            verify(button(s, "Ask again").activeFocus);
            press(s, Qt.Key_Backtab);
            verify(button(s, "Copy").activeFocus);
            press(s, Qt.Key_Backtab);
            verify(s.field.activeFocus);
            press(s, Qt.Key_Tab);
            verify(button(s, "Copy").activeFocus);
            askAgain(s);
            verify(s.field.activeFocus, "the button that had the keyboard is gone");
            reply("Ask").answer([]);
            reply("Read").answer(["Air", 3, "done", ""]);
            press(s, Qt.Key_Backtab);
            verify(button(s, "Ask again").activeFocus);
            keyClick("n");
            compare(s.field.text, "why is the sky bluen");
            verify(!s.win.answering);
        }

        function test_a_long_answer_scrolls_and_stays_above_the_dock() {
            const s = asked();
            reply("Read").answer(["line\n".repeat(300), 1500, "done", ""]);
            const view = find(s.win.mainItem, i => i.contentY !== undefined && i.visible && i.contentHeight > 3000);
            verify(view);
            wait(50);
            const panel = view.parent.parent;
            verify(panel.mapToItem(null, 0, panel.height).y <= s.win.height - 112 + 1,
                   panel.mapToItem(null, 0, panel.height).y);
            press(s, Qt.Key_Down);
            verify(view.contentY > 0);
            press(s, Qt.Key_PageDown);
            const there = view.contentY;
            verify(there > view.height / 2);
            for (let i = 0; i < 100; ++i)
                press(s, Qt.Key_PageDown);
            compare(view.contentY, view.contentHeight - view.height);
            press(s, Qt.Key_PageUp);
            verify(view.contentY < view.contentHeight - view.height);
            press(s, Qt.Key_Backtab);
            verify(button(s, "Ask again").activeFocus);
            const before = view.contentY;
            press(s, Qt.Key_Up);
            verify(view.contentY < before, "from a button, too");
            patient(s);
            press(s, Qt.Key_Return);
            verify(button(s, "Stop").activeFocus);
            compare(view.contentY, 0, "the next answer from its start");
        }

        function test_waiting_for_long_is_said() {
            const s = asked();
            const patience = Array.from(s.win.mainItem.data).find(o => o.progress !== undefined).patience;
            verify(patience.running);
            patience.triggered();
            verify(shows(s, "Still waiting. The first answer after a while can take a minute."));
            mouseClick(button(s, "Stop"));
            press(s, Qt.Key_Down, Qt.Key_Return);
            verify(shows(s, waiting), "the next one has just begun");
            reply("Ask").answer([]);
            reply("Read").answer(["Air", 3, "answering", ""]);
            verify(!patience.running);
        }
    }
}
