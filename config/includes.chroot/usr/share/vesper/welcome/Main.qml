// Welcome to Vesper: a short set of pages shown in the live session and at a new user's first
// login. One window, a heading, a paragraph or two and at most two buttons per page, and a
// footer (Skip or Back, page dots, Next or Finish). Designed after KDE's Welcome Center
// (modes, footer, page layout); written anew, no KDE file is used.
//
// Run by Qt's qml runtime through /usr/local/bin/vesper-welcome, which passes the mode:
//   --live | (nothing: first login), --reopened (started by hand: every page is shown),
//   --installer (the installer's launcher exists on this system).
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
    color: Kirigami.Theme.backgroundColor

    // The command line's words after "--" (tests set it).
    property var argv: Qt.application.arguments
    // Qt gives a list that is not a JS array, so it is copied first.
    readonly property var words: Array.prototype.slice.call(argv)
    readonly property string mode: words.indexOf("--live") >= 0 ? "live" : "first-login"
    readonly property bool reopened: words.indexOf("--reopened") >= 0
    readonly property bool installerAvailable: words.indexOf("--installer") >= 0

    // plasma-nm's NetworkStatus.connectivity: 4 is Full (NetworkManager's value; checked
    // against plasma-nm 6.3.4 in trixie); None, Portal, Limited and Unknown are the others. -1 when plasma-nm's QML module can't be loaded.
    readonly property int connectivityFull: 4
    readonly property int connectivity: networkProbe.status === Loader.Ready ? networkProbe.item.connectivity : -1
    readonly property bool connected: connectivity === connectivityFull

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
            if (installerAvailable)
                return { title: "Welcome to Vesper", paragraphs: [pitch],
                         buttons: [{ text: "Install Vesper", command: "kioclient6 exec /usr/share/applications/calamares-install-debian.desktop" },
                                   { text: "Keep trying", command: "next" }] };
            return { title: "Welcome to Vesper", paragraphs: [pitch, "To install it, use the Install icon on the desktop."],
                     buttons: [{ text: "Keep trying", command: "next" }] };
        }
        if (id === "network") {
            const state = connected ? "This computer is connected to a network."
                                    : "This computer isn't connected to a network yet.";
            const paragraphs = [state];
            if (mode === "live")
                paragraphs.push("Without a network, installing Vesper, the preinstalled apps, the launcher and Settings all work. Discover and Flathub, updates and the web need the internet.",
                                "Changes made in the live session are lost when you shut down.");
            else
                paragraphs.push("Vesper works without a network; Discover, updates and the web need one.");
            return { title: "Network", paragraphs: paragraphs, buttons: [settings] };
        }
        if (id === "welcome")
            return { title: "Welcome to Vesper", buttons: [],
                     paragraphs: ["A quick look around before you start. Everything you see here can be changed later in Settings."] };
        return { title: "Finding your way", buttons: [{ text: "Open Settings", command: "vesper-settings" }],
                 paragraphs: ["The launcher opens with the Meta key or the dock's first button; it searches apps, files and settings. The dock holds your apps, and the top bar has the tray and the clock.",
                              "Settings has the everyday options, and File Search for what the launcher can find."] };
    }

    readonly property var page: content(currentId)

    Tokens {
        id: tokens
        dark: Kirigami.Theme.backgroundColor.hslLightness < 0.5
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
            color: Kirigami.Theme.backgroundColor
        }
        // The page fills the window; its size doesn't come from its content.
        implicitWidth: 0
        implicitHeight: 0

        footer: QQC2.ToolBar {
            objectName: "footer"
            contentItem: RowLayout {
                QQC2.Button {
                    objectName: "backButton"
                    text: root.first ? "Skip" : "Back"
                    Accessible.name: text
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
                                opacity: index === root.index ? 1 : 0.5
                            }
                        }
                    }
                }
                QQC2.Button {
                    objectName: "nextButton"
                    text: root.last ? "Finish" : "Next"
                    highlighted: true
                    Accessible.name: text
                    onClicked: root.last ? root.close() : root.next()
                }
            }
        }

        QQC2.ScrollView {
            id: scroll
            anchors.fill: parent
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
                    Component.onCompleted: root.heading = headingItem
                }

                Repeater {
                    model: root.page.paragraphs
                    QQC2.Label {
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
                        QQC2.Button {
                            required property var modelData
                            required property int index
                            objectName: "pageButton" + index
                            text: modelData.text
                            Accessible.name: text
                            onClicked: modelData.command === "next" ? root.next() : root.run(modelData.command)
                        }
                    }
                }
            }
        }
    }

    // The current page's heading, which takes focus when the page changes.
    property Item heading: null
}
