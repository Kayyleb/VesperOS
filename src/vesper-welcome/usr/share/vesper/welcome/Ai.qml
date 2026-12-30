// Ai.qml
//
// Welcome's page about AI on this computer: Off, and each tier that this computer can run, as equal
// cards of which none is picked in advance. The command vesper-ai says what there is and what was
// chosen, and does all the work. Nothing of AI runs before this page is made, and then only that
// command's look at the computer's files.
//
// Picking a card only marks it: with the arrow keys one passes over several, and each is a download of
// gigabytes. The page's main button makes it so (Main.qml).
//
// Author: Kayyleb
// Created: 2026-12-29
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

ColumnLayout {
    id: ai

    required property int unit // Main.qml's, which follows the font.
    required property Tokens colors // The window's.
    required property string helper

    // What "vesper-ai tiers" and "vesper-ai state" say; undefined until they have answered.
    property var offer
    property var now
    property string asking: "" // The command at work.
    // The card somebody has clicked, until the main button is pressed.
    property string picked: ""

    readonly property bool known: offer !== undefined && now !== undefined
    readonly property var tiers: (offer?.tiers ?? []).filter(tier => tier.fits !== "no")
    // One that was chosen earlier is shown as such.
    readonly property string shown: picked || (now?.choice ?? "")
    // What the main button has to do: "" if nothing. Choosing the same again tries again.
    readonly property string wish: picked !== "" && (picked !== now?.choice || troubled) ? picked : ""
    readonly property bool atWork: ["checking", "downloading", "waiting", "offline"].includes(now?.step)
    readonly property bool troubled: ["offline", "space", "unfit", "failed"].includes(now?.step)

    readonly property var names: ({ off: "Off", basic: "Basic", standard: "Standard", performance: "Performance", plus: "Plus" })
    readonly property var about: ({ off: "Everything in Vesper works without it.",
                                    basic: "The smallest and quickest.",
                                    standard: "Better answers.",
                                    performance: "Better still, on your graphics card.",
                                    plus: "The best, and by far the largest." })

    // A card has the keyboard focus: it has to be in view, also in a small window.
    signal reached(Item choice)

    function gigabytes(count) {
        return (count / 1e9).toFixed(1) + " GB";
    }

    // What is special about a tier's card, or what it is.
    function words(tier) {
        if (now?.tier === tier.tier && now.step !== "" && picked === "") {
            switch (now.step) {
            case "downloading": return "Downloading, " + Math.floor(100 * now.done / Math.max(1, now.total)) + "%. It goes on when you close Welcome.";
            case "checking": return "Getting ready. It goes on when you close Welcome.";
            case "waiting":
            case "offline": return "The download can't be reached right now. It goes on by itself.";
            case "space": return "There wasn't enough room on the disk.";
            case "unfit": return "This computer can't run it after all: " + now.why + ".";
            default: return "That didn't work. Choose it again to try once more.";
            }
        }
        if (!tier.room)
            return "There isn't enough room on the disk for it.";
        if (now?.choice === tier.tier && now.ready === tier.tier && now.step === "")
            return "It is on.";
        return tier.fits === "unknown" ? "On your graphics card, if it has enough memory." : about[tier.tier];
    }

    readonly property string sentence: {
        if (!known)
            return " ";
        if (offer.tiers.length === 0)
            return "This computer couldn't be looked at, so there is nothing to choose now.";
        if (tiers.length === 0)
            return "This computer can't run it: " + offer.tiers[0].why + ".";
        if (now.tier === "off" && now.step === "failed")
            return "AI couldn't be switched off. Choose Off again to try once more.";
        return " ";
    }

    // Small print, at the bottom of the page. AI writes down what it finds in the files.
    readonly property string note: {
        if (!known || tiers.length === 0)
            return "";
        const download = "The download comes from Hugging Face, which sees this computer's address and which file it gets.";
        if (offer.disk !== "unencrypted" && offer.disk !== "partly")
            return download;
        return download + " This disk isn't " + (offer.disk === "partly" ? "all " : "")
                        + "encrypted: whoever takes it out can read what AI saves about your files, as they can the files.";
    }

    function ask(command) {
        asking = command;
        helperRuns.connectSource(command);
    }

    function refresh() {
        if (visible && asking === "")
            ask(helper + (offer === undefined ? " tiers; " + helper : "") + " state");
    }

    // The main button was pressed. The answer comes when the choice is written down, so what follows
    // is about the new one.
    function choose() {
        if (asking !== "")
            helperRuns.disconnectSource(asking);
        ask(helper + " choose " + wish + "; " + helper + " state");
        now = Object.assign({}, now, { choice: wish, step: wish === "off" ? "" : "checking", tier: wish });
        picked = "";
    }
    // From the click until the helper has answered: Welcome's end would stop it.
    readonly property bool pending: asking.startsWith(helper + " choose ")

    // One line of JSON for each question. One that can't be read counts as a computer that can't be
    // looked at, and as nothing chosen.
    function answered(text) {
        asking = "";
        let state;
        for (const line of text.trim().split("\n")) {
            let found = {};
            try {
                found = JSON.parse(line);
            } catch (error) {
            }
            if (Array.isArray(found?.tiers))
                offer = found;
            else if (typeof found?.choice === "string")
                state = found;
        }
        offer = offer ?? { tiers: [], disk: "unknown", recommended: "off" };
        now = state ?? { choice: "", ready: "", step: "", tier: "" };
    }

    P5Support.DataSource {
        id: helperRuns
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            ai.answered(data.stdout);
        }
    }

    Timer {
        interval: 1000
        repeat: true
        running: ai.visible && ai.atWork
        onTriggered: ai.refresh()
    }

    // Also when the page comes back: it goes on meanwhile.
    onVisibleChanged: refresh()
    Component.onCompleted: refresh()

    spacing: Math.round(unit * 0.5)

    ColumnLayout {
        objectName: "aiChoices"
        visible: ai.tiers.length > 0
        spacing: Math.round(ai.unit * 0.3)
        Layout.fillWidth: true
        Accessible.role: Accessible.Grouping
        Accessible.name: "AI on this computer"

        Repeater {
            // The same card for Off as for the others.
            model: ai.tiers.length > 0 ? [{ tier: "off", room: true, size: 0 }].concat(ai.tiers) : []
            Choice {
                id: card
                required property var modelData
                required property int index
                readonly property bool best: modelData.tier === ai.offer.recommended && modelData.tier !== "off"
                readonly property string details: modelData.tier === "off" ? ai.about.off : ai.words(modelData)
                readonly property string size: modelData.size > 0 ? ai.gigabytes(modelData.size) : ""
                objectName: "ai-" + modelData.tier
                colors: ai.colors
                onReached: choice => ai.reached(choice)
                text: ai.names[modelData.tier]
                Accessible.description: [best ? "Recommended for this computer." : "", details, size ? "Download: " + size + "." : ""].filter(part => part !== "").join(" ")
                enabled: modelData.room
                picked: ai.shown === modelData.tier
                only: ai.shown === "" && index === 0
                radius: ai.colors.cardRadius
                Layout.fillWidth: true
                implicitHeight: Math.max(row.implicitHeight + ai.unit * 0.6, ai.unit * 2.4)
                onClicked: ai.picked = modelData.tier

                background: Rectangle {
                    radius: card.radius
                    color: card.hovered || card.picked ? ai.colors.hover : "transparent"
                    border.width: card.picked ? 2 : 1
                    border.color: card.picked ? ai.colors.text : ai.colors.border
                }
                contentItem: Item {
                    RowLayout {
                        id: row
                        anchors { left: parent.left; right: parent.right; verticalCenter: parent.verticalCenter; margins: ai.unit * 0.6 }
                        spacing: ai.unit * 0.7
                        opacity: card.enabled ? 1 : 0.6

                        Mark {
                            objectName: "mark-ai-" + card.modelData.tier
                            unit: ai.unit
                            fill: card.picked ? ai.colors.text : "transparent"
                            ink: card.picked ? ai.colors.window : "transparent"
                            border.width: card.picked ? 0 : 1
                            border.color: ai.colors.sub
                            Layout.preferredWidth: width
                            Layout.preferredHeight: height
                        }
                        ColumnLayout {
                            spacing: 0
                            Layout.fillWidth: true
                            QQC2.Label {
                                text: card.text + (card.best ? "  ·  Recommended" : "")
                                color: ai.colors.text
                                font.weight: Font.DemiBold
                                elide: Text.ElideRight
                                Layout.fillWidth: true
                                Accessible.ignored: true // The card's name and description.
                            }
                            QQC2.Label {
                                objectName: "words-ai-" + card.modelData.tier
                                text: card.details
                                color: ai.colors.sub
                                wrapMode: Text.Wrap
                                Layout.fillWidth: true
                                Accessible.ignored: true
                            }
                        }
                        QQC2.Label {
                            visible: text !== ""
                            text: card.size
                            color: ai.colors.sub
                            Accessible.ignored: true
                        }
                    }
                }
            }
        }
    }

    QQC2.Label {
        objectName: "aiSentence"
        text: ai.sentence
        color: ai.colors.sub
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        Layout.fillWidth: true
        Accessible.role: Accessible.StaticText
        Accessible.name: text
        Accessible.ignored: text === " "
    }
}
