// tst_VesperSwitch.qml
//
// VesperSwitch.qml against Vesper's Neutral colour scheme (the default), light and dark:
// colours come from the right theme roles, on and off tracks are told apart by contrast
// (not only by alpha), the knob moves and swaps colour, and RTL, disabled and focus work.
//
// Author: Kayyleb
// Created: 2026-12-21
// License: GPL-3.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtTest
import org.kde.kirigami as Kirigami

Item {
    id: root
    width: 600
    height: 400

    // VesperLightNeutral.colors and VesperDarkNeutral.colors: Window background and text,
    // Selection background and text.
    readonly property var schemes: ({
        light: {background: "#fafafb", text: "#17181b", highlight: "#3f3f46", highlightedText: "#ffffff",
                offAlpha: 0.18, dark: false},
        dark: {background: "#1c1d21", text: "#f2f3f5", highlight: "#e4e4e7", highlightedText: "#111113",
               offAlpha: 0.16, dark: true}
    })

    Component {
        id: themed
        Item {
            property alias on: onSwitch
            property alias off: offSwitch
            property var scheme
            width: 400
            height: 120
            Kirigami.Theme.inherit: false
            Kirigami.Theme.backgroundColor: scheme.background
            Kirigami.Theme.textColor: scheme.text
            Kirigami.Theme.highlightColor: scheme.highlight
            Kirigami.Theme.highlightedTextColor: scheme.highlightedText
            VesperSwitch { id: onSwitch; text: "On"; checked: true }
            VesperSwitch { id: offSwitch; y: 60; text: "Off"; checked: false }
        }
    }

    TestCase {
        name: "VesperSwitch"
        when: windowShown

        function track(s) { return s.indicator }
        function knob(s) { return s.indicator.children[0] }
        function ring(s) { return s.indicator.children[1] }
        function knobCentre(s) { return knob(s).x + knob(s).width / 2 }

        function luminance(c) {
            const lin = v => v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4)
            return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
        }
        function contrast(a, b) {
            const la = luminance(a), lb = luminance(b)
            return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
        }
        // A translucent colour drawn over an opaque one.
        function over(top, under) {
            const a = top.a
            return Qt.rgba(top.r * a + under.r * (1 - a), top.g * a + under.g * (1 - a),
                           top.b * a + under.b * (1 - a), 1)
        }
        function make(mode) {
            const item = createTemporaryObject(themed, root, {scheme: root.schemes[mode]})
            verify(item, "could not create the switches")
            return item
        }

        // design/tokens.json: every accent, with the on-accent colour of its mode.
        readonly property var accents: ({
            light: {neutral: "#3f3f46", sage: "#2f7a47", amber: "#a8620a", rose: "#b8325b", blue: "#2f5fd0"},
            dark: {neutral: "#e4e4e7", sage: "#8fc79a", amber: "#f0b45a", rose: "#ef7f9f", blue: "#7aa2f7"}
        })
        function test_colours_data() {
            const rows = []
            for (const mode of ["light", "dark"])
                for (const accent in accents[mode])
                    rows.push({tag: mode + " " + accent, mode: mode, highlight: accents[mode][accent]})
            return rows
        }
        function test_colours(data) {
            const scheme = Object.assign({}, root.schemes[data.mode], {highlight: data.highlight})
            const item = createTemporaryObject(themed, root, {scheme: scheme})
            verify(item, "could not create the switches")
            const on = item.on, off = item.off
            compare(on.darkMode, scheme.dark, "dark mode detected from the background")

            verify(Qt.colorEqual(track(on).color, scheme.highlight), "on track is not the accent: " + track(on).color)
            verify(Qt.colorEqual(knob(on).color, scheme.highlightedText), "on knob is not the on-accent colour: " + knob(on).color)
            verify(Qt.colorEqual(knob(off).color, "#ffffff"), "off knob is not white: " + knob(off).color)
            const offTrack = track(off).color, text = Qt.color(scheme.text)
            fuzzyCompare(offTrack.a, scheme.offAlpha, 0.01, "off track alpha")
            verify(Math.abs(offTrack.r - text.r) < 0.01 && Math.abs(offTrack.g - text.g) < 0.01
                   && Math.abs(offTrack.b - text.b) < 0.01, "off track is not the text colour: " + offTrack)

            // Told apart by contrast, as drawn on the window background (design: 3:1 or more).
            const background = Qt.color(scheme.background)
            const between = contrast(track(on).color, over(offTrack, background))
            verify(between >= 3, "on and off tracks differ by only " + between.toFixed(2) + ":1")
            const knobOnTrack = contrast(knob(on).color, track(on).color)
            verify(knobOnTrack >= 3, "on knob stands out from its track by only " + knobOnTrack.toFixed(2) + ":1")

            verify(knobCentre(on) > track(on).width / 2, "on: knob is not on the right")
            verify(knobCentre(off) < track(off).width / 2, "off: knob is not on the left")
            verify(on.contentItem.x + on.contentItem.leftPadding >= track(on).x + track(on).width,
                   "the label overlaps the track")
        }

        function test_toggle() {
            const s = make("light").off
            const before = knobCentre(s)
            mouseClick(s)
            compare(s.checked, true)
            verify(knobCentre(s) > before, "the knob did not move right")
            verify(Qt.colorEqual(track(s).color, root.schemes.light.highlight), "track did not fill with the accent")
            verify(Qt.colorEqual(knob(s).color, root.schemes.light.highlightedText), "knob did not change colour")
            mouseClick(s)
            compare(s.checked, false)
            fuzzyCompare(knobCentre(s), before, 0.5, "the knob did not return")
        }

        function test_rightToLeft() {
            const item = make("light")
            for (const s of [item.on, item.off])
                s.LayoutMirroring.enabled = true
            verify(knobCentre(item.on) < track(item.on).width / 2, "RTL on: knob is not on the left")
            verify(knobCentre(item.off) > track(item.off).width / 2, "RTL off: knob is not on the right")
            const s = item.on
            fuzzyCompare(track(s).x + track(s).width, s.width - s.rightPadding, 1, "RTL: the track is not at the right edge")
            verify(s.contentItem.x + s.contentItem.width - s.contentItem.rightPadding <= track(s).x,
                   "RTL: the label is not left of the track")
        }

        function test_disabled() {
            const s = make("light").on
            compare(track(s).opacity, 1)
            s.enabled = false
            compare(track(s).opacity, 0.5)
        }

        function test_focusRing() {
            const s = make("light").on
            verify(!ring(s).visible, "focus ring shown without focus")
            s.forceActiveFocus(Qt.TabFocusReason)
            verify(s.visualFocus, "no visual focus after Tab focus")
            verify(ring(s).visible, "no focus ring with keyboard focus")
            s.focus = false
            verify(!ring(s).visible, "focus ring stays after focus leaves")
        }
    }
}
