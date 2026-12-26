// SPDX-License-Identifier: GPL-2.0-or-later

#![allow(dead_code)]

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::ffi::dirs_home;
use crate::ffi::host::CarlaHost;
use crate::ffi::types::*;

pub const MAX_RECENT_PROJECTS: usize = 15;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct RecentProject {
    pub path: String,
    pub last_opened_unix: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct DriverDeviceSettings {
    pub device: String,
    pub buffer_size: u32,
    pub sample_rate: u32,
    pub triple_buffer: bool,
}

impl Default for DriverDeviceSettings {
    fn default() -> Self {
        Self {
            device: String::new(),
            buffer_size: 512,
            sample_rate: 44100,
            triple_buffer: false,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct FrancaSettings {
    // Main
    pub project_folder: String,
    pub refresh_interval_ms: u32,
    pub confirm_exit: bool,
    pub show_logs: bool,
    pub experimental: bool,
    pub dark_theme: bool,
    pub autosave_enabled: bool,
    pub autosave_interval_secs: u32,
    pub max_autosaves: u32,

    // Canvas
    pub canvas_theme: String,
    pub canvas_width: u32,
    pub canvas_height: u32,
    pub canvas_use_bezier: bool,
    pub canvas_auto_hide_groups: bool,
    pub canvas_auto_select_items: bool,
    pub canvas_eye_candy: bool,
    pub canvas_inline_displays: bool,
    pub canvas_hide_unused_ports: bool,

    // Engine
    pub audio_driver: String,
    pub process_mode: i32,
    pub transport_mode: i32,
    pub transport_extra: String,
    pub force_stereo: bool,
    pub prefer_plugin_bridges: bool,
    pub prefer_ui_bridges: bool,
    pub manage_uis: bool,
    pub uis_always_on_top: bool,
    pub max_parameters: u32,
    pub reset_xruns: bool,
    pub ui_bridges_timeout: u32,
    pub driver_settings: BTreeMap<String, DriverDeviceSettings>,

    // OSC
    pub osc_enabled: bool,
    pub osc_tcp_enabled: bool,
    pub osc_tcp_port: i32,
    pub osc_tcp_random: bool,
    pub osc_udp_enabled: bool,
    pub osc_udp_port: i32,
    pub osc_udp_random: bool,

    // Paths
    pub paths_audio: Vec<String>,
    pub paths_midi: Vec<String>,
    pub paths_ladspa: Vec<String>,
    pub paths_dssi: Vec<String>,
    pub paths_lv2: Vec<String>,
    pub paths_vst2: Vec<String>,
    pub paths_vst3: Vec<String>,
    pub paths_clap: Vec<String>,
    pub paths_sf2: Vec<String>,
    pub paths_sfz: Vec<String>,
    pub paths_jsfx: Vec<String>,

    // Wine
    pub wine_executable: String,
    pub wine_auto_prefix: bool,
    pub wine_fallback_prefix: String,
    pub wine_rt_prio_enabled: bool,
    pub wine_base_rt_prio: i32,
    pub wine_server_rt_prio: i32,

    // Experimental
    pub exp_plugin_bridges: bool,
    pub exp_wine_bridges: bool,
    pub exp_jack_apps: bool,
    pub exp_export_lv2: bool,
    pub exp_prevent_bad_behaviour: bool,
    pub exp_load_lib_global: bool,

    // UI layout & bookmarks
    pub show_toolbar: bool,
    pub show_side_panel: bool,
    pub show_meters: bool,
    pub show_keyboard: bool,
    pub split_view: bool,
    pub split_view_ratio: f32,
    pub split_minimap_dock: i32,
    pub disk_folders: Vec<String>,
    pub favorite_plugins: HashSet<String>,
    pub recent_projects: Vec<RecentProject>,
    pub recent_projects_seeded: bool,
}

fn default_audio_driver() -> String {
    if Path::new("/usr/bin/jackd").exists()
        || Path::new("/usr/bin/jackdbus").exists()
        || Path::new("/usr/bin/pw-jack").exists()
    {
        "JACK".to_string()
    } else {
        "PulseAudio".to_string()
    }
}

fn config_home() -> PathBuf {
    std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| dirs_home().join(".config"))
}

pub fn default_ladspa_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.ladspa"),
        "/usr/lib/ladspa".into(),
        "/usr/local/lib/ladspa".into(),
    ]
}

pub fn default_dssi_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.dssi"),
        "/usr/lib/dssi".into(),
        "/usr/local/lib/dssi".into(),
    ]
}

pub fn default_lv2_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.lv2"),
        "/usr/lib/lv2".into(),
        "/usr/local/lib/lv2".into(),
    ]
}

pub fn default_vst2_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.vst"),
        "/usr/lib/vst".into(),
        "/usr/local/lib/vst".into(),
        format!("{home}/.lxvst"),
        "/usr/lib/lxvst".into(),
        "/usr/local/lib/lxvst".into(),
    ]
}

pub fn default_vst3_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.vst3"),
        "/usr/lib/vst3".into(),
        "/usr/local/lib/vst3".into(),
    ]
}

pub fn default_clap_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.clap"),
        "/usr/lib/clap".into(),
        "/usr/local/lib/clap".into(),
    ]
}

pub fn default_sf2_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.sounds/sf2"),
        format!("{home}/.sounds/sf3"),
        "/usr/share/sounds/sf2".into(),
        "/usr/share/sounds/sf3".into(),
        "/usr/share/soundfonts".into(),
    ]
}

pub fn default_sfz_paths() -> Vec<String> {
    let home = dirs_home().to_string_lossy().into_owned();
    vec![
        format!("{home}/.sounds/sfz"),
        "/usr/share/sounds/sfz".into(),
    ]
}

pub fn default_jsfx_paths() -> Vec<String> {
    let cfg = config_home().to_string_lossy().into_owned();
    vec![format!("{cfg}/REAPER/Effects")]
}

impl Default for FrancaSettings {
    fn default() -> Self {
        let home = dirs_home().to_string_lossy().into_owned();
        let driver = default_audio_driver();
        let (process_mode, transport_mode) = if driver == "JACK" {
            (
                ENGINE_PROCESS_MODE_CONTINUOUS_RACK,
                ENGINE_TRANSPORT_MODE_JACK,
            )
        } else {
            (
                ENGINE_PROCESS_MODE_CONTINUOUS_RACK,
                ENGINE_TRANSPORT_MODE_INTERNAL,
            )
        };
        Self {
            project_folder: home.clone(),
            refresh_interval_ms: 20,
            confirm_exit: true,
            show_logs: true,
            experimental: false,
            dark_theme: true,
            autosave_enabled: true,
            autosave_interval_secs: crate::session::DEFAULT_AUTOSAVE_INTERVAL_SECS,
            max_autosaves: crate::session::DEFAULT_MAX_AUTOSAVES,

            canvas_theme: "Modern Dark".into(),
            canvas_width: 3100,
            canvas_height: 2400,
            canvas_use_bezier: true,
            canvas_auto_hide_groups: true,
            canvas_auto_select_items: false,
            canvas_eye_candy: true,
            canvas_inline_displays: false,
            canvas_hide_unused_ports: false,

            audio_driver: driver,
            process_mode,
            transport_mode,
            transport_extra: String::new(),
            force_stereo: false,
            prefer_plugin_bridges: false,
            prefer_ui_bridges: true,
            manage_uis: true,
            uis_always_on_top: false,
            max_parameters: MAX_DEFAULT_PARAMETERS,
            reset_xruns: false,
            ui_bridges_timeout: 4000,
            driver_settings: BTreeMap::new(),

            osc_enabled: false,
            osc_tcp_enabled: true,
            osc_tcp_port: 22752,
            osc_tcp_random: false,
            osc_udp_enabled: true,
            osc_udp_port: 22752,
            osc_udp_random: false,

            paths_audio: Vec::new(),
            paths_midi: Vec::new(),
            paths_ladspa: default_ladspa_paths(),
            paths_dssi: default_dssi_paths(),
            paths_lv2: default_lv2_paths(),
            paths_vst2: default_vst2_paths(),
            paths_vst3: default_vst3_paths(),
            paths_clap: default_clap_paths(),
            paths_sf2: default_sf2_paths(),
            paths_sfz: default_sfz_paths(),
            paths_jsfx: default_jsfx_paths(),

            wine_executable: "wine".into(),
            wine_auto_prefix: true,
            wine_fallback_prefix: format!("{home}/.wine"),
            wine_rt_prio_enabled: true,
            wine_base_rt_prio: 15,
            wine_server_rt_prio: 10,

            exp_plugin_bridges: false,
            exp_wine_bridges: false,
            exp_jack_apps: false,
            exp_export_lv2: false,
            exp_prevent_bad_behaviour: false,
            exp_load_lib_global: false,

            show_toolbar: true,
            show_side_panel: false,
            show_meters: false,
            show_keyboard: false,
            split_view: false,
            split_view_ratio: 0.65,
            split_minimap_dock: 2,
            disk_folders: Vec::new(),
            favorite_plugins: HashSet::new(),
            recent_projects: Vec::new(),
            recent_projects_seeded: false,
        }
    }
}

impl FrancaSettings {
    pub fn config_path() -> PathBuf {
        config_home().join("franca").join("settings.json")
    }

    pub fn load() -> Self {
        let path = Self::config_path();
        let mut settings = if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(s) = serde_json::from_str::<FrancaSettings>(&raw) {
                s
            } else {
                Self::default()
            }
        } else {
            let mut s = Self::default();
            // Best-effort one-time import from legacy Carla2.conf
            let legacy = config_home().join("falkTX").join("Carla2.conf");
            if legacy.exists() {
                s.import_carla2_conf(&legacy);
            }
            s
        };
        if !settings.recent_projects_seeded && settings.recent_projects.is_empty() {
            let xbel = crate::session::data_home().join("recently-used.xbel");
            settings.seed_recent_projects_from_xbel(&xbel);
        }
        settings.sort_and_trim_recent_projects();
        settings
    }

    pub fn record_recent_project(&mut self, path: &Path, now_unix: u64) {
        if !crate::project::is_project_file(path) || crate::session::is_inside_autosave_dir(path) {
            return;
        }
        let canonical = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let path_str = canonical.to_string_lossy().into_owned();
        if path_str.is_empty() {
            return;
        }
        self.recent_projects.retain(|e| e.path != path_str);
        self.recent_projects.push(RecentProject {
            path: path_str,
            last_opened_unix: now_unix,
        });
        self.recent_projects_seeded = true;
        self.sort_and_trim_recent_projects();
    }

    pub fn remove_recent_project(&mut self, path: &str) {
        self.recent_projects.retain(|e| e.path != path);
        self.recent_projects_seeded = true;
    }

    pub fn clear_recent_projects(&mut self) {
        self.recent_projects.clear();
        self.recent_projects_seeded = true;
    }

    fn sort_and_trim_recent_projects(&mut self) {
        self.recent_projects
            .sort_by(|a, b| b.last_opened_unix.cmp(&a.last_opened_unix).then_with(|| a.path.cmp(&b.path)));
        let mut seen = HashSet::new();
        self.recent_projects.retain(|e| !e.path.is_empty() && seen.insert(e.path.clone()));
        self.recent_projects.truncate(MAX_RECENT_PROJECTS);
    }

    pub fn seed_recent_projects_from_xbel(&mut self, xbel_path: &Path) {
        self.recent_projects_seeded = true;
        let Ok(content) = fs::read_to_string(xbel_path) else {
            return;
        };
        let mut by_path: BTreeMap<String, u64> = BTreeMap::new();
        let mut rest = content.as_str();
        while let Some(idx) = rest.find("<bookmark ") {
            rest = &rest[idx + "<bookmark ".len()..];
            let Some(end) = rest.find('>') else {
                break;
            };
            let tag = &rest[..end];
            rest = &rest[end + 1..];

            let Some(href_raw) = extract_xml_attr(tag, "href") else {
                continue;
            };
            let href = unescape_xml_entities(href_raw);
            let Some(uri_path) = href.strip_prefix("file://") else {
                continue;
            };
            let decoded = percent_decode_path(uri_path);
            let p = Path::new(&decoded);
            if !crate::project::is_project_file(p)
                || crate::session::is_inside_autosave_dir(p)
                || !p.is_file()
            {
                continue;
            }
            let ts = ["visited", "modified", "added"]
                .into_iter()
                .filter_map(|attr| extract_xml_attr(tag, attr))
                .filter_map(|raw| chrono::DateTime::parse_from_rfc3339(raw).ok())
                .map(|dt| dt.timestamp().max(0) as u64)
                .max()
                .unwrap_or_else(|| {
                    fs::metadata(p)
                        .and_then(|m| m.modified())
                        .ok()
                        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                        .map(|d| d.as_secs())
                        .unwrap_or(0)
                });
            let canonical = fs::canonicalize(p)
                .unwrap_or_else(|_| p.to_path_buf())
                .to_string_lossy()
                .into_owned();
            by_path
                .entry(canonical)
                .and_modify(|prev| *prev = (*prev).max(ts))
                .or_insert(ts);
        }
        self.recent_projects = by_path
            .into_iter()
            .map(|(path, last_opened_unix)| RecentProject {
                path,
                last_opened_unix,
            })
            .collect();
        self.sort_and_trim_recent_projects();
    }

    pub fn save(&self) -> Result<(), String> {
        let path = Self::config_path();
        let json = serde_json::to_string_pretty(self).map_err(|e| e.to_string())?;
        crate::session::write_file_atomic(&path, json.as_bytes())
    }

    pub fn driver_config(&self, driver: &str) -> DriverDeviceSettings {
        self.driver_settings
            .get(driver)
            .cloned()
            .unwrap_or_default()
    }

    pub fn driver_config_mut(&mut self, driver: &str) -> &mut DriverDeviceSettings {
        self.driver_settings
            .entry(driver.to_string())
            .or_default()
    }

    pub fn plugin_path_joined(&self, ptype: i32) -> String {
        let sep = if cfg!(windows) { ";" } else { ":" };
        let list: &[String] = match ptype {
            PLUGIN_LADSPA => &self.paths_ladspa,
            PLUGIN_DSSI => &self.paths_dssi,
            PLUGIN_LV2 => &self.paths_lv2,
            PLUGIN_VST2 => &self.paths_vst2,
            PLUGIN_VST3 => &self.paths_vst3,
            PLUGIN_CLAP => &self.paths_clap,
            PLUGIN_SF2 => &self.paths_sf2,
            PLUGIN_SFZ => &self.paths_sfz,
            PLUGIN_JSFX => &self.paths_jsfx,
            _ => return String::new(),
        };
        list.join(sep)
    }

    pub fn apply_to_host(&self, host: &CarlaHost, bin_dir: &Path, res_dir: &Path) {
        let sep = if cfg!(windows) { ";" } else { ":" };

        host.set_engine_option(
            ENGINE_OPTION_PATH_BINARIES,
            0,
            &bin_dir.to_string_lossy(),
        );
        host.set_engine_option(
            ENGINE_OPTION_PATH_RESOURCES,
            0,
            &res_dir.to_string_lossy(),
        );
        host.set_engine_option(ENGINE_OPTION_PROCESS_MODE, self.process_mode, "");
        let effective_transport = if self.audio_driver != "JACK"
            && self.transport_mode == ENGINE_TRANSPORT_MODE_JACK
        {
            ENGINE_TRANSPORT_MODE_INTERNAL
        } else {
            self.transport_mode
        };
        host.set_engine_option(
            ENGINE_OPTION_TRANSPORT_MODE,
            effective_transport,
            &self.transport_extra,
        );
        host.set_engine_option(
            ENGINE_OPTION_FORCE_STEREO,
            i32::from(self.force_stereo),
            "",
        );
        host.set_engine_option(
            ENGINE_OPTION_PREFER_PLUGIN_BRIDGES,
            i32::from(self.prefer_plugin_bridges && self.exp_plugin_bridges),
            "",
        );
        host.set_engine_option(
            ENGINE_OPTION_PREFER_UI_BRIDGES,
            i32::from(self.prefer_ui_bridges),
            "",
        );
        host.set_engine_option(
            ENGINE_OPTION_UIS_ALWAYS_ON_TOP,
            i32::from(self.uis_always_on_top),
            "",
        );
        host.set_engine_option(ENGINE_OPTION_MAX_PARAMETERS, self.max_parameters as i32, "");
        host.set_engine_option(ENGINE_OPTION_RESET_XRUNS, i32::from(self.reset_xruns), "");
        host.set_engine_option(
            ENGINE_OPTION_UI_BRIDGES_TIMEOUT,
            self.ui_bridges_timeout as i32,
            "",
        );

        let drv = self.driver_config(&self.audio_driver);
        host.set_engine_option(ENGINE_OPTION_AUDIO_DRIVER, 0, &self.audio_driver);
        host.set_engine_option(ENGINE_OPTION_AUDIO_DEVICE, 0, &drv.device);
        host.set_engine_option(ENGINE_OPTION_AUDIO_BUFFER_SIZE, drv.buffer_size as i32, "");
        host.set_engine_option(ENGINE_OPTION_AUDIO_SAMPLE_RATE, drv.sample_rate as i32, "");
        host.set_engine_option(
            ENGINE_OPTION_AUDIO_TRIPLE_BUFFER,
            i32::from(drv.triple_buffer),
            "",
        );

        host.set_engine_option(ENGINE_OPTION_OSC_ENABLED, i32::from(self.osc_enabled), "");
        if self.osc_enabled {
            let tcp = if !self.osc_tcp_enabled {
                -1
            } else if self.osc_tcp_random {
                0
            } else {
                self.osc_tcp_port
            };
            let udp = if !self.osc_udp_enabled {
                -1
            } else if self.osc_udp_random {
                0
            } else {
                self.osc_udp_port
            };
            host.set_engine_option(ENGINE_OPTION_OSC_PORT_TCP, tcp, "");
            host.set_engine_option(ENGINE_OPTION_OSC_PORT_UDP, udp, "");
        }

        host.set_engine_option(ENGINE_OPTION_FILE_PATH, FILE_AUDIO, &self.paths_audio.join(sep));
        host.set_engine_option(ENGINE_OPTION_FILE_PATH, FILE_MIDI, &self.paths_midi.join(sep));
        for ptype in [
            PLUGIN_LADSPA,
            PLUGIN_DSSI,
            PLUGIN_LV2,
            PLUGIN_VST2,
            PLUGIN_VST3,
            PLUGIN_CLAP,
            PLUGIN_SF2,
            PLUGIN_SFZ,
            PLUGIN_JSFX,
        ] {
            host.set_engine_option(
                ENGINE_OPTION_PLUGIN_PATH,
                ptype,
                &self.plugin_path_joined(ptype),
            );
        }

        host.set_engine_option(
            ENGINE_OPTION_PREVENT_BAD_BEHAVIOUR,
            i32::from(self.experimental && self.exp_prevent_bad_behaviour),
            "",
        );
        host.set_engine_option(ENGINE_OPTION_WINE_EXECUTABLE, 0, &self.wine_executable);
        host.set_engine_option(
            ENGINE_OPTION_WINE_AUTO_PREFIX,
            i32::from(self.wine_auto_prefix),
            "",
        );
        host.set_engine_option(
            ENGINE_OPTION_WINE_FALLBACK_PREFIX,
            0,
            &self.wine_fallback_prefix,
        );
        host.set_engine_option(
            ENGINE_OPTION_WINE_RT_PRIO_ENABLED,
            i32::from(self.wine_rt_prio_enabled),
            "",
        );
        host.set_engine_option(ENGINE_OPTION_WINE_BASE_RT_PRIO, self.wine_base_rt_prio, "");
        host.set_engine_option(
            ENGINE_OPTION_WINE_SERVER_RT_PRIO,
            self.wine_server_rt_prio,
            "",
        );
    }

    pub fn import_carla2_conf(&mut self, path: &Path) {
        let Ok(content) = fs::read_to_string(path) else {
            return;
        };
        let mut section = String::new();
        for raw_line in content.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                section = line[1..line.len() - 1].to_string();
                continue;
            }
            let Some((k, v)) = line.split_once('=') else {
                continue;
            };
            let key = k.trim();
            let val = v.trim();
            match (section.as_str(), key) {
                ("Main", "ProjectFolder") if !val.is_empty() => {
                    self.project_folder = val.to_string()
                }
                ("Main", "ConfirmExit") => self.confirm_exit = val.eq_ignore_ascii_case("true"),
                ("Main", "ShowLogs") => self.show_logs = val.eq_ignore_ascii_case("true"),
                ("Main", "Experimental") => self.experimental = val.eq_ignore_ascii_case("true"),
                ("Main", "RefreshInterval") => {
                    if let Ok(n) = val.parse::<u32>() {
                        self.refresh_interval_ms = n.clamp(10, 200);
                    }
                }
                ("Canvas", "UseBezierLines") => {
                    self.canvas_use_bezier = val.eq_ignore_ascii_case("true")
                }
                ("Canvas", "AutoHideGroups") => {
                    self.canvas_auto_hide_groups = val.eq_ignore_ascii_case("true")
                }
                ("Canvas", "AutoSelectItems") => {
                    self.canvas_auto_select_items = val.eq_ignore_ascii_case("true")
                }
                ("Canvas", "Size") => {
                    if let Some((w, h)) = val.split_once('x') {
                        if let (Ok(w), Ok(h)) = (w.parse::<u32>(), h.parse::<u32>()) {
                            self.canvas_width = w.clamp(800, 10000);
                            self.canvas_height = h.clamp(600, 10000);
                        }
                    }
                }
                ("Engine", "AudioDriver") if !val.is_empty() => {
                    self.audio_driver = val.to_string()
                }
                ("Engine", "ProcessMode") => {
                    if let Ok(n) = val.parse::<i32>() {
                        self.process_mode = n;
                    }
                }
                ("Engine", "TransportMode") => {
                    if let Ok(n) = val.parse::<i32>() {
                        self.transport_mode = n;
                    }
                }
                ("Engine", "ForceStereo") => self.force_stereo = val.eq_ignore_ascii_case("true"),
                ("Engine", "PreferUiBridges") => {
                    self.prefer_ui_bridges = val.eq_ignore_ascii_case("true")
                }
                ("Engine", "MaxParameters") => {
                    if let Ok(n) = val.parse::<u32>() {
                        self.max_parameters = n.clamp(16, 4096);
                    }
                }
                ("Paths", "LADSPA") => self.paths_ladspa = split_qsettings_list(val),
                ("Paths", "DSSI") => self.paths_dssi = split_qsettings_list(val),
                ("Paths", "LV2") => self.paths_lv2 = split_qsettings_list(val),
                ("Paths", "VST2") => self.paths_vst2 = split_qsettings_list(val),
                ("Paths", "VST3") => self.paths_vst3 = split_qsettings_list(val),
                ("Paths", "CLAP") => self.paths_clap = split_qsettings_list(val),
                ("Paths", "SF2") => self.paths_sf2 = split_qsettings_list(val),
                ("Paths", "SFZ") => self.paths_sfz = split_qsettings_list(val),
                ("Paths", "JSFX") => self.paths_jsfx = split_qsettings_list(val),
                _ => {
                    if section == "Engine" && key.starts_with("Driver-") {
                        let rest = &key["Driver-".len()..];
                        if let Some((drv, field)) = rest.rsplit_once('/') {
                            let cfg = self.driver_config_mut(drv);
                            match field {
                                "Device" => cfg.device = val.to_string(),
                                "BufferSize" => {
                                    if let Ok(n) = val.parse::<u32>() {
                                        cfg.buffer_size = n;
                                    }
                                }
                                "SampleRate" => {
                                    if let Ok(n) = val.parse::<u32>() {
                                        cfg.sample_rate = n;
                                    }
                                }
                                "TripleBuffer" => {
                                    cfg.triple_buffer = val.eq_ignore_ascii_case("true");
                                }
                                _ => {}
                            }
                        }
                    }
                }
            }
        }
    }
}

fn split_qsettings_list(val: &str) -> Vec<String> {
    val.split(',')
        .map(|s| s.trim().trim_matches('"').to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

fn extract_xml_attr<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let mut search = tag;
    while let Some(pos) = search.find(name) {
        let before_ok = pos == 0 || search.as_bytes()[pos - 1].is_ascii_whitespace();
        let after = &search[pos + name.len()..];
        if before_ok {
            if let Some(rest) = after.strip_prefix("=\"") {
                return rest.split('"').next();
            }
            if let Some(rest) = after.strip_prefix("='") {
                return rest.split('\'').next();
            }
        }
        search = after;
    }
    None
}

fn unescape_xml_entities(input: &str) -> String {
    input
        .replace("&amp;", "&")
        .replace("&apos;", "'")
        .replace("&quot;", "\"")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

fn percent_decode_path(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_nibble(bytes[i + 1]), hex_nibble(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_import_carla2_conf() {
        let dir = tempfile::tempdir().unwrap();
        let conf = dir.path().join("Carla2.conf");
        fs::write(
            &conf,
            "[Main]\nConfirmExit=false\nRefreshInterval=30\n[Engine]\nAudioDriver=Dummy\nProcessMode=2\nDriver-Dummy/BufferSize=256\nDriver-Dummy/SampleRate=48000\n[Paths]\nVST3=/a/vst3, /b/vst3\n",
        )
        .unwrap();
        let mut s = FrancaSettings::default();
        s.import_carla2_conf(&conf);
        assert!(!s.confirm_exit);
        assert_eq!(s.refresh_interval_ms, 30);
        assert_eq!(s.audio_driver, "Dummy");
        assert_eq!(s.process_mode, 2);
        assert_eq!(s.driver_config("Dummy").buffer_size, 256);
        assert_eq!(s.driver_config("Dummy").sample_rate, 48000);
        assert_eq!(s.paths_vst3, vec!["/a/vst3", "/b/vst3"]);
    }

    #[test]
    fn test_recent_projects_order_dedup_and_autosave_filter() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("alpha.carxp");
        let b = dir.path().join("beta.carxp");
        let auto_dir = dir.path().join(".autosaves").join("alpha");
        fs::create_dir_all(&auto_dir).unwrap();
        let auto = auto_dir.join("autosave-1.carxp");
        fs::write(&a, "<CARLA-PROJECT/>").unwrap();
        fs::write(&b, "<CARLA-PROJECT/>").unwrap();
        fs::write(&auto, "<CARLA-PROJECT/>").unwrap();

        let mut s = FrancaSettings::default();
        s.record_recent_project(&a, 100);
        s.record_recent_project(&b, 200);
        s.record_recent_project(&auto, 300); // ignored
        assert_eq!(s.recent_projects.len(), 2);
        assert!(s.recent_projects[0].path.ends_with("beta.carxp"));
        assert!(s.recent_projects[1].path.ends_with("alpha.carxp"));

        // Re-opening alpha promotes it to top without duplicating
        s.record_recent_project(&a, 400);
        assert_eq!(s.recent_projects.len(), 2);
        assert!(s.recent_projects[0].path.ends_with("alpha.carxp"));
        assert_eq!(s.recent_projects[0].last_opened_unix, 400);

        let a_path = s.recent_projects[0].path.clone();
        s.remove_recent_project(&a_path);
        assert_eq!(s.recent_projects.len(), 1);
        s.clear_recent_projects();
        assert!(s.recent_projects.is_empty());
        assert!(s.recent_projects_seeded);
    }

    #[test]
    fn test_seed_recent_projects_from_xbel() {
        let dir = tempfile::tempdir().unwrap();
        let p1 = dir.path().join("My Song & Mix.carxp");
        let p2 = dir.path().join("synth.carxp");
        fs::write(&p1, "<CARLA-PROJECT/>").unwrap();
        fs::write(&p2, "<CARLA-PROJECT/>").unwrap();

        let xbel = dir.path().join("recently-used.xbel");
        let p1_uri = p1
            .to_string_lossy()
            .replace(' ', "%20")
            .replace('&', "&amp;");
        let p2_uri = p2.to_string_lossy();
        let xml = format!(
            concat!(
                "<xbel version=\"1.0\">\n",
                "  <bookmark added=\"2026-11-20T10:00:00Z\" href=\"file://{p1}\" modified=\"2026-11-25T15:20:00Z\" visited=\"2026-12-26T14:11:01Z\"/>\n",
                "  <bookmark added=\"2026-12-01T08:00:00Z\" href=\"file://{p2}\" modified=\"2026-12-10T18:42:32Z\" visited=\"2026-12-10T18:42:32Z\"/>\n",
                "  <bookmark added=\"2026-12-26T15:00:00Z\" href=\"file:///nonexistent/deleted.carxp\" visited=\"2026-12-26T15:00:00Z\"/>\n",
                "  <bookmark added=\"2026-12-26T15:00:00Z\" href=\"file:///tmp/readme.txt\" visited=\"2026-12-26T15:00:00Z\"/>\n",
                "</xbel>\n"
            ),
            p1 = p1_uri,
            p2 = p2_uri
        );
        fs::write(&xbel, xml).unwrap();

        let mut s = FrancaSettings::default();
        s.seed_recent_projects_from_xbel(&xbel);
        assert!(s.recent_projects_seeded);
        assert_eq!(s.recent_projects.len(), 2);
        assert!(s.recent_projects[0].path.ends_with("My Song & Mix.carxp"));
        assert!(s.recent_projects[1].path.ends_with("synth.carxp"));
        assert!(s.recent_projects[0].last_opened_unix > s.recent_projects[1].last_opened_unix);
    }
}
