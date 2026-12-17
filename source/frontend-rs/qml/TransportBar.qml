// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Controls.ToolBar {
    id: root
    required property var controller
    contentItem: Flow {
        spacing: Kirigami.Units.smallSpacing
        enabled: root.controller.engine_running
        RowLayout {

            spacing: 4
            Controls.ToolButton {
                icon.name: root.controller.transport_playing ? "media-playback-pause" : "media-playback-start"
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Play / Pause")
                onClicked: root.controller.transport_play_pause()
            }
            Controls.ToolButton {
                icon.name: "media-playback-stop"
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Stop")
                onClicked: root.controller.transport_stop()
            }
            Controls.ToolButton {
                icon.name: "media-seek-backward"
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Rewind")
                onClicked: root.controller.transport_rewind()
            }
            Controls.ToolButton {
                icon.name: "media-seek-forward"
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Fast Forward")
                onClicked: root.controller.transport_forward()
            }

        }

        RowLayout {

            Controls.Label { text: qsTr("BPM:") }
            Controls.SpinBox {
                id: bpmSpin
                implicitWidth: 105
                from: 2000
                to: 30000
                stepSize: 100
                editable: true
                value: Math.round(root.controller.transport_bpm * 100)
                textFromValue: function(v) { return (v / 100.0).toFixed(2); }
                valueFromText: function(t) { return Math.round(parseFloat(t) * 100) || 12000; }
                onValueModified: root.controller.transport_set_bpm(value / 100.0)
            }
        }

        GridLayout {
            columns: 2
            columnSpacing: 8
            rowSpacing: 2
            Controls.Label { text: qsTr("Frame:"); opacity: 0.7; font.pointSize: Kirigami.Theme.smallFont.pointSize }
            Controls.Label { text: root.controller.transport_frame_str; font.family: "monospace"; font.pointSize: Kirigami.Theme.smallFont.pointSize }
            Controls.Label { text: qsTr("Time:"); opacity: 0.7; font.pointSize: Kirigami.Theme.smallFont.pointSize }
            Controls.Label { text: root.controller.transport_time_str; font.family: "monospace"; font.pointSize: Kirigami.Theme.smallFont.pointSize }
            Controls.Label { text: qsTr("BBT:"); opacity: 0.7; font.pointSize: Kirigami.Theme.smallFont.pointSize }
            Controls.Label { text: root.controller.transport_bbt_str; font.family: "monospace"; font.pointSize: Kirigami.Theme.smallFont.pointSize }
        }

        Item { Layout.fillWidth: true }
        Controls.CheckBox {
            text: qsTr("JACK Transport")
            checked: root.controller.transport_jack
            onToggled: root.controller.transport_set_jack(checked)
        }
        Controls.CheckBox {
            text: qsTr("Ableton Link")
            checked: root.controller.transport_link
            onToggled: root.controller.transport_set_link(checked)
        }
    }
}
