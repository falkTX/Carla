#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later

from ctypes import CDLL, CFUNCTYPE, POINTER, byref, c_bool, c_char_p, c_int, c_void_p
from os import environ, fsdecode, fsencode
from pathlib import Path
from platform import machine
import shutil
import subprocess
from tempfile import TemporaryDirectory
from unittest import TestCase, main
from xml.etree import ElementTree

from carla_backend import (
    BINARY_NATIVE,
    BINARY_WIN64,
    CarlaHostDLL,
    ENGINE_OPTION_OSC_ENABLED,
    ENGINE_OPTION_PATH_RESOURCES,
    ENGINE_OPTION_PROCESS_MODE,
    ENGINE_OPTION_TRANSPORT_MODE,
    ENGINE_PROCESS_MODE_CONTINUOUS_RACK,
    ENGINE_TRANSPORT_MODE_INTERNAL,
    PLUGIN_INTERNAL,
    PLUGIN_OPTIONS_NULL,
    PLUGIN_VST3,
)


BIN = Path(__file__).resolve().parents[2] / "bin"


class ProjectTests(TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.project = Path(directory.name) / "mic.carxp"
        self.host = CarlaHostDLL(str(BIN / "libcarla_standalone2.so"), False)
        self.host.set_engine_option(ENGINE_OPTION_OSC_ENABLED, 0, "")
        self.host.set_engine_option(ENGINE_OPTION_PATH_RESOURCES, 0, str(BIN / "resources"))
        self.host.set_engine_option(ENGINE_OPTION_PROCESS_MODE, ENGINE_PROCESS_MODE_CONTINUOUS_RACK, "")
        self.host.set_engine_option(ENGINE_OPTION_TRANSPORT_MODE, ENGINE_TRANSPORT_MODE_INTERNAL, "")
        self.assertTrue(self.host.engine_init("Dummy", "Franca tests"), self.host.get_last_error())
        self.addCleanup(self.host.engine_close)

    def save_rack(self):
        for name in ("Mic & gain", "Output gain"):
            self.assertTrue(self.host.add_plugin(BINARY_NATIVE, PLUGIN_INTERNAL, "", name, "audiogain_s",
                                                 0, None, PLUGIN_OPTIONS_NULL), self.host.get_last_error())
        self.host.set_parameter_value(0, 0, 0.75)
        self.host.set_parameter_value(1, 0, 0.5)
        self.assertTrue(self.host.save_project(str(self.project)), self.host.get_last_error())
        self.assertTrue(self.host.remove_all_plugins(), self.host.get_last_error())

    def test_failed_flush_preserves_project(self):
        import resource
        import signal

        self.save_rack()
        original = self.project.read_bytes()
        limits = resource.getrlimit(resource.RLIMIT_FSIZE)
        handler = signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        try:
            resource.setrlimit(resource.RLIMIT_FSIZE, (1, limits[1]))
            saved = self.host.save_project(str(self.project))
        finally:
            resource.setrlimit(resource.RLIMIT_FSIZE, limits)
            signal.signal(signal.SIGXFSZ, handler)
        self.assertFalse(saved)
        self.assertEqual(self.project.read_bytes(), original)

    def test_legacy_rack_round_trip(self):
        self.save_rack()
        project = ElementTree.parse(self.project)
        project.getroot().set("VERSION", "2.0")
        project.write(self.project, encoding="utf-8")

        for _ in range(3):
            self.assertTrue(self.host.load_project(str(self.project)), self.host.get_last_error())
            self.assertEqual(self.host.get_current_plugin_count(), 2)
            self.assertEqual(self.host.get_plugin_info(0)["name"], "Mic & gain")
            self.assertEqual(self.host.get_plugin_info(1)["name"], "Output gain")
            self.assertAlmostEqual(self.host.get_current_parameter_value(0, 0), 0.75)
            self.assertAlmostEqual(self.host.get_current_parameter_value(1, 0), 0.5)
            self.assertTrue(self.host.save_project(str(self.project)), self.host.get_last_error())
            self.assertTrue(self.host.remove_all_plugins(), self.host.get_last_error())

    def test_incomplete_load_protects_original(self):
        self.save_rack()
        project = ElementTree.parse(self.project)
        project.find("Plugin/Info/Label").text = "unavailable-plugin"
        project.write(self.project, encoding="utf-8")
        original = self.project.read_bytes()

        self.assertFalse(self.host.load_project(str(self.project)))
        self.assertEqual(self.host.get_current_plugin_count(), 1)
        self.assertFalse(self.host.save_project(str(self.project)))
        self.assertEqual(self.project.read_bytes(), original)
        self.assertTrue(self.host.save_project(str(self.project.with_name("recovered.carxp"))),
                        self.host.get_last_error())

    def open_project(self, path):
        open_project = self.host.lib.carla_open_project
        open_project.argtypes = (c_void_p, c_char_p, POINTER(c_bool))
        open_project.restype = c_bool
        replaced = c_bool()
        loaded = open_project(self.host.handle, fsencode(path), byref(replaced))
        return loaded, replaced.value

    def test_open_project_replaces_rack(self):
        self.save_rack()
        self.assertEqual(self.open_project(self.project), (True, True))

        project = ElementTree.parse(self.project)
        project.getroot().remove(project.find("Plugin"))
        second = self.project.with_name("second.carxp")
        project.write(second, encoding="utf-8")
        for _ in range(2):
            self.assertEqual(self.open_project(second), (True, True))
            self.assertEqual(self.host.get_current_plugin_count(), 1)
            self.assertEqual(self.host.get_plugin_info(0)["name"], "Output gain")

        empty = self.project.with_name("empty.carxp")
        empty.write_text('<CARLA-PROJECT VERSION="2.6"/>', encoding="utf-8")
        self.assertEqual(self.open_project(empty), (True, True))
        self.assertEqual(self.host.get_current_plugin_count(), 0)

    def test_open_project_failure_reports_rack_replacement(self):
        self.save_rack()
        self.assertEqual(self.open_project(self.project), (True, True))

        broken = self.project.with_name("broken.carxp")
        broken.write_text('<CARLA-PROJECT VERSION="2.6"><Plugin>', encoding="utf-8")
        self.assertEqual(self.open_project(broken), (False, False))
        self.assertEqual(self.host.get_current_plugin_count(), 2)

        partial = self.project.with_name("partial.carxp")
        project = ElementTree.parse(self.project)
        project.find("Plugin/Info/Label").text = "unavailable-plugin"
        project.write(partial, encoding="utf-8")
        original = partial.read_bytes()
        self.assertEqual(self.open_project(partial), (False, True))
        self.assertEqual(self.host.get_current_plugin_count(), 1)
        self.assertEqual(self.host.get_plugin_info(0)["name"], "Output gain")
        self.assertFalse(self.host.save_project(str(partial)))
        self.assertEqual(partial.read_bytes(), original)

    def test_standalone_node_option_persists_round_trip(self):
        PLUGIN_OPTION_STANDALONE_NODE = 0x2000
        self.assertTrue(
            self.host.add_plugin(
                BINARY_NATIVE,
                PLUGIN_INTERNAL,
                "",
                "Standalone Gain",
                "audiogain_s",
                0,
                None,
                PLUGIN_OPTION_STANDALONE_NODE,
            ),
            self.host.get_last_error(),
        )
        info = self.host.get_plugin_info(0)
        self.assertTrue(info["optionsEnabled"] & PLUGIN_OPTION_STANDALONE_NODE)

        self.assertTrue(self.host.save_project(str(self.project)), self.host.get_last_error())
        self.assertEqual(self.open_project(self.project), (True, True))
        reloaded = self.host.get_plugin_info(0)
        self.assertTrue(reloaded["optionsEnabled"] & PLUGIN_OPTION_STANDALONE_NODE)


class AudioEngineRegressionTests(TestCase):
    """Real audio-processing regression tests compiled against libcarla_standalone2.so."""

    @staticmethod
    def _cc():
        return environ.get("CC") or shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")

    def test_continuous_rack_bypass_passes_audio(self):
        """Regression for 7234a09c3: Continuous Rack bypass must pass audio through inactive plugins."""
        cc = self._cc()
        if not cc:
            self.skipTest("C compiler not available")

        root = Path(__file__).resolve().parents[2]
        runner_c = r"""
#include "CarlaNativePlugin.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t g_buf_size = 128;
static NativeTimeInfo g_time_info = {0};
static uint32_t cb_buf_size(NativeHostHandle h) { (void)h; return g_buf_size; }
static double cb_sample_rate(NativeHostHandle h) { (void)h; return 48000.0; }
static bool cb_is_offline(NativeHostHandle h) { (void)h; return true; }
static const NativeTimeInfo* cb_time_info(NativeHostHandle h) { (void)h; return &g_time_info; }
static bool cb_write_midi(NativeHostHandle h, const NativeMidiEvent* e) { (void)h; (void)e; return false; }
static intptr_t cb_disp(NativeHostHandle h, NativeHostDispatcherOpcode c, int32_t i, intptr_t v, void* p, float o) {
    (void)h; (void)c; (void)i; (void)v; (void)p; (void)o; return 0;
}

static const NativeHostDescriptor kHostDesc = {
    .resourceDir = "", .uiName = "",
    .get_buffer_size = cb_buf_size, .get_sample_rate = cb_sample_rate,
    .is_offline = cb_is_offline, .get_time_info = cb_time_info,
    .write_midi_event = cb_write_midi, .dispatcher = cb_disp,
};

static int check_state(const NativePluginDescriptor* rack, const char* state_xml,
                       float in_l, float in_r, float exp_l, float exp_r, const char* label) {
    NativePluginHandle h = rack->instantiate(&kHostDesc);
    if (!h) { fprintf(stderr, "%s: instantiate failed\n", label); return 1; }
    rack->set_state(h, state_xml);
    rack->activate(h);

    float in0[128], in1[128], out0[128], out1[128];
    for (int i = 0; i < 128; ++i) { in0[i] = in_l; in1[i] = in_r; out0[i] = 0.0f; out1[i] = 0.0f; }
    const float* ins[2] = { in0, in1 };
    float* outs[2] = { out0, out1 };
    /* Let audiogain_s exponential smoothing settle before asserting steady-state output */
    for (int block = 0; block < 48; ++block)
        rack->process(h, (float**)ins, outs, 128, NULL, 0);

    int rc = 0;
    for (int i = 0; i < 128; ++i) {
        if (fabsf(out0[i] - exp_l) > 1e-4f || fabsf(out1[i] - exp_r) > 1e-4f) {
            fprintf(stderr, "%s: frame %d expected (%f, %f) got (%f, %f)\n",
                    label, i, exp_l, exp_r, out0[i], out1[i]);
            rc = 1;
            break;
        }
    }
    rack->deactivate(h);
    rack->cleanup(h);
    return rc;
}

int main(void) {
    const NativePluginDescriptor* rack = carla_get_native_rack_plugin();
    if (!rack) { fprintf(stderr, "no native rack\n"); return 1; }

    /* Case 1: plugin 0 bypassed with gain=0.0, plugin 1 active with gain=0.5 -> output = 0.5 * input */
    const char* partial_bypass =
        "<?xml version='1.0' encoding='UTF-8'?>\n"
        "<CARLA-PROJECT VERSION='2.6'>\n"
        " <Plugin><Info><Type>INTERNAL</Type><Name>Muted</Name><Label>audiogain_s</Label></Info>\n"
        "  <Data><Active>No</Active><Parameter><Index>0</Index><Name>Gain</Name><Value>0</Value></Parameter></Data>\n"
        " </Plugin>\n"
        " <Plugin><Info><Type>INTERNAL</Type><Name>Half</Name><Label>audiogain_s</Label></Info>\n"
        "  <Data><Active>Yes</Active><Parameter><Index>0</Index><Name>Gain</Name><Value>0.5</Value></Parameter></Data>\n"
        " </Plugin>\n"
        "</CARLA-PROJECT>\n";
    if (check_state(rack, partial_bypass, 0.8f, -0.6f, 0.4f, -0.3f, "partial_bypass") != 0)
        return 1;

    /* Case 2: ALL plugins bypassed with gain=0.0 -> dry audio must pass straight through */
    const char* all_bypass =
        "<?xml version='1.0' encoding='UTF-8'?>\n"
        "<CARLA-PROJECT VERSION='2.6'>\n"
        " <Plugin><Info><Type>INTERNAL</Type><Name>Muted1</Name><Label>audiogain_s</Label></Info>\n"
        "  <Data><Active>No</Active><Parameter><Index>0</Index><Name>Gain</Name><Value>0</Value></Parameter></Data>\n"
        " </Plugin>\n"
        " <Plugin><Info><Type>INTERNAL</Type><Name>Muted2</Name><Label>audiogain_s</Label></Info>\n"
        "  <Data><Active>No</Active><Parameter><Index>0</Index><Name>Gain</Name><Value>0</Value></Parameter></Data>\n"
        " </Plugin>\n"
        "</CARLA-PROJECT>\n";
    if (check_state(rack, all_bypass, 0.8f, -0.6f, 0.8f, -0.6f, "all_bypass") != 0)
        return 1;

    return 0;
}
"""
        with TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src = tmp_path / "rack_bypass_test.c"
            exe = tmp_path / "rack_bypass_test"
            src.write_text(runner_c, encoding="utf-8")
            subprocess.run(
                [
                    cc,
                    str(src),
                    "-o",
                    str(exe),
                    f"-I{root / 'source' / 'includes'}",
                    f"-I{root / 'source' / 'backend'}",
                    f"-L{BIN}",
                    f"-Wl,-rpath,{BIN}",
                    "-lcarla_standalone2",
                    "-lm",
                ],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            res = subprocess.run([str(exe)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, res.stderr or res.stdout)

    def test_lv2_max_block_length_splits_oversized_blocks(self):
        """Regression for a6cf7bf89: CarlaPluginLV2 must split oversized blocks to <= negotiated maxBlockLength."""
        cc = self._cc()
        if not cc:
            self.skipTest("C compiler not available")

        root = Path(__file__).resolve().parents[2]
        lv2_uri = "urn:franca:test:bounded-block"
        lv2_c = r"""
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

typedef void* LV2_Handle;
typedef struct { const char* URI; void* data; } LV2_Feature;
typedef struct LV2_Descriptor {
    const char* URI;
    LV2_Handle (*instantiate)(const struct LV2_Descriptor*, double, const char*, const LV2_Feature* const*);
    void (*connect_port)(LV2_Handle, uint32_t, void*);
    void (*activate)(LV2_Handle);
    void (*run)(LV2_Handle, uint32_t);
    void (*deactivate)(LV2_Handle);
    void (*cleanup)(LV2_Handle);
    const void* (*extension_data)(const char*);
} LV2_Descriptor;

typedef struct {
    const float* in_l;
    const float* in_r;
    float* out_l;
    float* out_r;
    float* max_seen;
    float* call_count;
    uint32_t max_frames_seen;
    uint32_t calls;
} BoundedPlugin;

static LV2_Handle p_instantiate(const LV2_Descriptor* d, double sr, const char* path, const LV2_Feature* const* f) {
    (void)d; (void)sr; (void)path; (void)f;
    return calloc(1, sizeof(BoundedPlugin));
}

static void p_connect_port(LV2_Handle inst, uint32_t port, void* data) {
    BoundedPlugin* p = (BoundedPlugin*)inst;
    switch (port) {
    case 0: p->in_l = (const float*)data; break;
    case 1: p->in_r = (const float*)data; break;
    case 2: p->out_l = (float*)data; break;
    case 3: p->out_r = (float*)data; break;
    case 4: p->max_seen = (float*)data; break;
    case 5: p->call_count = (float*)data; break;
    default: break;
    }
}

static void p_run(LV2_Handle inst, uint32_t n_samples) {
    BoundedPlugin* p = (BoundedPlugin*)inst;
    if (n_samples > p->max_frames_seen) p->max_frames_seen = n_samples;
    p->calls += 1;
    for (uint32_t i = 0; i < n_samples; ++i) {
        p->out_l[i] = p->in_l[i] * 0.5f + 0.1f;
        p->out_r[i] = p->in_r[i] * 0.25f - 0.05f;
    }
    if (p->max_seen) *p->max_seen = (float)p->max_frames_seen;
    if (p->call_count) *p->call_count = (float)p->calls;
    const char* stats_path = getenv("FRANCA_LV2_STATS_FILE");
    if (stats_path) {
        FILE* f = fopen(stats_path, "w");
        if (f) {
            fprintf(f, "%u %u\n", p->max_frames_seen, p->calls);
            fclose(f);
        }
    }
}

static void p_cleanup(LV2_Handle inst) { free(inst); }

static const LV2_Descriptor kDesc = {
    "urn:franca:test:bounded-block",
    p_instantiate, p_connect_port, NULL, p_run, NULL, p_cleanup, NULL
};

__attribute__((visibility("default")))
const LV2_Descriptor* lv2_descriptor(uint32_t index) {
    return index == 0 ? &kDesc : NULL;
}
"""
        manifest_ttl = """@prefix lv2:  <http://lv2plug.in/ns/lv2core#> .
@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .

<urn:franca:test:bounded-block>
    a lv2:Plugin ;
    lv2:binary <bounded.so> ;
    rdfs:seeAlso <bounded.ttl> .
"""
        plugin_ttl = """@prefix doap: <http://usefulinc.com/ns/doap#> .
@prefix lv2:  <http://lv2plug.in/ns/lv2core#> .
@prefix bufsz: <http://lv2plug.in/ns/ext/buf-size#> .

<urn:franca:test:bounded-block>
    a lv2:Plugin ;
    doap:name "Franca Bounded Block Test" ;
    lv2:requiredFeature bufsz:boundedBlockLength ;
    lv2:port [
        a lv2:AudioPort, lv2:InputPort ;
        lv2:index 0 ; lv2:symbol "in_l" ; lv2:name "In L" ;
    ] , [
        a lv2:AudioPort, lv2:InputPort ;
        lv2:index 1 ; lv2:symbol "in_r" ; lv2:name "In R" ;
    ] , [
        a lv2:AudioPort, lv2:OutputPort ;
        lv2:index 2 ; lv2:symbol "out_l" ; lv2:name "Out L" ;
    ] , [
        a lv2:AudioPort, lv2:OutputPort ;
        lv2:index 3 ; lv2:symbol "out_r" ; lv2:name "Out R" ;
    ] , [
        a lv2:ControlPort, lv2:OutputPort ;
        lv2:index 4 ; lv2:symbol "max_seen" ; lv2:name "Max Seen" ;
        lv2:default 0.0 ; lv2:minimum 0.0 ; lv2:maximum 8192.0 ;
    ] , [
        a lv2:ControlPort, lv2:OutputPort ;
        lv2:index 5 ; lv2:symbol "call_count" ; lv2:name "Call Count" ;
        lv2:default 0.0 ; lv2:minimum 0.0 ; lv2:maximum 100000.0 ;
    ] .
"""
        runner_c = r"""
#include "CarlaNativePlugin.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t g_buf_size = 128;
static NativeTimeInfo g_time_info = {0};
static uint32_t cb_buf_size(NativeHostHandle h) { (void)h; return g_buf_size; }
static double cb_sample_rate(NativeHostHandle h) { (void)h; return 48000.0; }
static bool cb_is_offline(NativeHostHandle h) { (void)h; return true; }
static const NativeTimeInfo* cb_time_info(NativeHostHandle h) { (void)h; return &g_time_info; }
static bool cb_write_midi(NativeHostHandle h, const NativeMidiEvent* e) { (void)h; (void)e; return false; }
static intptr_t cb_disp(NativeHostHandle h, NativeHostDispatcherOpcode c, int32_t i, intptr_t v, void* p, float o) {
    (void)h; (void)c; (void)i; (void)v; (void)p; (void)o; return 0;
}

static const NativeHostDescriptor kHostDesc = {
    .resourceDir = "", .uiName = "",
    .get_buffer_size = cb_buf_size, .get_sample_rate = cb_sample_rate,
    .is_offline = cb_is_offline, .get_time_info = cb_time_info,
    .write_midi_event = cb_write_midi, .dispatcher = cb_disp,
};

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "missing state xml\n"); return 1; }
    const NativePluginDescriptor* rack = carla_get_native_rack_plugin();
    if (!rack) { fprintf(stderr, "no native rack\n"); return 1; }

    /* Instantiate rack at initial buffer size 128 so LV2 plugin negotiates maxBlockLength=128 */
    g_buf_size = 128;
    NativePluginHandle h = rack->instantiate(&kHostDesc);
    if (!h) { fprintf(stderr, "instantiate failed\n"); return 1; }

    rack->set_state(h, argv[1]);
    rack->activate(h);

    /* Now host buffer grows to 512 and calls process() with an uneven 500-frame block */
    g_buf_size = 512;
    rack->dispatcher(h, NATIVE_PLUGIN_OPCODE_BUFFER_SIZE_CHANGED, 0, 512, NULL, 0.0f);

    const uint32_t frames = 500;
    float in0[500], in1[500], out0[500], out1[500];
    for (uint32_t i = 0; i < frames; ++i) {
        in0[i] = (float)(i + 1) / 1000.0f;
        in1[i] = -(float)(i + 1) / 1000.0f;
        out0[i] = 0.0f;
        out1[i] = 0.0f;
    }
    const float* ins[2] = { in0, in1 };
    float* outs[2] = { out0, out1 };
    rack->process(h, (float**)ins, outs, frames, NULL, 0);

    /* Verify every single sample across all split chunks (128+128+128+116) */
    for (uint32_t i = 0; i < frames; ++i) {
        float exp0 = in0[i] * 0.5f + 0.1f;
        float exp1 = in1[i] * 0.25f - 0.05f;
        if (fabsf(out0[i] - exp0) > 1e-4f || fabsf(out1[i] - exp1) > 1e-4f) {
            fprintf(stderr, "frame %u mismatch: expected (%f, %f) got (%f, %f)\n",
                    i, exp0, exp1, out0[i], out1[i]);
            rack->deactivate(h);
            rack->cleanup(h);
            return 1;
        }
    }

    /* Check control outputs reported in saved state XML (max_seen <= 128, call_count >= 4) */
    char* saved = rack->get_state(h);
    if (!saved) { fprintf(stderr, "get_state returned NULL\n"); return 1; }
    printf("%s\n", saved);
    free(saved);

    rack->deactivate(h);
    rack->cleanup(h);
    return 0;
}
"""
        with TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bundle = tmp_path / "bounded.lv2"
            bundle.mkdir()
            (bundle / "manifest.ttl").write_text(manifest_ttl, encoding="utf-8")
            (bundle / "bounded.ttl").write_text(plugin_ttl, encoding="utf-8")
            lv2_src = tmp_path / "bounded.c"
            lv2_src.write_text(lv2_c, encoding="utf-8")
            subprocess.run(
                [cc, "-shared", "-fPIC", str(lv2_src), "-o", str(bundle / "bounded.so")],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

            runner_src = tmp_path / "lv2_block_split_test.c"
            runner_exe = tmp_path / "lv2_block_split_test"
            runner_src.write_text(runner_c, encoding="utf-8")
            subprocess.run(
                [
                    cc,
                    str(runner_src),
                    "-o",
                    str(runner_exe),
                    f"-I{root / 'source' / 'includes'}",
                    f"-I{root / 'source' / 'backend'}",
                    f"-L{BIN}",
                    f"-Wl,-rpath,{BIN}",
                    "-lcarla_standalone2",
                    "-lm",
                ],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

            state_xml = (
                "<?xml version='1.0' encoding='UTF-8'?>\n"
                "<CARLA-PROJECT VERSION='2.6'>\n"
                " <Plugin>\n"
                "  <Info>\n"
                "   <Type>LV2</Type>\n"
                "   <Name>Bounded Block Test</Name>\n"
                f"   <Filename>{bundle}</Filename>\n"
                f"   <Label>{lv2_uri}</Label>\n"
                "  </Info>\n"
                "  <Data><Active>Yes</Active></Data>\n"
                " </Plugin>\n"
                "</CARLA-PROJECT>\n"
            )
            stats_file = tmp_path / "lv2_stats.txt"
            env = environ.copy()
            env["LV2_PATH"] = str(tmp_path)
            env["FRANCA_LV2_STATS_FILE"] = str(stats_file)
            res = subprocess.run(
                [str(runner_exe), state_xml],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=15,
            )
            self.assertEqual(res.returncode, 0, res.stderr or res.stdout)

            self.assertTrue(stats_file.is_file(), "LV2 plugin run() was never invoked")
            max_seen_str, calls_str = stats_file.read_text(encoding="utf-8").strip().split()
            max_seen = int(max_seen_str)
            calls = int(calls_str)
            self.assertGreater(max_seen, 0)
            self.assertLessEqual(max_seen, 128, f"LV2 run() exceeded negotiated maxBlockLength=128: got {max_seen}")
            self.assertGreaterEqual(calls, 4, f"Expected 500 frames split into >=4 chunks of <=128, got {calls} calls")


class DiscoveryTests(TestCase):
    def test_discovery_uses_vst3_bundle_binary(self):
        utils = CDLL(str(BIN / "libcarla_utils.so"))
        discovery_callback = CFUNCTYPE(None, c_void_p, c_void_p, c_char_p)
        cache_callback = CFUNCTYPE(c_bool, c_void_p, c_char_p, c_char_p)
        start = utils.carla_plugin_discovery_start
        start.argtypes = [c_char_p, c_int, c_int, c_char_p, discovery_callback, cache_callback, c_void_p]
        start.restype = c_void_p
        utils.carla_plugin_discovery_idle.argtypes = [c_void_p]
        utils.carla_plugin_discovery_idle.restype = c_bool
        utils.carla_plugin_discovery_stop.argtypes = [c_void_p]
        cached = []

        @discovery_callback
        def ignore_plugin(_context, _info, _key):
            pass

        @cache_callback
        def capture_key(_context, filename, key):
            cached.append((Path(fsdecode(filename)), key))
            return True

        with TemporaryDirectory() as directory:
            bundle = Path(directory) / "Gain.vst3"
            for platform, suffix, binary_type in ((machine() + "-linux", ".so", BINARY_NATIVE),
                                                  ("x86_64-win", ".vst3", BINARY_WIN64)):
                binary = bundle / "Contents" / platform / ("Gain" + suffix)
                binary.parent.mkdir(parents=True)
                for contents in (b"old", b"updated"):
                    binary.write_bytes(contents)
                    handle = start(fsencode(BIN / "carla-discovery-native"), binary_type, PLUGIN_VST3,
                                   fsencode(directory), ignore_plugin, capture_key, None)
                    self.assertTrue(handle)
                    try:
                        self.assertFalse(utils.carla_plugin_discovery_idle(handle))
                    finally:
                        utils.carla_plugin_discovery_stop(handle)

        self.assertEqual([path for path, _ in cached], [bundle] * 4)
        self.assertEqual(len({key for _, key in cached}), 4)


if __name__ == "__main__":
    main()
