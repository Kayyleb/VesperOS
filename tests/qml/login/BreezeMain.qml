/*
 * BreezeMain.qml
 *
 * What Vesper's login page needs of Breeze's Main.qml: a page with a list of people and a
 * password field, one without the list, and SDDM's signal and its word for the main screen.
 *
 * Author: Kayyleb
 * Created: 2026-12-29
 * License: GPL-3.0-or-later
 */
import QtQuick
import QtQuick.Controls

Item {
    id: root

    property var commands: []
    property bool primaryScreen: true
    property string notificationMessage
    property alias stack: stack
    property alias list: list
    property alias password: password
    property alias button: button
    property alias typedPassword: typedPassword
    property QtObject sddm: QtObject {
        signal loginFailed
    }

    FocusScope {
        id: stack

        anchors.fill: parent
        focus: true

        FocusScope {
            id: login

            property bool showUserList: true
            property alias userList: list

            focus: true

            ListView {
                id: list

                width: 100
                height: 100
                model: ["Kim", "Sam"]
                delegate: Item {
                    required property string modelData
                    readonly property string name: modelData
                    width: 100
                    height: 20
                }
            }
            TextField {
                id: password

                placeholderText: "Password"
                echoMode: TextInput.Password
                focus: true
            }
            Button {
                id: button

                text: "Log In"
            }
        }
        FocusScope {
            property bool showUserList: false
            property alias userList: hidden

            ListView {
                id: hidden

                model: ["Type in Username and Password"]
                delegate: Item {
                    required property string modelData
                    readonly property string name: modelData
                }
            }
            TextField {
                id: typedPassword

                placeholderText: "Password"
                echoMode: TextInput.Password
            }
        }
    }
}
