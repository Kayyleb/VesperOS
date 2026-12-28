// tst_Launcher.qml
//
// The launcher as the panel loads it (main.qml): what is typed in its window must reach the
// runner model main.qml sets up, and that model's results must be what the window shows.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later

import QtQuick
import QtTest

Item {
    id: root
    width: 100
    height: 100

    TestCase {
        name: "Launcher"
        when: windowShown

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

        function test_typing_searches_with_the_configured_runners() {
            const component = Qt.createComponent("main.qml");
            compare(component.status, Component.Ready, component.errorString());
            const launcher = component.createObject(root);
            verify(launcher);
            const runner = Array.from(launcher.data).find(o => o.runners !== undefined);
            verify(runner, "main.qml has a runner model");
            verify(runner.runners.includes("vesper-search") && runner.runners.includes("baloosearch"));

            launcher.toggle();
            const win = launcher.window;
            verify(win && win.visible, "the launcher's window opens");
            const field = find(win.mainItem, i => i.placeholderText !== undefined);
            verify(field, "it has a search field");
            field.text = "budget";
            compare(runner.query, "budget");
            tryVerify(() => find(win.mainItem, i => i.text === "found: budget" && i.visible) !== null,
                      2000, "the result is shown");
            field.text = "budget 2026";
            compare(runner.query, "budget 2026");
            tryVerify(() => win.resultsCurrent, 2000);
            win.runSelected();
            compare(runner.results.triggered, ["found: budget 2026"]);
            verify(!win.visible, "the launcher closes");
            compare(runner.query, "", "and forgets what was typed");
            launcher.destroy();
        }

        // A launcher whose answers come from the test, with the text typed.
        function slowLauncher(text) {
            const launcher = createTemporaryObject(Qt.createComponent("main.qml"), root);
            const runner = Array.from(launcher.data).find(o => o.runners !== undefined);
            launcher.toggle();
            const win = launcher.window;
            const field = find(win.mainItem, i => i.placeholderText !== undefined);
            // The first text makes the model.
            field.text = "x";
            tryVerify(() => win.rowsCurrent);
            runner.byHand = true;
            field.text = text;
            return { win, field, rows: runner.results };
        }
        function row(name) {
            return { display: name, decoration: "icon-" + name, description: "", group: "" };
        }
        // The rows for a new text take the place of the old ones, in steps, as KRunner's do.
        function answer(rows, ...names) {
            rows.append(names.map(row));
            if (rows.count > names.length)
                rows.remove(0, rows.count - names.length);
        }
        function shows(win, text) {
            return find(win.mainItem, i => i.text === text && i.visible) !== null;
        }
        function selectedName(s) {
            return s.rows.get(s.win.selected).display;
        }

        function test_enter_runs_what_is_there_while_a_slow_source_is_awaited() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            verify(s.rows.querying);
            s.win.runSelected();
            compare(s.rows.triggered, ["Firefox"]);
            verify(!s.win.visible);
        }

        function test_enter_before_any_row_waits_for_the_first_ones_only() {
            const s = slowLauncher("fire");
            s.win.runSelected();
            compare(s.rows.triggered, [], "not the row of the text before");
            answer(s.rows, "Firefox");
            verify(s.rows.querying);
            tryCompare(s.rows, "triggered", ["Firefox"]);
        }

        function test_enter_with_no_match_runs_nothing_later() {
            const s = slowLauncher("fire");
            s.win.runSelected();
            s.rows.clear();
            s.rows.querying = false;
            tryVerify(() => shows(s.win, "No matches for “fire”"));
            verify(!s.win.enterPending);
            s.win.runSelected();
            verify(!s.win.enterPending);
            compare(s.rows.triggered, []);
        }

        function test_a_click_on_a_row_of_the_text_before_runs_nothing() {
            const s = slowLauncher("fire");
            s.win.runSelected(true);
            answer(s.rows, "Firefox");
            tryVerify(() => s.win.rowsCurrent);
            compare(s.rows.triggered, []);
            s.win.runSelected(true);
            compare(s.rows.triggered, ["Firefox"], "one on its own row does, before all have answered");
        }

        function test_the_same_rows_for_a_new_text_count_when_the_query_ends() {
            const s = slowLauncher("fire");
            verify(!s.win.rowsCurrent);
            s.rows.querying = false;
            tryVerify(() => s.win.rowsCurrent);
            s.win.runSelected();
            compare(s.rows.triggered, ["found: x"]);
        }

        function test_the_selected_result_stays_selected_as_others_arrive() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall", "Fireworks");
            tryVerify(() => s.win.rowsCurrent);
            compare(selectedName(s), "Firefox");

            s.rows.insert(0, row("Campfire"));
            tryCompare(s.win, "selected", 1);
            compare(selectedName(s), "Firefox", "the first one too, once it was shown");

            s.win.moveSelection(Qt.Key_Down);
            compare(selectedName(s), "Firewall");
            s.rows.insert(1, row("Fire"));
            // At once, before the window has had time to follow.
            s.win.moveSelection(Qt.Key_Down);
            compare(selectedName(s), "Fireworks");
            s.rows.move(s.win.selected, 0, 1);
            s.win.runSelected();
            compare(s.rows.triggered, ["Fireworks"]);
        }

        function test_a_selected_result_that_goes_leaves_a_row_in_sight() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            s.rows.remove(1, 1);
            tryCompare(s.win, "selected", 0);
            // More rows than are shown, all above it.
            for (let i = 0; i < 9; ++i)
                s.rows.insert(0, row("other " + i));
            tryCompare(s.win, "selected", s.win.visibleRows - 1);
            s.win.runSelected();
            compare(s.rows.triggered, ["other " + (9 - s.win.visibleRows)]);
        }

        function test_a_new_text_starts_at_the_first_row() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            s.field.text = "firew";
            verify(!s.win.rowsCurrent, "the rows are still those of the text before");
            answer(s.rows, "Fireworks", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            compare(selectedName(s), "Fireworks");
        }

        function test_searching_is_said_only_after_a_moment() {
            const s = slowLauncher("fire");
            s.rows.clear();
            verify(!shows(s.win, "Searching…"));
            wait(60);
            verify(!shows(s.win, "Searching…"), "not at once");
            tryVerify(() => shows(s.win, "Searching…"), 1000);
            verify(!shows(s.win, "No matches for “fire”"));
            answer(s.rows, "Firefox");
            tryVerify(() => s.win.rowsCurrent);
            compare(count(s.win.mainItem, i => i.text === "Searching…" && i.visible), 1,
                    "in the corner now, as one source hasn't answered");
            s.rows.querying = false;
            verify(!shows(s.win, "Searching…"));
            // An answer in time: never.
            s.field.text = "firef";
            verify(!s.win.waiting);
            s.rows.querying = false;
            wait(200);
            verify(!s.win.waiting);
        }
        function count(item, wanted) {
            return Array.from(item.children).reduce((n, c) => n + count(c, wanted), wanted(item) ? 1 : 0);
        }

        function test_icons_are_loaded_only_for_rows_that_are_shown() {
            const s = slowLauncher("fire");
            const names = Array.from({ length: 12 }, (_, i) => "app" + i);
            answer(s.rows, ...names);
            tryVerify(() => s.win.rowsCurrent);
            verify(s.win.visibleRows < 12);
            const loaded = names.filter(n => find(s.win.mainItem, i => i.source === "icon-" + n) !== null);
            compare(loaded, names.slice(0, s.win.visibleRows));
        }

        // Too long a line: a folder keeps its start and end, a document's text what was found.
        function test_where_a_long_line_is_cut_off() {
            const launcher = Qt.createComponent("main.qml").createObject(root);
            const runner = Array.from(launcher.data).find(o => o.runners !== undefined);
            launcher.toggle();
            const field = find(launcher.window.mainItem, i => i.placeholderText !== undefined);
            for (const [query, elide] of [["by name", Text.ElideMiddle], ["by text", Text.ElideRight]]) {
                field.text = query;
                let line = null;
                tryVerify(() => {
                    line = find(launcher.window.mainItem, i => i.text === runner.lines[query] && i.visible);
                    return line !== null;
                }, 2000, query);
                compare(line.elide, elide, query);
            }
            launcher.destroy();
        }
    }
}
