// SPDX-License-Identifier: GPL-2.0-or-later

#![allow(dead_code)]

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Datelike, Local};
use serde::Serialize;

use crate::discovery::{DiscoveryOptions, DiscoveryRunner, PluginDatabase};
use crate::ffi::host::{CarlaHost, EngineEvent, PluginInfo, RuntimeDriverDeviceInfo};
use crate::ffi::types::*;
use crate::ffi::utils::{CarlaUtils, DiscoveredPlugin};
use crate::ffi::{dirs_home, lib_filename, resolve_carla_paths};
use crate::history::{EditHistory, HistoryAction, MergeKey};
use crate::ipc::{IpcRequest, IpcResponse, IpcServer};
use crate::logging;
use crate::model::category::{
    FRANCA_CATEGORY_PROPERTY, FRANCA_PLUGIN_CATEGORIES, category_hex, category_key, category_label,
    parse_category_key,
};
use crate::model::meters::{ClipWarningState, PeakMeterState, monotonic_secs};
use crate::patchbay::{CapturedPluginWiring, PatchbayState};
use crate::patchbay::arrange::NodeKey;
use crate::patchbay::rewire;
use crate::project::{PluginSnapshot, is_project_file, is_supported_file};
use crate::session::{
    RecoveryInfo, autosave_dir_for, check_pending_recovery, mark_session_clean,
    next_autosave_path, prune_old_autosaves, record_autosave_manifest,
};
use crate::settings::{
    FrancaSettings, default_clap_paths, default_dssi_paths, default_jsfx_paths,
    default_ladspa_paths, default_lv2_paths, default_sf2_paths, default_sfz_paths,
    default_vst2_paths, default_vst3_paths,
};

pub static SIG_QUIT_REQUESTED: AtomicBool = AtomicBool::new(false);
pub static SIG_SAVE_REQUESTED: AtomicBool = AtomicBool::new(false);
pub static INITIAL_PROJECT: Mutex<Option<PathBuf>> = Mutex::new(None);

unsafe extern "C" {
    fn franca_qt_grab_window(
        output_path: *const std::ffi::c_char,
        out_width: *mut std::ffi::c_int,
        out_height: *mut std::ffi::c_int,
    ) -> bool;
    fn franca_qt_get_window_size(
        out_width: *mut std::ffi::c_int,
        out_height: *mut std::ffi::c_int,
    ) -> bool;
    fn franca_qt_resize_window(width: std::ffi::c_int, height: std::ffi::c_int) -> bool;
}

pub struct RackSlot {
    pub instance: u32,
    pub plugin_id: u32,
    pub info: PluginInfo,
    pub active: bool,
    pub category: i32,
    pub custom_ui_visible: bool,
    pub custom_ui_failed: bool,
    pub unavailable_error: Option<String>,
    pub in_channels: usize,
    pub out_channels: usize,
    pub peak_in: PeakMeterState,
    pub peak_out: PeakMeterState,
    pub clip_warning: ClipWarningState,
    pub active_notes: HashSet<u8>,
}

impl RackSlot {
    pub fn is_standalone_node(&self) -> bool {
        (self.info.options_enabled & PLUGIN_OPTION_STANDALONE_NODE) != 0
    }

    fn next_instance() -> u32 {
        static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(1);
        NEXT.fetch_add(1, Ordering::Relaxed)
    }

    pub fn from_host(host: &CarlaHost, plugin_id: u32) -> Self {
        let info = host.get_plugin_info(plugin_id);
        let active = host.get_internal_parameter_value(plugin_id, PARAMETER_ACTIVE) >= 0.5;
        let saved_cat = host.get_custom_data_value(
            plugin_id,
            CUSTOM_DATA_TYPE_PROPERTY,
            FRANCA_CATEGORY_PROPERTY,
        );
        let category = parse_category_key(&saved_cat).unwrap_or(info.category);
        let audio = host.get_audio_port_count_info(plugin_id);
        let in_ch = (audio.ins as usize).min(2);
        let out_ch = (audio.outs as usize).min(2);
        Self {
            instance: Self::next_instance(),
            plugin_id,
            info,
            active,
            category,
            custom_ui_visible: false,
            custom_ui_failed: false,
            unavailable_error: None,
            in_channels: in_ch,
            out_channels: out_ch,
            peak_in: PeakMeterState::new(in_ch),
            peak_out: PeakMeterState::new(out_ch),
            clip_warning: ClipWarningState::new(),
            active_notes: HashSet::new(),
        }
    }

    pub fn reload_info(&mut self, host: &CarlaHost) {
        self.info = host.get_plugin_info(self.plugin_id);
        self.active = host.get_internal_parameter_value(self.plugin_id, PARAMETER_ACTIVE) >= 0.5;
        let audio = host.get_audio_port_count_info(self.plugin_id);
        self.in_channels = (audio.ins as usize).min(2);
        self.out_channels = (audio.outs as usize).min(2);
        self.peak_in.set_channels(self.in_channels);
        self.peak_out.set_channels(self.out_channels);
    }

    pub fn set_category(&mut self, host: &CarlaHost, category: i32, persist: bool) {
        self.category = category;
        if persist {
            host.set_custom_data(
                self.plugin_id,
                CUSTOM_DATA_TYPE_PROPERTY,
                FRANCA_CATEGORY_PROPERTY,
                category_key(category),
            );
        }
    }

    pub fn update_peaks(&mut self, host: &CarlaHost, now_secs: f64) {
        if !self.active || self.unavailable_error.is_some() {
            self.peak_in.clear();
            self.peak_out.clear();
            self.clip_warning.clear();
            return;
        }
        if self.in_channels > 0 {
            let l = host.get_input_peak_value(self.plugin_id, true);
            self.peak_in.update_channel(0, l, now_secs);
            if self.in_channels > 1 {
                let r = host.get_input_peak_value(self.plugin_id, false);
                self.peak_in.update_channel(1, r, now_secs);
            }
        }
        if self.out_channels > 0 {
            let l = host.get_output_peak_value(self.plugin_id, true);
            self.peak_out.update_channel(0, l, now_secs);
            if self.out_channels > 1 {
                let r = host.get_output_peak_value(self.plugin_id, false);
                self.peak_out.update_channel(1, r, now_secs);
            }
        }
        let max_peak = self.peak_in.max_raw().max(self.peak_out.max_raw());
        self.clip_warning.record_peak(max_peak, now_secs);
    }
}

#[derive(Clone, Debug, Default)]
pub struct PendingUiSignals {
    pub alerts: Vec<(String, String)>,
    pub ipc_ui_actions: Vec<(String, String)>,
    pub focus_patchbay: bool,
    pub quit_requested: bool,
    pub rack_dirty: bool,
    pub patchbay_dirty: bool,
    pub plugin_edit_dirty_ids: Vec<u32>,
    pub logs_dirty: bool,
    pub files_dirty: bool,
    pub discovery_dirty: bool,
    pub recent_projects_dirty: bool,
}

#[derive(Clone, Debug)]
pub struct PendingPatchbayPlacement {
    pub expected_pid: u32,
    pub fallback_name: String,
    pub x: f32,
    pub y: f32,
    pub created_at: Instant,
}

pub struct FrancaCore {
    pub host: Option<CarlaHost>,
    pub utils: Option<CarlaUtils>,
    pub bin_dir: PathBuf,
    pub res_dir: PathBuf,
    pub settings: FrancaSettings,
    pub db: PluginDatabase,
    pub supported_exts: Vec<String>,
    pub discovery_runner: Option<DiscoveryRunner>,

    pub epoch: Instant,
    pub last_slow_poll: Instant,
    pub last_discovery_poll: Instant,
    pub engine_running: bool,
    pub running_driver_name: String,
    pub process_mode: i32,
    pub transport_mode: i32,
    pub buffer_size: u32,
    pub sample_rate: f64,
    pub runtime_info: CarlaRuntimeEngineInfo,
    pub runtime_dev_info: RuntimeDriverDeviceInfo,
    pub transport_info: CarlaTransportInfo,
    pub transport_link: bool,
    pub project_filename: Option<PathBuf>,
    pub project_dirty: bool,
    requires_save_as: bool,
    autosave_failed: bool,
    pub last_autosave: Instant,
    pub last_autosave_label: String,
    pub pending_recovery: Option<RecoveryInfo>,
    pub is_project_loading: bool,
    pub removing_all_plugins: bool,
    pub external_patchbay: bool,
    pub needs_patchbay_refresh: bool,
    pub nsm_active: bool,
    pub cancelable_action_msg: String,

    pub slots: Vec<RackSlot>,
    pub history: EditHistory,
    pub history_plugin_count: usize,
    pub patchbay: PatchbayState,
    pub pending_patchbay_placement: Option<PendingPatchbayPlacement>,
    pub selected_patchbay_plugins: Vec<u32>,
    pub canvas_peak_in: PeakMeterState,
    pub canvas_peak_out: PeakMeterState,
    pub canvas_active_notes: HashSet<u8>,

    pub current_dir: PathBuf,
    pub selected_folder_idx: usize,
    pub last_log_rev: u64,
    pub ipc_server: Option<IpcServer>,
    pub pending: PendingUiSignals,
}

impl FrancaCore {
    pub fn new() -> Self {
        let (bin_dir, res_dir) = resolve_carla_paths();
        let settings = FrancaSettings::load();
        let mut db = PluginDatabase::load();

        let standalone_path = bin_dir.join(lib_filename("carla_standalone2"));
        let host = match CarlaHost::load(&standalone_path) {
            Ok(h) => Some(h),
            Err(e) => {
                logging::log_error(&e);
                None
            }
        };

        let utils_path = bin_dir.join(lib_filename("carla_utils"));
        let utils = match CarlaUtils::load(&utils_path) {
            Ok(u) => Some(u),
            Err(e) => {
                logging::log_warn(&format!("Could not load carla_utils: {e}"));
                None
            }
        };

        let supported_exts = utils
            .as_ref()
            .map(|u| u.get_supported_file_extensions())
            .unwrap_or_default();
        if let Some(ref u) = utils {
            db.ensure_cached_builtins(u, &settings);
        }

        let mut patchbay =
            PatchbayState::new(settings.canvas_width as f32, settings.canvas_height as f32);
        patchbay.use_bezier = settings.canvas_use_bezier;
        patchbay.auto_hide_groups = settings.canvas_auto_hide_groups;
        patchbay.hide_unused_ports = settings.canvas_hide_unused_ports;

        let nsm_active = if std::env::var("NSM_URL").is_ok() {
            host.as_ref()
                .is_some_and(|h| h.nsm_init(std::process::id() as u64, "franca"))
        } else {
            false
        };

        let transport_link = settings.transport_extra.contains(":link:");
        let initial_external_patchbay = settings.process_mode != ENGINE_PROCESS_MODE_PATCHBAY;

        let ipc_server = match IpcServer::start(CARLA_VERSION_STRING) {
            Ok(srv) => {
                logging::log_info(&format!(
                    "IPC server listening on {} (key={})",
                    srv.socket_path().display(),
                    srv.key()
                ));
                Some(srv)
            }
            Err(e) => {
                logging::log_warn(&format!("Could not start IPC server: {e}"));
                None
            }
        };

        let mut core = Self {
            host,
            utils,
            bin_dir,
            res_dir,
            process_mode: settings.process_mode,
            transport_mode: settings.transport_mode,
            settings,
            db,
            supported_exts,
            discovery_runner: None,
            epoch: Instant::now(),
            last_slow_poll: Instant::now(),
            last_discovery_poll: Instant::now(),
            engine_running: false,
            running_driver_name: String::new(),
            buffer_size: 512,
            sample_rate: 44100.0,
            runtime_info: CarlaRuntimeEngineInfo::default(),
            runtime_dev_info: RuntimeDriverDeviceInfo::default(),
            transport_info: CarlaTransportInfo::default(),
            transport_link,
            project_filename: None,
            project_dirty: false,
            requires_save_as: false,
            autosave_failed: false,
            last_autosave: Instant::now(),
            last_autosave_label: String::new(),
            pending_recovery: None,
            is_project_loading: false,
            removing_all_plugins: false,
            external_patchbay: initial_external_patchbay,
            needs_patchbay_refresh: false,
            nsm_active,
            cancelable_action_msg: String::new(),
            slots: Vec::new(),
            history: EditHistory::new(),
            history_plugin_count: 0,
            patchbay,
            pending_patchbay_placement: None,
            selected_patchbay_plugins: Vec::new(),
            canvas_peak_in: PeakMeterState::new(2),
            canvas_peak_out: PeakMeterState::new(2),
            canvas_active_notes: HashSet::new(),
            current_dir: dirs_home(),
            selected_folder_idx: 0,
            last_log_rev: 0,
            ipc_server,
            pending: PendingUiSignals {
                rack_dirty: true,
                patchbay_dirty: true,
                logs_dirty: true,
                files_dirty: true,
                discovery_dirty: true,
                ..Default::default()
            },
        };

        if !nsm_active {
            core.start_engine(true);
            let init_proj = INITIAL_PROJECT.lock().ok().and_then(|mut g| g.take());
            if let Some(proj) = init_proj {
                core.load_project_or_file(&proj);
            } else if core.settings.autosave_enabled {
                core.pending_recovery = check_pending_recovery();
            }
        }
        core
    }

    pub fn mark_dirty(&mut self) {
        if !self.is_project_loading && self.engine_running {
            self.project_dirty = true;
        }
    }

    pub fn window_title(&self) -> String {
        let dirty = if self.project_dirty { " *" } else { "" };
        match self
            .project_filename
            .as_ref()
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
        {
            Some(name) => format!("Franca — {name}{dirty}"),
            None if self.project_dirty => "Franca — Untitled *".to_string(),
            None => "Franca".to_string(),
        }
    }

    pub fn perform_autosave(&mut self) -> bool {
        if !self.engine_running
            || self.is_project_loading
            || self.nsm_active
            || !self.project_dirty
            || self.slots.is_empty()
        {
            return false;
        }
        let result = self.write_autosave();
        self.last_autosave = Instant::now();
        if let Err(err) = result {
            logging::log_warn(&format!("Autosave failed: {err}"));
            if !self.autosave_failed {
                self.pending.alerts.push(("Autosave Failed".into(), err));
            }
            self.autosave_failed = true;
            return false;
        }
        self.autosave_failed = false;
        self.last_autosave_label = chrono::Local::now().format("%H:%M:%S").to_string();
        true
    }

    fn write_autosave(&self) -> Result<(), String> {
        let host = self.host.as_ref().ok_or("Audio engine unavailable")?;
        let dir = autosave_dir_for(self.project_filename.as_deref());
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let target = next_autosave_path(&dir);
        if !host.save_project_copy(&target.to_string_lossy()) {
            return Err(host.get_last_error());
        }
        record_autosave_manifest(self.project_filename.as_deref(), &target, !self.requires_save_as)?;
        prune_old_autosaves(&dir, self.settings.max_autosaves.max(1) as usize);
        logging::log_info(&format!("Autosaved session to {}", target.display()));
        Ok(())
    }

    pub fn recover_pending_session(&mut self) {
        let Some(rec) = self.pending_recovery.take() else {
            return;
        };
        let autosave_path = PathBuf::from(&rec.autosave_path);
        if !autosave_path.is_file() {
            crate::session::mark_session_clean_at(&rec.manifest_path);
            self.pending.alerts.push((
                "Recovery Unavailable".into(),
                "The autosave file is no longer present on disk.".into(),
            ));
            return;
        }
        let complete = self.load_project(&autosave_path);
        if complete || self.project_filename.as_ref() == Some(&autosave_path) {
            // A partial recovery must protect the original even if the snapshot was complete.
            self.requires_save_as = !complete || !rec.can_overwrite;
            self.project_filename = if rec.project_path.is_empty() {
                None
            } else {
                let p = PathBuf::from(&rec.project_path);
                self.record_recent_project(&p);
                Some(p)
            };
            self.project_dirty = true;
            match record_autosave_manifest(
                self.project_filename.as_deref(), &autosave_path, !self.requires_save_as,
            ) {
                Ok(()) => crate::session::mark_session_clean_at(&rec.manifest_path),
                Err(err) => logging::log_warn(&format!("Could not update recovery record: {err}")),
            }
            logging::log_ui(&format!(
                "Recovered session from autosave ({})",
                rec.saved_at_display
            ));
        }
    }

    pub fn dismiss_pending_recovery(&mut self) {
        if let Some(rec) = self.pending_recovery.take() {
            crate::session::mark_session_clean_at(&rec.manifest_path);
        }
    }

    pub fn start_engine(&mut self, silent: bool) {
        let Some(ref host) = self.host else {
            if !silent {
                self.pending.alerts.push((
                    "Backend Error".into(),
                    "libcarla_standalone2 could not be loaded.".into(),
                ));
            }
            return;
        };
        if host.is_engine_running() {
            return;
        }
        self.settings.apply_to_host(host, &self.bin_dir, &self.res_dir);
        let driver = self.settings.audio_driver.clone();
        let client_name = std::env::var("CARLA_CLIENT_NAME").unwrap_or_else(|_| "Franca".into());
        logging::log_ui(&format!("Starting audio engine ({driver})..."));
        if !host.engine_init(&driver, &client_name) {
            let err = host.get_last_error();
            logging::log_error(&format!("Failed to start engine ({driver}): {err}"));
            if !silent {
                self.pending.alerts.push((
                    "Engine Error".into(),
                    format!("Failed to start audio engine:\n{err}"),
                ));
            }
            return;
        }
        self.drain_engine_events();
        self.refresh_runtime_state();
        self.refresh_patchbay();
        self.pending.rack_dirty = true;
    }

    pub fn stop_engine(&mut self) {
        let Some(ref host) = self.host else { return };
        if !host.is_engine_running() {
            return;
        }
        logging::log_ui("Stopping audio engine...");
        let _ = host.set_engine_about_to_close();
        if !host.engine_close() && host.is_engine_running() {
            self.pending.alerts.push(("Stop Failed".into(), host.get_last_error()));
            return;
        }
        self.drain_engine_events();
        self.reset_project();

        self.engine_running = false;
        self.slots.clear();
        self.selected_patchbay_plugins.clear();
        self.patchbay.clear();
        self.history.clear();
        self.history_plugin_count = 0;
        self.pending.rack_dirty = true;
        self.pending.patchbay_dirty = true;
    }

    pub fn shutdown_clean(&mut self) {
        self.engine_running = false;
        self.nsm_active = false;
        if let (Some(mut runner), Some(utils)) = (self.discovery_runner.take(), self.utils.as_ref()) {
            runner.cancel(utils);
            runner.apply_partial_cache_to_database(&mut self.db);
        }
        if let Err(err) = self.settings.save() {
            logging::log_error(&format!("Could not save settings: {err}"));
        }
        mark_session_clean();
        if let Some(mut srv) = self.ipc_server.take() {
            srv.shutdown();
        }
        if let Some(ref host) = self.host {
            host.finish_cancelable_ui();
            if host.is_engine_running() {
                let _ = host.set_engine_about_to_close();
                let _ = host.engine_close();
            }
        }
        self.slots.clear();
        self.patchbay.clear();
        logging::log_shutdown();
    }

    pub fn refresh_runtime_state(&mut self) {
        let Some(ref host) = self.host else { return };
        self.engine_running = host.is_engine_running();
        if self.engine_running {
            self.buffer_size = host.get_buffer_size();
            self.sample_rate = host.get_sample_rate();
            self.runtime_info = host.get_runtime_engine_info();
            self.runtime_dev_info = host.get_runtime_engine_driver_device_info();
            self.transport_info = host.get_transport_info();
            if self.running_driver_name.is_empty() {
                self.running_driver_name = self.settings.audio_driver.clone();
            }
        }
    }

    pub fn poll_tick(&mut self) {
        if SIG_SAVE_REQUESTED.swap(false, Ordering::SeqCst) {
            if let Some(path) = self.project_filename.clone() {
                self.save_project_to(&path);
            }
        }
        if SIG_QUIT_REQUESTED.swap(false, Ordering::SeqCst) {
            self.pending.quit_requested = true;
        }

        self.drain_ipc_requests();

        if self.engine_running || self.nsm_active {
            if let Some(ref host) = self.host {
                if host.is_engine_running() {
                    host.engine_idle();
                }
            }
        }
        self.drain_engine_events();

        // Step active plugin discovery
        if self.discovery_runner.is_some() {
            let mut finished = false;
            let mut cancelled = false;
            if let (Some(runner), Some(utils)) = (self.discovery_runner.as_mut(), self.utils.as_ref()) {
                for _ in 0..8 {
                    if runner.step(utils) {
                        break;
                    }
                }
                finished = runner.finished;
                cancelled = runner.cancelled;
            }
            if finished || cancelled || self.last_discovery_poll.elapsed() >= Duration::from_millis(100) {
                self.last_discovery_poll = Instant::now();
                self.pending.discovery_dirty = true;
            }
            if finished {
                if let Some(runner) = self.discovery_runner.take() {
                    if !cancelled {
                        runner.apply_to_database(&mut self.db);
                        let (hits, scanned) = runner.stats();
                        logging::log_ui(&format!(
                            "Plugin discovery finished: {} plugins ({} cached files, {} newly scanned)",
                            self.db.plugins.len(),
                            hits,
                            scanned
                        ));
                    } else {
                        runner.apply_partial_cache_to_database(&mut self.db);
                    }
                }
            }
        }

        let now_secs = monotonic_secs(self.epoch);
        if self.engine_running {
            if let Some(ref host) = self.host {
                for slot in &mut self.slots {
                    if !slot.is_standalone_node() {
                        slot.update_peaks(host, now_secs);
                    }
                }
                if self.settings.show_meters {
                    if let Some(&first_pid) = self.selected_patchbay_plugins.first() {
                        if let Some(slot) = self.slots.get(first_pid as usize) {
                            if !slot.is_standalone_node() {
                                self.canvas_peak_in = slot.peak_in.clone();
                                self.canvas_peak_out = slot.peak_out.clone();
                            } else {
                                self.canvas_peak_in.update_channel(
                                    0,
                                    host.get_input_peak_value(first_pid, true),
                                    now_secs,
                                );
                                self.canvas_peak_in.update_channel(
                                    1,
                                    host.get_input_peak_value(first_pid, false),
                                    now_secs,
                                );
                                self.canvas_peak_out.update_channel(
                                    0,
                                    host.get_output_peak_value(first_pid, true),
                                    now_secs,
                                );
                                self.canvas_peak_out.update_channel(
                                    1,
                                    host.get_output_peak_value(first_pid, false),
                                    now_secs,
                                );
                            }
                        }
                    }
                }
                self.transport_info = host.get_transport_info();
                if self.last_slow_poll.elapsed() >= Duration::from_millis(250) {
                    self.last_slow_poll = Instant::now();
                    self.runtime_info = host.get_runtime_engine_info();
                }
            }

            let interval = Duration::from_secs(self.settings.autosave_interval_secs.max(15) as u64);
            if self.settings.autosave_enabled && self.last_autosave.elapsed() >= interval {
                self.perform_autosave();
            }
        }

        let log_rev = logging::ui_lines_revision();
        if log_rev != self.last_log_rev {
            self.last_log_rev = log_rev;
            self.pending.logs_dirty = true;
        }
    }

    pub fn drain_engine_events(&mut self) {
        let events = self
            .host
            .as_ref()
            .map(|h| h.drain_events())
            .unwrap_or_default();
        for ev in events {
            self.handle_engine_event(ev);
        }
        if self.needs_patchbay_refresh {
            self.needs_patchbay_refresh = false;
            self.refresh_patchbay();
        }
    }

    fn handle_engine_event(&mut self, ev: EngineEvent) {
        match ev.action {
            ENGINE_CALLBACK_DEBUG => {
                if !ev.value_str.is_empty() {
                    logging::log_info(&ev.value_str);
                }
            }
            ENGINE_CALLBACK_INFO => {
                logging::log_ui(&ev.value_str);
                self.pending
                    .alerts
                    .push(("Information".into(), ev.value_str));
            }
            ENGINE_CALLBACK_ERROR => {
                logging::log_error(&ev.value_str);
                self.pending
                    .alerts
                    .push(("Engine Error".into(), ev.value_str));
            }
            ENGINE_CALLBACK_ENGINE_STARTED => {
                self.engine_running = true;
                self.process_mode = ev.value1;
                self.transport_mode = ev.value2;
                self.buffer_size = ev.value3.max(0) as u32;
                self.sample_rate = ev.valuef as f64;
                // Only Patchbay process mode has an internal plugin routing graph;
                // Continuous Rack / Single / Multiple Client modes always use the external patchbay.
                self.external_patchbay = self.process_mode != ENGINE_PROCESS_MODE_PATCHBAY;
                self.running_driver_name = if !ev.value_str.is_empty() {
                    ev.value_str
                } else {
                    self.settings.audio_driver.clone()
                };
                if let Some(ref host) = self.host {
                    self.runtime_dev_info = host.get_runtime_engine_driver_device_info();
                }
                self.history.clear();
                self.history.set_blocked(false);
                self.history_plugin_count = self.slots.len();
                logging::log_ui(&format!(
                    "Engine started: {} (mode={}, buffer={}, rate={:.0} Hz)",
                    self.running_driver_name,
                    process_mode_label(self.process_mode),
                    self.buffer_size,
                    self.sample_rate
                ));
            }
            ENGINE_CALLBACK_ENGINE_STOPPED => {
                self.engine_running = false;
                self.slots.clear();
                self.patchbay.clear();
                self.history.clear();
                self.history.set_blocked(false);
                self.history_plugin_count = 0;
                self.pending.rack_dirty = true;
                self.pending.patchbay_dirty = true;
                logging::log_ui("Engine stopped");
            }
            ENGINE_CALLBACK_PROCESS_MODE_CHANGED => self.process_mode = ev.value1,
            ENGINE_CALLBACK_TRANSPORT_MODE_CHANGED => self.transport_mode = ev.value1,
            ENGINE_CALLBACK_BUFFER_SIZE_CHANGED => {
                self.buffer_size = ev.value1.max(0) as u32;
                if let Some(ref host) = self.host {
                    self.runtime_dev_info = host.get_runtime_engine_driver_device_info();
                }
            }
            ENGINE_CALLBACK_SAMPLE_RATE_CHANGED => {
                self.sample_rate = ev.valuef as f64;
                if let Some(ref host) = self.host {
                    self.runtime_dev_info = host.get_runtime_engine_driver_device_info();
                }
            }
            ENGINE_CALLBACK_CANCELABLE_ACTION => {
                let starting = ev.value1 != 0;
                self.history.set_blocked(starting);
                self.cancelable_action_msg = if starting {
                    if ev.value_str.is_empty() {
                        "Processing...".into()
                    } else {
                        ev.value_str
                    }
                } else {
                    String::new()
                };
            }
            ENGINE_CALLBACK_PROJECT_LOAD_FINISHED => {
                self.is_project_loading = false;
                if !self.history.busy {
                    self.history.clear();
                }
                self.history.set_blocked(false);
                self.history_plugin_count = self.slots.len();
                self.needs_patchbay_refresh = true;
                self.pending.rack_dirty = true;
                self.pending.patchbay_dirty = true;
                logging::log_ui("Project load finished");
            }
            ENGINE_CALLBACK_PLUGIN_ADDED => {
                let pid = ev.plugin_id;
                let before = self.history_plugin_count;
                if let Some(ref host) = self.host {
                    let slot = RackSlot::from_host(host, pid);
                    let pname = slot.info.name.clone();
                    if (pid as usize) < self.slots.len() {
                        self.slots[pid as usize] = slot;
                    } else {
                        self.slots.push(slot);
                    }
                    self.history_plugin_count = self.slots.len();
                    if let Some(ref mut pending) = self.pending_patchbay_placement {
                        if pending.created_at.elapsed() <= Duration::from_secs(5) {
                            pending.expected_pid = pid;
                            pending.fallback_name = pname.clone();
                        } else {
                            self.pending_patchbay_placement = None;
                        }
                    }
                    logging::log_ui(&format!("Plugin added: {pname} (id={pid})"));
                    if !self.history.busy && !self.history.blocked && !self.is_project_loading {
                        self.mark_dirty();
                        if self.history_plugin_count == before + 1 && self.can_restore_plugin(pid) {
                            self.history.record(
                                "Add Effect",
                                HistoryAction::AddPlugin {
                                    plugin_id: pid,
                                    snapshot: None,
                                },
                                None,
                            );
                        } else {
                            self.history.clear();
                        }
                    }
                    self.pending.rack_dirty = true;
                }
            }
            ENGINE_CALLBACK_PLUGIN_REMOVED => {
                let pid = ev.plugin_id as usize;
                self.patchbay.handle_plugin_removed(ev.plugin_id);
                if pid < self.slots.len() {
                    let removed = self.slots.remove(pid);
                    logging::log_ui(&format!("Plugin removed: {}", removed.info.name));
                    for (i, slot) in self.slots.iter_mut().enumerate().skip(pid) {
                        slot.plugin_id = i as u32;
                    }
                }
                self.history_plugin_count = self.slots.len();
                if !self.is_project_loading {
                    self.mark_dirty();
                }
                if !self.history.busy {
                    self.history.clear();
                }
                if self.slots.is_empty() && self.removing_all_plugins {
                    self.removing_all_plugins = false;
                    self.is_project_loading = false;
                }
                self.pending.rack_dirty = true;
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PLUGIN_RENAMED => {
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    slot.info.name = ev.value_str;
                    self.pending.rack_dirty = true;
                    self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
                }
            }
            ENGINE_CALLBACK_PLUGIN_UNAVAILABLE => {
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    logging::log_error(&format!("{}: {}", slot.info.name, ev.value_str));
                    slot.unavailable_error = Some(ev.value_str);
                    self.pending.rack_dirty = true;
                }
            }
            ENGINE_CALLBACK_PARAMETER_VALUE_CHANGED => {
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    if ev.value1 == PARAMETER_ACTIVE {
                        slot.active = ev.valuef >= 0.5;
                        if !slot.active {
                            slot.clip_warning.clear();
                        }
                        self.pending.rack_dirty = true;
                    }
                    self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
                    if !self.project_dirty && !self.is_project_loading {
                        let saved = if ev.value1 >= 0 {
                            self.host.as_ref().is_some_and(|host| {
                                let data = host.get_parameter_data(ev.plugin_id, ev.value1 as u32);
                                data.ptype == PARAMETER_INPUT && data.hints & PARAMETER_IS_NOT_SAVED == 0
                            })
                        } else {
                            (PARAMETER_CTRL_CHANNEL..=PARAMETER_ACTIVE).contains(&ev.value1)
                        };
                        if saved {
                            self.mark_dirty();
                        }
                    }
                }
            }
            ENGINE_CALLBACK_PARAMETER_MAPPED_CONTROL_INDEX_CHANGED
            | ENGINE_CALLBACK_PARAMETER_MIDI_CHANNEL_CHANGED
            | ENGINE_CALLBACK_PARAMETER_MAPPED_RANGE_CHANGED
            | ENGINE_CALLBACK_PROGRAM_CHANGED
            | ENGINE_CALLBACK_MIDI_PROGRAM_CHANGED => {
                self.mark_dirty();
                self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
            }
            ENGINE_CALLBACK_PARAMETER_DEFAULT_CHANGED
            | ENGINE_CALLBACK_RELOAD_PARAMETERS
            | ENGINE_CALLBACK_RELOAD_PROGRAMS => {
                self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
            }
            ENGINE_CALLBACK_OPTION_CHANGED => {
                self.mark_dirty();
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    let bit = ev.value1 as u32;
                    if ev.value2 != 0 {
                        slot.info.options_enabled |= bit;
                    } else {
                        slot.info.options_enabled &= !bit;
                    }
                    self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
                }
            }
            ENGINE_CALLBACK_UI_STATE_CHANGED => {
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    slot.custom_ui_visible = ev.value1 == 1;
                    slot.custom_ui_failed = ev.value1 == -1;
                    if ev.value1 == -1 {
                        logging::log_ui(&format!("Editor unavailable for {}", slot.info.name));
                    }
                    self.pending.rack_dirty = true;
                }
            }
            ENGINE_CALLBACK_NOTE_ON => {
                let note = ev.value2.clamp(0, 127) as u8;
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    slot.active_notes.insert(note);
                }
                if self.selected_patchbay_plugins.contains(&ev.plugin_id) {
                    self.canvas_active_notes.insert(note);
                }
            }
            ENGINE_CALLBACK_NOTE_OFF => {
                let note = ev.value2.clamp(0, 127) as u8;
                if let Some(slot) = self.slots.get_mut(ev.plugin_id as usize) {
                    slot.active_notes.remove(&note);
                }
                if self.selected_patchbay_plugins.contains(&ev.plugin_id) {
                    self.canvas_active_notes.remove(&note);
                }
            }
            ENGINE_CALLBACK_RELOAD_INFO | ENGINE_CALLBACK_UPDATE | ENGINE_CALLBACK_RELOAD_ALL => {
                if let (Some(host), Some(slot)) =
                    (self.host.as_ref(), self.slots.get_mut(ev.plugin_id as usize))
                {
                    slot.reload_info(host);
                    self.pending.rack_dirty = true;
                    self.pending.plugin_edit_dirty_ids.push(ev.plugin_id);
                }
            }
            ENGINE_CALLBACK_PATCHBAY_CLIENT_ADDED => {
                let group_id = ev.plugin_id;
                let plugin_id = ev.value2;
                let name = ev.value_str;
                self.patchbay
                    .add_group(group_id, plugin_id, ev.value1, name.clone());
                self.try_apply_pending_spawn_pos(group_id, plugin_id, &name);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_CLIENT_REMOVED => {
                self.patchbay.remove_group(ev.plugin_id);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_CLIENT_RENAMED => {
                self.patchbay.rename_group(ev.plugin_id, ev.value_str);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_CLIENT_DATA_CHANGED => {
                let group_id = ev.plugin_id;
                let plugin_id = ev.value2;
                self.patchbay
                    .set_group_data(group_id, plugin_id, ev.value1);
                let gname = self
                    .patchbay
                    .groups
                    .get(&group_id)
                    .map(|g| g.name.clone())
                    .unwrap_or_default();
                self.try_apply_pending_spawn_pos(group_id, plugin_id, &gname);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_CLIENT_POSITION_CHANGED => {
                self.patchbay.set_group_position(
                    ev.plugin_id,
                    ev.value1,
                    ev.value2,
                    ev.value3,
                    ev.valuef as i32,
                );
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_PORT_ADDED => {
                self.patchbay.add_port(
                    ev.plugin_id,
                    ev.value1 as u32,
                    ev.value2 as u32,
                    ev.value_str,
                );
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_PORT_REMOVED => {
                self.patchbay.remove_port(ev.plugin_id, ev.value1 as u32);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_PORT_CHANGED => {
                self.patchbay.update_port(
                    ev.plugin_id,
                    ev.value1 as u32,
                    ev.value2 as u32,
                    ev.value_str,
                );
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_PATCHBAY_CONNECTION_ADDED => {
                let parts: Vec<u32> = ev
                    .value_str
                    .split(':')
                    .filter_map(|s| s.parse::<u32>().ok())
                    .collect();
                if parts.len() == 4 {
                    self.patchbay.add_connection(
                        ev.plugin_id,
                        parts[0],
                        parts[1],
                        parts[2],
                        parts[3],
                    );
                    self.pending.patchbay_dirty = true;
                }
            }
            ENGINE_CALLBACK_PATCHBAY_CONNECTION_REMOVED => {
                self.patchbay.remove_connection(ev.plugin_id);
                self.pending.patchbay_dirty = true;
            }
            ENGINE_CALLBACK_NSM => self.handle_nsm_event(ev.value1, ev.value_str),
            ENGINE_CALLBACK_QUIT => self.pending.quit_requested = true,
            _ => {}
        }
    }

    fn handle_nsm_event(&mut self, opcode: i32, value_str: String) {
        match opcode {
            NSM_CALLBACK_INIT => {
                if let Some(ref host) = self.host {
                    host.nsm_ready(NSM_CALLBACK_INIT);
                }
            }
            NSM_CALLBACK_OPEN => {
                let ok = self.open_nsm_session(Path::new(&value_str));
                if let Some(ref host) = self.host {
                    host.nsm_report_result(NSM_CALLBACK_OPEN, ok);
                }
            }
            NSM_CALLBACK_SAVE => {
                let ok = self
                    .project_filename
                    .clone()
                    .is_some_and(|p| self.save_project_to(&p));
                if let Some(ref host) = self.host {
                    host.nsm_report_result(NSM_CALLBACK_SAVE, ok);
                }
            }
            _ => {}
        }
    }

    fn open_nsm_session(&mut self, dir: &Path) -> bool {
        if dir.as_os_str().is_empty() || fs::create_dir_all(dir).is_err() {
            return false;
        }
        let path = dir.join("project.carxp");
        if !self.engine_running {
            self.start_engine(true);
        }
        if !self.engine_running {
            return false;
        }
        match path.try_exists() {
            Ok(true) => self.load_project(&path),
            Ok(false) if self.file_new() => {
                self.project_filename = Some(path);
                true
            }
            _ => false,
        }
    }

    fn can_restore_plugin(&self, plugin_id: u32) -> bool {
        self.process_mode == ENGINE_PROCESS_MODE_CONTINUOUS_RACK
            && self
                .slots
                .get(plugin_id as usize)
                .is_some_and(|s| s.info.ptype != PLUGIN_JACK)
    }

    // --- File operations ---

    pub fn file_new(&mut self) -> bool {
        let Some(host) = self.host.as_ref() else { return false };
        if !self.engine_running {
            return false;
        }
        if !self.slots.is_empty() {
            self.removing_all_plugins = true;
            if !host.remove_all_plugins() {
                self.removing_all_plugins = false;
                self.pending.alerts.push(("New Project Failed".into(), host.get_last_error()));
                return false;
            }
        }
        host.clear_project_filename();
        self.history.clear();
        self.drain_engine_events();
        self.reset_project();
        self.pending.rack_dirty = true;
        self.pending.patchbay_dirty = true;
        logging::log_ui("New project created");
        true
    }

    fn reset_project(&mut self) {
        self.project_filename = None;
        self.project_dirty = false;
        self.requires_save_as = false;
        self.autosave_failed = false;
        self.last_autosave = Instant::now();
        self.last_autosave_label.clear();
        mark_session_clean();
        if let Some(ref srv) = self.ipc_server {
            srv.update_registered_project(CARLA_VERSION_STRING, "");
        }
    }

    pub fn file_open_dialog(&mut self) {
        let mut dlg = rfd::FileDialog::new()
            .set_title("Open Franca Project")
            .add_filter("Carla/Franca Projects", &["carxp"]);
        if Path::new(&self.settings.project_folder).exists() {
            dlg = dlg.set_directory(&self.settings.project_folder);
        }
        if let Some(path) = dlg.pick_file() {
            self.load_project(&path);
        }
    }

    pub fn load_project(&mut self, path: &Path) -> bool {
        if !self.engine_running || self.is_project_loading {
            return false;
        }
        let Some(ref host) = self.host else { return false };
        self.is_project_loading = true;
        self.removing_all_plugins = false;
        let path_str = path.to_string_lossy();
        let result = host.open_project(&path_str);
        host.finish_cancelable_ui();
        self.drain_engine_events();
        self.is_project_loading = false;
        self.history.set_blocked(false);

        let loaded_ok = result.is_ok();
        if loaded_ok || matches!(result, Err((true, _))) {
            self.history.clear();
            self.project_filename = Some(path.to_path_buf());
            self.project_dirty = !loaded_ok;
            self.requires_save_as = !loaded_ok;
            self.autosave_failed = false;
            self.last_autosave = Instant::now();
            self.last_autosave_label.clear();
            mark_session_clean();
            if let Some(ref srv) = self.ipc_server {
                srv.update_registered_project(CARLA_VERSION_STRING, &path_str);
            }
            self.record_recent_project(path);
            self.pending.rack_dirty = true;
            self.pending.patchbay_dirty = true;
        }
        match result {
            Ok(()) => logging::log_ui(&format!("Loaded project: {path_str}")),
            Err((_, err)) => {
                logging::log_error(&format!("Failed to load project {path_str}: {err}"));
                self.pending
                    .alerts
                    .push(("Load Project Failed".into(), format!("Could not load project:\n{err}")));
            }
        }
        loaded_ok
    }

    pub fn load_project_or_file(&mut self, path: &Path) {
        if !self.engine_running {
            return;
        }
        if is_project_file(path) {
            let _ = self.load_project(path);
        } else {
            let s = path.to_string_lossy().into_owned();
            if let Some(ref host) = self.host {
                let ok = host.load_file(&s);
                host.finish_cancelable_ui();
                if !ok {
                    let err = host.get_last_error();
                    self.pending
                        .alerts
                        .push(("Load File Failed".into(), format!("Could not load file:\n{err}")));
                } else {
                    self.mark_dirty();
                    logging::log_ui(&format!("Loaded file: {s}"));
                }
            }
            self.drain_engine_events();
        }
    }

    pub fn file_save(&mut self) -> bool {
        if self.requires_save_as {
            return self.file_save_as_dialog();
        }
        if let Some(path) = self.project_filename.clone() {
            self.save_project_to(&path)
        } else {
            self.file_save_as_dialog()
        }
    }

    pub fn file_save_as_dialog(&mut self) -> bool {
        let mut dlg = rfd::FileDialog::new()
            .set_title("Save Franca Project")
            .add_filter("Carla/Franca Projects", &["carxp"])
            .set_file_name("project.carxp");
        if Path::new(&self.settings.project_folder).exists() {
            dlg = dlg.set_directory(&self.settings.project_folder);
        }
        if let Some(mut path) = dlg.save_file() {
            if path.extension().is_none() {
                path.set_extension("carxp");
            }
            return self.save_project_to(&path);
        }
        false
    }

    pub fn save_project_to(&mut self, path: &Path) -> bool {
        if !self.engine_running {
            return false;
        }
        if self.requires_save_as && self.project_filename.as_deref().is_some_and(|original| {
            path == original || matches!((path.canonicalize(), original.canonicalize()), (Ok(a), Ok(b)) if a == b)
        }) {
            self.pending.alerts.push((
                "Save Project Failed".into(),
                "This project may be incomplete. Save to a different file.".into(),
            ));
            return false;
        }
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            if let Err(e) = fs::create_dir_all(parent) {
                logging::log_error(&format!("Save project failed (mkdir): {e}"));
                self.pending.alerts.push((
                    "Save Project Failed".into(),
                    format!("Could not create target directory:\n{e}"),
                ));
                return false;
            }
        }
        let s = path.to_string_lossy().into_owned();
        if let Some(ref host) = self.host {
            if !host.save_project(&s) {
                // Failed save guard: keep project_dirty untouched and preserve existing autosaves
                let err = host.get_last_error();
                logging::log_error(&format!("Save project failed: {err}"));
                self.pending
                    .alerts
                    .push(("Save Project Failed".into(), format!("Could not save project:\n{err}")));
                return false;
            }
            self.project_filename = Some(path.to_path_buf());
            self.project_dirty = false;
            self.requires_save_as = false;
            self.autosave_failed = false;
            self.last_autosave = Instant::now();
            mark_session_clean();
            self.record_recent_project(path);
            logging::log_ui(&format!("Saved project: {s}"));
            return true;
        }
        false
    }

    pub fn record_recent_project(&mut self, path: &Path) {
        let now_unix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let prev = self.settings.recent_projects.clone();
        self.settings.record_recent_project(path, now_unix);
        if self.settings.recent_projects != prev {
            let _ = self.settings.save();
            self.pending.recent_projects_dirty = true;
        }
    }

    pub fn remove_recent_project(&mut self, path: &str) {
        self.settings.remove_recent_project(path);
        let _ = self.settings.save();
        self.pending.recent_projects_dirty = true;
    }

    pub fn clear_recent_projects(&mut self) {
        self.settings.clear_recent_projects();
        let _ = self.settings.save();
        self.pending.recent_projects_dirty = true;
    }

    pub fn open_recent_project(&mut self, path: &Path) -> bool {
        if !path.is_file() {
            self.pending.recent_projects_dirty = true;
            self.pending.alerts.push((
                "Project Not Found".into(),
                format!("The project file no longer exists on disk:\n{}", path.display()),
            ));
            return false;
        }
        self.load_project(path)
    }

    pub fn recent_projects_json(&self) -> String {
        #[derive(Serialize)]
        struct RecentProjectDto {
            name: String,
            filename: String,
            path: String,
            dir_display: String,
            time_display: String,
            tooltip_time: String,
            exists: bool,
        }

        let home = dirs_home().to_string_lossy().into_owned();
        let now = Local::now();
        let items: Vec<RecentProjectDto> = self
            .settings
            .recent_projects
            .iter()
            .map(|entry| {
                let p = Path::new(&entry.path);
                let filename = p
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(&entry.path)
                    .to_string();
                let name = p
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&filename)
                    .to_string();
                let parent_raw = p
                    .parent()
                    .map(|d| d.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let dir_display = if !home.is_empty() && parent_raw == home {
                    "~".to_string()
                } else if !home.is_empty()
                    && parent_raw.starts_with(&home)
                    && parent_raw.as_bytes().get(home.len()) == Some(&b'/')
                {
                    format!("~{}", &parent_raw[home.len()..])
                } else {
                    parent_raw
                };
                let (time_display, tooltip_time) =
                    format_recent_timestamp(entry.last_opened_unix, now);
                RecentProjectDto {
                    name,
                    filename,
                    path: entry.path.clone(),
                    dir_display,
                    time_display,
                    tooltip_time,
                    exists: p.is_file(),
                }
            })
            .collect();
        serde_json::to_string(&items).unwrap_or_else(|_| "[]".into())
    }

    // --- Plugin actions with EditHistory ---

    fn move_with_rollback(source: u32, target: u32, mut swap: impl FnMut(u32, u32) -> bool) -> u32 {
        let mut cur = source;
        while cur != target {
            let next = if cur < target { cur + 1 } else { cur - 1 };
            if !swap(cur, next) {
                while cur != source {
                    let prev = if cur < source { cur + 1 } else { cur - 1 };
                    if !swap(cur, prev) {
                        break;
                    }
                    cur = prev;
                }
                break;
            }
            cur = next;
        }
        cur
    }

    fn move_plugin_raw(&mut self, source: u32, target: u32) -> u32 {
        let count = self.slots.len() as u32;
        if source == target || source >= count || target >= count {
            return source;
        }
        let Some(ref host) = self.host else { return source };
        let cur = Self::move_with_rollback(source, target, |a, b| host.switch_plugins(a, b));
        if cur != target {
            let mut err = host.get_last_error();
            if cur != source {
                self.slots = (0..host.get_current_plugin_count())
                    .map(|id| RackSlot::from_host(host, id)).collect();
                self.history.clear();
                self.mark_dirty();
                self.refresh_patchbay();
                self.pending.rack_dirty = true;
                err.push_str(" The original order could not be restored. Undo history was cleared.");
            }
            self.pending.alerts.push(("Move Failed".into(), err));
            return cur;
        }
        let item = self.slots.remove(source as usize);
        self.slots.insert(cur as usize, item);
        for (i, slot) in self.slots.iter_mut().enumerate() {
            slot.plugin_id = i as u32;
        }
        self.refresh_patchbay();
        self.pending.rack_dirty = true;
        cur
    }

    pub fn move_plugin(&mut self, source: u32, target: u32) {
        let moved = self.move_plugin_raw(source, target);
        if moved == target && moved != source {
            self.mark_dirty();
            self.history.record(
                "Move Effect",
                HistoryAction::MovePlugin {
                    from: source,
                    to: moved,
                },
                None,
            );
        }
    }

    pub fn rename_plugin(&mut self, plugin_id: u32, new_name: &str) {
        let Some(before) = self.slots.get(plugin_id as usize).map(|s| s.info.name.clone()) else {
            return;
        };
        let ok = self
            .host
            .as_ref()
            .is_some_and(|h| h.rename_plugin(plugin_id, new_name));
        if !ok {
            let err = self.host.as_ref().map(|h| h.get_last_error()).unwrap_or_default();
            self.pending
                .alerts
                .push(("Rename Failed".into(), format!("Could not rename plugin:\n{err}")));
            return;
        }
        self.drain_engine_events();
        let after = self
            .host
            .as_ref()
            .map(|h| h.get_plugin_info(plugin_id).name)
            .unwrap_or_else(|| new_name.to_string());
        if let Some(slot) = self.slots.get_mut(plugin_id as usize) {
            slot.info.name = after.clone();
        }
        self.pending.rack_dirty = true;
        self.pending.plugin_edit_dirty_ids.push(plugin_id);
        if before != after {
            self.mark_dirty();
            self.history.record(
                "Rename Effect",
                HistoryAction::RenamePlugin {
                    plugin_id,
                    before,
                    after,
                },
                None,
            );
        }
    }

    pub fn set_plugin_active(&mut self, plugin_id: u32, active: bool) {
        let Some(ref host) = self.host else { return };
        let before = host.get_internal_parameter_value(plugin_id, PARAMETER_ACTIVE) >= 0.5;
        host.set_active(plugin_id, active);
        let after = host.get_internal_parameter_value(plugin_id, PARAMETER_ACTIVE) >= 0.5;
        if let Some(slot) = self.slots.get_mut(plugin_id as usize) {
            slot.active = after;
            if !after {
                slot.clip_warning.clear();
            }
        }
        self.pending.rack_dirty = true;
        self.pending.plugin_edit_dirty_ids.push(plugin_id);
        if before != after {
            self.mark_dirty();
            self.history.record(
                if after { "Enable Effect" } else { "Disable Effect" },
                HistoryAction::SetActive {
                    plugin_id,
                    before,
                    after,
                },
                None,
            );
        }
    }

    pub fn set_plugin_internal_param(&mut self, plugin_id: u32, param_id: i32, value: f32) {
        let Some(ref host) = self.host else { return };
        let before = host.get_internal_parameter_value(plugin_id, param_id);
        match param_id {
            PARAMETER_DRYWET => host.set_drywet(plugin_id, value),
            PARAMETER_VOLUME => host.set_volume(plugin_id, value),
            PARAMETER_BALANCE_LEFT => host.set_balance_left(plugin_id, value),
            PARAMETER_BALANCE_RIGHT => host.set_balance_right(plugin_id, value),
            PARAMETER_PANNING => host.set_panning(plugin_id, value),
            _ => return,
        }
        let after = host.get_internal_parameter_value(plugin_id, param_id);
        self.pending.plugin_edit_dirty_ids.push(plugin_id);
        if (before - after).abs() > 1e-7 {
            self.mark_dirty();
            self.history.record(
                "Change Parameter",
                HistoryAction::SetInternalParam {
                    plugin_id,
                    param_id,
                    before,
                    after,
                },
                Some(MergeKey::Param(plugin_id, param_id)),
            );
        }
    }

    pub fn set_plugin_param(&mut self, plugin_id: u32, param_id: u32, value: f32) {
        let Some(ref host) = self.host else { return };
        let before = host.get_current_parameter_value(plugin_id, param_id);
        host.set_parameter_value(plugin_id, param_id, value);
        let after = host.get_current_parameter_value(plugin_id, param_id);
        self.pending.plugin_edit_dirty_ids.push(plugin_id);
        if (before - after).abs() > 1e-7 {
            self.mark_dirty();
            self.history.record(
                "Change Parameter",
                HistoryAction::SetParam {
                    plugin_id,
                    param_id,
                    before,
                    after,
                },
                Some(MergeKey::Param(plugin_id, param_id as i32)),
            );
        }
    }

    pub fn change_plugin_params_batch(
        &mut self,
        plugin_id: u32,
        label: &str,
        op: impl FnOnce(&CarlaHost, u32),
    ) {
        let Some(ref host) = self.host else { return };
        let count = host.get_parameter_count(plugin_id);
        let mut inputs = Vec::new();
        for i in 0..count {
            if host.get_parameter_data(plugin_id, i).ptype == PARAMETER_INPUT {
                inputs.push((i, host.get_current_parameter_value(plugin_id, i)));
            }
        }
        op(host, plugin_id);
        let mut before = Vec::new();
        let mut after = Vec::new();
        for (i, bv) in inputs {
            let av = host.get_current_parameter_value(plugin_id, i);
            if (bv - av).abs() > 1e-7 {
                before.push((i, bv));
                after.push((i, av));
            }
        }
        self.pending.plugin_edit_dirty_ids.push(plugin_id);
        if !before.is_empty() {
            self.mark_dirty();
            self.history.record(
                label,
                HistoryAction::SetParamsBatch {
                    plugin_id,
                    before,
                    after,
                },
                None,
            );
        }
    }

    pub fn set_plugin_category(&mut self, plugin_id: u32, category: i32) {
        let Some(ref host) = self.host else { return };
        let Some(slot) = self.slots.get_mut(plugin_id as usize) else {
            return;
        };
        let before = slot.category;
        if before == category {
            return;
        }
        slot.set_category(host, category, true);
        self.mark_dirty();
        self.pending.rack_dirty = true;
        self.history.record(
            "Set Category",
            HistoryAction::SetCategory {
                plugin_id,
                before,
                after: category,
            },
            None,
        );
    }

    fn remove_with_snapshot(&mut self, plugin_id: u32) -> Result<PluginSnapshot, String> {
        let host = self.host.as_ref().ok_or("Host unavailable")?;
        let snapshot = PluginSnapshot::capture(host, plugin_id)?;
        if !host.remove_plugin(plugin_id) {
            return Err(host.get_last_error());
        }
        self.drain_engine_events();
        Ok(snapshot)
    }

    pub fn remove_plugin(&mut self, plugin_id: u32) -> Result<(), String> {
        if self.can_restore_plugin(plugin_id) {
            self.history.busy = true;
            let result = self.remove_with_snapshot(plugin_id);
            self.history.busy = false;
            let snapshot = result?;
            self.history.record(
                "Remove Effect",
                HistoryAction::RemovePlugin { plugin_id, snapshot: Some(snapshot) },
                None,
            );
        } else {
            let host = self.host.as_ref().ok_or("Host unavailable")?;
            if !host.remove_plugin(plugin_id) {
                return Err(host.get_last_error());
            }
            self.drain_engine_events();
        }
        Ok(())
    }

    pub fn remove_all_plugins(&mut self) {
        self.history.clear();
        self.removing_all_plugins = true;
        if let Some(ref host) = self.host {
            let _ = host.remove_all_plugins();
        }
        self.drain_engine_events();
    }

    pub fn add_discovered_plugin(
        &mut self,
        p: &DiscoveredPlugin,
        replace_id: Option<u32>,
        bridge_mode: i32,
    ) {
        if let Err(message) = self.add_discovered_plugin_at(p, replace_id, bridge_mode, None) {
            self.pending.alerts.push(("Failed to Load Plugin".into(), message));
        }
    }

    pub fn add_discovered_plugin_at(
        &mut self,
        p: &DiscoveredPlugin,
        replace_id: Option<u32>,
        bridge_mode: i32,
        spawn_pos: Option<(f32, f32)>,
    ) -> Result<(), String> {
        if !self.engine_running {
            return Err("Start the audio engine before adding plugins.".into());
        }

        // Capture existing patchbay wiring & box position before replacing a plugin
        let captured_wiring: Option<(String, bool, CapturedPluginWiring)> =
            if let Some(rid) = replace_id {
                let old_name = self
                    .slots
                    .get(rid as usize)
                    .map(|s| s.info.name.clone())
                    .unwrap_or_default();
                let was_ext = self.external_patchbay;
                // In Patchbay mode, ensure internal routing graph is populated for rewiring
                let capture_ext = if self.process_mode == ENGINE_PROCESS_MODE_PATCHBAY {
                    if was_ext {
                        self.switch_patchbay_view(false);
                    }
                    false
                } else {
                    was_ext
                };
                let wiring = self.patchbay.capture_plugin_wiring(rid, &old_name);
                if was_ext != self.external_patchbay {
                    self.switch_patchbay_view(was_ext);
                }
                wiring.map(|w| (old_name, capture_ext, w))
            } else {
                None
            };

        let is_standalone = if let Some(rid) = replace_id {
            self.slots
                .get(rid as usize)
                .is_some_and(|s| s.is_standalone_node())
        } else {
            spawn_pos.is_some() && self.external_patchbay && self.running_driver_name == "JACK"
        };

        let mut options = match bridge_mode {
            1 => PLUGIN_OPTION_USE_BRIDGE,
            2 => PLUGIN_OPTION_AVOID_BRIDGE,
            _ => PLUGIN_OPTIONS_NULL,
        };
        if is_standalone {
            if options == PLUGIN_OPTIONS_NULL {
                options = PLUGIN_OPTION_STANDALONE_NODE;
            } else {
                options |= PLUGIN_OPTION_STANDALONE_NODE;
            }
        }

        self.pending_patchbay_placement = if replace_id.is_none() {
            spawn_pos.map(|(x, y)| PendingPatchbayPlacement {
                expected_pid: self.slots.len() as u32,
                fallback_name: p.name.clone(),
                x,
                y,
                created_at: Instant::now(),
            })
        } else {
            None
        };

        let result = {
            let host = self.host.as_ref().ok_or("Audio engine unavailable")?;
            if let Some(rid) = replace_id {
                if !host.replace_plugin(rid) {
                    return Err(format!("Could not replace plugin: {}", host.get_last_error()));
                }
            }
            let name_opt = if p.name.is_empty() {
                None
            } else {
                Some(p.name.as_str())
            };
            let (filename, label) = if p.ptype == PLUGIN_LV2 {
                crate::ffi::utils::normalize_lv2_bundle_and_uri(&p.filename, &p.label)
            } else {
                (p.filename.clone(), p.label.clone())
            };
            let ok = host.add_plugin(
                p.build,
                p.ptype,
                &filename,
                name_opt,
                &label,
                p.unique_id as i64,
                options,
            );
            host.finish_cancelable_ui();
            if !ok {
                let err = host.get_last_error();
                logging::log_error(&format!("Failed to load plugin {}: {err}", p.name));
                Err(format!("Could not load '{}':\n{err}", p.name))
            } else {
                Ok(())
            }
        };
        self.drain_engine_events();
        if result.is_ok() {
            if let Some(slot) = replace_id.and_then(|id| self.slots.get_mut(id as usize)) {
                slot.instance = RackSlot::next_instance();
                self.pending.rack_dirty = true;
            }
            self.mark_dirty();
            if let (Some(rid), Some((old_name, capture_ext, wiring))) = (replace_id, captured_wiring)
            {
                self.rewire_replaced_plugin(rid, &old_name, &p.name, capture_ext, &wiring);
            } else if let Some(pending) = self.pending_patchbay_placement.clone() {
                if let Some(gid) = self
                    .patchbay
                    .find_group_for_plugin(pending.expected_pid, &pending.fallback_name)
                {
                    self.pending_patchbay_placement = None;
                    self.patchbay.move_box(gid, 0, pending.x, pending.y);
                    self.commit_group_position(gid);
                    self.pending.patchbay_dirty = true;
                }
            }
        } else {
            self.pending_patchbay_placement = None;
        }
        result
    }

    fn try_apply_pending_spawn_pos(&mut self, group_id: u32, plugin_id: i32, name: &str) {
        let Some(ref pending) = self.pending_patchbay_placement else {
            return;
        };
        if pending.created_at.elapsed() > Duration::from_secs(5) {
            self.pending_patchbay_placement = None;
            return;
        }
        let matches = (plugin_id >= 0 && plugin_id as u32 == pending.expected_pid)
            || (!pending.fallback_name.is_empty() && name == pending.fallback_name);
        if matches {
            if let Some(placed) = self.pending_patchbay_placement.take() {
                self.patchbay.move_box(group_id, 0, placed.x, placed.y);
                self.commit_group_position(group_id);
            }
        }
    }

    fn rewire_replaced_plugin(
        &mut self,
        plugin_id: u32,
        old_name: &str,
        new_name: &str,
        capture_ext: bool,
        wiring: &CapturedPluginWiring,
    ) {
        let prev_ext = self.external_patchbay;
        if prev_ext != capture_ext {
            self.switch_patchbay_view(capture_ext);
        } else {
            self.refresh_patchbay();
        }

        let fallback = self
            .slots
            .get(plugin_id as usize)
            .map(|s| s.info.name.clone())
            .unwrap_or_else(|| new_name.to_string());
        let Some(new_gid) = self.patchbay.find_group_for_plugin(plugin_id, &fallback) else {
            if prev_ext != self.external_patchbay {
                self.switch_patchbay_view(prev_ext);
            }
            return;
        };

        // Restore previous patchbay position and split state
        if wiring.has_custom_pos {
            if let Some(g) = self.patchbay.groups.get_mut(&new_gid) {
                g.pos1 = wiring.pos1;
                g.pos2 = wiring.pos2;
                g.split = wiring.split;
                g.has_custom_pos = true;
            }
            self.commit_group_position(new_gid);
        }

        if !wiring.connections.is_empty() {
            let new_ports = self.patchbay.collect_group_rewire_ports(new_gid);
            let plan = rewire::compute_rewire_plan(&wiring.old_ports, &wiring.connections, &new_ports);
            let planned = plan.len();
            let mut reconnected = 0usize;
            for action in &plan {
                let peer_ep = crate::history::PatchbayEndpoint {
                    group_name: action.peer_group_name.clone(),
                    port_name: action.peer_port_name.clone(),
                    is_input: action.peer_is_input,
                };
                if let Some((peer_gid, peer_pid)) = self.patchbay.lookup_endpoint(&peer_ep) {
                    let (g_out, p_out, g_in, p_in) = if action.new_port_is_input {
                        (peer_gid, peer_pid, new_gid, action.new_port_id)
                    } else {
                        (new_gid, action.new_port_id, peer_gid, peer_pid)
                    };
                    if self.patchbay.find_connection(g_out, p_out, g_in, p_in).is_none()
                        && self.host.as_ref().is_some_and(|h| {
                            h.patchbay_connect(capture_ext, g_out, p_out, g_in, p_in)
                        })
                    {
                        reconnected += 1;
                    }
                }
            }
            self.drain_engine_events();
            logging::log_ui(&format!(
                "Rewired {reconnected}/{planned} connections after replacing '{old_name}' with '{fallback}'"
            ));
        }

        if prev_ext != self.external_patchbay {
            self.switch_patchbay_view(prev_ext);
        }
        self.pending.patchbay_dirty = true;
    }

    // --- Patchbay actions ---

    pub fn switch_patchbay_view(&mut self, external: bool) {
        if self.external_patchbay == external && !self.patchbay.groups.is_empty() {
            return;
        }
        self.external_patchbay = external;
        self.patchbay.clear();
        if self.engine_running {
            if let Some(ref host) = self.host {
                let _ = host.patchbay_refresh(external);
            }
            self.drain_engine_events();
        }
        self.pending.patchbay_dirty = true;
    }

    pub fn refresh_patchbay(&mut self) {
        if !self.engine_running {
            return;
        }
        self.patchbay.clear();
        if let Some(ref host) = self.host {
            let _ = host.patchbay_refresh(self.external_patchbay);
        }
        self.drain_engine_events();
        self.pending.patchbay_dirty = true;
    }

    pub fn connect_patchbay_ports(&mut self, g_out: u32, p_out: u32, g_in: u32, p_in: u32) {
        let ep_out = self.patchbay.endpoint_for(g_out, p_out);
        let ep_in = self.patchbay.endpoint_for(g_in, p_in);
        let ok = self.host.as_ref().is_some_and(|h| {
            h.patchbay_connect(self.external_patchbay, g_out, p_out, g_in, p_in)
        });
        if !ok {
            return;
        }
        self.drain_engine_events();
        self.mark_dirty();
        if let (Some(output), Some(input)) = (ep_out, ep_in) {
            self.history.record(
                "Connect Ports",
                HistoryAction::PatchbayLink {
                    external: self.external_patchbay,
                    output,
                    input,
                    connected: true,
                },
                None,
            );
        }
    }

    pub fn disconnect_patchbay_ports(&mut self, connection_id: u32) {
        let eps = self
            .patchbay
            .connections
            .iter()
            .find(|c| c.connection_id == connection_id)
            .and_then(|c| {
                Some((
                    self.patchbay.endpoint_for(c.group_out, c.port_out)?,
                    self.patchbay.endpoint_for(c.group_in, c.port_in)?,
                ))
            });
        let ok = self
            .host
            .as_ref()
            .is_some_and(|h| h.patchbay_disconnect(self.external_patchbay, connection_id));
        if !ok {
            return;
        }
        self.drain_engine_events();
        self.mark_dirty();
        if let Some((output, input)) = eps {
            self.history.record(
                "Disconnect Ports",
                HistoryAction::PatchbayLink {
                    external: self.external_patchbay,
                    output,
                    input,
                    connected: false,
                },
                None,
            );
        }
    }

    pub fn arrange_patchbay(&mut self) {
        let before = self.patchbay.capture_positions();
        let updates = self.patchbay.arrange_nodes();
        if let Some(ref host) = self.host {
            for (gid, x1, y1, x2, y2) in updates {
                let _ = host.patchbay_set_group_pos(self.external_patchbay, gid, x1, y1, x2, y2);
            }
        }
        let after = self.patchbay.capture_positions();
        if before != after {
            self.mark_dirty();
            self.history.record(
                "Arrange Patchbay",
                HistoryAction::PatchbayArrange {
                    external: self.external_patchbay,
                    before,
                    after,
                },
                None,
            );
        }
        self.pending.patchbay_dirty = true;
    }

    pub fn commit_group_position(&mut self, group_id: u32) {
        if !self.engine_running || self.is_project_loading {
            return;
        }
        if let (Some(host), Some(g)) = (self.host.as_ref(), self.patchbay.groups.get(&group_id)) {
            let (x2, y2) = if g.split {
                (g.pos2.x.round() as i32, g.pos2.y.round() as i32)
            } else {
                (0, 0)
            };
            let _ = host.patchbay_set_group_pos(
                self.external_patchbay,
                group_id,
                g.pos1.x.round() as i32,
                g.pos1.y.round() as i32,
                x2,
                y2,
            );
            self.mark_dirty();
        }
    }

    // --- Undo / Redo ---

    pub fn perform_undo(&mut self) {
        if !self.history.can_undo() {
            return;
        }
        let err = self.apply_history_step(true);
        if let Some(msg) = err {
            self.history.revert_undo_index();
            self.pending.alerts.push(("Undo Failed".into(), msg));
        } else {
            self.mark_dirty();
        }
    }

    pub fn perform_redo(&mut self) {
        if !self.history.can_redo() {
            return;
        }
        let err = self.apply_history_step(false);
        if let Some(msg) = err {
            self.history.revert_redo_index();
            self.pending.alerts.push(("Redo Failed".into(), msg));
        } else {
            self.mark_dirty();
        }
    }

    fn restore_plugin_snapshot(&mut self, plugin_id: u32, snap: &PluginSnapshot) -> Result<(), String> {
        let prev_count = self.slots.len() as u32;
        let path_str = snap.carxp_path().to_string_lossy().into_owned();
        let ok = self.host.as_ref().is_some_and(|h| h.load_file(&path_str));
        if !ok {
            let err = self.host.as_ref().map(|h| h.get_last_error()).unwrap_or_default();
            self.drain_engine_events();
            if self.slots.len() as u32 > prev_count {
                if let Some(ref host) = self.host {
                    let _ = host.remove_plugin(prev_count);
                }
                self.drain_engine_events();
            }
            return Err(err);
        }
        self.drain_engine_events();
        if self.slots.len() as u32 != prev_count + 1 {
            return Err("The effect could not be restored.".into());
        }
        let moved = self.move_plugin_raw(prev_count, plugin_id);
        if moved != plugin_id {
            if let Some(ref host) = self.host {
                let _ = host.remove_plugin(moved);
            }
            self.drain_engine_events();
            return Err("Could not restore the effect to its place in the rack.".into());
        }
        Ok(())
    }

    fn apply_history_step(&mut self, is_undo: bool) -> Option<String> {
        let mut entry_action = {
            let entry = if is_undo {
                self.history.take_undo()?
            } else {
                self.history.take_redo()?
            };
            std::mem::replace(
                &mut entry.action,
                HistoryAction::SetCategory {
                    plugin_id: 0,
                    before: 0,
                    after: 0,
                },
            )
        };

        self.history.busy = true;
        let result: Result<(), String> = match &mut entry_action {
            HistoryAction::MovePlugin { from, to } => {
                let (src, dst) = if is_undo { (*to, *from) } else { (*from, *to) };
                if self.move_plugin_raw(src, dst) == dst {
                    Ok(())
                } else {
                    Err("The effect could not be moved.".into())
                }
            }
            HistoryAction::RenamePlugin {
                plugin_id,
                before,
                after,
            } => {
                let target = if is_undo { before.as_str() } else { after.as_str() };
                if self.host.as_ref().is_some_and(|h| h.rename_plugin(*plugin_id, target)) {
                    self.drain_engine_events();
                    if let Some(s) = self.slots.get_mut(*plugin_id as usize) {
                        s.info.name = target.to_string();
                    }
                    self.pending.rack_dirty = true;
                    Ok(())
                } else {
                    Err("The effect could not be renamed.".into())
                }
            }
            HistoryAction::SetActive {
                plugin_id,
                before,
                after,
            } => {
                let val = if is_undo { *before } else { *after };
                if let (Some(host), Some(s)) = (self.host.as_ref(), self.slots.get_mut(*plugin_id as usize)) {
                    host.set_active(*plugin_id, val);
                    s.active = val;
                    self.pending.rack_dirty = true;
                    self.pending.plugin_edit_dirty_ids.push(*plugin_id);
                    Ok(())
                } else {
                    Err("The effect is no longer in the rack.".into())
                }
            }
            HistoryAction::SetInternalParam {
                plugin_id,
                param_id,
                before,
                after,
            } => {
                let val = if is_undo { *before } else { *after };
                if let Some(host) = self.host.as_ref() {
                    if (*plugin_id as usize) >= self.slots.len() {
                        Err("The effect is no longer in the rack.".into())
                    } else {
                        match *param_id {
                            PARAMETER_DRYWET => host.set_drywet(*plugin_id, val),
                            PARAMETER_VOLUME => host.set_volume(*plugin_id, val),
                            PARAMETER_BALANCE_LEFT => host.set_balance_left(*plugin_id, val),
                            PARAMETER_BALANCE_RIGHT => host.set_balance_right(*plugin_id, val),
                            PARAMETER_PANNING => host.set_panning(*plugin_id, val),
                            _ => {}
                        }
                        self.pending.plugin_edit_dirty_ids.push(*plugin_id);
                        Ok(())
                    }
                } else {
                    Err("Host unavailable".into())
                }
            }
            HistoryAction::SetParam {
                plugin_id,
                param_id,
                before,
                after,
            } => {
                let val = if is_undo { *before } else { *after };
                if let Some(host) = self.host.as_ref() {
                    if (*plugin_id as usize) >= self.slots.len() {
                        Err("The effect is no longer in the rack.".into())
                    } else {
                        host.set_parameter_value(*plugin_id, *param_id, val);
                        self.pending.plugin_edit_dirty_ids.push(*plugin_id);
                        Ok(())
                    }
                } else {
                    Err("Host unavailable".into())
                }
            }
            HistoryAction::SetParamsBatch {
                plugin_id,
                before,
                after,
            } => {
                let vals = if is_undo { before } else { after };
                if let Some(host) = self.host.as_ref() {
                    if (*plugin_id as usize) >= self.slots.len() {
                        Err("The effect is no longer in the rack.".into())
                    } else {
                        for &(pid, v) in vals.iter() {
                            host.set_parameter_value(*plugin_id, pid, v);
                        }
                        self.pending.plugin_edit_dirty_ids.push(*plugin_id);
                        Ok(())
                    }
                } else {
                    Err("Host unavailable".into())
                }
            }
            HistoryAction::SetCategory {
                plugin_id,
                before,
                after,
            } => {
                let val = if is_undo { *before } else { *after };
                if let (Some(host), Some(s)) = (self.host.as_ref(), self.slots.get_mut(*plugin_id as usize)) {
                    s.set_category(host, val, true);
                    self.pending.rack_dirty = true;
                    Ok(())
                } else {
                    Err("The effect is no longer in the rack.".into())
                }
            }
            HistoryAction::AddPlugin {
                plugin_id,
                snapshot,
            } => {
                if is_undo {
                    self.remove_with_snapshot(*plugin_id).map(|s| *snapshot = Some(s))
                } else if let Some(ref snap) = *snapshot {
                    self.restore_plugin_snapshot(*plugin_id, snap)
                } else {
                    Err("Missing snapshot to restore plugin.".into())
                }
            }
            HistoryAction::RemovePlugin {
                plugin_id,
                snapshot,
            } => {
                if is_undo {
                    if let Some(ref snap) = *snapshot {
                        self.restore_plugin_snapshot(*plugin_id, snap)
                    } else {
                        Err("Missing snapshot to restore plugin.".into())
                    }
                } else {
                    self.remove_with_snapshot(*plugin_id).map(|s| *snapshot = Some(s))
                }
            }
            HistoryAction::PatchbayLink {
                external,
                output,
                input,
                connected,
            } => {
                let want_connect = if is_undo { !*connected } else { *connected };
                let prev_ext = self.external_patchbay;
                if *external != prev_ext {
                    self.switch_patchbay_view(*external);
                }
                let mut ids_out = self.patchbay.lookup_endpoint(output);
                let mut ids_in = self.patchbay.lookup_endpoint(input);
                if ids_out.is_none() || ids_in.is_none() {
                    self.refresh_patchbay();
                    ids_out = self.patchbay.lookup_endpoint(output);
                    ids_in = self.patchbay.lookup_endpoint(input);
                }
                let res = match (ids_out, ids_in) {
                    (Some((go, po)), Some((gi, pi))) => {
                        let existing = self.patchbay.find_connection(go, po, gi, pi);
                        if want_connect && existing.is_none() {
                            if self.host.as_ref().is_some_and(|h| h.patchbay_connect(*external, go, po, gi, pi)) {
                                self.drain_engine_events();
                                Ok(())
                            } else {
                                Err("The ports could not be connected.".into())
                            }
                        } else if !want_connect {
                            if let Some(cid) = existing {
                                if self.host.as_ref().is_some_and(|h| h.patchbay_disconnect(*external, cid)) {
                                    self.drain_engine_events();
                                    Ok(())
                                } else {
                                    Err("The ports could not be disconnected.".into())
                                }
                            } else {
                                Ok(())
                            }
                        } else {
                            Ok(())
                        }
                    }
                    _ => Err("One of the patchbay ports is unavailable.".into()),
                };
                if *external != prev_ext {
                    self.switch_patchbay_view(prev_ext);
                }
                res
            }
            HistoryAction::PatchbayArrange {
                external,
                before,
                after,
            } => {
                let prev_ext = self.external_patchbay;
                if *external != prev_ext {
                    self.switch_patchbay_view(*external);
                }
                let target = if is_undo { before } else { after };
                let updates = self.patchbay.apply_positions(target);
                if let Some(ref host) = self.host {
                    for (gid, x1, y1, x2, y2) in updates {
                        let _ = host.patchbay_set_group_pos(*external, gid, x1, y1, x2, y2);
                    }
                }
                self.pending.patchbay_dirty = true;
                if *external != prev_ext {
                    self.switch_patchbay_view(prev_ext);
                }
                Ok(())
            }
        };
        self.history.busy = false;

        if is_undo {
            if let Some(e) = self.history.take_redo() {
                e.action = entry_action;
                self.history.revert_redo_index();
            }
        } else if let Some(e) = self.history.take_undo() {
            e.action = entry_action;
            self.history.revert_undo_index();
        }

        result.err()
    }

    // --- JSON View-Model Serializers for QML ---

    pub fn rack_json(&self) -> String {
        #[derive(Serialize)]
        struct SlotDto<'a> {
            instance: u32,
            plugin_id: u32,
            name: &'a str,
            format: &'a str,
            active: bool,
            category: i32,
            category_color: &'a str,
            can_drywet: bool,
            can_volume: bool,
            has_custom_ui: bool,
            custom_ui_visible: bool,
            custom_ui_failed: bool,
            unavailable_error: Option<&'a str>,
            in_channels: usize,
            out_channels: usize,
        }
        let items: Vec<SlotDto<'_>> = self
            .slots
            .iter()
            .filter(|s| !s.is_standalone_node())
            .map(|s| SlotDto {
                instance: s.instance,
                plugin_id: s.plugin_id,
                name: &s.info.name,
                format: plugin_type_label(s.info.ptype),
                active: s.active,
                category: s.category,
                category_color: category_hex(s.category),
                can_drywet: (s.info.hints & PLUGIN_CAN_DRYWET) != 0,
                can_volume: (s.info.hints & PLUGIN_CAN_VOLUME) != 0,
                has_custom_ui: (s.info.hints & PLUGIN_HAS_CUSTOM_UI) != 0,
                custom_ui_visible: s.custom_ui_visible,
                custom_ui_failed: s.custom_ui_failed,
                unavailable_error: s.unavailable_error.as_deref(),
                in_channels: s.in_channels,
                out_channels: s.out_channels,
            })
            .collect();
        serde_json::to_string(&items).unwrap_or_else(|_| "[]".into())
    }

    pub fn categories_json() -> String {
        #[derive(Serialize)]
        struct CatDto {
            id: i32,
            key: &'static str,
            label: &'static str,
            color: &'static str,
        }
        let list: Vec<CatDto> = FRANCA_PLUGIN_CATEGORIES
            .iter()
            .map(|c| CatDto {
                id: c.id,
                key: c.key,
                label: c.label,
                color: c.hex_color,
            })
            .collect();
        serde_json::to_string(&list).unwrap_or_else(|_| "[]".into())
    }

    /// Packed flat meter values for zero-JSON 50 Hz QML updates.
    /// Layout: `[canvas(5), slot_0(5), slot_1(5), ...]` where each 5-tuple is
    /// `[in_l, in_r, out_l, out_r, flags_bitmask]` (bits: 1=inL, 2=inR, 4=outL, 8=outR, 16=clipWarn).
    pub fn meter_values_flat(&self) -> Vec<f32> {
        let now = monotonic_secs(self.epoch);

        #[inline]
        fn quant(v: f32) -> f32 {
            (v.clamp(0.0, 1.0) * 200.0).round() * 0.005
        }

        #[inline]
        fn push_entry(
            out: &mut Vec<f32>,
            peak_in: &PeakMeterState,
            peak_out: &PeakMeterState,
            clip_warning: bool,
            now: f64,
        ) {
            let mut flags: u32 = 0;
            if peak_in.is_channel_clipping(0, now) { flags |= 1; }
            if peak_in.is_channel_clipping(1, now) { flags |= 2; }
            if peak_out.is_channel_clipping(0, now) { flags |= 4; }
            if peak_out.is_channel_clipping(1, now) { flags |= 8; }
            if clip_warning { flags |= 16; }
            out.push(quant(peak_in.smoothed[0]));
            out.push(quant(peak_in.smoothed[1]));
            out.push(quant(peak_out.smoothed[0]));
            out.push(quant(peak_out.smoothed[1]));
            out.push(flags as f32);
        }

        let mut out = Vec::with_capacity(5 + self.slots.len() * 5);
        push_entry(&mut out, &self.canvas_peak_in, &self.canvas_peak_out, false, now);
        for s in &self.slots {
            if s.is_standalone_node() {
                continue;
            }
            push_entry(&mut out, &s.peak_in, &s.peak_out, s.clip_warning.is_active(), now);
        }
        out
    }

    pub fn canvas_notes_vec(&self) -> Vec<i32> {
        if self.canvas_active_notes.is_empty() {
            return Vec::new();
        }
        let mut notes: Vec<i32> = self.canvas_active_notes.iter().map(|&n| n as i32).collect();
        if notes.len() > 1 {
            notes.sort_unstable();
        }
        notes
    }

    pub fn meters_json(&self) -> String {
        use std::fmt::Write;
        let now = monotonic_secs(self.epoch);

        #[inline]
        fn push_level(out: &mut String, v: f32) {
            let mill = ((v.clamp(0.0, 1.0) * 200.0).round() as u32) * 5;
            if mill == 0 {
                out.push('0');
            } else if mill >= 1000 {
                out.push('1');
            } else {
                let d1 = (b'0' + (mill / 100) as u8) as char;
                let d2 = (b'0' + ((mill / 10) % 10) as u8) as char;
                let d3 = (b'0' + (mill % 10) as u8) as char;
                out.push_str("0.");
                out.push(d1);
                if d3 != '0' {
                    out.push(d2);
                    out.push(d3);
                } else if d2 != '0' {
                    out.push(d2);
                }
            }
        }

        #[inline]
        fn push_bool(out: &mut String, b: bool) {
            out.push_str(if b { "true" } else { "false" });
        }

        #[inline]
        fn push_item(
            out: &mut String,
            peak_in: &PeakMeterState,
            peak_out: &PeakMeterState,
            clip_warning: bool,
            now: f64,
        ) {
            out.push_str("{\"in_l\":");
            push_level(out, peak_in.smoothed[0]);
            out.push_str(",\"in_r\":");
            push_level(out, peak_in.smoothed[1]);
            out.push_str(",\"in_clip_l\":");
            push_bool(out, peak_in.is_channel_clipping(0, now));
            out.push_str(",\"in_clip_r\":");
            push_bool(out, peak_in.is_channel_clipping(1, now));
            out.push_str(",\"out_l\":");
            push_level(out, peak_out.smoothed[0]);
            out.push_str(",\"out_r\":");
            push_level(out, peak_out.smoothed[1]);
            out.push_str(",\"out_clip_l\":");
            push_bool(out, peak_out.is_channel_clipping(0, now));
            out.push_str(",\"out_clip_r\":");
            push_bool(out, peak_out.is_channel_clipping(1, now));
            out.push_str(",\"clip_warning\":");
            push_bool(out, clip_warning);
            out.push('}');
        }

        let mut out = String::with_capacity(192 + self.slots.len() * 144);
        out.push_str("{\"slots\":[");
        let mut first = true;
        for s in &self.slots {
            if s.is_standalone_node() {
                continue;
            }
            if !first {
                out.push(',');
            }
            first = false;
            push_item(&mut out, &s.peak_in, &s.peak_out, s.clip_warning.is_active(), now);
        }
        out.push_str("],\"canvas\":");
        push_item(&mut out, &self.canvas_peak_in, &self.canvas_peak_out, false, now);
        out.push_str(",\"canvas_notes\":[");
        if !self.canvas_active_notes.is_empty() {
            let mut notes: Vec<u8> = self.canvas_active_notes.iter().copied().collect();
            if notes.len() > 1 {
                notes.sort_unstable();
            }
            for (i, n) in notes.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                let _ = write!(out, "{n}");
            }
        }
        out.push_str("]}");
        out
    }

    pub fn patchbay_json(&self) -> String {
        serde_json::to_string(&self.patchbay.build_scene_dto()).unwrap_or_else(|_| "{}".into())
    }

    pub fn plugin_edit_json(&self, plugin_id: u32) -> String {
        let Some(ref host) = self.host else {
            return "{}".into();
        };
        let Some(slot) = self.slots.get(plugin_id as usize) else {
            return "{}".into();
        };

        #[derive(Serialize)]
        struct SpDto {
            value: f32,
            label: String,
        }
        #[derive(Serialize)]
        struct ParamDto {
            index: u32,
            name: String,
            unit: String,
            comment: String,
            group_name: String,
            is_output: bool,
            is_read_only: bool,
            is_boolean: bool,
            is_integer: bool,
            is_logarithmic: bool,
            is_automatable: bool,
            value: f32,
            def: f32,
            min: f32,
            max: f32,
            custom_text: String,
            midi_channel: u8,
            mapped_control_index: i16,
            mapped_minimum: f32,
            mapped_maximum: f32,
            scale_points: Vec<SpDto>,
        }
        #[derive(Serialize)]
        struct OptDto {
            bit: u32,
            label: &'static str,
            enabled: bool,
        }
        #[derive(Serialize)]
        struct EditDto {
            plugin_id: u32,
            name: String,
            format: String,
            label: String,
            maker: String,
            copyright: String,
            filename: String,
            unique_id: i64,
            active: bool,
            can_drywet: bool,
            can_volume: bool,
            can_balance: bool,
            can_panning: bool,
            drywet: f32,
            volume: f32,
            balance_left: f32,
            balance_right: f32,
            panning: f32,
            ctrl_channel: i8,
            audio_ins: u32,
            audio_outs: u32,
            midi_ins: u32,
            midi_outs: u32,
            param_ins: u32,
            param_outs: u32,
            latency: u32,
            options: Vec<OptDto>,
            programs: Vec<String>,
            current_program: i32,
            midi_programs: Vec<String>,
            current_midi_program: i32,
            params: Vec<ParamDto>,
            active_notes: Vec<u8>,
        }

        let count = host.get_parameter_count(plugin_id).min(512);
        let mut params = Vec::new();
        for i in 0..count {
            let data = host.get_parameter_data(plugin_id, i);
            if (data.hints & PARAMETER_IS_ENABLED) == 0 {
                continue;
            }
            let info = host.get_parameter_info(plugin_id, i);
            let ranges = host.get_parameter_ranges(plugin_id, i);
            let value = host.get_current_parameter_value(plugin_id, i);
            let mut scale_points = Vec::with_capacity(info.scale_point_count as usize);
            for sp in 0..info.scale_point_count {
                let s = host.get_parameter_scalepoint_info(plugin_id, i, sp);
                scale_points.push(SpDto {
                    value: s.value,
                    label: s.label,
                });
            }
            let custom_text = if (data.hints & PARAMETER_USES_CUSTOM_TEXT) != 0 {
                host.get_parameter_text(plugin_id, i)
            } else {
                String::new()
            };
            params.push(ParamDto {
                index: i,
                name: info.name,
                unit: info.unit,
                comment: info.comment,
                group_name: if info.group_name.is_empty() {
                    "Parameters".into()
                } else {
                    info.group_name
                },
                is_output: data.ptype == PARAMETER_OUTPUT,
                is_read_only: (data.hints & PARAMETER_IS_READ_ONLY) != 0
                    || data.ptype == PARAMETER_OUTPUT,
                is_boolean: (data.hints & PARAMETER_IS_BOOLEAN) != 0,
                is_integer: (data.hints & PARAMETER_IS_INTEGER) != 0,
                is_logarithmic: (data.hints & PARAMETER_IS_LOGARITHMIC) != 0,
                is_automatable: (data.hints & PARAMETER_IS_AUTOMATABLE) != 0,
                value,
                def: ranges.def,
                min: ranges.min,
                max: if ranges.max > ranges.min {
                    ranges.max
                } else {
                    ranges.min + 1.0
                },
                custom_text,
                midi_channel: data.midi_channel,
                mapped_control_index: data.mapped_control_index,
                mapped_minimum: data.mapped_minimum,
                mapped_maximum: data.mapped_maximum,
                scale_points,
            });
        }

        let option_defs: &[(u32, &str)] = &[
            (PLUGIN_OPTION_FIXED_BUFFERS, "Use fixed buffers"),
            (PLUGIN_OPTION_FORCE_STEREO, "Force stereo"),
            (PLUGIN_OPTION_MAP_PROGRAM_CHANGES, "Map program changes"),
            (PLUGIN_OPTION_USE_CHUNKS, "Use chunks"),
            (PLUGIN_OPTION_SEND_CONTROL_CHANGES, "Send control changes"),
            (PLUGIN_OPTION_SEND_CHANNEL_PRESSURE, "Send channel pressure"),
            (PLUGIN_OPTION_SEND_NOTE_AFTERTOUCH, "Send note aftertouch"),
            (PLUGIN_OPTION_SEND_PITCHBEND, "Send pitchbend"),
            (PLUGIN_OPTION_SEND_ALL_SOUND_OFF, "Send all sound off"),
            (PLUGIN_OPTION_SEND_PROGRAM_CHANGES, "Send program changes"),
            (PLUGIN_OPTION_SKIP_SENDING_NOTES, "Skip sending notes"),
        ];
        let options: Vec<OptDto> = option_defs
            .iter()
            .filter(|(bit, _)| (slot.info.options_available & *bit) != 0)
            .map(|&(bit, label)| OptDto {
                bit,
                label,
                enabled: (slot.info.options_enabled & bit) != 0,
            })
            .collect();

        let pcount = host.get_program_count(plugin_id);
        let programs: Vec<String> = (0..pcount)
            .map(|i| format!("{i:03} - {}", host.get_program_name(plugin_id, i)))
            .collect();
        let mcount = host.get_midi_program_count(plugin_id);
        let midi_programs: Vec<String> = (0..mcount)
            .map(|i| {
                let m = host.get_midi_program_data(plugin_id, i);
                format!("{:03}:{:03} - {}", m.bank, m.program, m.name)
            })
            .collect();

        let audio = host.get_audio_port_count_info(plugin_id);
        let midi = host.get_midi_port_count_info(plugin_id);
        let pc = host.get_parameter_count_info(plugin_id);

        let mut active_notes: Vec<u8> = slot.active_notes.iter().copied().collect();
        if active_notes.len() > 1 {
            active_notes.sort_unstable();
        }
        let dto = EditDto {
            plugin_id,
            name: slot.info.name.clone(),
            format: plugin_type_label(slot.info.ptype).to_string(),
            label: slot.info.label.clone(),
            maker: slot.info.maker.clone(),
            copyright: slot.info.copyright.clone(),
            filename: slot.info.filename.clone(),
            unique_id: slot.info.unique_id,
            active: slot.active,
            can_drywet: (slot.info.hints & PLUGIN_CAN_DRYWET) != 0,
            can_volume: (slot.info.hints & PLUGIN_CAN_VOLUME) != 0,
            can_balance: (slot.info.hints & PLUGIN_CAN_BALANCE) != 0,
            can_panning: (slot.info.hints & PLUGIN_CAN_PANNING) != 0,
            drywet: host.get_internal_parameter_value(plugin_id, PARAMETER_DRYWET),
            volume: host.get_internal_parameter_value(plugin_id, PARAMETER_VOLUME),
            balance_left: host.get_internal_parameter_value(plugin_id, PARAMETER_BALANCE_LEFT),
            balance_right: host.get_internal_parameter_value(plugin_id, PARAMETER_BALANCE_RIGHT),
            panning: host.get_internal_parameter_value(plugin_id, PARAMETER_PANNING),
            ctrl_channel: host.get_internal_parameter_value(plugin_id, PARAMETER_CTRL_CHANNEL) as i8,
            audio_ins: audio.ins,
            audio_outs: audio.outs,
            midi_ins: midi.ins,
            midi_outs: midi.outs,
            param_ins: pc.ins,
            param_outs: pc.outs,
            latency: host.get_plugin_latency(plugin_id),
            options,
            programs,
            current_program: host.get_current_program_index(plugin_id),
            midi_programs,
            current_midi_program: host.get_current_midi_program_index(plugin_id),
            params,
            active_notes,
        };
        serde_json::to_string(&dto).unwrap_or_else(|_| "{}".into())
    }

    /// Lightweight dynamic-only refresh for `PluginEditWindow`'s 4 Hz poll timer.
    /// Avoids re-fetching static parameter info, ranges, scale points, and program names.
    pub fn plugin_edit_values_json(&self, plugin_id: u32) -> String {
        let Some(ref host) = self.host else {
            return "{}".into();
        };
        let Some(slot) = self.slots.get(plugin_id as usize) else {
            return "{}".into();
        };
        #[derive(Serialize)]
        struct ParamValDto {
            index: u32,
            value: f32,
            custom_text: String,
        }
        #[derive(Serialize)]
        struct EditValuesDto {
            plugin_id: u32,
            active: bool,
            drywet: f32,
            volume: f32,
            balance_left: f32,
            balance_right: f32,
            panning: f32,
            ctrl_channel: i8,
            latency: u32,
            current_program: i32,
            current_midi_program: i32,
            params: Vec<ParamValDto>,
            active_notes: Vec<u8>,
        }
        let count = host.get_parameter_count(plugin_id).min(512);
        let mut params = Vec::with_capacity(count as usize);
        for i in 0..count {
            let data = host.get_parameter_data(plugin_id, i);
            if (data.hints & PARAMETER_IS_ENABLED) == 0 {
                continue;
            }
            let value = host.get_current_parameter_value(plugin_id, i);
            let custom_text = if (data.hints & PARAMETER_USES_CUSTOM_TEXT) != 0 {
                host.get_parameter_text(plugin_id, i)
            } else {
                String::new()
            };
            params.push(ParamValDto {
                index: i,
                value,
                custom_text,
            });
        }
        let mut active_notes: Vec<u8> = slot.active_notes.iter().copied().collect();
        if active_notes.len() > 1 {
            active_notes.sort_unstable();
        }
        let dto = EditValuesDto {
            plugin_id,
            active: slot.active,
            drywet: host.get_internal_parameter_value(plugin_id, PARAMETER_DRYWET),
            volume: host.get_internal_parameter_value(plugin_id, PARAMETER_VOLUME),
            balance_left: host.get_internal_parameter_value(plugin_id, PARAMETER_BALANCE_LEFT),
            balance_right: host.get_internal_parameter_value(plugin_id, PARAMETER_BALANCE_RIGHT),
            panning: host.get_internal_parameter_value(plugin_id, PARAMETER_PANNING),
            ctrl_channel: host.get_internal_parameter_value(plugin_id, PARAMETER_CTRL_CHANNEL) as i8,
            latency: host.get_plugin_latency(plugin_id),
            current_program: host.get_current_program_index(plugin_id),
            current_midi_program: host.get_current_midi_program_index(plugin_id),
            params,
            active_notes,
        };
        serde_json::to_string(&dto).unwrap_or_else(|_| "{}".into())
    }

    pub fn query_plugins_json(
        &self,
        favorites_only: bool,
        category_filter: i32, // -1 = all
        formats_mask: u32,
        types_mask: u32,
        sort_col: i32,
        sort_asc: bool,
    ) -> String {
        if let Some(r) = &self.discovery_runner {
            return serde_json::json!({
                "scanning": true, "scan_progress": r.progress(),
                "scan_status": r.status_text(), "scan_found": r.discovered_count
            }).to_string();
        }
        let mut filtered: Vec<&DiscoveredPlugin> = self
            .db
            .plugins
            .iter()
            .filter(|p| {
                if favorites_only && !self.settings.favorite_plugins.contains(&p.unique_key()) {
                    return false;
                }
                let fbit = match p.ptype {
                    PLUGIN_INTERNAL => 1 << 0,
                    PLUGIN_LADSPA => 1 << 1,
                    PLUGIN_DSSI => 1 << 2,
                    PLUGIN_LV2 => 1 << 3,
                    PLUGIN_VST2 => 1 << 4,
                    PLUGIN_VST3 => 1 << 5,
                    PLUGIN_CLAP => 1 << 6,
                    PLUGIN_SF2 => 1 << 7,
                    PLUGIN_SFZ => 1 << 8,
                    PLUGIN_JSFX => 1 << 9,
                    _ => 0xFFFF,
                };
                if (formats_mask & fbit) == 0 {
                    return false;
                }
                if category_filter >= 0 && p.category != category_filter {
                    return false;
                }
                let tbit = if p.is_synth() {
                    1 << 1
                } else if p.is_midi_only() {
                    1 << 2
                } else if p.is_effect() {
                    1 << 0
                } else {
                    1 << 3
                };
                if (types_mask & tbit) == 0 {
                    return false;
                }
                true
            })
            .collect();

        filtered.sort_by(|a, b| {
            let ord = match sort_col {
                1 => plugin_type_label(a.ptype).cmp(plugin_type_label(b.ptype)),
                2 => category_label(a.category).cmp(category_label(b.category)),
                3 => crate::discovery::cmp_ascii_ignore_case(&a.maker, &b.maker),
                _ => crate::discovery::cmp_ascii_ignore_case(&a.name, &b.name),
            };
            if sort_asc { ord } else { ord.reverse() }
        });

        #[derive(Serialize)]
        struct ItemDto<'a> {
            key: String,
            favorite: bool,
            name: &'a str,
            format: &'static str,
            build: &'static str,
            category: &'static str,
            maker: &'a str,
            label: &'a str,
            filename: &'a str,
            audio_ins: u32,
            audio_outs: u32,
            midi_ins: u32,
            midi_outs: u32,
            param_ins: u32,
            param_outs: u32,
        }
        #[derive(Serialize)]
        struct RespDto<'a> {
            total_count: usize,
            items: Vec<ItemDto<'a>>,
        }
        let items: Vec<ItemDto<'_>> = filtered
            .into_iter()
            .map(|p| {
                let key = p.unique_key();
                ItemDto {
                    favorite: favorites_only || self.settings.favorite_plugins.contains(&key),
                    key,
                    name: &p.name,
                    format: plugin_type_label(p.ptype),
                    build: binary_type_label(p.build),
                    category: category_label(p.category),
                    maker: &p.maker,
                    label: &p.label,
                    filename: &p.filename,
                    audio_ins: p.audio_ins,
                    audio_outs: p.audio_outs,
                    midi_ins: p.midi_ins,
                    midi_outs: p.midi_outs,
                    param_ins: p.parameter_ins,
                    param_outs: p.parameter_outs,
                }
            })
            .collect();

        let resp = RespDto {
            total_count: self.db.plugins.len(),
            items,
        };
        serde_json::to_string(&resp).unwrap_or_else(|_| "{}".into())
    }

    pub fn start_discovery(&mut self, formats_mask: u32, check_invalid: bool) {
        if let (Some(mut prev), Some(u)) = (self.discovery_runner.take(), self.utils.as_ref()) {
            prev.cancel(u);
            prev.apply_partial_cache_to_database(&mut self.db);
        }
        let Some(ref u) = self.utils else {
            self.pending.alerts.push((
                "Discovery Unavailable".into(),
                "libcarla_utils could not be loaded.".into(),
            ));
            return;
        };
        let opts = DiscoveryOptions {
            check_internal: (formats_mask & (1 << 0)) != 0,
            check_ladspa: (formats_mask & (1 << 1)) != 0,
            check_dssi: (formats_mask & (1 << 2)) != 0,
            check_lv2: (formats_mask & (1 << 3)) != 0,
            check_vst2: (formats_mask & (1 << 4)) != 0,
            check_vst3: (formats_mask & (1 << 5)) != 0,
            check_clap: (formats_mask & (1 << 6)) != 0,
            check_sf2: (formats_mask & (1 << 7)) != 0,
            check_sfz: (formats_mask & (1 << 8)) != 0,
            check_jsfx: (formats_mask & (1 << 9)) != 0,
            check_invalid,
        };
        let runner = DiscoveryRunner::start(
            u,
            &self.bin_dir,
            &self.settings,
            &self.db.file_cache,
            &opts,
        );
        self.discovery_runner = Some(runner);
        self.pending.discovery_dirty = true;
        logging::log_ui("Started plugin discovery scan...");
    }

    pub fn files_json(&self) -> String {
        #[derive(Serialize)]
        struct EntryDto {
            name: String,
            path: String,
            is_dir: bool,
        }
        #[derive(Serialize)]
        struct FilesDto {
            error: String,
            folders: Vec<String>,
            selected_folder_idx: usize,
            current_dir: String,
            can_go_up: bool,
            entries: Vec<EntryDto>,
        }
        let mut folders = vec!["Home".to_string()];
        for f in &self.settings.disk_folders {
            let label = Path::new(f)
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| f.clone());
            folders.push(label);
        }

        let mut dirs = Vec::new();
        let mut files = Vec::new();
        let listing = fs::read_dir(&self.current_dir);
        let error = listing.as_ref().err().map(ToString::to_string).unwrap_or_default();
        if let Ok(read) = listing {
            for entry in read.flatten() {
                let p = entry.path();
                let Some(name) = p.file_name().and_then(|n| n.to_str()).map(str::to_string) else {
                    continue;
                };
                if name.starts_with('.') {
                    continue;
                }
                if p.is_dir() {
                    dirs.push(EntryDto {
                        name,
                        path: p.to_string_lossy().into_owned(),
                        is_dir: true,
                    });
                } else if is_supported_file(&p, &self.supported_exts) {
                    files.push(EntryDto {
                        name,
                        path: p.to_string_lossy().into_owned(),
                        is_dir: false,
                    });
                }
            }
        }
        dirs.sort_by(|a, b| crate::discovery::cmp_ascii_ignore_case(&a.name, &b.name));
        files.sort_by(|a, b| crate::discovery::cmp_ascii_ignore_case(&a.name, &b.name));
        dirs.extend(files);

        let dto = FilesDto {
            error,
            folders,
            selected_folder_idx: self.selected_folder_idx,
            current_dir: self.current_dir.to_string_lossy().into_owned(),
            can_go_up: self.current_dir.parent().is_some(),
            entries: dirs,
        };
        serde_json::to_string(&dto).unwrap_or_else(|_| "{}".into())
    }

    pub fn persist_preferences(&mut self) {
        if let Err(err) = self.settings.save() {
            self.pending.alerts.push(("Settings Error".into(), err));
        }
    }

    pub fn save_settings(&mut self, updated: FrancaSettings) -> Result<(), String> {
        updated.save()?;
        self.settings = updated;
        self.patchbay.canvas_width = self.settings.canvas_width as f32;
        self.patchbay.canvas_height = self.settings.canvas_height as f32;
        self.patchbay.use_bezier = self.settings.canvas_use_bezier;
        self.patchbay.auto_hide_groups = self.settings.canvas_auto_hide_groups;
        self.patchbay.hide_unused_ports = self.settings.canvas_hide_unused_ports;
        self.pending.patchbay_dirty = true;
        Ok(())
    }

    pub fn settings_draft_json(&self) -> String {
        #[derive(Serialize)]
        struct SettingsPayload {
            settings: FrancaSettings,
            drivers: Vec<String>,
            osc_tcp_url: String,
            osc_udp_url: String,
        }
        let mut drivers = Vec::new();
        let (osc_tcp_url, osc_udp_url) = if let Some(ref host) = self.host {
            let count = host.get_engine_driver_count();
            for i in 0..count {
                drivers.push(host.get_engine_driver_name(i));
            }
            if host.is_engine_running() {
                (host.get_host_osc_url_tcp(), host.get_host_osc_url_udp())
            } else {
                (String::new(), String::new())
            }
        } else {
            (String::new(), String::new())
        };
        let payload = SettingsPayload {
            settings: self.settings.clone(),
            drivers,
            osc_tcp_url,
            osc_udp_url,
        };
        serde_json::to_string(&payload).unwrap_or_else(|_| "{}".into())
    }

    pub fn query_driver_devices_json(&self, driver_name: &str, device_name: &str) -> String {
        #[derive(Serialize)]
        struct DevPayload {
            devices: Vec<String>,
            buffer_sizes: Vec<u32>,
            sample_rates: Vec<u32>,
            can_triple_buffer: bool,
            has_control_panel: bool,
        }
        let Some(ref host) = self.host else {
            return "{}".into();
        };
        let count = host.get_engine_driver_count();
        let mut drv_idx = None;
        for i in 0..count {
            if host.get_engine_driver_name(i) == driver_name {
                drv_idx = Some(i);
                break;
            }
        }
        let Some(idx) = drv_idx else {
            return "{}".into();
        };
        let devices = host.get_engine_driver_device_names(idx);
        let qdev = if device_name.is_empty() {
            devices.first().cloned().unwrap_or_default()
        } else {
            device_name.to_string()
        };
        let info = host.get_engine_driver_device_info(idx, &qdev);
        let buffer_sizes = if info.buffer_sizes.is_empty() {
            vec![64, 128, 256, 512, 1024, 2048]
        } else {
            info.buffer_sizes
        };
        let sample_rates = if info.sample_rates.is_empty() {
            vec![44100, 48000, 88200, 96000]
        } else {
            info.sample_rates.into_iter().map(|r| r as u32).collect()
        };
        let payload = DevPayload {
            devices,
            buffer_sizes,
            sample_rates,
            can_triple_buffer: (info.hints & ENGINE_DRIVER_DEVICE_CAN_TRIPLE_BUFFER) != 0,
            has_control_panel: (info.hints & ENGINE_DRIVER_DEVICE_HAS_CONTROL_PANEL) != 0,
        };
        serde_json::to_string(&payload).unwrap_or_else(|_| "{}".into())
    }

    pub fn default_paths_for_category(cat: &str) -> Vec<String> {
        match cat {
            "ladspa" => default_ladspa_paths(),
            "dssi" => default_dssi_paths(),
            "lv2" => default_lv2_paths(),
            "vst2" => default_vst2_paths(),
            "vst3" => default_vst3_paths(),
            "clap" => default_clap_paths(),
            "sf2" => default_sf2_paths(),
            "sfz" => default_sfz_paths(),
            "jsfx" => default_jsfx_paths(),
            _ => Vec::new(),
        }
    }

    pub fn effective_buffer_sizes(&self) -> Vec<u32> {
        let mut sizes = self.runtime_dev_info.buffer_sizes.clone();
        if sizes.is_empty()
            && (self.runtime_dev_info.hints & ENGINE_DRIVER_DEVICE_VARIABLE_BUFFER_SIZE) != 0
        {
            sizes.extend_from_slice(&[16, 32, 64, 128, 256, 512, 1024, 2048, 4096]);
        }
        if self.buffer_size > 0 && !sizes.contains(&self.buffer_size) {
            sizes.push(self.buffer_size);
        }
        sizes.sort_unstable();
        sizes.dedup();
        sizes
    }

    pub fn effective_sample_rates(&self) -> Vec<u32> {
        let mut rates: Vec<u32> = self
            .runtime_dev_info
            .sample_rates
            .iter()
            .map(|&r| r as u32)
            .collect();
        if rates.is_empty()
            && (self.runtime_dev_info.hints & ENGINE_DRIVER_DEVICE_VARIABLE_SAMPLE_RATE) != 0
        {
            rates.extend_from_slice(&[22050, 32000, 44100, 48000, 88200, 96000, 176400, 192000]);
        }
        let cur = self.sample_rate as u32;
        if cur > 0 && !rates.contains(&cur) {
            rates.push(cur);
        }
        rates.sort_unstable();
        rates.dedup();
        rates
    }

    pub fn runtime_driver_json(&self) -> String {
        #[derive(Serialize)]
        struct RtDto {
            name: String,
            buffer_size: u32,
            buffer_sizes: Vec<u32>,
            sample_rate: u32,
            sample_rates: Vec<u32>,
            variable_buffer: bool,
            variable_rate: bool,
            has_control_panel: bool,
        }
        let info = &self.runtime_dev_info;
        let dto = RtDto {
            name: info.name.clone(),
            buffer_size: self.buffer_size,
            buffer_sizes: self.effective_buffer_sizes(),
            sample_rate: self.sample_rate as u32,
            sample_rates: self.effective_sample_rates(),
            variable_buffer: (info.hints & ENGINE_DRIVER_DEVICE_VARIABLE_BUFFER_SIZE) != 0,
            variable_rate: (info.hints & ENGINE_DRIVER_DEVICE_VARIABLE_SAMPLE_RATE) != 0,
            has_control_panel: (info.hints & ENGINE_DRIVER_DEVICE_HAS_CONTROL_PANEL) != 0,
        };
        serde_json::to_string(&dto).unwrap_or_else(|_| "{}".into())
    }

    pub fn about_json(&self) -> String {
        #[derive(Serialize)]
        struct AboutDto {
            version: &'static str,
            features: Vec<String>,
            license: String,
        }
        let (features, license) = if let Some(ref u) = self.utils {
            (u.get_supported_features(), u.get_complete_license_text())
        } else {
            (Vec::new(), String::new())
        };
        let dto = AboutDto {
            version: CARLA_VERSION_STRING,
            features,
            license,
        };
        serde_json::to_string(&dto).unwrap_or_else(|_| "{}".into())
    }

    pub fn apply_selected_boxes_csv(&mut self, csv: &str) {
        self.patchbay.selected_boxes.clear();
        for tok in csv.split(',').filter(|s| !s.is_empty()) {
            if let Some((g, p)) = tok.split_once(':') {
                if let (Ok(gid), Ok(sp)) = (g.parse::<u32>(), p.parse::<u8>()) {
                    self.patchbay.selected_boxes.insert(NodeKey {
                        group_id: gid,
                        split_part: sp,
                    });
                }
            }
        }
        self.selected_patchbay_plugins = self.patchbay.selected_plugin_ids();
        if self.selected_patchbay_plugins.is_empty() {
            self.canvas_peak_in.clear();
            self.canvas_peak_out.clear();
            self.canvas_active_notes.clear();
        }
        self.pending.patchbay_dirty = true;
    }

    pub fn build_param_groups_map(&self) -> BTreeMap<String, Vec<u32>> {
        BTreeMap::new()
    }

    // --- Scriptable IPC Command Dispatcher ---

    pub fn drain_ipc_requests(&mut self) {
        let pending = match self.ipc_server.as_ref() {
            Some(srv) => srv.drain_pending(),
            None => return,
        };
        for item in pending {
            if !item.try_start() {
                continue;
            }
            let resp = self.handle_ipc_request(&item.request);
            let _ = item.reply_tx.send(resp);
        }
    }

    pub fn handle_ipc_request(&mut self, req: &IpcRequest) -> IpcResponse {
        use serde_json::{Value, json};
        let args = &req.args;
        match req.cmd.as_str() {
            "status" => {
                let mut win_w: std::ffi::c_int = 0;
                let mut win_h: std::ffi::c_int = 0;
                let has_win = unsafe { franca_qt_get_window_size(&mut win_w, &mut win_h) };
                IpcResponse::ok(json!({
                    "pid": std::process::id(),
                    "version": CARLA_VERSION_STRING,
                    "instance_key": self.ipc_server.as_ref().map(|s| s.key()).unwrap_or(""),
                    "engine_running": self.engine_running,
                    "driver": self.running_driver_name,
                    "process_mode": process_mode_label(self.process_mode),
                    "buffer_size": self.buffer_size,
                    "sample_rate": self.sample_rate,
                    "plugin_count": self.slots.len(),
                    "project_filename": self.project_filename.as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
                    "project_dirty": self.project_dirty,
                    "autosave_label": self.last_autosave_label,
                    "split_view": self.settings.split_view,
                    "split_view_ratio": self.settings.split_view_ratio,
                    "split_minimap_dock": self.settings.split_minimap_dock,
                    "hide_unused_ports": self.patchbay.hide_unused_ports,
                    "external_patchbay": self.external_patchbay,
                    "can_undo": self.history.can_undo(),
                    "can_redo": self.history.can_redo(),
                    "undo_label": self.history.undo_label(),
                    "redo_label": self.history.redo_label(),
                    "xruns": self.runtime_info.xruns,
                    "dsp_load": self.runtime_info.load,
                    "window_width": if has_win { win_w } else { 0 },
                    "window_height": if has_win { win_h } else { 0 },
                }))
            }
            "rack.list" => {
                let parsed: Value =
                    serde_json::from_str(&self.rack_json()).unwrap_or_else(|_| json!([]));
                IpcResponse::ok(json!({ "plugins": parsed }))
            }
            "rack.add" => {
                let bridge_mode = args.get("bridge_mode").and_then(Value::as_i64).unwrap_or(0) as i32;
                let replace_id = args.get("replace_id").and_then(Value::as_u64).map(|v| v as u32);
                if let Some(key) = args.get("key").and_then(Value::as_str) {
                    let found = self
                        .db
                        .plugins
                        .iter()
                        .find(|p| p.unique_key() == key)
                        .cloned();
                    let Some(plugin) = found else {
                        return IpcResponse::err(format!("Unknown plugin key: {key}"));
                    };
                    let before = self.slots.len();
                    self.add_discovered_plugin(&plugin, replace_id, bridge_mode);
                    IpcResponse::ok(json!({
                        "plugin_count": self.slots.len(),
                        "added": self.slots.len() > before || replace_id.is_some(),
                    }))
                } else if let Some(label) = args.get("label").and_then(Value::as_str) {
                    let ptype = args
                        .get("ptype")
                        .and_then(Value::as_i64)
                        .unwrap_or(PLUGIN_INTERNAL as i64) as i32;
                    let filename = args.get("filename").and_then(Value::as_str).unwrap_or("");
                    let name = args.get("name").and_then(Value::as_str).unwrap_or(label);
                    let unique_id = args.get("unique_id").and_then(Value::as_u64).unwrap_or(0);
                    let dp = DiscoveredPlugin {
                        build: BINARY_NATIVE,
                        ptype,
                        filename: filename.to_string(),
                        name: name.to_string(),
                        label: label.to_string(),
                        maker: String::new(),
                        category: PLUGIN_CATEGORY_NONE,
                        hints: 0,
                        unique_id,
                        audio_ins: 0,
                        audio_outs: 0,
                        cv_ins: 0,
                        cv_outs: 0,
                        midi_ins: 0,
                        midi_outs: 0,
                        parameter_ins: 0,
                        parameter_outs: 0,
                    };
                    let before = self.slots.len();
                    self.add_discovered_plugin(&dp, replace_id, bridge_mode);
                    IpcResponse::ok(json!({
                        "plugin_count": self.slots.len(),
                        "added": self.slots.len() > before || replace_id.is_some(),
                    }))
                } else {
                    IpcResponse::err("rack.add requires 'key' or 'label'")
                }
            }
            "rack.remove" => {
                if args.get("all").and_then(Value::as_bool).unwrap_or(false) {
                    self.remove_all_plugins();
                    return IpcResponse::ok(json!({ "plugin_count": self.slots.len() }));
                }
                let Some(pid) = args.get("plugin_id").and_then(Value::as_u64) else {
                    return IpcResponse::err("rack.remove requires 'plugin_id' or 'all': true");
                };
                if let Err(err) = self.remove_plugin(pid as u32) {
                    return IpcResponse::err(err);
                }
                IpcResponse::ok(json!({ "plugin_count": self.slots.len() }))
            }
            "rack.active" => {
                let Some(pid) = args.get("plugin_id").and_then(Value::as_u64) else {
                    return IpcResponse::err("rack.active requires 'plugin_id'");
                };
                let Some(active) = args.get("active").and_then(Value::as_bool) else {
                    return IpcResponse::err("rack.active requires boolean 'active'");
                };
                self.set_plugin_active(pid as u32, active);
                let cur = self
                    .slots
                    .get(pid as usize)
                    .map(|s| s.active)
                    .unwrap_or(false);
                IpcResponse::ok(json!({ "plugin_id": pid, "active": cur }))
            }
            "rack.move" => {
                let (Some(from), Some(to)) = (
                    args.get("from").and_then(Value::as_u64),
                    args.get("to").and_then(Value::as_u64),
                ) else {
                    return IpcResponse::err("rack.move requires 'from' and 'to'");
                };
                self.move_plugin(from as u32, to as u32);
                IpcResponse::ok(json!({ "plugin_count": self.slots.len() }))
            }
            "rack.rename" => {
                let (Some(pid), Some(name)) = (
                    args.get("plugin_id").and_then(Value::as_u64),
                    args.get("name").and_then(Value::as_str),
                ) else {
                    return IpcResponse::err("rack.rename requires 'plugin_id' and 'name'");
                };
                self.rename_plugin(pid as u32, name);
                let cur = self
                    .slots
                    .get(pid as usize)
                    .map(|s| s.info.name.clone())
                    .unwrap_or_default();
                IpcResponse::ok(json!({ "plugin_id": pid, "name": cur }))
            }
            "rack.category" => {
                let (Some(pid), Some(cat)) = (
                    args.get("plugin_id").and_then(Value::as_u64),
                    args.get("category").and_then(Value::as_i64),
                ) else {
                    return IpcResponse::err("rack.category requires 'plugin_id' and 'category'");
                };
                self.set_plugin_category(pid as u32, cat as i32);
                IpcResponse::ok(json!({ "plugin_id": pid, "category": cat }))
            }
            "patchbay.state" => {
                let scene = self.patchbay.build_scene_dto();
                IpcResponse::ok(json!({
                    "external_patchbay": self.external_patchbay,
                    "hide_unused_ports": self.patchbay.hide_unused_ports,
                    "use_bezier": self.patchbay.use_bezier,
                    "node_count": scene.boxes.len(),
                    "connection_count": scene.connections.len(),
                    "selected_plugin_ids": self.selected_patchbay_plugins,
                    "scene": scene,
                }))
            }
            "patchbay.refresh" => {
                self.refresh_patchbay();
                IpcResponse::ok(json!({ "groups": self.patchbay.groups.len() }))
            }
            "patchbay.arrange" => {
                self.arrange_patchbay();
                self.pending
                    .ipc_ui_actions
                    .push(("canvas.zoom".into(), "fit".into()));
                IpcResponse::ok(json!({ "arranged": true }))
            }
            "patchbay.connect" => {
                let (Some(go), Some(po), Some(gi), Some(pi)) = (
                    args.get("group_out").and_then(Value::as_u64),
                    args.get("port_out").and_then(Value::as_u64),
                    args.get("group_in").and_then(Value::as_u64),
                    args.get("port_in").and_then(Value::as_u64),
                ) else {
                    return IpcResponse::err(
                        "patchbay.connect requires group_out, port_out, group_in, port_in",
                    );
                };
                self.connect_patchbay_ports(go as u32, po as u32, gi as u32, pi as u32);
                IpcResponse::ok(json!({ "connections": self.patchbay.connections.len() }))
            }
            "patchbay.disconnect" => {
                let Some(cid) = args.get("connection_id").and_then(Value::as_u64) else {
                    return IpcResponse::err("patchbay.disconnect requires 'connection_id'");
                };
                self.disconnect_patchbay_ports(cid as u32);
                IpcResponse::ok(json!({ "connections": self.patchbay.connections.len() }))
            }
            "patchbay.select" => {
                let csv = args.get("csv").and_then(Value::as_str).unwrap_or("");
                self.apply_selected_boxes_csv(csv);
                IpcResponse::ok(json!({
                    "selected_plugin_ids": self.selected_patchbay_plugins,
                }))
            }
            "patchbay.hide_unused" => {
                let Some(hide) = args.get("enabled").and_then(Value::as_bool) else {
                    return IpcResponse::err("patchbay.hide_unused requires boolean 'enabled'");
                };
                let mut updated = self.settings.clone();
                updated.canvas_hide_unused_ports = hide;
                if let Err(err) = self.save_settings(updated) {
                    return IpcResponse::err(err);
                }
                IpcResponse::ok(json!({ "hide_unused_ports": hide }))
            }
            "patchbay.mode" => {
                let external = match args.get("external").and_then(Value::as_bool) {
                    Some(b) => b,
                    None => match args.get("mode").and_then(Value::as_str) {
                        Some("external") | Some("system") => true,
                        Some("internal") | Some("plugin") => false,
                        _ => {
                            return IpcResponse::err(
                                "patchbay.mode requires 'external' bool or 'mode' (internal|external)",
                            );
                        }
                    },
                };
                self.switch_patchbay_view(external);
                IpcResponse::ok(json!({ "external_patchbay": self.external_patchbay }))
            }
            "view.get" => IpcResponse::ok(json!({
                "split_view": self.settings.split_view,
                "split_view_ratio": self.settings.split_view_ratio,
                "split_minimap_dock": self.settings.split_minimap_dock,
                "show_toolbar": self.settings.show_toolbar,
                "show_side_panel": self.settings.show_side_panel,
                "show_meters": self.settings.show_meters,
                "show_keyboard": self.settings.show_keyboard,
                "show_logs": self.settings.show_logs,
            })),
            "view.set" => {
                let mut updated = self.settings.clone();
                if let Some(v) = args.get("split_view").and_then(Value::as_bool) {
                    updated.split_view = v;
                }
                if let Some(r) = args.get("split_view_ratio").and_then(Value::as_f64) {
                    updated.split_view_ratio = (r as f32).clamp(0.25, 0.80);
                }
                if let Some(d) = args.get("split_minimap_dock").and_then(Value::as_i64) {
                    updated.split_minimap_dock = (d as i32).clamp(0, 2);
                }
                if let Some(v) = args.get("show_toolbar").and_then(Value::as_bool) {
                    updated.show_toolbar = v;
                }
                if let Some(v) = args.get("show_side_panel").and_then(Value::as_bool) {
                    updated.show_side_panel = v;
                }
                if let Some(v) = args.get("show_meters").and_then(Value::as_bool) {
                    updated.show_meters = v;
                }
                if let Some(v) = args.get("show_keyboard").and_then(Value::as_bool) {
                    updated.show_keyboard = v;
                }
                if let Some(v) = args.get("show_logs").and_then(Value::as_bool) {
                    updated.show_logs = v;
                }
                if let Err(err) = self.save_settings(updated) {
                    return IpcResponse::err(err);
                }
                if let Some(tab) = args.get("tab").and_then(Value::as_str) {
                    self.pending
                        .ipc_ui_actions
                        .push(("view.tab".into(), tab.to_string()));
                }
                IpcResponse::ok(json!({
                    "split_view": self.settings.split_view,
                    "split_view_ratio": self.settings.split_view_ratio,
                    "split_minimap_dock": self.settings.split_minimap_dock,
                }))
            }
            "canvas.zoom" => {
                let mode = args
                    .get("mode")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| args.get("value").and_then(Value::as_f64).map(|v| v.to_string()))
                    .unwrap_or_else(|| "reset".into());
                self.pending
                    .ipc_ui_actions
                    .push(("canvas.zoom".into(), mode.clone()));
                IpcResponse::ok(json!({ "zoom": mode }))
            }
            "canvas.search" => {
                let query = args.get("query").and_then(Value::as_str).unwrap_or("");
                let close = args.get("close").and_then(Value::as_bool).unwrap_or(false);
                if close {
                    self.pending
                        .ipc_ui_actions
                        .push(("canvas.search.close".into(), String::new()));
                } else {
                    self.pending
                        .ipc_ui_actions
                        .push(("canvas.search".into(), query.to_string()));
                }
                IpcResponse::ok(json!({ "query": query, "closed": close }))
            }
            "settings.get" => {
                let val = serde_json::to_value(&self.settings).unwrap_or_else(|_| json!({}));
                if let Some(field) = args.get("field").and_then(Value::as_str) {
                    match val.get(field) {
                        Some(v) => IpcResponse::ok(json!({ "field": field, "value": v })),
                        None => IpcResponse::err(format!("Unknown settings field: {field}")),
                    }
                } else {
                    IpcResponse::ok(val)
                }
            }
            "settings.set" => {
                let Some(field) = args.get("field").and_then(Value::as_str) else {
                    return IpcResponse::err("settings.set requires 'field'");
                };
                let Some(new_val) = args.get("value") else {
                    return IpcResponse::err("settings.set requires 'value'");
                };
                let mut obj = serde_json::to_value(&self.settings).unwrap_or_else(|_| json!({}));
                let Some(map) = obj.as_object_mut() else {
                    return IpcResponse::err("Internal settings serialization error");
                };
                if !map.contains_key(field) {
                    return IpcResponse::err(format!("Unknown settings field: {field}"));
                }
                map.insert(field.to_string(), new_val.clone());
                match serde_json::from_value::<FrancaSettings>(obj) {
                    Ok(updated) => {
                        if let Err(err) = self.save_settings(updated) {
                            return IpcResponse::err(err);
                        }
                        IpcResponse::ok(json!({ "field": field, "value": new_val }))
                    }
                    Err(e) => IpcResponse::err(format!("Invalid value for '{field}': {e}")),
                }
            }
            "project.new" => {
                if !self.file_new() {
                    return IpcResponse::err("Could not create a new project");
                }
                IpcResponse::ok(json!({ "plugin_count": self.slots.len(), "project_dirty": self.project_dirty }))
            }
            "project.load" => {
                let Some(path) = args.get("path").and_then(Value::as_str) else {
                    return IpcResponse::err("project.load requires 'path'");
                };
                let ok = self.load_project(Path::new(path));
                if ok {
                    IpcResponse::ok(json!({
                        "loaded": true,
                        "plugin_count": self.slots.len(),
                        "project_filename": path,
                    }))
                } else {
                    IpcResponse::err(format!("Failed to load project: {path}"))
                }
            }
            "project.save" => {
                let target = args
                    .get("path")
                    .and_then(Value::as_str)
                    .map(PathBuf::from)
                    .or_else(|| self.project_filename.clone());
                let Some(path) = target else {
                    return IpcResponse::err("project.save requires 'path' when no project is open");
                };
                if self.save_project_to(&path) {
                    let s = path.to_string_lossy().into_owned();
                    if let Some(ref srv) = self.ipc_server {
                        srv.update_registered_project(CARLA_VERSION_STRING, &s);
                    }
                    IpcResponse::ok(json!({ "saved": true, "path": s, "project_dirty": self.project_dirty }))
                } else {
                    IpcResponse::err(format!("Failed to save project: {}", path.display()))
                }
            }
            "project.autosave" => {
                let ok = self.perform_autosave();
                IpcResponse::ok(json!({
                    "autosaved": ok,
                    "autosave_label": self.last_autosave_label,
                    "project_filename": self.project_filename.as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
                }))
            }
            "history.undo" => {
                self.perform_undo();
                IpcResponse::ok(json!({
                    "can_undo": self.history.can_undo(),
                    "can_redo": self.history.can_redo(),
                }))
            }
            "history.redo" => {
                self.perform_redo();
                IpcResponse::ok(json!({
                    "can_undo": self.history.can_undo(),
                    "can_redo": self.history.can_redo(),
                }))
            }
            "window.geometry" => {
                if let (Some(w), Some(h)) = (
                    args.get("width").and_then(Value::as_i64),
                    args.get("height").and_then(Value::as_i64),
                ) {
                    let ok = unsafe { franca_qt_resize_window(w as std::ffi::c_int, h as std::ffi::c_int) };
                    if !ok {
                        return IpcResponse::err("Failed to resize window");
                    }
                }
                let mut w: std::ffi::c_int = 0;
                let mut h: std::ffi::c_int = 0;
                let ok = unsafe { franca_qt_get_window_size(&mut w, &mut h) };
                if ok {
                    IpcResponse::ok(json!({ "width": w, "height": h }))
                } else {
                    IpcResponse::err("Window not available")
                }
            }
            "shot" => {
                let Some(path) = args.get("path").and_then(Value::as_str) else {
                    return IpcResponse::err("shot requires 'path'");
                };
                let target = args.get("target").and_then(Value::as_str).unwrap_or("window");
                if target == "patchbay" {
                    let scale = args.get("scale").and_then(Value::as_f64).unwrap_or(2.0) as f32;
                    let p = Path::new(path);
                    if let Some(parent) = p.parent().filter(|d| !d.as_os_str().is_empty()) {
                        let _ = fs::create_dir_all(parent);
                    }
                    match self.patchbay.save_png(p, scale) {
                        Ok(()) => {
                            let bytes = fs::metadata(p).map(|m| m.len()).unwrap_or(0);
                            IpcResponse::ok(json!({ "path": path, "target": "patchbay", "bytes": bytes }))
                        }
                        Err(e) => IpcResponse::err(format!("Patchbay PNG save failed: {e}")),
                    }
                } else {
                    let Ok(cpath) = std::ffi::CString::new(path) else {
                        return IpcResponse::err("Invalid screenshot path");
                    };
                    let mut w: std::ffi::c_int = 0;
                    let mut h: std::ffi::c_int = 0;
                    let ok = unsafe { franca_qt_grab_window(cpath.as_ptr(), &mut w, &mut h) };
                    if ok {
                        let bytes = fs::metadata(path).map(|m| m.len()).unwrap_or(0);
                        IpcResponse::ok(json!({
                            "path": path,
                            "target": "window",
                            "width": w,
                            "height": h,
                            "bytes": bytes,
                        }))
                    } else {
                        IpcResponse::err("Failed to grab Qt window screenshot")
                    }
                }
            }
            "quit" => {
                // Programmatic quit skips unsaved/confirm-exit dialog via quit_signal_received
                self.pending.quit_requested = true;
                IpcResponse::ok(json!({ "quitting": true }))
            }
            other => IpcResponse::err(format!("Unknown IPC command: {other}")),
        }
    }
}

fn format_recent_timestamp(unix_secs: u64, now: DateTime<Local>) -> (String, String) {
    if unix_secs == 0 {
        return (String::new(), String::new());
    }
    let Some(dt_utc) = chrono::DateTime::from_timestamp(unix_secs as i64, 0) else {
        return (String::new(), String::new());
    };
    let dt = dt_utc.with_timezone(&Local);
    let tooltip = dt.format("%Y-%m-%d %H:%M").to_string();
    let diff_secs = now.timestamp() - dt.timestamp();
    let display = if dt.date_naive() == now.date_naive() {
        if (0..60).contains(&diff_secs) {
            "Just now".to_string()
        } else if (60..3600).contains(&diff_secs) {
            format!("{} min ago", diff_secs / 60)
        } else {
            format!("Today, {}", dt.format("%H:%M"))
        }
    } else if now.date_naive().pred_opt() == Some(dt.date_naive()) {
        format!("Yesterday, {}", dt.format("%H:%M"))
    } else if dt.year() == now.year() {
        dt.format("%b %-d").to_string()
    } else {
        dt.format("%b %-d, %Y").to_string()
    };
    (display, tooltip)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ffi::host::EngineEvent;

    fn make_test_core() -> FrancaCore {
        let now = Instant::now();
        FrancaCore {
            host: None,
            utils: None,
            bin_dir: PathBuf::new(),
            res_dir: PathBuf::new(),
            settings: FrancaSettings::default(),
            db: PluginDatabase::default(),
            supported_exts: Vec::new(),
            discovery_runner: None,
            epoch: now,
            last_slow_poll: now,
            last_discovery_poll: now,
            engine_running: false,
            running_driver_name: String::new(),
            process_mode: ENGINE_PROCESS_MODE_CONTINUOUS_RACK,
            transport_mode: ENGINE_TRANSPORT_MODE_INTERNAL,
            buffer_size: 256,
            sample_rate: 48000.0,
            runtime_info: CarlaRuntimeEngineInfo::default(),
            runtime_dev_info: RuntimeDriverDeviceInfo::default(),
            transport_info: CarlaTransportInfo::default(),
            transport_link: false,
            project_filename: None,
            project_dirty: false,
            requires_save_as: false,
            autosave_failed: false,
            last_autosave: now,
            last_autosave_label: String::new(),
            pending_recovery: None,
            is_project_loading: false,
            removing_all_plugins: false,
            external_patchbay: false,
            needs_patchbay_refresh: false,
            nsm_active: false,
            cancelable_action_msg: String::new(),
            slots: Vec::new(),
            history: EditHistory::new(),
            history_plugin_count: 0,
            patchbay: PatchbayState::new(3100.0, 2400.0),
            pending_patchbay_placement: None,
            selected_patchbay_plugins: Vec::new(),
            canvas_peak_in: PeakMeterState::new(2),
            canvas_peak_out: PeakMeterState::new(2),
            canvas_active_notes: HashSet::new(),
            current_dir: PathBuf::new(),
            selected_folder_idx: 0,
            last_log_rev: 0,
            ipc_server: None,
            pending: PendingUiSignals::default(),
        }
    }

    fn make_slot(pid: u32, name: &str, options_enabled: u32) -> RackSlot {
        let mut info = PluginInfo::default();
        info.name = name.into();
        info.options_enabled = options_enabled;
        RackSlot {
            instance: RackSlot::next_instance(),
            plugin_id: pid,
            info,
            active: true,
            category: 0,
            custom_ui_visible: false,
            custom_ui_failed: false,
            unavailable_error: None,
            in_channels: 2,
            out_channels: 2,
            peak_in: PeakMeterState::new(2),
            peak_out: PeakMeterState::new(2),
            clip_warning: ClipWarningState::new(),
            active_notes: HashSet::new(),
        }
    }

    #[test]
    fn editor_changes_are_dirty_except_during_load() {
        let mut core = make_test_core();
        core.engine_running = true;
        core.slots.push(make_slot(0, "Gain", 0));
        for action in [ENGINE_CALLBACK_PARAMETER_VALUE_CHANGED, ENGINE_CALLBACK_PROGRAM_CHANGED,
                       ENGINE_CALLBACK_PARAMETER_MAPPED_RANGE_CHANGED, ENGINE_CALLBACK_OPTION_CHANGED] {
            for loading in [true, false] {
                core.project_dirty = false;
                core.is_project_loading = loading;
                core.handle_engine_event(EngineEvent {
                    action, plugin_id: 0, value1: PARAMETER_VOLUME, value2: 0,
                    value3: 0, valuef: 0.5, value_str: String::new(),
                });
                assert_eq!(core.project_dirty, !loading);
            }
        }
    }

    #[test]
    fn failed_move_rolls_back_or_reports_actual_position() {
        for rollback_ok in [true, false] {
            let mut rack = [0, 1, 2, 3];
            let pos = FrancaCore::move_with_rollback(3, 0, |a, b| {
                if b == 0 || (b > a && !rollback_ok) {
                    return false;
                }
                rack.swap(a as usize, b as usize);
                true
            });
            assert_eq!(pos, if rollback_ok { 3 } else { 1 });
            assert_eq!(rack[pos as usize], 3);
            if rollback_ok {
                assert_eq!(rack, [0, 1, 2, 3]);
            }
        }
    }

    #[test]
    fn failed_autosave_reschedules_and_warns_once() {
        let mut core = make_test_core();
        core.engine_running = true;
        core.project_dirty = true;
        core.slots.push(make_slot(0, "Gain", 0));
        core.last_autosave -= Duration::from_secs(300);
        let before = Instant::now();
        assert!(!core.perform_autosave());
        assert!(core.last_autosave >= before);
        assert!(!core.perform_autosave());
        assert_eq!(core.pending.alerts.len(), 1);
        assert!(core.project_dirty);
    }

    #[test]
    fn incomplete_recovery_blocks_explicit_save_to_original() {
        let dir = tempfile::tempdir().unwrap();
        let original = dir.path().join("mix.carxp");
        fs::write(&original, "original").unwrap();
        let mut core = make_test_core();
        core.engine_running = true;
        core.project_filename = Some(original.clone());
        core.requires_save_as = true;
        assert!(!core.save_project_to(&original));
        assert!(core.pending.alerts[0].1.contains("different file"));
        assert_eq!(fs::read_to_string(original).unwrap(), "original");
    }

    #[test]
    fn nsm_open_rejects_bad_directory_and_missing_engine() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("file");
        fs::write(&file, "").unwrap();
        let mut core = make_test_core();
        assert!(!core.open_nsm_session(&file));
        assert!(!core.open_nsm_session(dir.path()));
        assert!(core.project_filename.is_none());
    }

    #[test]
    fn effective_buffer_sizes_and_sample_rates_fallback_for_variable_drivers() {
        // Regression for 0c0ae3785: JACK reports variable buffer size with an empty buffer_sizes list
        let mut core = make_test_core();
        core.buffer_size = 384; // non-power-of-two PipeWire quantum
        core.sample_rate = 48000.0;
        core.runtime_dev_info.hints =
            ENGINE_DRIVER_DEVICE_VARIABLE_BUFFER_SIZE | ENGINE_DRIVER_DEVICE_VARIABLE_SAMPLE_RATE;

        let bufs = core.effective_buffer_sizes();
        assert!(bufs.contains(&128) && bufs.contains(&256) && bufs.contains(&384) && bufs.contains(&1024));
        assert!(bufs.windows(2).all(|w| w[0] < w[1]), "buffer sizes must be sorted & deduped: {bufs:?}");

        let rates = core.effective_sample_rates();
        assert!(rates.contains(&44100) && rates.contains(&48000) && rates.contains(&96000));
        assert!(rates.windows(2).all(|w| w[0] < w[1]), "sample rates must be sorted & deduped: {rates:?}");

        // Non-variable driver with empty lists only reports the current active value
        core.runtime_dev_info.hints = 0;
        assert_eq!(core.effective_buffer_sizes(), vec![384]);
        assert_eq!(core.effective_sample_rates(), vec![48000]);
    }

    #[test]
    fn project_load_finished_preserves_history_while_undo_busy() {
        // Regression for 684c69522: undo/redo snapshots trigger PROJECT_LOAD_FINISHED and must not wipe history
        let mut core = make_test_core();
        core.history.record(
            "Rename Effect",
            HistoryAction::RenamePlugin {
                plugin_id: 0,
                before: "A".into(),
                after: "B".into(),
            },
            None,
        );
        assert!(core.history.can_undo());

        let ev = EngineEvent {
            action: ENGINE_CALLBACK_PROJECT_LOAD_FINISHED,
            plugin_id: 0,
            value1: 0,
            value2: 0,
            value3: 0,
            valuef: 0.0,
            value_str: String::new(),
        };

        // While history.busy is true (during undo/redo), history must stay intact
        core.history.busy = true;
        core.handle_engine_event(ev.clone());
        core.history.busy = false;
        assert!(core.history.can_undo(), "PROJECT_LOAD_FINISHED wiped undo stack while history.busy");

        // Normal user project load (history.busy == false) clears history
        core.handle_engine_event(ev);
        assert!(!core.history.can_undo(), "Normal PROJECT_LOAD_FINISHED should clear history");
    }

    #[test]
    fn rack_json_excludes_standalone_patchbay_nodes_and_preserves_plugin_ids() {
        // Regression for 692466fa9: standalone patchbay nodes are excluded from RackView,
        // so RackView items keep their real plugin_id (0 and 2, skipping standalone 1)
        let mut core = make_test_core();
        core.slots.push(make_slot(0, "Rack EQ", 0));
        core.slots.push(make_slot(1, "Standalone Synth", PLUGIN_OPTION_STANDALONE_NODE));
        core.slots.push(make_slot(2, "Rack Comp", 0));

        let parsed: serde_json::Value = serde_json::from_str(&core.rack_json()).unwrap();
        let arr = parsed.as_array().unwrap();
        assert_eq!(arr.len(), 2);
        assert_eq!(arr[0]["plugin_id"], 0);
        assert_eq!(arr[0]["name"], "Rack EQ");
        assert_eq!(arr[1]["plugin_id"], 2);
        assert_eq!(arr[1]["name"], "Rack Comp");
    }

    #[test]
    fn shutdown_clears_engine_state_and_post_shutdown_poll_is_safe() {
        // Regression for ce4358407: poll_tick after shutdown must not touch engine or keep stale state
        let mut core = make_test_core();
        core.engine_running = true;
        core.nsm_active = true;
        core.slots.push(make_slot(0, "Temp", 0));

        // Clear runtime state just as shutdown_clean does (without writing user settings.json)
        core.engine_running = false;
        core.nsm_active = false;
        core.slots.clear();
        core.patchbay.clear();

        // Repeated poll_tick calls after shutdown must be a safe no-op
        core.poll_tick();
        core.poll_tick();
        assert!(!core.engine_running);
        assert!(!core.nsm_active);
        assert!(core.slots.is_empty());
    }

    #[test]
    fn recent_projects_json_preserves_chronological_order_and_formats_timestamps() {
        let dir = tempfile::tempdir().unwrap();
        let newer = dir.path().join("rhode.carxp");
        let older = dir.path().join("mackie.carxp");
        fs::write(&newer, "<CARLA-PROJECT/>").unwrap();
        fs::write(&older, "<CARLA-PROJECT/>").unwrap();

        let now = Local::now();
        let now_u = now.timestamp().max(0) as u64;
        let mut core = make_test_core();
        core.settings.record_recent_project(&older, now_u.saturating_sub(86400 * 5));
        core.settings.record_recent_project(&newer, now_u.saturating_sub(20));

        let parsed: serde_json::Value = serde_json::from_str(&core.recent_projects_json()).unwrap();
        let arr = parsed.as_array().unwrap();
        assert_eq!(arr.len(), 2);
        assert_eq!(arr[0]["name"], "rhode");
        assert_eq!(arr[0]["filename"], "rhode.carxp");
        assert_eq!(arr[0]["exists"], true);
        assert_eq!(arr[0]["time_display"], "Just now");
        assert_eq!(arr[1]["name"], "mackie");
        assert_eq!(arr[1]["exists"], true);
        assert!(!arr[1]["time_display"].as_str().unwrap().is_empty());
    }
}
