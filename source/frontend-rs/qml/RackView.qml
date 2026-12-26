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
    property var recentProjects: []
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
            function syncFromHost() {
                if (slider.pressed || !fader.visible || !fader.supported) return;
                slider.value = root.controller.mix_value(fader.pid, fader.param);
            }
            Component.onCompleted: syncFromHost()
            Connections {
                target: fader
                function onPidChanged() { slider.syncFromHost(); }
                function onVisibleChanged() { slider.syncFromHost(); }
                function onSupportedChanged() { slider.syncFromHost(); }
            }
            Connections {
                target: root.controller
                function onPlugin_edit_revisionChanged() {
                    var edited = root.controller.last_edited_plugin_id;
                    if (edited < 0 || edited === fader.pid)
                        slider.syncFromHost();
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
    signal openProject()
    signal openRecentProject(string path)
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
    readonly property bool useFlatMeters: controller.meter_values !== undefined
    property var flatMeters: []

    function parseMeters() {
        if (!root.visible) return;
        if (root.useFlatMeters) {
            flatMeters = controller.meter_values;
            return;
        }
        try {
            var m = JSON.parse(controller.meters_json);
            meterItems = m.slots || [];
        } catch (e) {}
    }
    function parseCategories() {
        try { categories = JSON.parse(controller.categories_json); } catch (e) { categories = []; }
    }
    function parseRecentProjects() {
        try { recentProjects = JSON.parse(controller.recent_projects_json || "[]"); } catch (e) { recentProjects = []; }
    }

    onVisibleChanged: {
        if (visible) parseMeters();
    }

    Component.onCompleted: {
        parseCategories();
        parseRack();
        parseMeters();
        parseRecentProjects();
    }

    Connections {
        target: root.controller
        function onRack_jsonChanged() { root.parseRack(); }
        function onMeters_jsonChanged() { if (!root.useFlatMeters) root.parseMeters(); }
        function onMeter_valuesChanged() { if (root.visible) root.flatMeters = root.controller.meter_values; }
        function onRecent_projects_jsonChanged() { root.parseRecentProjects(); }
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
            id: rackContentArea
            Layout.fillWidth: true
            Layout.fillHeight: true

            readonly property bool showStartPage: root.rackItems.length === 0
                && root.recentProjects.length > 0
                && height >= 230

            // Compact empty-state placeholder (no recent projects yet, or very short pane)
            Kirigami.PlaceholderMessage {
                anchors.centerIn: parent
                width: parent.width - 32
                visible: root.rackItems.length === 0 && !rackContentArea.showStartPage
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

            // KDE Kirigami Start Page with chronological Recent Projects
            Controls.ScrollView {
                id: startScroll
                anchors.fill: parent
                visible: rackContentArea.showStartPage
                clip: true
                contentWidth: availableWidth
                Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff

                Item {
                    id: startPageContainer
                    width: startScroll.availableWidth
                    height: Math.max(startScroll.availableHeight, startColumn.implicitHeight + Kirigami.Units.largeSpacing * 4)

                    ColumnLayout {
                        id: startColumn
                        readonly property int sideMargin: root.compactMode ? Kirigami.Units.largeSpacing : Kirigami.Units.largeSpacing * 2
                        width: Math.max(200, Math.min(startScroll.availableWidth - sideMargin * 2, 560))
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: Math.max(Kirigami.Units.largeSpacing * 2, Math.round((startPageContainer.height - startColumn.implicitHeight) * 0.42))
                        spacing: Kirigami.Units.smallSpacing

                        // Hero header
                        Image {
                            source: "qrc:/franca.png"
                            sourceSize.width: 48
                            sourceSize.height: 48
                            Layout.alignment: Qt.AlignHCenter
                            Layout.bottomMargin: Kirigami.Units.smallSpacing
                            visible: rackContentArea.height >= 420
                        }

                        Kirigami.Heading {
                            Layout.fillWidth: true
                            horizontalAlignment: Text.AlignHCenter
                            wrapMode: Text.WordWrap
                            level: 2
                            text: root.controller.engine_running ? qsTr("Your rack is empty") : qsTr("Audio is stopped")
                        }

                        Controls.Label {
                            Layout.fillWidth: true
                            horizontalAlignment: Text.AlignHCenter
                            wrapMode: Text.WordWrap
                            opacity: 0.72
                            text: root.controller.engine_running
                                ? qsTr("Add a plugin, open a recent project, or drop a file here.")
                                : qsTr("Start the audio engine to load a project or add plugins.")
                        }

                        // Symmetric primary actions
                        GridLayout {
                            id: startActionsGrid
                            Layout.alignment: Qt.AlignHCenter
                            Layout.topMargin: Kirigami.Units.smallSpacing
                            columns: root.controller.engine_running && startColumn.width >= 310 ? 2 : 1
                            columnSpacing: Kirigami.Units.smallSpacing
                            rowSpacing: Kirigami.Units.smallSpacing
                            readonly property real uniformBtnWidth: root.controller.engine_running
                                ? Math.max(startAddBtn.implicitWidth, startOpenBtn.implicitWidth)
                                : startEngineBtn.implicitWidth

                            Controls.Button {
                                id: startAddBtn
                                visible: root.controller.engine_running
                                Layout.preferredWidth: startActionsGrid.uniformBtnWidth
                                text: qsTr("Add Plugin…")
                                icon.name: "list-add"
                                onClicked: root.openAddPlugin()
                            }
                            Controls.Button {
                                id: startOpenBtn
                                visible: root.controller.engine_running
                                Layout.preferredWidth: startActionsGrid.uniformBtnWidth
                                text: qsTr("Open Project…")
                                icon.name: "document-open"
                                onClicked: root.openProject()
                            }
                            Controls.Button {
                                id: startEngineBtn
                                visible: !root.controller.engine_running
                                Layout.preferredWidth: startActionsGrid.uniformBtnWidth
                                text: qsTr("Start Audio")
                                icon.name: "media-playback-start"
                                onClicked: root.controller.start_engine()
                            }
                        }

                        // Recent Projects header
                        RowLayout {
                            Layout.fillWidth: true
                            Layout.topMargin: Kirigami.Units.largeSpacing * 1.5
                            spacing: Kirigami.Units.smallSpacing

                            Kirigami.Heading {
                                Layout.fillWidth: true
                                level: 4
                                text: qsTr("Recent Projects")
                                elide: Text.ElideRight
                            }

                            Controls.ToolButton {
                                icon.name: "edit-clear"
                                text: qsTr("Clear")
                                display: startColumn.width < 320
                                    ? Controls.AbstractButton.IconOnly
                                    : Controls.AbstractButton.TextBesideIcon
                                onClicked: root.controller.clear_recent_projects()
                                Accessible.name: qsTr("Clear recent projects")
                                Controls.ToolTip.visible: hovered
                                Controls.ToolTip.text: qsTr("Clear recent projects")
                            }
                        }

                        // Framed chronological project list (native KDE Breeze Frame + ItemDelegate)
                        Controls.Frame {
                            Layout.fillWidth: true
                            padding: 1
                            clip: true

                            contentItem: ColumnLayout {
                                id: recentProjectsColumn
                                spacing: 0

                                Repeater {
                                    model: root.recentProjects

                                    delegate: Controls.ItemDelegate {
                                        id: recentRow
                                        required property var modelData
                                        required property int index
                                        readonly property bool canOpen: root.controller.engine_running && !!modelData.exists

                                        Layout.fillWidth: true
                                        implicitHeight: Math.max(48, Math.round(Kirigami.Units.gridUnit * 2.8))
                                        leftPadding: Kirigami.Units.largeSpacing
                                        rightPadding: Kirigami.Units.smallSpacing
                                        topPadding: Kirigami.Units.smallSpacing
                                        bottomPadding: Kirigami.Units.smallSpacing
                                        hoverEnabled: true

                                        onClicked: {
                                            if (canOpen) {
                                                root.openRecentProject(modelData.path);
                                            }
                                        }

                                        Controls.ToolTip.visible: recentRow.hovered && !removeRecentBtn.hovered
                                        Controls.ToolTip.delay: 500
                                        Controls.ToolTip.text: !modelData.exists
                                            ? qsTr("File not found: %1").arg(modelData.path)
                                            : (!root.controller.engine_running
                                                ? qsTr("Start the audio engine to open %1").arg(modelData.filename)
                                                : (modelData.path + (modelData.tooltip_time ? "\n" + modelData.tooltip_time : "")))

                                        TapHandler {
                                            acceptedButtons: Qt.RightButton
                                            onTapped: recentCtxMenu.openFor(recentRow.modelData)
                                        }

                                        contentItem: RowLayout {
                                            spacing: Kirigami.Units.mediumSpacing

                                            Kirigami.Icon {
                                                source: "application-x-project"
                                                Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                                                Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                                                Layout.alignment: Qt.AlignVCenter
                                                opacity: recentRow.canOpen ? 1.0 : 0.45
                                            }

                                            ColumnLayout {
                                                Layout.fillWidth: true
                                                Layout.minimumWidth: 60
                                                spacing: 1

                                                Controls.Label {
                                                    Layout.fillWidth: true
                                                    text: recentRow.modelData.exists
                                                        ? recentRow.modelData.name
                                                        : qsTr("%1 (missing)").arg(recentRow.modelData.name)
                                                    font.weight: Font.Medium
                                                    elide: Text.ElideRight
                                                    maximumLineCount: 1
                                                    color: recentRow.modelData.exists
                                                        ? Kirigami.Theme.textColor
                                                        : Kirigami.Theme.disabledTextColor
                                                    opacity: root.controller.engine_running ? 1.0 : 0.6
                                                }

                                                Controls.Label {
                                                    Layout.fillWidth: true
                                                    text: recentRow.modelData.dir_display || ""
                                                    font: Kirigami.Theme.smallFont
                                                    elide: Text.ElideMiddle
                                                    maximumLineCount: 1
                                                    opacity: 0.65
                                                }
                                            }

                                            Controls.Label {
                                                visible: startColumn.width >= 340 && (recentRow.modelData.time_display || "").length > 0
                                                text: recentRow.modelData.time_display || ""
                                                font: Kirigami.Theme.smallFont
                                                opacity: 0.65
                                                horizontalAlignment: Text.AlignRight
                                                Layout.alignment: Qt.AlignVCenter
                                            }

                                            Controls.ToolButton {
                                                id: removeRecentBtn
                                                icon.name: "list-remove"
                                                display: Controls.AbstractButton.IconOnly
                                                flat: true
                                                implicitWidth: 28
                                                implicitHeight: 28
                                                Layout.alignment: Qt.AlignVCenter
                                                opacity: recentRow.hovered || removeRecentBtn.hovered || !recentRow.modelData.exists ? 1.0 : 0.0
                                                Behavior on opacity { NumberAnimation { duration: 100 } }
                                                Accessible.name: qsTr("Remove from recent projects")
                                                Controls.ToolTip.visible: hovered
                                                Controls.ToolTip.text: qsTr("Remove from recent projects")
                                                onClicked: root.controller.remove_recent_project(recentRow.modelData.path)
                                            }
                                        }

                                        Kirigami.Separator {
                                            anchors.left: parent.left
                                            anchors.right: parent.right
                                            anchors.bottom: parent.bottom
                                            visible: recentRow.index < root.recentProjects.length - 1
                                        }
                                    }
                                }
                            }
                        }
                    }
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
                        readonly property int flatBase: 5 + index * 5
                        readonly property bool hasFlat: root.useFlatMeters && (flatBase + 4) < root.flatMeters.length
                        readonly property var meter: (!root.useFlatMeters && index < root.meterItems.length) ? root.meterItems[index] : null
                        readonly property int meterFlags: hasFlat ? (root.flatMeters[flatBase + 4] | 0) : 0
                        readonly property real meterInL: hasFlat ? root.flatMeters[flatBase] : (meter ? meter.in_l : 0.0)
                        readonly property real meterInR: hasFlat ? root.flatMeters[flatBase + 1] : (meter ? meter.in_r : 0.0)
                        readonly property real meterOutL: hasFlat ? root.flatMeters[flatBase + 2] : (meter ? meter.out_l : 0.0)
                        readonly property real meterOutR: hasFlat ? root.flatMeters[flatBase + 3] : (meter ? meter.out_r : 0.0)
                        readonly property bool meterInClipL: hasFlat ? ((meterFlags & 1) !== 0) : (meter ? !!meter.in_clip_l : false)
                        readonly property bool meterInClipR: hasFlat ? ((meterFlags & 2) !== 0) : (meter ? !!meter.in_clip_r : false)
                        readonly property bool meterOutClipL: hasFlat ? ((meterFlags & 4) !== 0) : (meter ? !!meter.out_clip_l : false)
                        readonly property bool meterOutClipR: hasFlat ? ((meterFlags & 8) !== 0) : (meter ? !!meter.out_clip_r : false)
                        readonly property bool meterClipWarn: hasFlat ? ((meterFlags & 16) !== 0) : (meter ? !!meter.clip_warning : false)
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
                                active: rowItem.meterClipWarn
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
                                    levelL: rowItem.meterInL
                                    levelR: rowItem.meterInR
                                    clipL: rowItem.meterInClipL
                                    clipR: rowItem.meterInClipR
                                    tooltipText: qsTr("Input level")
                                }
                                PeakMeter {
                                    Layout.preferredWidth: root.meterWidth
                                    Layout.preferredHeight: 12
                                    channels: rowItem.modelData.out_channels || 0
                                    baseColor: "#38BDF8"
                                    levelL: rowItem.meterOutL
                                    levelR: rowItem.meterOutR
                                    clipL: rowItem.meterOutClipL
                                    clipR: rowItem.meterOutClipR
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

    Controls.Menu {
        id: recentCtxMenu
        property var targetProject: null

        function openFor(proj) {
            targetProject = proj;
            popup();
        }

        Controls.MenuItem {
            text: qsTr("Open Project")
            icon.name: "document-open"
            enabled: recentCtxMenu.targetProject && root.controller.engine_running && !!recentCtxMenu.targetProject.exists
            onTriggered: root.openRecentProject(recentCtxMenu.targetProject.path)
        }
        Controls.MenuItem {
            text: qsTr("Open Containing Folder")
            icon.name: "folder-open"
            enabled: recentCtxMenu.targetProject && (recentCtxMenu.targetProject.path || "").length > 0
            onTriggered: {
                const p = recentCtxMenu.targetProject.path;
                const slash = p.lastIndexOf("/");
                if (slash > 0) {
                    const dir = p.slice(0, slash);
                    Qt.openUrlExternally("file:/" + "/" + dir.split("/").map(encodeURIComponent).join("/"));
                }
            }
        }
        Controls.MenuItem {
            text: qsTr("Copy Path")
            icon.name: "edit-copy"
            enabled: recentCtxMenu.targetProject && (recentCtxMenu.targetProject.path || "").length > 0
            onTriggered: {
                recentCopyField.text = recentCtxMenu.targetProject.path;
                recentCopyField.selectAll();
                recentCopyField.copy();
            }
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Remove from Recent Projects")
            icon.name: "list-remove"
            enabled: recentCtxMenu.targetProject !== null
            onTriggered: root.controller.remove_recent_project(recentCtxMenu.targetProject.path)
        }
    }

    TextEdit { id: recentCopyField; visible: false }
}
