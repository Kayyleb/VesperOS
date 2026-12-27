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
    }
}
