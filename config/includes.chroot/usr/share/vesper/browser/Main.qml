// Main.qml
//
// The small window shown while Brave Origin is installed, the first time the browser is
// opened. Run by /usr/local/bin/vesper-browser with qml6; it starts
// vesper-browser-install.service, shows the progress that writes to its status file
// (/usr/lib/vesper/browser-install says what a line means), and exits with 10 once Brave is
// ready, so vesper-browser opens it. Offline it tries again every few seconds.
// The files it needs are checked at build time (config/hooks/live/0250-brave.hook.chroot).
//
// Author: Kayyleb
// Created: 2026-12-22
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasma5support as P5Support

QQC2.ApplicationWindow {
    id: root

    // The Wayland app id is this domain reversed plus the binary's name, org.vesper.browser.qml,
    // which names this window's desktop file (its icon). Qt reads it when the window is first shown.
    visible: false
    Component.onCompleted: {
        Qt.application.domain = "browser.vesper.org";
        root.visible = true;
        start();
    }

    title: "Brave Origin"
    width: Kirigami.Units.gridUnit * 24
    height: Math.max(minimumHeight, content.implicitHeight + Kirigami.Units.gridUnit * 3)
    minimumWidth: Kirigami.Units.gridUnit * 18
    minimumHeight: Kirigami.Units.gridUnit * 13
    color: Kirigami.Theme.backgroundColor

    // The exit status that means "open Brave"; 0 (closed) doesn't. Tests turn it off with -1.
    property int exitReady: 10
    readonly property string startCommand: "systemctl start --no-block vesper-browser-install.service"
    // Tests point it at a file of their own.
    property string statusFile: "/run/vesper-browser/status"
    property int pollInterval: 300
    property int retryInterval: 8000

    // The run whose result was already handled: the file still holds it until the next run
    // writes its first line. vesper-browser passes the run an earlier window left in the file: "--stale=RUN".
    property string handled: {
        const word = Array.prototype.slice.call(Qt.application.arguments).find(a => a.startsWith("--stale="));
        return word ? word.slice("--stale=".length) : "";
    }
    property string step: "prepare"
    property int percent: -1
    property string problem: ""

    signal commandRun(string command)
    signal ready

    // While a run is going, systemctl joins it instead of starting another, so its lines must
    // still count: only a result marks a run as handled.
    function start() {
        commandRun(startCommand);
        // The time makes each source name new: the engine runs a name once.
        launcher.connectSource(startCommand + " # " + Date.now());
    }

    function retry() {
        problem = "";
        step = "prepare";
        percent = -1;
        start();
    }

    // One line: RUN STATE [DETAIL].
    function take(line) {
        const words = line.trim().split(" ");
        if (words.length < 2 || words[0] === handled)
            return;
        const state = words[1];
        if (state === "failed") {
            handled = words[0];
            problem = words[2] || "install";
            return;
        }
        if (state === "done") {
            handled = words[0];
            problem = "";
            step = "done";
            percent = 100;
            ready();
            return;
        }
        // Trying again on its own while offline: keep saying so until something arrives.
        if (problem === "offline" && state === "prepare")
            return;
        problem = "";
        step = state;
        percent = words.length > 2 && /^[0-9]+$/.test(words[2]) ? Math.min(100, parseInt(words[2])) : -1;
    }

    onReady: {
        if (exitReady >= 0)
            Qt.exit(exitReady);
    }

    readonly property string heading: ({
            "": "Getting your browser ready",
            "offline": "Connect to the internet",
            "server": "Brave's download didn't work",
            "space": "Not enough free space",
            "pending": "An update didn't finish"
        })[problem] ?? "Brave Origin wasn't installed"
    readonly property string explanation: ({
            "": "Vesper is downloading Brave Origin straight from Brave, just this once. It opens by itself when it's done.",
            "offline": "Vesper downloads Brave Origin the first time you open it. This continues by itself once you're online.",
            "server": "Brave's server didn't answer as expected. If this network has a sign-in page, sign in first; otherwise try again in a few minutes.",
            "space": "Brave Origin needs about 600 MB. Free up some space, then try again.",
            "pending": "An earlier software update or installation on this computer was cut short, and Brave Origin can't be installed until that is finished. An administrator can do that in a terminal with: sudo /usr/lib/vesper/browser-install --repair",
            "denied": "Only someone using this computer directly can install the browser, or an administrator with: sudo apt install brave-origin"
        })[problem] ?? "Something went wrong while installing it. Trying again usually fixes this."
    readonly property string progressText: {
        const amount = percent >= 0 ? " " + percent + "%" : "";
        switch (step) {
        case "wait":
            return "Waiting for another update to finish…";
        case "download":
            return "Downloading…" + amount;
        case "install":
            return "Installing…" + amount;
        case "done":
            return "Opening Brave Origin…";
        }
        return "Starting…";
    }

    P5Support.DataSource {
        id: launcher
        engine: "executable"
        onNewData: (source, data) => {
            disconnectSource(source);
            // systemctl itself refused: this session may not start the service.
            if (data["exit code"] !== 0)
                root.problem = "denied";
        }
    }

    Timer {
        running: root.visible
        interval: root.pollInterval
        repeat: true
        onTriggered: {
            const request = new XMLHttpRequest();
            request.onreadystatechange = () => {
                if (request.readyState === XMLHttpRequest.DONE && request.responseText)
                    root.take(request.responseText);
            };
            request.open("GET", "file://" + root.statusFile);
            request.send();
        }
    }

    Timer {
        running: root.problem === "offline"
        interval: root.retryInterval
        repeat: true
        onTriggered: root.start()
    }

    Shortcut {
        sequences: [StandardKey.Close, "Escape"]
        onActivated: root.close()
    }

    ColumnLayout {
        id: content
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.margins: Kirigami.Units.gridUnit * 1.5
        spacing: Kirigami.Units.largeSpacing

        Kirigami.Icon {
            source: "brave-origin"
            Layout.alignment: Qt.AlignHCenter
            implicitWidth: Kirigami.Units.iconSizes.huge
            implicitHeight: Kirigami.Units.iconSizes.huge
        }
        Kirigami.Heading {
            objectName: "heading"
            level: 2
            text: root.heading
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            Layout.fillWidth: true
            Accessible.role: Accessible.Heading
            Accessible.name: text
        }
        QQC2.Label {
            objectName: "explanation"
            text: root.explanation
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
            Layout.fillWidth: true
        }
        QQC2.ProgressBar {
            objectName: "progress"
            visible: root.problem === ""
            from: 0
            to: 100
            value: Math.max(0, root.percent)
            indeterminate: root.percent < 0
            Layout.fillWidth: true
            Accessible.name: root.progressText
        }
        QQC2.Label {
            objectName: "progressText"
            visible: root.problem === ""
            text: root.progressText
            horizontalAlignment: Text.AlignHCenter
            Layout.fillWidth: true
        }
        RowLayout {
            visible: root.problem !== ""
            Layout.alignment: Qt.AlignHCenter
            spacing: Kirigami.Units.smallSpacing
            QQC2.Button {
                objectName: "networkButton"
                visible: root.problem === "offline" || root.problem === "server"
                text: "Wi-Fi & Network settings"
                onClicked: {
                    const command = "kcmshell6 kcm_networkmanagement >/dev/null 2>&1 &";
                    root.commandRun(command);
                    launcher.connectSource(command + " # " + Date.now());
                }
            }
            QQC2.Button {
                objectName: "retryButton"
                text: "Try Again"
                highlighted: true
                onClicked: root.retry()
            }
        }
    }
}
