// Ask.qml
//
// One question to the AI on this computer, for the launcher: whether AI is on, the question, and its
// answer as it is written. It talks to org.vesper.Ask (vesper-ai-ask, in the package vesper-ai; what its
// calls mean is said there). Nothing is kept: the answer is gone when it is forgotten here.
//
// Author: Kayyleb
// Created: 2026-12-30
// License: GPL-3.0-or-later

import QtQuick

import org.kde.plasma.workspace.dbus as DBus

QtObject {
    id: asker

    // Has this person switched AI on? As of the last look().
    property bool available: false
    // What was asked, or "".
    property string question: ""
    property string text: ""
    // waiting, answering, done, cut or failed; why it failed.
    property string progress: ""
    property string reason: ""
    readonly property bool busy: progress === "waiting" || progress === "answering"
    // Waiting for longer than an answer takes with the model loaded.
    property bool slow: false

    // The question's name, for the service. A reply for another one comes too late.
    property string name: ""
    property int count: 0
    property int place: 0
    // Held until they are answered, or they would be thrown away with their answers.
    property var calls: []

    readonly property Timer patience: Timer {
        interval: 10000
        running: asker.progress === "waiting"
        onTriggered: asker.slow = true
    }

    // done(reply) is called with the answer, or with an error.
    function call(message, done) {
        const reply = DBus.SessionBus.asyncCall(message);
        calls.push(reply);
        let handled = false;
        const finish = () => {
            if (handled) {
                return;
            }
            handled = true;
            calls.splice(calls.indexOf(reply), 1);
            done(reply);
        };
        reply.finished.connect(finish);
        if (reply.isFinished) {
            finish();
        }
    }

    function tell(member, signature, values, done) {
        call({ service: "org.vesper.Ask", path: "/org/vesper/Ask", iface: "org.vesper.Ask1", member: member,
               arguments: values, signature: signature }, done);
    }

    // The module wraps some values as { value: x }.
    function unwrap(value) {
        while (value !== null && typeof value === "object" && "value" in value) {
            value = value.value;
        }
        return value;
    }

    // AI is on when systemd listens for questions. This starts nothing.
    function look() {
        call({
            service: "org.freedesktop.systemd1",
            path: "/org/freedesktop/systemd1/unit/vesper_2dai_2esocket",
            iface: "org.freedesktop.DBus.Properties",
            member: "Get",
            arguments: ["org.freedesktop.systemd1.Unit", "ActiveState"],
            signature: "(ss)",
        }, reply => available = !reply.isError && unwrap(reply.value) === "active");
    }

    // again: the service was just ending when it was asked.
    function ask(what, again = false) {
        forget();
        question = what;
        progress = "waiting";
        count += 1;
        const mine = name = Date.now().toString(36) + "-" + count;
        const asked = Date.now();
        tell("Ask", "(ss)", [mine, what], reply => {
            if (mine !== name) {
                return;
            }
            if (reply.isError && !again && Date.now() - asked < 5000) {
                progress = "";
                ask(what, true);
            } else if (reply.isError) {
                fail("failed");
            } else {
                read(mine, !again);
            }
        });
    }

    // Asks for what is new, again and again. The service answers when there is something, or after 10 seconds.
    // first: nothing has come for this question yet, and it wasn't asked twice.
    function read(mine, first = false) {
        tell("Read", "(su)", [mine, place], reply => {
            if (mine !== name) {
                return;
            }
            const found = reply.isError ? null : reply.values;
            if (!found || found.length !== 4) {
                fail(text === "" ? "failed" : "broken");
                return;
            }
            const [more, next, now, why] = Array.from(found, unwrap);
            text += more;
            place = next;
            if (why === "gone" && first) {
                progress = "";  // Nothing to stop there, and nothing to say.
                ask(question, true);
            } else if (now === "failed") {
                // "gone": the service was ended with everything it knew, as when AI is switched off.
                fail(why !== "gone" ? why : text === "" ? "off" : "broken");
            } else if (now === "done" && text === "") {
                fail("failed");
            } else {
                progress = now;
                if (busy) {
                    read(mine);
                }
            }
        });
    }

    function fail(why) {
        reason = why;
        progress = "failed";
    }

    // Ends the question, wherever it is.
    function forget() {
        if (busy) {
            tell("Stop", "(s)", [name], () => {});
        }
        name = question = text = progress = reason = "";
        place = 0;
        slow = false;
    }
}
