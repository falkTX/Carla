// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Controls as Controls

Controls.Slider {
    id: control
    required property real defaultValue
    wheelEnabled: activeFocus
    function apply(v) {
        value = Math.max(from, Math.min(to, stepSize ? Math.round(v / stepSize) * stepSize : v));
        moved();
    }
    TapHandler { onDoubleTapped: control.apply(control.defaultValue) }
    MouseArea {
        anchors.fill: parent
        property real initial
        property real startX
        preventStealing: true
        onPressed: mouse => {
            mouse.accepted = !!(mouse.modifiers & Qt.ShiftModifier);
            if (!mouse.accepted) return;
            initial = control.value;
            startX = mouse.x;
            control.forceActiveFocus();
            control.pressed = true;
        }
        onPositionChanged: mouse => {
            if (pressed) control.apply(initial + (mouse.x - startX) * (control.to - control.from) / (10 * width));
        }
        onReleased: control.pressed = false
        onCanceled: control.pressed = false
    }
}
