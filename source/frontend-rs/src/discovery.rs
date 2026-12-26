// SPDX-License-Identifier: GPL-2.0-or-later

#![allow(dead_code)]

use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{c_char, c_void};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};

use crate::ffi::dirs_home;
use crate::ffi::host::cstr_to_string;
use crate::ffi::types::*;
use crate::ffi::utils::{CarlaUtils, DiscoveredPlugin};
use crate::settings::FrancaSettings;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct PluginDatabase {
    pub plugins: Vec<DiscoveredPlugin>,
    /// Map from `btype:ptype:filename` -> (sha1, Vec<DiscoveredPlugin>)
    pub file_cache: HashMap<String, (String, Vec<DiscoveredPlugin>)>,
}

impl PluginDatabase {
    pub fn cache_path() -> PathBuf {
        let cache_home = std::env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| dirs_home().join(".cache"));
        cache_home.join("franca").join("plugins.json")
    }

    pub fn migrate_cached_entries(&mut self) -> bool {
        let mut migrated = false;
        for p in &mut self.plugins {
            if p.ptype == PLUGIN_LV2 {
                let (norm_file, norm_uri) =
                    crate::ffi::utils::normalize_lv2_bundle_and_uri(&p.filename, &p.label);
                if norm_file != p.filename || norm_uri != p.label {
                    p.filename = norm_file;
                    p.label = norm_uri;
                    migrated = true;
                }
            } else if p.ptype == PLUGIN_SFZ && p.filename.is_empty() && !p.label.is_empty() {
                p.filename = std::mem::replace(&mut p.label, p.name.clone());
                migrated = true;
            }
        }
        let before_cache = self.file_cache.len();
        self.file_cache.retain(|_, (sha, _)| !sha.is_empty());
        if self.file_cache.len() != before_cache {
            migrated = true;
        }
        if migrated {
            self.sort_and_dedup();
        }
        migrated
    }

    pub fn load() -> Self {
        let path = Self::cache_path();
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(mut db) = serde_json::from_str::<PluginDatabase>(&raw) {
                if db.migrate_cached_entries() {
                    db.save();
                }
                return db;
            }
        }
        Self::default()
    }

    fn save(&self) {
        let path = Self::cache_path();
        match serde_json::to_vec(self) {
            Ok(json) => {
                let _ = std::thread::Builder::new()
                    .name("franca-db-save".into())
                    .spawn(move || {
                        if let Err(err) = crate::session::write_file_atomic(&path, &json) {
                            crate::logging::log_warn(&format!("Could not save plugin cache: {err}"));
                        }
                    });
            }
            Err(err) => {
                crate::logging::log_warn(&format!("Could not serialize plugin cache: {err}"));
            }
        }
    }

    pub fn ensure_cached_builtins(&mut self, utils: &CarlaUtils, settings: &FrancaSettings) {
        if !self.plugins.is_empty() {
            return;
        }
        self.refresh_instant_cached(utils, settings);
    }

    pub fn refresh_instant_cached(&mut self, utils: &CarlaUtils, settings: &FrancaSettings) {
        self.plugins.retain(|p| {
            p.ptype != PLUGIN_INTERNAL && p.ptype != PLUGIN_LV2 && p.ptype != PLUGIN_SFZ
        });
        for ptype in [PLUGIN_INTERNAL, PLUGIN_LV2, PLUGIN_SFZ] {
            let path = settings.plugin_path_joined(ptype);
            let found = utils.get_cached_plugins(ptype, &path);
            self.plugins.extend(found);
        }
        self.sort_and_dedup();
    }

    pub fn sort_and_dedup(&mut self) {
        self.plugins.sort_by(|a, b| {
            cmp_ascii_ignore_case(&a.name, &b.name)
                .then_with(|| a.ptype.cmp(&b.ptype))
                .then_with(|| a.label.cmp(&b.label))
        });
        let mut seen = std::collections::HashSet::with_capacity(self.plugins.len());
        self.plugins.retain(|p| seen.insert(p.unique_key()));
    }
}

#[inline]
pub fn cmp_ascii_ignore_case(a: &str, b: &str) -> std::cmp::Ordering {
    let mut ia = a.bytes().map(|c| c.to_ascii_lowercase());
    let mut ib = b.bytes().map(|c| c.to_ascii_lowercase());
    loop {
        match (ia.next(), ib.next()) {
            (Some(ca), Some(cb)) => match ca.cmp(&cb) {
                std::cmp::Ordering::Equal => continue,
                ord => return ord,
            },
            (None, Some(_)) => return std::cmp::Ordering::Less,
            (Some(_), None) => return std::cmp::Ordering::Greater,
            (None, None) => return std::cmp::Ordering::Equal,
        }
    }
}

#[derive(Clone, Debug)]
struct DiscoveryTask {
    tool: String,
    btype: i32,
    ptype: i32,
    plugin_path: String,
    label: String,
}

fn display_file_name(path: &str) -> String {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(path)
        .to_string()
}

struct SharedDiscoveryState {
    discovered: Vec<DiscoveredPlugin>,
    active_btype: i32,
    active_ptype: i32,
    cache_lookup: HashMap<String, (String, Vec<DiscoveredPlugin>)>,
    /// Maps sha1 -> filename for the active task so `info == null` callbacks can record
    /// negative cache entries (Carla only passes `sha1`, not `filename`, when `info == null`).
    sha_to_file: HashMap<String, String>,
    /// Cache updates collected during the currently running task (`None` = negative cache entry).
    task_cache_updates: Vec<(String, String, Option<DiscoveredPlugin>)>,
    /// Cache keys visited (hit or miss) during the currently running task.
    task_visited_keys: HashSet<String>,
    /// Completed cache entries committed after each task finishes cleanly.
    completed_cache_updates: HashMap<String, (String, Vec<DiscoveredPlugin>)>,
    /// `(btype, ptype, visited_keys)` for tasks that finished cleanly (used to prune deleted files).
    completed_task_visited: Vec<(i32, i32, HashSet<String>)>,
    /// Files currently being scanned by active workers (cache misses only).
    in_flight: Vec<String>,
    /// Short display name for a file currently being scanned (never set on cache hits).
    current_file: String,
    cache_hits: usize,
    scanned_files: usize,
}

impl SharedDiscoveryState {
    fn refresh_current_file(&mut self) {
        self.current_file = self
            .in_flight
            .first()
            .map(|f| display_file_name(f))
            .unwrap_or_default();
    }

    fn begin_task(&mut self, btype: i32, ptype: i32) {
        self.active_btype = btype;
        self.active_ptype = ptype;
        self.sha_to_file.clear();
        self.task_cache_updates.clear();
        self.task_visited_keys.clear();
        self.in_flight.clear();
        self.current_file.clear();
    }

    fn commit_active_task(&mut self) {
        let updates = std::mem::take(&mut self.task_cache_updates);
        let mut grouped: HashMap<String, (String, Vec<DiscoveredPlugin>)> = HashMap::new();
        for (key, sha, plugin) in updates {
            let entry = grouped.entry(key).or_insert_with(|| (sha, Vec::new()));
            if let Some(p) = plugin {
                let uk = p.unique_key();
                if !entry.1.iter().any(|existing| existing.unique_key() == uk) {
                    entry.1.push(p);
                }
            }
        }
        for (k, v) in grouped {
            self.cache_lookup.insert(k.clone(), v.clone());
            self.completed_cache_updates.insert(k, v);
        }
        let visited = std::mem::take(&mut self.task_visited_keys);
        self.completed_task_visited
            .push((self.active_btype, self.active_ptype, visited));
        self.in_flight.clear();
        self.current_file.clear();
        self.sha_to_file.clear();
    }
}

unsafe extern "C" fn discovery_callback_trampoline(
    ptr: *mut c_void,
    info: *const RawCarlaPluginDiscoveryInfo,
    sha1: *const c_char,
) {
    if ptr.is_null() {
        return;
    }
    let state = unsafe { &*(ptr as *const Mutex<SharedDiscoveryState>) };
    let Ok(mut guard) = state.lock() else {
        return;
    };
    let sha = unsafe { cstr_to_string(sha1) };
    if info.is_null() {
        // Binary produced 0 plugins (non-plugin helper, failed, skipped, or timed out).
        // Record a negative cache entry so unchanged files are skipped on future scans.
        if !sha.is_empty() {
            if let Some(fname) = guard.sha_to_file.get(&sha).cloned() {
                let cache_key = format!("{}:{}:{}", guard.active_btype, guard.active_ptype, fname);
                guard.task_visited_keys.insert(cache_key.clone());
                guard
                    .task_cache_updates
                    .push((cache_key.clone(), sha.clone(), None));
                guard.cache_lookup.insert(cache_key, (sha, Vec::new()));
                guard.in_flight.retain(|f| f != &fname);
                guard.refresh_current_file();
            }
        }
        return;
    }
    let r = unsafe { &*info };
    let filename = unsafe { cstr_to_string(r.filename) };
    let name = unsafe { cstr_to_string(r.metadata.name) };
    let plugin = DiscoveredPlugin {
        build: r.btype,
        ptype: r.ptype,
        hints: r.metadata.hints,
        category: r.metadata.category,
        filename: filename.clone(),
        name,
        label: unsafe { cstr_to_string(r.label) },
        maker: unsafe { cstr_to_string(r.metadata.maker) },
        unique_id: r.unique_id,
        audio_ins: r.io.audio_ins,
        audio_outs: r.io.audio_outs,
        cv_ins: r.io.cv_ins,
        cv_outs: r.io.cv_outs,
        midi_ins: r.io.midi_ins,
        midi_outs: r.io.midi_outs,
        parameter_ins: r.io.parameter_ins,
        parameter_outs: r.io.parameter_outs,
    };
    if !sha.is_empty() && !filename.is_empty() {
        let cache_key = format!("{}:{}:{}", guard.active_btype, guard.active_ptype, filename);
        guard.task_visited_keys.insert(cache_key.clone());
        guard
            .task_cache_updates
            .push((cache_key, sha, Some(plugin.clone())));
        guard.in_flight.retain(|f| f != &filename);
        guard.refresh_current_file();
    }
    guard.discovered.push(plugin);
}

unsafe extern "C" fn check_cache_trampoline(
    ptr: *mut c_void,
    filename: *const c_char,
    sha1: *const c_char,
) -> bool {
    if ptr.is_null() || filename.is_null() || sha1.is_null() {
        return false;
    }
    let state = unsafe { &*(ptr as *const Mutex<SharedDiscoveryState>) };
    let Ok(mut guard) = state.lock() else {
        return false;
    };
    let fname = unsafe { cstr_to_string(filename) };
    let sha = unsafe { cstr_to_string(sha1) };
    if fname.is_empty() || sha.is_empty() {
        return false;
    }
    let cache_key = format!("{}:{}:{}", guard.active_btype, guard.active_ptype, fname);
    guard.task_visited_keys.insert(cache_key.clone());

    if let Some((cached_sha, list)) = guard.cache_lookup.get(&cache_key) {
        if !cached_sha.is_empty() && cached_sha == &sha {
            let list = list.clone();
            guard.discovered.extend(list);
            guard.cache_hits += 1;
            return true;
        }
    }

    guard.sha_to_file.insert(sha, fname.clone());
    if !guard.in_flight.iter().any(|f| f == &fname) {
        guard.in_flight.push(fname);
        guard.scanned_files += 1;
        guard.refresh_current_file();
    }
    false
}

#[derive(Clone, Debug)]
pub struct DiscoveryOptions {
    pub check_internal: bool,
    pub check_ladspa: bool,
    pub check_dssi: bool,
    pub check_lv2: bool,
    pub check_vst2: bool,
    pub check_vst3: bool,
    pub check_clap: bool,
    pub check_sf2: bool,
    pub check_sfz: bool,
    pub check_jsfx: bool,
    pub check_invalid: bool,
}

impl Default for DiscoveryOptions {
    fn default() -> Self {
        Self {
            check_internal: true,
            check_ladspa: true,
            check_dssi: true,
            check_lv2: true,
            check_vst2: true,
            check_vst3: true,
            check_clap: true,
            check_sf2: true,
            check_sfz: true,
            check_jsfx: true,
            check_invalid: false,
        }
    }
}

impl DiscoveryOptions {
    pub fn includes_ptype(&self, ptype: i32) -> bool {
        match ptype {
            PLUGIN_INTERNAL => self.check_internal,
            PLUGIN_LADSPA => self.check_ladspa,
            PLUGIN_DSSI => self.check_dssi,
            PLUGIN_LV2 => self.check_lv2,
            PLUGIN_VST2 => self.check_vst2,
            PLUGIN_VST3 => self.check_vst3,
            PLUGIN_CLAP => self.check_clap,
            PLUGIN_SF2 => self.check_sf2,
            PLUGIN_SFZ => self.check_sfz,
            PLUGIN_JSFX => self.check_jsfx,
            _ => false,
        }
    }
}

pub struct DiscoveryRunner {
    opts: DiscoveryOptions,
    tasks: VecDeque<DiscoveryTask>,
    total_tasks: usize,
    completed_tasks: usize,
    active_handle: CarlaPluginDiscoveryHandle,
    active_label: String,
    state: Arc<Mutex<SharedDiscoveryState>>,
    pub finished: bool,
    pub cancelled: bool,
    pub discovered_count: usize,
}

impl DiscoveryRunner {
    pub fn start(
        utils: &CarlaUtils,
        bin_dir: &Path,
        settings: &FrancaSettings,
        existing_cache: &HashMap<String, (String, Vec<DiscoveredPlugin>)>,
        opts: &DiscoveryOptions,
    ) -> Self {
        let mut tasks = VecDeque::new();
        let mut initial_plugins = Vec::new();

        // Instant cached formats (Internal, LV2, SFZ)
        for (enabled, ptype) in [
            (opts.check_internal, PLUGIN_INTERNAL),
            (opts.check_lv2, PLUGIN_LV2),
            (opts.check_sfz, PLUGIN_SFZ),
        ] {
            if enabled {
                let p = settings.plugin_path_joined(ptype);
                initial_plugins.extend(utils.get_cached_plugins(ptype, &p));
            }
        }

        let native_tool = bin_dir
            .join("carla-discovery-native")
            .to_string_lossy()
            .into_owned();
        if Path::new(&native_tool).exists() {
            for (enabled, ptype, name) in [
                (opts.check_ladspa, PLUGIN_LADSPA, "LADSPA"),
                (opts.check_dssi, PLUGIN_DSSI, "DSSI"),
                (opts.check_vst2, PLUGIN_VST2, "VST2"),
                (opts.check_vst3, PLUGIN_VST3, "VST3"),
                (opts.check_clap, PLUGIN_CLAP, "CLAP"),
                (opts.check_sf2, PLUGIN_SF2, "SF2"),
                (opts.check_jsfx, PLUGIN_JSFX, "JSFX"),
            ] {
                if enabled {
                    let plugin_path = settings.plugin_path_joined(ptype);
                    if !plugin_path.is_empty() {
                        tasks.push_back(DiscoveryTask {
                            tool: native_tool.clone(),
                            btype: BINARY_NATIVE,
                            ptype,
                            plugin_path,
                            label: format!("Scanning {name} plugins..."),
                        });
                    }
                }
            }
        }

        // Optional Wine bridges
        if settings.experimental && settings.exp_wine_bridges {
            for (exe, btype, arch) in [
                ("carla-discovery-win32.exe", BINARY_WIN32, "Win32"),
                ("carla-discovery-win64.exe", BINARY_WIN64, "Win64"),
            ] {
                let tool_path = bin_dir.join(exe);
                if tool_path.exists() {
                    let tool_str = tool_path.to_string_lossy().into_owned();
                    for (enabled, ptype, name) in [
                        (opts.check_vst2, PLUGIN_VST2, "VST2"),
                        (opts.check_vst3, PLUGIN_VST3, "VST3"),
                        (opts.check_clap, PLUGIN_CLAP, "CLAP"),
                    ] {
                        if enabled {
                            let plugin_path = settings.plugin_path_joined(ptype);
                            if !plugin_path.is_empty() {
                                tasks.push_back(DiscoveryTask {
                                    tool: tool_str.clone(),
                                    btype,
                                    ptype,
                                    plugin_path,
                                    label: format!("Scanning {name} ({arch}) plugins..."),
                                });
                            }
                        }
                    }
                }
            }
        }

        let total_tasks = tasks.len();
        let discovered_count = initial_plugins.len();
        let state = Arc::new(Mutex::new(SharedDiscoveryState {
            discovered: initial_plugins,
            active_btype: BINARY_NONE,
            active_ptype: PLUGIN_NONE,
            cache_lookup: if opts.check_invalid {
                HashMap::new()
            } else {
                existing_cache.clone()
            },
            sha_to_file: HashMap::new(),
            task_cache_updates: Vec::new(),
            task_visited_keys: HashSet::new(),
            completed_cache_updates: HashMap::new(),
            completed_task_visited: Vec::new(),
            in_flight: Vec::new(),
            current_file: String::new(),
            cache_hits: 0,
            scanned_files: 0,
        }));

        Self {
            opts: opts.clone(),
            tasks,
            total_tasks,
            completed_tasks: 0,
            active_handle: std::ptr::null_mut(),
            active_label: "Preparing plugin scan...".into(),
            state,
            finished: total_tasks == 0,
            cancelled: false,
            discovered_count,
        }
    }

    pub fn progress(&self) -> f32 {
        if self.total_tasks == 0 {
            1.0
        } else {
            (self.completed_tasks as f32 / self.total_tasks as f32).clamp(0.0, 1.0)
        }
    }

    pub fn status_text(&self) -> String {
        let cur = self
            .state
            .lock()
            .map(|g| g.current_file.clone())
            .unwrap_or_default();
        if cur.is_empty() {
            self.active_label.clone()
        } else {
            format!("{} ({})", self.active_label, cur)
        }
    }

    /// Step discovery slightly. Returns `true` when finished.
    pub fn step(&mut self, utils: &CarlaUtils) -> bool {
        if self.finished || self.cancelled {
            return true;
        }

        if self.active_handle.is_null() {
            if let Some(task) = self.tasks.pop_front() {
                self.active_label = task.label;
                if let Ok(mut g) = self.state.lock() {
                    g.begin_task(task.btype, task.ptype);
                }
                let state_ptr = Arc::as_ptr(&self.state) as *mut c_void;
                self.active_handle = utils.discovery_start(
                    &task.tool,
                    task.btype,
                    task.ptype,
                    &task.plugin_path,
                    discovery_callback_trampoline,
                    Some(check_cache_trampoline),
                    state_ptr,
                );
                if self.active_handle.is_null() {
                    if let Ok(mut g) = self.state.lock() {
                        g.commit_active_task();
                        self.discovered_count = g.discovered.len();
                    }
                    self.completed_tasks += 1;
                    if self.tasks.is_empty() {
                        self.finished = true;
                        return true;
                    }
                }
            } else {
                self.finished = true;
                return true;
            }
        }

        if !self.active_handle.is_null() {
            let keep_going = utils.discovery_idle(self.active_handle);
            if let Ok(g) = self.state.lock() {
                self.discovered_count = g.discovered.len();
            }
            if !keep_going {
                utils.discovery_stop(self.active_handle);
                self.active_handle = std::ptr::null_mut();
                if let Ok(mut g) = self.state.lock() {
                    g.commit_active_task();
                    self.discovered_count = g.discovered.len();
                }
                self.completed_tasks += 1;
                if self.tasks.is_empty() {
                    self.finished = true;
                    return true;
                }
            }
        }

        false
    }

    pub fn skip_current(&mut self, utils: &CarlaUtils) {
        if !self.active_handle.is_null() {
            utils.discovery_skip(self.active_handle);
        }
    }

    pub fn cancel(&mut self, utils: &CarlaUtils) {
        if !self.active_handle.is_null() {
            utils.discovery_stop(self.active_handle);
            self.active_handle = std::ptr::null_mut();
        }
        self.tasks.clear();
        self.cancelled = true;
        self.finished = true;
    }

    pub fn stats(&self) -> (usize, usize) {
        self.state
            .lock()
            .map(|g| (g.cache_hits, g.scanned_files))
            .unwrap_or((0, 0))
    }

    fn apply_to_database_in_memory(&self, db: &mut PluginDatabase) {
        if let Ok(guard) = self.state.lock() {
            // Preserve plugins belonging to formats that were NOT included in this scan.
            db.plugins.retain(|p| !self.opts.includes_ptype(p.ptype));
            db.plugins.extend(guard.discovered.clone());

            for (k, v) in &guard.completed_cache_updates {
                if !v.0.is_empty() {
                    db.file_cache.insert(k.clone(), v.clone());
                }
            }

            // Prune deleted/removed files from file_cache for tasks that completed cleanly.
            for (btype, ptype, visited) in &guard.completed_task_visited {
                let prefix = format!("{btype}:{ptype}:");
                db.file_cache
                    .retain(|k, _| !k.starts_with(&prefix) || visited.contains(k));
            }
        }
        db.sort_and_dedup();
    }

    pub fn apply_to_database(&self, db: &mut PluginDatabase) {
        self.apply_to_database_in_memory(db);
        db.save();
    }

    fn apply_partial_cache_in_memory(&self, db: &mut PluginDatabase) -> usize {
        let mut added = 0usize;
        if let Ok(guard) = self.state.lock() {
            for (k, v) in &guard.completed_cache_updates {
                if !v.0.is_empty() {
                    db.file_cache.insert(k.clone(), v.clone());
                    added += 1;
                }
            }
            for (k, sha, plugin) in &guard.task_cache_updates {
                if plugin.is_none() && !sha.is_empty() {
                    db.file_cache.insert(k.clone(), (sha.clone(), Vec::new()));
                    added += 1;
                }
            }
        }
        added
    }

    /// Persist cache progress from completed tasks (and finished negative-cache files) when a
    /// scan is cancelled or interrupted, without modifying `db.plugins`.
    pub fn apply_partial_cache_to_database(&self, db: &mut PluginDatabase) -> usize {
        let added = self.apply_partial_cache_in_memory(db);
        if added > 0 {
            db.save();
        }
        added
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn sample_plugin(build: i32, ptype: i32, filename: &str, name: &str, label: &str) -> DiscoveredPlugin {
        DiscoveredPlugin {
            build,
            ptype,
            hints: 0,
            category: 0,
            filename: filename.into(),
            name: name.into(),
            label: label.into(),
            maker: "Test".into(),
            unique_id: 0,
            audio_ins: 2,
            audio_outs: 2,
            cv_ins: 0,
            cv_outs: 0,
            midi_ins: 0,
            midi_outs: 0,
            parameter_ins: 4,
            parameter_outs: 0,
        }
    }

    fn make_state(cache: HashMap<String, (String, Vec<DiscoveredPlugin>)>) -> Arc<Mutex<SharedDiscoveryState>> {
        Arc::new(Mutex::new(SharedDiscoveryState {
            discovered: Vec::new(),
            active_btype: BINARY_NONE,
            active_ptype: PLUGIN_NONE,
            cache_lookup: cache,
            sha_to_file: HashMap::new(),
            task_cache_updates: Vec::new(),
            task_visited_keys: HashSet::new(),
            completed_cache_updates: HashMap::new(),
            completed_task_visited: Vec::new(),
            in_flight: Vec::new(),
            current_file: String::new(),
            cache_hits: 0,
            scanned_files: 0,
        }))
    }

    #[test]
    fn migrate_cached_entries_unpacks_legacy_lv2_and_sfz_and_prunes_empty_sha() {
        // Regression for b2d14799b: cached LV2 '<bundle>/<uri>' and SFZ path packed in label
        let mut db = PluginDatabase::default();
        db.plugins.push(sample_plugin(
            BINARY_NATIVE,
            PLUGIN_LV2,
            "",
            "Denoiser",
            "denoiser.lv2/https://example.org/denoiser",
        ));
        db.plugins.push(sample_plugin(
            BINARY_NATIVE,
            PLUGIN_SFZ,
            "",
            "Grand Piano",
            "/sounds/piano.sfz",
        ));
        db.file_cache.insert(
            format!("{BINARY_NATIVE}:{PLUGIN_JSFX}:"),
            (String::new(), vec![sample_plugin(BINARY_NATIVE, PLUGIN_JSFX, "", "JS", "js.jsfx")]),
        );
        db.file_cache.insert(
            format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/plugins/ok.vst3"),
            ("abc123".into(), vec![]),
        );

        assert!(db.migrate_cached_entries());
        assert!(!db.file_cache.contains_key(&format!("{BINARY_NATIVE}:{PLUGIN_JSFX}:")));
        assert!(db.file_cache.contains_key(&format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/plugins/ok.vst3")));

        let lv2 = db.plugins.iter().find(|p| p.ptype == PLUGIN_LV2).unwrap();
        assert_eq!(lv2.filename, "denoiser.lv2");
        assert_eq!(lv2.label, "https://example.org/denoiser");

        let sfz = db.plugins.iter().find(|p| p.ptype == PLUGIN_SFZ).unwrap();
        assert_eq!(sfz.filename, "/sounds/piano.sfz");
        assert_eq!(sfz.label, "Grand Piano");

        // Second migration pass is a clean no-op
        assert!(!db.migrate_cached_entries());
    }

    #[test]
    fn negative_cache_records_empty_binaries_and_skips_rescan() {
        let state = make_state(HashMap::new());
        state.lock().unwrap().begin_task(BINARY_WIN64, PLUGIN_VST3);
        let ptr = Arc::as_ptr(&state) as *mut c_void;

        let fname = CString::new("/bottles/VST3/Broken.vst3").unwrap();
        let sha = CString::new("deadbeef").unwrap();

        // First scan: cache miss -> marked in-flight and shown as current_file
        assert!(!unsafe { check_cache_trampoline(ptr, fname.as_ptr(), sha.as_ptr()) });
        {
            let g = state.lock().unwrap();
            assert_eq!(g.current_file, "Broken.vst3");
            assert_eq!(g.scanned_files, 1);
            assert_eq!(g.cache_hits, 0);
        }

        // Worker ends with 0 plugins: Carla checks cache again then calls discovery_callback(null, sha)
        assert!(!unsafe { check_cache_trampoline(ptr, fname.as_ptr(), sha.as_ptr()) });
        assert_eq!(state.lock().unwrap().scanned_files, 1); // not double-counted
        unsafe { discovery_callback_trampoline(ptr, std::ptr::null(), sha.as_ptr()) };

        {
            let mut g = state.lock().unwrap();
            assert!(g.current_file.is_empty());
            g.commit_active_task();
        }

        let key = format!("{BINARY_WIN64}:{PLUGIN_VST3}:/bottles/VST3/Broken.vst3");
        let cached = state.lock().unwrap().completed_cache_updates.clone();
        assert_eq!(cached.get(&key).map(|(s, v)| (s.as_str(), v.len())), Some(("deadbeef", 0)));

        // Second scan with the populated cache: negative cache hits immediately without scanning
        let state2 = make_state(cached);
        state2.lock().unwrap().begin_task(BINARY_WIN64, PLUGIN_VST3);
        let ptr2 = Arc::as_ptr(&state2) as *mut c_void;
        assert!(unsafe { check_cache_trampoline(ptr2, fname.as_ptr(), sha.as_ptr()) });
        {
            let g = state2.lock().unwrap();
            assert!(g.current_file.is_empty());
            assert_eq!(g.cache_hits, 1);
            assert_eq!(g.scanned_files, 0);
            assert!(g.discovered.is_empty());
        }
    }

    #[test]
    fn positive_cache_hit_preserves_in_flight_status_and_isolates_formats() {
        let cached_plugin = sample_plugin(BINARY_NATIVE, PLUGIN_VST3, "/vst3/Cached.vst3", "Cached", "id1");
        let mut cache = HashMap::new();
        cache.insert(
            format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/vst3/Cached.vst3"),
            ("sha_cached".into(), vec![cached_plugin]),
        );

        let state = make_state(cache);
        state.lock().unwrap().begin_task(BINARY_NATIVE, PLUGIN_VST3);
        let ptr = Arc::as_ptr(&state) as *mut c_void;

        // Start scanning a new uncached plugin
        let new_f = CString::new("/vst3/New.vst3").unwrap();
        let new_sha = CString::new("sha_new").unwrap();
        assert!(!unsafe { check_cache_trampoline(ptr, new_f.as_ptr(), new_sha.as_ptr()) });
        assert_eq!(state.lock().unwrap().current_file, "New.vst3");

        // Checking an already-cached plugin must hit cache and NOT overwrite current_file
        let cached_f = CString::new("/vst3/Cached.vst3").unwrap();
        let cached_sha = CString::new("sha_cached").unwrap();
        assert!(unsafe { check_cache_trampoline(ptr, cached_f.as_ptr(), cached_sha.as_ptr()) });
        {
            let g = state.lock().unwrap();
            assert_eq!(g.current_file, "New.vst3");
            assert_eq!(g.discovered.len(), 1);
            assert_eq!(g.cache_hits, 1);
            assert_eq!(g.scanned_files, 1);
        }

        // Same filename under a different binary type (Win64) must NOT hit the Native cache
        state.lock().unwrap().begin_task(BINARY_WIN64, PLUGIN_VST3);
        assert!(!unsafe { check_cache_trampoline(ptr, cached_f.as_ptr(), cached_sha.as_ptr()) });
    }

    #[test]
    fn partial_scan_preserves_other_formats_and_prunes_deleted_files() {
        let mut db = PluginDatabase::default();
        db.plugins.push(sample_plugin(BINARY_NATIVE, PLUGIN_LV2, "lv2.lv2", "KeepLV2", "uri:1"));
        db.plugins.push(sample_plugin(BINARY_NATIVE, PLUGIN_VST3, "/vst3/Old.vst3", "OldVST3", "id:old"));
        db.file_cache.insert(
            format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/vst3/Old.vst3"),
            ("sha_old".into(), vec![sample_plugin(BINARY_NATIVE, PLUGIN_VST3, "/vst3/Old.vst3", "OldVST3", "id:old")]),
        );

        let new_vst3 = sample_plugin(BINARY_NATIVE, PLUGIN_VST3, "/vst3/New.vst3", "NewVST3", "id:new");
        let state = make_state(HashMap::new());
        {
            let mut g = state.lock().unwrap();
            g.begin_task(BINARY_NATIVE, PLUGIN_VST3);
            let k = format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/vst3/New.vst3");
            g.task_visited_keys.insert(k.clone());
            g.task_cache_updates.push((k, "sha_new".into(), Some(new_vst3.clone())));
            g.discovered.push(new_vst3);
            g.commit_active_task();
        }

        let opts = DiscoveryOptions {
            check_internal: false,
            check_ladspa: false,
            check_dssi: false,
            check_lv2: false,
            check_vst2: false,
            check_vst3: true,
            check_clap: false,
            check_sf2: false,
            check_sfz: false,
            check_jsfx: false,
            check_invalid: false,
        };
        let runner = DiscoveryRunner {
            opts,
            tasks: VecDeque::new(),
            total_tasks: 1,
            completed_tasks: 1,
            active_handle: std::ptr::null_mut(),
            active_label: String::new(),
            state,
            finished: true,
            cancelled: false,
            discovered_count: 1,
        };

        runner.apply_to_database_in_memory(&mut db);

        // LV2 preserved, OldVST3 replaced by NewVST3
        assert!(db.plugins.iter().any(|p| p.name == "KeepLV2"));
        assert!(db.plugins.iter().any(|p| p.name == "NewVST3"));
        assert!(!db.plugins.iter().any(|p| p.name == "OldVST3"));

        // Deleted file pruned from file_cache, new file added
        assert!(!db.file_cache.contains_key(&format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/vst3/Old.vst3")));
        assert!(db.file_cache.contains_key(&format!("{BINARY_NATIVE}:{PLUGIN_VST3}:/vst3/New.vst3")));
    }

    #[test]
    fn cancelled_scan_persists_completed_and_negative_cache_without_touching_plugins() {
        let mut db = PluginDatabase::default();
        db.plugins.push(sample_plugin(BINARY_NATIVE, PLUGIN_VST3, "/vst3/Existing.vst3", "Existing", "id:e"));

        let state = make_state(HashMap::new());
        {
            let mut g = state.lock().unwrap();
            // Completed task
            g.begin_task(BINARY_NATIVE, PLUGIN_LADSPA);
            let k1 = format!("{BINARY_NATIVE}:{PLUGIN_LADSPA}:/ladspa/a.so");
            g.task_cache_updates.push((k1, "sha_a".into(), None));
            g.commit_active_task();

            // Active task when cancelled: one finished negative entry, one partial positive
            g.begin_task(BINARY_WIN64, PLUGIN_VST3);
            let k2 = format!("{BINARY_WIN64}:{PLUGIN_VST3}:/win/bad.vst3");
            g.task_cache_updates.push((k2, "sha_bad".into(), None));
        }

        let runner = DiscoveryRunner {
            opts: DiscoveryOptions::default(),
            tasks: VecDeque::new(),
            total_tasks: 2,
            completed_tasks: 1,
            active_handle: std::ptr::null_mut(),
            active_label: String::new(),
            state,
            finished: true,
            cancelled: true,
            discovered_count: 0,
        };

        let added = runner.apply_partial_cache_in_memory(&mut db);
        assert_eq!(added, 2);
        assert_eq!(db.plugins.len(), 1);
        assert_eq!(db.plugins[0].name, "Existing");
        assert!(db.file_cache.contains_key(&format!("{BINARY_NATIVE}:{PLUGIN_LADSPA}:/ladspa/a.so")));
        assert!(db.file_cache.contains_key(&format!("{BINARY_WIN64}:{PLUGIN_VST3}:/win/bad.vst3")));
    }
}
