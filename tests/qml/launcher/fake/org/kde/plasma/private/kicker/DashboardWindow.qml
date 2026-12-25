import QtQuick

// Kicker's full-screen window, as far as the launcher uses it.
Window {
    default property Item mainItem
    property color backgroundColor
    property Item keyEventProxy
    property Item visualParent
    signal keyEscapePressed

    width: 1280
    height: 800
    onMainItemChanged: mainItem.parent = contentItem

    function toggle() {
        visible = !visible;
    }
    function i18n(text, ...values) {
        return values.reduce((t, v, i) => t.replace("%" + (i + 1), v), text);
    }
    function i18np(one, many, n) {
        return i18n(n === 1 ? one : many, n);
    }
}
