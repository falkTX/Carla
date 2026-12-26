#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Automated UI regression & contract test suite for Franca (headless, zero-Qt-dep).

Validates:
  1. QML <-> Rust cxx-qt bridge contracts (properties, invokables, signals)
  2. build.rs QML module manifest completeness
  3. UI layout & feature regression contracts (Split View, Compact Rack, Docked Minimap,
     Ctrl+F search, Hide Unused Ports, Save & Quit / Recovery dialogs)
  4. End-to-end `francamsg` IPC protocol tests against a live Unix-domain socket server
"""

import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
FRONTEND_RS = REPO_ROOT / "source" / "frontend-rs"
QML_DIR = FRONTEND_RS / "qml"
QT_BRIDGE = FRONTEND_RS / "src" / "qt_bridge.rs"
BUILD_RS = FRONTEND_RS / "build.rs"
FRANCAMSG = REPO_ROOT / "scripts" / "francamsg"


class QmlBridgeContractTests(unittest.TestCase):
    def setUp(self):
        self.qb_text = QT_BRIDGE.read_text(encoding="utf-8")
        self.props = re.findall(r"#\[qproperty\([^,]+,\s*(\w+)\)\]", self.qb_text)
        self.invokables = re.findall(r"#\[qinvokable\]\s*fn\s+(\w+)\s*\(", self.qb_text)
        self.signals = re.findall(r"#\[qsignal\]\s*fn\s+(\w+)\s*\(", self.qb_text)

    def test_every_qproperty_has_rust_field(self):
        struct_body = self.qb_text.split("pub struct FrancaControllerRust {")[1].split("}")[0]
        for prop in self.props:
            self.assertRegex(
                struct_body,
                rf"\b{re.escape(prop)}\s*:",
                f"Missing FrancaControllerRust field for #[qproperty] {prop}",
            )

    def test_every_qinvokable_has_impl_method(self):
        impl_body = self.qb_text.split("impl qobject::FrancaController {")[1]
        prop_setters = {f"set_{p}" for p in self.props}
        for fn in self.invokables:
            self.assertNotIn(
                fn,
                prop_setters,
                f"#[qinvokable] {fn} collides with auto-generated cxx-qt setter for #[qproperty]",
            )
            self.assertRegex(
                impl_body,
                rf"\bpub fn {re.escape(fn)}\b",
                f"Missing impl method for #[qinvokable] {fn}",
            )

    def test_all_qml_controller_references_exist(self):
        known = set(self.props) | set(self.invokables) | set(self.signals)
        for qml in sorted(QML_DIR.glob("*.qml")):
            text = qml.read_text(encoding="utf-8")
            for match in re.finditer(r"\b(?:ctrl|controller)\.(\w+)", text):
                member = match.group(1)
                self.assertIn(
                    member,
                    known,
                    f"{qml.name} references unknown controller member '{member}'",
                )

    def test_build_rs_lists_every_qml_file(self):
        build_txt = BUILD_RS.read_text(encoding="utf-8")
        listed = set(re.findall(r'"(qml/[^"]+\.qml)"', build_txt))
        on_disk = {f"qml/{p.name}" for p in QML_DIR.glob("*.qml")}
        self.assertEqual(
            listed,
            on_disk,
            f"build.rs QML list mismatch: missing={on_disk - listed}, extra={listed - on_disk}",
        )

    def test_qml_delimiters_balanced(self):
        for qml in sorted(QML_DIR.glob("*.qml")):
            txt = qml.read_text(encoding="utf-8")
            cleaned = re.sub(r"//.*", "", txt)
            cleaned = re.sub(r'"(?:\\.|[^"\\])*"', '""', cleaned)
            cleaned = re.sub(r"'(?:\\.|[^'\\])*'", "''", cleaned)
            self.assertEqual(cleaned.count("{"), cleaned.count("}"), f"{qml.name}: unbalanced braces")
            self.assertEqual(cleaned.count("("), cleaned.count(")"), f"{qml.name}: unbalanced parens")


class UiLayoutRegressionContractTests(unittest.TestCase):
    def test_split_view_layout_and_shortcuts(self):
        main_qml = (QML_DIR / "Main.qml").read_text(encoding="utf-8")
        # Patchbay must be declared before Rack inside dualSplit (Clara left=Patchbay, right=Rack)
        split_section = main_qml.split("id: dualSplit")[1]
        pb_pos = split_section.find("PatchbayView {")
        rack_pos = split_section.find("RackView {")
        self.assertGreater(pb_pos, 0, "dualSplit missing PatchbayView")
        self.assertGreater(rack_pos, pb_pos, "PatchbayView must appear left of RackView in dualSplit")
        self.assertIn("split_view_ratio", split_section, "Split ratio must be persisted/restored")
        self.assertIn("syncGuard", main_qml, "Bidirectional focus sync must guard against feedback loops")
        self.assertIn('sequence: "Ctrl+\\\\"', main_qml, "Missing Ctrl+\\ Split View shortcut")
        self.assertIn('sequence: "Ctrl+F"', main_qml, "Missing Ctrl+F node search shortcut")
        self.assertIn("onIpc_ui_action:", main_qml, "Main.qml must handle IPC UI actions")

    def test_rack_compact_mode_and_docked_minimap(self):
        rack_qml = (QML_DIR / "RackView.qml").read_text(encoding="utf-8")
        self.assertIn("compactMode", rack_qml, "RackView must adapt layout for narrow split panes")
        self.assertIn("split_minimap_dock === 1", rack_qml, "Missing top-docked minimap in RackView")
        self.assertIn("split_minimap_dock === 2", rack_qml, "Missing bottom-docked minimap in RackView")
        self.assertIn("smoothScrollAnim", rack_qml, "RackView focusPlugin must animate smooth scroll")

    def test_patchbay_search_and_hide_unused(self):
        pb_qml = (QML_DIR / "PatchbayView.qml").read_text(encoding="utf-8")
        self.assertIn("id: searchOverlay", pb_qml, "Missing Ctrl+F search overlay in PatchbayView")
        self.assertIn("apply_hide_unused_ports", pb_qml, "Missing global hide-unused-ports toggle")
        self.assertIn("patchbay_toggle_group_hide_unused", pb_qml, "Missing per-node hide-unused toggle")

    def test_session_safety_dialogs(self):
        dlg_qml = (QML_DIR / "Dialogs.qml").read_text(encoding="utf-8")
        self.assertIn("file_save_and_check()", dlg_qml, "Save & Quit must verify save succeeded before exit")
        self.assertIn("id: recoveryDialog", dlg_qml, "Missing startup autosave recovery dialog")
        self.assertIn("recover_autosave()", dlg_qml, "Missing recover_autosave action")

    def test_plugin_edit_window_inplace_model_and_layout_guards(self):
        pe_qml = (QML_DIR / "PluginEditWindow.qml").read_text(encoding="utf-8")
        self.assertIn("ListModel {", pe_qml, "Parameter ListView must use ListModel so refreshes do not destroy slider delegates")
        self.assertIn("paramModel.setProperty(", pe_qml, "Parameter updates must mutate ListModel rows in-place")
        self.assertIn("when: !paramSlider.pressed", pe_qml, "Parameter sliders must pause value binding while pressed")
        self.assertIn("restoreMode: Binding.RestoreNone", pe_qml, "Slider bindings must use RestoreNone so press does not reset value")
        self.assertIn('qsTr("Info && Options")', pe_qml, "TabButton ampersand must be escaped so '&' renders")
        self.assertIn("elide: Text.ElideRight", pe_qml, "Value readout must elide instead of overflowing onto sliders")

    def test_status_bar_combos_drop_area_and_shutdown_timer(self):
        main_qml = (QML_DIR / "Main.qml").read_text(encoding="utf-8")
        # 0c0ae3785: guard empty status bar buffer/sample-rate combos
        self.assertIn("sizesList.length > 0", main_qml, "Buffer combo must hide when sizesList is empty")
        self.assertIn("ratesList.length > 0", main_qml, "Sample-rate combo must hide when ratesList is empty")
        # f7d887de4: top-level external file DropArea overlay
        self.assertIn("DropArea {", main_qml, "Missing file DropArea in Main.qml")
        self.assertIn("load_file_url(", main_qml, "DropArea must dispatch dropped URLs to load_file_url")
        # ce4358407: stop pollTimer before shutdown_clean
        self.assertIn("pollTimer.stop()", main_qml, "onClosing must stop pollTimer before shutdown_clean")
        self.assertLess(
            main_qml.index("pollTimer.stop()"),
            main_qml.index("ctrl.shutdown_clean()"),
            "pollTimer.stop() must happen before ctrl.shutdown_clean()",
        )

    def test_rack_drag_reorder_and_standalone_plugin_id_move(self):
        rack_qml = (QML_DIR / "RackView.qml").read_text(encoding="utf-8")
        # f7d887de4: prevent Flickable from stealing drag-to-reorder
        self.assertIn("interactive: root.dragSourceIdx < 0", rack_qml)
        self.assertIn("preventStealing: true", rack_qml)
        # 692466fa9: move_plugin must pass real plugin_id (not visual rack index)
        self.assertIn("root.rackItems[dst].plugin_id", rack_qml)
        self.assertIn("root.rackItems[ctxMenu.targetIdx - 1].plugin_id", rack_qml)
        self.assertIn("root.rackItems[ctxMenu.targetIdx + 1].plugin_id", rack_qml)

    def test_patchbay_scaled_scene_minimap_and_peak_meter_optimization(self):
        pb_qml = (QML_DIR / "PatchbayView.qml").read_text(encoding="utf-8")
        # d0e33a2f0: render nodes in scaled scene coordinates with text fit guard
        self.assertIn("ctx.scale(", pb_qml, "PatchbayView must render under ctx.scale(zoom, zoom)")
        self.assertIn("measureText(", pb_qml, "PatchbayView must guard labels with measureText")

        mm_qml = (QML_DIR / "Minimap.qml").read_text(encoding="utf-8")
        # 692466fa9: minimap drag must prevent stealing
        self.assertIn("preventStealing: true", mm_qml, "Minimap MouseArea must set preventStealing: true")

        pm_qml = (QML_DIR / "PeakMeter.qml").read_text(encoding="utf-8")
        # 628ee2ec0: PeakMeter uses Rectangle bars, not expensive per-frame Canvas repaints
        self.assertNotIn("Canvas {", pm_qml, "PeakMeter should use Rectangle bars instead of Canvas")

    def test_start_page_recent_projects_and_file_menu(self):
        rack_qml = (QML_DIR / "RackView.qml").read_text(encoding="utf-8")
        self.assertIn("recent_projects_json", rack_qml)
        self.assertIn('qsTr("Recent Projects")', rack_qml)
        self.assertIn("remove_recent_project", rack_qml)
        self.assertIn("clear_recent_projects", rack_qml)
        self.assertIn("Text.ElideMiddle", rack_qml)

        main_qml = (QML_DIR / "Main.qml").read_text(encoding="utf-8")
        self.assertIn('qsTr("Open &Recent")', main_qml)
        self.assertIn("open_recent_project", main_qml)
        self.assertIn("recentMenu.insertItem(", main_qml)


class BackendSafetyContractTests(unittest.TestCase):
    """Source-level regression guards for OS/plugin-specific C++ backend fixes."""

    def test_vst3_main_thread_idle_and_silens_rtld_nodelete(self):
        vst3 = (REPO_ROOT / "source" / "backend" / "plugin" / "CarlaPluginVST3.cpp").read_text(encoding="utf-8")
        # 3cec97d82: VST3 idle callbacks must run on main thread
        self.assertIn("PLUGIN_NEEDS_MAIN_THREAD_IDLE", vst3)
        # 9c6615837: keep Silens ONNX Runtime loaded during shutdown
        self.assertIn('"Silens.vst3"', vst3)
        self.assertIn("RTLD_NODELETE", vst3)

    def test_x11_non_fatal_error_handler_for_embedded_uis(self):
        ui_cpp = (REPO_ROOT / "source" / "utils" / "CarlaPluginUI.cpp").read_text(encoding="utf-8")
        # f6b06a014: non-fatal X11 error handler prevents embedded plugin UI X errors from aborting host
        self.assertIn("nonFatalX11ErrorHandler", ui_cpp)
        self.assertIn("ensureNonFatalX11ErrorHandler()", ui_cpp)

    def test_plugin_bridge_uses_underscore_exit_in_bridge_mode(self):
        bridge_cpp = (REPO_ROOT / "source" / "bridges-plugin" / "CarlaBridgePlugin.cpp").read_text(encoding="utf-8")
        # d90e11ed4: bypass static destructors on bridge process exit
        self.assertIn("::_exit(ret);", bridge_cpp)


class QmlRuntimeRegressionTests(unittest.TestCase):
    """Live headless Qt6/QML offscreen regression tests for UI interaction & layout bugs."""

    @classmethod
    def setUpClass(cls):
        cls.qml_bin = (
            shutil.which("qml6")
            or ("/usr/lib/qt6/bin/qml" if os.path.exists("/usr/lib/qt6/bin/qml") else None)
            or ("/usr/lib/x86_64-linux-gnu/qt6/bin/qml" if os.path.exists("/usr/lib/x86_64-linux-gnu/qt6/bin/qml") else None)
        )

    def _run_qml(self, qml_source: str):
        if not self.qml_bin:
            self.skipTest("qml6 runtime not available")
        with tempfile.TemporaryDirectory(prefix="franca-qml-test-") as tmp:
            script = Path(tmp) / "test.qml"
            script.write_text(qml_source, encoding="utf-8")
            env = os.environ.copy()
            env["QT_QPA_PLATFORM"] = "offscreen"
            env["QT_FORCE_STDERR_LOGGING"] = "1"
            env.setdefault("QT_QUICK_CONTROLS_STYLE", "org.kde.desktop")
            try:
                proc = subprocess.run(
                    [self.qml_bin, str(script)],
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    timeout=20,
                )
            except subprocess.TimeoutExpired as exc:
                out = (exc.stdout or "") if isinstance(exc.stdout, str) else (exc.stdout or b"").decode(errors="replace")
                err = (exc.stderr or "") if isinstance(exc.stderr, str) else (exc.stderr or b"").decode(errors="replace")
                self.fail(f"qml6 timed out after 20s:\n{out}\n{err}")
            combined = proc.stdout + "\n" + proc.stderr
            self.assertEqual(proc.returncode, 0, f"qml6 exited {proc.returncode}:\n{combined}")
            self.assertNotIn("FAIL:", combined, combined)
            self.assertIn("ALL_CHECKS_PASSED", combined, combined)

    def test_unsaved_action_confirmation(self):
        self._run_qml("""
import QtQuick
import QtQuick.Controls as Controls
import "QML_DIR" as FrancaQml

Controls.ApplicationWindow {
    visible: true
    width: 740; height: 500
    property int calls: 0
    QtObject {
        id: ctrl
        property bool project_dirty: true
        property int plugin_count: 1
        property bool saveOk: false
        function file_save_and_check() { return saveOk; }
    }
    FrancaQml.Dialogs { id: dialogs; controller: ctrl }
    function proceed() { calls++; }
    function click(label) {
        const dialog = Array.from(dialogs.data).find(d => d.proceed !== undefined);
        for (let i = 0; i < dialog.footer.count; ++i) {
            const button = dialog.footer.itemAt(i);
            if (button.text === label) { button.clicked(); return; }
        }
        console.log("FAIL: missing button", label);
    }
    Timer {
        interval: 80; running: true
        onTriggered: {
            dialogs.confirmAction("new", proceed);
            click("Cancel");
            dialogs.confirmAction("open", proceed);
            click("Save");
            if (calls !== 0) console.log("FAIL: cancelled or failed save continued");
            ctrl.saveOk = true;
            dialogs.confirmAction("new", proceed);
            click("Save");
            dialogs.confirmAction("open", proceed);
            click("Discard");
            if (calls !== 2) console.log("FAIL: confirmed action did not run");
            ctrl.project_dirty = false;
            dialogs.confirmAction("stop", proceed);
            if (calls !== 2) console.log("FAIL: stopped without confirmation");
            click("Stop");
            dialogs.confirmAction("new", proceed);
            if (calls !== 4) console.log("FAIL: clean project handling");
            console.log("ALL_CHECKS_PASSED");
            Qt.quit();
        }
    }
}
""".replace("QML_DIR", QML_DIR.as_uri()))

    def test_plugin_edit_slider_drag_and_layout(self):
        """Regression for parameter sliders losing drag on value change/250ms refresh + row/header layout."""
        qml_uri = QML_DIR.as_uri()
        self._run_qml(f'''
import QtQuick
import QtQuick.Controls as Controls
import "{qml_uri}" as FrancaQml

Item {{
    QtObject {{
        id: mockCtrl
        property bool engine_running: true
        property int plugin_edit_revision: 0
        property string rack_json: "[]"
        property real mixVal: 92.0
        property real inGainVal: 0.0
        property real latencyVal: 1.0
        property real modelVal: 0.0
        property real dryWetVal: 1.0
        property int setCalls: 0

        function plugin_token(pid) {{ return pid + 1; }}
        function resolve_plugin(token) {{ return token - 1; }}
        function get_plugin_edit_json(pid) {{
            var latText = latencyVal < 0.5 ? "20 ms (Low)" : (latencyVal < 1.5 ? "40 ms (Balanced)" : "80 ms (Quality)");
            var modText = modelVal < 0.5 ? "dpdfnet_baseline_bt_fp32" : "dpdfnet_lite_fp16";
            return JSON.stringify({{
                plugin_id: pid, name: "FastDPDFNet Denoiser", format: "LV2",
                active: true, can_drywet: true, can_volume: true, can_balance: true, can_panning: false,
                drywet: dryWetVal, volume: 1.0, balance_left: -1.0, balance_right: 1.0, panning: 0.0,
                ctrl_channel: -1, options: [{{ bit: 1, label: "Use fixed buffers", enabled: true }}],
                programs: ["000 - Default"], current_program: 0,
                midi_programs: [], current_midi_program: -1, active_notes: [],
                params: [
                    {{ index: 0, name: "Mix", unit: "%", comment: "", group_name: "Parameters",
                       is_output: false, is_read_only: false, is_boolean: false, is_integer: false,
                       is_logarithmic: false, is_automatable: true,
                       value: mixVal, def: 100.0, min: 0.0, max: 100.0, custom_text: mixVal.toFixed(1),
                       midi_channel: 0, mapped_control_index: -1, mapped_minimum: 0.0, mapped_maximum: 100.0, scale_points: [] }},
                    {{ index: 1, name: "Input Gain", unit: "dB", comment: "", group_name: "Parameters",
                       is_output: false, is_read_only: false, is_boolean: false, is_integer: false,
                       is_logarithmic: false, is_automatable: true,
                       value: inGainVal, def: 0.0, min: -24.0, max: 24.0, custom_text: "+0.0",
                       midi_channel: 0, mapped_control_index: -1, mapped_minimum: -24.0, mapped_maximum: 24.0, scale_points: [] }},
                    {{ index: 2, name: "Chunk Latency", unit: "", comment: "", group_name: "Parameters",
                       is_output: false, is_read_only: false, is_boolean: false, is_integer: true,
                       is_logarithmic: false, is_automatable: true,
                       value: latencyVal, def: 1.0, min: 0.0, max: 2.0, custom_text: latText,
                       midi_channel: 0, mapped_control_index: -1, mapped_minimum: 0.0, mapped_maximum: 2.0, scale_points: [] }},
                    {{ index: 3, name: "Model", unit: "", comment: "", group_name: "Parameters",
                       is_output: false, is_read_only: false, is_boolean: true, is_integer: false,
                       is_logarithmic: false, is_automatable: true,
                       value: modelVal, def: 0.0, min: 0.0, max: 1.0, custom_text: modText,
                       midi_channel: 0, mapped_control_index: -1, mapped_minimum: 0.0, mapped_maximum: 1.0, scale_points: [] }}
                ]
            }});
        }}
        function set_param_value(pid, idx, val) {{
            setCalls++;
            if (idx === 0) mixVal = val;
            else if (idx === 1) inGainVal = val;
            else if (idx === 2) latencyVal = val;
            else if (idx === 3) modelVal = val;
            plugin_edit_revision++;
        }}
        function set_internal_param(pid, idx, val) {{ if (idx === -3) dryWetVal = val; plugin_edit_revision++; }}
        function set_plugin_active(pid, a) {{ plugin_edit_revision++; }}
        function reset_parameters(pid) {{ mixVal = 100.0; inGainVal = 0.0; dryWetVal = 1.0; plugin_edit_revision++; }}
        function randomize_parameters(pid) {{}}
        function load_plugin_state(pid) {{}}
        function save_plugin_state(pid) {{}}
        function set_ctrl_channel(pid, ch) {{}}
        function set_plugin_option(pid, bit, en) {{}}
        function reload_plugin_all(pid) {{}}
        function set_program(pid, idx) {{}}
        function set_midi_program(pid, idx) {{}}
        function send_midi_note(pid, ch, n, v) {{}}
        function set_param_mapped_control(pid, idx, cc) {{}}
        function set_param_midi_channel(pid, idx, ch) {{}}
        function set_param_mapped_range(pid, idx, mn, mx) {{}}
    }}

    FrancaQml.PluginEditWindow {{ id: editWin; controller: mockCtrl }}

    function findChild(item, pred) {{
        if (!item) return null;
        if (pred(item)) return item;
        var kids = item.children || [];
        for (var i = 0; i < kids.length; i++) {{
            var r = findChild(kids[i], pred);
            if (r) return r;
        }}
        return null;
    }}
    function findDirect(row, pred) {{
        for (var c = 0; c < row.children.length; c++) {{
            if (pred(row.children[c])) return row.children[c];
        }}
        return null;
    }}

    Timer {{
        interval: 80; running: true; repeat: false
        onTriggered: {{ editWin.openForPlugin(0); checkTimer.start(); }}
    }}
    Timer {{
        id: checkTimer; interval: 80; repeat: false
        onTriggered: {{
            var lv = findChild(editWin.contentItem, function(it) {{ return it.toString().indexOf("ListView") >= 0 && it.section && it.section.property === "group_name"; }});
            if (!lv) {{ console.log("FAIL: missing ListView"); Qt.quit(); return; }}
            var row0 = lv.itemAtIndex(0), row1 = lv.itemAtIndex(1), row2 = lv.itemAtIndex(2), row3 = lv.itemAtIndex(3);
            if (!row0 || !row1 || !row2 || !row3) {{ console.log("FAIL: missing rows"); Qt.quit(); return; }}

            var s0 = findDirect(row0, function(it) {{ return it.toString().indexOf("Slider") >= 0; }});
            var s1 = findDirect(row1, function(it) {{ return it.toString().indexOf("Slider") >= 0; }});
            var s2 = findDirect(row2, function(it) {{ return it.toString().indexOf("Slider") >= 0; }});
            if (Math.abs(s0.value - 92.0) > 0.01 || Math.abs(s1.value - 0.0) > 0.01 || Math.abs(s2.value - 1.0) > 0.01) {{
                console.log("FAIL: initial slider values wrong"); Qt.quit(); return;
            }}

            // Drag parameter slider across value changes AND periodic refreshes
            s0.pressed = true;
            var steps = [80.0, 60.0, 40.0, 20.0, 5.0];
            for (var i = 0; i < steps.length; i++) {{
                s0.value = steps[i];
                s0.moved();
                editWin.refreshData();
                if (lv.itemAtIndex(0) !== row0) {{ console.log("FAIL: delegate destroyed during drag"); Qt.quit(); return; }}
                if (!s0.pressed) {{ console.log("FAIL: slider lost pressed during drag"); Qt.quit(); return; }}
            }}
            s0.pressed = false;
            if (Math.abs(mockCtrl.mixVal - 5.0) > 0.01 || mockCtrl.setCalls !== 5) {{
                console.log("FAIL: backend did not receive drag updates"); Qt.quit(); return;
            }}

            // External Reset after drag must still update the slider
            mockCtrl.reset_parameters(0);
            if (Math.abs(s0.value - 100.0) > 0.01) {{ console.log("FAIL: binding broken after drag"); Qt.quit(); return; }}

            // Verify readout non-overlap and boolean row alignment
            var valLbl2 = findDirect(row2, function(it) {{ return it.text === "40 ms (Balanced)"; }});
            var valLbl3 = findDirect(row3, function(it) {{ return it.text === "dpdfnet_baseline_bt_fp32"; }});
            var chk3 = findDirect(row3, function(it) {{ return it.toString().indexOf("CheckBox") >= 0; }});
            if (!valLbl2 || !valLbl3 || !chk3) {{ console.log("FAIL: missing row controls"); Qt.quit(); return; }}
            if (s2.x + s2.width > valLbl2.x || valLbl2.truncated) {{ console.log("FAIL: Chunk Latency readout overlap/truncated"); Qt.quit(); return; }}
            if (Math.abs(chk3.x - s2.x) > 2 || Math.abs(valLbl3.x - valLbl2.x) > 2 || chk3.x + chk3.width > valLbl3.x) {{
                console.log("FAIL: boolean row misaligned or overlapped"); Qt.quit(); return;
            }}

            // Verify header Save button is not clipped
            var saveBtn = findChild(editWin.header, function(it) {{ return it.text && it.text.indexOf("Save") >= 0; }});
            if (!saveBtn || saveBtn.mapToItem(editWin.header, saveBtn.width, 0).x > editWin.header.width + 1) {{
                console.log("FAIL: Save button clipped off header"); Qt.quit(); return;
            }}

            console.log("ALL_CHECKS_PASSED");
            Qt.quit();
        }}
    }}
}}
''')

    def test_add_plugin_dialog_refresh_layout_and_scroll_preservation(self):
        """Regressions for c47598ec2 (rescan checkbox vs footer) and 692466fa9 (preserve scroll on favorite/discovery)."""
        qml_uri = QML_DIR.as_uri()
        self._run_qml(f'''
import QtQuick
import QtQuick.Controls as Controls
import "{qml_uri}" as FrancaQml

Item {{
    QtObject {{
        id: mockCtrl
        property int discovery_revision: 0
        property bool engine_running: true
        property string categories_json: "[]"
        property string favKey: ""
        function query_plugins_json(favs, cat, fmask, tmask, scol, sasc) {{
            var items = [];
            for (var i = 0; i < 40; i++) {{
                items.push({{
                    key: "k" + i, name: "Plugin " + i, format: "LV2", category: "EQ", category_label: "EQ",
                    category_color: "#38BDF8", maker: "Maker", io_text: "2 in / 2 out",
                    favorite: (favKey === "k" + i), filename: "/tmp/p" + i, label: "uri:" + i,
                    audio_ins: 2, audio_outs: 2, midi_ins: 0, midi_outs: 0, ptype: 3, build: 1
                }});
            }}
            return JSON.stringify({{ items: items, total: 40, scanning: false, progress: 1.0, status: "" }});
        }}
        function toggle_favorite(k) {{ favKey = k; }}
        function add_plugin_by_key_at(k, rep, bm, hp, sx, sy) {{ console.log("FAIL: search added a plugin"); }}
        function start_discovery(mask, checkInv) {{}}
        function skip_discovery() {{}}
        function cancel_discovery() {{}}
    }}

    FrancaQml.AddPluginDialog {{ id: dlg; controller: mockCtrl }}

    function findChild(item, pred) {{
        if (!item) return null;
        if (pred(item)) return item;
        var kids = item.children || [];
        for (var i = 0; i < kids.length; i++) {{
            var r = findChild(kids[i], pred);
            if (r) return r;
        }}
        return null;
    }}

    Timer {{
        interval: 80; running: true; repeat: false
        onTriggered: {{
            dlg.openForAdd();
            findChild(dlg.contentItem, it => it.placeholderText !== undefined).text = "plugin";
            step2.start();
        }}
    }}
    Timer {{
        id: step2; interval: 600; repeat: false
        onTriggered: {{
            if (!dlg.visible || dlg.results.length !== 40) console.log("FAIL: search closed browser");
            const heading = findChild(dlg.contentItem, it => it.sortKey === 0);
            if (!heading || !heading.text.includes("Name") || heading.height < 24) console.log("FAIL: missing name heading");
            // 1. Scroll preservation (692466fa9)
            var lv = findChild(dlg.contentItem, function(it) {{ return it.toString().indexOf("TableView") >= 0; }});
            if (!lv) {{ console.log("FAIL: no plugin TableView"); Qt.quit(); return; }}
            lv.contentY = 180;
            mockCtrl.discovery_revision++;
            if (Math.abs(lv.contentY - 180) > 2) {{
                console.log("FAIL: discovery_revisionChanged reset scroll to " + lv.contentY); Qt.quit(); return;
            }}

            // 2. Refresh dialog checkbox not covered by footer (c47598ec2)
            var modal = null;
            var pools = [dlg.contentData, dlg.data];
            for (var p = 0; p < pools.length && !modal; p++) {{
                var arr = pools[p] || [];
                for (var d = 0; d < arr.length; d++) {{
                    if (arr[d] && arr[d].title === "Refresh Plugins") {{ modal = arr[d]; break; }}
                }}
            }}
            if (!modal) {{ console.log("FAIL: refreshModal not found in dlg.contentData"); Qt.quit(); return; }}
            modal.open();
            step3.targetModal = modal;
            step3.start();
        }}
    }}
    Timer {{
        id: step3; property var targetModal: null; interval: 100; repeat: false
        onTriggered: {{
            var modal = targetModal;
            var rescanCb = findChild(modal.contentItem, function(it) {{ return it.text && it.text.indexOf("Ignore cache") >= 0; }});
            if (!rescanCb) {{ console.log("FAIL: rescanAllCb not found in opened refreshModal"); Qt.quit(); return; }}
            if (modal.footer) {{
                var cbBottom = rescanCb.mapToItem(modal.popupItem, 0, rescanCb.height).y;
                var footerTop = modal.footer.mapToItem(modal.popupItem, 0, 0).y;
                if (cbBottom > footerTop + 1) {{
                    console.log("FAIL: rescan checkbox (" + cbBottom + ") overlaps footer (" + footerTop + ")"); Qt.quit(); return;
                }}
            }}
            console.log("ALL_CHECKS_PASSED");
            Qt.quit();
        }}
    }}
}}
''')

    def test_rack_search_mix_and_density(self):
        self._run_qml("""
import QtQuick
import QtQuick.Controls as Controls
import "QML_DIR" as FrancaQml

Controls.ApplicationWindow {
    visible: true
    width: 1000; height: 500
    QtObject {
        id: ctrl
        property bool engine_running: true
        property bool show_routing_mode_toggle: false
        property string driver_name: "Dummy"
        property bool export_lv2_enabled: false
        property int split_minimap_dock: 0
        property int plugin_edit_revision: 0
        property string categories_json: "[]"
        property string meters_json: "{}"
        property string rack_json: JSON.stringify([2, 5].map(pid => ({
            plugin_id: pid, name: "Gain " + pid, format: "Internal",
            active: true, can_drywet: true, can_volume: true
        })))
        function mix_value(pid, param) { return param === -3 ? 0.75 : 1; }
    }
    FrancaQml.RackView { id: rack; anchors.fill: parent; controller: ctrl }
    function find(item, predicate) {
        if (predicate(item)) return item;
        for (const child of item.children) {
            const result = find(child, predicate);
            if (result) return result;
        }
        return null;
    }
    Timer {
        interval: 150; running: true
        onTriggered: {
            const search = find(rack, item => item.placeholderText !== undefined);
            const compact = find(rack, item => item.text === "Compact");
            const wet = find(rack, item => item.text === "75%" && item.visible);
            if (!search || !compact || !wet) {
                console.log("FAIL: missing rack controls"); Qt.quit(); return;
            }
            search.text = "GAIN";
            search.textEdited();
            if (rack.selectedPluginId !== 2) console.log("FAIL: first match");
            search.accepted();
            if (rack.selectedPluginId !== 5) console.log("FAIL: next match");
            search.accepted();
            if (rack.selectedPluginId !== 2) console.log("FAIL: wrap search");
            const pitch = rack.rowPitch;
            compact.checked = true;
            if (rack.rowPitch >= pitch || wet.visible) console.log("FAIL: compact layout");
            console.log("ALL_CHECKS_PASSED");
            Qt.quit();
        }
    }
}
""".replace("QML_DIR", QML_DIR.as_uri()))

    def test_rack_peak_meters_visible_in_narrow_split_view(self):
        """Regression for 694a30b10: rack peak meters must stay visible in narrow Split View."""
        qml_uri = QML_DIR.as_uri()
        self._run_qml(f'''
import QtQuick
import QtQuick.Controls as Controls
import "{qml_uri}" as FrancaQml

Controls.ApplicationWindow {{
    id: hostWin
    width: 320
    height: 400
    visible: true

    QtObject {{
        id: mockCtrl
        property bool engine_running: true
        property bool show_meters: true
        property bool split_view: true
        property int split_minimap_dock: 0
        property bool show_routing_mode_toggle: false
        property string driver_name: "Dummy"
        property bool export_lv2_enabled: false
        property string categories_json: "[]"
        property string rack_json: JSON.stringify([{{
            plugin_id: 0, name: "Very Long Vocal Compressor Name That Should Elide",
            format: "VST3", active: true, has_custom_ui: true, category: 0, category_color: "",
            in_channels: 2, out_channels: 2, unavailable_error: ""
        }}])
        property string meters_json: JSON.stringify([{{
            in_l: 0.5, in_r: 0.4, out_l: 0.6, out_r: 0.5, clip_warn: false
        }}])
        function move_plugin(a, b) {{}}
        function set_plugin_active(id, a) {{}}
        function toggle_custom_ui(id) {{}}
        function dismiss_clip_warning(id) {{}}
        function set_plugin_category(id, c) {{}}
        function reset_parameters(id) {{}}
        function randomize_parameters(id) {{}}
        function clone_plugin(id) {{}}
        function remove_plugin(id) {{}}
        function find_plugin_in_patchbay(id) {{}}
        function sync_rack_to_patchbay(id) {{}}
        function export_plugin_lv2(id) {{}}
    }}

    FrancaQml.RackView {{
        id: rack
        anchors.fill: parent
        controller: mockCtrl
        splitMode: true
    }}

    function findAll(item, pred, out) {{
        if (!item) return;
        if (pred(item)) out.push(item);
        var kids = item.children || [];
        for (var i = 0; i < kids.length; i++) findAll(kids[i], pred, out);
    }}

    Timer {{
        interval: 120; running: true; repeat: false
        onTriggered: {{
            if (!rack.compactMode) {{ console.log("FAIL: expected compactMode at 320px"); Qt.quit(); return; }}
            var meters = [];
            findAll(rack, function(it) {{ return it.toString().indexOf("PeakMeter") >= 0; }}, meters);
            if (meters.length < 2) {{ console.log("FAIL: expected 2 PeakMeters, found " + meters.length); Qt.quit(); return; }}
            for (var i = 0; i < meters.length; i++) {{
                var m = meters[i];
                var rightEdge = m.mapToItem(rack, m.width, 0).x;
                if (!m.visible || m.width <= 0 || rightEdge > rack.width + 1) {{
                    console.log("FAIL: PeakMeter " + i + " hidden/clipped: visible=" + m.visible + " w=" + m.width + " right=" + rightEdge + " rackW=" + rack.width);
                    Qt.quit();
                    return;
                }}
            }}
            console.log("ALL_CHECKS_PASSED");
            Qt.quit();
        }}
    }}
}}
''')


class IpcClientProtocolTests(unittest.TestCase):
    """Spins up a real Unix-domain socket mock IPC server and tests scripts/francamsg end-to-end."""

    def setUp(self):
        # Use /tmp directly so AF_UNIX socket paths stay well under the 104-byte macOS limit
        base_tmp = "/tmp" if os.path.isdir("/tmp") else None
        self.tmpdir = tempfile.TemporaryDirectory(prefix="franca-ipc-", dir=base_tmp)
        self.runtime = Path(self.tmpdir.name)
        self.key = "utest"
        self.sock_path = self.runtime / f"franca-{self.key}.sock"
        self.reg_dir = self.runtime / "franca-instances"
        self.reg_dir.mkdir(parents=True, exist_ok=True)
        self.state = {
            "engine_running": True,
            "split_view": False,
            "split_view_ratio": 0.65,
            "split_minimap_dock": 2,
            "hide_unused_ports": False,
            "plugins": [],
        }
        self.received = []
        self.stop_event = threading.Event()
        self.server_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server_sock.bind(str(self.sock_path))
        self.server_sock.listen(8)
        self.server_sock.settimeout(0.1)

        (self.reg_dir / f"{self.key}.json").write_text(
            json.dumps(
                {
                    "key": self.key,
                    "pid": os.getpid(),
                    "socket": str(self.sock_path),
                    "version": "2.6.0-test",
                    "project": "",
                    "started_unix": int(time.time()),
                }
            ),
            encoding="utf-8",
        )
        # Also drop a stale dead-PID entry to verify pruning
        (self.reg_dir / "stale.json").write_text(
            json.dumps(
                {
                    "key": "stale",
                    "pid": 99999999,
                    "socket": str(self.runtime / "franca-stale.sock"),
                    "version": "2.6.0-test",
                    "project": "",
                    "started_unix": 1,
                }
            ),
            encoding="utf-8",
        )

        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.stop_event.set()
        self.thread.join(timeout=2.0)
        self.server_sock.close()
        self.tmpdir.cleanup()

    def _serve(self):
        while not self.stop_event.is_set():
            try:
                conn, _ = self.server_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                data = conn.recv(65536).decode("utf-8", errors="replace").strip()
                req = json.loads(data)
                cmd = req.get("cmd")
                args = req.get("args") or {}
                self.received.append((cmd, args))
                if cmd == "ping":
                    reply = {"ok": True, "result": {"pong": True, "v": 1}}
                elif cmd == "status":
                    reply = {"ok": True, "result": dict(self.state)}
                elif cmd == "view.set":
                    for k in ("split_view", "split_view_ratio", "split_minimap_dock"):
                        if k in args:
                            self.state[k] = args[k]
                    reply = {"ok": True, "result": dict(self.state)}
                elif cmd == "view.get":
                    reply = {"ok": True, "result": dict(self.state)}
                elif cmd == "patchbay.hide_unused":
                    self.state["hide_unused_ports"] = bool(args.get("enabled"))
                    reply = {"ok": True, "result": {"hide_unused_ports": self.state["hide_unused_ports"]}}
                elif cmd == "settings.get":
                    f = args.get("field")
                    if f == "split_view_ratio":
                        reply = {"ok": True, "result": {"field": f, "value": self.state["split_view_ratio"]}}
                    else:
                        reply = {"ok": False, "error": f"Unknown settings field: {f}"}
                elif cmd == "quit":
                    reply = {"ok": True, "result": {"quitting": True}}
                else:
                    reply = {"ok": False, "error": f"Unknown command: {cmd}"}
                conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))

    def run_msg(self, *args, check=True):
        env = os.environ.copy()
        env["XDG_RUNTIME_DIR"] = str(self.runtime)
        env.pop("FRANCA_INSTANCE_KEY", None)
        proc = subprocess.run(
            [sys.executable, str(FRANCAMSG), *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        )
        if check and proc.returncode != 0:
            self.fail(f"francamsg {args} failed ({proc.returncode}): {proc.stderr}")
        return proc

    def test_instances_discovery_and_stale_pruning(self):
        proc = self.run_msg("--json", "instances")
        items = json.loads(proc.stdout)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["key"], self.key)
        self.assertFalse((self.reg_dir / "stale.json").exists(), "Stale PID registry entry should be pruned")

    def test_wait_status_view_and_error_handling(self):
        self.run_msg("wait", "--ready", "--timeout", "5")
        self.run_msg("view", "split", "on")
        self.run_msg("view", "ratio", "0.58")
        self.run_msg("view", "minimap", "top")
        self.run_msg("patchbay", "hide-unused", "on")

        st = json.loads(self.run_msg("--json", "status").stdout)
        self.assertTrue(st["split_view"])
        self.assertAlmostEqual(st["split_view_ratio"], 0.58, places=2)
        self.assertEqual(st["split_minimap_dock"], 1)
        self.assertTrue(st["hide_unused_ports"])

        # Settings get single field prints plain value
        val = self.run_msg("settings", "get", "split_view_ratio").stdout.strip()
        self.assertEqual(val, "0.58")

        # Unknown field exits non-zero cleanly
        bad = self.run_msg("settings", "get", "does_not_exist", check=False)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("Unknown settings field", bad.stderr)

        # Quit command succeeds
        q = json.loads(self.run_msg("--json", "quit", "--force").stdout)
        self.assertTrue(q["quitting"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
