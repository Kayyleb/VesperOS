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
            return { win, field, runner, rows: runner.results };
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
        function click(win, name) {
            find(win.mainItem, i => i.Accessible.name === name && i.clicked !== undefined).clicked();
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
            tryVerify(() => !s.win.enterPending);
            s.win.runSelected();
            verify(!s.win.enterPending);
            compare(s.rows.triggered, []);
        }

        function test_a_click_on_a_row_of_the_text_before_runs_nothing() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.field.text = "fi";
            click(s.win, "Firewall");
            compare(s.win.selected, 0);
            answer(s.rows, "Files", "Fingerprints");
            tryVerify(() => s.win.rowsCurrent);
            compare(s.rows.triggered, []);
            compare(selectedName(s), "Files");
            click(s.win, "Fingerprints");
            compare(s.rows.triggered, ["Fingerprints"], "one on its own row does, before all have answered");
        }

        function test_a_row_chosen_among_those_of_the_text_before_does_not_count() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall", "Fireworks");
            tryVerify(() => s.win.rowsCurrent);
            s.field.text = "fi";
            s.win.moveSelection(Qt.Key_Down);
            s.win.runSelected();
            answer(s.rows, "Files", "Fingerprints");
            tryCompare(s.rows, "triggered", ["Files"]);
        }

        function test_a_space_after_the_text_changes_nothing() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            s.field.text = "fire ";
            compare(s.runner.query, "fire ");
            s.win.runSelected();
            compare(s.rows.triggered, ["Firewall"]);
        }

        // Rows can change once more for the text before: Kicker starts a query 10 ms later.
        function test_a_late_change_for_the_text_before_does_not_count() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox");
            tryVerify(() => s.win.rowsCurrent);
            s.runner.notYet = true;
            s.field.text = "fi";
            s.rows.append(row("Fireworks"));
            wait(20);
            verify(!s.win.rowsCurrent);
            s.runner.start();
            answer(s.rows, "Files");
            tryVerify(() => s.win.rowsCurrent);
        }

        // KRunner replaces rows in place when their number stays the same, or only sorts them.
        function test_rows_changed_in_place_count() {
            const s = slowLauncher("fire");
            s.rows.set(0, row("Firefox"));
            tryVerify(() => s.win.rowsCurrent);
            s.field.text = "fi";
            verify(!s.win.rowsCurrent);
            s.rows.layoutChanged();
            tryVerify(() => s.win.rowsCurrent);
        }

        // Seven applications, the sixth selected; then a slow source finds files. KRunner gives
        // them rows that were the applications', until it may give more than seven.
        function test_a_result_that_loses_its_row_to_another_category_is_brought_back() {
            const s = slowLauncher("fire");
            const apps = [0, 1, 2, 3, 4, 5, 6].map(i => "app" + i);
            answer(s.rows, ...apps);
            tryVerify(() => s.win.rowsCurrent);
            const limit = s.rows.limit;
            verify(limit > 0);
            for (let i = 0; i < 5; ++i)
                s.win.moveSelection(Qt.Key_Down);
            compare(selectedName(s), "app5");
            const more = () => {
                if (s.rows.limit === 0)
                    s.rows.insert(3, apps.slice(3).map(row));
            };
            s.rows.limitChanged.connect(more);
            s.rows.remove(3, 4);
            s.rows.append(["file0", "file1", "file2", "file3"].map(row));
            tryCompare(s.rows, "limit", 0);
            s.rows.limitChanged.disconnect(more);
            compare(selectedName(s), "app5");
            s.field.text = "fi";
            answer(s.rows, "Files");
            tryVerify(() => s.win.rowsCurrent);
            compare(s.rows.limit, limit, "a new text starts with the limit again");
        }

        function test_a_result_that_is_renamed_stays_selected() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            s.rows.insert(0, row("Fire"));
            s.rows.setProperty(2, "display", "Firewall, on");
            tryCompare(s.win, "selected", 2);
        }

        function test_a_result_that_is_sorted_elsewhere_stays_selected() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall", "Fireworks");
            tryVerify(() => s.win.rowsCurrent);
            wait(0);
            s.rows.move(0, 2, 1);
            tryCompare(s.win, "selected", 2);
            // The rows stay, and what they say changes: that is another result now.
            s.rows.set(2, row("Campfire"));
            s.rows.set(0, row("Firefox"));
            tryCompare(s.win, "selected", 0);
        }

        function test_two_results_with_the_same_name_are_told_apart() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firefox", "Firewall");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            s.rows.insert(0, row("Fire"));
            tryCompare(s.win, "selected", 2);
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
            const start = Date.now();
            verify(!shows(s.win, "Searching…"));
            tryVerify(() => shows(s.win, "Searching…"), 2000);
            verify(Date.now() - start > 90, "not at once");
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
