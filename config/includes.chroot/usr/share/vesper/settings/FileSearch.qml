// Vesper Settings: the File Search page. It shows which file search the launcher uses
// (Baloo, or Vesper's own, vesper-search), lets the user try Vesper's or go back, and,
// while Vesper's is in use, shows its status and settings over D-Bus (org.vesper.Search1).
// Design: docs/plans/M3-search-daemon.md, "Step 3a design".
//
// Main.qml pushes it from the File Search tile and pops it on back(). The switch runs
// vesper-file-search with fixed command strings through Plasma's "executable" engine;
// folder paths go to D-Bus as arguments, never through a shell. Messages are the page's
// own: no output of the helper or text of the daemon with a path in it is shown.
import QtCore
import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Dialogs as Dialogs
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support
import org.kde.plasma.workspace.dbus as DBus

Kirigami.ScrollablePage {
    id: page

    title: "File Search"

    // Main.qml pops the page; and opens a KDE settings page by id (kcm_baloofile).
    signal back()
    signal openSettingsPage(string id)

    // Set by Main.qml while the page is shown. The window's state is a property of its
    // own so a test can set it.
    property bool current: false
    property bool windowActive: Window.active

    readonly property string service: "org.vesper.Search"
    readonly property string objectPath: "/org/vesper/Search"
    readonly property string iface: "org.vesper.Search1"
    readonly property string helper: "vesper-file-search"

    // Which search the launcher uses: loading, baloo, vesper, both, none or unreadable.
    property string choice: "loading"
    // "vesper" or "baloo" while a switch runs, else "".
    property string switchingTo: ""
    // The last switch's result: { type, text, retry } (retry: the search to switch to again).
    property var switchNote: null

    // Every read and action carries the generation it started in; a reply from an older
    // one (before a switch, Back, a new owner of the name, or a newer read) is dropped.
    property int generation: 0
    // Bumped when the page is left: a switch's result is shown only on the same visit.
    property int visit: 0
    property bool reading: false

    // Vesper's daemon while its search is in use. owner: its unique bus name, "" when it
    // isn't running (ownerKnown says whether that has been read yet).
    property string owner: ""
    property bool ownerKnown: false
    property var status: null
    property var policy: null
    property string policyError: ""
    property string readError: ""
    // The method of the action in flight, "" when none.
    property string action: ""
    // The last action's result: { type, text }.
    property var note: null
    // Turning search off failed or timed out: the index may still be there.
    property bool deleteUnconfirmed: false
    // UnwatchedFolders(), read only when the user asks for it.
    property var unwatched: null

    readonly property bool idle: action === "" && switchingTo === ""
    readonly property string home: {
        const folder = folderFromUrl(StandardPaths.writableLocation(StandardPaths.HomeLocation));
        return folder.path || "";
    }
    readonly property string errorPrefix: "org.vesper.Search1.Error."

    // Status is polled (the daemon sends no signals): often while it works, rarely
    // otherwise, never with search off or in error, and only while the page is shown in
    // the active window.
    readonly property bool polling: current && windowActive && idle && !reading
        && choice === "vesper" && owner !== "" && status !== null
        && status.state !== "off" && status.state !== "error"

    onCurrentChanged: {
        if (current) {
            refresh();
        } else {
            // Left: drop every reply still on its way, and the controls come back
            // enabled on return (an action's outcome is read again then).
            generation++;
            visit++;
            reading = false;
            action = "";
            switchNote = null;
            note = null;
            unwatched = null;
        }
    }
    onWindowActiveChanged: {
        if (windowActive && current && switchingTo === "")
            refresh();
    }

    Keys.onEscapePressed: page.back()

    // --- Reading replies ------------------------------------------------------------

    function isList(v) {
        return v !== null && typeof v === "object" && typeof v.length === "number";
    }

    // The D-Bus module wraps values (in a map, and some top-level ones) as { value: x }.
    function unwrap(v) {
        while (v !== null && typeof v === "object" && !isList(v) && "value" in v)
            v = v.value;
        return v;
    }

    // A list of strings, or null.
    function strings(v) {
        v = unwrap(v);
        if (!isList(v))
            return null;
        const out = [];
        for (let i = 0; i < v.length; i++) {
            const s = unwrap(v[i]);
            if (typeof s !== "string")
                return null;
            out.push(s);
        }
        return out;
    }

    // A count (0 when missing), or null.
    function count(v) {
        v = unwrap(v);
        if (v === undefined)
            return 0;
        return typeof v === "number" && Number.isInteger(v) && v >= 0 ? v : null;
    }

    // A map from a reply, or null.
    function map(v) {
        v = unwrap(v);
        return v !== null && v !== undefined && typeof v === "object" && !isList(v) ? v : null;
    }

    // Status() as plain values, or null for a reply the page doesn't understand.
    function normaliseStatus(raw) {
        const m = map(raw);
        if (!m)
            return null;
        const s = {
            state: unwrap(m.state),
            reason: unwrap(m.reason),
            entries: count(m.entries),
            folders: count(m.folders),
            unwatched: count(m.unwatched),
            onAc: unwrap(m.on_ac),
            idle: unwrap(m.idle)
        };
        if (typeof s.state !== "string" || s.entries === null || s.folders === null || s.unwatched === null)
            return null;
        if (s.reason === undefined)
            s.reason = "";
        if (typeof s.reason !== "string")
            return null;
        s.reason = shownReason(s.reason);
        for (const key of ["onAc", "idle"]) {
            if (s[key] === undefined)
                s[key] = null;
            else if (typeof s[key] !== "boolean")
                return null;
        }
        return s;
    }

    // Policy() as plain values, or null.
    function normalisePolicy(raw) {
        const m = map(raw);
        if (!m)
            return null;
        const p = {
            enabled: unwrap(m.enabled),
            hidden: unwrap(m.hidden),
            rememberOpens: unwrap(m.remember_opens),
            roots: strings(m.roots),
            excludes: strings(m.excludes)
        };
        if (typeof p.enabled !== "boolean" || typeof p.hidden !== "boolean" || typeof p.rememberOpens !== "boolean"
            || p.roots === null || p.excludes === null)
            return null;
        return p;
    }

    // A folder as the user sees it: ~ for the home folder and what is under it. The token
    // from Policy() is kept as is, to be passed back.
    function label(token) {
        if (home !== "" && home !== "/" && (token === home || token.startsWith(home + "/")))
            return "~" + token.slice(home.length);
        return token;
    }

    // Rows of a folder list; member removes one (RemoveRoot or RemoveExclude).
    function rows(tokens, member) {
        return (tokens || []).map(t => ({ token: t, label: label(t), member: member }));
    }

    // The folder a dialog returned: only a local file: URL (empty host, no query or
    // fragment) with an absolute path, percent-decoded once. { path } or { error }.
    function folderFromUrl(url) {
        const text = String(url);
        const local = "Choose a folder on this computer.";
        if (!text.startsWith("file://"))
            return { error: local };
        const rest = text.slice("file://".length);
        if (!rest.startsWith("/") || rest.includes("?") || rest.includes("#"))
            return { error: local };
        let path;
        try {
            path = decodeURIComponent(rest);
        } catch (e) {
            return { error: "That folder's name can't be used here (it isn't valid UTF-8)." };
        }
        if (!path.startsWith("/") || path.includes("\u0000"))
            return { error: local };
        return { path: path };
    }

    function plural(n, one, many) {
        return Number(n).toLocaleString(Qt.locale(), "f", 0) + " " + (n === 1 ? one : many);
    }

    function statusText(s) {
        switch (s.state) {
        case "starting":
            return "Starting";
        case "indexing":
            return "Indexing";
        case "waiting": {
            const why = [];
            if (s.onAc === false)
                why.push("the computer is on battery");
            if (s.idle === false)
                why.push("you're using the computer");
            return why.length ? "Waiting to index, because " + why.join(" and ") : "Waiting to index";
        }
        case "current":
            return "Up to date";
        case "paused":
            return "Paused";
        case "off":
            return "Off";
        case "deleting":
            return "Deleting the index";
        case "busy":
            return "Busy";
        case "error":
            return "Error";
        default:
            return "Unknown";
        }
    }

    // The daemon's reasons (a policy error, why search is off) are its own sentences with
    // no path in them; in case one ever has, anything that looks like a path, or is too
    // long to be one of those sentences, is not shown.
    function shownReason(text) {
        if (text === "" || (text.length <= 200 && !/[\/~\\]/.test(text)))
            return text;
        return "details hidden because they may include a file name; run vesper-search ctl status in a terminal";
    }

    // The message for an error reply, by name. The daemon's own text is not used (only
    // a policy error's reason is shown, which has no path in it).
    function errorText(reply, member, on) {
        const name = reply.error.name;
        switch (name) {
        case errorPrefix + "NotRunning":
            return "File search is off, so that can't be done now.";
        case errorPrefix + "PolicyError":
            return "Vesper's search settings have an error. Reset them to fix it.";
        case errorPrefix + "NotAbsolute":
            return "That folder can't be used: it needs a full path.";
        case errorPrefix + "SystemFolder":
            return "That's a system folder, which can't be searched.";
        case errorPrefix + "NotAFolder":
            return "That isn't a folder, or it no longer exists.";
        case "org.freedesktop.DBus.Error.NoReply":
        case "org.freedesktop.DBus.Error.Timeout":
            return "Vesper's search didn't answer in time, so the change may or may not have been made.";
        case "org.freedesktop.DBus.Error.ServiceUnknown":
        case "org.freedesktop.DBus.Error.NameHasNoOwner":
            return member === "Status" ? "Vesper's search couldn't be started." : "Vesper's search isn't running.";
        case errorPrefix + "Failed":
            if (member === "SetEnabled" && on === false)
                return "Couldn't delete the index.";
            if (member === "ForgetOpens")
                return "Couldn't forget the opened files.";
            return "Vesper's search couldn't do that.";
        default:
            if (member === "Status" && name.startsWith("org.freedesktop.DBus.Error.Spawn."))
                return "Vesper's search couldn't be started.";
            return "Couldn't change the setting.";
        }
    }

    function readErrorText(reply) {
        const name = reply.error.name;
        if (name === "org.freedesktop.DBus.Error.NoReply" || name === "org.freedesktop.DBus.Error.Timeout")
            return "Vesper's search isn't answering.";
        if (name === errorPrefix + "NotRunning")
            return "File search is off.";
        return "Couldn't read Vesper's search status.";
    }

    // --- D-Bus ------------------------------------------------------------------------

    // Replies still on their way, kept so they aren't collected before they finish.
    property var inFlight: []

    // Sends msg; done(reply) runs only if the generation is still gen.
    function send(msg, gen, done) {
        const reply = DBus.SessionBus.asyncCall(msg);
        inFlight.push(reply);
        let handled = false;
        const finish = () => {
            if (handled)
                return;
            handled = true;
            inFlight.splice(inFlight.indexOf(reply), 1);
            if (gen === generation)
                done(reply);
        };
        reply.finished.connect(finish);
        if (reply.isFinished)
            finish();
    }

    // A call to Vesper's daemon, at the unique name (reads) or the well-known name
    // (actions, which may start it). One argument is sent with a signature of "(s)" or
    // "(b)": the module encodes the whole argument list against it.
    function call(target, member, args, signature, gen, done) {
        const msg = { service: target, path: objectPath, iface: iface, member: member };
        if (args !== undefined) {
            msg.arguments = args;
            msg.signature = signature;
        }
        send(msg, gen, done);
    }

    function gone(reply) {
        const name = reply.error.name;
        return name === "org.freedesktop.DBus.Error.ServiceUnknown" || name === "org.freedesktop.DBus.Error.NameHasNoOwner";
    }

    function clearDaemon() {
        owner = "";
        ownerKnown = false;
        status = null;
        policy = null;
        policyError = "";
        readError = "";
        unwatched = null;
    }

    // From the start: the helper, then (for Vesper's search) the owner, Policy and Status.
    function refresh() {
        generation++;
        reading = true;
        runHelper(helper);
    }

    function helperRead(code, out) {
        const said = String(out || "").trim();
        choice = code === 0 && ["baloo", "vesper", "both", "none"].includes(said) ? said : "unreadable";
        if (choice === "vesper") {
            readOwner(false);
        } else {
            // No Search1 call unless Vesper's search is confirmed in use.
            reading = false;
            clearDaemon();
        }
    }

    // Reads never start the daemon: they go to the name's current owner, so a read that
    // races the daemon stopping fails instead of starting a new one.
    function readOwner(again) {
        const gen = generation;
        reading = true;
        send({
            service: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            iface: "org.freedesktop.DBus",
            member: "GetNameOwner",
            arguments: [service],
            signature: "(s)"
        }, gen, reply => {
            if (reply.isError) {
                if (reply.error.name === "org.freedesktop.DBus.Error.NameHasNoOwner") {
                    clearDaemon();
                    ownerKnown = true;
                } else {
                    readError = "Couldn't reach Vesper's search.";
                }
                reading = false;
                return;
            }
            const name = unwrap(reply.value);
            if (typeof name !== "string" || !name.startsWith(":")) {
                readError = "Vesper's search sent a reply this page doesn't understand.";
                reading = false;
                return;
            }
            if (owner !== "" && name !== owner) {
                // A new daemon: what the old one sent no longer counts.
                generation++;
                status = null;
                policy = null;
                policyError = "";
                unwatched = null;
            }
            owner = name;
            ownerKnown = true;
            readPolicy(again);
        });
    }

    // After a read found the owner gone: once more from the owner, then stop.
    function lost(again) {
        if (again) {
            clearDaemon();
            ownerKnown = true;
            reading = false;
        } else {
            readOwner(true);
        }
    }

    function readPolicy(again) {
        const gen = generation;
        call(owner, "Policy", undefined, "", gen, reply => {
            if (reply.isError) {
                if (gone(reply))
                    return lost(again);
                policy = null;
                if (reply.error.name === errorPrefix + "PolicyError") {
                    policyError = shownReason(reply.error.message || "unknown error");
                } else {
                    policyError = "";
                    readError = readErrorText(reply);
                }
            } else {
                const p = normalisePolicy(reply.value);
                policyError = "";
                if (p) {
                    policy = p;
                    readError = "";
                } else {
                    policy = null;
                    readError = "Vesper's search sent a reply this page doesn't understand.";
                }
            }
            readStatus(again);
        });
    }

    function readStatus(again) {
        const gen = generation;
        reading = true;
        call(owner, "Status", undefined, "", gen, reply => {
            if (reply.isError) {
                if (gone(reply))
                    return lost(again);
                readError = readErrorText(reply);
            } else {
                const s = normaliseStatus(reply.value);
                if (s) {
                    status = s;
                    if (policy || policyError)
                        readError = "";
                } else {
                    readError = "Vesper's search sent a reply this page doesn't understand.";
                }
            }
            reading = false;
        });
    }

    function poll() {
        generation++;
        readStatus(false);
    }

    // Reads the daemon again after an action, from the owner.
    function reread() {
        generation++;
        readOwner(false);
    }

    // A user action, at the well-known name (it may start the daemon). Controls are
    // disabled until it replies; then the result is shown and everything read again.
    function act(member, args, signature, done) {
        if (!idle)
            return;
        generation++;
        reading = false;
        action = member;
        note = null;
        call(service, member, args, signature, generation, reply => {
            action = "";
            done(reply);
            reread();
        });
    }

    function simple(member, ok) {
        act(member, undefined, "", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) }
                                 : ok ? { type: Kirigami.MessageType.Positive, text: ok } : null;
        });
    }

    function setEnabled(on) {
        act("SetEnabled", [on], "(b)", reply => {
            if (reply.isError) {
                note = { type: Kirigami.MessageType.Error, text: errorText(reply, "SetEnabled", on) };
                // A failed or unanswered turn-off may have left the index: a second
                // SetEnabled(false) deletes it.
                if (!on)
                    deleteUnconfirmed = true;
            } else {
                note = on ? null : { type: Kirigami.MessageType.Positive, text: "File search is off, and its index is deleted." };
                if (!on)
                    deleteUnconfirmed = false;
            }
        });
    }

    function setFlag(member, on, offText) {
        act(member, [on], "(b)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) }
                                 : !on && offText ? { type: Kirigami.MessageType.Information, text: offText } : null;
        });
    }

    function editFolder(member, path) {
        act(member, [path], "(s)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) } : null;
        });
    }

    // From the folder dialog: AddRoot or AddExclude.
    function addFolder(member, url) {
        const folder = folderFromUrl(url);
        if (folder.error) {
            note = { type: Kirigami.MessageType.Error, text: folder.error };
            return;
        }
        editFolder(member, folder.path);
    }

    // Starts the daemon: one Status call at the well-known name.
    function start() {
        simple("Status", "");
    }

    function showUnwatched() {
        if (!idle || owner === "")
            return;
        const gen = generation;
        call(owner, "UnwatchedFolders", undefined, "", gen, reply => {
            if (reply.isError) {
                note = { type: Kirigami.MessageType.Error, text: readErrorText(reply) };
                return;
            }
            const list = strings(reply.value);
            if (list === null)
                note = { type: Kirigami.MessageType.Error, text: "Vesper's search sent a reply this page doesn't understand." };
            else
                unwatched = list;
        });
    }

    // --- The switch -----------------------------------------------------------------

    // Command -> generation it was started in, and the generation that wants its result.
    // The engine runs one process per command string at a time.
    property var helperRuns: ({})
    property var helperWants: ({})

    function runHelper(command) {
        helperWants[command] = generation;
        if (command in helperRuns)
            return;  // Still running; looked at again when it finishes.
        helperRuns[command] = generation;
        helperSource.connectSource(command);
    }

    function helperDone(command, code, out) {
        const ran = helperRuns[command];
        delete helperRuns[command];
        if (command !== helper)
            return switched(command.slice(helper.length + 1), code);
        if (helperWants[command] !== generation)
            return;
        if (ran !== generation) {
            // Started for an older read: run it again for this one.
            Qt.callLater(() => runHelper(command));
            return;
        }
        helperRead(code, out);
    }

    function useSearch(which) {
        if (!idle)
            return;
        // Stops polling and drops every read in flight.
        generation++;
        reading = false;
        switchNote = null;
        note = null;
        switchingTo = which;
        const v = visit;
        helperVisit = v;
        runHelper(helper + " " + which);
    }
    property int helperVisit: 0

    function switched(which, code) {
        switchingTo = "";
        if (helperVisit === visit) {
            const vesper = which === "vesper";
            if (code === 0)
                switchNote = null;
            else if (code === 3)
                switchNote = {
                    type: Kirigami.MessageType.Warning,
                    text: vesper ? "The launcher now uses Vesper's search, but its service couldn't be started."
                                 : "The launcher uses Baloo again, but Vesper's search couldn't be stopped.",
                    retry: which
                };
            else if (code === 4)
                switchNote = { type: Kirigami.MessageType.Error, text: "Another switch is in progress. Try again in a moment." };
            else
                switchNote = { type: Kirigami.MessageType.Error, text: "Couldn't switch the launcher's file search." };
        }
        if (current) {
            refresh();
            // The button pressed is gone; focus the one in its place.
            Qt.callLater(focusChoice);
        }
    }

    function focusChoice() {
        for (const button of [useVesper, useBaloo, tryAgain]) {
            if (button.visible) {
                button.forceActiveFocus();
                return;
            }
        }
        backButton.forceActiveFocus();
    }

    function focusBack() {
        backButton.forceActiveFocus();
    }

    P5Support.DataSource {
        id: helperSource
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            page.helperDone(source, data["exit code"], data["stdout"]);
        }
    }

    // --- Dialogs ----------------------------------------------------------------------

    function confirm(title, text, okText, run) {
        confirmDialog.title = title;
        confirmDialog.subtitle = text;
        confirmDialog.okText = okText;
        confirmDialog.run = run;
        confirmDialog.open();
    }

    Kirigami.PromptDialog {
        id: confirmDialog
        property string okText: "OK"
        property var run: null
        standardButtons: QQC2.Dialog.NoButton
        // Set here: Kirigami 6.13's defaults for these name its own enum before it exists
        // and log a TypeError each time the dialog is made.
        dialogType: 4  // PromptDialog.None
        iconName: ""
        customFooterActions: [
            Kirigami.Action {
                text: confirmDialog.okText
                onTriggered: {
                    const run = confirmDialog.run;
                    confirmDialog.close();
                    if (run)
                        run();
                }
            },
            Kirigami.Action {
                text: "Cancel"
                onTriggered: confirmDialog.close()
            }
        ]
    }

    Dialogs.FolderDialog {
        id: folderDialog
        property string member: "AddRoot"
        currentFolder: StandardPaths.writableLocation(StandardPaths.HomeLocation)
        onAccepted: page.addFolder(member, selectedFolder)
    }

    function chooseFolder(member, title) {
        folderDialog.member = member;
        folderDialog.title = title;
        folderDialog.open();
    }

    // --- The page ---------------------------------------------------------------------

    header: QQC2.ToolBar {
        contentItem: RowLayout {
            QQC2.ToolButton {
                id: backButton
                text: "Back"
                icon.name: "go-previous"
                display: QQC2.AbstractButton.TextBesideIcon
                onClicked: page.back()
                Keys.onReturnPressed: page.back()
                Keys.onEnterPressed: page.back()
            }
            Kirigami.Heading {
                text: page.title
                level: 2
                Layout.fillWidth: true
            }
        }
    }

    ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        // Which search the launcher uses.
        Kirigami.Heading {
            text: "Search in the launcher"
            level: 3
        }
        RowLayout {
            spacing: Kirigami.Units.smallSpacing
            QQC2.BusyIndicator {
                visible: page.choice === "loading" || page.switchingTo !== ""
                running: visible
                Layout.preferredWidth: Kirigami.Units.iconSizes.medium
                Layout.preferredHeight: Kirigami.Units.iconSizes.medium
            }
            QQC2.Label {
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: {
                    if (page.switchingTo === "vesper")
                        return "Switching to Vesper's search…";
                    if (page.switchingTo === "baloo")
                        return "Switching to Baloo…";
                    switch (page.choice) {
                    case "loading":
                        return "Checking which file search the launcher uses…";
                    case "baloo":
                        return "The launcher finds files with Baloo, KDE's file search.";
                    case "vesper":
                        return "The launcher finds files with Vesper's own search.";
                    case "both":
                        return "Both Baloo and Vesper's search are on, so files can show twice in the launcher. Choose one.";
                    case "none":
                        return "No file search is on, so the launcher finds no files. Choose one.";
                    default:
                        return "Couldn't tell which file search the launcher uses.";
                    }
                }
            }
        }
        QQC2.Label {
            visible: ["baloo", "both", "none"].includes(page.choice)
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            text: "Trying Vesper's search indexes the names of the files in your home folder. "
                + "Baloo's index is kept. If you go back to Baloo, Vesper's index stays until "
                + "you turn file search off on this page."
        }
        RowLayout {
            spacing: Kirigami.Units.smallSpacing
            QQC2.Button {
                id: useVesper
                visible: ["baloo", "both", "none"].includes(page.choice)
                enabled: page.idle
                text: "Use Vesper's Search"
                onClicked: page.useSearch("vesper")
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
            QQC2.Button {
                id: useBaloo
                visible: ["vesper", "both", "none"].includes(page.choice)
                enabled: page.idle
                text: "Use Baloo"
                onClicked: page.useSearch("baloo")
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
            QQC2.Button {
                id: tryAgain
                visible: page.choice === "unreadable"
                enabled: page.idle
                text: "Try Again"
                onClicked: page.refresh()
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
        }
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: page.switchNote !== null
            type: page.switchNote ? page.switchNote.type : Kirigami.MessageType.Information
            text: page.switchNote ? page.switchNote.text : ""
            actions: [
                Kirigami.Action {
                    text: "Retry"
                    visible: !!(page.switchNote && page.switchNote.retry)
                    enabled: page.idle
                    onTriggered: page.useSearch(page.switchNote.retry)
                }
            ]
        }

        // While Baloo is in use: no call to Vesper's daemon.
        QQC2.Label {
            visible: ["baloo", "both", "none"].includes(page.choice)
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            text: "On Vesper, Baloo indexes file names only. You can change that in Baloo's settings."
        }
        QQC2.Button {
            visible: ["baloo", "both", "none"].includes(page.choice)
            text: "Baloo Settings…"
            icon.name: "preferences-desktop-baloo"
            onClicked: page.openSettingsPage("kcm_baloofile")
            Keys.onReturnPressed: clicked()
            Keys.onEnterPressed: clicked()
        }

        // While Vesper's search is in use.
        ColumnLayout {
            visible: page.choice === "vesper" && page.switchingTo === ""
            Layout.fillWidth: true
            spacing: Kirigami.Units.largeSpacing

            Kirigami.Separator {
                Layout.fillWidth: true
            }
            Kirigami.Heading {
                text: "Vesper's search"
                level: 3
            }
            QQC2.Label {
                visible: !page.ownerKnown && page.readError === ""
                text: "Checking…"
            }
            QQC2.Label {
                visible: page.ownerKnown && page.owner === ""
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: "Vesper's search isn't running. It starts with your next search in the launcher, or now."
            }
            QQC2.Button {
                visible: page.ownerKnown && page.owner === ""
                enabled: page.idle
                text: "Start"
                onClicked: page.start()
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: page.readError !== ""
                type: Kirigami.MessageType.Error
                text: page.readError
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: page.note !== null
                type: page.note ? page.note.type : Kirigami.MessageType.Information
                text: page.note ? page.note.text : ""
            }
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: page.deleteUnconfirmed
                type: Kirigami.MessageType.Warning
                text: "The index may not have been deleted."
                actions: [
                    Kirigami.Action {
                        text: "Retry Deleting the Index"
                        enabled: page.idle
                        onTriggered: page.setEnabled(false)
                    }
                ]
            }

            // The search settings file has an error: its reason, and only Reset.
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: page.policyError !== ""
                type: Kirigami.MessageType.Error
                text: "Vesper's search settings have an error (" + page.policyError + "). Resetting them to defaults fixes it."
            }

            // Status.
            QQC2.Label {
                visible: page.status !== null && page.policyError === ""
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                text: {
                    const s = page.status;
                    if (!s)
                        return "";
                    let line = "Status: " + page.statusText(s);
                    if (s.reason !== "")
                        line += " (" + s.reason + ")";
                    return line;
                }
            }
            QQC2.Label {
                visible: page.status !== null && page.policyError === ""
                    && !["off", "deleting", "error"].includes(page.status.state)
                text: page.status ? page.plural(page.status.entries, "item", "items") + ", including "
                    + page.plural(page.status.folders, "folder", "folders") : ""
            }

            ColumnLayout {
                visible: page.policy !== null && page.policyError === ""
                Layout.fillWidth: true
                spacing: Kirigami.Units.largeSpacing

                // Writes only from the user's toggles, never from a value read: each
                // switch shows the policy again after a toggle, until the reply says.
                QQC2.Switch {
                    id: enabledSwitch
                    text: "File search"
                    enabled: page.idle
                    checked: page.policy ? page.policy.enabled : false
                    onToggled: {
                        const on = checked;
                        checked = Qt.binding(() => page.policy ? page.policy.enabled : false);
                        if (on)
                            page.setEnabled(true);
                        else
                            page.confirm("Turn off file search?",
                                         "Turning it off deletes Vesper's index of your files. The launcher finds no files until it is back on.",
                                         "Turn Off", () => page.setEnabled(false));
                    }
                }

                Kirigami.Heading {
                    text: "Folders"
                    level: 4
                }
                Repeater {
                    model: page.policy ? page.rows(page.policy.roots, "RemoveRoot") : []
                    delegate: folderRow
                }
                QQC2.Label {
                    visible: page.policy !== null && page.policy.roots.length === 0
                    text: "No folders"
                }
                QQC2.Button {
                    text: "Add…"
                    icon.name: "list-add"
                    enabled: page.idle
                    Accessible.name: "Add a folder to search"
                    onClicked: page.chooseFolder("AddRoot", "Add a Folder to Search")
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                }

                Kirigami.Heading {
                    text: "Skipped folders"
                    level: 4
                }
                Repeater {
                    model: page.policy ? page.rows(page.policy.excludes, "RemoveExclude") : []
                    delegate: folderRow
                }
                QQC2.Label {
                    visible: page.policy !== null && page.policy.excludes.length === 0
                    text: "No skipped folders"
                }
                QQC2.Button {
                    text: "Add…"
                    icon.name: "list-add"
                    enabled: page.idle
                    Accessible.name: "Add a folder to skip"
                    onClicked: page.chooseFolder("AddExclude", "Add a Folder to Skip")
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                }

                Kirigami.Heading {
                    text: "Options"
                    level: 4
                }
                QQC2.Switch {
                    text: "Include hidden files and folders"
                    enabled: page.idle
                    checked: page.policy ? page.policy.hidden : false
                    onToggled: {
                        const on = checked;
                        checked = Qt.binding(() => page.policy ? page.policy.hidden : false);
                        page.setFlag("SetHidden", on, "");
                    }
                }
                QQC2.Switch {
                    text: "Rank files you open higher"
                    enabled: page.idle
                    checked: page.policy ? page.policy.rememberOpens : false
                    onToggled: {
                        const on = checked;
                        checked = Qt.binding(() => page.policy ? page.policy.rememberOpens : false);
                        page.setFlag("SetRememberOpens", on,
                                     "Files you open no longer change the ranking. The list of opened files is being cleared.");
                    }
                }
                QQC2.Button {
                    visible: page.policy !== null && page.policy.rememberOpens
                    enabled: page.idle
                    text: "Forget Opened Files…"
                    onClicked: page.confirm("Forget opened files?",
                                            "Search no longer ranks the files you opened higher, until you open them again.",
                                            "Forget", () => page.simple("ForgetOpens", "Opened files forgotten."))
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                }

                // Indexing. These queue a command: the status shows the result.
                RowLayout {
                    visible: page.policy !== null && page.policy.enabled && page.status !== null
                        && !["off", "deleting", "error"].includes(page.status.state)
                    spacing: Kirigami.Units.smallSpacing
                    QQC2.Button {
                        readonly property bool paused: page.status !== null && page.status.state === "paused"
                        enabled: page.idle
                        text: paused ? "Resume" : "Pause"
                        onClicked: paused ? page.simple("Resume", "Resume requested.") : page.simple("Pause", "Pause requested.")
                        Keys.onReturnPressed: clicked()
                        Keys.onEnterPressed: clicked()
                    }
                    QQC2.Button {
                        enabled: page.idle
                        text: "Rescan Now"
                        onClicked: page.simple("Reindex", "Rescan requested.")
                        Keys.onReturnPressed: clicked()
                        Keys.onEnterPressed: clicked()
                    }
                }

                // Some folders couldn't be watched (often the system's watch limit).
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: page.status !== null && page.status.unwatched > 0
                    type: Kirigami.MessageType.Information
                    text: "Changes may be picked up late: " + (page.status ? page.plural(page.status.unwatched, "folder", "folders") : "")
                        + " couldn't be watched, often because of the system's limit on watched folders."
                    actions: [
                        Kirigami.Action {
                            text: page.unwatched === null ? "Show Folders" : "Hide Folders"
                            enabled: page.idle
                            onTriggered: page.unwatched === null ? page.showUnwatched() : page.unwatched = null
                        }
                    ]
                }
                Repeater {
                    model: page.unwatched || []
                    delegate: QQC2.Label {
                        required property string modelData
                        Layout.fillWidth: true
                        elide: Text.ElideMiddle
                        text: page.label(modelData)
                    }
                }
            }

            QQC2.Button {
                visible: page.policy !== null || page.policyError !== ""
                enabled: page.idle
                text: "Reset to Defaults…"
                onClicked: page.confirm("Reset file search settings?",
                                        "The folders, skipped folders and options go back to Vesper's defaults.",
                                        "Reset", () => page.simple("ResetPolicy", "Settings reset to defaults."))
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
        }
    }

    // A folder in a list: its label, and Remove with the token Policy() gave.
    Component {
        id: folderRow
        RowLayout {
            required property var modelData
            Layout.fillWidth: true
            QQC2.Label {
                Layout.fillWidth: true
                elide: Text.ElideMiddle
                text: modelData.label
            }
            QQC2.Button {
                text: "Remove"
                icon.name: "list-remove"
                enabled: page.idle
                Accessible.name: "Remove " + modelData.label
                onClicked: page.editFolder(modelData.member, modelData.token)
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
        }
    }

    Timer {
        interval: page.status !== null && ["indexing", "deleting", "starting"].includes(page.status.state) ? 2000 : 10000
        repeat: true
        running: page.polling
        onTriggered: page.poll()
    }
}
