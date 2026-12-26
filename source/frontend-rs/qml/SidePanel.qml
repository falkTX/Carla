// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Controls.Pane {
    id: root
    required property var controller
    property var history: []
    function findFile() { filter.forceActiveFocus(); filter.selectAll(); }
    function editLocation() { location.forceActiveFocus(); location.selectAll(); }
    function remember() {
        history = history.concat(filesData.current_dir).slice(-50);
        filter.clear();
    }
    function activate(entry) {
        if (entry.is_dir) { remember(); controller.files_navigate(entry.path); }
        else if (controller.engine_running) loadFile(entry.path);
    }
    signal loadFile(string path)
    property var filesData: ({ folders: ["Home"], selected_folder_idx: 0, current_dir: "", can_go_up: false, entries: [] })

    function refreshFiles() {
        try {
            filesData = JSON.parse(controller.files_json);
            location.text = filesData.current_dir;
        } catch (e) {}
    }

    Component.onCompleted: refreshFiles()
    Connections {
        target: root.controller
        function onFiles_jsonChanged() { root.refreshFiles(); }
    }

    padding: 6

    ColumnLayout {
        anchors.fill: parent
        spacing: 6

        // 1. Files Browser
        Kirigami.Heading {
            text: qsTr("Files")
            level: 4
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 4
            Controls.ComboBox {
                id: folderCombo
                Layout.minimumWidth: 50
                Layout.fillWidth: true
                model: root.filesData.folders || ["Home"]
                currentIndex: root.filesData.selected_folder_idx || 0
                onActivated: function(idx) {
                    root.remember();
                    root.controller.files_select_folder_index(idx);
                }
            }
            Controls.ToolButton {
                icon.name: "list-add"
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Add folder")
                onClicked: root.controller.files_add_folder()
            }
            Controls.ToolButton {
                icon.name: "list-remove"
                enabled: folderCombo.currentIndex > 0
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Remove folder")
                onClicked: root.controller.files_remove_folder(folderCombo.currentIndex)
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 4
            Controls.ToolButton {
                icon.name: "go-previous"
                Accessible.name: qsTr("Back")
                enabled: root.history.length > 0
                onClicked: {
                    const path = root.history[root.history.length - 1];
                    root.history = root.history.slice(0, -1);
                    filter.clear();
                    root.controller.files_navigate(path);
                }
            }
            Controls.ToolButton {
                icon.name: "go-up"
                enabled: !!root.filesData.can_go_up
                Accessible.name: Controls.ToolTip.text
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Parent folder")
                onClicked: { root.remember(); root.controller.files_go_up(); }
            }
            Controls.TextField {
                id: location
                Layout.fillWidth: true
                Layout.minimumWidth: 40
                Accessible.name: qsTr("Location")
                onAccepted: {
                    if (!text.length) return;
                    root.remember();
                    root.controller.files_navigate(text.startsWith("/") ? text : root.filesData.current_dir + "/" + text);
                }
                Keys.onEscapePressed: { text = root.filesData.current_dir; filesList.forceActiveFocus(); }
            }
        }
        Kirigami.SearchField {
            id: filter
            focusSequence: ""
            Component.onCompleted: if ("focusSequences" in filter) filter.focusSequences = []
            Layout.fillWidth: true
            Layout.minimumWidth: 40
            placeholderText: qsTr("Filter files…")
            Keys.onDownPressed: filesList.forceActiveFocus()
        }
        Controls.Label {
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            color: Kirigami.Theme.negativeTextColor
            text: root.filesData.error || ""
            visible: text.length > 0
        }

        Controls.Frame {
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: 120
            padding: 0

            Controls.ScrollView {
                anchors.fill: parent
                clip: true

                ListView {
                    id: filesList
                    model: {
                        var entries = root.filesData.entries || [];
                        var q = filter.text.toLowerCase();
                        return q.length === 0 ? entries : entries.filter(e => e.name.toLowerCase().includes(q));
                    }
                    activeFocusOnTab: true
                    Keys.onReturnPressed: if (currentItem) root.activate(currentItem.modelData)
                    Keys.onEnterPressed: if (currentItem) root.activate(currentItem.modelData)
                    delegate: Controls.ItemDelegate {
                        required property var modelData
                        required property int index
                        width: ListView.view.width
                        text: modelData.name
                        highlighted: ListView.isCurrentItem
                        icon.name: modelData.is_dir ? "folder" : /\.carx[ps]$/i.test(text) ? "application-x-project"
                            : /\.midi?$/i.test(text) ? "audio-midi" : "audio-x-generic"
                        onClicked: { filesList.currentIndex = index; filesList.forceActiveFocus(); }
                        onDoubleClicked: root.activate(modelData)
                        TapHandler {
                            acceptedButtons: Qt.RightButton
                            onTapped: { filesList.currentIndex = parent.index; fileMenu.popup(); }
                        }
                    }
                }
            }
        }
    }
    Controls.Menu {
        id: fileMenu
        Controls.MenuItem {
            text: qsTr("Open Containing Folder")
            onTriggered: Qt.openUrlExternally("file://" + root.filesData.current_dir.split("/").map(encodeURIComponent).join("/"))
        }
        Controls.MenuItem {
            text: qsTr("Copy Path")
            onTriggered: { copyField.text = filesList.currentItem.modelData.path; copyField.selectAll(); copyField.copy(); }
        }
    }
    TextEdit { id: copyField; visible: false }
}
