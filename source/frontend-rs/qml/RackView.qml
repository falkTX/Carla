// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Rectangle {
    id: root
    Kirigami.Theme.colorSet: Kirigami.Theme.View
    Kirigami.Theme.inherit: false
    color: Kirigami.Theme.backgroundColor
    required property var controller
    property string addShortcut: ""
    property bool splitMode: false
    property var patchbayView: null
    readonly property bool compactMode: width < 550
    readonly property int meterWidth: compactMode ? Math.min(46, Math.round(width / 8)) : Math.min(160, Math.round(width * 0.14))
    property var rackItems: []
    property var meterItems: []
    property var categories: []
    property int selectedPluginId: -1

    property alias compactRows: dense.checked
    readonly property int rowHeight: dense.checked ? Math.max(36, Kirigami.Units.gridUnit * 2)
        : Math.max(54, Kirigami.Units.gridUnit * 3)
    readonly property int rowPitch: rowHeight + rackList.spacing
    readonly property bool showMix: width >= Math.max(820, Kirigami.Units.gridUnit * 44) && !dense.checked
    readonly property int inset: compactMode ? Kirigami.Units.smallSpacing : Kirigami.Units.largeSpacing

    readonly property bool searchFocused: search.activeFocus

    property bool finding: false
    activeFocusOnTab: true
    readonly property int selectedIndex: rackItems.findIndex(s => s.plugin_id === selectedPluginId)
    function choose(i) {
        if (i < 0 || i >= rackItems.length) return;
        focusPlugin(rackItems[i].plugin_id);
        pluginSelected(selectedPluginId);
    }
    Keys.onPressed: event => {
        if (!root.activeFocus || !rackItems.length) return;
        const i = selectedIndex;
        const slot = rackItems[i];
        if (event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
            const j = i < 0 ? 0 : i + (event.key === Qt.Key_Up ? -1 : 1);
            if (event.modifiers & Qt.AltModifier) {
                if (slot && rackItems[j]) controller.move_plugin(slot.plugin_id, rackItems[j].plugin_id);
            } else choose(j);
        } else if (event.key === Qt.Key_Home) choose(0);
        else if (event.key === Qt.Key_End) choose(rackItems.length - 1);
        else if (!slot) return;
        else if (event.key === Qt.Key_Delete && !event.modifiers) controller.remove_plugin(slot.plugin_id);
        else if (event.key === Qt.Key_F2) openRenamePlugin(slot.plugin_id, slot.name);
        else if (event.key === Qt.Key_Menu || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier))) ctxMenu.openFor(slot, i);
        else if (event.key === Qt.Key_Enter || event.key === Qt.Key_Return) openPluginEdit(slot.plugin_id);
        else return;
        event.accepted = true;
    }

    function findPlugin() {
        finding = true;
        search.forceActiveFocus();
        search.selectAll();
    }

    function jump(next, backwards) {
        const query = search.text.trim().toLowerCase();
        if (!query) return;
        const start = next ? rackItems.findIndex(slot => slot.plugin_id === selectedPluginId) + 1 : 0;
        for (let i = 0; i < rackItems.length; ++i) {
            const slot = rackItems[backwards ? (selectedIndex - i - 1 + 2 * rackItems.length) % rackItems.length : (start + i) % rackItems.length];
            if (slot.name.toLowerCase().includes(query)) {
                focusPlugin(slot.plugin_id);
                pluginSelected(slot.plugin_id);
                return;
            }
        }
    }

    component MixFader: ColumnLayout {
        id: fader
        required property int pid
        required property int param
        required property string title
        required property bool supported
        spacing: 0
        Layout.preferredWidth: Math.min(172, root.width * 0.15)
        RowLayout {
            Controls.Label { text: fader.title; font: Kirigami.Theme.smallFont; opacity: 0.8 }
            Item { Layout.fillWidth: true }
            Controls.Label {
                font: Kirigami.Theme.smallFont
                text: fader.supported ? Math.round(slider.value * 100) + "%" : "—"
            }
        }
        AudioSlider {
            id: slider
            defaultValue: 1
            Layout.fillWidth: true
            Layout.minimumWidth: 60
            enabled: fader.supported
            Accessible.name: fader.title + " " + (fader.pid + 1)
            to: fader.param === -3 ? 1 : 1.27
            onMoved: root.controller.set_internal_param(fader.pid, fader.param, value)
            Binding {
                target: slider
                property: "value"
                when: !slider.pressed
                restoreMode: Binding.RestoreNone
                value: {
                    if (!fader.visible || !fader.supported) return 0;
                    // Re-read after editor changes, macros and history navigation.
                    const revision = root.controller.plugin_edit_revision;
                    return root.controller.mix_value(fader.pid, fader.param);
                }
            }
        }
    }

    // Drag-to-reorder state
    property int dragSourceIdx: -1
    property int dragTargetIdx: -1
    property bool dragActive: false

    function computeDropIndex(item, mx, my) {
        var pt = item.mapToItem(rackList, mx, my);
        var count = root.rackItems.length;
        if (count <= 0) return -1;
        var idx = Math.floor((pt.y + rackList.contentY - rackList.originY) / rowPitch);
        return Math.max(0, Math.min(count - 1, idx));
    }

    function finishDrag() {
        var src = root.dragSourceIdx;
        var dst = root.dragTargetIdx;
        var wasDragging = root.dragActive;
        root.dragSourceIdx = -1;
        root.dragTargetIdx = -1;
        root.dragActive = false;
        if (wasDragging && src >= 0 && dst >= 0 && src !== dst && src < root.rackItems.length && dst < root.rackItems.length) {
            var srcPid = root.rackItems[src].plugin_id;
            var dstPid = root.rackItems[dst].plugin_id;
            root.controller.move_plugin(srcPid, dstPid);

        }
    }

    function cancelDrag() {
        root.dragSourceIdx = -1;
        root.dragTargetIdx = -1;
        root.dragActive = false;
    }

    signal openAddPlugin()
    signal openPluginEdit(int pluginId)
    signal openRenamePlugin(int pluginId, string currentName)
    signal openReplacePlugin(int pluginId)
    signal pluginSelected(int pluginId)

    function focusPlugin(pid) {
        if (pid < 0) return;
        selectedPluginId = pid;
        for (var i = 0; i < rackItems.length; i++) {
            if (rackItems[i].plugin_id === pid) {
                var rowY = rackList.originY + i * rowPitch;
                var viewH = rackList.height;
                var maxY = rackList.originY + Math.max(0, rackList.contentHeight - viewH);
                var targetY = Math.max(rackList.originY, Math.min(maxY, rowY - (viewH - rowHeight) * 0.5));
                if (rowY < rackList.contentY || rowY + rowHeight > rackList.contentY + viewH) {
                    smoothScrollAnim.stop();
                    smoothScrollAnim.to = targetY;
                    smoothScrollAnim.start();
                }
                break;
            }
        }
    }

    function parseRack() {
        const previous = rackItems[selectedIndex];
        try { rackItems = JSON.parse(controller.rack_json); } catch (e) { rackItems = []; }
        if (previous && previous.instance) {
            const next = rackItems.find(s => s.instance === previous.instance);
            selectedPluginId = next ? next.plugin_id : -1;
        }
    }
    function parseMeters() {
        if (!root.visible) return;
        try {
            var m = JSON.parse(controller.meters_json);
            meterItems = m.slots || [];
        } catch (e) {}
    }
    function parseCategories() {
        try { categories = JSON.parse(controller.categories_json); } catch (e) { categories = []; }
    }

    onVisibleChanged: {
        if (visible) parseMeters();
    }

    Component.onCompleted: {
        parseCategories();
        parseRack();
        parseMeters();
    }

    Connections {
        target: root.controller
        function onRack_jsonChanged() { root.parseRack(); }
        function onMeters_jsonChanged() { root.parseMeters(); }
    }

    NumberAnimation {
        id: smoothScrollAnim
        target: rackList
        property: "contentY"
        duration: 180
        easing.type: Easing.OutCubic
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: root.inset
            spacing: root.compactMode ? 2 : 8
            Kirigami.Heading {
                visible: !root.compactMode || !root.finding
                level: 2
                text: qsTr("Rack")
            }
            Controls.Label {
                visible: root.rackItems.length > 0 && !(root.compactMode && root.finding)
                text: root.compactMode ? root.rackItems.length
                    : qsTr("%1 of %2 active").arg(root.rackItems.filter(slot => slot.active).length).arg(root.rackItems.length)
                opacity: 0.72
            }
            Item { Layout.fillWidth: true }
            Controls.ToolButton {
                visible: root.compactMode && root.splitMode && !root.finding && root.rackItems.length > 0
                icon.name: "edit-find"
                text: qsTr("Find Plugin")
                display: Controls.AbstractButton.IconOnly
                onClicked: root.findPlugin()
            }
            Kirigami.SearchField {
                id: search
                autoAccept: false
                focusSequence: ""
                Component.onCompleted: if ("focusSequences" in search) search.focusSequences = []
                visible: (root.finding || !root.compactMode || !root.splitMode) && root.rackItems.length > 0
                Layout.preferredWidth: 210
                Layout.minimumWidth: 80
                placeholderText: root.splitMode ? qsTr("Find plugin") : qsTr("Find plugin  ·  Ctrl+F")
                onTextEdited: root.jump(false)
                onVisibleChanged: if (!visible) clear()
                onAccepted: root.jump(true)
                Keys.onEscapePressed: { clear(); root.finding = false; root.forceActiveFocus(); }
                Keys.onDownPressed: { root.finding = false; root.forceActiveFocus(); }
                Keys.onPressed: event => {
                    if (event.key === Qt.Key_F3) { root.jump(true, event.modifiers & Qt.ShiftModifier); event.accepted = true; }
                }
                Controls.ToolTip.visible: activeFocus && text.trim().length > 0
                    && !root.rackItems.some(slot => slot.name.toLowerCase().includes(text.trim().toLowerCase()))
                Controls.ToolTip.text: qsTr("No matching plugins")
            }
            Controls.ToolButton {
                id: dense
                visible: !root.compactMode || !root.finding
                text: root.compactMode ? qsTr("Compact rows") : qsTr("Compact")
                icon.name: "view-list-text"
                display: root.compactMode ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                checkable: true
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: text
            }
            Controls.ToolButton {
                visible: root.splitMode
                Accessible.name: Controls.ToolTip.text
                icon.name: "view-preview"
                checkable: true
                checked: root.controller.split_minimap_dock !== 0
                onClicked: root.controller.apply_split_minimap_dock(checked ? 2 : 0)
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Toggle docked minimap")
            }
            Controls.ToolButton {
                visible: root.splitMode
                Accessible.name: Controls.ToolTip.text
                icon.name: "list-add"
                enabled: root.controller.engine_running
                onClicked: root.openAddPlugin()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Add Plugin") + (root.addShortcut ? " (" + root.addShortcut + ")" : "")
            }
        }

        // Optional top-docked Patchbay Minimap in Split View
        Minimap {
            visible: root.splitMode && root.patchbayView !== null && root.controller.split_minimap_dock === 1
            Layout.fillWidth: true
            Layout.preferredHeight: Math.min(120, root.height * 0.3)
            Layout.margins: 4
            showDockControls: true
            dockMode: 1
            sceneData: root.patchbayView ? root.patchbayView.sceneData : ({ canvas_width: 3100, canvas_height: 2400, boxes: [], connections: [] })
            panX: root.patchbayView ? root.patchbayView.panX : 1550
            panY: root.patchbayView ? root.patchbayView.panY : 1200
            zoom: root.patchbayView ? root.patchbayView.zoom : 1.0
            viewportW: root.patchbayView ? root.patchbayView.canvasViewportW : 800
            viewportH: root.patchbayView ? root.patchbayView.canvasViewportH : 600
            onPanRequested: function(sx, sy) {
                if (root.patchbayView) {
                    root.patchbayView.panX = sx;
                    root.patchbayView.panY = sy;
                }
            }
            onDockModeRequested: function(mode) { root.controller.apply_split_minimap_dock(mode); }
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            // Empty state placeholder
            Kirigami.PlaceholderMessage {
                anchors.centerIn: parent
                width: parent.width - 32
                visible: root.rackItems.length === 0
                text: root.controller.engine_running ? qsTr("Your rack is empty") : qsTr("Audio is stopped")
                explanation: parent.height < 170 ? "" : root.controller.engine_running
                    ? qsTr("Add a plugin or drop a project here.")
                    : qsTr("Start the engine to load a project or add plugins.")
                icon.source: parent.height >= 270 ? "qrc:/franca.png" : ""
                helpfulAction: Kirigami.Action {
                    text: root.controller.engine_running ? qsTr("Add Plugin…") : qsTr("Start Audio")
                    icon.name: root.controller.engine_running ? "list-add" : "media-playback-start"
                    onTriggered: root.controller.engine_running ? root.openAddPlugin() : root.controller.start_engine()
                }
            }

            Controls.ScrollView {
                anchors.fill: parent
                anchors.leftMargin: root.inset
                anchors.rightMargin: root.inset
                visible: root.rackItems.length > 0
                clip: true

                ListView {
                    id: rackList
                    model: root.rackItems
                    spacing: 1
                    clip: true
                    interactive: root.dragSourceIdx < 0
                    boundsBehavior: Flickable.StopAtBounds

                    delegate: Item {
                        id: rowItem
                        required property var modelData
                        required property int index

                        readonly property int pid: modelData.plugin_id
                        readonly property bool hasAudio: modelData.in_channels !== 0 || modelData.out_channels !== 0
                        readonly property bool isActive: !!modelData.active
                        readonly property bool isSelected: root.selectedPluginId === pid
                        readonly property bool isUnavailable: !!modelData.unavailable_error
                        readonly property bool isDraggingThis: root.dragActive && root.dragSourceIdx === rowItem.index
                        readonly property var meter: (index < root.meterItems.length) ? root.meterItems[index] : null
                        readonly property string catColor: modelData.category_color || ""

                        width: ListView.view.width
                        height: root.rowHeight
                        opacity: isDraggingThis ? 0.55 : 1.0

                        Rectangle {
                            anchors.fill: parent
                            color: rowItem.isSelected ? Qt.alpha(Kirigami.Theme.highlightColor, root.activeFocus ? 0.27 : 0.12)
                                : Qt.alpha(Kirigami.Theme.textColor, rowMouse.containsMouse ? 0.075 : 0)
                            border.color: rowItem.isSelected && root.activeFocus ? Kirigami.Theme.highlightColor : "transparent"
                            Kirigami.Separator { anchors.bottom: parent.bottom; width: parent.width; visible: !rowItem.isSelected }
                        }
                        Rectangle {
                            anchors.verticalCenter: parent.verticalCenter
                            width: 4
                            radius: 2
                            height: parent.height - 16
                            visible: rowItem.catColor.length > 0
                            color: rowItem.isActive ? (rowItem.catColor || "transparent") : Kirigami.Theme.disabledTextColor
                        }

                        // Drop indicator line during drag-to-reorder
                        Rectangle {
                            anchors.left: parent.left
                            anchors.right: parent.right
                            height: 3
                            color: Kirigami.Theme.highlightColor
                            z: 20
                            visible: root.dragActive && root.dragSourceIdx >= 0 && root.dragTargetIdx === rowItem.index && root.dragSourceIdx !== rowItem.index
                            y: root.dragTargetIdx > root.dragSourceIdx ? parent.height - 2 : 0
                        }

                        // Click, Double-click & Right-click handler (drag-to-reorder is restricted to the grip handle)
                        MouseArea {
                            id: rowMouse
                            hoverEnabled: true
                            anchors.fill: parent
                            acceptedButtons: Qt.LeftButton | Qt.RightButton

                            onPressed: function(mouse) {
                                root.forceActiveFocus();
                                root.selectedPluginId = rowItem.pid;
                            }
                            onClicked: function(mouse) {
                                root.selectedPluginId = rowItem.pid;
                                root.pluginSelected(rowItem.pid);
                                if (mouse.button === Qt.RightButton) {
                                    ctxMenu.openFor(rowItem.modelData, rowItem.index);
                                }
                            }
                            onDoubleClicked: function(mouse) {
                                if (mouse.button === Qt.LeftButton && !rowItem.isUnavailable) {
                                    root.openPluginEdit(rowItem.pid);
                                }
                            }
                        }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: root.compactMode ? 8 : 11
                            anchors.rightMargin: root.compactMode ? 6 : 8
                            spacing: root.compactMode ? 2 : 6

                            // Drag handle
                            Item {
                                Layout.preferredWidth: root.compactMode ? 16 : 20
                                Layout.fillHeight: true

                                Controls.Label {
                                    id: gripLabel
                                    anchors.centerIn: parent
                                    text: "⠿"
                                    color: rowItem.isActive ? Kirigami.Theme.textColor : Kirigami.Theme.disabledTextColor
                                    opacity: gripMouse.containsMouse ? 0.95 : (rowItem.isActive ? 0.6 : 0.35)
                                    font.pixelSize: 16
                                }

                                Controls.ToolTip.visible: gripMouse.containsMouse && !root.dragActive
                                Controls.ToolTip.text: qsTr("Drag to reorder")

                                MouseArea {
                                    id: gripMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    preventStealing: true
                                    cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
                                    onPressed: {
                                        root.selectedPluginId = rowItem.pid;
                                        if (root.rackItems.length > 1) {
                                            root.dragSourceIdx = rowItem.index;
                                            root.dragTargetIdx = rowItem.index;
                                            root.dragActive = true;
                                        }
                                    }
                                    onPositionChanged: function(mouse) {
                                        if (!pressed || root.dragSourceIdx !== rowItem.index) return;
                                        root.dragTargetIdx = root.computeDropIndex(gripMouse, mouse.x, mouse.y);
                                    }
                                    onReleased: {
                                        if (root.dragSourceIdx === rowItem.index) {
                                            root.finishDrag();
                                        }
                                    }
                                    onCanceled: {
                                        if (root.dragSourceIdx === rowItem.index) {
                                            root.cancelDrag();
                                        }
                                    }
                                }
                            }

                            Controls.Label {
                                visible: !root.compactMode
                                Layout.preferredWidth: 28
                                text: String(rowItem.index + 1).padStart(2, "0")
                                opacity: 0.6
                            }
                            Controls.ToolButton {
                                icon.name: "system-shutdown"
                                checkable: true
                                checked: rowItem.isActive
                                icon.color: rowItem.isActive
                                    ? Kirigami.Theme.highlightColor
                                    : Kirigami.Theme.disabledTextColor
                                enabled: !rowItem.isUnavailable
                                text: rowItem.isActive ? qsTr("Bypass effect") : qsTr("Enable effect")
                                display: Controls.AbstractButton.IconOnly
                                onClicked: root.controller.set_plugin_active(rowItem.pid, !rowItem.isActive)
                                Controls.ToolTip.visible: hovered
                                Controls.ToolTip.text: text
                            }

                            ColumnLayout {
                                Layout.fillWidth: true
                                Layout.minimumWidth: 0
                                Layout.preferredWidth: 240
                                spacing: 2
                                Controls.Label {
                                    Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                    text: rowItem.modelData.name
                                    textFormat: Text.PlainText
                                    elide: Text.ElideRight
                                    font.bold: rowItem.isSelected
                                    color: rowItem.isUnavailable ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.textColor
                                    opacity: rowItem.isActive || rowItem.isUnavailable ? 1 : 0.6
                                    Controls.ToolTip.visible: nameHover.hovered
                                    Controls.ToolTip.text: text + " [" + rowItem.modelData.format + "]"
                                        + (rowItem.isUnavailable ? "\n" + rowItem.modelData.unavailable_error : "")
                                    HoverHandler { id: nameHover }
                                }
                                Controls.Label {
                                    visible: !dense.checked
                                    Layout.fillWidth: true
                                    Layout.minimumWidth: 0
                                    elide: Text.ElideRight
                                    font: Kirigami.Theme.smallFont
                                    opacity: 0.75
                                    text: rowItem.isUnavailable ? qsTr("Unavailable")
                                        : (rowItem.isActive ? "" : qsTr("Bypassed") + "  ·  ") + rowItem.modelData.format
                                    color: rowItem.isUnavailable ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.textColor
                                }
                            }

                            MixFader {
                                visible: root.showMix && supported
                                pid: rowItem.pid
                                param: -3
                                title: qsTr("Wet")
                                supported: !!rowItem.modelData.can_drywet && !rowItem.isUnavailable
                            }
                            MixFader {
                                visible: root.showMix && supported
                                Layout.leftMargin: 14
                                Layout.rightMargin: 14
                                pid: rowItem.pid
                                param: -4
                                title: qsTr("Volume")
                                supported: !!rowItem.modelData.can_volume && !rowItem.isUnavailable
                            }

                            // Repeated-clip warning
                            ClipWarning {
                                active: rowItem.meter ? !!rowItem.meter.clip_warning : false
                                onDismissed: root.controller.dismiss_clip_warning(rowItem.pid)
                            }

                            ColumnLayout {
                                visible: !root.compactMode && rowItem.hasAudio
                                spacing: 2
                                Controls.Label { text: qsTr("IN"); font: Kirigami.Theme.smallFont; opacity: 0.7 }
                                Controls.Label { text: qsTr("OUT"); font: Kirigami.Theme.smallFont; opacity: 0.7 }
                            }
                            // Input and output peak meters
                            ColumnLayout {
                                visible: rowItem.hasAudio
                                spacing: 3
                                opacity: rowItem.isActive ? 1.0 : 0.35
                                PeakMeter {
                                    Layout.preferredWidth: root.meterWidth
                                    Layout.preferredHeight: 12
                                    channels: rowItem.modelData.in_channels || 0
                                    baseColor: "#4ADE80"
                                    levelL: rowItem.meter ? rowItem.meter.in_l : 0.0
                                    levelR: rowItem.meter ? rowItem.meter.in_r : 0.0
                                    clipL: rowItem.meter ? !!rowItem.meter.in_clip_l : false
                                    clipR: rowItem.meter ? !!rowItem.meter.in_clip_r : false
                                    tooltipText: qsTr("Input level")
                                }
                                PeakMeter {
                                    Layout.preferredWidth: root.meterWidth
                                    Layout.preferredHeight: 12
                                    channels: rowItem.modelData.out_channels || 0
                                    baseColor: "#38BDF8"
                                    levelL: rowItem.meter ? rowItem.meter.out_l : 0.0
                                    levelR: rowItem.meter ? rowItem.meter.out_r : 0.0
                                    clipL: rowItem.meter ? !!rowItem.meter.out_clip_l : false
                                    clipR: rowItem.meter ? !!rowItem.meter.out_clip_r : false
                                    tooltipText: qsTr("Output level")
                                }
                            }
                            // Editor, parameters and plugin menu
                            Controls.ToolButton {
                                visible: root.width >= 360
                                icon.name: "window-new"
                                Accessible.name: qsTr("Plugin Editor for %1").arg(rowItem.modelData.name)
                                enabled: !!rowItem.modelData.has_custom_ui && !rowItem.isUnavailable
                                checkable: true
                                checked: !!rowItem.modelData.custom_ui_visible
                                opacity: rowItem.isActive ? 1.0 : 0.45
                                onClicked: root.controller.toggle_custom_ui(rowItem.pid)
                                Controls.ToolTip.visible: hovered
                                Controls.ToolTip.text: rowItem.modelData.custom_ui_failed
                                    ? qsTr("Editor failed. See Logs for details.")
                                    : qsTr("Plugin Editor")
                            }

                            Controls.ToolButton {
                                visible: root.width >= 310
                                icon.name: "view-media-equalizer"
                                Accessible.name: qsTr("Parameters for %1").arg(rowItem.modelData.name)
                                enabled: !rowItem.isUnavailable
                                opacity: rowItem.isActive ? 1.0 : 0.45
                                onClicked: root.openPluginEdit(rowItem.pid)
                                Controls.ToolTip.visible: hovered
                                Controls.ToolTip.text: qsTr("Parameters")
                            }

                            Controls.ToolButton {
                                icon.name: "overflow-menu"
                                Accessible.name: qsTr("More Actions for %1").arg(rowItem.modelData.name)
                                opacity: rowItem.isActive ? 1.0 : 0.45
                                onClicked: ctxMenu.openFor(rowItem.modelData, rowItem.index)
                                Controls.ToolTip.visible: hovered
                                Controls.ToolTip.text: qsTr("Plugin actions")
                            }
                        }
                    }
                }
            }
        }

        // Optional bottom-docked Patchbay Minimap in Split View
        Minimap {
            visible: root.splitMode && root.patchbayView !== null && root.controller.split_minimap_dock === 2
            Layout.fillWidth: true
            Layout.preferredHeight: Math.min(120, root.height * 0.3)
            Layout.margins: 4
            showDockControls: true
            dockMode: 2
            sceneData: root.patchbayView ? root.patchbayView.sceneData : ({ canvas_width: 3100, canvas_height: 2400, boxes: [], connections: [] })
            panX: root.patchbayView ? root.patchbayView.panX : 1550
            panY: root.patchbayView ? root.patchbayView.panY : 1200
            zoom: root.patchbayView ? root.patchbayView.zoom : 1.0
            viewportW: root.patchbayView ? root.patchbayView.canvasViewportW : 800
            viewportH: root.patchbayView ? root.patchbayView.canvasViewportH : 600
            onPanRequested: function(sx, sy) {
                if (root.patchbayView) {
                    root.patchbayView.panX = sx;
                    root.patchbayView.panY = sy;
                }
            }
            onDockModeRequested: function(mode) { root.controller.apply_split_minimap_dock(mode); }
        }
    }

    // Native KDE Plugin Context Menu
    Controls.Menu {
        id: ctxMenu
        property var targetSlot: null
        property int targetIdx: -1

        function openFor(slot, idx) {
            targetSlot = slot;
            targetIdx = idx;
            popup();
        }

        Controls.MenuItem {
            text: (ctxMenu.targetSlot && ctxMenu.targetSlot.active) ? qsTr("Bypass") : qsTr("Enable")
            enabled: ctxMenu.targetSlot && !ctxMenu.targetSlot.unavailable_error
            onTriggered: root.controller.set_plugin_active(ctxMenu.targetSlot.plugin_id, !ctxMenu.targetSlot.active)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Move Up")
            icon.name: "go-up"
            enabled: ctxMenu.targetIdx > 0
            onTriggered: root.controller.move_plugin(ctxMenu.targetSlot.plugin_id, root.rackItems[ctxMenu.targetIdx - 1].plugin_id)
        }
        Controls.MenuItem {
            text: qsTr("Move Down")
            icon.name: "go-down"
            enabled: ctxMenu.targetIdx >= 0 && ctxMenu.targetIdx + 1 < root.rackItems.length
            onTriggered: root.controller.move_plugin(ctxMenu.targetSlot.plugin_id, root.rackItems[ctxMenu.targetIdx + 1].plugin_id)
        }
        Controls.MenuSeparator {}

        // Set Category submenu with color swatches
        Controls.Menu {
            title: qsTr("Set Category")
            icon.name: "color-management"
            Repeater {
                model: root.categories
                delegate: Controls.MenuItem {
                    required property var modelData
                    checkable: true
                    checked: ctxMenu.targetSlot && ctxMenu.targetSlot.category === modelData.id
                    text: modelData.label
                    contentItem: RowLayout {
                        spacing: 8
                        Rectangle {
                            width: 12
                            height: 12
                            radius: 2
                            color: modelData.color.length > 0 ? modelData.color : "transparent"
                            border.width: 1
                            border.color: modelData.color.length > 0 ? Qt.rgba(0, 0, 0, 0.35) : Kirigami.Theme.disabledTextColor
                        }
                        Controls.Label {
                            text: (ctxMenu.targetSlot && ctxMenu.targetSlot.category === modelData.id ? "✓ " : "") + modelData.label
                            Layout.fillWidth: true
                        }
                    }
                    onTriggered: root.controller.set_plugin_category(ctxMenu.targetSlot.plugin_id, modelData.id)
                }
            }
        }

        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Reset Parameters")
            icon.name: "edit-undo"
            enabled: ctxMenu.targetSlot && !ctxMenu.targetSlot.unavailable_error
            onTriggered: root.controller.reset_parameters(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuItem {
            text: qsTr("Randomize Parameters")
            enabled: ctxMenu.targetSlot && !ctxMenu.targetSlot.unavailable_error
            onTriggered: root.controller.randomize_parameters(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Edit Parameters")
            icon.name: "view-media-equalizer"
            enabled: ctxMenu.targetSlot && !ctxMenu.targetSlot.unavailable_error
            onTriggered: root.openPluginEdit(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuItem {
            text: (ctxMenu.targetSlot && ctxMenu.targetSlot.custom_ui_visible) ? qsTr("Hide Custom UI") : qsTr("Show Custom UI")
            icon.name: "window-new"
            enabled: ctxMenu.targetSlot && ctxMenu.targetSlot.has_custom_ui && !ctxMenu.targetSlot.unavailable_error
            onTriggered: root.controller.toggle_custom_ui(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Clone")
            icon.name: "edit-copy"
            onTriggered: root.controller.clone_plugin(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuItem {
            text: qsTr("Rename…")
            icon.name: "edit-rename"
            onTriggered: root.openRenamePlugin(ctxMenu.targetSlot.plugin_id, ctxMenu.targetSlot.name)
        }
        Controls.MenuItem {
            text: qsTr("Replace…")
            icon.name: "document-swap"
            onTriggered: root.openReplacePlugin(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuItem {
            text: qsTr("Remove")
            icon.name: "edit-delete"
            onTriggered: root.controller.remove_plugin(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuSeparator { visible: root.controller.export_lv2_enabled }
        Controls.MenuItem {
            visible: root.controller.export_lv2_enabled
            text: qsTr("Export as LV2…")
            onTriggered: root.controller.export_plugin_lv2(ctxMenu.targetSlot.plugin_id)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Find in Patchbay")
            enabled: root.controller.show_routing_mode_toggle || root.controller.driver_name === "JACK"
            icon.name: "edit-find"
            onTriggered: root.controller.find_plugin_in_patchbay(ctxMenu.targetSlot.plugin_id)
        }
    }
}
