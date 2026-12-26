// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Controls.ApplicationWindow {
    id: win
    required property var controller
    property int pluginId: -1
    property int loadedPluginId: -1
    property var editData: ({})
    property string paramFilter: ""
    property var scalePointsMap: ({})
    property int scalePointsRevision: 0
    property var optionsList: []
    property var programsList: []
    property var midiProgramsList: []
    property string _lastOptionsJson: ""
    property string _lastProgramsJson: ""
    property string _lastMidiProgramsJson: ""

    readonly property int valueColumnWidth: Math.min(180, Math.max(100, Math.floor(win.width * 0.25)))

    ListModel {
        id: paramModel
    }

    onParamFilterChanged: syncParamModel(false)

    readonly property var midiCcItems: [
        { cc: -1, label: "None" },
        { cc: 132, label: "MIDI Learn…" },
        { cc: 131, label: "Pitchbend" },
        { cc: 130, label: "CV" },
        { cc: 1, label: "01 [0x01] Modulation" },
        { cc: 2, label: "02 [0x02] Breath" },
        { cc: 4, label: "04 [0x04] Foot" },
        { cc: 5, label: "05 [0x05] Portamento" },
        { cc: 7, label: "07 [0x07] Volume" },
        { cc: 8, label: "08 [0x08] Balance" },
        { cc: 10, label: "10 [0x0A] Pan" },
        { cc: 11, label: "11 [0x0B] Expression" },
        { cc: 70, label: "70 [0x46] Variation" },
        { cc: 71, label: "71 [0x47] Timbre" },
        { cc: 72, label: "72 [0x48] Release" },
        { cc: 73, label: "73 [0x49] Attack" },
        { cc: 74, label: "74 [0x4A] Brightness" },
        { cc: 91, label: "91 [0x5B] Reverb" },
        { cc: 93, label: "93 [0x5D] Chorus" }
    ]

    title: (editData.name ? editData.name + " — " : "") + qsTr("Parameters")
    width: 740
    height: 560
    minimumWidth: 540
    minimumHeight: 400

    property double token: 0
    Shortcut { sequences: [StandardKey.Close]; onActivated: win.close() }
    Shortcut { sequence: "Ctrl+F"; enabled: win.active; onActivated: { editTabs.currentIndex = 0; filterField.forceActiveFocus(); filterField.selectAll(); } }
    function openForPlugin(pid) {
        token = controller.plugin_token(pid);
        ccDialog.close();
        var changed = (pluginId !== pid);
        pluginId = pid;
        if (changed) {
            paramFilter = "";
        }
        refreshData();
        show();
        raise();
        requestActivate();
    }

    function scalePointsEqual(a, b) {
        var al = a ? a.length : 0;
        var bl = b ? b.length : 0;
        if (al !== bl) return false;
        for (var i = 0; i < al; i++) {
            if (a[i].value !== b[i].value || a[i].label !== b[i].label) return false;
        }
        return true;
    }

    property var activeNotesList: []

    function updateActiveNotes(notes) {
        var next = notes || [];
        if (next.length === activeNotesList.length) {
            var same = true;
            for (var i = 0; i < next.length; i++) {
                if (next[i] !== activeNotesList[i]) { same = false; break; }
            }
            if (same) return;
        }
        activeNotesList = next;
    }

    function refreshValues() {
        if (token) {
            pluginId = controller.resolve_plugin(token);
            if (pluginId < 0) { ccDialog.close(); close(); return; }
        }
        if (pluginId < 0 || loadedPluginId !== pluginId) {
            refreshData();
            return;
        }
        try {
            var parsed = JSON.parse(controller.get_plugin_edit_values_json(pluginId));
            if (parsed.plugin_id === undefined) {
                refreshData();
                return;
            }
            updateActiveNotes(parsed.active_notes);
            var ed = editData;
            var scalarChanged =
                ed.active !== parsed.active
                || ed.drywet !== parsed.drywet
                || ed.volume !== parsed.volume
                || ed.balance_left !== parsed.balance_left
                || ed.balance_right !== parsed.balance_right
                || ed.panning !== parsed.panning
                || ed.ctrl_channel !== parsed.ctrl_channel
                || ed.latency !== parsed.latency
                || ed.current_program !== parsed.current_program
                || ed.current_midi_program !== parsed.current_midi_program;
            if (scalarChanged) {
                var merged = Object.assign({}, ed, {
                    active: parsed.active,
                    drywet: parsed.drywet,
                    volume: parsed.volume,
                    balance_left: parsed.balance_left,
                    balance_right: parsed.balance_right,
                    panning: parsed.panning,
                    ctrl_channel: parsed.ctrl_channel,
                    latency: parsed.latency,
                    current_program: parsed.current_program,
                    current_midi_program: parsed.current_midi_program
                });
                editData = merged;
            }
            var pvals = parsed.params || [];
            var byIdx = {};
            for (var k = 0; k < pvals.length; k++) {
                byIdx[pvals[k].index] = pvals[k];
            }
            var rawParams = ed.params || [];
            for (var r = 0; r < rawParams.length; r++) {
                var pv = byIdx[rawParams[r].index];
                if (pv) {
                    rawParams[r].value = pv.value;
                    rawParams[r].custom_text = pv.custom_text || "";
                }
            }
            for (var j = 0; j < paramModel.count; j++) {
                var row = paramModel.get(j);
                var upd = byIdx[row.paramIndex];
                if (!upd) continue;
                var vl = Number(upd.value);
                var ct = upd.custom_text || "";
                if (row.value !== vl) paramModel.setProperty(j, "value", vl);
                if (row.custom_text !== ct) paramModel.setProperty(j, "custom_text", ct);
            }
        } catch (e) {}
    }

    function refreshData() {
        if (token) {
            pluginId = controller.resolve_plugin(token);
            if (pluginId < 0) { ccDialog.close(); close(); return; }
        }
        if (pluginId < 0) return;
        try {
            var parsed = JSON.parse(controller.get_plugin_edit_json(pluginId));
            if (!parsed.name) {
                close();
                return;
            }
            var pluginChanged = (loadedPluginId !== pluginId);
            loadedPluginId = pluginId;
            editData = parsed;
            updateActiveNotes(parsed.active_notes);

            var opts = parsed.options || [];
            var optsJson = JSON.stringify(opts);
            if (pluginChanged || optsJson !== _lastOptionsJson) {
                _lastOptionsJson = optsJson;
                optionsList = opts;
            }

            var progs = parsed.programs || [];
            var progsJson = JSON.stringify(progs);
            if (pluginChanged || progsJson !== _lastProgramsJson) {
                _lastProgramsJson = progsJson;
                programsList = progs;
            }

            var mprogs = parsed.midi_programs || [];
            var mprogsJson = JSON.stringify(mprogs);
            if (pluginChanged || mprogsJson !== _lastMidiProgramsJson) {
                _lastMidiProgramsJson = mprogsJson;
                midiProgramsList = mprogs;
            }

            syncParamModel(pluginChanged);
        } catch (e) {}
    }

    function filteredParams() {
        var list = editData.params || [];
        var q = paramFilter.trim().toLowerCase();
        if (!q) return list;
        return list.filter(function(p) {
            return p.name.toLowerCase().indexOf(q) >= 0 || p.group_name.toLowerCase().indexOf(q) >= 0;
        });
    }

    function syncParamModel(forceRebuild) {
        var filtered = filteredParams();
        var sameStructure = !forceRebuild && (filtered.length === paramModel.count);
        if (sameStructure) {
            for (var i = 0; i < filtered.length; i++) {
                var row = paramModel.get(i);
                var p = filtered[i];
                var hasSp = !!(p.scale_points && p.scale_points.length > 0);
                if (row.paramIndex !== p.index
                        || row.group_name !== (p.group_name || "Parameters")
                        || row.is_boolean !== !!p.is_boolean
                        || row.has_scale_points !== hasSp
                        || (hasSp && !scalePointsEqual(scalePointsMap[p.index], p.scale_points))) {
                    sameStructure = false;
                    break;
                }
            }
        }

        if (sameStructure) {
            for (var j = 0; j < filtered.length; j++) {
                var r = paramModel.get(j);
                var item = filtered[j];
                var nm = item.name || "";
                var un = item.unit || "";
                var cm = item.comment || "";
                var isOut = !!item.is_output;
                var isRo = !!item.is_read_only;
                var isInt = !!item.is_integer;
                var isLog = !!item.is_logarithmic;
                var isAuto = !!item.is_automatable;
                var mn = Number(item.min);
                var mx = Number(item.max);
                var df = Number(item.def);
                var vl = Number(item.value);
                var ct = item.custom_text || "";
                var mch = item.midi_channel || 0;
                var mci = item.mapped_control_index !== undefined ? item.mapped_control_index : -1;
                var mmn = item.mapped_minimum !== undefined ? Number(item.mapped_minimum) : mn;
                var mmx = item.mapped_maximum !== undefined ? Number(item.mapped_maximum) : mx;

                // Update range before value so Slider never clamps against stale bounds
                if (r.min !== mn) paramModel.setProperty(j, "min", mn);
                if (r.max !== mx) paramModel.setProperty(j, "max", mx);
                if (r.value !== vl) paramModel.setProperty(j, "value", vl);
                if (r.def !== df) paramModel.setProperty(j, "def", df);
                if (r.custom_text !== ct) paramModel.setProperty(j, "custom_text", ct);
                if (r.name !== nm) paramModel.setProperty(j, "name", nm);
                if (r.unit !== un) paramModel.setProperty(j, "unit", un);
                if (r.comment !== cm) paramModel.setProperty(j, "comment", cm);
                if (r.is_output !== isOut) paramModel.setProperty(j, "is_output", isOut);
                if (r.is_read_only !== isRo) paramModel.setProperty(j, "is_read_only", isRo);
                if (r.is_integer !== isInt) paramModel.setProperty(j, "is_integer", isInt);
                if (r.is_logarithmic !== isLog) paramModel.setProperty(j, "is_logarithmic", isLog);
                if (r.is_automatable !== isAuto) paramModel.setProperty(j, "is_automatable", isAuto);
                if (r.midi_channel !== mch) paramModel.setProperty(j, "midi_channel", mch);
                if (r.mapped_control_index !== mci) paramModel.setProperty(j, "mapped_control_index", mci);
                if (r.mapped_minimum !== mmn) paramModel.setProperty(j, "mapped_minimum", mmn);
                if (r.mapped_maximum !== mmx) paramModel.setProperty(j, "mapped_maximum", mmx);
            }
            return;
        }

        var nextSpMap = {};
        for (var k = 0; k < filtered.length; k++) {
            var spItem = filtered[k];
            if (spItem.scale_points && spItem.scale_points.length > 0) {
                nextSpMap[spItem.index] = spItem.scale_points;
            }
        }
        scalePointsMap = nextSpMap;
        scalePointsRevision = scalePointsRevision + 1;

        paramModel.clear();
        for (var m = 0; m < filtered.length; m++) {
            var fp = filtered[m];
            var fmn = Number(fp.min);
            var fmx = Number(fp.max);
            paramModel.append({
                paramIndex: fp.index,
                name: fp.name || "",
                unit: fp.unit || "",
                comment: fp.comment || "",
                group_name: fp.group_name || "Parameters",
                is_output: !!fp.is_output,
                is_read_only: !!fp.is_read_only,
                is_boolean: !!fp.is_boolean,
                is_integer: !!fp.is_integer,
                is_logarithmic: !!fp.is_logarithmic,
                is_automatable: !!fp.is_automatable,
                has_scale_points: !!(fp.scale_points && fp.scale_points.length > 0),
                value: Number(fp.value),
                def: Number(fp.def),
                min: fmn,
                max: fmx,
                custom_text: fp.custom_text || "",
                midi_channel: fp.midi_channel || 0,
                mapped_control_index: fp.mapped_control_index !== undefined ? fp.mapped_control_index : -1,
                mapped_minimum: fp.mapped_minimum !== undefined ? Number(fp.mapped_minimum) : fmn,
                mapped_maximum: fp.mapped_maximum !== undefined ? Number(fp.mapped_maximum) : fmx
            });
        }
    }

    Connections {
        target: win.controller
        function onPlugin_edit_revisionChanged() {
            if (!win.visible) return;
            var edited = win.controller.last_edited_plugin_id;
            if (edited >= 0 && edited !== win.pluginId) return;
            win.refreshData();
        }
        function onRack_jsonChanged() {
            if (win.visible) win.refreshData();
        }
    }

    // Periodic refresh for live output parameters while visible (dynamic values only)
    Timer {
        interval: 250
        running: win.visible && win.controller.engine_running
        repeat: true
        onTriggered: win.refreshValues()
    }

    header: Controls.ToolBar {
        ColumnLayout {
            width: parent.width
            spacing: 0
            Controls.TabBar {
                Layout.fillWidth: true
                id: editTabs
                Controls.TabButton { text: qsTr("Parameters") }
                Controls.TabButton { text: qsTr("Info && Options") }
                Controls.TabButton {
                    text: qsTr("Programs")
                    enabled: win.programsList.length > 0 || win.midiProgramsList.length > 0
                }
                Controls.TabButton { text: qsTr("Keyboard") }
            }
            RowLayout {
                Layout.fillWidth: true
                Item { Layout.fillWidth: true }
            Controls.ToolButton {
                text: qsTr("Reset")
                icon.name: "edit-undo"
                display: win.width < 700 ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Reset all parameters")
                onClicked: win.controller.reset_parameters(win.pluginId)
            }
            Controls.ToolButton {
                text: qsTr("Randomize")
                icon.name: "media-playlist-shuffle"
                display: win.width < 700 ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Randomize parameters")
                onClicked: win.controller.randomize_parameters(win.pluginId)
            }
            Controls.ToolButton {
                text: qsTr("Load…")
                icon.name: "document-open"
                display: win.width < 700 ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Load plugin state…")
                onClicked: win.controller.load_plugin_state(win.pluginId)
            }
            Controls.ToolButton {
                text: qsTr("Save…")
                icon.name: "document-save"
                display: win.width < 700 ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Save plugin state…")
                onClicked: win.controller.save_plugin_state(win.pluginId)
            }
            }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 8
        spacing: 6

        // Internal Controls Bar (Active, Dry/Wet, Volume, Balance/Pan)
        Flow {
            Layout.fillWidth: true
            spacing: 12

            Controls.CheckBox {
                id: activeCheck
                text: qsTr("Active")
                onToggled: win.controller.set_plugin_active(win.pluginId, checked)
                Binding {
                    target: activeCheck
                    property: "checked"
                    value: !!win.editData.active
                    restoreMode: Binding.RestoreNone
                }
            }

            RowLayout {
                visible: !!win.editData.can_drywet
                spacing: 4
                Controls.Label { text: qsTr("Dry/Wet:") }
                AudioSlider {
                    id: dryWetSlider
                    defaultValue: 1
                    Accessible.name: "dryWet"
                    implicitWidth: 100
                    from: 0.0; to: 1.0
                    onMoved: win.controller.set_internal_param(win.pluginId, -3, value)
                    Binding {
                        target: dryWetSlider
                        property: "value"
                        value: win.editData.drywet !== undefined ? win.editData.drywet : 1.0
                        when: !dryWetSlider.pressed
                        restoreMode: Binding.RestoreNone
                    }
                }
                Controls.Label {
                    Layout.preferredWidth: 40
                    horizontalAlignment: Text.AlignRight
                    text: Math.round(dryWetSlider.value * 100) + "%"
                }
            }

            RowLayout {
                visible: !!win.editData.can_volume
                spacing: 4
                Controls.Label { text: qsTr("Volume:") }
                AudioSlider {
                    id: volumeSlider
                    defaultValue: 1
                    Accessible.name: "volume"
                    implicitWidth: 100
                    from: 0.0; to: 1.27
                    onMoved: win.controller.set_internal_param(win.pluginId, -4, value)
                    Binding {
                        target: volumeSlider
                        property: "value"
                        value: win.editData.volume !== undefined ? win.editData.volume : 1.0
                        when: !volumeSlider.pressed
                        restoreMode: Binding.RestoreNone
                    }
                }
                Controls.Label {
                    Layout.preferredWidth: 40
                    horizontalAlignment: Text.AlignRight
                    text: Math.round(volumeSlider.value * 100) + "%"
                }
            }

            RowLayout {
                visible: !!win.editData.can_balance
                spacing: 4
                Controls.Label { text: qsTr("Bal L:") }
                AudioSlider {
                    id: balLeftSlider
                    defaultValue: -1
                    Accessible.name: "balLeft"
                    implicitWidth: 80
                    from: -1.0; to: 1.0
                    onMoved: win.controller.set_internal_param(win.pluginId, -5, value)
                    Binding {
                        target: balLeftSlider
                        property: "value"
                        value: win.editData.balance_left !== undefined ? win.editData.balance_left : -1.0
                        when: !balLeftSlider.pressed
                        restoreMode: Binding.RestoreNone
                    }
                }
                Controls.Label { text: qsTr("R:") }
                AudioSlider {
                    id: balRightSlider
                    defaultValue: 1
                    Accessible.name: "balRight"
                    implicitWidth: 80
                    from: -1.0; to: 1.0
                    onMoved: win.controller.set_internal_param(win.pluginId, -6, value)
                    Binding {
                        target: balRightSlider
                        property: "value"
                        value: win.editData.balance_right !== undefined ? win.editData.balance_right : 1.0
                        when: !balRightSlider.pressed
                        restoreMode: Binding.RestoreNone
                    }
                }
            }

            RowLayout {
                visible: !win.editData.can_balance && !!win.editData.can_panning
                spacing: 4
                Controls.Label { text: qsTr("Pan:") }
                AudioSlider {
                    id: panSlider
                    defaultValue: 0
                    Accessible.name: "pan"
                    implicitWidth: 100
                    from: -1.0; to: 1.0
                    onMoved: win.controller.set_internal_param(win.pluginId, -7, value)
                    Binding {
                        target: panSlider
                        property: "value"
                        value: win.editData.panning !== undefined ? win.editData.panning : 0.0
                        when: !panSlider.pressed
                        restoreMode: Binding.RestoreNone
                    }
                }
            }
        }

        Kirigami.Separator { Layout.fillWidth: true }

        StackLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            currentIndex: editTabs.currentIndex

            // Tab 0: Parameters
            ColumnLayout {
                spacing: 6
                RowLayout {
                    Layout.fillWidth: true
                    Kirigami.SearchField {
                        id: filterField
                        focusSequence: ""
                        Component.onCompleted: if ("focusSequences" in filterField) filterField.focusSequences = []
                        Layout.fillWidth: true
                        placeholderText: qsTr("Filter parameters…")
                        text: win.paramFilter
                        onTextChanged: win.paramFilter = text
                    }
                }

                Controls.ScrollView {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true

                    ListView {
                        model: paramModel
                        spacing: 4
                        boundsBehavior: Flickable.StopAtBounds
                        section.property: "group_name"
                        section.delegate: Controls.Label {
                            required property string section
                            text: section
                            font.bold: true
                            topPadding: 6
                            bottomPadding: 2
                            opacity: 0.8
                        }

                        delegate: RowLayout {
                            id: pRow
                            required property int paramIndex
                            required property string name
                            required property string unit
                            required property string comment
                            required property string group_name
                            required property bool is_output
                            required property bool is_read_only
                            required property bool is_boolean
                            required property bool is_integer
                            required property bool is_logarithmic
                            required property bool is_automatable
                            required property bool has_scale_points
                            required property real value
                            required property real def
                            required property real min
                            required property real max
                            required property string custom_text
                            required property int midi_channel
                            required property int mapped_control_index
                            required property real mapped_minimum
                            required property real mapped_maximum

                            width: ListView.view ? ListView.view.width - 12 : 0
                            spacing: 6

                            Controls.Label {
                                id: pNameLbl
                                Layout.preferredWidth: 165
                                Layout.minimumWidth: 120
                                elide: Text.ElideRight
                                text: pRow.unit ? (pRow.name + " (" + pRow.unit + ")") : pRow.name
                                opacity: pRow.is_output ? 0.75 : 1.0
                                Controls.ToolTip.visible: (pRow.comment.length > 0 || pNameLbl.truncated) && pLblHover.containsMouse
                                Controls.ToolTip.text: pRow.comment.length > 0
                                    ? (pNameLbl.truncated ? (pNameLbl.text + "\n" + pRow.comment) : pRow.comment)
                                    : pNameLbl.text
                                MouseArea { id: pLblHover; anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.NoButton }
                            }

                            // Boolean control (left-aligned with an expanding spacer so columns stay aligned)
                            Controls.CheckBox {
                                id: paramCheck
                                visible: pRow.is_boolean
                                enabled: !pRow.is_read_only
                                onToggled: win.controller.set_param_value(win.pluginId, pRow.paramIndex, checked ? pRow.max : pRow.min)
                                Binding {
                                    target: paramCheck
                                    property: "checked"
                                    value: pRow.value >= 0.5 * (pRow.min + pRow.max)
                                    restoreMode: Binding.RestoreNone
                                }
                            }
                            Item {
                                visible: pRow.is_boolean
                                Layout.fillWidth: true
                            }

                            // Scale points ComboBox
                            Controls.ComboBox {
                                id: paramCombo
                                visible: !pRow.is_boolean && !pRow.is_read_only && pRow.has_scale_points
                                Layout.fillWidth: true
                                Layout.minimumWidth: 120
                                readonly property var scalePoints: {
                                    var _rev = win.scalePointsRevision;
                                    return win.scalePointsMap[pRow.paramIndex] || [];
                                }
                                model: scalePoints
                                textRole: "label"
                                onActivated: function(idx) {
                                    var sp = scalePoints[idx];
                                    if (sp) win.controller.set_param_value(win.pluginId, pRow.paramIndex, sp.value);
                                }
                                Binding {
                                    target: paramCombo
                                    property: "currentIndex"
                                    when: !paramCombo.popup.visible
                                    restoreMode: Binding.RestoreNone
                                    value: {
                                        var sps = paramCombo.scalePoints;
                                        var best = 0, bestD = 1e9;
                                        for (var i = 0; i < sps.length; i++) {
                                            var d = Math.abs(sps[i].value - pRow.value);
                                            if (d < bestD) { bestD = d; best = i; }
                                        }
                                        return best;
                                    }
                                }
                            }

                            // Continuous / Integer slider
                            AudioSlider {
                                id: paramSlider
                                defaultValue: pRow.def
                                Keys.onReturnPressed: numberEdit.begin()
                                Accessible.name: pRow.name
                                visible: !pRow.is_boolean && (pRow.is_read_only || !pRow.has_scale_points)
                                Layout.fillWidth: true
                                Layout.minimumWidth: 120
                                enabled: !pRow.is_read_only
                                from: pRow.min
                                to: pRow.max
                                stepSize: pRow.is_integer ? 1.0 : 0.0
                                onMoved: win.controller.set_param_value(win.pluginId, pRow.paramIndex, value)
                                Binding {
                                    target: paramSlider
                                    property: "value"
                                    value: pRow.value
                                    when: !paramSlider.pressed
                                    restoreMode: Binding.RestoreNone
                                }
                            }

                            // Value readout
                            Controls.Label {
                                id: valLabel
                                Layout.preferredWidth: win.valueColumnWidth
                                Layout.minimumWidth: win.valueColumnWidth
                                Layout.maximumWidth: win.valueColumnWidth
                                horizontalAlignment: Text.AlignRight
                                elide: Text.ElideRight
                                clip: true
                                font.family: "monospace"
                                font.pointSize: Kirigami.Theme.smallFont.pointSize
                                text: {
                                    if (pRow.custom_text.length > 0) return pRow.custom_text;
                                    if (pRow.is_boolean) return pRow.value > 0.5 ? qsTr("On") : qsTr("Off");
                                    var v = (paramSlider.visible && paramSlider.pressed) ? paramSlider.value : pRow.value;
                                    return pRow.is_integer ? Math.round(v).toString() : v.toFixed(3);
                                }
                                Controls.ToolTip.visible: valLabel.truncated && valHover.containsMouse
                                Controls.ToolTip.text: valLabel.text
                                MouseArea {
                                    id: valHover
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    enabled: paramSlider.visible && paramSlider.enabled
                                    cursorShape: Qt.IBeamCursor
                                    onClicked: numberEdit.begin()
                                }
                                Controls.TextField {
                                    id: numberEdit
                                    anchors.fill: parent
                                    visible: false
                                    Accessible.name: pRow.name
                                    validator: DoubleValidator { bottom: pRow.min; top: pRow.max; locale: "C"; decimals: pRow.is_integer ? 0 : 10 }
                                    function begin() {
                                        text = String(pRow.value);
                                        visible = true;
                                        forceActiveFocus();
                                        selectAll();
                                    }
                                    onAccepted: { paramSlider.apply(Number(text)); visible = false; }
                                    onActiveFocusChanged: if (!activeFocus) visible = false
                                    Keys.onEscapePressed: { visible = false; paramSlider.forceActiveFocus(); }
                                }
                            }

                            // Reset default
                            Controls.ToolButton {
                                Layout.preferredWidth: 30
                                enabled: !pRow.is_read_only
                                opacity: enabled ? 1.0 : 0.0
                                icon.name: "edit-undo"
                                Accessible.name: qsTr("Reset %1").arg(pRow.name)
                                Controls.ToolTip.visible: enabled && hovered
                                Controls.ToolTip.text: qsTr("Reset to default")
                                onClicked: win.controller.set_param_value(win.pluginId, pRow.paramIndex, pRow.def)
                            }

                            // MIDI CC mapping button
                            Controls.ToolButton {
                                Layout.preferredWidth: 48
                                enabled: !pRow.is_read_only && pRow.is_automatable
                                opacity: enabled ? 1.0 : 0.0
                                text: {
                                    var cc = pRow.mapped_control_index;
                                    if (cc === -1) return "CC";
                                    if (cc === 130) return "CV";
                                    if (cc === 131) return "PB";
                                    if (cc === 132) return "Learn";
                                    return "CC" + cc;
                                }
                                onClicked: ccDialog.openForParam({
                                    index: pRow.paramIndex,
                                    mapped_control_index: pRow.mapped_control_index,
                                    midi_channel: pRow.midi_channel,
                                    mapped_minimum: pRow.mapped_minimum,
                                    mapped_maximum: pRow.mapped_maximum,
                                    min: pRow.min,
                                    max: pRow.max
                                })
                            }
                        }
                    }
                }
            }

            // Tab 1: Info & Options
            Controls.ScrollView {
                clip: true
                ColumnLayout {
                    width: parent.width - 12
                    spacing: 8

                    GridLayout {
                        columns: 2
                        columnSpacing: 12
                        rowSpacing: 4
                        Controls.Label { text: qsTr("Format:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.format || "" }
                        Controls.Label { text: qsTr("Name:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.name || "" }
                        Controls.Label { text: qsTr("Label:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.label || "" }
                        Controls.Label { text: qsTr("Maker:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.maker || "" }
                        Controls.Label { text: qsTr("Copyright:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.copyright || "" }
                        Controls.Label { text: qsTr("Unique ID:"); opacity: 0.75 }
                        Controls.Label { text: String(win.editData.unique_id || 0) }
                        Controls.Label { text: qsTr("Filename:"); opacity: 0.75 }
                        Controls.Label { text: win.editData.filename || ""; wrapMode: Text.WrapAnywhere; Layout.fillWidth: true }
                        Controls.Label { text: qsTr("Audio I/O:"); opacity: 0.75 }
                        Controls.Label { text: (win.editData.audio_ins || 0) + " in / " + (win.editData.audio_outs || 0) + " out" }
                        Controls.Label { text: qsTr("MIDI I/O:"); opacity: 0.75 }
                        Controls.Label { text: (win.editData.midi_ins || 0) + " in / " + (win.editData.midi_outs || 0) + " out" }
                        Controls.Label { text: qsTr("Latency:"); opacity: 0.75 }
                        Controls.Label { text: (win.editData.latency || 0) + " frames" }
                        Controls.Label { text: qsTr("Control Channel:"); opacity: 0.75 }
                        Controls.ComboBox {
                            id: ctrlChCombo
                            model: ["None","1","2","3","4","5","6","7","8","9","10","11","12","13","14","15","16"]
                            onActivated: function(idx) { win.controller.set_ctrl_channel(win.pluginId, idx - 1); }
                            Binding {
                                target: ctrlChCombo
                                property: "currentIndex"
                                value: win.editData.ctrl_channel !== undefined ? win.editData.ctrl_channel + 1 : 0
                                when: !ctrlChCombo.popup.visible
                                restoreMode: Binding.RestoreNone
                            }
                        }
                    }

                    Kirigami.Separator { Layout.fillWidth: true }
                    Kirigami.Heading { text: qsTr("Plugin Options"); level: 4 }

                    Repeater {
                        model: win.optionsList
                        delegate: Controls.CheckBox {
                            required property var modelData
                            text: modelData.label
                            checked: !!modelData.enabled
                            onToggled: win.controller.set_plugin_option(win.pluginId, modelData.bit, checked)
                        }
                    }

                    Controls.Button {
                        text: qsTr("Reload Info & Parameters")
                        icon.name: "view-refresh"
                        onClicked: win.controller.reload_plugin_all(win.pluginId)
                    }
                }
            }

            // Tab 2: Programs
            ColumnLayout {
                spacing: 10
                Controls.Label {
                    visible: win.programsList.length > 0
                    text: qsTr("Programs:")
                    font.bold: true
                }
                Controls.ComboBox {
                    id: programsCombo
                    visible: win.programsList.length > 0
                    Layout.fillWidth: true
                    model: win.programsList
                    onActivated: function(idx) { win.controller.set_program(win.pluginId, idx); }
                    Binding {
                        target: programsCombo
                        property: "currentIndex"
                        value: Math.max(0, win.editData.current_program || 0)
                        when: !programsCombo.popup.visible
                        restoreMode: Binding.RestoreNone
                    }
                }

                Controls.Label {
                    visible: win.midiProgramsList.length > 0
                    text: qsTr("MIDI Programs:")
                    font.bold: true
                }
                Controls.ComboBox {
                    id: midiProgramsCombo
                    visible: win.midiProgramsList.length > 0
                    Layout.fillWidth: true
                    model: win.midiProgramsList
                    onActivated: function(idx) { win.controller.set_midi_program(win.pluginId, idx); }
                    Binding {
                        target: midiProgramsCombo
                        property: "currentIndex"
                        value: Math.max(0, win.editData.current_midi_program || 0)
                        when: !midiProgramsCombo.popup.visible
                        restoreMode: Binding.RestoreNone
                    }
                }
                Item { Layout.fillHeight: true }
            }

            // Tab 3: Keyboard
            Item {
                PianoKeyboard {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    activeEnabled: !!win.editData.active
                    externalNotes: win.activeNotesList
                    onNoteOn: function(ch, n, v) { win.controller.send_midi_note(win.pluginId, ch, n, v); }
                    onNoteOff: function(ch, n) { win.controller.send_midi_note(win.pluginId, ch, n, 0); }
                }
            }
        }
    }

    // MIDI CC / CV Mapping Dialog
    Controls.Dialog {
        id: ccDialog
        property var targetParam: null
        title: qsTr("MIDI / CV Mapping")
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Close
        width: 360

        function openForParam(p) {
            targetParam = p;
            var curCc = p.mapped_control_index;
            var idx = 0;
            for (var i = 0; i < win.midiCcItems.length; i++) {
                if (win.midiCcItems[i].cc === curCc) { idx = i; break; }
            }
            ccCombo.currentIndex = idx;
            ccChSpin.value = (p.midi_channel || 0) + 1;
            ccMinField.text = String(p.mapped_minimum !== undefined ? p.mapped_minimum : p.min);
            ccMaxField.text = String(p.mapped_maximum !== undefined ? p.mapped_maximum : p.max);
            open();
        }

        GridLayout {
            anchors.fill: parent
            columns: 2
            columnSpacing: 10
            rowSpacing: 6

            Controls.Label { text: qsTr("Controller:") }
            Controls.ComboBox {
                id: ccCombo
                Layout.fillWidth: true
                model: win.midiCcItems
                textRole: "label"
                onActivated: function(i) {
                    if (ccDialog.targetParam) {
                        win.controller.set_param_mapped_control(win.pluginId, ccDialog.targetParam.index, win.midiCcItems[i].cc);
                    }
                }
            }

            Controls.Label { text: qsTr("MIDI Channel:") }
            Controls.SpinBox {
                id: ccChSpin
                from: 1; to: 16
                onValueModified: {
                    if (ccDialog.targetParam) {
                        win.controller.set_param_midi_channel(win.pluginId, ccDialog.targetParam.index, value - 1);
                    }
                }
            }

            Controls.Label { text: qsTr("Mapped Min / Max:") }
            RowLayout {
                Controls.TextField {
                    id: ccMinField
                    Layout.fillWidth: true
                    onEditingFinished: applyRange()
                }
                Controls.TextField {
                    id: ccMaxField
                    Layout.fillWidth: true
                    onEditingFinished: applyRange()
                }
                function applyRange() {
                    if (!ccDialog.targetParam) return;
                    var mn = parseFloat(ccMinField.text);
                    var mx = parseFloat(ccMaxField.text);
                    if (!isNaN(mn) && !isNaN(mx)) {
                        win.controller.set_param_mapped_range(win.pluginId, ccDialog.targetParam.index, mn, mx);
                    }
                }
            }
        }
    }
}
