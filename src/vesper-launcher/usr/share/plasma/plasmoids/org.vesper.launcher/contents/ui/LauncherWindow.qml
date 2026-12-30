// LauncherWindow.qml
//
// The launcher: a full-screen window on the dock's screen, dimmed (scrim), with a
// centered panel. Empty query: category chips and an app grid. Typing: KRunner results. With
// AI on, a last row asks it what was typed (Ask.qml), and the answer takes the results' place.
// Layout and sizes follow docs/PROTOTYPE-SPEC.md section 3; colors come from the color
// scheme (accent) and Tokens.qml (generated from design/tokens.json).
//
// Author: Kayyleb
// Created: 2026-12-10
// License: GPL-3.0-or-later

import QtCore
import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts

import org.kde.coreaddons as KCoreAddons
import org.kde.kirigami as Kirigami
import org.kde.kirigamiaddons.components as KirigamiComponents
import org.kde.plasma.private.kicker as Kicker
import org.kde.plasma.private.sessions as Sessions

Kicker.DashboardWindow {
    id: win

    property QtObject rootModel
    property QtObject runnerModel

    // KRunner ignores surrounding spaces; so does the switch between grid and results.
    readonly property bool searching: search.text.trim().length > 0
    // The merged KRunner results (created by RunnerModel on the first query).
    property QtObject results: null
    readonly property int resultCount: results ? Math.min(results.count, visibleRows) : 0
    // Up to maxResults rows, fewer when they wouldn't fit above the dock (a small or
    // scaled screen). Row height: the icon tile plus the row's padding.
    readonly property int rowHeight: tokens.rowIconSize + 18
    readonly property int visibleRows: Math.max(1, Math.min(tokens.maxResults,
        Math.floor((scrim.height - panel.y - tokens.dockReserve - header.height - footer.height
                    - 90) / rowHeight) - (askShown ? 1 : 0)))  // the header label, margins and separators
    // The query for the text in the field has finished. KRunner compares queries without
    // surrounding spaces, and so does this.
    readonly property bool resultsCurrent: results !== null && !results.querying
                                           && results.queryString.trim() === search.text.trim()
    // The rows belong to the text in the field, though slower sources may still add some.
    // queryString can't tell: it changes as a query starts, while the previous rows are
    // still shown. The first change of the rows after that can (see settleRows).
    property bool rowsCurrent: false
    // No answer from every source yet, for longer than one would notice.
    property bool slow: false
    readonly property bool waiting: searching && slow && !resultsCurrent
    // The text that was searched last.
    property string asked: ""
    // Enter pressed before there were rows for this text: run the first match when there are.
    property bool enterPending: false
    // The selected tile or row; -1 when the chosen result is out of sight.
    property int selected: 0
    // The row that asks AI. It isn't one of the results: those can still come and go while it is
    // chosen. Nothing chooses it but a key, the pointer or a click.
    readonly property bool askShown: searching && !answering && asker.available
    property bool askSelected: false
    onAskShownChanged: {
        if (!askShown) {
            askSelected = false;
        }
    }
    // The answer is there instead of the results, or on its way.
    readonly property bool answering: asker.question !== ""
    // The row was chosen, with the keys or the pointer, and isn't just the first.
    property bool chosen: false
    // Rows that arrive later may land above the selected one, so what is held is the result
    // and not its row number.
    onSelectedChanged: holdSelected()
    property int chip: 0
    property QtObject gridModel: null
    readonly property int gridCount: gridModel ? gridModel.count : 0

    // Timing for the footer: keystroke to first result, and to the end of the query.
    property double queryStart: 0
    property int firstResultMs: -1
    property int finishedMs: -1

    backgroundColor: tokens.scrim
    // Kicker's window types into this item whatever another one has the keyboard for, the space
    // bar too. A button at the bottom needs that itself, and passes letters on (footer).
    keyEventProxy: buttonSelected ? null : search
    readonly property bool buttonSelected: filesButton.activeFocus || powerButton.activeFocus
                                           || copyButton.activeFocus || stopButton.activeFocus

    readonly property color accent: scrim.Kirigami.Theme.highlightColor
    // Not "onAccent": beside a property named accent, QML takes that for the handler of its
    // change signal and never assigns it, so the text stayed black.
    readonly property color accentText: scrim.Kirigami.Theme.highlightedTextColor
    readonly property color selectionColor: withAlpha(accent, tokens.selectionAlpha)

    function withAlpha(c, a) {
        return Qt.rgba(c.r, c.g, c.b, a);
    }

    // Not "close": that is QQuickWindow's own method.
    function dismiss() {
        if (visible) {
            toggle();
        }
    }

    // Opening clears the query and selection; the chosen chip stays. So does a question to AI for
    // two minutes: a model takes a while to load, and a click elsewhere closes the launcher.
    onVisibleChanged: {
        search.text = asker.question;
        askSelected = false;
        selected = 0;
        lastPointer = Qt.point(-1, -1);
        if (visible) {
            refreshChips();
            search.forceActiveFocus();
            // The next letter begins another text.
            search.selectAll();
            untold = true;
            tellIfActive();
            asker.look();
        }
    }
    onKeyEscapePressed: giveUp()

    // Escape: whoever presses it doesn't want the answer either.
    function giveUp() {
        asker.forget();
        dismiss();
    }

    function selectAsk() {
        askSelected = true;
        enterPending = false;
    }

    function ask() {
        askSelected = false;
        enterPending = false;
        asker.ask(search.text.trim());
    }

    // For a screen reader: the keyboard stays in the search field, so it wouldn't notice.
    signal said(string what)
    function say(what) {
        if (visible) {
            search.Accessible.announce(what);
            said(what);
        }
    }

    // On opening, only once the window has the keyboard: the change of window cuts off what is being said.
    property bool untold: false
    function tellIfActive() {
        if (search.Window.active && untold) {
            untold = false;
            tell();
        }
    }

    // How the question stands: that it waits, or the whole answer once it has ended. Called as the
    // progress changes, when what is derived from it (busy) hasn't followed yet.
    function tell() {
        if (asker.progress === "waiting") {
            say(i18n("Waiting for the answer…"));
        } else if (["done", "cut", "failed"].includes(asker.progress)) {
            say([asker.text, answerProblem()].filter(part => part !== "").join("\n"));
        }
    }

    function answerProblem() {
        switch (asker.progress) {
        case "cut":
            return i18n("The answer got too long and ends here.");
        case "failed":
            break;
        default:
            return "";
        }
        switch (asker.reason) {
        case "off":
            return i18n("AI has been switched off.");
        case "no_model":
            return i18n("There is no AI model on this computer.");
        case "low_memory":
            return i18n("There isn't enough free memory for the AI model. Close something big, then try again.");
        case "too_long":
            return i18n("The question is too long.");
        case "broken":
            return i18n("The answer broke off here.");
        default:
            return i18n("The AI on this computer didn't answer.");
        }
    }

    function refreshChips() {
        const current = chip < chips.count ? chips.get(chip).label : "";
        chips.clear();
        for (let i = 0; i < rootModel.count; ++i) {
            const model = rootModel.modelForRow(i);
            if (!model || model.count === 0) {
                continue;
            }
            if (model.description === "KICKER_ALL_MODEL") {
                chips.insert(0, { label: i18n("All apps"), row: i });
            } else {
                chips.append({ label: rootModel.labelForRow(i), row: i });
            }
        }
        let keep = 0;
        for (let i = 0; i < chips.count; ++i) {
            if (chips.get(i).label === current) {
                keep = i;
            }
        }
        chip = keep;
        applyChip();
    }

    function applyChip() {
        gridModel = chip < chips.count ? rootModel.modelForRow(chips.get(chip).row) : null;
        selected = 0;
    }

    // (Also when an app is installed meanwhile, so it leaves the keyboard where it is.)
    onChipChanged: applyChip()

    function attachResults() {
        const model = runnerModel.count > 0 ? runnerModel.modelForRow(0) : null;
        if (model) {
            // Don't keep a history of what was typed (KRunner stores up to 50 queries).
            if (model.runnerManager) {
                model.runnerManager.historyEnabled = false;
            }
            // Advisory in KRunner; the list shows at most maxResults anyway.
            model.limit = tokens.maxResults;
        }
        results = model;
    }


    // Two ways to know the selected result again: Qt's (held), which can tell two with the
    // same name apart, and by what the row says, for when KRunner has taken it out.
    property string heldName: ""
    function holdSelected() {
        if (rowsCurrent && selected >= 0 && selected < resultCount) {
            held.select(results.index(selected, 0), ItemSelectionModel.ClearAndSelect);
            heldName = nameAt(selected);
        }
    }

    function nameAt(row) {
        return resultList.itemAt(row)?.name ?? "";
    }

    // The row where the selected result is now, or -1.
    function heldRow() {
        const row = held.hasSelection ? held.selectedIndexes[0].row : -1;
        if (row >= 0 && nameAt(row) === heldName) {
            return row;
        }
        for (let i = 0; i < resultList.count; ++i) {
            if (nameAt(i) === heldName) {
                return i;
            }
        }
        return -1;
    }

    // The selection goes where its result went. If that is gone, or below the last row shown,
    // Enter runs nothing that nobody chose: it waits for a new choice.
    function followSelected() {
        if (!rowsCurrent || resultCount === 0) {
            return;
        }
        let row = heldRow();
        if (row < 0 && results.limit !== 0) {
            // KRunner shares its few rows out among the categories, so one that answers late
            // takes rows from the others. Without a limit they are back.
            results.limit = 0;
            row = heldRow();
        }
        if (row < 0 && held.hasSelection) {
            // Still there, and says something else now.
            row = held.selectedIndexes[0].row;
        }
        selected = row >= 0 && row < resultCount ? row : chosen ? -1 : 0;
        holdSelected();
    }

    // The rows changed. One answer changes them in several steps, so this waits for the last.
    function rowsChanged() {
        noteFirstResult();
        Qt.callLater(settleRows);
    }

    function settleRows() {
        if (!searching || !results || results.queryString.trim() !== search.text.trim()) {
            return;
        }
        if (rowsCurrent) {
            followSelected();
        } else if (resultCount > 0) {
            // The first rows for this text. A row chosen among those before them doesn't count.
            results.limit = tokens.maxResults;
            rowsCurrent = true;
            chosen = false;
            selected = 0;
            holdSelected();
        }
        if (enterPending && rowsCurrent) {
            enterPending = false;
            runSelected();
        }
    }

    // Time to the first row for this query. KRunner may also replace rows in place.
    function noteFirstResult() {
        if (firstResultMs < 0 && results && results.count > 0
                && results.queryString.trim() === search.text.trim()) {
            firstResultMs = Date.now() - queryStart;
        }
    }

    // Called whenever the query may have finished: note the time, and see to an Enter that
    // still waits.
    function checkFinished() {
        if (!searching || !resultsCurrent) {
            return;
        }
        noteFirstResult();
        if (finishedMs < 0) {
            finishedMs = Date.now() - queryStart;
            // Timings only, never the text. Shown with QT_LOGGING_RULES="qml.debug=true".
            console.debug("vesper-launcher: first result", firstResultMs, "ms, finished",
                          finishedMs, "ms,", results.count, "results");
        }
        settleRows();
        enterPending = false;
    }

    // Rows follow the pointer only when it moves: rows appearing under a still pointer
    // must not take the selection from the keyboard. One tracker covers the whole window
    // (scrim included), and the first position after opening only sets the baseline.
    property point lastPointer: Qt.point(-1, -1)
    function pointerAt(position) {
        const moved = lastPointer.x >= 0 && (position.x !== lastPointer.x || position.y !== lastPointer.y);
        lastPointer = position;
        if (!moved) {
            return;
        }
        const index = itemIndexAt(position);
        if (index >= 0) {
            search.forceActiveFocus(); // One thing is selected at a time.
            askSelected = false;
            selected = index;
            chosen = true;
        } else if (askShown && askRow.contains(askRow.mapFromItem(null, position.x, position.y))) {
            selectAsk();
        }
    }

    // The tile or result row under a scene position, or -1.
    function itemIndexAt(position) {
        if (searching) {
            const p = resultRows.mapFromItem(null, position.x, position.y);
            const row = resultRows.childAt(p.x, p.y);
            return row && row.visible && typeof row.index === "number" ? row.index : -1;
        }
        const p = grid.mapFromItem(null, position.x, position.y);
        if (p.x < 0 || p.y < 0 || p.x >= grid.width || p.y >= grid.height) {
            return -1;
        }
        return grid.indexAt(p.x + grid.contentX, p.y + grid.contentY);
    }


    /// repeated: the key is being held down. Then it opens a result, as ever, but asks nothing.
    function enter(repeated) {
        if (!(repeated && askSelected)) {
            runSelected();
        }
    }

    function runSelected() {
        if (answering) {
            return;
        }
        if (askSelected) {
            ask();
            return;
        }
        let ran = false;
        if (searching) {
            if (!rowsCurrent) {
                // Nothing for this text yet: run the first match once there is one, if any.
                enterPending = !(resultsCurrent && resultCount === 0);
                return;
            }
            // Rows may have come in just now.
            followSelected();
            if (selected < 0 || selected >= resultCount) {
                return;
            }
            if (results.runnerManager) {
                results.runnerManager.historyEnabled = false;
            }
            ran = results.trigger(selected, "", null);
        } else {
            if (!gridModel || selected >= gridCount) {
                return;
            }
            ran = gridModel.trigger(selected, "", null);
        }
        // false: nothing ran, or the runner changed the query (onRequestUpdateQueryString).
        if (ran) {
            dismiss();
        }
    }

    // Typing searches while a button is selected, too.
    function typeFromButton(event) {
        event.accepted = event.text >= " " && event.text !== "\u007f"
            && !(event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier));
        if (event.accepted) {
            search.forceActiveFocus();
            search.insert(search.length, event.text);
        }
    }

    /// repeated: the key is being held down
    function moveSelection(key, repeated) {
        if (answering) {
            // Left and Right move the text caret.
            const line = 40;
            const step = { [Qt.Key_Up]: -line, [Qt.Key_Down]: line, [Qt.Key_PageUp]: -answerView.height + line,
                           [Qt.Key_PageDown]: answerView.height - line }[key];
            if (step === undefined) {
                return false;
            }
            answerView.contentY = Math.max(0, Math.min(answerView.contentHeight - answerView.height, answerView.contentY + step));
            return true;
        }
        if (searching) {
            followSelected();
            const n = resultCount;
            if (askShown && (key === Qt.Key_Down || key === Qt.Key_Up)) {
                // Below the last result, and with the way round, above the first.
                const down = key === Qt.Key_Down;
                if (askSelected && n > 0) {
                    askSelected = false;
                    selected = down ? 0 : n - 1;
                    chosen = true;
                    return true;
                }
                if (n === 0 || selected === (down ? n - 1 : 0)) {
                    selectAsk();
                    return true;
                }
            }
            if (n === 0) {
                return false;
            }
            if (key === Qt.Key_Down) {
                selected = (selected + 1) % n;
            } else if (key === Qt.Key_Up) {
                selected = (selected > 0 ? selected : n) - 1;
            } else {
                return false;   // Left and Right move the text caret
            }
            chosen = true;
            return true;
        }
        const n = gridCount;
        // Below the last row are the buttons. A key held down stops at the last app.
        if (key === Qt.Key_Down && !repeated && Math.floor(selected / tokens.columns) >= Math.floor((n - 1) / tokens.columns)) {
            filesButton.forceActiveFocus(Qt.TabFocusReason);
            return true;
        }
        if (n === 0) {
            return false;
        }
        const step = { [Qt.Key_Left]: -1, [Qt.Key_Right]: 1,
                       [Qt.Key_Up]: -tokens.columns, [Qt.Key_Down]: tokens.columns }[key];
        if (step === undefined) {
            return false;
        }
        selected = Math.max(0, Math.min(n - 1, selected + step));
        grid.positionViewAtIndex(selected, GridView.Contain);
        return true;
    }


    mainItem: MouseArea {
        id: scrim
        anchors.fill: parent
        Kirigami.Theme.colorSet: Kirigami.Theme.Window
        Kirigami.Theme.inherit: false
        // A click on the dimmed area closes the launcher.
        onClicked: win.dismiss()

        // DashboardWindow doesn't close when another window takes focus; the launcher
        // does. (Kicker registers the window type without QWindow's "active" property,
        // so this reads it through the attached Window object.)
        readonly property bool windowActive: Window.active

        // Pointer tracking for the whole window (see pointerAt).
        HoverHandler {
            onPointChanged: win.pointerAt(point.scenePosition)
        }
        onWindowActiveChanged: {
            if (!windowActive && win.visible) {
                win.dismiss();
            }
        }

        Ask {
            id: asker
            onProgressChanged: win.tell()
            onBusyChanged: {
                if (!busy) {
                    justEnded.restart();
                }
            }
        }

        // "Stop" has just become "Ask again", perhaps under somebody's finger.
        Timer {
            id: justEnded
            interval: 500
        }

        Timer {
            interval: 120000
            running: win.answering && !win.visible
            onTriggered: {
                asker.forget();
                search.text = "";
            }
        }

        // Non-visual helpers live here: the window's default property is mainItem, so
        // the window itself can only hold this one item.
        // Colors from the active scheme, read where the Window color set applies (scrim).
        Tokens {
            id: tokens
            dark: {
                const c = scrim.Kirigami.Theme.backgroundColor;
                return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b < 0.5;
            }
        }

        // Chips: "All apps" first, then KDE's app categories (translated, only those with apps).
        ListModel {
            id: chips
        }

        Connections {
            target: win.rootModel
            function onRefreshed() {
                win.refreshChips();
            }
        }

        Connections {
            target: win.runnerModel
            function onCountChanged() {
                win.attachResults();
            }
        }

        Connections {
            target: win.results
            function onRowsInserted() {
                win.rowsChanged();
            }
            function onRowsRemoved() {
                win.rowsChanged();
            }
            function onRowsMoved() {
                win.rowsChanged();
            }
            function onLayoutChanged() {
                win.rowsChanged();
            }
            function onDataChanged() {
                win.rowsChanged();
            }
            function onModelReset() {
                win.rowsChanged();
            }
            // Both deferred: when no runner takes the new text, KRunner reports "not querying"
            // at once and clears the old rows only in a queued call; this runs after it.
            function onQueryingChanged() {
                Qt.callLater(win.checkFinished);
            }
            function onQueryStringChanged() {
                Qt.callLater(win.checkFinished);
            }
            // A runner asked for different text in the field (KRunner's "complete").
            function onRequestUpdateQueryString(term) {
                search.text = term;
                search.cursorPosition = term.length;
            }
        }

        // Holds the selected result: Qt keeps its index right as rows come, go and move.
        ItemSelectionModel {
            id: held
            model: win.results
        }

        Timer {
            id: patience
            interval: 120
            onTriggered: win.slow = true
        }

        KCoreAddons.KUser {
            id: user
        }

        Sessions.SessionManagement {
            id: session
        }

        Kirigami.ShadowedRectangle {
            id: panel
            width: Math.min(tokens.panelWidth, scrim.width - 2 * tokens.screenMargin)
            height: content.implicitHeight
            x: Math.round((scrim.width - width) / 2)
            y: Math.min(tokens.panelTop, Math.max(tokens.screenMargin, scrim.height / 8))
            radius: tokens.panelRadius
            color: tokens.panel
            border.width: 1
            border.color: tokens.border
            shadow.size: 90
            shadow.yOffset: 30
            shadow.color: tokens.shadow

            // Clicks inside the panel don't reach the scrim.
            MouseArea {
                anchors.fill: parent
                acceptedButtons: Qt.AllButtons
            }

            ColumnLayout {
                id: content
                anchors.left: parent.left
                anchors.right: parent.right
                spacing: 0

                // Search field
                RowLayout {
                    id: header
                    Layout.fillWidth: true
                    Layout.margins: 18
                    Layout.leftMargin: 22
                    Layout.rightMargin: 22
                    spacing: 14

                    Kirigami.Icon {
                        source: "search"
                        isMask: true
                        color: win.accent
                        Layout.preferredWidth: tokens.searchIconSize
                        Layout.preferredHeight: tokens.searchIconSize
                    }

                    QQC2.TextField {
                        id: search
                        // Not on the window: Plasma's hides its own "active", and with a handler there the
                        // launcher wouldn't even load. Nor with windowActive above: as the launcher closes, the
                        // window stops being active without a word, so on the next opening nothing changes there.
                        Window.onActiveChanged: win.tellIfActive()
                        Layout.fillWidth: true
                        background: null
                        padding: 0
                        font.pixelSize: tokens.searchFontSize
                        color: tokens.text
                        placeholderText: i18n("Search apps, files, settings…")
                        placeholderTextColor: win.withAlpha(tokens.text, 0.62)
                        inputMethodHints: Qt.ImhNoPredictiveText
                        Accessible.name: i18n("Search")

                        onTextChanged: {
                            // Another question, or none. (The launcher puts it back when it opens.)
                            if (win.answering && text.trim() !== asker.question) {
                                asker.forget();
                            }
                            // KRunner takes no notice of a space before or after the text:
                            // it is the same query, and its rows stay good.
                            if (text.trim() === win.asked) {
                                win.runnerModel.query = text;
                                return;
                            }
                            if (win.asked === "" && win.results) {
                                // The last search may have asked for all rows.
                                win.results.limit = tokens.maxResults;
                            }
                            win.asked = text.trim();
                            win.chosen = false;
                            win.rowsCurrent = false;
                            win.selected = 0;
                            win.askSelected = false;
                            win.enterPending = false;
                            win.slow = false;
                            patience.restart();
                            win.queryStart = Date.now();
                            win.firstResultMs = -1;
                            win.finishedMs = -1;
                            win.runnerModel.query = text;
                            win.checkFinished();
                        }

                        Keys.onPressed: event => {
                            // Leave keys to an input method that is composing text.
                            if (inputMethodComposing) {
                                return;
                            }
                            switch (event.key) {
                            case Qt.Key_Return:
                            case Qt.Key_Enter:
                                win.enter(event.isAutoRepeat);
                                event.accepted = true;
                                break;
                            case Qt.Key_Escape:
                                win.giveUp();
                                event.accepted = true;
                                break;
                            case Qt.Key_Tab:
                            case Qt.Key_Backtab:
                                // Through the categories, then the buttons at the bottom, and
                                // round again. With an answer, to its buttons.
                                if (win.answering) {
                                    const last = event.key === Qt.Key_Backtab || !copyButton.visible;
                                    (last ? stopButton : copyButton).forceActiveFocus(Qt.TabFocusReason);
                                } else if (!win.searching) {
                                    const next = win.chip + (event.key === Qt.Key_Tab ? 1 : -1);
                                    if (next < 0) {
                                        powerButton.forceActiveFocus(Qt.BacktabFocusReason);
                                    } else if (next >= chips.count) {
                                        filesButton.forceActiveFocus(Qt.TabFocusReason);
                                    } else {
                                        win.chip = next;
                                    }
                                }
                                event.accepted = true;
                                break;
                            default:
                                event.accepted = win.moveSelection(event.key, event.isAutoRepeat);
                            }
                        }
                    }

                    QQC2.Label {
                        text: "esc"
                        font.pixelSize: 12
                        color: tokens.sub
                        leftPadding: 7
                        rightPadding: 7
                        topPadding: 2
                        bottomPadding: 2
                        background: Rectangle {
                            color: "transparent"
                            border.width: 1
                            border.color: tokens.border
                            radius: tokens.keycapRadius
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 1
                    color: tokens.border
                }

                // Grid mode: chips and apps
                ListView {
                    id: chipRow
                    visible: !win.searching
                    Layout.fillWidth: true
                    Layout.topMargin: 14
                    Layout.leftMargin: 18
                    Layout.rightMargin: 18
                    Layout.bottomMargin: 4
                    Layout.preferredHeight: 32
                    orientation: ListView.Horizontal
                    spacing: 8
                    clip: true
                    model: chips
                    currentIndex: win.chip
                    boundsBehavior: Flickable.StopAtBounds

                    delegate: QQC2.AbstractButton {
                        id: chipButton
                        required property int index
                        required property string label
                        readonly property bool active: index === win.chip
                        height: chipRow.height
                        leftPadding: 14
                        rightPadding: 14
                        focusPolicy: Qt.NoFocus
                        Accessible.name: label
                        onClicked: {
                            win.chip = index;
                            search.forceActiveFocus();
                        }
                        contentItem: QQC2.Label {
                            text: chipButton.label
                            font.pixelSize: 13
                            font.weight: Font.Medium
                            color: chipButton.active ? win.accentText : tokens.text
                            verticalAlignment: Text.AlignVCenter
                        }
                        background: Rectangle {
                            radius: height / 2
                            color: chipButton.active ? win.accent : "transparent"
                            border.width: 1
                            border.color: chipButton.active ? win.accent : tokens.border
                        }
                    }
                }

                GridView {
                    id: grid
                    visible: !win.searching
                    Layout.fillWidth: true
                    Layout.leftMargin: 14
                    Layout.rightMargin: 14
                    Layout.topMargin: 8
                    Layout.bottomMargin: 12
                    // As tall as its rows, up to what fits above the dock, in whole rows (no
                    // half-cut row at the bottom); then it scrolls.
                    readonly property real room: scrim.height - panel.y - tokens.dockReserve - header.height
                                                 - chipRow.height - footer.height
                                                 - 96  // the margins and separators around them
                    Layout.preferredHeight: Math.min(contentHeight,
                        Math.max(1, Math.floor(room / cellHeight)) * cellHeight)
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds
                    model: win.gridModel
                    // The scroll bar lies over the grid: leave it room, or it covers the names
                    // in the last column.
                    cellWidth: Math.floor((width - (gridBar.visible ? gridBar.width : 0)) / tokens.columns)
                    cellHeight: tokens.tileIconSize + 50
                    QQC2.ScrollBar.vertical: QQC2.ScrollBar { id: gridBar }

                    delegate: QQC2.AbstractButton {
                        id: tile
                        required property int index
                        required property var model
                        width: grid.cellWidth
                        height: grid.cellHeight
                        focusPolicy: Qt.NoFocus
                        hoverEnabled: true
                        Accessible.name: model.display
                        onClicked: {
                            win.selected = index;
                            win.runSelected();
                        }
                        background: Rectangle {
                            anchors.fill: parent
                            anchors.margins: 2
                            radius: tokens.tileRadius
                            color: tile.index === win.selected && !win.buttonSelected ? win.selectionColor : "transparent"
                        }
                        contentItem: ColumnLayout {
                            spacing: 8
                            Kirigami.Icon {
                                source: tile.model.decoration
                                Layout.alignment: Qt.AlignHCenter
                                Layout.topMargin: 12
                                Layout.preferredWidth: tokens.tileIconSize
                                Layout.preferredHeight: tokens.tileIconSize
                            }
                            QQC2.Label {
                                text: tile.model.display
                                font.pixelSize: 13
                                color: tokens.text
                                elide: Text.ElideRight
                                horizontalAlignment: Text.AlignHCenter
                                Layout.fillWidth: true
                                Layout.leftMargin: 2
                                Layout.rightMargin: 2
                                Layout.bottomMargin: 10
                            }
                        }
                    }
                }

                // List mode: results
                ColumnLayout {
                    id: resultRows
                    visible: win.searching && !win.answering
                    Layout.fillWidth: true
                    Layout.margins: 10
                    Layout.bottomMargin: 6
                    spacing: 0

                    QQC2.Label {
                        visible: win.resultCount > 0
                        text: i18n("Results")
                        font.pixelSize: 12
                        font.weight: Font.Medium
                        color: tokens.sub
                        leftPadding: 12
                        topPadding: 4
                        bottomPadding: 8
                    }

                    QQC2.Label {
                        visible: win.resultCount === 0 && win.resultsCurrent
                        text: i18n("No matches for “%1”", search.text.trim())
                        textFormat: Text.PlainText
                        font.pixelSize: 14
                        color: tokens.sub
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                        leftPadding: 14
                        rightPadding: 14
                        topPadding: 18
                        bottomPadding: 22
                    }

                    // As tall as a row, which mostly takes its place.
                    QQC2.Label {
                        visible: win.waiting && win.resultCount === 0
                        text: i18n("Searching…")
                        font.pixelSize: 14
                        color: tokens.sub
                        verticalAlignment: Text.AlignVCenter
                        Layout.fillWidth: true
                        Layout.preferredHeight: win.rowHeight
                        leftPadding: 14
                    }

                    Repeater {
                        id: resultList
                        model: win.searching ? win.results : null

                        delegate: QQC2.AbstractButton {
                            id: row
                            required property int index
                            required property var model
                            readonly property string name: [model.display, model.description, model.group, model.url].join("\n")
                            visible: index < win.visibleRows
                            Layout.fillWidth: true
                            Layout.preferredHeight: visible ? implicitHeight : 0
                            focusPolicy: Qt.NoFocus
                            hoverEnabled: true
                            padding: 9
                            leftPadding: 12
                            rightPadding: 12
                            Accessible.name: model.display
                            Accessible.description: model.description || ""
                            onClicked: {
                                // Not one of the text before, which is about to go.
                                if (win.rowsCurrent) {
                                    win.selected = index;
                                    win.runSelected();
                                }
                            }
                            background: Rectangle {
                                radius: tokens.rowRadius
                                color: row.index === win.selected && !win.askSelected ? win.selectionColor : "transparent"
                            }
                            contentItem: RowLayout {
                                spacing: 14
                                Rectangle {
                                    Layout.preferredWidth: tokens.rowIconSize
                                    Layout.preferredHeight: tokens.rowIconSize
                                    radius: 10
                                    color: tokens.hover
                                    Kirigami.Icon {
                                        anchors.centerIn: parent
                                        width: 24
                                        height: 24
                                        // KRunner may have more rows than are shown.
                                        source: row.index < win.visibleRows ? row.model.decoration : ""
                                    }
                                }
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 2
                                    QQC2.Label {
                                        text: row.model.display
                                        font.pixelSize: 15
                                        font.weight: Font.Medium
                                        color: tokens.text
                                        elide: Text.ElideRight
                                        textFormat: Text.PlainText
                                        Layout.fillWidth: true
                                    }
                                    QQC2.Label {
                                        visible: text !== ""
                                        text: row.model.description || ""
                                        font.pixelSize: 13
                                        color: tokens.sub
                                        // A folder is told by its start and its end. In a document's
                                        // text (search puts it in quotes, the folder after it) the
                                        // word that was found is in the middle.
                                        elide: text.startsWith("\u201c") ? Text.ElideRight : Text.ElideMiddle
                                        textFormat: Text.PlainText
                                        Layout.fillWidth: true
                                    }
                                }
                                QQC2.Label {
                                    text: row.model.group || ""
                                    font.pixelSize: 12
                                    color: tokens.sub
                                    textFormat: Text.PlainText
                                }
                            }
                        }
                    }

                    // The question to AI. As high as a result.
                    QQC2.AbstractButton {
                        id: askRow
                        visible: win.askShown
                        Layout.fillWidth: true
                        focusPolicy: Qt.NoFocus
                        hoverEnabled: true
                        padding: 9
                        leftPadding: 12
                        rightPadding: 12
                        text: i18n("Ask AI: %1", search.text.trim())
                        Accessible.name: text
                        Accessible.description: askNote.text
                        readonly property bool chosen: visible && win.askSelected
                        onChosenChanged: {
                            if (chosen) {
                                win.say(text);
                            }
                        }
                        onClicked: win.ask()
                        background: Rectangle {
                            radius: tokens.rowRadius
                            color: win.askSelected ? win.selectionColor : "transparent"
                        }
                        contentItem: RowLayout {
                            spacing: 14
                            Rectangle {
                                Layout.preferredWidth: tokens.rowIconSize
                                Layout.preferredHeight: tokens.rowIconSize
                                radius: 10
                                color: tokens.hover
                                Kirigami.Icon {
                                    anchors.centerIn: parent
                                    width: 22
                                    height: 22
                                    source: "tools-wizard-symbolic"
                                    isMask: true
                                    color: win.accent
                                }
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2
                                QQC2.Label {
                                    text: askRow.text
                                    font.pixelSize: 15
                                    font.weight: Font.Medium
                                    color: tokens.text
                                    elide: Text.ElideRight
                                    textFormat: Text.PlainText
                                    Layout.fillWidth: true
                                }
                                QQC2.Label {
                                    id: askNote
                                    text: i18n("Answered on this computer")
                                    font.pixelSize: 13
                                    color: tokens.sub
                                    elide: Text.ElideRight
                                    Layout.fillWidth: true
                                }
                            }
                            QQC2.Label {
                                text: i18n("AI")
                                font.pixelSize: 12
                                color: tokens.sub
                            }
                        }
                    }
                }

                // The answer
                ColumnLayout {
                    visible: win.answering
                    Layout.fillWidth: true
                    Layout.margins: 18
                    Layout.leftMargin: 22
                    Layout.rightMargin: 22
                    spacing: 12

                    QQC2.Label {
                        visible: asker.progress === "waiting"
                        text: asker.slow ? i18n("Still waiting. The first answer after a while can take a minute.")
                                         : i18n("Waiting for the answer…")
                        font.pixelSize: 14
                        color: tokens.sub
                        wrapMode: Text.Wrap
                        Layout.fillWidth: true
                    }

                    Flickable {
                        id: answerView
                        visible: asker.text !== ""
                        Layout.fillWidth: true
                        // Up to what fits above the dock; then it scrolls.
                        Layout.preferredHeight: Math.min(contentHeight, Math.max(60,
                            scrim.height - panel.y - tokens.dockReserve - header.height - footer.height
                            - answerButtons.height - (problem.visible ? problem.height + 12 : 0) - 110))
                        contentHeight: answerText.implicitHeight
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        QQC2.ScrollBar.vertical: QQC2.ScrollBar { id: answerBar }

                        // Never as Markdown or HTML: a picture named in it would come from the internet.
                        TextEdit {
                            id: answerText
                            width: answerView.width - (answerBar.visible ? answerBar.width + 4 : 0)
                            text: asker.text
                            textFormat: TextEdit.PlainText
                            readOnly: true
                            selectByMouse: true
                            activeFocusOnPress: false
                            wrapMode: TextEdit.Wrap
                            font.pixelSize: 15
                            color: tokens.text
                            selectionColor: win.accent
                            selectedTextColor: win.accentText
                            Accessible.name: i18n("Answer")
                        }
                    }

                    QQC2.Label {
                        id: problem
                        visible: text !== ""
                        text: win.answerProblem()
                        font.pixelSize: 14
                        color: tokens.sub
                        wrapMode: Text.Wrap
                        Layout.fillWidth: true
                    }

                    RowLayout {
                        id: answerButtons
                        spacing: 8

                        // As at the bottom (footer): the keys of these two.
                        Keys.onPressed: event => {
                            const other = stopButton.activeFocus ? copyButton : stopButton;
                            event.accepted = true;
                            switch (event.key) {
                            case Qt.Key_Return:
                            case Qt.Key_Enter:
                                if (!event.isAutoRepeat) {
                                    (copyButton.activeFocus ? copyButton : stopButton).click();
                                }
                                break;
                            case Qt.Key_Left:
                            case Qt.Key_Right:
                                if (other.visible) {
                                    other.forceActiveFocus(Qt.TabFocusReason);
                                }
                                break;
                            case Qt.Key_Tab:
                            case Qt.Key_Backtab:
                                if (other.visible && copyButton.activeFocus === (event.key === Qt.Key_Tab)) {
                                    other.forceActiveFocus(Qt.TabFocusReason);
                                } else {
                                    search.forceActiveFocus();
                                }
                                break;
                            case Qt.Key_Up:
                            case Qt.Key_Down:
                            case Qt.Key_PageUp:
                            case Qt.Key_PageDown:
                                win.moveSelection(event.key, event.isAutoRepeat);
                                break;
                            default:
                                win.typeFromButton(event);
                            }
                        }

                        QQC2.Button {
                            id: copyButton
                            visible: asker.text !== "" && !asker.busy
                            onVisibleChanged: {
                                // Not activeFocus: Qt has taken that away already.
                                if (!visible && focus) {
                                    search.forceActiveFocus();
                                }
                            }
                            icon.name: "edit-copy"
                            text: i18n("Copy")
                            focusPolicy: Qt.NoFocus
                            // What is marked with the pointer, or all of it.
                            onClicked: {
                                const marked = answerText.selectedText !== "";
                                if (!marked) {
                                    answerText.selectAll();
                                }
                                answerText.copy();
                                if (!marked) {
                                    answerText.deselect();
                                }
                                win.say(i18n("Copied"));
                            }
                        }
                        // One button, which keeps the keyboard when the answer is finished.
                        QQC2.Button {
                            id: stopButton
                            icon.name: asker.busy ? "media-playback-stop" : "view-refresh"
                            text: asker.busy ? i18n("Stop") : i18n("Ask again")
                            focusPolicy: Qt.NoFocus
                            onClicked: {
                                if (asker.busy) {
                                    asker.forget();
                                    search.forceActiveFocus();
                                } else if (!justEnded.running) {
                                    win.ask();
                                }
                            }
                        }
                    }
                }

                // Footer
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 1
                    color: tokens.border
                }

                RowLayout {
                    id: footer
                    Layout.fillWidth: true
                    Layout.leftMargin: 20
                    Layout.rightMargin: 20
                    Layout.topMargin: 10
                    Layout.bottomMargin: 10
                    spacing: 10

                    // The keys of the two buttons. They come here from the one that is selected,
                    // but for the space bar, which presses it.
                    Keys.onPressed: event => {
                        const onFiles = filesButton.activeFocus;
                        event.accepted = true;
                        switch (event.key) {
                        case Qt.Key_Return:
                        case Qt.Key_Enter:
                            if (!event.isAutoRepeat) {
                                (onFiles ? filesButton : powerButton).click();
                            }
                            break;
                        case Qt.Key_Left:
                            filesButton.forceActiveFocus(Qt.TabFocusReason);
                            break;
                        case Qt.Key_Right:
                            powerButton.forceActiveFocus(Qt.TabFocusReason);
                            break;
                        case Qt.Key_Up:
                            search.forceActiveFocus(); // back to the app that was selected
                            break;
                        case Qt.Key_Tab:
                            if (onFiles) {
                                powerButton.forceActiveFocus(Qt.TabFocusReason);
                            } else {
                                search.forceActiveFocus();
                                win.chip = 0;
                            }
                            break;
                        case Qt.Key_Backtab:
                            if (onFiles) {
                                search.forceActiveFocus();
                            } else {
                                filesButton.forceActiveFocus(Qt.BacktabFocusReason);
                            }
                            break;
                        default:
                            win.typeFromButton(event);
                        }
                    }

                    // Grid mode: who is signed in, Files and Power
                    KirigamiComponents.Avatar {
                        visible: !win.searching
                        Layout.preferredWidth: 30
                        Layout.preferredHeight: 30
                        source: user.faceIconUrl
                        name: user.fullName || user.loginName
                    }
                    QQC2.Label {
                        visible: !win.searching
                        text: user.fullName || user.loginName
                        font.pixelSize: 13
                        font.weight: Font.Medium
                        color: tokens.text
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }
                    QQC2.ToolButton {
                        id: filesButton
                        visible: !win.searching
                        icon.name: "system-file-manager"
                        display: QQC2.AbstractButton.IconOnly
                        text: i18n("Files")
                        focusPolicy: Qt.NoFocus
                        // Behind the button: KDE's style draws the icon as part of the background.
                        Rectangle {
                            anchors.fill: parent
                            z: -1
                            radius: tokens.keycapRadius
                            color: filesButton.visualFocus ? win.selectionColor : "transparent"
                        }
                        QQC2.ToolTip.text: text
                        QQC2.ToolTip.visible: hovered || visualFocus
                        onClicked: {
                            // Closed first: Qt would ask Wayland for leave to raise the new window
                            // in this one's name, and never open the folder once it is gone.
                            win.dismiss();
                            Qt.openUrlExternally(StandardPaths.writableLocation(StandardPaths.HomeLocation));
                        }
                    }
                    QQC2.ToolButton {
                        id: powerButton
                        visible: !win.searching
                        icon.name: "system-shutdown"
                        display: QQC2.AbstractButton.IconOnly
                        text: i18n("Power")
                        focusPolicy: Qt.NoFocus
                        // Behind the button: KDE's style draws the icon as part of the background.
                        Rectangle {
                            anchors.fill: parent
                            z: -1
                            radius: tokens.keycapRadius
                            color: powerButton.visualFocus ? win.selectionColor : "transparent"
                        }
                        QQC2.ToolTip.text: text
                        QQC2.ToolTip.visible: hovered || visualFocus
                        onClicked: {
                            win.dismiss();
                            session.requestLogoutPrompt();
                        }
                    }

                    // List mode: keys, and how many results in how long
                    QQC2.Label {
                        visible: win.searching
                        text: win.answering ? (asker.text !== "" ? i18n("Written by AI on this computer. It can be wrong.") : "")
                              : win.askSelected ? i18n("↑ ↓ to move · Enter to ask") : i18n("↑ ↓ to move · Enter to open")
                        font.pixelSize: 12
                        color: tokens.sub
                        Layout.fillWidth: true
                    }
                    QQC2.Label {
                        visible: win.searching && !win.answering && (win.resultsCurrent || (win.waiting && win.resultCount > 0))
                        text: !win.resultsCurrent ? i18n("Searching…")
                              : i18np("%1 result", "%1 results", win.resultCount)
                                + (win.finishedMs >= 0 ? " · " + i18n("%1 ms", win.finishedMs) : "")
                        font.pixelSize: 12
                        color: tokens.sub
                    }
                }
            }
        }
    }
}
