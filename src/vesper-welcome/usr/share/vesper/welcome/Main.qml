// Main.qml
//
// Welcome to Vesper: a short set of pages shown in the live session and at a new user's first
// login. Every page has the same layout, centered: a picture, a large heading, one or two
// short lines, whatever the page is about, then one main button and at most one quiet
// alternative; below them Back and the page dots. No two controls on a page do the same
// thing. The modes come from KDE's Welcome Center; written anew, no KDE file is used.
//
// Run by Qt's qml runtime through /usr/bin/vesper-welcome, which passes the mode:
//   --live | (nothing: first login), --reopened (started by hand: every page is shown),
//   --installer (the installer's launcher exists on this system), --zone-unset (the clock is
//   still on the zone the installer starts with), --ai (there is AI to choose, and something that
//   uses it), --report-shown (started at login: record that it was seen once it is on screen).
// Commands are fixed strings below, run by Plasma's "executable" engine; nothing typed
// reaches them. Nothing is fetched from the network, unless somebody clicks Install on the card
// for LibreOffice (Office.qml) or chooses a tier of AI (Ai.qml). The files this needs are checked at
// build time (config/hooks/live/0450-vesper-welcome.hook.chroot).
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import QtQuick.Window
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

QQC2.ApplicationWindow {
    id: root

    // The Wayland app id comes from the organization domain and the binary (qml6):
    // "welcome.vesper.org" makes it org.vesper.welcome.qml, which names this app's desktop
    // file, so KWin shows its icon and the dock groups the window with its launcher. Qt
    // reads it when the window is first shown, so the window waits for it.
    visible: false
    Component.onCompleted: {
        Qt.application.domain = "welcome.vesper.org";
        root.visible = true;
        root.focusHeading();
    }

    title: "Welcome to Vesper"
    // Sizes are in grid units, or in lines of text once the font is larger than those (a grid
    // unit doesn't follow the font).
    property font textFont: Kirigami.Theme.defaultFont // Tests change it.
    font: textFont
    readonly property int unit: Math.max(Kirigami.Units.gridUnit, Math.ceil(metrics.height))
    FontMetrics {
        id: metrics
        font: root.textFont
    }

    // 34 by 28 units, which the pages fill, at most 90% of the usable screen, at least 22 by
    // 20. The same for every page, so the window doesn't jump.
    minimumWidth: Math.min(unit * 22, Screen.desktopAvailableWidth)
    minimumHeight: Math.min(unit * 20, Screen.desktopAvailableHeight)
    width: fit(unit * 34, minimumWidth, Screen.desktopAvailableWidth)
    height: fit(unit * 28, minimumHeight, Screen.desktopAvailableHeight)

    // The size wanted, cut to 90% of the usable screen, but never under the minimum.
    function fit(wanted, minimum, available) {
        return Math.max(minimum, Math.min(wanted, available * 0.9));
    }
    // The window's background; the text colors follow whether it is light or dark.
    property color base: Kirigami.Theme.backgroundColor
    color: base

    // The command line's words after "--" (tests set it).
    property var argv: Qt.application.arguments
    // Qt gives a list that is not a JS array, so it is copied first.
    readonly property var words: Array.prototype.slice.call(argv)
    readonly property string mode: words.indexOf("--live") >= 0 ? "live" : "first-login"
    readonly property bool reopened: words.indexOf("--reopened") >= 0
    readonly property bool installerAvailable: words.indexOf("--installer") >= 0

    // Vesper's own packages update too: its software source is set up.
    readonly property bool vesperUpdates: words.indexOf("--vesper-updates") >= 0

    readonly property bool aiOffered: words.indexOf("--ai") >= 0

    // Nobody picked a time zone, so the first page says so and offers it. Looked at again when
    // the window is back in front, as it is after the settings page it opens.
    property bool zoneSet: false
    readonly property bool zoneAsked: words.indexOf("--zone-unset") >= 0
    readonly property bool zoneUnset: zoneAsked && !zoneSet
    property string zoneCommand: "readlink /etc/localtime" // Tests change it.
    onActiveChanged: {
        if (active && zoneUnset)
            zoneProbe.connectSource(zoneCommand);
    }
    // The first page says something else now, so it is read again. Its second button stays: one
    // that closed Welcome in its place would be easy to hit by mistake.
    onZoneUnsetChanged: {
        if (currentId === "welcome")
            Qt.callLater(focusHeading);
    }

    // The window has drawn a frame: only now has anyone seen it. Until this is recorded, the
    // next login tries again.
    readonly property bool reportShown: words.indexOf("--report-shown") >= 0
    property bool reported: false
    onFrameSwapped: {
        if (reportShown && !reported) {
            reported = true;
            run("vesper-welcome --shown");
        }
    }

    // plasma-nm's NetworkStatus.connectivity, which is NetworkManager's value (checked
    // against plasma-nm 6.3.4 in trixie): 0 Unknown, 1 None, 2 Portal, 3 Limited, 4 Full.
    // -1 when plasma-nm's QML module can't be loaded.
    readonly property int connectivityNone: 1
    readonly property int connectivityFull: 4
    readonly property int connectivity: networkProbe.status === Loader.Ready ? networkProbe.item.connectivity : -1
    readonly property bool connected: connectivity === connectivityFull
    // Only what is known: no claim when the state is unknown, and Portal and Limited are a
    // network that may not lead to the internet.
    readonly property string networkState: {
        if (connected)
            return "This computer is connected to a network.";
        if (connectivity === connectivityNone)
            return "This computer isn't connected to a network yet.";
        if (connectivity > connectivityNone)
            return "This computer is on a network, but it may not reach the internet.";
        return "";
    }

    // Emitted with the command each button runs (tests listen).
    signal ran(string command)

    // The pages of this session, by id. The Network page is left out at a first login that
    // is already connected, unless Welcome was opened by hand; it never disappears under
    // someone who is on it.
    property string currentId: mode === "live" ? "live" : "welcome"
    readonly property var pages: {
        const wanted = mode === "live" ? ["live", "network"] : ["welcome", "network", "look", "ai", "apps", "tour"];
        const keepNetwork = mode === "live" || reopened || !connected || currentId === "network";
        return wanted.filter(id => (id !== "network" || keepNetwork) && (id !== "ai" || aiOffered));
    }
    readonly property int index: Math.max(0, pages.indexOf(currentId))
    readonly property bool first: index === 0
    readonly property bool last: index === pages.length - 1

    // Closed while the Look page still has a choice to set, or LibreOffice's installation or AI's
    // download is just starting: the window goes at once, and the program when that is done, or after a minute if
    // it never is.
    property var quit: () => Qt.quit() // Tests change it.
    property bool leaving: false
    readonly property bool pending: (choices.item?.pending ?? false) || (card.item?.pending ?? false) || (aiCards.item?.pending ?? false)
    readonly property bool done: leaving && !pending
    onDoneChanged: {
        if (done)
            quit();
    }
    onClosing: event => {
        // Only once: Qt.quit() asks the window again, hidden or not, and stops if it refuses.
        if (!leaving && pending) {
            event.accepted = false;
            visible = false;
            leaving = true;
        }
    }
    Timer {
        interval: 60000
        running: root.leaving
        onTriggered: root.quit()
    }

    // The Look page is made when it is first reached, and stays: its last change may still run.
    // So does the card on the page about apps, which only then asks what is installed, and the page
    // about AI: nothing of that runs before.
    property bool lookReached: false
    property bool aiReached: false
    property bool appsReached: false
    property string officeHelper: "/usr/lib/vesper/welcome-libreoffice" // Tests change it.
    property string aiHelper: "vesper-ai" // Tests change it.
    onCurrentIdChanged: {
        if (currentId === "look")
            lookReached = true;
        if (currentId === "ai")
            aiReached = true;
        if (currentId === "apps")
            appsReached = true;
    }

    function go(id) {
        currentId = id;
        scroll.contentY = 0; // Every page starts at its top.
        Qt.callLater(focusHeading);
    }

    // Scroll no more than it takes to have the item in view, with some room around it.
    function reveal(item) {
        const top = item.mapToItem(scroll.contentItem, 0, 0).y - unit;
        const bottom = top + item.height + 2 * unit;
        const most = Math.max(0, scroll.contentHeight - scroll.height);
        scroll.contentY = Math.max(0, Math.min(most, top, Math.max(scroll.contentY, bottom - scroll.height)));
    }

    function next() {
        if (!last)
            go(pages[index + 1]);
    }

    function back() {
        if (!first)
            go(pages[index - 1]);
    }

    function focusHeading() {
        if (heading)
            heading.forceActiveFocus();
    }

    function run(command) {
        ran(command);
        // Detached, so the same button can be used again and the engine never waits.
        launcher.connectSource(command + " >/dev/null 2>&1 &");
    }

    // What a button does: "next" moves on, "choose" does so with the card picked on the page about
    // AI, "close" closes Welcome, anything else is a command.
    function act(command) {
        if (command === "choose") {
            aiCards.item.choose();
            command = "next";
        }
        if (command === "next")
            next();
        else if (command === "close")
            close();
        else
            run(command);
    }

    // What each page says. icon: a theme icon, "" for none (the Look page's cards are its
    // picture), or "vesper" for the logo without its tile (the
    // mark-light.svg or mark-dark.svg here). lines: at most two. note: small print. buttons: the main one, then
    // at most one alternative.
    function content(id) {
        const settings = { text: "Wi-Fi & Network settings", command: "kcmshell6 kcm_networkmanagement" };
        if (id === "live") {
            const page = { icon: "vesper", title: "Welcome to Vesper",
                           note: "Screen reader: Meta+Alt+S turns it on and off." };
            const lost = "Changes you make now are lost when you shut down.";
            if (installerAvailable) {
                page.lines = ["Try it for as long as you like, or install it on this computer.", lost];
                page.buttons = [{ text: "Install Vesper", command: "kioclient exec /usr/share/applications/calamares-install-debian.desktop" },
                                { text: "Try it first", command: "next" }];
            } else {
                page.lines = ["Try it for as long as you like. The installer wasn't found, so it can't be installed from here.", lost];
                page.buttons = [{ text: "Try it", command: "next" }];
            }
            return page;
        }
        if (id === "network")
            return { icon: "network-wireless", title: "With or without internet",
                     lines: [mode === "live" ? "You can install Vesper and use its apps without internet. Discover, updates and the web need it."
                                             : "Vesper and its apps work without internet. Discover, updates and the web need it.",
                             networkState].filter(line => line !== ""),
                     note: "",
                     buttons: [mode === "live" ? { text: "Start using Vesper", command: "close" } : { text: "Continue", command: "next" }, settings] };
        if (id === "welcome")
            return { icon: "vesper", title: "Welcome to Vesper",
                     lines: ["A quick look around before you start.",
                             zoneUnset ? "The clock shows UTC. Is that your time zone?" : "To open this again, search the launcher for Welcome."],
                     note: "Screen reader: Meta+Alt+S turns it on and off.",
                     buttons: [{ text: "Show me around", command: "next" },
                               zoneAsked ? { text: "Set the time zone", command: "kcmshell6 kcm_clock" } : { text: "Not now", command: "close" }] };
        if (id === "look")
            return { icon: "", title: "Make it yours",
                     lines: ["Light or dark, and a color. You can change both later in Settings."],
                     note: "",
                     buttons: [{ text: "Continue", command: "next" }] };
        if (id === "ai") {
            const uses = aiCards.item?.offer?.uses ?? [];
            const wish = aiCards.item?.wish ?? "";
            const none = aiCards.item?.known && aiCards.item.tiers.length === 0;
            return { icon: "", title: "AI, if you want it",
                     lines: none ? ["Everything in Vesper works without it."]
                            : ["It runs on this computer. Nothing you write or ask leaves it."].concat(uses.length > 0 ? ["It helps to " + uses.join(", and to ") + "."] : []),
                     note: aiCards.item?.note ?? "",
                     buttons: [wish === "" ? { text: "Continue", command: "next" }
                                           : { text: wish === "off" ? "Continue without AI" : aiCards.item.here ? "Switch on and continue" : "Download and continue", command: "choose" }] };
        }
        if (id === "apps")
            return { icon: "", title: "Apps and updates",
                     lines: ["Discover is the app store. It finds apps from Debian and Flathub, and brings their updates.",
                             vesperUpdates ? "Vesper's own updates come with them."
                                           : "Vesper's own parts don't update this way yet."],
                     note: "",
                     buttons: [{ text: "Continue", command: "next" }, { text: "Open Discover", command: "plasma-discover" }] };
        return { icon: "user-desktop", title: "Finding your way",
                 lines: ["The launcher opens with the Meta key or the dock's first button. It finds apps, files and settings.",
                         "Your apps are in the dock, the tray and clock in the top bar."],
                 note: "",
                 buttons: [{ text: "Start using Vesper", command: "close" }, { text: "Open Settings", command: "vesper-settings" }] };
    }

    readonly property var page: content(currentId)

    Tokens {
        id: tokens
        dark: root.base.hslLightness < 0.5
    }

    P5Support.DataSource {
        id: launcher
        engine: "executable"
        onNewData: (source, data) => disconnectSource(source)
    }

    P5Support.DataSource {
        id: zoneProbe
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            if (data["exit code"] === 0 && !data.stdout.trim().endsWith("/Atlantic/St_Helena"))
                root.zoneSet = true;
        }
    }

    // plasma-nm's QML module isn't a public API and needs the system bus: a failure to load
    // it leaves only the "Wi-Fi & Network settings" button.
    Loader {
        id: networkProbe
        source: "NetworkProbe.qml"
    }

    // Alt+Right and Alt+Left move between pages (a Kirigami application window would already
    // use them for its page row's Back and Forward, which is why this is a plain window).
    // Plain arrows belong to the choices on later pages, and Escape does nothing, so a key
    // press can't skip a first login.
    Shortcut {
        sequence: "Alt+Right"
        onActivated: root.next()
    }
    Shortcut {
        sequence: "Alt+Left"
        onActivated: root.back()
    }

    QQC2.Page {
        id: view
        anchors.fill: parent
        objectName: "view"
        padding: 0
        background: Rectangle {
            color: root.base
        }
        // The page fills the window; its size doesn't come from its content.
        implicitWidth: 0
        implicitHeight: 0

        // Tab follows this order: the heading, the main button, the alternative, then Back.
        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // Picture, heading and lines, centered in the room above the buttons. They scroll
            // when a small window or a large font leaves too little; the buttons always show.
            // Not a ScrollView: that takes its size from its content, and KDE's makes room for
            // the bar when it shows, so the text would wrap by the bar and the bar show by the
            // text (binding loops). Here the bar lies in the margin beside the text.
            Flickable {
                id: scroll
                Layout.fillWidth: true
                Layout.fillHeight: true
                contentWidth: width
                contentHeight: Math.max(height, block.implicitHeight + 2 * block.margin)
                boundsBehavior: Flickable.StopAtBounds
                clip: true
                QQC2.ScrollBar.vertical: QQC2.ScrollBar {}

                Item {
                    width: scroll.width
                    height: scroll.contentHeight

                    ColumnLayout {
                        id: block
                        objectName: "pageContent"
                        readonly property int margin: Kirigami.Units.gridUnit
                        anchors.centerIn: parent
                        // Short lines are easier to read; the page's own content may be wider.
                        width: Math.min(parent.width - root.unit * 2, root.unit * 27)
                        spacing: Kirigami.Units.largeSpacing

                        Item {
                            objectName: "picture"
                            readonly property bool logo: root.page.icon === "vesper"
                            // Only when it and the words fit; the words don't depend on it.
                            visible: root.page.icon !== ""
                                     && scroll.height >= texts.implicitHeight + Layout.preferredHeight + Layout.bottomMargin
                                                      + block.spacing + 2 * block.margin
                            Layout.alignment: Qt.AlignHCenter
                            Layout.preferredWidth: root.unit * 5
                            Layout.preferredHeight: root.unit * 5
                            Layout.bottomMargin: Kirigami.Units.largeSpacing
                            Accessible.ignored: true
                            Kirigami.Icon {
                                objectName: "pictureIcon"
                                anchors.fill: parent
                                visible: !parent.logo
                                source: parent.logo ? "" : root.page.icon
                                Accessible.ignored: true
                            }
                            // As high as the icons, a little wider. Drawn from the SVG at the
                            // screen's own resolution, so it is sharp at any scale.
                            Image {
                                objectName: "pictureLogo"
                                anchors.centerIn: parent
                                visible: parent.logo
                                source: tokens.dark ? "mark-dark.svg" : "mark-light.svg"
                                height: parent.height
                                width: implicitHeight > 0 ? height * implicitWidth / implicitHeight : height
                                sourceSize.height: Math.ceil(height * Screen.devicePixelRatio)
                                fillMode: Image.PreserveAspectFit
                                Accessible.ignored: true
                            }
                        }

                        ColumnLayout {
                            id: texts
                            spacing: Kirigami.Units.largeSpacing
                            Layout.fillWidth: true

                            Kirigami.Heading {
                                id: headingItem
                                objectName: "heading"
                                level: 1
                                text: root.page.title
                                color: tokens.text
                                font.pointSize: root.textFont.pointSize * 2.2
                                font.weight: Font.DemiBold
                                horizontalAlignment: Text.AlignHCenter
                                wrapMode: Text.Wrap
                                Layout.fillWidth: true
                                Accessible.role: Accessible.Heading
                                Accessible.name: text
                                // Focus goes here on each page and never to the lines, so a screen
                                // reader gets them with the heading.
                                Accessible.description: root.page.lines.concat(root.page.note || []).join(" ")
                                Component.onCompleted: root.heading = headingItem
                            }

                            Repeater {
                                model: root.page.lines
                                QQC2.Label {
                                    objectName: "line"
                                    required property string modelData
                                    required property int index
                                    text: modelData
                                    color: index === 0 ? tokens.text : tokens.sub
                                    font.pointSize: root.textFont.pointSize * 1.1
                                    horizontalAlignment: Text.AlignHCenter
                                    wrapMode: Text.Wrap
                                    Layout.fillWidth: true
                                    Accessible.role: Accessible.StaticText
                                    Accessible.name: text
                                }
                            }
                        }

                        // The Look page's own content.
                        Loader {
                            id: choices
                            objectName: "choices"
                            active: root.lookReached
                            visible: root.currentId === "look"
                            Layout.alignment: Qt.AlignHCenter
                            Layout.topMargin: Kirigami.Units.largeSpacing
                            sourceComponent: Look {
                                unit: root.unit
                                colors: tokens
                                onReached: choice => root.reveal(choice)
                            }
                        }

                        // The page about AI: Off and what this computer can run.
                        Loader {
                            id: aiCards
                            objectName: "aiCards"
                            active: root.aiReached
                            visible: root.currentId === "ai"
                            Layout.fillWidth: true
                            Layout.topMargin: Kirigami.Units.largeSpacing
                            sourceComponent: Ai {
                                helper: root.aiHelper
                                unit: root.unit
                                colors: tokens
                                onReached: choice => root.reveal(choice)
                            }
                        }

                        // The page about apps: LibreOffice in one click.
                        Loader {
                            id: card
                            objectName: "office"
                            active: root.appsReached
                            visible: root.currentId === "apps"
                            Layout.fillWidth: true
                            Layout.topMargin: Kirigami.Units.largeSpacing
                            sourceComponent: Office {
                                helper: root.officeHelper
                                unit: root.unit
                                colors: tokens
                                onReached: item => root.reveal(item)
                            }
                        }
                    }
                }
            }

            ColumnLayout {
                objectName: "actions"
                // As wide as the longest label, but inside the window: a longer one is cut
                // off with an ellipsis.
                Layout.fillWidth: false
                Layout.maximumWidth: view.width - 2 * Kirigami.Units.gridUnit
                Layout.alignment: Qt.AlignHCenter
                Layout.topMargin: Kirigami.Units.smallSpacing
                spacing: Kirigami.Units.smallSpacing
                Repeater {
                    model: root.page.buttons
                    PageButton {
                        required property var modelData
                        required property int index
                        objectName: "pageButton" + index
                        main: index === 0
                        text: modelData.text
                        Layout.fillWidth: true
                        Layout.minimumWidth: root.unit * 14
                        onClicked: root.act(modelData.command)
                    }
                }
                // Room for the second button, so the main one is in the same spot on every page.
                Item {
                    visible: root.page.buttons.length < 2
                    Layout.preferredHeight: backButton.implicitHeight
                }
            }

            QQC2.Label {
                objectName: "note"
                // It keeps its place when empty, so the main button is in the same spot on
                // every page.
                text: root.page.note || " "
                color: tokens.sub
                font.pointSize: root.textFont.pointSize * 0.85
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                Layout.fillWidth: true
                Layout.leftMargin: root.unit
                Layout.rightMargin: root.unit
                Layout.topMargin: Kirigami.Units.smallSpacing
                Accessible.role: Accessible.StaticText
                Accessible.name: text
                Accessible.ignored: root.page.note === ""
            }

            Item {
                objectName: "footer"
                Layout.fillWidth: true
                Layout.preferredHeight: root.unit * 3
                PageButton {
                    id: backButton
                    objectName: "backButton"
                    visible: !root.first
                    text: "Back"
                    anchors.left: parent.left
                    anchors.leftMargin: Kirigami.Units.largeSpacing
                    anchors.verticalCenter: parent.verticalCenter
                    onClicked: root.back()
                }
                Row {
                    objectName: "dots"
                    anchors.centerIn: parent
                    spacing: Kirigami.Units.smallSpacing
                    Accessible.role: Accessible.Indicator
                    Accessible.name: "Page " + (root.index + 1) + " of " + root.pages.length
                    Repeater {
                        model: root.pages.length
                        Rectangle {
                            required property int index
                            width: index === root.index ? Kirigami.Units.gridUnit * 1.2 : Kirigami.Units.gridUnit * 0.5
                            height: Kirigami.Units.gridUnit * 0.5
                            radius: height / 2
                            color: index === root.index ? Kirigami.Theme.highlightColor : tokens.sub
                            opacity: index === root.index ? 1 : 0.7
                        }
                    }
                }
            }
        }
    }

    // The main button is filled with the accent; the others are only text until the pointer or
    // the keyboard is on them. Enter presses the focused button, as Space does (Qt's buttons
    // take only Space). Held down, it presses once.
    component PageButton: QQC2.Button {
        id: button
        property bool main: false
        // From the color scheme, which keeps the text at 4.5:1 or more on the fill (tests set
        // them).
        property color fill: Kirigami.Theme.highlightColor
        property color fillText: Kirigami.Theme.highlightedTextColor
        // The fill under the pointer and while pressed: another shade, opaque, that keeps the
        // text at 4.5:1 too. Darker, but lighter where the fill is too dark for that to show.
        function shade(by) {
            return fill.hslLightness < 0.3 ? Qt.lighter(fill, 1 + 2 * by) : Qt.darker(fill, 1 + by);
        }
        Accessible.name: text
        horizontalPadding: Kirigami.Units.gridUnit
        verticalPadding: Kirigami.Units.gridUnit * (main ? 0.6 : 0.35)
        contentItem: QQC2.Label {
            text: button.text
            color: button.main ? button.fillText : tokens.text
            font.pointSize: root.textFont.pointSize * (button.main ? 1.1 : 1)
            font.weight: button.main ? Font.DemiBold : Font.Normal
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            elide: Text.ElideRight
        }
        background: Rectangle {
            radius: Math.min(tokens.buttonRadius, height / 2)
            color: button.main ? (button.down ? button.shade(0.3) : button.hovered ? button.shade(0.15) : button.fill)
                               : button.hovered || button.down ? tokens.hover : "transparent"
            // Keyboard focus: a ring around the button, clear of its fill.
            Rectangle {
                anchors.fill: parent
                anchors.margins: button.main ? -4 : 0
                radius: parent.radius + (button.main ? 4 : 0)
                color: "transparent"
                border.width: 2
                border.color: tokens.text
                visible: button.visualFocus
            }
        }
        Keys.onReturnPressed: event => press(event)
        Keys.onEnterPressed: event => press(event)
        function press(event) {
            if (!event.isAutoRepeat)
                click();
        }
    }

    // The current page's heading, which takes focus when the page changes.
    property Item heading: null
}
