// FileSearch.qml
//
// Vesper Settings: the File Search page. It shows which file search the launcher uses
// (Baloo, or Vesper's own, vesper-search), lets the user try Vesper's or go back, and,
// while Vesper's is in use, shows its status and settings over D-Bus (org.vesper.Search1).
// Design: docs/plans/M3-search-daemon.md, "Step 3a design"; searching inside documents:
// docs/plans/content-search.md, step 5.
//
// Main.qml pushes it from the File Search tile and pops it on back(). The switch runs
// vesper-file-search with fixed command strings through Plasma's "executable" engine;
// folder paths go to D-Bus as arguments, never through a shell. Messages are the page's
// own: no output of the helper or text of the daemon with a path in it is shown.
//
// Author: Kayyleb
// Created: 2026-12-18
// License: GPL-3.0-or-later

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

    // Bound by Main.qml to whether the page is the window's current page, however it got
    // there or left (Back, Escape, Alt+Left). The window's state is a property of its own
    // so a test can set it.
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

    // Every read carries the generation it started in; a reply from an older one (before
    // a switch, Back, a new owner of the name, an action or a newer read) is dropped.
    property int generation: 0
    // Bumped when the page is left: a switch's result is shown only on the same visit.
    property int visit: 0
    property bool reading: false

    // Which search the launcher uses is being read again (from the moment it is asked
    // for, also while that waits for an action to finish), and whether the last read, on
    // this visit, confirmed Vesper's. Vesper's controls work only when it did: after a
    // switch, or a switch elsewhere while the window was away, a stale control must not
    // call the daemon at the well-known name, which would start it again.
    property bool checking: false
    property bool confirmed: false
    // A read asked for while an action was in flight: it runs once the action replies.
    property bool refreshQueued: false
    // An action from a dialog that waits for the read in progress to confirm Vesper's
    // search: { visit, run }.
    property var pending: null
    // After a switch: focus the choice button once the read shows which one is there.
    property bool focusAfterRead: false

    // Vesper's daemon while its search is in use. owner: its unique bus name, "" when it
    // isn't running (ownerKnown says whether that has been read yet).
    property string owner: ""
    property bool ownerKnown: false
    property var status: null
    property var policy: null
    property string policyError: ""
    property string readError: ""
    // The method of the action in flight, "" when none. An action's reply is matched by
    // its own token, not the read generation: a read or a window activation meanwhile
    // doesn't lose it. Leaving the page drops it.
    property string action: ""
    property int actionToken: 0
    // The last action's result: { type, text }.
    property var note: null
    // A turn-off was sent and its success hasn't been seen: the index may still be
    // there. Set when SetEnabled(false) is sent and kept across Back (the page lives as
    // long as the window), cleared only by a SetEnabled reply that succeeded: the latest
    // turn-off, or turning search back on (which retires the retry).
    property bool deleteUnconfirmed: false
    property int deleteToken: 0
    // The same for the text of documents: SetContent(false) was sent, or a switch to Baloo
    // couldn't confirm that it is gone.
    property bool textsUnconfirmed: false
    property int textsToken: 0
    // UnwatchedFolders(), read only when the user asks for it; cleared when the policy
    // changes or no folder is unwatched. A reply counts only for the same token.
    property var unwatched: null
    property int unwatchedToken: 0
    // UnreadDocuments(), in the same way: { files: [{ path, why }], more, unnamed }, and the count
    // it was asked for at.
    property var unread: null
    property int unreadToken: 0
    property int unreadAt: 0

    readonly property bool idle: action === "" && switchingTo === ""
    // Search inside documents: its settings and its state, null while unknown or when the
    // daemon is an older one that can't do it.
    readonly property var documents: policy !== null ? policy.documents : null
    readonly property var documentsStatus: status !== null ? status.documents : null
    // It is off, by itself or with file search, but the daemon says that texts are still there.
    readonly property bool textsLeft: documents !== null && !documentsOn(policy)
        && documentsStatus !== null && documentsStatus.state === "error" && !documentsStatus.counted
    // The types of documents this page has words for. Others (of a newer daemon) are kept.
    readonly property var documentTypes: [
        { name: "text", label: "Text files and code" },
        { name: "office", label: "Word, Excel, PowerPoint and LibreOffice documents" },
        { name: "ebook", label: "EPUB books" },
        { name: "html", label: "Saved web pages" },
        { name: "pdf", label: "PDF documents" }
    ]
    // The note on unwatched folders, and so the list it expands.
    readonly property bool unwatchedShown: status !== null && status.unwatched > 0
    // Some documents can't be found by their text, and this daemon says which.
    readonly property bool unreadShown: documentsOn(policy) && documentsStatus !== null && documentsStatus.unread > 0
    // Vesper's controls: nothing in flight, and Vesper's search confirmed on this visit.
    readonly property bool canAct: idle && confirmed && choice === "vesper"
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
            revalidate();
        } else {
            // Left: drop every reply still on its way, and the controls come back
            // enabled on return (an action's outcome is read again then). A turn-off's
            // outcome is kept (deleteUnconfirmed).
            generation++;
            visit++;
            actionToken++;
            reading = false;
            action = "";
            checking = false;
            confirmed = false;
            refreshQueued = false;
            pending = null;
            focusAfterRead = false;
            switchNote = null;
            note = null;
            clearUnwatched();
        }
    }
    onWindowActiveChanged: {
        if (windowActive && current && switchingTo === "")
            revalidate();
    }

    Keys.onEscapePressed: page.back()
    // Kirigami's own Back (Alt+Left, a mouse's back button) goes the same way as ours.
    onBackRequested: event => {
        event.accepted = true;
        page.back();
    }

    // The page is longer than its window: it follows the keyboard's focus. Not the mouse's:
    // a page that moves under a pressed button loses the click.
    readonly property Item focused: {
        const item = current ? Window.activeFocusItem : null;
        // Of the list of files, all of it: its rows move in it.
        return item && item.parent === unreadList.contentItem ? unreadList : item;
    }
    // What the keyboard focused last. Its control is disabled during its action and has the focus
    // again after it, but then no longer as the keyboard's.
    property Item byKeyboard: null
    onFocusedChanged: {
        // The list only gets it by the keyboard, but doesn't say so.
        if (focused && (focused === unreadList || focused.visualFocus === true))
            byKeyboard = focused;
        else if (focused && focused.focusReason === Qt.MouseFocusReason)
            byKeyboard = null;
        showFocused();
    }
    Connections {
        target: page.flickable
        // Scrolled out of sight by the user: they look at something else now.
        function onContentYChanged() {
            const view = page.flickable;
            if (!page.byKeyboard)
                return;
            const y = page.byKeyboard.mapToItem(view.contentItem, 0, 0).y;
            if (y + page.byKeyboard.height <= view.contentY || y >= view.contentY + view.height)
                page.byKeyboard = null;
        }
        // The last action's result takes some of it.
        function onHeightChanged() {
            page.showFocused();
        }
    }
    function showFocused() {
        if (!focused || focused !== byKeyboard)
            return;
        const all = page.flickable.contentItem;
        for (let item = focused; item; item = item.parent) {
            if (item === all) {
                const margin = Kirigami.Units.largeSpacing;
                const top = focused.mapToItem(all, 0, 0).y - margin;
                const end = top + focused.height + 2 * margin;
                const view = page.flickable;
                if (top < view.contentY)
                    view.contentY = Math.max(view.originY - view.topMargin, top);
                else if (end > view.contentY + view.height)
                    view.contentY = Math.min(end, view.contentHeight + view.bottomMargin) - view.height;
                return;
            }
        }
    }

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
        s.documents = null;
        if (unwrap(m.content) !== undefined) {
            const d = {
                state: unwrap(m.content),
                reason: unwrap(m.content_reason),
                // The daemon gives numbers only while it is on: an error with them isn't one about
                // texts that are left, whatever the settings read before say.
                counted: unwrap(m.content_docs) !== undefined,
                docs: count(m.content_docs),
                pending: count(m.content_pending),
                failed: count(m.content_failed),
                // Those that couldn't be read and have a reason. An older daemon gives only `failed`.
                unread: count(m.content_unread),
                bytes: count(m.content_bytes),
                maxBytes: count(m.content_max_bytes)
            };
            if (d.reason === undefined)
                d.reason = "";
            if (typeof d.state !== "string" || typeof d.reason !== "string"
                || [d.docs, d.pending, d.failed, d.unread, d.bytes, d.maxBytes].includes(null))
                return null;
            d.reason = shownReason(d.reason);
            s.documents = d;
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
        // Older daemons have none of these, or only some: then the section isn't shown.
        p.documents = null;
        p.readsSome = unwrap(m.content) === true;
        if (![m.content, m.content_types, m.content_snippets, m.content_excludes].some(v => unwrap(v) === undefined)) {
            const d = {
                on: unwrap(m.content),
                types: strings(m.content_types),
                snippets: unwrap(m.content_snippets),
                excludes: strings(m.content_excludes)
            };
            if (typeof d.on !== "boolean" || typeof d.snippets !== "boolean" || d.types === null || d.excludes === null)
                return null;
            p.documents = d;
        }
        return p;
    }

    // Whether documents are read with these settings.
    function documentsOn(p) {
        return p !== null && p.enabled && p.documents !== null && p.documents.on;
    }

    // A folder as the user sees it: ~ for the home folder and what is under it. The token
    // from Policy() is kept as is, to be passed back.
    function label(token) {
        if (home !== "" && home !== "/" && (token === home || token.startsWith(home + "/")))
            return "~" + token.slice(home.length);
        return token;
    }

    // Rows of a folder list; member removes one (RemoveRoot, for example).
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

    // " because ..." for a status that waits, or "".
    function waitingFor(s) {
        const why = [];
        if (s.onAc === false)
            why.push("the computer is on battery");
        if (s.idle === false)
            why.push("you're using the computer");
        return why.length ? ", because " + why.join(" and ") : "";
    }

    function documentsText(s) {
        switch (s.documents.state) {
        case "waiting":
            return "Waiting to read documents" + waitingFor(s);
        case "reading":
            return "Reading documents";
        case "current":
            return "Up to date";
        case "full":
            return "Full, so some documents can't be found by their text";
        case "paused":
            return "Paused";
        case "off":
            return "Off";
        case "deleting":
            return "Deleting the text of documents";
        case "error":
            return "Error";
        default:
            return "Unknown";
        }
    }

    // How much is read, how much room it takes, and what isn't.
    function documentsCount(d) {
        const size = n => Qt.locale().formattedDataSize(n, 1);
        const parts = [plural(d.docs, "document", "documents") + ", " + size(d.bytes) + " of " + size(d.maxBytes)];
        if (d.pending > 0)
            parts.push(plural(d.pending, "waits", "wait") + " to be read");
        const unread = Math.max(d.failed, d.unread);
        if (unread > 0)
            parts.push(Number(unread).toLocaleString(Qt.locale(), "f", 0) + " couldn't be read");
        return parts.join(" · ");
    }

    // Why a document couldn't be read, by UnreadDocuments' word for it.
    function unreadReason(why) {
        switch (why) {
        case "locked":
            return "Has a password";
        case "no-text":
            return "No text in it, only pictures perhaps";
        case "too-big":
            return "Too big";
        case "no-room":
            return "No room left for its text";
        case "broken":
            return "The file may be damaged";
        default:
            return "Couldn't be read";
        }
    }

    // What the list leaves out, or "".
    function unreadRest(list) {
        const parts = [];
        if (list.more > 0)
            parts.push("And " + plural(list.more, "more file", "more files") + ".");
        // The index doesn't know which it is, so that it isn't a list of files with secrets.
        if (list.unnamed > 0)
            parts.push(list.unnamed === 1
                ? "1 file isn't named here: it isn't a document after all, has too much in it, uses an encoding that isn't read, or may hold passwords or keys."
                : plural(list.unnamed, "", "files aren't named here: they aren't documents after all, have too much in them, use an encoding that isn't read, or may hold passwords or keys."));
        return parts.join(" ");
    }

    // UnreadDocuments() as plain values, or null.
    function normaliseUnread(raw) {
        const m = map(raw);
        const paths = m ? strings(m.paths) : null;
        const reasons = m ? strings(m.reasons) : null;
        const more = m ? count(m.more) : null;
        const unnamed = m ? count(m.unnamed) : null;
        if (paths === null || reasons === null || paths.length !== reasons.length || more === null || unnamed === null)
            return null;
        return { files: paths.map((path, i) => ({ path: path, why: reasons[i] })), more: more, unnamed: unnamed };
    }

    function statusText(s) {
        switch (s.state) {
        case "starting":
            return "Starting";
        case "indexing":
            return "Indexing";
        case "waiting":
            return "Waiting to index" + waitingFor(s);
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
            return member === "ReadContentNow" ? "Search inside documents is off, so none are read."
                                               : "File search is off, so that can't be done now.";
        case errorPrefix + "PolicyError":
            return "Vesper's search settings have an error. Reset them to fix it.";
        case errorPrefix + "NotAbsolute":
            return "That folder can't be used: it needs a full path.";
        case errorPrefix + "SystemFolder":
            return "That's a system folder, which can't be searched.";
        case errorPrefix + "NotAFolder":
            return "That isn't a folder, or it no longer exists.";
        case errorPrefix + "UnknownType":
            return "Vesper's search can't read that type of document.";
        case "org.freedesktop.DBus.Error.NoReply":
        case "org.freedesktop.DBus.Error.Timeout":
            return "Vesper's search didn't answer in time, so the change may or may not have been made.";
        case "org.freedesktop.DBus.Error.ServiceUnknown":
        case "org.freedesktop.DBus.Error.NameHasNoOwner":
            return member === "Status" ? "Vesper's search couldn't be started." : "Vesper's search isn't running.";
        case errorPrefix + "Failed":
            if (member === "SetEnabled" && on === false)
                return "Couldn't delete the index.";
            if (member === "SetContent" && on === false)
                return "Couldn't delete the text of your documents.";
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

    // Sends msg; done(reply) runs only if the generation is still gen (always for null).
    function send(msg, gen, done) {
        const reply = DBus.SessionBus.asyncCall(msg);
        inFlight.push(reply);
        let handled = false;
        const finish = () => {
            if (handled)
                return;
            handled = true;
            inFlight.splice(inFlight.indexOf(reply), 1);
            if (gen === null || gen === generation)
                done(reply);
        };
        reply.finished.connect(finish);
        if (reply.isFinished)
            finish();
    }

    // A call to Vesper's daemon, at the unique name (reads) or the well-known name
    // (actions, which may start it). One argument is sent with a signature of "(s)" or
    // "(b)", or "(as)" for a list: the module encodes the whole argument list against it.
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
        clearUnwatched();
        clearUnread();
    }

    function clearUnwatched() {
        unwatched = null;
        unwatchedToken++;
    }

    function clearUnread() {
        unread = null;
        unreadToken++;
    }

    // Reads which search the launcher uses again. Vesper's controls stop working at once
    // (before the read even starts) until it confirms Vesper's search; during an action
    // the read waits for its reply, so it sees what the action did.
    function revalidate() {
        confirmed = false;
        checking = true;
        if (action !== "") {
            refreshQueued = true;
            return;
        }
        refresh();
    }

    // From the start: the helper, then (for Vesper's search) the owner, Policy and Status.
    function refresh() {
        generation++;
        reading = true;
        confirmed = false;
        checking = true;
        refreshQueued = false;
        runHelper(helper);
    }

    function helperRead(code, out) {
        const said = String(out || "").trim();
        choice = code === 0 && ["baloo", "vesper", "both", "none"].includes(said) ? said : "unreadable";
        checking = false;
        confirmed = choice === "vesper";
        const waiting = pending;
        pending = null;
        if (choice === "vesper") {
            // An action that waited for this read runs now (and reads everything after
            // it replies); otherwise the daemon is read.
            if (!(waiting && waiting.visit === visit && waiting.run()))
                readOwner(false);
        } else {
            // No Search1 call unless Vesper's search is confirmed in use.
            reading = false;
            clearDaemon();
        }
        if (focusAfterRead) {
            // After a switch: the button pressed is gone; focus the one now in its place.
            focusAfterRead = false;
            Qt.callLater(focusChoice);
        }
    }

    // Runs run() now if Vesper's controls work, or once the read in progress confirms
    // Vesper's search (on the same visit). Otherwise it is dropped: its control was
    // stale. run() returns whether it sent anything.
    function whenConfirmed(run) {
        if (canAct)
            return run();
        if (current && checking && switchingTo === "")
            pending = { visit: visit, run: run };
        return false;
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
                clearUnwatched();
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
                    // The lists were for the old settings.
                    if (JSON.stringify(p) !== JSON.stringify(policy)) {
                        clearUnwatched();
                        clearUnread();
                    }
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
                    if (s.unwatched === 0)
                        clearUnwatched();
                    if (!s.documents || s.documents.unread === 0)
                        clearUnread();
                    // Not under the hands of somebody who goes through the list: when they left it.
                    else if (unread !== null && s.documents.unread !== unreadAt && focused !== unreadList)
                        showUnread();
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

    // A user action, at the well-known name (it may start the daemon). Only while
    // Vesper's search is confirmed on this visit. Controls are disabled until it replies;
    // then the result is shown and everything read again (from the helper, if a read
    // was asked for meanwhile). settle(reply), if given, runs even after Back.
    // Returns whether the call was sent.
    readonly property var policyMembers: ["SetEnabled", "SetHidden", "SetRememberOpens", "AddRoot",
        "AddExclude", "RemoveRoot", "RemoveExclude", "ResetPolicy"]

    function act(member, args, signature, done, settle) {
        if (!canAct)
            return false;
        generation++;  // Drops reads in flight; polling stops until it replies.
        reading = false;
        action = member;
        note = null;
        if (policyMembers.includes(member))
            clearUnwatched();
        const token = ++actionToken;
        call(service, member, args, signature, null, reply => {
            if (settle)
                settle(reply);
            if (token !== actionToken)
                return;  // The page was left.
            action = "";
            done(reply);
            if (switchingTo !== "")
                return;  // The switch reads everything when it ends.
            if (refreshQueued)
                refresh();
            else
                reread();
        });
        return true;
    }

    function simple(member, ok, settle) {
        return act(member, undefined, "", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) }
                                 : ok ? { type: Kirigami.MessageType.Positive, text: ok } : null;
        }, settle);
    }

    function setEnabled(on) {
        if (!canAct)
            return false;
        const token = ++deleteToken;
        // From the moment it is sent: the daemon saves "off" before the index is gone, so
        // a reply never seen (Back, a timeout) leaves the warning and its Retry.
        if (!on)
            deleteUnconfirmed = true;
        return act("SetEnabled", [on], "(b)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, "SetEnabled", on) }
                 : on ? null : { type: Kirigami.MessageType.Positive, text: "File search is off, and its index is deleted." };
        }, reply => {
            // Only the latest SetEnabled counts. A failed one changes nothing: a second
            // SetEnabled(false) deletes the index, and a failed turn-on keeps the warning.
            if (token === deleteToken && !reply.isError)
                deleteUnconfirmed = false;
            // The index took the text of documents with it.
            if (!on && !reply.isError)
                textsUnconfirmed = false;
        });
    }

    // As setEnabled: off is saved first, and the reply says that the texts are gone.
    function setDocuments(on) {
        if (!canAct)
            return false;
        const token = ++textsToken;
        if (!on)
            textsUnconfirmed = true;
        return act("SetContent", [on], "(b)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, "SetContent", on) }
                 : on ? null : { type: Kirigami.MessageType.Positive,
                                 text: "Search inside documents is off, and the copy of their text is deleted." };
        }, reply => {
            if (token === textsToken && !reply.isError)
                textsUnconfirmed = false;
        });
    }

    // Reads documents of this type, or not. What else is chosen stays, also a type this page
    // doesn't know.
    function setDocumentType(name, on) {
        if (documents === null)
            return false;
        const types = documents.types.filter(t => t !== name);
        if (on)
            types.push(name);
        return act("SetContentTypes", [types], "(as)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, "SetContentTypes") } : null;
        });
    }

    function setFlag(member, on, offText) {
        return act(member, [on], "(b)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) }
                                 : !on && offText ? { type: Kirigami.MessageType.Information, text: offText } : null;
        });
    }

    function editFolder(member, path) {
        return act(member, [path], "(s)", reply => {
            note = reply.isError ? { type: Kirigami.MessageType.Error, text: errorText(reply, member) } : null;
        });
    }

    // From the folder dialog: AddRoot, AddExclude or AddContentExclude. The dialog is a window of its own,
    // and the launcher's search may have been switched while it was open: which search
    // is in use is read again first, and the folder is added only if that is Vesper's.
    function addFolder(member, url) {
        if (!current)
            return;
        const folder = folderFromUrl(url);
        if (folder.error) {
            note = { type: Kirigami.MessageType.Error, text: folder.error };
            return;
        }
        if (switchingTo !== "" || action !== "" || choice !== "vesper")
            return;
        revalidate();
        whenConfirmed(() => editFolder(member, folder.path));
    }

    // Starts the daemon: one Status call at the well-known name.
    function start() {
        simple("Status", "");
    }

    function showUnwatched() {
        if (!canAct || owner === "")
            return;
        // Not the read generation: a poll meanwhile doesn't lose it; a policy change does.
        const token = unwatchedToken;
        call(owner, "UnwatchedFolders", undefined, "", null, reply => {
            if (token !== unwatchedToken)
                return;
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

    function showUnread() {
        if (!canAct || owner === "" || documentsStatus === null)
            return;
        const token = ++unreadToken;
        unreadAt = documentsStatus.unread;
        call(owner, "UnreadDocuments", undefined, "", null, reply => {
            if (token !== unreadToken)
                return;
            const list = reply.isError ? null : normaliseUnread(reply.value);
            if (list === null) {
                note = {
                    type: Kirigami.MessageType.Error,
                    text: reply.isError ? readErrorText(reply) : "Vesper's search sent a reply this page doesn't understand."
                };
            } else if (list.files.length === 0 && list.more === 0 && list.unnamed === 0) {
                // The index is being opened or made again.
                if (unread === null)
                    note = { type: Kirigami.MessageType.Information, text: "The list isn't ready yet. Try again in a moment." };
                unread = null;
            } else {
                // A new list starts at its top: back to the file somebody was at, and to where that
                // was in view. (Files may have come in before it.)
                const old = unread !== null ? unread.files : [];
                const was = Math.max(0, unreadList.currentIndex);
                const at = unread !== null ? unreadList.contentY : 0;
                unread = list;
                unreadList.forceLayout();
                const now = was < old.length ? list.files.findIndex(f => f.path === old[was].path) : -1;
                unreadList.currentIndex = now >= 0 ? now : Math.min(was, list.files.length - 1);
                unreadList.contentY = Math.max(0, Math.min(at + (now >= 0 ? now - was : 0) * unreadList.rowHeight,
                                                           unreadList.contentHeight - unreadList.height));
            }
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

    // Also while an action is in flight: the choice stays usable. That action's reply
    // still settles it, but nothing is read until the switch ends.
    function useSearch(which) {
        if (switchingTo !== "")
            return;
        // Stops polling and drops every read in flight; Vesper's controls stop working.
        generation++;
        reading = false;
        confirmed = false;
        pending = null;
        switchNote = null;
        note = null;
        switchingTo = which;
        helperVisit = visit;
        runHelper(helper + " " + which);
    }
    property int helperVisit: 0

    function switched(which, code) {
        switchingTo = "";
        // The helper says 7 if the texts may still be there, whatever else went wrong; with the
        // other codes for Baloo in use they are gone.
        if (which === "baloo" && code === 7)
            textsUnconfirmed = true;
        else if (which === "baloo" && [0, 3, 6].includes(code))
            textsUnconfirmed = false;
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
            else if (code === 6)
                switchNote = {
                    type: Kirigami.MessageType.Warning,
                    text: vesper ? "Vesper's search is selected, but the launcher couldn't be told. It uses it from your next login."
                                 : "Baloo is selected, but the launcher couldn't be told. It uses it from your next login.",
                    retry: which
                };
            else if (code === 7)
                switchNote = {
                    type: Kirigami.MessageType.Warning,
                    text: "The launcher uses Baloo again, but the text of your documents may still be in Vesper's search.",
                    retry: which
                };
            else if (code === 4)
                switchNote = { type: Kirigami.MessageType.Error, text: "Another switch is in progress. Try again in a moment." };
            else if (code === 5)
                switchNote = {
                    type: Kirigami.MessageType.Warning,
                    text: "The switch didn't finish, and the launcher's file search may not be as it was. Try it again.",
                    retry: which
                };
            else
                switchNote = { type: Kirigami.MessageType.Error, text: "Couldn't switch the launcher's file search." };
        }
        if (current) {
            // Focus moves once the read shows which button is there now.
            focusAfterRead = true;
            revalidate();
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

    // What the user agrees to before any document is read.
    readonly property string documentsConsent: "Vesper will read the text of documents in the folders listed on this page (text, "
        + "code, office files, PDFs, EPUB books and saved web pages for now) and keep a copy in an index on this computer, in ~/.local/state/vesper/search.\n\n"
        + "It doesn't read hidden folders or other drives, and it skips key files and files that look like password exports or tokens, "
        + "but it can't recognize every secret: skip folders that hold them.\n\n"
        + "It reads only while the computer is plugged in and you're away. Nothing leaves this computer, but a backup "
        + "of your home folder may include the copy. If your disk isn't encrypted, the copy is as readable as the files."

    function confirm(title, text, okText, run) {
        confirmDialog.title = title;
        confirmDialog.subtitle = text;
        confirmDialog.okText = okText;
        confirmDialog.run = run;
        confirmDialog.visit = visit;
        confirmDialog.open();
    }

    // The dialog's OK: only on the visit it was opened in, and only with Vesper's search
    // confirmed (now, or by the read in progress).
    function acceptConfirm(run, v) {
        if (run && v === visit)
            whenConfirmed(run);
    }

    Kirigami.PromptDialog {
        id: confirmDialog
        property string okText: "OK"
        property var run: null
        property int visit: -1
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
                    page.acceptConfirm(run, confirmDialog.visit);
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
                // Tab goes to the choice button shown (none while the page reads which
                // search is in use: then Qt's own order).
                KeyNavigation.tab: useVesper.visible ? useVesper : useBaloo.visible ? useBaloo
                    : tryAgain.visible ? tryAgain : null
            }
            Kirigami.Heading {
                text: page.title
                level: 2
                Layout.fillWidth: true
            }
        }
    }

    // The last action's result: below the page, as the control may be far down.
    footer: Kirigami.InlineMessage {
        position: Kirigami.InlineMessage.Position.Footer
        visible: page.note !== null && page.choice === "vesper" && page.switchingTo === ""
        type: page.note ? page.note.type : Kirigami.MessageType.Information
        text: page.note ? page.note.text : ""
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
        QQC2.Label {
            // Also where the page can't tell whether it is on. Only by what stays while the page reads
            // everything again: a line that goes and comes back would move the button below it.
            readonly property bool unknown: ["both", "none"].includes(page.choice)
                || page.choice === "vesper" && page.documents === null
                    && (page.policy !== null ? page.policy.readsSome
                        : page.policyError !== "" || page.readError !== "" || page.ownerKnown && page.owner === "")
            visible: unknown || page.choice === "vesper" && page.documents !== null && page.documents.on
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            text: unknown ? "If search inside documents is on, using only Baloo turns it off and deletes the copy of their text."
                          : "If you go back to Baloo, search inside documents is turned off and the copy of their text is deleted."
        }
        RowLayout {
            spacing: Kirigami.Units.smallSpacing
            QQC2.Button {
                id: useVesper
                visible: ["baloo", "both", "none"].includes(page.choice)
                enabled: page.switchingTo === ""
                text: "Use Vesper's Search"
                onClicked: page.useSearch("vesper")
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
            QQC2.Button {
                id: useBaloo
                visible: ["vesper", "both", "none"].includes(page.choice)
                enabled: page.switchingTo === ""
                text: "Use Baloo"
                onClicked: page.useSearch("baloo")
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
            QQC2.Button {
                id: tryAgain
                visible: page.choice === "unreadable"
                enabled: page.switchingTo === "" && !page.checking
                text: "Try Again"
                onClicked: page.revalidate()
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
                    enabled: page.switchingTo === ""
                    onTriggered: page.useSearch(page.switchNote.retry)
                }
            ]
        }

        // After a switch whose own message, with its Retry, is gone (Back). Vesper's daemon is stopped, so this asks
        // the helper again.
        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: page.textsUnconfirmed && !(page.switchNote && page.switchNote.retry) && page.switchingTo === ""
                && ["baloo", "both", "none"].includes(page.choice)
            type: Kirigami.MessageType.Warning
            text: "The text of your documents may still be in Vesper's search."
            actions: [
                Kirigami.Action {
                    text: "Retry Deleting the Text"
                    onTriggered: page.useSearch("baloo")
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
                enabled: page.canAct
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
                visible: page.deleteUnconfirmed && page.action !== "SetEnabled"
                type: Kirigami.MessageType.Warning
                text: "The index may not have been deleted."
                actions: [
                    Kirigami.Action {
                        text: "Retry Deleting the Index"
                        enabled: page.canAct
                        onTriggered: page.setEnabled(false)
                    }
                ]
            }
            // From what this page sent, or from what the daemon says (also after a restart).
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: (page.textsUnconfirmed || page.textsLeft) && page.action !== "SetContent"
                type: Kirigami.MessageType.Warning
                text: "The text of your documents may not have been deleted."
                actions: [
                    Kirigami.Action {
                        text: "Retry Deleting the Text"
                        enabled: page.canAct
                        onTriggered: page.setDocuments(false)
                    }
                ]
            }

            // The search settings file has an error: its reason, and only Reset.
            // (InlineMessage shows its text as rich text if it looks like markup, and has
            // no plain-text option: the reason goes in a plain label below it.)
            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: page.policyError !== ""
                type: Kirigami.MessageType.Error
                text: "Vesper's search settings have an error. Resetting them to defaults fixes it."
            }
            QQC2.Label {
                visible: page.policyError !== ""
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: "The error: " + page.policyError
            }

            // Status.
            QQC2.Label {
                visible: page.status !== null && page.policyError === ""
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                // The reason is the daemon's text.
                textFormat: Text.PlainText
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
                VesperSwitch {
                    id: enabledSwitch
                    text: "File search"
                    enabled: page.canAct
                    checked: page.policy ? page.policy.enabled : false
                    onToggled: {
                        const on = checked;
                        checked = Qt.binding(() => page.policy ? page.policy.enabled : false);
                        if (on)
                            page.setEnabled(true);
                        else
                            page.confirm("Turn off file search?",
                                         "Turning it off deletes Vesper's index of your files"
                                         + (page.documentsOn(page.policy) ? ", with the text of your documents" : "")
                                         + ". The launcher finds no files until it is back on."
                                         + (page.documentsOn(page.policy) ? " Then documents are read again too." : ""),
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
                    enabled: page.canAct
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
                    enabled: page.canAct
                    Accessible.name: "Add a folder to skip"
                    onClicked: page.chooseFolder("AddExclude", "Add a Folder to Skip")
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                }

                Kirigami.Heading {
                    text: "Options"
                    level: 4
                }
                VesperSwitch {
                    text: "Include hidden files and folders"
                    enabled: page.canAct
                    checked: page.policy ? page.policy.hidden : false
                    onToggled: {
                        const on = checked;
                        checked = Qt.binding(() => page.policy ? page.policy.hidden : false);
                        page.setFlag("SetHidden", on, "");
                    }
                }
                VesperSwitch {
                    text: "Rank files you open higher"
                    enabled: page.canAct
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
                    enabled: page.canAct
                    text: "Forget Opened Files…"
                    onClicked: page.confirm("Forget opened files?",
                                            "Search no longer ranks the files you opened higher, until you open them again.",
                                            "Forget", () => page.simple("ForgetOpens", "Opened files forgotten."))
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                }

                // Search inside documents. It reads what is in files, so it is off until the user
                // has seen what that means.
                ColumnLayout {
                    visible: page.documents !== null && page.policy.enabled
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.largeSpacing

                    Kirigami.Heading {
                        text: "Documents"
                        level: 4
                    }
                    VesperSwitch {
                        text: "Search inside documents"
                        enabled: page.canAct
                        checked: page.documents ? page.documents.on : false
                        onToggled: {
                            const on = checked;
                            checked = Qt.binding(() => page.documents ? page.documents.on : false);
                            if (on)
                                page.confirm("Search inside documents?", page.documentsConsent,
                                             "Turn On", () => page.setDocuments(true));
                            else
                                page.confirm("Stop searching inside documents?",
                                             "Turning it off deletes the copy of your documents' text. Files are still found by name.",
                                             "Turn Off", () => page.setDocuments(false));
                        }
                    }
                    QQC2.Label {
                        visible: page.documents !== null && !page.documents.on
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        text: "Finds text files, office documents, PDFs, EPUB books and saved web pages by what they say, not only by name. Everything stays on this computer."
                    }

                    ColumnLayout {
                        visible: page.documents !== null && page.documents.on
                        Layout.fillWidth: true
                        spacing: Kirigami.Units.largeSpacing

                        QQC2.Label {
                            visible: page.documentsStatus !== null
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            // The reason is the daemon's text.
                            textFormat: Text.PlainText
                            text: {
                                const d = page.documentsStatus;
                                if (!d)
                                    return "";
                                const line = "Status: " + page.documentsText(page.status);
                                return d.reason !== "" ? line + " (" + d.reason + ")" : line;
                            }
                        }
                        QQC2.Label {
                            visible: page.documentsStatus !== null
                                && !["off", "deleting", "error"].includes(page.documentsStatus.state)
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            text: page.documentsStatus ? page.documentsCount(page.documentsStatus) : ""
                        }
                        QQC2.Button {
                            visible: page.unreadShown
                            enabled: page.canAct
                            text: page.unread === null ? "Show Files That Couldn't Be Read" : "Hide Files That Couldn't Be Read"
                            onClicked: page.unread === null ? page.showUnread() : page.clearUnread()
                            Keys.onReturnPressed: clicked()
                            Keys.onEnterPressed: clicked()
                        }
                        // Only with its button, as the list of unwatched folders. There may be hundreds: a
                        // part of them shows at a time, and Tab stops here once. The arrow keys go on.
                        ListView {
                            id: unreadList
                            objectName: "unreadList"
                            readonly property real rowHeight: Math.ceil(nameSize.height + reasonSize.height)
                                + Kirigami.Units.smallSpacing * 2
                            visible: count > 0
                            Layout.fillWidth: true
                            Layout.preferredHeight: Math.min(count * rowHeight, Kirigami.Units.gridUnit * 15)
                            clip: true
                            activeFocusOnTab: true
                            boundsBehavior: Flickable.StopAtBounds
                            // Sliding, it would come seconds after somebody who holds a key.
                            highlightMoveDuration: 0
                            model: page.unreadShown && page.unread !== null ? page.unread.files : []
                            QQC2.ScrollBar.vertical: QQC2.ScrollBar {}
                            Accessible.role: Accessible.List
                            Accessible.name: "Files that couldn't be read"

                            FontMetrics {
                                id: nameSize
                                font: Kirigami.Theme.defaultFont
                            }
                            FontMetrics {
                                id: reasonSize
                                font: Kirigami.Theme.smallFont
                            }
                            delegate: QQC2.Control {
                                id: unreadFile
                                required property var modelData
                                width: ListView.view.width
                                height: ListView.view.rowHeight
                                topPadding: Kirigami.Units.smallSpacing
                                bottomPadding: Kirigami.Units.smallSpacing
                                leftPadding: Kirigami.Units.smallSpacing
                                rightPadding: Kirigami.Units.gridUnit
                                Accessible.role: Accessible.ListItem
                                Accessible.name: name.text + ", " + reason.text
                                background: Rectangle {
                                    color: "transparent"
                                    radius: Kirigami.Units.cornerRadius
                                    border.width: unreadFile.activeFocus ? 1 : 0
                                    border.color: Kirigami.Theme.focusColor
                                }
                                contentItem: ColumnLayout {
                                    spacing: 0

                                    QQC2.Label {
                                        id: name
                                        Layout.fillWidth: true
                                        elide: Text.ElideMiddle
                                        // A file name is anyone's text: never markup.
                                        textFormat: Text.PlainText
                                        text: page.label(unreadFile.modelData.path)
                                    }
                                    QQC2.Label {
                                        id: reason
                                        Layout.fillWidth: true
                                        elide: Text.ElideRight
                                        font: Kirigami.Theme.smallFont
                                        opacity: 0.8
                                        textFormat: Text.PlainText
                                        text: page.unreadReason(unreadFile.modelData.why)
                                    }
                                }
                            }
                        }
                        QQC2.Label {
                            visible: page.unreadShown && page.unread !== null && text !== ""
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            text: page.unread !== null ? page.unreadRest(page.unread) : ""
                        }
                        QQC2.Button {
                            visible: page.documentsStatus !== null
                                && ["waiting", "reading", "current", "full"].includes(page.documentsStatus.state)
                            enabled: page.canAct
                            text: "Read Documents Now"
                            onClicked: page.simple("ReadContentNow",
                                                   "Documents are read now, also while you use the computer, but only while it's plugged in.")
                            Keys.onReturnPressed: clicked()
                            Keys.onEnterPressed: clicked()
                        }

                        VesperSwitch {
                            text: "Show matching text in results"
                            enabled: page.canAct
                            checked: page.documents ? page.documents.snippets : false
                            onToggled: {
                                const on = checked;
                                checked = Qt.binding(() => page.documents ? page.documents.snippets : false);
                                page.setFlag("SetContentSnippets", on, "");
                            }
                        }

                        Kirigami.Heading {
                            text: "Types of documents"
                            level: 4
                        }
                        Repeater {
                            model: page.documentTypes
                            delegate: QQC2.CheckBox {
                                required property var modelData
                                readonly property bool chosen: page.documents !== null
                                    && page.documents.types.includes(modelData.name)
                                text: modelData.label
                                // One type is needed at least: to read none, there is the switch.
                                enabled: page.canAct && !(chosen && page.documents.types.length === 1)
                                checked: chosen
                                onToggled: {
                                    const on = checked;
                                    checked = Qt.binding(() => chosen);
                                    page.setDocumentType(modelData.name, on);
                                }
                            }
                        }

                        Kirigami.Heading {
                            text: "Folders whose documents aren't read"
                            level: 4
                        }
                        Repeater {
                            model: page.documents ? page.rows(page.documents.excludes, "RemoveContentExclude") : []
                            delegate: folderRow
                        }
                        QQC2.Label {
                            visible: page.documents !== null && page.documents.excludes.length === 0
                            text: "No folders. Skipped folders aren't read either."
                        }
                        QQC2.Button {
                            text: "Add…"
                            icon.name: "list-add"
                            enabled: page.canAct
                            Accessible.name: "Add a folder whose documents aren't read"
                            onClicked: page.chooseFolder("AddContentExclude", "Add a Folder Whose Documents Aren't Read")
                            Keys.onReturnPressed: clicked()
                            Keys.onEnterPressed: clicked()
                        }
                    }
                }

                // Indexing. These queue a command: the status shows the result.
                RowLayout {
                    visible: page.policy !== null && page.policy.enabled && page.status !== null
                        && !["off", "deleting", "error"].includes(page.status.state)
                    spacing: Kirigami.Units.smallSpacing
                    QQC2.Button {
                        readonly property bool paused: page.status !== null && page.status.state === "paused"
                        enabled: page.canAct
                        text: paused ? "Resume" : "Pause"
                        onClicked: paused ? page.simple("Resume", "Resume requested.") : page.simple("Pause", "Pause requested.")
                        Keys.onReturnPressed: clicked()
                        Keys.onEnterPressed: clicked()
                    }
                    QQC2.Button {
                        enabled: page.canAct
                        text: "Rescan Now"
                        onClicked: page.simple("Reindex", "Rescan requested.")
                        Keys.onReturnPressed: clicked()
                        Keys.onEnterPressed: clicked()
                    }
                }

                // Some folders couldn't be watched (often the system's watch limit).
                Kirigami.InlineMessage {
                    Layout.fillWidth: true
                    visible: page.unwatchedShown
                    type: Kirigami.MessageType.Information
                    text: "Changes may be picked up late: " + (page.status ? page.plural(page.status.unwatched, "folder", "folders") : "")
                        + " couldn't be watched, often because of the system's limit on watched folders."
                    actions: [
                        Kirigami.Action {
                            text: page.unwatched === null ? "Show Folders" : "Hide Folders"
                            enabled: page.canAct
                            onTriggered: page.unwatched === null ? page.showUnwatched() : page.clearUnwatched()
                        }
                    ]
                }
                // Only with its note: the list never outlives the count that offered it.
                Repeater {
                    model: page.unwatchedShown && page.unwatched !== null ? page.unwatched : []
                    delegate: QQC2.Label {
                        required property string modelData
                        Layout.fillWidth: true
                        elide: Text.ElideMiddle
                        // A folder name is anyone's text: never markup.
                        textFormat: Text.PlainText
                        text: page.label(modelData)
                    }
                }
            }

            QQC2.Button {
                visible: page.policy !== null || page.policyError !== ""
                enabled: page.canAct
                text: "Reset to Defaults…"
                onClicked: page.confirm("Reset file search settings?",
                                        "The folders, skipped folders and options go back to Vesper's defaults."
                                        + (page.documents !== null || page.policyError !== "" || page.policy.readsSome
                                           ? " Search inside documents is turned off, and any copy of their text is deleted." : ""),
                                        "Reset", () => page.simple("ResetPolicy", "Settings reset to defaults.", reply => {
                                            // The defaults have no texts: the reply waits until they are gone.
                                            if (!reply.isError)
                                                page.textsUnconfirmed = false;
                                        }))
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
                // A folder name is anyone's text: never markup.
                textFormat: Text.PlainText
                text: modelData.label
            }
            QQC2.Button {
                text: "Remove"
                icon.name: "list-remove"
                enabled: page.canAct
                Accessible.name: "Remove " + modelData.label
                onClicked: page.editFolder(modelData.member, modelData.token)
                Keys.onReturnPressed: clicked()
                Keys.onEnterPressed: clicked()
            }
        }
    }

    Timer {
        interval: page.status !== null && (["indexing", "deleting", "starting"].includes(page.status.state)
            || page.documentsStatus !== null && ["reading", "deleting"].includes(page.documentsStatus.state)) ? 2000 : 10000
        repeat: true
        running: page.polling
        onTriggered: page.poll()
    }
}
