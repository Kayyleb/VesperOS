import QtQuick
import QtQuick.Window
import QtTest
import org.kde.kirigami as Kirigami

// With a plasma-nm module that fails to load: Welcome still opens, the connection
// state is unknown, so the Network page stays and offers the settings button. The window
// keeps the size it picks for itself here (the other suite sets one).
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
                compare(app.pages.slice(), ["welcome", "network", "tour"])
                app.go("network")
                compare(app.page.buttons.length, 1)
                compare(app.page.buttons[0].text, "Wi-Fi & Network settings")
                // Unknown, so no claim either way: this machine may well be online.
                verify(app.page.paragraphs[0].indexOf("Check or change") === 0)
                verify(app.page.paragraphs.join(" ").indexOf("isn't connected") < 0)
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
                const unit = Kirigami.Units.gridUnit
                compare(app.minimumWidth, unit * 22)
                compare(app.minimumHeight, unit * 20)
                // 36 by 30 grid units, at most 90% of the usable screen, never under the minimum.
                const wantWidth = app.fit(unit * 36, unit * 22, Screen.desktopAvailableWidth)
                const wantHeight = app.fit(unit * 30, unit * 20, Screen.desktopAvailableHeight)
                compare(app.width, wantWidth)
                compare(app.height, wantHeight)
                verify(app.width <= unit * 36 && app.height <= unit * 30, "never bigger than 36 by 30 grid units")
                verify(app.width <= Math.max(unit * 22, Screen.desktopAvailableWidth * 0.9), "within 90% of the screen's width")
                verify(app.height <= Math.max(unit * 20, Screen.desktopAvailableHeight * 0.9), "within 90% of the screen's height")
            }
        }
    }
}
