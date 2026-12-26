// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtCore
import org.kde.kirigami as Kirigami
import org.franca.app 1.0

Controls.ApplicationWindow {
    id: mainWindow
    visible: true
    width: 1180
    height: 760
    minimumWidth: 740
    minimumHeight: 500
    title: ctrl.window_title

    property int currentPage: 0

    function showWorkspace(page, split) {
        if (ctrl.split_view !== split)
            ctrl.set_layout_toggle("split_view", split);
        currentPage = page;
        (split || page === 1 ? patchbayView : rackView).forceActiveFocus();
    }

    property bool forceClose: false
    property bool syncGuard: false
    property var recentProjects: []
    function refreshRecentProjects() {
        try { recentProjects = JSON.parse(ctrl.recent_projects_json || "[]"); } catch (e) { recentProjects = []; }
    }
    function openRecentProject(path) {
        if (!ctrl.engine_running) return;
        dialogs.confirmAction("open", function() {
            ctrl.open_recent_project(path);
        });
    }
    readonly property var defaultKeys: ["Ctrl+P", "Alt+1", "Alt+2", "Alt+3", "", ""]
    Settings {
        id: layoutPrefs
        category: "Workspace"
        property var keys: mainWindow.defaultKeys.slice()
        property bool transport: false
        property bool logs: false
        property bool compact: false
        property bool minimap: true
    }
    readonly property bool rackVisible: ctrl.split_view || currentPage === 0
    readonly property bool patchbayVisible: ctrl.split_view || currentPage === 1
    function containsFocus(pane) {
        for (let item = activeFocusItem; item; item = item.parent)
            if (item === pane) return true;
        return false;
    }
    readonly property bool canvasFocus: patchbayVisible && containsFocus(patchbayView)

    function loadFiles(paths) {
        while (paths.length) {
            const path = paths.shift();
            if (ctrl.is_project_url(path) && ctrl.project_dirty) {
                dialogs.confirmAction("open", function() {
                    ctrl.load_file_url(path);
                    mainWindow.loadFiles(paths);
                });
                return;
            }
            ctrl.load_file_url(path);
        }
    }

    function capturePreparePatchbay() {
        mainWindow.currentPage = 1;
        ctrl.refresh_patchbay();
        ctrl.arrange_patchbay();
        patchbayView.zoomFit();
    }

    function captureQuit() {
        mainWindow.forceClose = true;
        mainWindow.close();
    }

    Component.onCompleted: {
        refreshRecentProjects();
        if (ctrl.pending_recovery_json && ctrl.pending_recovery_json.length > 0) {
            dialogs.openRecovery(ctrl.pending_recovery_json);
        }
    }

    FrancaController {
        id: ctrl
        onAlert_requested: function(title, message) {
            dialogs.openAlert(title, message);
        }
        onIpc_ui_action: function(action, payload) {
            if (action === "view.tab") {
                if (payload === "rack") { layoutPrefs.logs = false; mainWindow.currentPage = 0; }
                else if (payload === "patchbay") mainWindow.currentPage = ctrl.split_view ? 0 : 1;
                else if (payload === "logs") layoutPrefs.logs = true;
            } else if (action === "canvas.zoom") {
                if (payload === "fit") patchbayView.zoomFit();
                else if (payload === "reset") patchbayView.zoomReset();
                else if (payload === "in") patchbayView.zoomIn();
                else if (payload === "out") patchbayView.zoomOut();
                else {
                    var zv = parseFloat(payload);
                    if (!isNaN(zv) && zv > 0) {
                        patchbayView.zoom = Math.max(0.2, Math.min(3.0, zv));
                        patchbayView.parseScene();
                    }
                }
            } else if (action === "canvas.search") {
                patchbayView.openSearch();
                if (payload && payload.length > 0) {
                    patchbayView.searchQuery = payload;
                    patchbayView.updateSearchResults();
                    if (patchbayView.searchSelectedIdx >= 0) {
                        patchbayView.jumpToSearchMatch(patchbayView.searchSelectedIdx);
                    }
                }
            } else if (action === "canvas.search.close") {
                patchbayView.closeSearch();
            }
        }
        onFocus_patchbay_requested: {
            if (!ctrl.split_view) {
                mainWindow.currentPage = 1;

            }
        }

        onSplit_viewChanged: {
            if (ctrl.split_view && mainWindow.currentPage === 1) {
                mainWindow.currentPage = 0;
            }
        }
        onSelected_patchbay_plugin_idChanged: {
            if (!mainWindow.syncGuard && ctrl.selected_patchbay_plugin_id >= 0) {
                mainWindow.syncGuard = true;
                rackView.focusPlugin(ctrl.selected_patchbay_plugin_id);
                mainWindow.syncGuard = false;
            }
        }
        onQuit_signal_received: {
            mainWindow.forceClose = true;
            mainWindow.close();
        }
        onRecent_projects_jsonChanged: mainWindow.refreshRecentProjects()
    }

    // Periodic engine idle, meter, transport & discovery poll
    // Adaptive interval: full rate when visible with active engine/plugins; slower when minimized or idle on start page
    Timer {
        id: pollTimer
        readonly property bool isMinimized: mainWindow.visibility === Window.Minimized || !mainWindow.visible
        readonly property bool isIdleStart: !ctrl.engine_running || (ctrl.plugin_count === 0 && !addPluginDlg.visible)
        interval: isMinimized
            ? 250
            : (isIdleStart ? Math.max(80, Math.min(100, ctrl.refresh_interval_ms * 4))
                           : Math.max(10, Math.min(100, ctrl.refresh_interval_ms)))
        running: !francaUiBusy
        repeat: true
        onTriggered: ctrl.poll_tick()
    }

    onClosing: function(close) {
        if (!forceClose && (ctrl.project_dirty || (ctrl.confirm_exit && ctrl.plugin_count > 0))) {
            close.accepted = false;
            dialogs.confirmAction("quit", function() { mainWindow.captureQuit(); });
            return;
        }
        patchbayView.saveViewport();
        pollTimer.stop();
        ctrl.shutdown_clean();
    }

    Controls.Action { id: newAction; shortcut: StandardKey.New; text: qsTr("New"); icon.name: "document-new"; enabled: ctrl.engine_running; onTriggered: dialogs.confirmAction("new", function() { ctrl.file_new(); }) }
    Controls.Action { id: openAction; shortcut: StandardKey.Open; text: qsTr("Open…"); icon.name: "document-open"; enabled: ctrl.engine_running; onTriggered: dialogs.confirmAction("open", function() { ctrl.file_open(); }) }
    Controls.Action { id: saveAction; shortcut: StandardKey.Save; text: qsTr("Save"); icon.name: "document-save"; enabled: ctrl.engine_running; onTriggered: ctrl.file_save() }
    Controls.Action { id: saveAsAction; shortcut: StandardKey.SaveAs; text: qsTr("Save As…"); icon.name: "document-save-as"; enabled: ctrl.engine_running; onTriggered: ctrl.file_save_as() }
    Controls.Action { id: undoAction; shortcut: StandardKey.Undo; text: ctrl.undo_label; icon.name: "edit-undo"; enabled: ctrl.can_undo; onTriggered: ctrl.undo() }
    Controls.Action { id: redoAction; shortcut: StandardKey.Redo; text: ctrl.redo_label; icon.name: "edit-redo"; enabled: ctrl.can_redo; onTriggered: ctrl.redo() }
    Controls.Action { id: addAction; shortcut: layoutPrefs.keys[0]; text: qsTr("Add Plugin…"); icon.name: "list-add"; enabled: ctrl.engine_running; onTriggered: addPluginDlg.openForAdd() }
    Controls.Action { id: quitAction; shortcut: StandardKey.Quit; text: qsTr("Quit"); icon.name: "application-exit"; onTriggered: mainWindow.close() }
    Controls.Action { id: startAction; shortcut: layoutPrefs.keys[4]; text: qsTr("Start"); icon.name: "media-playback-start"; enabled: !ctrl.engine_running; onTriggered: ctrl.start_engine() }
    Controls.Action { id: stopAction; shortcut: layoutPrefs.keys[5]; text: qsTr("Stop"); icon.name: "media-playback-stop"; enabled: ctrl.engine_running; onTriggered: dialogs.confirmAction("stop", function() { ctrl.stop_engine(); }) }
    Controls.Action {
        id: filesAction
        text: qsTr("Files")
        icon.name: "sidebar-show-symbolic"
        checkable: true
        checked: ctrl.show_side_panel
        onTriggered: ctrl.set_layout_toggle("show_side_panel", checked)
    }
    Shortcut { sequence: "Ctrl+Y"; enabled: ctrl.can_redo; onActivated: ctrl.redo() }
    Shortcut { sequence: "Ctrl+\\"; onActivated: ctrl.set_layout_toggle("split_view", !ctrl.split_view) }
    Controls.Action { id: rackAction; text: qsTr("Rack"); shortcut: layoutPrefs.keys[1]; onTriggered: mainWindow.showWorkspace(0, false) }
    Controls.Action { id: patchAction; text: qsTr("Patchbay"); shortcut: layoutPrefs.keys[2]; onTriggered: mainWindow.showWorkspace(1, false) }
    Controls.Action { id: splitAction; text: qsTr("Split"); shortcut: layoutPrefs.keys[3]; onTriggered: mainWindow.showWorkspace(0, true) }
    Shortcut {
        sequence: "Ctrl+F"
        enabled: mainWindow.active
        onActivated: {
            if (side.visible && mainWindow.containsFocus(side)) side.findFile();
            else if (mainWindow.rackVisible && (!ctrl.split_view || mainWindow.containsFocus(rackView))) rackView.findPlugin();
            else patchbayView.openSearch();
        }
    }
    Shortcut { sequence: "Ctrl+L"; onActivated: { if (!ctrl.show_side_panel) ctrl.set_layout_toggle("show_side_panel", true); Qt.callLater(side.editLocation); } }
    Shortcut { sequence: "Ctrl+G"; enabled: ctrl.engine_running && mainWindow.canvasFocus; onActivated: { ctrl.arrange_patchbay(); patchbayView.zoomFit(); } }
    Shortcut { sequences: ["Ctrl+R", "F5"]; enabled: ctrl.engine_running && mainWindow.canvasFocus; onActivated: ctrl.refresh_patchbay() }
    Shortcut { sequences: ["Ctrl++", "Ctrl+="]; enabled: mainWindow.canvasFocus; onActivated: patchbayView.zoomIn() }
    Shortcut { sequence: "Ctrl+-"; enabled: mainWindow.canvasFocus; onActivated: patchbayView.zoomOut() }
    Shortcut { sequence: "Ctrl+1"; enabled: mainWindow.canvasFocus; onActivated: patchbayView.zoomReset() }
    Shortcut { sequence: "Home"; enabled: patchbayView.activeFocus; onActivated: patchbayView.zoomFit() }
    Shortcut { sequence: "Ctrl+A"; enabled: patchbayView.activeFocus; onActivated: patchbayView.selectAllBoxes() }

    // Native KDE Menu Bar
    menuBar: Controls.MenuBar {
        Controls.Menu {
            title: qsTr("&File")
            Controls.MenuItem { action: newAction }
            Controls.MenuItem { action: openAction }
            Controls.Menu {
                id: recentMenu
                title: qsTr("Open &Recent")
                icon.name: "document-open-recent"
                enabled: mainWindow.recentProjects.length > 0
                Instantiator {
                    model: mainWindow.recentProjects
                    delegate: Controls.MenuItem {
                        required property var modelData
                        text: modelData.exists
                            ? (modelData.filename + (modelData.dir_display ? "  [" + modelData.dir_display + "]" : ""))
                            : qsTr("%1 (missing)").arg(modelData.filename)
                        icon.name: "application-x-project"
                        enabled: ctrl.engine_running && !!modelData.exists
                        onTriggered: mainWindow.openRecentProject(modelData.path)
                    }
                    onObjectAdded: function(index, object) { recentMenu.insertItem(index, object); }
                    onObjectRemoved: function(index, object) { recentMenu.removeItem(object); }
                }
                Controls.MenuSeparator {}
                Controls.MenuItem {
                    text: qsTr("Clear Recent Projects")
                    icon.name: "edit-clear"
                    onTriggered: ctrl.clear_recent_projects()
                }
            }
            Controls.MenuItem { action: saveAction }
            Controls.MenuItem { action: saveAsAction }
            Controls.MenuSeparator {}
            Controls.MenuItem { action: quitAction }
        }

        Controls.Menu {
            title: qsTr("&Edit")
            Controls.MenuItem { action: undoAction }
            Controls.MenuItem { action: redoAction }
        }

        Controls.Menu {
            title: qsTr("&View")
            Controls.MenuItem { action: rackAction }
            Controls.MenuItem { action: patchAction }
            Controls.MenuItem { action: splitAction }
            Controls.MenuSeparator {}
            Controls.MenuItem { action: filesAction }
            Controls.MenuItem { text: qsTr("Transport"); checkable: true; checked: layoutPrefs.transport; onTriggered: layoutPrefs.transport = checked }
            Controls.MenuItem {
                text: qsTr("Minimap")
                checkable: true
                checked: ctrl.split_view ? ctrl.split_minimap_dock !== 0 : layoutPrefs.minimap
                onTriggered: {
                    if (ctrl.split_view) ctrl.apply_split_minimap_dock(checked ? 2 : 0);
                    else layoutPrefs.minimap = checked;
                }
            }
            Controls.MenuItem { text: qsTr("Compact Rack"); checkable: true; checked: rackView.compactRows; onTriggered: rackView.compactRows = checked }
            Controls.MenuItem { text: qsTr("Logs"); checkable: true; checked: layoutPrefs.logs; onTriggered: layoutPrefs.logs = checked }
            Controls.MenuItem { text: qsTr("Show Toolbar"); checkable: true; checked: ctrl.show_toolbar; onTriggered: ctrl.set_layout_toggle("show_toolbar", checked) }
            Controls.MenuItem {
                text: qsTr("Show Patchbay Peak Meters")
                checkable: true
                checked: ctrl.show_meters
                onToggled: ctrl.set_layout_toggle("show_meters", checked)
            }
            Controls.MenuItem {
                text: qsTr("Show Patchbay Keyboard")
                checkable: true
                checked: ctrl.show_keyboard
                onToggled: ctrl.set_layout_toggle("show_keyboard", checked)
            }
        }

        Controls.Menu {
            title: qsTr("E&ngine")
            Controls.MenuItem { action: startAction }
            Controls.MenuItem { action: stopAction }
            Controls.MenuSeparator {}
            Controls.MenuItem { text: qsTr("Panic (All Notes Off)"); enabled: ctrl.engine_running; onTriggered: ctrl.engine_panic() }
            Controls.MenuItem { text: qsTr("Clear Xruns"); enabled: ctrl.engine_running; onTriggered: ctrl.clear_xruns() }
            Controls.MenuItem { text: qsTr("Driver Settings…"); icon.name: "configure"; enabled: ctrl.engine_running; onTriggered: runtimeDriverDlg.openRuntime() }
        }

        Controls.Menu {
            title: qsTr("&Plugin")
            Controls.MenuItem { action: addAction }
            Controls.MenuItem {
                text: qsTr("Add JACK Application…")
                visible: ctrl.jack_apps_enabled
                enabled: ctrl.engine_running
                onTriggered: dialogs.openJackApp()
            }
            Controls.MenuItem { text: qsTr("Remove All…"); icon.name: "edit-delete"; enabled: ctrl.plugin_count > 0; onTriggered: dialogs.openConfirmRemoveAll() }
            Controls.MenuSeparator {}
            Controls.Menu {
                title: qsTr("Macros")
                enabled: ctrl.plugin_count > 0
                Controls.MenuItem { text: qsTr("Enable All"); onTriggered: ctrl.macro_enable_all() }
                Controls.MenuItem { text: qsTr("Disable All"); onTriggered: ctrl.macro_disable_all() }
                Controls.MenuSeparator {}
                Controls.MenuItem { text: qsTr("Volume 100%"); onTriggered: ctrl.macro_volume_100() }
                Controls.MenuItem { text: qsTr("Mute All"); onTriggered: ctrl.macro_mute_all() }
                Controls.MenuSeparator {}
                Controls.MenuItem { text: qsTr("Dry/Wet 100%"); onTriggered: ctrl.macro_wet_100() }
                Controls.MenuItem { text: qsTr("Bypass All (Dry/Wet 0%)"); onTriggered: ctrl.macro_bypass_all() }
                Controls.MenuItem { text: qsTr("Center Balance / Pan"); onTriggered: ctrl.macro_center_balance() }
            }
        }

        Controls.Menu {
            title: qsTr("&Routing")
            enabled: ctrl.engine_running
            Controls.MenuItem {
                text: qsTr("Plugin Routing (Internal)")
                checkable: true
                checked: !ctrl.external_patchbay
                onTriggered: { patchbayView.needsInitialFit = true; ctrl.switch_external_patchbay(false); }
            }
            Controls.MenuItem {
                text: qsTr("System Routing (External)")
                checkable: true
                checked: ctrl.external_patchbay
                onTriggered: { patchbayView.needsInitialFit = true; ctrl.switch_external_patchbay(true); }
            }
            Controls.MenuSeparator {}
            Controls.MenuItem { text: qsTr("Arrange"); icon.name: "view-sort-ascending"; onTriggered: { ctrl.arrange_patchbay(); patchbayView.zoomFit(); } }
            Controls.MenuItem { text: qsTr("Refresh"); icon.name: "view-refresh"; onTriggered: ctrl.refresh_patchbay() }
            Controls.MenuSeparator {}
            Controls.Menu {
                title: qsTr("Zoom")
                Controls.MenuItem { text: qsTr("Auto-Fit"); icon.name: "zoom-fit-best"; onTriggered: patchbayView.zoomFit() }
                Controls.MenuItem { text: qsTr("Zoom In"); icon.name: "zoom-in"; onTriggered: patchbayView.zoomIn() }
                Controls.MenuItem { text: qsTr("Zoom Out"); icon.name: "zoom-out"; onTriggered: patchbayView.zoomOut() }
                Controls.MenuItem { text: qsTr("Zoom 100%"); icon.name: "zoom-original"; onTriggered: patchbayView.zoomReset() }
            }
            Controls.Menu {
                title: qsTr("Save Image")
                Controls.MenuItem { text: qsTr("Save PNG (1x)…"); onTriggered: ctrl.save_patchbay_image(1.0) }
                Controls.MenuItem { text: qsTr("Save PNG (2x)…"); onTriggered: ctrl.save_patchbay_image(2.0) }
                Controls.MenuItem { text: qsTr("Save PNG (4x)…"); onTriggered: ctrl.save_patchbay_image(4.0) }
                Controls.MenuSeparator {}
                Controls.MenuItem { text: qsTr("Copy to Clipboard"); icon.name: "edit-copy"; onTriggered: ctrl.copy_patchbay_image() }
            }
        }

        Controls.Menu {
            title: qsTr("&Settings")
            Controls.MenuItem {
                text: qsTr("Configure Keyboard Shortcuts…")
                icon.name: "configure-shortcuts"
                onTriggered: {
                    shortcuts.source = "ShortcutDialog.qml";
                    if (shortcuts.item) shortcuts.item.configure(layoutPrefs, mainWindow.defaultKeys, [addAction, rackAction, patchAction, splitAction, startAction, stopAction]);
                    else dialogs.openAlert(text, qsTr("Install KDE Quick Controls to edit shortcuts."));
                }
            }
            Controls.MenuItem {
                action: Controls.Action {
                    text: qsTr("Configure Franca…")
                    icon.name: "configure"
                    shortcut: "Ctrl+Shift+,"
                    onTriggered: settingsDlg.openSettings()
                }
            }
        }

        Controls.Menu {
            title: qsTr("&Help")
            Controls.MenuItem { text: qsTr("Keyboard and Mouse Shortcuts"); onTriggered: dialogs.openAlert(text,
                qsTr("%1   Add plugin\nCtrl+Enter   Add and continue\nCtrl+F   Search active pane\nCtrl+L   File location\nF2   Rename effect\nAlt+↑ / ↓   Move effect\nShift+F10   Effect menu\nShift+drag   Fine adjustment\nDouble-click slider   Reset\n\nRouting\nDrag between ports to connect.\nMiddle-drag to pan. Ctrl+middle-drag to cut cables.\nShift+click to extend selection. Esc to cancel.").arg(layoutPrefs.keys[0] || qsTr("Unassigned"))) }
            Controls.MenuItem {
                text: qsTr("About Franca")
                icon.name: "help-about"
                onTriggered: dialogs.openAbout()
            }
        }
    }

    Loader { id: shortcuts }

    component IconAction: Controls.ToolButton {
        display: Controls.AbstractButton.IconOnly
        Controls.ToolTip.visible: hovered
        Controls.ToolTip.text: text
    }

    header: ColumnLayout {
        spacing: 0
        Controls.ToolBar {
            Layout.fillWidth: true
            visible: ctrl.show_toolbar
            contentItem: RowLayout {
                spacing: Kirigami.Units.smallSpacing
                IconAction { action: filesAction }
                Controls.ToolSeparator {}
                IconAction { action: newAction }
                IconAction { action: openAction }
                IconAction { action: saveAction }
                Controls.ToolSeparator {}
                IconAction { action: undoAction }
                IconAction { action: redoAction }
                Controls.ToolSeparator {}
                Controls.ToolButton {
                    action: addAction
                    display: mainWindow.width < 42 * Kirigami.Units.gridUnit ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: text + (addAction.shortcut ? " (" + addAction.shortcut + ")" : "")
                }
                Item { Layout.fillWidth: true }
                Controls.Label {
                    visible: mainWindow.width >= 52 * Kirigami.Units.gridUnit
                    text: ctrl.autosave_status
                    font: Kirigami.Theme.smallFont
                    elide: Text.ElideRight
                    Layout.maximumWidth: mainWindow.width / 6
                }
                IconAction { action: ctrl.engine_running ? stopAction : startAction }
            }
        }
        Controls.TabBar {
            Layout.fillWidth: true
            currentIndex: ctrl.split_view ? 2 : mainWindow.currentPage
            Controls.TabButton { action: rackAction }
            Controls.TabButton { action: patchAction }
            Controls.TabButton { action: splitAction }
        }
        TransportBar { Layout.fillWidth: true; visible: layoutPrefs.transport; controller: ctrl }
    }

    // Main Content Area with Drag-and-Drop Support
    Item {
        anchors.fill: parent

        Controls.SplitView {
            anchors.fill: parent
            orientation: Qt.Vertical
            Controls.SplitView {
                Controls.SplitView.fillHeight: true
                Controls.SplitView.minimumHeight: 180
                orientation: Qt.Horizontal

                // Collapsible Left Tools Side Panel
                SidePanel {
                    id: side
                    visible: ctrl.show_side_panel
                    Controls.SplitView.preferredWidth: 240
                    Controls.SplitView.minimumWidth: 170
                    Controls.SplitView.maximumWidth: Math.max(170, Math.min(420, mainWindow.width - (ctrl.split_view ? 565 : 420)))
                    controller: ctrl
                    onLoadFile: path => mainWindow.loadFiles([path])
                }

                Item {
                    Controls.SplitView.fillWidth: true
                    // Patchbay on the left, rack on the right.
                    Controls.SplitView {
                        id: dualSplit
                        anchors.fill: parent
                        orientation: Qt.Horizontal

                        onResizingChanged: {
                            if (!resizing && ctrl.split_view && width > 200 && patchbayView.width > 0) {
                                ctrl.apply_split_view_ratio(patchbayView.width / width);
                            }
                        }
                        handle: Rectangle {
                            implicitWidth: 4
                            implicitHeight: 4
                            color: Controls.SplitHandle.pressed || Controls.SplitHandle.hovered
                                ? Kirigami.Theme.highlightColor
                                : Qt.alpha(Kirigami.Theme.textColor, 0.10)
                            Behavior on color { ColorAnimation { duration: 120 } }
                        }
                        PatchbayView {
                            id: patchbayView
                            showOverview: !ctrl.split_view && layoutPrefs.minimap
                            visible: mainWindow.patchbayVisible
                            Controls.SplitView.preferredWidth: ctrl.split_view
                                ? Math.round(dualSplit.width * ctrl.split_view_ratio)
                                : dualSplit.width
                            Controls.SplitView.minimumWidth: 290
                            Controls.SplitView.fillWidth: !ctrl.split_view
                            controller: ctrl
                            onOpenAddPluginAt: function(sx, sy) { addPluginDlg.openForAddAt(sx, sy); }
                            onOpenPluginEdit: function(pid) { pluginEditWin.openForPlugin(pid); }
                            onOpenRenamePlugin: function(pid, name) { dialogs.openRename(pid, name); }
                            onOpenReplacePlugin: function(pid) { addPluginDlg.openForReplace(pid); }
                        }
                        RackView {
                            id: rackView
                            addShortcut: layoutPrefs.keys[0]
                            Component.onCompleted: compactRows = layoutPrefs.compact
                            onCompactRowsChanged: layoutPrefs.compact = compactRows
                            visible: mainWindow.rackVisible
                            splitMode: ctrl.split_view
                            patchbayView: patchbayView
                            Controls.SplitView.fillWidth: true
                            Controls.SplitView.minimumWidth: 260
                            controller: ctrl
                            onOpenAddPlugin: addPluginDlg.openForAdd()
                            onOpenProject: openAction.trigger()
                            onOpenRecentProject: function(path) { mainWindow.openRecentProject(path); }
                            onOpenPluginEdit: function(pid) { pluginEditWin.openForPlugin(pid); }
                            onOpenRenamePlugin: function(pid, name) { dialogs.openRename(pid, name); }
                            onOpenReplacePlugin: function(pid) { addPluginDlg.openForReplace(pid); }
                            onPluginSelected: function(pid) {
                                if (ctrl.split_view && !mainWindow.syncGuard) {
                                    mainWindow.syncGuard = true;
                                    ctrl.sync_rack_to_patchbay(pid);
                                    patchbayView.focusSelected();
                                    mainWindow.syncGuard = false;
                                }
                            }
                        }
                    }
                }
            }
            LogsTab {
                visible: layoutPrefs.logs
                Controls.SplitView.preferredHeight: 160
                Controls.SplitView.minimumHeight: 80
                controller: ctrl
                onDismiss: layoutPrefs.logs = false
            }
        }

        DropArea {
            id: fileDropArea
            anchors.fill: parent
            z: 100
            onEntered: function(drag) {
                if (drag.hasUrls) {
                    drag.acceptProposedAction();
                } else {
                    drag.accepted = false;
                }
            }
            onDropped: function(drop) {
                if (drop.hasUrls) {
                    drop.acceptProposedAction();
                    mainWindow.loadFiles(Array.from(drop.urls, url => url.toString()));
                }
            }
        }

        Rectangle {
            anchors.fill: parent
            z: 101
            visible: fileDropArea.containsDrag
            color: Qt.alpha(Kirigami.Theme.highlightColor, 0.10)
            border.width: 2
            border.color: Kirigami.Theme.highlightColor
        }
    }

    // Native KDE Status Bar
    footer: Controls.ToolBar {
        RowLayout {
            anchors.fill: parent
            spacing: mainWindow.width < 900 ? 4 : 8

            Rectangle {
                width: 9; height: 9; radius: 4.5
                Layout.leftMargin: 6
                color: ctrl.engine_running ? Kirigami.Theme.positiveTextColor : Kirigami.Theme.disabledTextColor
            }
            Controls.Label {
                text: ctrl.engine_running ? qsTr("%1 running").arg(ctrl.driver_name) : qsTr("Audio stopped")
            }

            Controls.ToolSeparator {}

            Controls.Label {
                visible: mainWindow.width >= 920
                text: ctrl.plugin_count === 1 ? qsTr("1 plugin") : qsTr("%1 plugins").arg(ctrl.plugin_count)
            }

            Item { Layout.fillWidth: true }

            // Buffer size
            Controls.Label { text: qsTr("Buffer"); opacity: 0.75 }
            Controls.ComboBox {
                id: bufCombo
                property var sizesList: {
                    try { return JSON.parse(ctrl.buffer_sizes_json); } catch (e) { return []; }
                }
                visible: ctrl.engine_running && ctrl.variable_buffer_size && sizesList.length > 0
                implicitWidth: 82
                model: sizesList
                currentIndex: Math.max(0, sizesList.indexOf(ctrl.buffer_size))
                onActivated: function(i) { ctrl.apply_buffer_size(sizesList[i]); }
            }
            Controls.Label {
                visible: !bufCombo.visible
                text: ctrl.engine_running ? String(ctrl.buffer_size) : "—"
            }

            Controls.ToolSeparator {}

            // Sample rate
            Controls.Label { visible: mainWindow.width >= 860; text: qsTr("Sample rate"); opacity: 0.75 }
            Controls.ComboBox {
                id: srCombo
                property var ratesList: {
                    try { return JSON.parse(ctrl.sample_rates_json); } catch (e) { return []; }
                }
                visible: ctrl.engine_running && ctrl.variable_sample_rate && ratesList.length > 0
                implicitWidth: 100
                model: ratesList.map(function(r) { return r + " Hz"; })
                currentIndex: Math.max(0, ratesList.indexOf(ctrl.sample_rate))
                onActivated: function(i) { ctrl.apply_sample_rate(ratesList[i]); }
            }
            Controls.Label {
                visible: !srCombo.visible
                text: ctrl.engine_running ? (ctrl.sample_rate + " Hz") : "— Hz"
            }

            Controls.ToolSeparator {}

            // Clickable Xruns counter
            Controls.ToolButton {
                enabled: ctrl.engine_running
                text: ctrl.xruns === 1 ? qsTr("1 xrun") : qsTr("%1 xruns").arg(ctrl.xruns)
                onClicked: ctrl.clear_xruns()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Click to clear xruns")
            }

            Controls.ToolSeparator {}

            // DSP % Load Bar
            Controls.Label {
                text: qsTr("DSP")
                opacity: 0.75
            }
            Controls.ProgressBar {
                Layout.preferredWidth: mainWindow.width < 860 ? 48 : 84
                Layout.alignment: Qt.AlignVCenter
                from: 0; to: 100
                value: ctrl.dsp_load
            }
            Controls.Label {
                Layout.minimumWidth: implicitWidth
                Layout.rightMargin: 6
                horizontalAlignment: Text.AlignRight
                text: Math.round(ctrl.dsp_load) + "%"
            }
        }
    }

    // Secondary Windows & Dialogs
    PluginEditWindow { id: pluginEditWin; controller: ctrl; onClosing: if (mainWindow.rackVisible) rackView.forceActiveFocus() }
    AddPluginDialog { id: addPluginDlg; controller: ctrl }
    SettingsDialog { id: settingsDlg; controller: ctrl }
    RuntimeDriverDialog { id: runtimeDriverDlg; controller: ctrl }
    Dialogs {
        id: dialogs
        controller: ctrl
    }
}
