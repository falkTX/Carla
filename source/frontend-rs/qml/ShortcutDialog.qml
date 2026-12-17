// SPDX-License-Identifier: GPL-2.0-or-later
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kquickcontrols as KDE
import org.kde.kirigami as Kirigami

Controls.Dialog {
    id: dialog
    parent: Controls.Overlay.overlay
    anchors.centerIn: parent
    title: qsTr("Configure Keyboard Shortcuts")
    modal: true
    standardButtons: Controls.Dialog.Ok | Controls.Dialog.Cancel | Controls.Dialog.RestoreDefaults
    property var prefs
    property var defaults
    property var actions: []
    property var draft: []
    function configure(settings, initial, items) {
        prefs = settings;
        defaults = initial;
        actions = items;
        resetKeys(settings.keys);
        open();
    }
    function resetKeys(keys) {
        draft = keys.slice();
        for (let i = 0; i < editors.count; ++i) editors.itemAt(i).keySequence = draft[i];
    }
    readonly property bool conflict: draft.some((key, i) => key && (draft.indexOf(key) !== i ||
        ["Ctrl+F", "Ctrl+L", "Ctrl+G", "Ctrl+R", "F5", "Ctrl+1", "Ctrl++", "Ctrl+-", "Ctrl+=", "Ctrl+Shift+,", "Ctrl+Y", "Ctrl+\\", "Ctrl+A", "Ctrl+N", "Ctrl+O", "Ctrl+S", "Ctrl+Shift+S", "Ctrl+Q", "Ctrl+Z", "Ctrl+Shift+Z"].includes(key)))
    onConflictChanged: standardButton(Controls.Dialog.Ok).enabled = !conflict
    onAccepted: prefs.keys = draft.slice()
    onReset: resetKeys(defaults)
    contentItem: Kirigami.FormLayout {
        Repeater {
            id: editors
            model: dialog.actions
            KDE.KeySequenceItem {
                required property int index
                required property var modelData
                Kirigami.FormData.label: modelData.text
                onKeySequenceModified: {
                    const keys = dialog.draft.slice();
                    keys[index] = keySequence.toString();
                    dialog.draft = keys;
                }
            }
        }
        Controls.Label {
            visible: dialog.conflict
            color: Kirigami.Theme.negativeTextColor
            text: qsTr("That shortcut is already in use.")
        }
    }
}
