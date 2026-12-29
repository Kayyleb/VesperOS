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
            return { launcher, win, field, runner, rows: runner.results };
        }
        function row(name) {
            return { display: name, decoration: "icon-" + name, description: "", group: "", url: "" };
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
        function crowdedLauncher() {
            const s = slowLauncher("fire");
            // Installed twice, one from Debian and one from Flathub: the same in all but its file.
            const apps = [0, 1, 2, 3, 4, 5, 6].map(i => Object.assign(row("app" + i), { url: "file:///" + i }));
            apps[1].display = apps[5].display;
            s.rows.append(apps);
            s.rows.remove(0, 1);
            tryVerify(() => s.win.rowsCurrent);
            verify(s.rows.limit > 0);
            for (let i = 0; i < 5; ++i)
                s.win.moveSelection(Qt.Key_Down);
            s.rows.limitChanged.connect(() => {
                if (s.rows.limit === 0)
                    s.rows.insert(3, apps.slice(3));
            });
            // Fewer rows than the selected one's number.
            s.rows.remove(3, 4);
            s.rows.append(row("file0"));
            return s;
        }

        function test_a_result_that_loses_its_row_to_another_category_is_brought_back() {
            const s = crowdedLauncher();
            const limit = s.rows.limit;
            tryCompare(s.rows, "limit", 0);
            compare(s.win.selected, 5);
            compare(s.rows.get(5).url, "file:///5");
            s.field.text = "fi";
            answer(s.rows, "Files");
            tryVerify(() => s.win.rowsCurrent);
            compare(s.rows.limit, limit, "a new text starts with the limit again");
        }

        function test_a_key_right_after_the_rows_changed_moves_from_the_right_one() {
            const s = crowdedLauncher();
            s.win.moveSelection(Qt.Key_Down);
            compare(selectedName(s), "app6");
        }

        function test_the_next_search_after_closing_has_the_limit_from_the_start() {
            const s = crowdedLauncher();
            const limit = s.rows.limit;
            tryCompare(s.rows, "limit", 0);
            s.win.dismiss();
            s.launcher.toggle();
            s.field.text = "a";
            verify(!s.win.rowsCurrent);
            compare(s.rows.limit, limit);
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

        // Enter opens nothing that nobody chose.
        function test_a_chosen_result_that_is_out_of_sight_leaves_nothing_selected() {
            const s = slowLauncher("fire");
            answer(s.rows, "Firefox", "Firewall", "Fireworks");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            // More rows than are shown, all above it.
            for (let i = 0; i < 9; ++i)
                s.rows.insert(0, row("other " + i));
            tryCompare(s.win, "selected", -1);
            s.win.runSelected();
            compare(s.rows.triggered, []);
            verify(s.win.visible);
            s.rows.remove(0, 9);
            tryCompare(s.win, "selected", 1, 5000, "back in sight");
            s.rows.remove(1, 1);
            tryCompare(s.win, "selected", -1, 5000, "gone");
            s.win.moveSelection(Qt.Key_Up);
            compare(selectedName(s), "Fireworks", "the last row");
            s.rows.remove(1, 1);
            tryCompare(s.win, "selected", -1);
            s.win.moveSelection(Qt.Key_Down);
            s.win.runSelected();
            compare(s.rows.triggered, ["Firefox"]);
        }

        function test_when_nobody_has_chosen_there_is_always_a_first_row() {
            const s = slowLauncher("fi");
            answer(s.rows, "Files", "Fingerprints");
            tryVerify(() => s.win.rowsCurrent);
            s.win.moveSelection(Qt.Key_Down);
            // A choice for one text is none for the next.
            s.field.text = "fire";
            verify(!s.win.chosen);
            // Nor is one made while the old rows were still there.
            s.win.moveSelection(Qt.Key_Down);
            answer(s.rows, "Firefox");
            tryVerify(() => s.win.rowsCurrent);
            for (let i = 0; i < 9; ++i)
                s.rows.insert(0, row("other " + i));
            wait(20);
            compare(s.win.selected, 0);
            s.win.runSelected();
            compare(s.rows.triggered, ["other 8"]);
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
            tryVerify(() => shows(s.win, "Searching…"), 2000);
            verify(Date.now() - s.win.queryStart >= 100, "not at once");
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

        // The launcher, open: "All apps" with 14, and two categories with 3 and 2 of them.
        function openGrid() {
            const launcher = Qt.createComponent("main.qml").createObject(root);
            Array.from(launcher.data).find(o => o.apps !== undefined).apps = [14, 3, 2];
            launcher.toggle();
            const s = { launcher: launcher, win: launcher.window };
            const all = i => find(s.win.mainItem, i);
            s.field = all(i => i.placeholderText !== undefined);
            s.files = all(i => i.text === "Files" && i.click !== undefined);
            s.power = all(i => i.text === "Power" && i.click !== undefined);
            verify(s.files && s.power, "it has its two buttons");
            ready(s);
            return s;
        }
        // Keys go to the window that is active.
        function ready(s) {
            tryVerify(() => s.win.active && s.field.activeFocus, 2000);
        }
        // Where the keyboard is: a category and an app, or a button.
        function where(s) {
            compare([s.field, s.files, s.power].filter(i => i.activeFocus).length, 1);
            compare(s.win.buttonSelected, !s.field.activeFocus);
            compare(s.win.keyEventProxy, s.field.activeFocus ? s.field : null);
            return s.files.activeFocus ? "Files" : s.power.activeFocus ? "Power" : s.win.chip + ":" + s.win.selected;
        }
        function press(s, ...keys) {
            for (const key of keys)
                keyClick(key);
            return where(s);
        }

        function test_tab_goes_through_the_categories_and_the_buttons() {
            const s = openGrid();
            compare(where(s), "0:0");
            compare(press(s, Qt.Key_Tab), "1:0");
            compare(press(s, Qt.Key_Tab), "2:0");
            compare(s.win.gridCount, 2);
            compare(press(s, Qt.Key_Tab), "Files");
            compare(press(s, Qt.Key_Tab), "Power");
            compare(press(s, Qt.Key_Tab), "0:0");
            keyClick(Qt.Key_Backtab);
            compare(where(s), "Power");
            compare(press(s, Qt.Key_Backtab), "Files");
            compare(press(s, Qt.Key_Backtab), "0:0");
            // From a category in the middle: "Files" is one step from it by Down, and Shift+Tab
            // goes back to it.
            compare(press(s, Qt.Key_Tab, Qt.Key_Down), "Files");
            compare(press(s, Qt.Key_Backtab), "1:0");
            s.launcher.destroy();
        }

        function test_down_from_the_last_row_reaches_the_buttons() {
            const s = openGrid();
            compare(s.win.gridCount, 14); // two rows of six, and two more
            compare(press(s, Qt.Key_Down, Qt.Key_Right), "0:7");
            compare(press(s, Qt.Key_Down), "0:13");
            // A key that is held down stays there.
            verify(s.win.moveSelection(Qt.Key_Down, true));
            compare(where(s), "0:13");
            compare(press(s, Qt.Key_Down), "Files");
            compare(press(s, Qt.Key_Left), "Files");
            compare(press(s, Qt.Key_Down), "Files");
            compare(press(s, Qt.Key_Right), "Power");
            compare(press(s, Qt.Key_Right), "Power");
            compare(press(s, Qt.Key_Left), "Files");
            compare(press(s, Qt.Key_Up), "0:13");
            compare(press(s, Qt.Key_Up), "0:7");
            s.launcher.destroy();
        }

        function test_the_buttons_are_pressed_with_the_keyboard_data() {
            return [{ tag: "Enter", key: Qt.Key_Return }, { tag: "Enter on the number pad", key: Qt.Key_Enter },
                    { tag: "space bar", key: Qt.Key_Space }];
        }
        function test_the_buttons_are_pressed_with_the_keyboard(data) {
            const s = openGrid();
            const session = Array.from(s.win.mainItem.data).find(i => i.logoutPrompts !== undefined);
            verify(session);
            press(s, Qt.Key_Backtab);
            compare(where(s), "Power");
            verify(s.power.visualFocus, "it shows that it is selected");
            verify(!s.files.visualFocus);
            const marking = button => Array.from(button.children).find(i => i.z === -1 && i.radius > 0).color;
            verify(Qt.colorEqual(marking(s.power), s.win.selectionColor), "as an app does");
            verify(Qt.colorEqual(marking(s.files), "transparent"));
            compare(s.win.gridModel.triggered.length, 0);
            keyClick(data.key);
            compare(session.logoutPrompts, 1);
            verify(!s.win.visible, "the launcher closes");
            compare(s.win.gridModel.triggered.length, 0, "and no app starts");
            // The next time it starts at the search field again.
            s.launcher.toggle();
            ready(s);
            compare(where(s), "0:0");
            s.launcher.destroy();
        }

        function test_enter_on_files_is_not_power() {
            const s = openGrid();
            const session = Array.from(s.win.mainItem.data).find(i => i.logoutPrompts !== undefined);
            let pressed = "";
            s.files.clicked.connect(() => pressed += "F");
            s.power.clicked.connect(() => pressed += "P");
            compare(press(s, Qt.Key_Backtab, Qt.Key_Backtab), "Files");
            keyClick(Qt.Key_Return);
            compare(pressed, "F");
            compare(session.logoutPrompts, 0);
            verify(!s.win.visible, "the launcher closes");
            s.launcher.destroy();
        }

        function test_an_app_installed_meanwhile_leaves_the_button_selected() {
            const s = openGrid();
            const model = Array.from(s.launcher.data).find(o => o.apps !== undefined);
            // A category without apps isn't shown; then it gets one.
            model.modelForRow(1).clear();
            model.refresh();
            compare(press(s, Qt.Key_Tab), "1:0");
            compare(s.win.gridCount, 2);
            compare(press(s, Qt.Key_Backtab, Qt.Key_Backtab), "Power");
            s.win.chip = 1;
            model.modelForRow(1).append({ display: "new", decoration: "" });
            model.refresh();
            compare(s.win.chip, 2, "the same category, one further");
            compare(where(s), "Power");
            s.launcher.destroy();
        }

        function test_typing_on_a_button_searches() {
            const s = openGrid();
            press(s, Qt.Key_Backtab);
            keyClick("k");
            keyClick("a");
            compare(s.field.text, "ka");
            verify(s.field.activeFocus);
            verify(!s.power.visible);
            keyClick(Qt.Key_Backspace);
            keyClick(Qt.Key_Backspace);
            compare(s.field.text, "");
            press(s, Qt.Key_Backtab);
            keyClick("q", Qt.ControlModifier);
            keyClick("q", Qt.AltModifier);
            keyClick(Qt.Key_Shift);
            keyClick(Qt.Key_Delete);
            compare(s.field.text, "", "a shortcut is no text");
            compare(where(s), "Power");
            s.launcher.destroy();
        }

        function test_one_thing_is_selected_at_a_time() {
            const s = openGrid();
            const tiles = () => {
                let found = 0;
                find(s.win.mainItem, i => {
                    if (i.radius > 0 && i.parent?.index === s.win.selected && Qt.colorEqual(i.color, s.win.selectionColor))
                        ++found;
                    return false;
                });
                return found;
            };
            verify(tiles() > 0, "an app is selected");
            // The pointer lies over the third app, and stays there.
            const grid = find(s.win.mainItem, i => i.cellWidth !== undefined);
            const at = grid.mapToItem(null, grid.cellWidth * 2.5, grid.cellHeight / 2);
            press(s, Qt.Key_Backtab);
            compare(tiles(), 0, "on a button, no app is");
            // (Set here, because Qt may report the real pointer's place at any moment before.)
            s.win.lastPointer = Qt.point(at.x - 1, at.y);
            s.win.pointerAt(Qt.point(at.x - 1, at.y));
            compare(where(s), "Power", "a pointer that hasn't moved changes nothing");
            // Moved, it takes the selection there.
            s.win.pointerAt(Qt.point(at.x, at.y));
            compare(where(s), "0:2");
            verify(tiles() > 0);
            // And so does a click on a category, also on the one that is shown.
            const chip = label => find(s.win.mainItem, i => i.label === label && i.click !== undefined);
            for (const shown of ["0:0", "1:0", "1:0"]) {
                press(s, Qt.Key_Backtab);
                while (where(s) !== "Power" && where(s) !== "Files")
                    press(s, Qt.Key_Backtab);
                s.win.selected = 0;
                chip(shown === "0:0" ? "All apps" : "category 1").click();
                compare(where(s), shown);
            }
            s.launcher.destroy();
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
