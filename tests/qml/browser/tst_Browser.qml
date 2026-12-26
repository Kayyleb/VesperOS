// tst_Browser.qml
//
// The first-use window (usr/share/vesper/browser/Main.qml): what it says for each status line,
// that old results are ignored, retrying, and that it reads the status file by itself.
// Run by tests/shell/browser_qml_test.sh, which puts a fake systemctl first in PATH.
//
// Author: Kayyleb
// Created: 2026-12-22
// License: GPL-3.0-or-later

import QtQuick
import QtTest

Item {
    Main {
        id: app
        pollInterval: 50
        retryInterval: 300
        // The fake systemctl writes a status line as soon as it is called; only the test that
        // wants it reads that file.
        readonly property string fakeStatus: Qt.resolvedUrl("status").toString().replace("file://", "")
        statusFile: "/nonexistent"
        // Not Qt.exit(): the suite has to go on.
        exitReady: -1
        property bool opened: false
        onReady: opened = true

        TestCase {
            name: "Browser"
            when: windowShown
            parent: app.contentItem

            SignalSpy {
                id: commands
                target: app
                signalName: "commandRun"
            }

            function find(item, name) {
                if (item.objectName === name)
                    return item;
                for (const kid of item.children) {
                    const found = find(kid, name);
                    if (found)
                        return found;
                }
                return null;
            }

            function init() {
                app.statusFile = "/nonexistent";
                wait(100);
                app.handled = "";
                app.problem = "";
                app.step = "prepare";
                app.percent = -1;
                app.opened = false;
                commands.clear();
            }

            function test_progress_data() {
                return [
                    { tag: "prepare", line: "r1 prepare", text: "Starting…", value: 0, unknown: true },
                    { tag: "wait", line: "r1 wait", text: "Waiting for another update to finish…", value: 0, unknown: true },
                    { tag: "download", line: "r1 download 42\n", text: "Downloading… 42%", value: 42, unknown: false },
                    { tag: "install", line: "r1 install 7", text: "Installing… 7%", value: 7, unknown: false },
                    { tag: "too much", line: "r1 install 700", text: "Installing… 100%", value: 100, unknown: false },
                    { tag: "not a number", line: "r1 install x", text: "Installing…", value: 0, unknown: true }
                ];
            }
            function test_progress(row) {
                app.take(row.line);
                compare(find(app.contentItem, "progressText").text, row.text);
                const bar = find(app.contentItem, "progress");
                compare(bar.value, row.value);
                compare(bar.indeterminate, row.unknown);
                verify(bar.visible);
                verify(!find(app.contentItem, "retryButton").visible);
            }

            function test_problem_data() {
                return [
                    { tag: "offline", heading: "Connect to the internet", network: true },
                    { tag: "server", heading: "Brave's download didn't work", network: true },
                    { tag: "space", heading: "Not enough free space", network: false },
                    { tag: "pending", heading: "An update didn't finish", network: false },
                    { tag: "install", heading: "Brave Origin wasn't installed", network: false },
                    { tag: "somethingnew", heading: "Brave Origin wasn't installed", network: false }
                ];
            }
            function test_problem(row) {
                app.take("r1 failed " + row.tag);
                compare(find(app.contentItem, "heading").text, row.heading);
                verify(find(app.contentItem, "explanation").text.length > 20);
                verify(!find(app.contentItem, "progress").visible);
                verify(find(app.contentItem, "retryButton").visible);
                compare(find(app.contentItem, "networkButton").visible, row.network);
                verify(!app.opened);
            }

            function test_done() {
                app.take("r1 install 90");
                app.take("r1 done");
                verify(app.opened);
            }

            function test_old_result_is_ignored() {
                app.handled = "old";
                for (const line of ["old done", "old failed space", "old install 50", "", "garbage"])
                    app.take(line);
                verify(!app.opened);
                compare(app.problem, "");
                compare(app.step, "prepare");
                app.take("new done");
                verify(app.opened);
            }

            function test_retry_button() {
                app.take("r1 failed server");
                mouseClick(find(app.contentItem, "retryButton"));
                compare(commands.count, 1);
                compare(commands.signalArguments[0][0], "systemctl start --no-block vesper-browser-install.service");
                compare(app.problem, "");
                app.take("r1 failed server");
                compare(app.problem, "", "the run already handled must not come back");
                app.take("r2 download 5");
                compare(app.percent, 5);
            }

            // Offline it tries again by itself, and says "offline" until something arrives.
            function test_offline_tries_again() {
                app.take("r1 failed offline");
                tryVerify(() => commands.count >= 2, 3000);
                app.take("r2 prepare");
                compare(app.problem, "offline");
                app.take("r2 download 1");
                compare(app.problem, "");
                const count = commands.count;
                wait(700);
                compare(commands.count, count, "it must stop trying once it works");
            }

            // Try Again pressed while a run started by the timer is still going: systemctl joins
            // that run, so what it says must count.
            function test_try_again_during_a_run_data() {
                return [
                    { tag: "fails again", line: "r2 failed offline", problem: "offline", opened: false },
                    { tag: "works", line: "r2 done", problem: "", opened: true }
                ];
            }
            function test_try_again_during_a_run(row) {
                app.take("r1 failed offline");
                app.take("r2 prepare");
                app.retry();
                app.take("r2 prepare");
                compare(app.problem, "");
                app.take(row.line);
                compare(app.problem, row.problem);
                compare(app.opened, row.opened);
            }

            // The timer comes round while a slow run is still going, which then succeeds.
            function test_timer_during_a_slow_run() {
                app.take("r1 failed offline");
                app.take("r2 prepare");
                app.start();
                app.take("r2 download 5");
                compare(app.problem, "");
                compare(app.percent, 5);
                app.take("r2 done");
                verify(app.opened);
            }

            // Other problems wait for the button.
            function test_other_problems_do_not_retry() {
                app.take("r1 failed space");
                wait(700);
                compare(commands.count, 0);
            }

            function test_reads_the_file_the_service_writes() {
                app.statusFile = app.fakeStatus;
                app.start();
                tryCompare(app, "percent", 33, 5000);
                compare(app.step, "download");
            }
        }
    }
}
