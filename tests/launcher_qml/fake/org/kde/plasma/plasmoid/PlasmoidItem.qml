import QtQuick

Item {
    property var preferredRepresentation
    property var compactRepresentation
    property var fullRepresentation
    property bool activationTogglesExpanded
    property string toolTipMainText
    property string toolTipSubText

    function i18n(text) {
        return text;
    }
}
