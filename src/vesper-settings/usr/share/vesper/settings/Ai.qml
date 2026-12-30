// Ai.qml
//
// Vesper Settings: the page about AI on this computer. Off and each tier that this computer can run, of
// which one is chosen; how far a download is, or what is wrong; and what the models take on the disk.
// The command vesper-ai says all that and does all the work, so the download goes on when Settings
// closes. Picking one only marks it: the button below makes it so, since it can be gigabytes.
//
// Main.qml shows it, once something on this system uses AI; the frame is OwnPage.qml. Welcome has the
// same choice (its Ai.qml).
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

OwnPage {
    id: page

    title: "AI"

    readonly property string program: "vesper-ai"
    // What "vesper-ai tiers" and "vesper-ai state" said last, or null.
    property var offer: null
    property var now: null
    // The one somebody has marked, until the button is pressed.
    property string picked: ""

    readonly property bool failed: asked > 0 && !busy && now === null
    // Once nothing on this system uses AI any more, there is only what somebody chose before, and Off.
    readonly property bool used: (offer?.uses ?? []).length > 0
    readonly property var tiers: (offer?.tiers ?? []).filter(tier => tier.fits !== "no" && (used || tier.tier === now?.choice))
    readonly property string step: now?.step ?? ""
    readonly property string shown: picked || (now?.choice || "off")
    readonly property bool atWork: ["checking", "downloading", "waiting", "offline"].includes(step)
    readonly property bool troubled: ["offline", "space", "unfit", "failed"].includes(step)
    // An update of Vesper can bring a newer model; it is downloaded when somebody says so.
    readonly property bool newer: used && !atWork && step === "" && now !== null && now.choice === now.ready
                                  && tiers.some(tier => tier.tier === now.ready && !tier.newest)

    readonly property var names: ({ off: "Off", basic: "Basic", standard: "Standard", performance: "Performance", plus: "Plus" })
    readonly property var about: ({ off: "Everything in Vesper works without it.",
                                    basic: "The smallest and quickest.",
                                    standard: "Better answers.",
                                    performance: "Even better answers.",
                                    plus: "The best, and by far the largest." })

    onCurrentChanged: {
        picked = "";
        wanted = undone = "";
        if (current)
            ask(program + " tiers; " + program + " state");
    }

    // Welcome or a command may have changed something meanwhile.
    readonly property bool inFront: Window.active
    onInFrontChanged: if (inFront && current && !busy)
        ask(program + " tiers; " + program + " state")

    // Each run has a number, for the shell a comment: only the last one's answer counts. One from
    // before a change would show the old state.
    property int asked: 0
    property bool busy: false

    function ask(command) {
        asked++;
        busy = true;
        source.connectSource(command + " # " + asked);
    }

    // What is wrong, for people. Empty if nothing is.
    readonly property string trouble: {
        const name = names[now?.tier] ?? "";
        if (undone !== "")
            return undone === "remove" ? "The files couldn't be deleted." : "The choice couldn't be saved. Is the disk full?";
        switch (step) {
        case "offline": return "The download can't be reached right now. It goes on by itself.";
        case "space": return "There wasn't enough room on the disk for " + name + ".";
        case "unfit": return "This computer can't run " + name + " after all: " + now.why + ".";
        case "failed": return now.tier === "off" ? "AI couldn't be switched off." : name + " couldn't be set up.";
        default: return "";
        }
    }

    // Something with the keyboard focus: in view, also in a small window.
    function reveal(item) {
        const y = item.mapToItem(page.flickable, 0, 0).y;
        const room = Kirigami.Units.gridUnit;
        if (y < room)
            page.scroll(y - room);
        else if (y + item.height + room > page.flickable.height)
            page.scroll(y + item.height + room - page.flickable.height);
    }

    function gigabytes(count) {
        return (count / 1e9).toFixed(1) + " GB";
    }

    // What a button was pressed for, a tier, "off" or "remove", until its answer is here; and that again,
    // if it isn't so then.
    property string wanted: ""
    property string undone: ""

    // A button that was pressed turns gray or goes: the keyboard goes on from the marked one.
    function focusMarked() {
        for (let i = 0; i < choices.count; i++) {
            if (choices.itemAt(i).checked)
                choices.itemAt(i).forceActiveFocus(Qt.TabFocusReason);
        }
    }

    function choose(tier) {
        const keyboard = apply.activeFocus;
        picked = "";
        wanted = tier;
        undone = "";
        now = Object.assign({}, now, { choice: tier, step: tier === "off" ? "" : "checking", tier: tier });
        ask(program + " choose " + tier + "; " + program + " tiers; " + program + " state");
        if (keyboard)
            focusMarked();
    }

    // A line of JSON for each question.
    function answered(text, poll) {
        // One answer that can't be read, while a download runs: the next one comes in a second.
        let state = poll ? now : null;
        for (const line of text.trim().split("\n")) {
            let found = null;
            try {
                found = JSON.parse(line);
            } catch (error) {
            }
            if (Array.isArray(found?.tiers))
                offer = found;
            else if (typeof found?.choice === "string")
                state = found;
        }
        if (!poll)
            offer = offer ?? { tiers: [], disk: "unknown", recommended: "off", uses: [] };
        if (wanted !== "" && !(wanted === "remove" ? state?.kept <= 1e6
                               : state?.choice === wanted || state?.step === "unfit" && state.tier === wanted))
            undone = wanted;
        wanted = "";
        // Done: which models are in use is in the other answer.
        const finished = atWork && state !== null && state.step === "";
        now = state;
        if (finished)
            ask(program + " tiers; " + program + " state");
    }

    P5Support.DataSource {
        id: source
        engine: "executable"
        onNewData: (command, data) => {
            disconnectSource(command);
            if (!command.endsWith(" # " + page.asked))
                return;
            page.busy = false;
            page.answered(data.stdout, command.startsWith(page.program + " state"));
        }
    }

    Timer {
        interval: 1000
        repeat: true
        running: page.current && page.atWork
        onTriggered: if (!page.busy)
            page.ask(page.program + " state")
    }

    ColumnLayout {
        spacing: Kirigami.Units.largeSpacing

        Kirigami.InlineMessage {
            visible: page.failed
            type: Kirigami.MessageType.Error
            text: "Vesper could not find out what was chosen."
            Layout.fillWidth: true
        }
        Kirigami.InlineMessage {
            visible: page.trouble !== ""
            type: page.step === "offline" ? Kirigami.MessageType.Information : Kirigami.MessageType.Error
            objectName: "aiTrouble"
            text: page.trouble
            Layout.fillWidth: true
        }

        QQC2.Label {
            text: "It runs on this computer. Nothing you write or ask leaves it."
                  + (page.used ? " It helps to " + page.offer.uses.join(", and to ") + "."
                     : page.offer?.tiers.length > 0 ? " Nothing in Vesper uses it at the moment." : "")
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.margins: Kirigami.Units.largeSpacing
            Layout.bottomMargin: 0
        }

        ColumnLayout {
            visible: page.now !== null
            spacing: Kirigami.Units.largeSpacing
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
            Accessible.role: Accessible.Grouping
            Accessible.name: "AI on this computer"

            Repeater {
                id: choices
                // The arrow keys go from one to the next that can be chosen, as in any group of these.
                function move(from, step) {
                    for (let i = from + step; i >= 0 && i < count; i += step) {
                        const next = itemAt(i);
                        if (!next.enabled)
                            continue;
                        next.forceActiveFocus(Qt.TabFocusReason);
                        next.click();
                        return;
                    }
                }
                // Only their names: with anything that changes in it, every button would be made anew, and the
                // keyboard focus would go with the old one.
                model: ["off"].concat(page.tiers.map(tier => tier.tier))
                QQC2.RadioButton {
                    id: choice
                    required property string modelData
                    readonly property var tier: page.tiers.find(tier => tier.tier === modelData) ?? { tier: modelData, fits: "yes", room: true, download: 0 }
                    required property int index
                    // One stop for Tab: the marked one, or Off if that isn't here any more.
                    activeFocusOnTab: checked || tier.tier === "off" && page.shown !== "off" && !page.tiers.some(tier => tier.tier === page.shown)
                    Keys.onReturnPressed: click()
                    Keys.onEnterPressed: click()
                    Keys.onUpPressed: choices.move(index, -1)
                    Keys.onDownPressed: choices.move(index, 1)
                    readonly property bool best: tier.tier !== "off" && page.used && tier.tier === page.offer?.recommended
                    readonly property string details: !tier.room && !(page.now?.choice === tier.tier && page.now.ready === tier.tier) ? "There isn't enough room on the disk for it."
                        : tier.fits === "unknown" ? "On your graphics card, if it has enough memory."
                        : page.about[tier.tier]
                    objectName: "ai-" + tier.tier
                    // The chosen one can be chosen again, to try once more.
                    enabled: tier.room || tier.tier === page.now?.choice
                    checked: page.shown === tier.tier
                    text: page.names[tier.tier] + (best ? "  ·  Recommended" : "")
                          + (tier.download > 0 ? "  ·  " + page.gigabytes(tier.download) : "")
                    Accessible.description: details
                    Layout.fillWidth: true
                    // What is marked, whoever marked it: a click must not cut the button off from that.
                    onToggled: {
                        page.picked = tier.tier;
                        checked = Qt.binding(() => page.shown === tier.tier);
                    }
                    onVisualFocusChanged: if (visualFocus)
                        page.reveal(choice)

                    contentItem: ColumnLayout {
                        spacing: 0
                        QQC2.Label {
                            text: choice.text
                            font.weight: Font.DemiBold
                            leftPadding: choice.indicator.width + choice.spacing
                            wrapMode: Text.Wrap
                            Layout.fillWidth: true
                            Accessible.ignored: true // The button's name and description.
                        }
                        QQC2.Label {
                            text: choice.details
                            leftPadding: choice.indicator.width + choice.spacing
                            wrapMode: Text.Wrap
                            opacity: 0.8
                            Layout.fillWidth: true
                            Accessible.ignored: true
                        }
                    }
                }
            }
        }
        QQC2.Label {
            visible: page.offer !== null && page.offer.tiers.every(tier => tier.fits === "no")
            text: page.offer?.tiers.length > 0 ? "This computer can't run it: " + page.offer.tiers[0].why + "."
                                               : "This computer couldn't be looked at, so there is nothing else to choose."
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }

        ColumnLayout {
            visible: page.step === "checking" || page.step === "downloading" || page.step === "waiting"
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
            QQC2.Label {
                objectName: "aiProgress"
                text: page.step === "downloading" ? "Downloading " + page.names[page.now.tier] + ": " + page.gigabytes(page.now.done) + " of " + page.gigabytes(page.now.total)
                                                  : page.step === "waiting" ? "Waiting for the connection" : "Getting ready"
                wrapMode: Text.Wrap
                Layout.fillWidth: true
            }
            QQC2.ProgressBar {
                Layout.fillWidth: true
                indeterminate: page.step !== "downloading"
                to: Math.max(1, page.now?.total ?? 1)
                value: page.now?.done ?? 0
                Accessible.name: "Download"
            }
            QQC2.Label {
                text: "It goes on when you close Settings."
                color: Kirigami.Theme.disabledTextColor
                wrapMode: Text.Wrap
                Layout.fillWidth: true
            }
        }

        QQC2.Button {
            id: apply
            objectName: "aiApply"
            // What it does: the marked one, or the same again if something is wrong or newer.
            readonly property bool other: page.picked !== "" && page.picked !== (page.now?.choice || "off")
            readonly property string wish: other ? page.picked
                                         : page.troubled && page.step !== "unfit" ? page.now.tier
                                         : page.newer ? page.now.ready : ""
            readonly property bool here: page.tiers.some(tier => tier.tier === wish && tier.download === 0)
            visible: page.now !== null
            enabled: wish !== ""
            text: wish === "" ? "Nothing to Change"
                  : !other ? (page.troubled ? "Try Again" : "Download the Newer Version")
                  : wish === "off" ? "Switch AI Off"
                  : here ? "Switch On " + page.names[wish]
                  : "Download " + page.names[wish] + " and Switch It On"
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.topMargin: Kirigami.Units.largeSpacing
            onClicked: page.choose(wish)
            Keys.onReturnPressed: click()
            Keys.onEnterPressed: click()
            onVisualFocusChanged: if (visualFocus)
                page.reveal(this)
        }

        QQC2.Label {
            objectName: "aiNote"
            visible: page.tiers.length > 0
            // What the choice means: who sees the download, and what an open disk is for what AI writes down.
            text: "The download comes from Hugging Face. It and the network that sends its files see this computer's address and which file it gets."
                  + (page.offer?.disk === "unencrypted" || page.offer?.disk === "partly"
                     ? " This disk isn't " + (page.offer.disk === "partly" ? "all " : "") + "encrypted: whoever takes it out can read what AI saves about your files, as they can the files." : "")
            color: Kirigami.Theme.disabledTextColor
            wrapMode: Text.Wrap
            Layout.fillWidth: true
            Layout.leftMargin: Kirigami.Units.largeSpacing
            Layout.rightMargin: Kirigami.Units.largeSpacing
        }

        Kirigami.Separator {
            visible: remove.visible
            Layout.fillWidth: true
        }
        QQC2.Button {
            id: remove
            objectName: "aiRemove"
            // Off keeps them, for somebody who only tries what it is like without.
            // So can what is left of one that was never finished.
            visible: page.now !== null && (page.now.choice || "off") === "off" && page.now.kept > 1e6
            text: "Delete the Downloaded Files (" + page.gigabytes(page.now?.kept ?? 0) + ")"
            icon.name: "edit-delete"
            Layout.leftMargin: Kirigami.Units.largeSpacing
            onClicked: {
                if (activeFocus)
                    page.focusMarked();
                page.wanted = "remove";
                page.undone = "";
                page.ask(page.program + " remove; " + page.program + " tiers; " + page.program + " state");
            }
            Keys.onReturnPressed: click()
            Keys.onEnterPressed: click()
            onVisualFocusChanged: if (visualFocus)
                page.reveal(this)
        }
    }
}
