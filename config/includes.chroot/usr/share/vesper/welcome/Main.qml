// Welcome to Vesper: a short set of pages shown in the live session and at a new user's first
// login. One window, a heading, a paragraph or two and at most two buttons per page, and a
// footer (Skip or Back, page dots, Next or Finish). Designed after KDE's Welcome Center
// (modes, footer, page layout); written anew, no KDE file is used.
//
// Run by Qt's qml runtime through /usr/local/bin/vesper-welcome, which passes the mode:
//   --live | (nothing: first login), --reopened (started by hand: every page is shown),
//   --installer (the installer's launcher exists on this system), --report-shown (started at
//   login: record that it was seen once it is on screen).
// Commands are fixed strings below, run by Plasma's "executable" engine; nothing typed
// reaches them. Nothing is fetched from the network. The files this needs are checked at
// build time (config/hooks/live/0450-vesper-welcome.hook.chroot).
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
    // 36 by 30 grid units, at most 90% of the usable screen, at least 22 by 20.
    minimumWidth: Kirigami.Units.gridUnit * 22
    minimumHeight: Kirigami.Units.gridUnit * 20
    width: fit(Kirigami.Units.gridUnit * 36, minimumWidth, Screen.desktopAvailableWidth)
    height: fit(Kirigami.Units.gridUnit * 30, minimumHeight, Screen.desktopAvailableHeight)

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
        return "Check or change this computer's connection here.";
    }

    // Emitted with the command each button runs (tests listen).
    signal ran(string command)

    // The pages of this session, by id. The Network page is left out at a first login that
    // is already connected, unless Welcome was opened by hand; it never disappears under
    // someone who is on it.
    property string currentId: mode === "live" ? "live" : "welcome"
    readonly property var pages: {
        const wanted = mode === "live" ? ["live", "network"] : ["welcome", "network", "tour"];
        const keepNetwork = mode === "live" || reopened || !connected || currentId === "network";
        return wanted.filter(id => id !== "network" || keepNetwork);
    }
    readonly property int index: Math.max(0, pages.indexOf(currentId))
    readonly property bool first: index === 0
    readonly property bool last: index === pages.length - 1

    function go(id) {
        currentId = id;
        Qt.callLater(focusHeading);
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

    // What each page says. buttons: at most two; "next" moves on, anything else is a command.
    function content(id) {
        const settings = { text: "Wi-Fi & Network settings", command: "kcmshell6 kcm_networkmanagement" };
        if (id === "live") {
            const pitch = "You're running Vesper from the USB stick. Try it as long as you like, or install it on this computer.";
            const reader = "Screen reader: press Meta+Alt+S to turn it on or off.";
            if (installerAvailable)
                return { title: "Welcome to Vesper", paragraphs: [pitch, reader],
                         buttons: [{ text: "Install Vesper", command: "kioclient exec /usr/share/applications/calamares-install-debian.desktop" },
                                   { text: "Keep trying", command: "next" }] };
            return { title: "Welcome to Vesper", paragraphs: [pitch, "The installer wasn't found in this session, so it can't be installed from here.", reader],
                     buttons: [{ text: "Keep trying", command: "next" }] };
        }
        if (id === "network") {
            const paragraphs = [networkState];
            if (mode === "live")
                paragraphs.push("Without a network, installing Vesper, the preinstalled apps, the launcher and Settings all work. Discover and Flathub, updates and the web need the internet.",
                                "Changes made in the live session are lost when you shut down.");
            else
                paragraphs.push("Vesper works without a network; Discover, updates and the web need one.");
            return { title: "Network", paragraphs: paragraphs, buttons: [settings] };
        }
        if (id === "welcome")
            return { title: "Welcome to Vesper", buttons: [],
                     paragraphs: ["A quick look around before you start. You can open this again any time: search the launcher for Welcome."] };
        return { title: "Finding your way", buttons: [{ text: "Open Settings", command: "vesper-settings" }],
                 paragraphs: ["The launcher opens with the Meta key or the dock's first button; it searches apps, files and settings. The dock holds your apps, and the top bar has the tray and the clock.",
                              "Settings has the everyday options, and File Search for what the launcher can find."] };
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
        background: Rectangle {
            color: root.base
        }
        // The page fills the window; its size doesn't come from its content.
        implicitWidth: 0
        implicitHeight: 0

        // Tab follows this order: the heading, the page's buttons, then the footer. (As the
        // Page's own footer it would come first, and Tab would offer Skip before anything.)
        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            QQC2.ScrollView {
                id: scroll
                Layout.fillWidth: true
                Layout.fillHeight: true
                padding: Kirigami.Units.gridUnit * 1.5
                contentWidth: availableWidth

                ColumnLayout {
                    objectName: "pageContent"
                    width: scroll.availableWidth
                    spacing: Kirigami.Units.largeSpacing

                    Kirigami.Heading {
                        id: headingItem
                        objectName: "heading"
                        level: 1
                        text: root.page.title
                        color: tokens.text
                        wrapMode: Text.Wrap
                        Layout.fillWidth: true
                        Accessible.role: Accessible.Heading
                        Accessible.name: text
                        // Focus goes here on each page and never to the paragraphs, so a screen
                        // reader gets them with the heading.
                        Accessible.description: root.page.paragraphs.join(" ")
                        Component.onCompleted: root.heading = headingItem
                    }

                    Repeater {
                        model: root.page.paragraphs
                        QQC2.Label {
                            objectName: "paragraph"
                            required property string modelData
                            text: modelData
                            color: tokens.text
                            wrapMode: Text.Wrap
                            Layout.fillWidth: true
                            Accessible.role: Accessible.StaticText
                            Accessible.name: text
                        }
                    }

                    RowLayout {
                        spacing: Kirigami.Units.smallSpacing
                        Repeater {
                            model: root.page.buttons
                            PageButton {
                                required property var modelData
                                required property int index
                                objectName: "pageButton" + index
                                text: modelData.text
                                onClicked: modelData.command === "next" ? root.next() : root.run(modelData.command)
                            }
                        }
                    }
                }
            }

            QQC2.ToolBar {
                objectName: "footer"
                position: QQC2.ToolBar.Footer
                Layout.fillWidth: true
                contentItem: RowLayout {
                    PageButton {
                        objectName: "backButton"
                        text: root.first ? "Skip" : "Back"
                        onClicked: root.first ? root.close() : root.back()
                    }
                    Item {
                        Layout.fillWidth: true
                        Layout.preferredHeight: Kirigami.Units.gridUnit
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
                    PageButton {
                        objectName: "nextButton"
                        text: root.last ? "Finish" : "Next"
                        highlighted: true
                        onClicked: root.last ? root.close() : root.next()
                    }
                }
            }
        }
    }

    // Enter presses the focused button, as Space does (Qt's buttons take only Space). Held
    // down, it presses once.
    component PageButton: QQC2.Button {
        Accessible.name: text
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
