// tst_Fallback.qml
//
// With a plasma-nm module that fails to load: Welcome still opens, the connection
// state is unknown, so the Network page stays and offers the settings button. The window
// keeps the size it picks for itself here (the other suite sets one).
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Window
import QtTest
import org.kde.kirigami as Kirigami

Item {
    Main {
        id: app
        argv: ["qml6", "Main.qml"]

        TestCase {
            name: "WelcomeWithoutPlasmaNM"
            when: windowShown
            parent: app.contentItem

            function test_network_page_without_the_module() {
                app.argv = ["qml6", "Main.qml"]
                app.go("welcome")
                verify(app.visible, "the window opens although the module doesn't load")
                compare(app.connectivity, -1)
                compare(app.connected, false)
                compare(app.pages.slice(), ["welcome", "network", "look", "apps", "tour"])
                app.go("network")
                compare(app.page.buttons.length, 2)
                compare(app.page.buttons[1].text, "Wi-Fi & Network settings")
                // Unknown, so no claim either way: this machine may well be online.
                compare(app.page.lines.length, 1)
                verify(app.page.lines[0].indexOf("connected") < 0)
            }

            function test_live_pages_without_the_module() {
                app.argv = ["qml6", "Main.qml", "--live"]
                compare(app.pages.slice(), ["live", "network"])
            }

            function test_fit() {
                compare(app.fit(900, 400, 2000), 900, "room to spare")
                compare(app.fit(900, 400, 800), 720, "cut to 90% of the screen")
                compare(app.fit(900, 400, 300), 400, "never under the minimum")
                compare(app.fit(300, 400, 2000), 400)
            }

            function test_default_size() {
                const unit = app.unit
                verify(unit >= Kirigami.Units.gridUnit)
                compare(app.minimumWidth, Math.min(unit * 22, Screen.desktopAvailableWidth))
                compare(app.minimumHeight, Math.min(unit * 20, Screen.desktopAvailableHeight))
                // 34 by 28 grid units, at most 90% of the usable screen, never under the minimum.
                const wantWidth = app.fit(unit * 34, app.minimumWidth, Screen.desktopAvailableWidth)
                const wantHeight = app.fit(unit * 28, app.minimumHeight, Screen.desktopAvailableHeight)
                compare(app.width, wantWidth)
                compare(app.height, wantHeight)
                verify(app.width <= unit * 34 && app.height <= unit * 28, "never bigger than 34 by 28 grid units")
                verify(app.width <= Math.max(unit * 22, Screen.desktopAvailableWidth * 0.9), "within 90% of the screen's width")
                verify(app.height <= Math.max(unit * 20, Screen.desktopAvailableHeight * 0.9), "within 90% of the screen's height")
            }
        }
    }
}
