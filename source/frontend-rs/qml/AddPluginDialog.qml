// SPDX-License-Identifier: GPL-2.0-or-later
pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import Qt.labs.qmlmodels
import org.kde.kirigami as Kirigami

Controls.ApplicationWindow {
    id: win
    required property var controller
    property int replacePluginId: -1
    property double targetToken: 0
    property var placement: null
    property int formatsMask: 1023
    property int typesMask: 15
    property int sortCol: 0
    property bool sortAsc: true
    property var catalogue: []
    property var results: []
    property var scan: ({})
    property int total: 0
    property int selected: -1
    readonly property var plugin: results[selected] || null
    readonly property int filters: (formatsMask !== 1023) + (typesMask !== 15) + (category.currentIndex > 0)
    readonly property bool canAdd: !!plugin && !scan.scanning
    readonly property var headings: ["★", qsTr("Name"), qsTr("Format"), qsTr("Maker"), qsTr("Category"), qsTr("Audio / MIDI")]
    readonly property var sortKeys: [-1, 0, 1, 3, 2, -1]
    property var hidden: []
    title: replacePluginId >= 0 ? qsTr("Replace Plugin") : qsTr("Add Plugin")
    modality: replacePluginId >= 0 ? Qt.WindowModal : Qt.NonModal
    width: 940
    height: 620
    minimumWidth: 700
    minimumHeight: 460

    function openForAdd() { openBrowser(-1, null); }
    function openForAddAt(x, y) { openBrowser(-1, Qt.point(x, y)); }
    function openForReplace(pid) { openBrowser(pid, null); }
    function openBrowser(pid, pos) {
        replacePluginId = pid;
        targetToken = pid < 0 ? 0 : controller.plugin_token(pid);
        placement = pos;
        bridge.currentIndex = 0;
        feedback.visible = false;
        selected = -1;
        runQuery(false);
        show();
        raise();
        requestActivate();
        find();
    }
    function find() {
        search.forceActiveFocus();
        search.selectAll();
    }
    function selectRow(index) {
        selected = Math.min(results.length - 1, Math.max(0, index));
        if (selected >= 0) table.positionViewAtRow(selected, TableView.Contain);
    }
    function filterRows(keep) {
        const key = keep && plugin ? plugin.key : "";
        const y = table.contentY;
        const terms = search.text.trim().toLowerCase().split(/\s+/);
        results = catalogue.filter(p => terms.every(t => p.search.includes(t)));
        rows.rows = results;
        selected = results.length ? Math.max(0, results.findIndex(p => p.key === key)) : -1;
        table.contentY = keep ? Math.min(y, Math.max(0, table.contentHeight - table.height)) : 0;
    }
    function runQuery(keep) {
        const response = JSON.parse(controller.query_plugins_json(favorites.checked,
            category.currentIndex > 0 ? category.currentValue : -1, formatsMask, typesMask, sortCol, sortAsc));
        scan = response;
        if (scan.scanning) return;
        total = response.total_count || response.items.length;
        catalogue = response.items.map(p => {
            p.search = [p.name, p.maker, p.format, p.label, p.category].join(" ").toLowerCase();
            p.io = p.audio_ins + "/" + p.audio_outs + "   " + p.midi_ins + "/" + p.midi_outs;
            p.star = p.favorite ? "★" : "☆";
            return p;
        });
        filterRows(keep);
    }
    function resetFilters() {
        formatsMask = 1023;
        typesMask = 15;
        category.currentIndex = 0;
        favorites.checked = false;
        search.clear();
        runQuery(false);
    }
    function commit(again) {
        if (!canAdd) return;
        const item = plugin;
        const rid = targetToken ? controller.resolve_plugin(targetToken) : -1;
        if (replacePluginId >= 0 && rid < 0) { close(); return; }
        const error = controller.add_plugin_by_key_at(item.key, rid, bridge.currentIndex,
            !!placement, placement ? placement.x : 0, placement ? placement.y : 0);
        if (!error && (!again || rid >= 0)) { close(); return; }
        if (!error) placement = null;
        feedback.type = error ? Kirigami.MessageType.Error : Kirigami.MessageType.Positive;
        feedback.text = error || qsTr("Added %1").arg(item.name);
        feedback.visible = true;
        find();
    }
    Connections {
        target: win.controller
        function onDiscovery_revisionChanged() { if (win.visible) win.runQuery(true); }
    }
    Shortcut { sequence: "Ctrl+Return"; enabled: win.replacePluginId < 0 && !refreshModal.opened && !filterPopup.opened; onActivated: win.commit(true) }
    Shortcut { sequences: [StandardKey.Close]; onActivated: win.close() }
    Shortcut {
        sequence: "Escape"
        enabled: !refreshModal.opened && !filterPopup.opened && !columnsMenu.opened && !itemMenu.opened
        onActivated: { if (search.text) { search.clear(); win.find(); } else win.close(); }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Kirigami.Units.largeSpacing
        Keys.onShortcutOverride: event => {
            if (event.matches(StandardKey.Find)) event.accepted = true;
        }
        Keys.onPressed: event => {
            if (event.matches(StandardKey.Find)) {
                win.find();
                event.accepted = true;
            }
        }
        spacing: Kirigami.Units.smallSpacing
        RowLayout {
            Layout.fillWidth: true
            Timer {
                id: searchDebounce
                interval: 45
                repeat: false
                onTriggered: win.filterRows(false)
            }
            Kirigami.SearchField {
                id: search
                autoAccept: false
                focusSequence: ""
                Component.onCompleted: if ("focusSequences" in search) search.focusSequences = []
                Layout.fillWidth: true
                Layout.minimumWidth: 80
                placeholderText: qsTr("Search plugins…")
                onTextChanged: {
                    if (text.length === 0) {
                        searchDebounce.stop();
                        win.filterRows(false);
                    } else {
                        searchDebounce.restart();
                    }
                }
                Keys.onDownPressed: if (win.plugin) table.forceActiveFocus()
                Keys.onReturnPressed: { searchDebounce.stop(); win.filterRows(false); win.commit(false); }
                Keys.onEnterPressed: { searchDebounce.stop(); win.filterRows(false); win.commit(false); }
            }
            Controls.ToolButton {
                id: favorites
                text: qsTr("Favorites")
                icon.name: "bookmarks"
                checkable: true
                display: win.width < 800 ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                onToggled: win.runQuery(false)
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: text
            }
            Controls.ToolButton {
                id: filtersButton
                icon.name: "view-filter"
                text: win.filters ? qsTr("Filters (%1)").arg(win.filters) : qsTr("Filters")
                onClicked: filterPopup.open()
            }
            Controls.ToolButton {
                text: qsTr("Refresh…")
                icon.name: "view-refresh"
                enabled: !win.scan.scanning
                onClicked: refreshModal.open()
            }
        }
        Kirigami.InlineMessage { id: feedback; Layout.fillWidth: true; showCloseButton: true; visible: false }
        RowLayout {
            visible: !!win.scan.scanning
            Controls.ProgressBar { value: win.scan.scan_progress || 0 }
            Controls.Label { Layout.fillWidth: true; elide: Text.ElideMiddle; text: win.scan.scan_status || "" }
            Controls.Button { text: qsTr("Skip"); onClicked: win.controller.skip_discovery() }
            Controls.Button { text: qsTr("Cancel Scan"); onClicked: win.controller.cancel_discovery() }
        }
        Controls.Frame {
            Layout.fillWidth: true
            Layout.fillHeight: true
            padding: 0
            enabled: !win.scan.scanning
            Kirigami.Theme.colorSet: Kirigami.Theme.View
            Kirigami.Theme.inherit: false
            ColumnLayout {
                anchors.fill: parent
                spacing: 0
                Controls.HorizontalHeaderView {
                    id: header
                    alternatingRows: false
                    Layout.minimumHeight: table.pitch
                    Layout.maximumHeight: table.pitch
                    rowHeightProvider: () => table.pitch
                    Layout.fillWidth: true
                    syncView: table
                    model: win.headings
                    clip: true
                    resizableColumns: true
                    delegate: Controls.ToolButton {
                        required property int index
                        readonly property int sortKey: win.sortKeys[index]
                        text: win.headings[index] + (sortKey === win.sortCol ? (win.sortAsc ? " ▲" : " ▼") : "")
                        onClicked: {
                            if (sortKey < 0) return;
                            win.sortAsc = sortKey !== win.sortCol || !win.sortAsc;
                            win.sortCol = sortKey;
                            win.runQuery(false);
                        }
                        TapHandler { acceptedButtons: Qt.RightButton; onTapped: columnsMenu.popup() }
                    }
                }
                TableView {
                    id: table
                    alternatingRows: false
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    activeFocusOnTab: true
                    keyNavigationEnabled: false
                    boundsBehavior: Flickable.StopAtBounds
                    Controls.ScrollBar.vertical: Controls.ScrollBar {}
                    Controls.ScrollBar.horizontal: Controls.ScrollBar {}
                    model: TableModel {
                        id: rows
                        TableModelColumn { display: "star" }
                        TableModelColumn { display: "name" }
                        TableModelColumn { display: "format" }
                        TableModelColumn { display: "maker" }
                        TableModelColumn { display: "category" }
                        TableModelColumn { display: "io" }
                    }
                    readonly property real unit: Kirigami.Units.gridUnit
                    readonly property real pitch: Math.max(unit * 1.65, 30)
                    rowHeightProvider: row => pitch
                    function sizeOf(c) {
                        if (win.hidden.includes(c)) return 0;
                        const explicit = explicitColumnWidth(c);
                        if (explicit > 0) return Math.max(unit * 3, explicit);
                        if (c === 4 && width < 42 * unit || c === 5 && width < 51 * unit) return 0;
                        return [2, 0, 5, 9, 7, 7][c] * unit;
                    }
                    columnWidthProvider: c => {
                        if (c !== 1 || explicitColumnWidth(c) > 0) return sizeOf(c);
                        return Math.max(unit * 11, width - [0,2,3,4,5].reduce((w, i) => w + sizeOf(i), 18));
                    }
                    onWidthChanged: Qt.callLater(forceLayout)
                    Keys.onPressed: event => {
                        const page = Math.max(1, Math.floor(height / pitch) - 1);
                        const i = win.selected;
                        switch (event.key) {
                        case Qt.Key_Up: if (i <= 0) win.find(); else win.selectRow(i - 1); break;
                        case Qt.Key_Down: win.selectRow(i + 1); break;
                        case Qt.Key_PageUp: win.selectRow(i - page); break;
                        case Qt.Key_PageDown: win.selectRow(i + page); break;
                        case Qt.Key_Home: win.selectRow(0); break;
                        case Qt.Key_End: win.selectRow(win.results.length - 1); break;
                        case Qt.Key_Space: if (win.plugin) win.controller.toggle_favorite(win.plugin.key); break;
                        case Qt.Key_Enter: case Qt.Key_Return: win.commit(!!(event.modifiers & Qt.ControlModifier)); break;
                        default: return;
                        }
                        event.accepted = true;
                    }
                    delegate: Controls.ItemDelegate {
                        required property int row
                        required property int column
                        required property var model
                        text: String(model.display)
                        highlighted: row === win.selected
                        activeFocusOnTab: false
                        font.bold: highlighted && column === 1
                        Accessible.name: column === 0 ? qsTr("Toggle favorite") : text
                        onClicked: {
                            win.selected = row;
                            table.forceActiveFocus();
                            if (column === 0) win.controller.toggle_favorite(win.plugin.key);
                        }
                        onDoubleClicked: if (column !== 0) win.commit(false)
                        TapHandler {
                            acceptedButtons: Qt.RightButton
                            onTapped: { win.selected = parent.row; itemMenu.popup(); }
                        }
                    }
                }
            }
            Kirigami.PlaceholderMessage {
                anchors.centerIn: parent
                width: parent.width - 24
                visible: !win.results.length && !win.scan.scanning
                text: !win.total ? qsTr("No plugins scanned") : search.text ? qsTr("No matching plugins")
                    : favorites.checked && !win.filters ? qsTr("No favorites found") : qsTr("No plugins match the filters")
                helpfulAction: Controls.Action {
                    text: !win.total ? qsTr("Scan Plugins…") : search.text ? qsTr("Clear Search") : qsTr("Reset Filters")
                    onTriggered: { if (!win.total) refreshModal.open(); else if (search.text) search.clear(); else win.resetFilters(); }
                }
            }
        }
        Controls.Label {
            Layout.fillWidth: true
            elide: Text.ElideRight
            textFormat: Text.PlainText
            text: win.plugin ? [win.plugin.name, win.plugin.format, win.plugin.maker, win.plugin.category, win.plugin.io].join("  ·  ") : ""
        }
        RowLayout {
            Controls.Label { Layout.fillWidth: true; elide: Text.ElideRight; text: qsTr("%1 matches").arg(win.results.length) }
            Controls.Button { text: qsTr("Cancel"); onClicked: win.close() }
            Controls.Button {
                visible: win.replacePluginId < 0
                text: qsTr("Add and Continue")
                enabled: win.canAdd
                onClicked: win.commit(true)
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: text + " (Ctrl+Enter)"
            }
            Controls.Button {
                text: win.replacePluginId >= 0 ? qsTr("Replace") : qsTr("Add")
                enabled: win.canAdd
                highlighted: true
                onClicked: win.commit(false)
            }
        }
    }
    Controls.Menu {
        id: columnsMenu
        Repeater {
            model: [2,3,4,5]
            Controls.MenuItem {
                required property int modelData
                text: win.headings[modelData]
                checkable: true
                checked: !win.hidden.includes(modelData)
                onTriggered: {
                    win.hidden = checked ? win.hidden.filter(c => c !== modelData) : win.hidden.concat(modelData);
                    table.forceLayout();
                }
            }
        }
        Controls.MenuItem { text: qsTr("Reset Columns"); onTriggered: { win.hidden = []; table.clearColumnWidths(); table.forceLayout(); } }
    }
    Controls.Menu {
        id: itemMenu
        Controls.MenuItem {
            text: qsTr("Copy Plugin Path")
            enabled: !!win.plugin && !!win.plugin.filename
            onTriggered: { copyField.text = win.plugin.filename; copyField.selectAll(); copyField.copy(); }
        }
    }
    TextEdit { id: copyField; visible: false }
    Controls.Popup {
        id: filterPopup
        focus: true
        onClosed: win.find()
        anchors.centerIn: Controls.Overlay.overlay
        width: Math.min(win.width - 24, 570)
        height: Math.min(win.height - 24, options.implicitHeight + 32)
        modal: true
        Controls.ScrollView {
            anchors.fill: parent
            clip: true
            ColumnLayout {
                id: options
                width: filterPopup.availableWidth - 16
                Controls.Label { text: qsTr("Format") }
                Flow {
                    spacing: Kirigami.Units.largeSpacing
                    Layout.fillWidth: true
                    Repeater {
                        model: ["Internal","LADSPA","DSSI","LV2","VST2","VST3","CLAP","SF2","SFZ","JSFX"]
                        Controls.CheckBox {
                            required property string modelData
                            required property int index
                            text: modelData
                            checked: !!(win.formatsMask & (1 << index))
                            onToggled: { win.formatsMask ^= 1 << index; win.runQuery(false); }
                        }
                    }
                }
                Controls.Label { text: qsTr("Type") }
                Flow {
                    spacing: Kirigami.Units.largeSpacing
                    Layout.fillWidth: true
                    Repeater {
                        model: [qsTr("Effect"), qsTr("Instrument"), qsTr("MIDI"), qsTr("Other")]
                        Controls.CheckBox {
                            required property string modelData
                            required property int index
                            text: modelData
                            checked: !!(win.typesMask & (1 << index))
                            onToggled: { win.typesMask ^= 1 << index; win.runQuery(false); }
                        }
                    }
                }
                RowLayout {
                    Controls.Label { text: qsTr("Category:") }
                    Controls.ComboBox {
                        id: category
                        model: [{id:-1,label:qsTr("All")}].concat(JSON.parse(win.controller.categories_json || "[]"))
                        textRole: "label"
                        valueRole: "id"
                        onActivated: win.runQuery(false)
                    }
                }
                RowLayout {
                    Controls.Label { text: qsTr("Hosting:") }
                    Controls.ComboBox { id: bridge; model: [qsTr("Auto"), qsTr("Run in Bridge"), qsTr("In-Process")] }
                }
                RowLayout {
                    Controls.Button { text: qsTr("Reset Filters"); onClicked: win.resetFilters() }
                    Item { Layout.fillWidth: true }
                    Controls.Button { text: qsTr("Done"); onClicked: filterPopup.close() }
                }
            }
        }
    }
    // Refresh Plugins Options Modal
    Controls.Dialog {
        id: refreshModal
        property int scanMask: 0x3FF
        title: qsTr("Refresh Plugins")
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Ok | Controls.Dialog.Cancel
        width: Math.min(win.width - 24, 620)

        contentItem: ColumnLayout {
            spacing: 10
            Controls.Label { text: qsTr("Select plugin formats to scan:") }
            GridLayout {
                Layout.fillWidth: true
                columns: 3
                columnSpacing: 10
                rowSpacing: 6
                Repeater {
                    model: ["Internal", "LADSPA", "DSSI", "LV2", "VST2", "VST3", "CLAP", "SF2", "SFZ", "JSFX"]
                    delegate: Controls.CheckBox {
                        required property string modelData
                        required property int index
                        text: modelData
                        checked: (refreshModal.scanMask & (1 << index)) !== 0
                        onToggled: {
                            if (checked) refreshModal.scanMask |= (1 << index);
                            else refreshModal.scanMask &= ~(1 << index);
                        }
                    }
                }
            }
            Rectangle {
                Layout.fillWidth: true
                height: 1
                color: Qt.alpha(Kirigami.Theme.textColor, 0.14)
            }
            Controls.CheckBox {
                id: rescanAllCb
                Layout.fillWidth: true
                text: qsTr("Ignore cache and rescan all files")
            }
        }

        onAccepted: {
            win.controller.start_discovery(refreshModal.scanMask, rescanAllCb.checked);
        }
    }
}
