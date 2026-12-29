//! Read-only installed-root discovery and preview for external mods (H46).
//!
//! This module never installs, extracts, downloads, executes, migrates or writes
//! anything.  It aggregates per-root reports from [`crate::inspect`] (the H45
//! classifier, using the shared H56 manifest validator) into one bounded view of
//! installed entries, with stable root-namespaced identities, conservative
//! marker/runtime state, exclusions and proven replacement-target conflicts.
//! External rows are display-only: priority and winner are unknown, and nothing
//! here can enable, disable, load or import a foreign mod.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::{Context, Result};
use crate::inspect::{self, Component, ComponentKind, Decision, InspectionReport, Limits, PakState};

pub const REPORT_SCHEMA: u32 = 1;
pub const REPORT_KIND: &str = "pandemonium.installed-view";
const PROJECT: &str = "PUKEY_GODDESS_SHOT_TRICK";
const RT_DLL: &str = concat!("UE", "4SS.dll");
const RT_DIR: &str = concat!("UE", "4SS");
const RT_SETTINGS: &str = concat!("UE", "4SS-settings.ini");
const MAX_ROOTS: usize = 32;
const DEFAULT_AUX_ENTRIES_PER_ROOT: usize = 1024;
const DEFAULT_AUX_ENTRIES: usize = 4096;
const DEFAULT_MARKER_BYTES: u64 = 64 * 1024;
const DEFAULT_FINGERPRINT_COMPONENT_BYTES: u64 = 1024 * 1024;
const DEFAULT_TOTAL_READ_BYTES: u64 = 8 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct InstalledOptions {
    /// Explicit additional roots supplied by the user.  They are never inferred
    /// from external script-runtime settings files.
    pub explicit_roots: Vec<PathBuf>,
    pub limits: Limits,
    pub max_roots: usize,
    pub max_components_per_root: usize,
    pub max_rows: usize,
    /// Per-root and global caps for the auxiliary root-marker listing reads
    /// (on top of H45 `limits` per-root entry/depth/read limits).
    pub max_aux_entries_per_root: usize,
    pub max_aux_entries: usize,
    /// Per marker file read cap (mods.txt) and global auxiliary read budget
    /// shared by marker text and duplicate-bundle fingerprint bytes.
    pub max_marker_bytes: u64,
    pub max_total_read_bytes: u64,
    /// Per-component cap for duplicate-bundle proof hashing.  Exceeding any
    /// cap refuses duplicate exclusion and records an explicit truncation reason.
    pub max_fingerprint_component_bytes: u64,
    /// Include direct base `Content/Paks` stock components as rows.  Default
    /// false: stock is excluded; use a distinct explicit additional root or a
    /// non-aliased path containing the set to surface a direct replacement.
    pub include_stock: bool,
}

impl Default for InstalledOptions {
    fn default() -> Self {
        Self {
            explicit_roots: Vec::new(),
            limits: Limits::default(),
            max_roots: MAX_ROOTS,
            max_components_per_root: 512,
            max_rows: 2048,
            max_aux_entries_per_root: DEFAULT_AUX_ENTRIES_PER_ROOT,
            max_aux_entries: DEFAULT_AUX_ENTRIES,
            max_marker_bytes: DEFAULT_MARKER_BYTES,
            max_total_read_bytes: DEFAULT_TOTAL_READ_BYTES,
            max_fingerprint_component_bytes: DEFAULT_FINGERPRINT_COMPONENT_BYTES,
            include_stock: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RootKind {
    Mods,
    Win64Runtime,
    Paks,
    PaksTildeMods,
    Win64,
    Explicit,
}

impl RootKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Mods => "mods",
            Self::Win64Runtime => "win64_runtime",
            Self::Paks => "paks",
            Self::PaksTildeMods => "paks_tilde_mods",
            Self::Win64 => "win64",
            Self::Explicit => "explicit",
        }
    }

    fn default_scope(self) -> &'static str {
        match self {
            Self::Mods => "top-level mod folders only; managed native mods stay Registry-owned; no recursive settings",
            Self::Win64Runtime => "Win64 external script-runtime Mods root; bounded per-mod folders; no arbitrary settings-path recursion",
            Self::Paks => "direct base Content/Paks stock excluded by default; complete triples preserve original root/filename",
            Self::PaksTildeMods => "~mods root; bounded depth; complete/partial IoStore groups preserved in place",
            Self::Win64 => "top-level proxy/ASI/plugin candidates only; no recursive game-binary inventory",
            Self::Explicit => "explicit user-selected root; read-only; no settings recursion",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalRoot {
    pub id: String,
    pub key: String,
    pub kind: RootKind,
    pub location: String,
    pub display: String,
    pub scope: String,
    pub explicit: bool,
    pub present: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConflictRecord {
    pub target: String,
    pub peers: Vec<String>,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Action {
    pub id: String,
    pub available: bool,
    pub startup_owner: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalRow {
    pub key: String,
    pub root_id: String,
    pub root_kind: RootKind,
    pub kind: String,
    pub decision: String,
    pub h45_decision: String,
    pub h45_id: Option<String>,
    pub source: String,
    pub location: String,
    pub name: String,
    pub owner: String,
    pub startup_owner: String,
    pub dependencies: Vec<String>,
    pub load_after: Vec<String>,
    pub conflicts: Vec<ConflictRecord>,
    pub priority: String,
    pub winner: String,
    pub priority_note: String,
    pub presence: String,
    pub configuration: String,
    pub configuration_detail: String,
    pub runtime: String,
    pub runtime_detail: String,
    pub next_action: String,
    pub allowed_actions: Vec<Action>,
    pub unavailable_reason: String,
    pub evidence: Vec<String>,
    pub restart: String,
    pub targets: Vec<String>,
    pub original_targets: Vec<String>,
    pub uncertainty: Vec<String>,
    pub notices: Vec<String>,
    pub requirements: Vec<String>,
    pub qualified_managed_plugin: bool,
    pub free_bytes_ignored: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManagedCounts {
    pub native_mods: usize,
    pub managed_staged_excluded: usize,
    pub duplicate_bundles_excluded: usize,
    pub loader_backups_excluded: usize,
    pub stock_excluded: usize,
    pub templates_excluded: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalCounts {
    pub rows: usize,
    pub by_kind: BTreeMap<String, usize>,
    pub by_decision: BTreeMap<String, usize>,
    pub by_configuration: BTreeMap<String, usize>,
    pub by_runtime: BTreeMap<String, usize>,
    pub proxy_conflicts: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstalledView {
    pub schema: u32,
    pub kind: String,
    pub game_root: String,
    pub roots: Vec<ExternalRoot>,
    pub rows: Vec<ExternalRow>,
    pub proxy_conflicts: Vec<ExternalRow>,
    pub native_mods: Vec<String>,
    pub notices: Vec<String>,
    pub diagnostics: Vec<String>,
    pub truncated: bool,
    pub truncation_reasons: Vec<String>,
    pub managed: ManagedCounts,
    pub external_counts: ExternalCounts,
}


fn norm_display(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

fn canonical_root(path: &Path) -> Option<PathBuf> {
    let meta = fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return None;
    }
    let canonical = fs::canonicalize(path).ok()?;
    if !canonical.is_dir() {
        return None;
    }
    Some(canonical)
}

fn root_key(kind: RootKind, canonical: &Path) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in canonical.to_string_lossy().replace('\\', "/").to_ascii_lowercase().bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{}:{:016x}", kind.as_str(), hash)
}

/// Discover the default installed roots plus explicit additional roots.
/// Canonical aliases are deduplicated with provenance; script-runtime settings files are
/// reported as scope notices, never followed.
pub fn discover_external_roots(
    game_root: &Path,
    explicit: &[PathBuf],
    max_roots: usize,
) -> (Vec<ExternalRoot>, Vec<String>, Vec<String>) {
    let mut notices = Vec::new();
    let mut diagnostics = Vec::new();
    let mut candidates: Vec<(RootKind, PathBuf, bool)> = Vec::new();
    let win64 = game_root.join(PROJECT).join("Binaries").join("Win64");
    let project = game_root.join(PROJECT);
    let paks = project.join("Content").join("Paks");
    let tilde = paks.join("~mods");

    candidates.push((RootKind::Mods, game_root.join("Mods"), false));
    let rt_lower = RT_DIR.to_ascii_lowercase();
    for rel in ["Mods".to_owned(), format!("{rt_lower}/Mods"), format!("{RT_DIR}/Mods")] {
        candidates.push((RootKind::Win64Runtime, win64.join(rel), false));
    }
    candidates.push((RootKind::Paks, paks.clone(), false));
    candidates.push((RootKind::PaksTildeMods, tilde, false));
    candidates.push((RootKind::Win64, win64.clone(), false));
    for explicit_path in explicit {
        let path = if explicit_path.is_absolute() {
            explicit_path.clone()
        } else {
            game_root.join(explicit_path)
        };
        candidates.push((RootKind::Explicit, path, true));
    }

    // Structural external script-runtime directories are included when they
    // exist beside Win64 DLLs; their Mods child is a named root above.
    if let Ok(entries) = fs::read_dir(&win64) {
        let mut runtime_dirs = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            let lower = name.to_ascii_lowercase();
            if entry.file_type().map(|t| t.is_dir()).unwrap_or(false)
                && (lower == rt_lower || lower == format!("{rt_lower}-loader"))
            {
                runtime_dirs.push(entry.path());
            }
        }
        runtime_dirs.sort();
        for dir in runtime_dirs {
            candidates.push((RootKind::Win64Runtime, dir.join("Mods"), false));
        }
    }

    let mut seen: BTreeMap<PathBuf, usize> = BTreeMap::new();
    let mut roots: Vec<ExternalRoot> = Vec::new();
    for (kind, path, is_explicit) in candidates {
        if roots.len() >= max_roots.max(1) {
            diagnostics.push(format!(
                "root discovery capped at {max_roots}; remaining roots were not scanned"
            ));
            break;
        }
        let Some(canonical) = canonical_root(&path) else {
            if is_explicit {
                notices.push(format!(
                    "explicit additional root is missing, not a directory or is a link: {}",
                    norm_display(&path)
                ));
            }
            continue;
        };
        if let Some(&index) = seen.get(&canonical) {
            if kind == RootKind::Explicit {
                roots[index].explicit = true;
                notices.push(format!(
                    "explicit root {} aliases existing {} root {}; deduplicated",
                    norm_display(&path),
                    roots[index].kind.as_str(),
                    roots[index].location
                ));
            }
            continue;
        }
        let key = root_key(kind, &canonical);
        let id = format!("root:{}", key);
        let root = ExternalRoot {
            id,
            key: key.clone(),
            kind,
            location: norm_display(&path),
            display: format!("{} ({})", norm_display(&path), kind.as_str()),
            scope: kind.default_scope().to_owned(),
            explicit: is_explicit,
            present: true,
        };
        seen.insert(canonical, roots.len());
        roots.push(root);
    }

    // Report script-runtime settings scope conservatively; never recurse into
    // arbitrary paths named there.
    for settings in [
        win64.join(RT_SETTINGS),
        win64.join(&rt_lower).join(RT_SETTINGS),
        win64.join("Mods").join("mods.txt"),
        game_root.join("Mods").join("mods.txt"),
    ] {
        if settings.is_file() {
            let lower = settings
                .file_name()
                .map(|n| n.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            if lower.contains("settings") {
                notices.push(format!(
                    "script-runtime settings file {} may name additional mod roots or ControllingModsTxt overrides; scope unresolved, pass explicit additional roots instead of recursing into settings paths",
                    norm_display(&settings)
                ));
            }
        }
    }

    (roots, notices, diagnostics)
}

struct ScanBudget {
    max_entries_per_root: usize,
    max_entries: usize,
    max_total_read_bytes: u64,
    entries_root: usize,
    entries_total: usize,
    read_bytes: u64,
    truncated: bool,
    reasons: Vec<String>,
}

impl ScanBudget {
    fn new(options: &InstalledOptions) -> Self {
        Self {
            max_entries_per_root: options.max_aux_entries_per_root.max(1),
            max_entries: options.max_aux_entries.max(1),
            max_total_read_bytes: options.max_total_read_bytes,
            entries_root: 0,
            entries_total: 0,
            read_bytes: 0,
            truncated: false,
            reasons: Vec::new(),
        }
    }

    fn start_root(&mut self) {
        self.entries_root = 0;
    }

    fn note(&mut self, reason: String) {
        self.truncated = true;
        if self.reasons.len() < 128 && !self.reasons.contains(&reason) {
            self.reasons.push(reason);
        }
    }

    fn consume_entry(&mut self, root_label: &str) -> bool {
        if self.entries_root >= self.max_entries_per_root {
            self.note(format!(
                "{root_label}: auxiliary entry cap {} per root reached; remaining marker/listing entries skipped",
                self.max_entries_per_root
            ));
            return false;
        }
        if self.entries_total >= self.max_entries {
            self.note(format!(
                "auxiliary entry cap {} total reached; remaining marker/listing entries skipped",
                self.max_entries
            ));
            return false;
        }
        self.entries_root += 1;
        self.entries_total += 1;
        true
    }

    fn consume_read(&mut self, bytes: u64, root_label: &str) -> bool {
        if self.read_bytes.saturating_add(bytes) > self.max_total_read_bytes {
            self.note(format!(
                "auxiliary read budget {} bytes exhausted at {root_label}; remaining marker/fingerprint reads skipped or duplicate proof refused",
                self.max_total_read_bytes
            ));
            return false;
        }
        self.read_bytes = self.read_bytes.saturating_add(bytes);
        true
    }
}

/// Read a bounded regular file, charging `budget` before reading and detecting
/// growth beyond the cap.  Returns None (and records truncation) when the cap
/// or budget is exceeded.
fn read_bounded_file(
    path: &Path,
    max_bytes: u64,
    budget: &mut ScanBudget,
    root_label: &str,
    what: &str,
) -> Option<Vec<u8>> {
    let meta = match fs::metadata(path) {
        Ok(meta) if meta.is_file() => meta,
        _ => return None,
    };
    if meta.len() > max_bytes {
        budget.note(format!(
            "{root_label}: {what} {} exceeds {max_bytes}-byte cap; read skipped",
            path.display()
        ));
        return None;
    }
    if !budget.consume_read(meta.len(), root_label) {
        return None;
    }
    let file = match fs::File::open(path) {
        Ok(file) => file,
        Err(_) => {
            budget.note(format!("{root_label}: {what} {} could not be opened", path.display()));
            return None;
        }
    };
    let mut data = Vec::new();
    if file.take(max_bytes.saturating_add(1)).read_to_end(&mut data).is_err() {
        budget.note(format!("{root_label}: {what} {} could not be read", path.display()));
        return None;
    }
    if data.len() as u64 > max_bytes {
        budget.note(format!(
            "{root_label}: {what} {} exceeded {max_bytes}-byte cap while reading; read skipped",
            path.display()
        ));
        return None;
    }
    if data.len() as u64 > meta.len() {
        if !budget.consume_read(data.len() as u64 - meta.len(), root_label) {
            return None;
        }
    }
    Some(data)
}

#[derive(Default)]
struct RootMarkers {
    mods: BTreeMap<String, Option<bool>>,
    bad_value: bool,
    override_file: bool,
    uncertain: bool,
}

impl RootMarkers {
    fn load(
        root_path: &Path,
        options: &InstalledOptions,
        budget: &mut ScanBudget,
        root_label: &str,
    ) -> Self {
        let mut markers = Self::default();
        let mods_txt = root_path.join("mods.txt");
        if mods_txt.is_file() {
            match read_bounded_file(
                &mods_txt,
                options.max_marker_bytes,
                budget,
                root_label,
                "marker file",
            ) {
                Some(bytes) => match String::from_utf8(bytes) {
                    Ok(text) => {
                        for line in text.lines() {
                            let line = line.trim();
                            if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
                                continue;
                            }
                            if let Some((name, value)) = line.split_once(':') {
                                let key = name.trim().to_ascii_lowercase();
                                let value = value.trim();
                                if value == "1" || value.eq_ignore_ascii_case("true") {
                                    markers.mods.insert(key, Some(true));
                                } else if value == "0" || value.eq_ignore_ascii_case("false") {
                                    markers.mods.insert(key, Some(false));
                                } else {
                                    markers.bad_value = true;
                                }
                            }
                        }
                    }
                    Err(_) => markers.uncertain = true,
                },
                None => markers.uncertain = true,
            }
        }
        // Version-specific override files: recognized conservatively, bounded by
        // the auxiliary entry budget and never guessed.
        match fs::read_dir(root_path) {
            Ok(entries) => {
                for entry in entries.flatten() {
                    if !budget.consume_entry(root_label) {
                        markers.uncertain = true;
                        break;
                    }
                    let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
                    if name != "mods.txt"
                        && (name.starts_with("mods-")
                            || name.starts_with("mods_")
                            || name.starts_with("mods."))
                    {
                        markers.override_file = true;
                    }
                }
            }
            Err(_) => {
                // Missing/unreadable root listing: an override file cannot be
                // ruled out, so keep configuration unconfirmed.
                markers.uncertain = true;
            }
        }
        markers
    }
}

fn marker_state(
    markers: &RootMarkers,
    root_path: &Path,
    component_source: &str,
    _files: &[String],
) -> (String, String) {
    // Locate the script/mod folder by walking up from the component source to
    // the selected root and looking for a recognized enabled marker.  A
    // component whose source itself is the selected root uses that root.
    let mut rel = PathBuf::from(component_source);
    if component_source == "." || component_source.is_empty() {
        rel = PathBuf::new();
    }
    if rel
        .extension()
        .map(|e| !e.to_string_lossy().is_empty())
        .unwrap_or(false)
        && !root_path.join(&rel).is_dir()
    {
        if let Some(parent) = rel.parent() {
            rel = parent.to_path_buf();
        }
    }
    let mut folder = root_path.join(&rel);
    let mut marker_dir = None;
    let mut probe = folder.clone();
    loop {
        if probe.join("enabled.txt").is_file() {
            marker_dir = Some(probe.clone());
            break;
        }
        if probe == root_path {
            break;
        }
        match probe.parent() {
            Some(parent) => probe = parent.to_path_buf(),
            None => break,
        }
    }
    if marker_dir.is_none() && folder != root_path {
        let first = rel.components().next().map(|c| root_path.join(c.as_os_str()));
        if let Some(first) = first {
            if first.is_dir() {
                folder = first;
            }
        }
    }
    let folder = marker_dir.unwrap_or(folder);
    let folder_name = folder
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();

    let enabled_txt = folder.join("enabled.txt").is_file() || folder.join("Enabled.txt").is_file();
    if markers.uncertain {
        return (
            "override_unconfirmed".to_owned(),
            "marker/root listing exceeded the bounded read or entry budget (or was unreadable); effective enabled state unconfirmed".to_owned(),
        );
    }
    if markers.override_file || markers.bad_value {
        return (
            "override_unconfirmed".to_owned(),
            "version-specific override present or ControllingModsTxt entry with unknown runtime version; effective enabled state unconfirmed".to_owned(),
        );
    }
    let listed = markers.mods.get(&folder_name.to_ascii_lowercase()).copied().flatten();
    match (enabled_txt, listed) {
        (true, Some(false)) => (
            "conflicting".to_owned(),
            "enabled.txt present but mods.txt lists this mod disabled; effective enabled state unconfirmed".to_owned(),
        ),
        (true, _) => (
            "enabled".to_owned(),
            "enabled.txt marker present (configured enabled; not proof of execution)".to_owned(),
        ),
        (false, Some(true)) => (
            "enabled".to_owned(),
            "mods.txt lists this mod enabled (configured enabled; not proof of execution)".to_owned(),
        ),
        (false, Some(false)) => (
            "disabled".to_owned(),
            "mods.txt lists this mod disabled (configured disabled)".to_owned(),
        ),
        (false, None) => (
            "unknown".to_owned(),
            "no recognized enabled.txt/mods.txt entry; configuration unconfirmed".to_owned(),
        ),
    }
}

fn win64_runtime_present(game_root: &Path) -> bool {
    let win64 = game_root.join(PROJECT).join("Binaries").join("Win64");
    let rt_lower = RT_DIR.to_ascii_lowercase();
    for name in [RT_DLL, rt_lower.as_str(), "dwmapi.dll"] {
        if win64.join(name).is_file() {
            return true;
        }
    }
    for rel in [
        rt_lower.clone(),
        RT_DIR.to_owned(),
        format!("{rt_lower}/{RT_DLL}"),
        format!("{RT_DIR}/{RT_DLL}"),
    ] {
        if win64.join(&rel).is_file() || win64.join(&rel).is_dir() {
            return true;
        }
    }
    false
}

fn win64_top_level_names(game_root: &Path) -> BTreeSet<String> {
    let win64 = game_root.join(PROJECT).join("Binaries").join("Win64");
    let mut out = BTreeSet::new();
    if let Ok(entries) = fs::read_dir(win64) {
        for entry in entries.flatten() {
            if let Ok(name) = entry.file_name().into_string() {
                out.insert(name.to_ascii_lowercase());
            }
        }
    }
    out
}

fn is_candidate_win64_file(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.ends_with(".asi") {
        return true;
    }
    matches!(
        lower.as_str(),
        "version.dll" | "dwmapi.dll" | "asiloader.ini"
    ) || lower == RT_DLL.to_ascii_lowercase()
        || (lower.ends_with("-settings.ini") && !lower.contains("pandemonium"))
        || (lower.ends_with(".ini")
            && (lower.contains("asi")
                || lower.contains("proxy")
                || lower.contains(concat!("ue", "4ss"))))
}

fn is_loader_backup_path(source: &str) -> bool {
    source.split('/').any(|seg| {
        let lower = seg.to_ascii_lowercase();
        lower.starts_with("legacy-backup-") || lower == "backups" || lower == "savebackup"
    })
}


fn is_proven_staged_group(component: &Component, root_path: &Path) -> bool {
    if component.files.is_empty() {
        return false;
    }
    component.files.iter().all(|field| {
        let path = root_path.join(field);
        let Some(dir) = path.parent() else {
            return false;
        };
        let Some(name) = path.file_name().map(|n| n.to_string_lossy().to_string()) else {
            return false;
        };
        let lower = name.to_ascii_lowercase();
        let is_member = lower.ends_with(".pak")
            || lower.ends_with(".utoc")
            || lower.ends_with(".ucas");
        if !is_member {
            return false;
        }
        let base = lower.rsplit_once('.').map(|(s, _)| s).unwrap_or(&lower);
        (base.starts_with("pndm_") || base.starts_with("pgst_"))
            && base.ends_with("_p")
            && dir.join(format!("{name}.pndmsig")).is_file()
    })
}

fn component_source_base(component_source: &str) -> String {
    if component_source == "." || component_source.is_empty() {
        String::new()
    } else if Path::new(component_source).extension().is_some()
        && !component_source.ends_with('/')
    {
        Path::new(component_source)
            .parent()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_default()
    } else {
        component_source.to_owned()
    }
}

fn fingerprint(
    root_path: &Path,
    component: &Component,
    options: &InstalledOptions,
    budget: &mut ScanBudget,
    root_label: &str,
) -> Option<String> {
    if component.files.is_empty() {
        return None;
    }
    let base = component_source_base(&component.source);
    let mut parts = Vec::new();
    let mut total = 0u64;
    let cap = options.max_fingerprint_component_bytes;
    let mut files = component.files.clone();
    files.sort();
    for field in files {
        let path = root_path.join(&field);
        let meta = match fs::metadata(&path) {
            Ok(meta) if meta.is_file() => meta,
            _ => {
                budget.note(format!(
                    "{root_label}: duplicate-bundle proof skipped for {}: {} is missing or not a regular file",
                    component.source, field
                ));
                return None;
            }
        };
        let remaining = cap.saturating_sub(total);
        if meta.len() > remaining {
            budget.note(format!(
                "{root_label}: duplicate-bundle proof skipped for {}: exceeds {cap}-byte per-component cap; duplicate exclusion refused",
                component.source
            ));
            return None;
        }
        if !budget.consume_read(meta.len(), root_label) {
            return None;
        }
        let file = match fs::File::open(&path) {
            Ok(file) => file,
            Err(_) => {
                budget.note(format!(
                    "{root_label}: duplicate-bundle proof could not open {}",
                    path.display()
                ));
                return None;
            }
        };
        let mut bytes = Vec::new();
        if file.take(remaining.saturating_add(1)).read_to_end(&mut bytes).is_err() {
            budget.note(format!(
                "{root_label}: duplicate-bundle proof could not read {}",
                path.display()
            ));
            return None;
        }
        if bytes.len() as u64 > remaining {
            budget.note(format!(
                "{root_label}: duplicate-bundle proof skipped for {}: exceeds {cap}-byte per-component cap while reading; duplicate exclusion refused",
                component.source
            ));
            return None;
        }
        if bytes.len() as u64 > meta.len() {
            if !budget.consume_read(bytes.len() as u64 - meta.len(), root_label) {
                return None;
            }
        }
        total += bytes.len() as u64;
        let rel = if !base.is_empty() {
            field
                .strip_prefix(&(base.clone() + "/"))
                .unwrap_or(&field)
                .to_owned()
        } else {
            field
        };
        parts.push(format!(
            "{}:{}:{}",
            rel,
            bytes.len(),
            crate::release::sha256_hex(&bytes)
        ));
    }
    Some(parts.join("\n"))
}

fn has_valid_native_mod(component: &Component) -> bool {
    component.kind == ComponentKind::NativeMod
}

fn managed_native_folder(component: &Component, _all: &[Component]) -> Option<String> {
    if !has_valid_native_mod(component) {
        return None;
    }
    Some(component.source.trim_matches('.').trim_matches('/').to_lowercase())
}

fn target_for_row(kind: RootKind, component: &Component, root_path: &Path) -> Vec<String> {
    let mut targets = BTreeSet::new();
    match kind {
        RootKind::Paks => {
            for file in &component.files {
                targets.insert(format!("{PROJECT}/Content/Paks/{file}"));
            }
            for target in component
                .original_targets
                .iter()
                .chain(component.targets.iter())
            {
                if target.starts_with(&format!("{PROJECT}/Content/Paks/")) {
                    targets.insert(target.clone());
                }
            }
        }
        RootKind::PaksTildeMods => {
            for file in &component.files {
                targets.insert(format!("{PROJECT}/Content/Paks/~mods/{file}"));
            }
        }
        _ => {
            for target in component
                .original_targets
                .iter()
                .chain(component.targets.iter())
            {
                targets.insert(target.clone());
            }
        }
    }
    let _ = root_path;
    targets.into_iter().collect()
}

fn derive_runtime_kind(
    root_kind: RootKind,
    kind: ComponentKind,
    component: &Component,
    script_runtime_present: bool,
    has_asi_host: bool,
) -> (String, String) {
    let mut copy = component.clone();
    copy.kind = kind;
    derive_runtime(root_kind, &copy, script_runtime_present, has_asi_host)
}

fn derive_runtime(
    root_kind: RootKind,
    component: &Component,
    script_runtime_present: bool,
    has_asi_host: bool,
) -> (String, String) {
    match component.kind {
        ComponentKind::PakGroup => {
            let state = component.pak.as_ref().map(|p| p.state);
            match state {
                Some(PakState::Complete) => (
                    "unconfirmed".to_owned(),
                    "complete IoStore triple present on disk; mount and priority are not verified"
                        .to_owned(),
                ),
                Some(PakState::Partial) | Some(PakState::Standalone) => (
                    "missing".to_owned(),
                    "incomplete IoStore set; the loader skips it and it cannot mount as a complete set"
                        .to_owned(),
                ),
                None => (
                    "unknown".to_owned(),
                    "pak state unavailable from inspection".to_owned(),
                ),
            }
        }
        ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime => {
            if script_runtime_present {
                (
                    "unconfirmed".to_owned(),
                    "script-runtime files are present on disk; external execution is not verified"
                        .to_owned(),
                )
            } else {
                (
                    "missing".to_owned(),
                    "no external script runtime DLL/directory found beside Win64; script root cannot run"
                        .to_owned(),
                )
            }
        }
        ComponentKind::AsiHost => (
            "unconfirmed".to_owned(),
            "ASI host present on disk; startup and forwarded exports are not verified".to_owned(),
        ),
        ComponentKind::AsiPlugin => {
            if has_asi_host {
                (
                    "unconfirmed".to_owned(),
                    "ASI host present on disk; plugin compatibility and activation are not verified"
                        .to_owned(),
                )
            } else {
                (
                    "missing".to_owned(),
                    "no ASI host found; the plugin has no verified startup owner".to_owned(),
                )
            }
        }
        ComponentKind::ProxyBundle => (
            "unconfirmed".to_owned(),
            "proxy DLL/bundle present on disk; startup owner and compatibility are not verified"
                .to_owned(),
        ),
        ComponentKind::NativeMod => (
            "unconfirmed".to_owned(),
            "managed native mod state is Registry-owned; installer preview is read-only".to_owned(),
        ),
        ComponentKind::Config | ComponentKind::ManualText => (
            "unknown".to_owned(),
            "configuration text; no runtime execution is inferred".to_owned(),
        ),
        _ => {
            if root_kind == RootKind::Win64 {
                (
                    "unconfirmed".to_owned(),
                    "top-level Win64 candidate present; compatibility is not verified".to_owned(),
                )
            } else {
                (
                    "unknown".to_owned(),
                    "runtime effect is not verified".to_owned(),
                )
            }
        }
    }
}

fn startup_owner_kind(
    kind: ComponentKind,
    component: &Component,
    script_runtime_present: bool,
    has_asi_host: bool,
    has_version_proxy: bool,
    qualified_parent: Option<&str>,
) -> String {
    let mut copy = component.clone();
    copy.kind = kind;
    startup_owner(&copy, script_runtime_present, has_asi_host, has_version_proxy, qualified_parent)
}

fn startup_owner(
    component: &Component,
    script_runtime_present: bool,
    has_asi_host: bool,
    has_version_proxy: bool,
    qualified_parent: Option<&str>,
) -> String {
    if let Some(parent) = qualified_parent {
        return format!("PandemoniumLoader managed plugin (parent mod {parent})");
    }
    match component.kind {
        ComponentKind::PakGroup => "Game/Pandemonium mount (priority/winner unverified)".to_owned(),
        ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime => {
            if script_runtime_present {
                "External script runtime (startup owner; execution unverified)".to_owned()
            } else {
                "Unresolved: script runtime missing on disk".to_owned()
            }
        }
        ComponentKind::AsiHost => "External ASI host (startup owner candidate)".to_owned(),
        ComponentKind::AsiPlugin => {
            if has_asi_host {
                "External ASI host (explicit external startup owner)".to_owned()
            } else {
                "Unresolved: no ASI host found".to_owned()
            }
        }
        ComponentKind::ProxyBundle => {
            if has_version_proxy {
                "Unverified proxy conflict at Win64/version.dll (Pandemonium proxy and/or external proxy/ASI host)".to_owned()
            } else {
                "External proxy/ASI candidate (owner unverified)".to_owned()
            }
        }
        ComponentKind::Config | ComponentKind::ManualText => {
            "External/manual owner (not loaded by PandemoniumLoader)".to_owned()
        }
        ComponentKind::InvalidManifest => "Unresolved: invalid manifest is not loaded as native".to_owned(),
        _ => "External owner (not loaded by PandemoniumLoader)".to_owned(),
    }
}

fn next_action_kind(
    kind: ComponentKind,
    component: &Component,
    decision: &str,
    conflicts: &[ConflictRecord],
    configuration: &str,
) -> String {
    let mut copy = component.clone();
    copy.kind = kind;
    next_action(&copy, decision, conflicts, configuration)
}

fn next_action(
    component: &Component,
    decision: &str,
    conflicts: &[ConflictRecord],
    configuration: &str,
) -> String {
    if !conflicts.is_empty() || decision == "collision" {
        return "Resolve the same exact replacement-target conflict manually; package contents, priority and winner are unverified.".to_owned();
    }
    if component.kind == ComponentKind::InvalidManifest {
        return "Fix mod.json manually; invalid manifest stays invalid_manifest/manual (not native-ready or external-ready).".to_owned();
    }
    match decision {
        "native_as_is" => "Managed native mod; use its Registry row (H46 external view is read-only).".to_owned(),
        "possible_local_pak_wrapper" => {
            if configuration == "missing" {
                "Incomplete/unsupported set; add the missing IoStore members manually."
                    .to_owned()
            } else {
                "Leave the unmanaged set in place (read-only); H47 owns managed import. Priority/winner remain unverified.".to_owned()
            }
        }
        "external_owner" => {
            if component.kind == ComponentKind::InvalidManifest {
                "Fix mod.json manually; invalid manifests stay invalid_manifest/manual."
                    .to_owned()
            } else {
                "Use the external owner/runtime; H46 shows inventory and read-only details only (no enable, load or import).".to_owned()
            }
        }
        "manual" => "Manage manually; review requirements and uncertainty (read-only in H46).".to_owned(),
        "unsupported" => "Unsupported or incomplete input; keep manual and add missing members.".to_owned(),
        _ => "Review read-only details and uncertainty; do not infer loading or priority.".to_owned(),
    }
}

fn unavailable_reason_kind(
    kind: ComponentKind,
    component: &Component,
    startup: &str,
) -> String {
    let mut copy = component.clone();
    copy.kind = kind;
    unavailable_reason(&copy, startup)
}

fn unavailable_reason(component: &Component, startup: &str) -> String {
    let action = match component.kind {
        ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime => {
            "enable/disable/load/import"
        }
        ComponentKind::PakGroup => "enable/disable/import/reorder",
        ComponentKind::AsiHost | ComponentKind::AsiPlugin | ComponentKind::ProxyBundle => {
            "enable/disable/activate"
        }
        ComponentKind::Config | ComponentKind::ManualText => "enable/disable/edit",
        _ => "enable/disable/load/import",
    };
    format!(
        "{action} unavailable in H46: external read-only entry owned by {startup}; no foreign script load, settings write or migration"
    )
}

#[derive(Clone)]
struct PendingRow {
    row: ExternalRow,
    component: Component,
    root_path: PathBuf,
    fingerprint: Option<String>,
    is_managed_excluded: bool,
}

/// Build the bounded read-only installed view.  Never writes to the game tree.
pub fn inspect_installed(game_root: &Path, options: &InstalledOptions) -> Result<InstalledView> {
    let (roots, mut notices, mut diagnostics) =
        discover_external_roots(game_root, &options.explicit_roots, options.max_roots);
    let script_runtime_present = win64_runtime_present(game_root);
    let win64_names = win64_top_level_names(game_root);
    let has_asi_host = win64_names
        .iter()
        .any(|n| n == "asiloader.ini" || (n.ends_with("-settings.ini") && n.contains("asi")));
    let has_version_proxy = win64_names.contains("version.dll");
    let _ = has_version_proxy;

    let mut managed = ManagedCounts::default();
    let mut native_mods = Vec::new();
    let mut pending: Vec<PendingRow> = Vec::new();
    let mut truncated = false;
    let mut truncation_reasons = Vec::new();
    let mut root_records: Vec<ExternalRoot> = Vec::new();
    let mut budget = ScanBudget::new(options);

    for root in roots {
        let path = PathBuf::from(&root.location);
        root_records.push(root.clone());
        if !path.is_dir() {
            continue;
        }
        budget.start_root();
        let report: InspectionReport = match inspect::inspect_with_limits(&path, &options.limits) {
            Ok(report) => report,
            Err(error) => {
                diagnostics.push(format!(
                    "root {} could not be inspected read-only: {error}",
                    root.location
                ));
                continue;
            }
        };
        if report.truncated {
            truncated = true;
            for reason in &report.truncation_reasons {
                truncation_reasons.push(format!("{}: {reason}", root.id));
            }
        }
        for diagnostic in &report.diagnostics {
            diagnostics.push(format!("{}: {diagnostic}", root.id));
        }
        for notice in &report.notices {
            notices.push(format!("{}: {notice}", root.id));
        }
        let components = &report.components;
        let root_label = root.id.clone();
        let root_markers = RootMarkers::load(&path, options, &mut budget, &root_label);
        let managed_folders: BTreeSet<String> = components
            .iter()
            .filter_map(|c| managed_native_folder(c, components))
            .filter(|s| !s.is_empty())
            .collect();

        let mut per_root = 0usize;
        for component in components {
            if per_root >= options.max_components_per_root {
                truncated = true;
                truncation_reasons.push(format!(
                    "{}: component cap {} reached; remaining components omitted",
                    root.id, options.max_components_per_root
                ));
                break;
            }
            let files = &component.files;
            if root.kind == RootKind::Paks
                && (component.source.to_ascii_lowercase().starts_with("~mods")
                    || component
                        .files
                        .iter()
                        .any(|f| f.to_ascii_lowercase().starts_with("~mods/")))
            {
                continue;
            }
            // Managed native mods are Registry-owned; exclude from external rows
            // but keep a managed count/notice.  Invalid manifests stay visible.
            if component.kind == ComponentKind::NativeMod {
                managed.native_mods += 1;
                if let Some(stable) = &component.stable_id {
                    native_mods.push(stable.clone());
                } else if !component.source.is_empty() {
                    native_mods.push(component.source.clone());
                }
                // Native component itself is excluded; nested runtime/proxy
                // components are handled as qualified managed plugins below.
                continue;
            }
            if component.kind == ComponentKind::StockContent
                || component.kind == ComponentKind::StockHelper
            {
                if root.kind == RootKind::Paks && !options.include_stock {
                    managed.stock_excluded += 1;
                    continue;
                }
                if root.kind == RootKind::Paks && options.include_stock {
                    // Included as explicit-stock visible row only when requested.
                } else {
                    managed.stock_excluded += 1;
                    continue;
                }
            }
            if component.kind == ComponentKind::Template {
                managed.templates_excluded += 1;
                continue;
            }
            // Win64 root: only top-level proxy/ASI/plugin candidates; drop
            // unrelated game/loader stock binaries and the loader tree before
            // counting loader-backup exclusions from nested paths.
            if root.kind == RootKind::Win64 {
                if files.is_empty() {
                    continue;
                }
                if !files.iter().all(|f| !f.contains('/') && is_candidate_win64_file(f)) {
                    continue;
                }
            }
            if is_loader_backup_path(&component.source) {
                managed.loader_backups_excluded += 1;
                continue;
            }
            // Managed staged copies in ~mods/Paks: exclude only with matching sidecars.
            if matches!(root.kind, RootKind::Paks | RootKind::PaksTildeMods)
                && component.kind == ComponentKind::PakGroup
                && is_proven_staged_group(component, &path)
            {
                managed.managed_staged_excluded += 1;
                continue;
            }
            // Components under a managed native mod folder: only qualified
            // managed plugin/runtime components stay visible as managed plugins.
            let mut qualified_parent = None;
            let mut managed_excluded = false;
            if root.kind == RootKind::Mods {
                let source_key = component
                    .source
                    .trim_matches('.')
                    .trim_matches('/')
                    .to_lowercase();
                if let Some(parent) = managed_folders
                    .iter()
                    .find(|folder| source_key == **folder || source_key.starts_with(&format!("{folder}/")))
                {
                    let pluginish = matches!(
                        component.kind,
                        ComponentKind::BundledRuntime
                            | ComponentKind::AsiHost
                            | ComponentKind::AsiPlugin
                            | ComponentKind::ProxyBundle
                    ) || (component.kind == ComponentKind::UnknownBinary
                        && component.files.iter().any(|f| {
                            let l = f.to_ascii_lowercase();
                            l.ends_with(".dll") || l.ends_with(".asi")
                        }));
                    if pluginish {
                        qualified_parent = Some(parent.clone());
                    } else {
                        managed_excluded = true;
                    }
                }
            }
            let _ = managed_excluded;
            let qualified = qualified_parent.is_some();

            let has_lua = files.iter().any(|f| {
                let lower = f.to_ascii_lowercase();
                lower.ends_with(".lua") && (lower.contains("/scripts/") || lower.starts_with("scripts/"))
            });
            let is_top_runtime_dll = root.kind == RootKind::Win64
                && files.len() == 1
                && files[0].eq_ignore_ascii_case(RT_DLL);
            let mut effective_kind = component.kind;
            let mut display_kind = component.kind.as_str().to_owned();
            if matches!(component.kind, ComponentKind::UnknownFile | ComponentKind::MixedBundle)
                && has_lua
                && !qualified
            {
                effective_kind = ComponentKind::ScriptRuntimeRoot;
                display_kind = "script_runtime_root".to_owned();
            } else if is_top_runtime_dll {
                effective_kind = ComponentKind::BundledRuntime;
                display_kind = "bundled_runtime".to_owned();
            }
            let (effective_decision, effective_restart) = if effective_kind != component.kind {
                let d = if effective_kind == ComponentKind::BundledRuntime {
                    "external_owner"
                } else {
                    "external_owner"
                };
                (d, "external_runtime_restart")
            } else {
                let base_decision = match effective_kind {
                    ComponentKind::PakGroup => match component.pak.as_ref().map(|p| p.state) {
                        Some(PakState::Complete) => "possible_local_pak_wrapper",
                        _ => "unsupported",
                    },
                    _ if component.decision == Decision::Collision => "manual",
                    _ => component.decision.as_str(),
                };
                (base_decision, component.restart.as_str())
            };
            let (mut configuration, mut configuration_detail) = if matches!(
                effective_kind,
                ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime
            ) || qualified
            {
                marker_state(&root_markers, &path, &component.source, files)
            } else {
                (
                    "not_applicable".to_owned(),
                    "marker configuration not applicable to this component kind".to_owned(),
                )
            };
            let (runtime, runtime_detail) =
                derive_runtime_kind(root.kind, effective_kind, component, script_runtime_present, has_asi_host);
            let startup = startup_owner_kind(
                effective_kind,
                component,
                script_runtime_present,
                has_asi_host,
                has_version_proxy,
                qualified_parent.as_deref(),
            );
            let decision = effective_decision;
            let source = component.source.clone();
            let key = format!(
                "external:{}:{}",
                root.key,
                component.id
            );
            let location = if let Some(first) = component.files.first() {
                norm_display(&path.join(first))
            } else if source == "." || source.is_empty() {
                norm_display(&path)
            } else {
                format!("{}/{}", norm_display(&path), source)
            };
            let mut name = component
                .name
                .clone()
                .filter(|n| !n.is_empty())
                .unwrap_or_else(|| {
                    if source == "." || source.is_empty() {
                        ".".to_owned()
                    } else {
                        source
                            .rsplit('/')
                            .next()
                            .unwrap_or(&source)
                            .to_owned()
                    }
                });
            if effective_kind == ComponentKind::ScriptRuntimeRoot
                && (name.to_ascii_lowercase().ends_with(".lua") || source.contains('/'))
            {
                let first = source.split('/').next().unwrap_or(&source);
                if !first.is_empty() && first != "." {
                    name = first.to_owned();
                }
            }
            let owner = component
                .owner
                .clone()
                .filter(|o| !o.is_empty())
                .unwrap_or_else(|| {
                    if qualified {
                        qualified_parent.clone().unwrap_or_else(|| "PandemoniumLoader".to_owned())
                    } else {
                        "external/manual".to_owned()
                    }
                });
            let dependencies = component.dependencies.clone();
            let load_after = component.load_after.clone();
            let targets = target_for_row(root.kind, component, &path);
            let original_targets = component.original_targets.clone();
            let next = next_action_kind(effective_kind, component, decision, &[], &configuration);
            let startup_for_reason = startup.clone();
            let allowed = vec![
                Action {
                    id: "select".to_owned(),
                    available: true,
                    startup_owner: startup.clone(),
                    reason: "read-only row selection/details are always available".to_owned(),
                },
                Action {
                    id: "details".to_owned(),
                    available: true,
                    startup_owner: startup.clone(),
                    reason: "read-only details show source, owner, states, conflicts and next action".to_owned(),
                },
                Action {
                    id: "refresh".to_owned(),
                    available: true,
                    startup_owner: startup.clone(),
                    reason: "read-only re-scan after external file/marker changes".to_owned(),
                },
                Action {
                    id: "explicit_root".to_owned(),
                    available: true,
                    startup_owner: startup.clone(),
                    reason: "user may pass additional roots explicitly; settings paths are not followed".to_owned(),
                },
                Action {
                    id: "toggle".to_owned(),
                    available: false,
                    startup_owner: startup.clone(),
                    reason: "external read-only entry; H46 does not enable/disable foreign rows".to_owned(),
                },
                Action {
                    id: "load".to_owned(),
                    available: false,
                    startup_owner: startup.clone(),
                    reason: "foreign loading/runtime qualification belongs to H48/H49".to_owned(),
                },
                Action {
                    id: "import".to_owned(),
                    available: false,
                    startup_owner: startup.clone(),
                    reason: "managed import belongs to H47".to_owned(),
                },
                Action {
                    id: "settings".to_owned(),
                    available: false,
                    startup_owner: startup.clone(),
                    reason: "external settings marker/config edits are not performed by H46".to_owned(),
                },
            ];
            let unavailable = unavailable_reason_kind(effective_kind, component, &startup_for_reason);
            let mut evidence = Vec::new();
            for file in files {
                evidence.push(file.clone());
            }
            let row = ExternalRow {
                key,
                root_id: root.id.clone(),
                root_kind: root.kind,
                kind: display_kind,
                decision: decision.to_owned(),
                h45_decision: component.decision.as_str().to_owned(),
                h45_id: Some(component.id.clone()),
                source: source.clone(),
                location,
                name,
                owner,
                startup_owner: startup,
                dependencies,
                load_after,
                conflicts: Vec::new(),
                priority: "unknown".to_owned(),
                winner: "unknown".to_owned(),
                priority_note: "priority/winner unknown; display order is not priority; numeric patch suffixes are preserved, not interpreted".to_owned(),
                presence: "present".to_owned(),
                configuration: std::mem::take(&mut configuration),
                configuration_detail: std::mem::take(&mut configuration_detail),
                runtime,
                runtime_detail,
                next_action: next,
                allowed_actions: allowed,
                unavailable_reason: unavailable,
                evidence,
                restart: effective_restart.to_owned(),
                targets,
                original_targets,
                uncertainty: component.uncertainty.clone(),
                notices: component.notices.clone(),
                requirements: component.requirements.clone(),
                qualified_managed_plugin: qualified,
                free_bytes_ignored: false,
            };
            let fp_kind = matches!(
                effective_kind,
                ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime | ComponentKind::AsiHost
            );
            let fp = if fp_kind && !managed_excluded && !qualified {
                fingerprint(&path, component, options, &mut budget, &root_label)
            } else {
                None
            };
            pending.push(PendingRow {
                row,
                component: component.clone(),
                root_path: path.clone(),
                fingerprint: fp,
                is_managed_excluded: managed_excluded,
            });
            per_root += 1;
        }
    }

    // Exclude exact duplicate bundles proven by identical relative file set,
    // sizes and SHA-256 bytes.  Same display name alone never collapses rows.
    let mut by_fingerprint: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (index, item) in pending.iter().enumerate() {
        if item.is_managed_excluded {
            continue;
        }
        if let Some(fp) = &item.fingerprint {
            // Include component kind/source basename so unrelated tiny config
            // files with identical bytes are not treated as a duplicate bundle
            // across kinds unless their component identity matches.
            let base_name = Path::new(item.component.source.trim_end_matches('/'))
                .file_name()
                .map(|n| n.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            let fingerprint = format!("{}:{}:{}", item.component.kind.as_str(), base_name, fp);
            by_fingerprint.entry(fingerprint).or_default().push(index);
        }
    }
    let mut duplicate_excluded = BTreeSet::new();
    for (_, indexes) in &by_fingerprint {
        if indexes.len() < 2 {
            continue;
        }
        // Collapse only bundles (runtime/script roots) with identical relative
        // file sets; never collapse plain configs/native peers.
        let kind = pending[indexes[0]].component.kind;
        let bundle_kind = matches!(
            kind,
            ComponentKind::ScriptRuntimeRoot | ComponentKind::BundledRuntime | ComponentKind::AsiHost
        );
        if !bundle_kind {
            continue;
        }
        for &dup in &indexes[1..] {
            duplicate_excluded.insert(dup);
            managed.duplicate_bundles_excluded += 1;
            let first = &pending[indexes[0]].row;
            let dup_row = &pending[dup].row;
            notices.push(format!(
                "proven duplicate bundle: {} has an identical file set to {}; duplicate copy excluded from rows (no execution proof)",
                dup_row.location, first.location
            ));
        }
    }

    if budget.truncated {
        truncated = true;
        for reason in &budget.reasons {
            if !truncation_reasons.contains(reason) {
                truncation_reasons.push(reason.clone());
            }
        }
    }
    let mut retained: Vec<&PendingRow> = pending
        .iter()
        .enumerate()
        .filter(|(i, item)| !item.is_managed_excluded && !duplicate_excluded.contains(i))
        .map(|(_, item)| item)
        .collect();
    retained.sort_by(|a, b| a.row.key.cmp(&b.row.key));

    if retained.len() > options.max_rows {
        truncated = true;
        truncation_reasons.push(format!(
            "row cap {} reached; {} rows omitted",
            options.max_rows,
            retained.len() - options.max_rows
        ));
        retained.truncate(options.max_rows);
    }

    // Join proven replacement-target conflicts across roots: only exact target
    // path equality is evidence.  Priority/winner remain unknown.
    let mut by_target: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (index, item) in retained.iter().enumerate() {
        for target in &item.row.targets {
            by_target
                .entry(target.to_ascii_lowercase())
                .or_default()
                .push(index);
        }
    }
    let mut conflicts_for: BTreeMap<usize, Vec<ConflictRecord>> = BTreeMap::new();
    for (target_key, indexes) in &by_target {
        let unique: BTreeSet<usize> = indexes.iter().copied().collect();
        if unique.len() < 2 {
            continue;
        }
        let peers: Vec<String> = unique
            .iter()
            .map(|&i| retained[i].row.key.clone())
            .collect();
        // Display the first original casing seen for this target.
        let target = retained[*unique.iter().next().unwrap()]
            .row
            .targets
            .iter()
            .find(|t| t.to_ascii_lowercase() == *target_key)
            .cloned()
            .unwrap_or_else(|| target_key.clone());
        for index in unique {
            conflicts_for.entry(index).or_default().push(ConflictRecord {
                target: target.clone(),
                peers: peers.clone(),
                detail: "same exact replacement target; package contents/priority/winner unverified"
                    .to_owned(),
            });
        }
    }

    let mut rows = Vec::new();
    for (index, item) in retained.into_iter().enumerate() {
        let mut row = item.row.clone();
        if let Some(conflicts) = conflicts_for.remove(&index) {
            row.conflicts = conflicts;
            row.decision = "collision".to_owned();
            row.next_action = next_action(
                &item.component,
                "collision",
                &row.conflicts,
                &row.configuration,
            );
        }
        if row.conflicts.is_empty() {
            let proxy_like = matches!(row.kind.as_str(), "proxy_bundle" | "asi_host");
            if proxy_like {
                if let Some(target) = row
                    .targets
                    .iter()
                    .find(|t| t.to_ascii_lowercase().ends_with("/binaries/win64/version.dll"))
                    .cloned()
                {
                    row.conflicts.push(ConflictRecord {
                        target,
                        peers: vec![
                            row.key.clone(),
                            "managed:pandemonium-proxy".to_owned(),
                        ],
                        detail: "unverified proxy conflict: PandemoniumLoader proxy and/or external proxy/ASI host may own Win64/version.dll startup; binary identity/portability unverified, no auto-resolution".to_owned(),
                    });
                    row.decision = "collision".to_owned();
                    row.next_action = "Unverified Win64/version.dll proxy conflict; inspect before launch, keep one startup owner; no automatic rename, backup, migration or launch in H46.".to_owned();
                    row.startup_owner = "Unverified proxy conflict at Win64/version.dll (PandemoniumLoader proxy and/or external proxy/ASI host)".to_owned();
                }
            }
        }
        // Unproven PNDM_/PGST_ prefix stays visible with uncertainty.
        if matches!(row.root_kind, RootKind::Paks | RootKind::PaksTildeMods)
            && row.kind == "pak_group"
            && row.files_have_unproven_prefix(&item.component, &item.root_path)
        {
            let note = "PNDM_/PGST_ prefix without a matching .pndmsig sidecar; managed-staging ownership is unverified, kept visible".to_owned();
            if !row.uncertainty.iter().any(|u| u == &note) {
                row.uncertainty.push(note);
            }
        }
        rows.push(row);
    }

    let mut by_kind = BTreeMap::new();
    let mut by_decision = BTreeMap::new();
    let mut by_configuration = BTreeMap::new();
    let mut by_runtime = BTreeMap::new();
    for row in &rows {
        *by_kind.entry(row.kind.clone()).or_insert(0) += 1;
        *by_decision.entry(row.decision.clone()).or_insert(0) += 1;
        *by_configuration.entry(row.configuration.clone()).or_insert(0) += 1;
        *by_runtime.entry(row.runtime.clone()).or_insert(0) += 1;
    }
    let proxy_conflicts: Vec<ExternalRow> = rows
        .iter()
        .filter(|row| {
            row.conflicts
                .iter()
                .any(|c| c.target.to_ascii_lowercase().ends_with("/binaries/win64/version.dll"))
                || (matches!(row.kind.as_str(), "proxy_bundle" | "asi_host")
                    && row
                        .targets
                        .iter()
                        .any(|t| t.to_ascii_lowercase().ends_with("/binaries/win64/version.dll")))
        })
        .cloned()
        .collect();
    let external_counts = ExternalCounts {
        rows: rows.len(),
        by_kind,
        by_decision,
        by_configuration,
        by_runtime,
        proxy_conflicts: proxy_conflicts.len(),
    };

    // Report the managed native count even when the registry rows are not part
    // of the external view, without claiming loaded state.
    if managed.native_mods > 0 {
        notices.push(format!(
            "{} managed native mod(s) are Registry-owned and excluded from external rows; external entries stay read-only",
            managed.native_mods
        ));
    }
    if managed.managed_staged_excluded > 0 {
        notices.push(format!(
            "{} managed staged pak group(s) with matching .pndmsig sidecars excluded",
            managed.managed_staged_excluded
        ));
    }
    if !script_runtime_present {
        notices.push(
            "no external script runtime DLL/directory found beside Win64; script runtime rows report runtime=missing (never loaded)"
                .to_owned(),
        );
    }
    notices.sort();
    notices.dedup();
    diagnostics.sort();
    diagnostics.dedup();

    Ok(InstalledView {
        schema: REPORT_SCHEMA,
        kind: REPORT_KIND.to_owned(),
        game_root: norm_display(game_root),
        roots: root_records,
        rows,
        proxy_conflicts,
        native_mods,
        notices,
        diagnostics,
        truncated,
        truncation_reasons,
        managed,
        external_counts,
    })
}

impl ExternalRow {
    fn files_have_unproven_prefix(&self, component: &Component, root_path: &Path) -> bool {
        if component.files.is_empty() {
            return false;
        }
        let mut any_prefix = false;
        for file in &component.files {
            let lower = file.to_ascii_lowercase();
            let base = lower.rsplit('/').next().unwrap_or(&lower);
            let stem = base.rsplit_once('.').map(|(s, _)| s).unwrap_or(base);
            if !(stem.starts_with("pndm_") || stem.starts_with("pgst_")) {
                return false;
            }
            any_prefix = true;
            let path = root_path.join(file);
            if let Some(dir) = path.parent() {
                if let Some(name) = path.file_name().map(|n| n.to_string_lossy().to_string()) {
                    if dir.join(format!("{name}.pndmsig")).is_file() {
                        // Any matching sidecar is proven managed and would have
                        // been excluded; reaching here means an incomplete
                        // sidecar set, so do not try to guess.
                        return false;
                    }
                }
            }
        }
        any_prefix
    }

}

/// Deterministic human-readable installed preview; no writes or execution.
pub fn preview_installed(view: &InstalledView) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "Pandemonium installed mods preview (schema {}, read-only)\nGame: {}\nRoots: {}\n",
        view.schema,
        view.game_root,
        view.roots.len()
    ));
    for root in &view.roots {
        out.push_str(&format!(
            "Root: id={} kind={} explicit={} location={} scope={}\n",
            root.id,
            root.kind.as_str(),
            root.explicit,
            root.location,
            root.scope
        ));
    }
    out.push_str(&format!(
        "Managed: native={} staged_excluded={} duplicates_excluded={} loader_backups_excluded={} stock_excluded={} templates_excluded={}\n",
        view.managed.native_mods,
        view.managed.managed_staged_excluded,
        view.managed.duplicate_bundles_excluded,
        view.managed.loader_backups_excluded,
        view.managed.stock_excluded,
        view.managed.templates_excluded
    ));
    out.push_str(&format!(
        "Rows: {} (proxy conflicts: {}; truncated: {})\n",
        view.rows.len(),
        view.external_counts.proxy_conflicts,
        if view.truncated { "yes" } else { "no" }
    ));
    out.push_str(&format!(
        "Native mods: {}\n",
        if view.native_mods.is_empty() { "(none)".to_owned() } else { view.native_mods.join(", ") }
    ));
    for notice in &view.notices {
        out.push_str(&format!("Notice: {notice}\n"));
    }
    for diagnostic in &view.diagnostics {
        out.push_str(&format!("Diagnostic: {diagnostic}\n"));
    }
    for reason in &view.truncation_reasons {
        out.push_str(&format!("Truncated: {reason}\n"));
    }
    if !view.proxy_conflicts.is_empty() {
        out.push_str("Proxy conflicts (before launch, read-only; no auto-resolution):\n");
        for row in &view.proxy_conflicts {
            out.push_str(&format!(
                "  Proxy conflict: key={} kind={} location={} startup_owner={} next_action={}\n",
                row.key, row.kind, row.location, row.startup_owner, row.next_action
            ));
            for conflict in &row.conflicts {
                out.push_str(&format!(
                    "    Target: {} peers={} ({})\n",
                    conflict.target,
                    conflict.peers.join(","),
                    conflict.detail
                ));
            }
        }
    }
    for row in &view.rows {
        out.push_str(&format!(
            "\nRow: {}\n  Name: {}\n  Kind: {}\n  Decision: {}\n  H45 decision: {}\n  H45 id: {}\n  Source root: {} ({})\n  Source: {}\n  Location: {}\n  Owner: {}\n  Startup owner: {}\n  Presence: {}\n  Configuration: {} ({})\n  Runtime: {} ({})\n  Priority: {} ({})\n  Winner: {}\n  Next action: {}\n  Unavailable: {}\n  Restart: {}\n  Free bytes ignored: {}\n",
            row.key,
            row.name,
            row.kind,
            row.decision,
            row.h45_decision,
            row.h45_id.as_deref().unwrap_or("(none)"),
            row.root_kind.as_str(),
            row.root_id,
            row.source,
            row.location,
            row.owner,
            row.startup_owner,
            row.presence,
            row.configuration,
            row.configuration_detail,
            row.runtime,
            row.runtime_detail,
            row.priority,
            row.priority_note,
            row.winner,
            row.next_action,
            row.unavailable_reason,
            row.restart,
            row.free_bytes_ignored
        ));
        for dependency in &row.dependencies {
            out.push_str(&format!("  Dependency: {dependency}\n"));
        }
        for after in &row.load_after {
            out.push_str(&format!("  Load after: {after}\n"));
        }
        for target in &row.targets {
            out.push_str(&format!("  Target: {target}\n"));
        }
        for target in &row.original_targets {
            out.push_str(&format!("  Original target: {target}\n"));
        }
        for item in &row.evidence {
            out.push_str(&format!("  Evidence: {item}\n"));
        }
        for notice in &row.notices {
            out.push_str(&format!("  Notice: {notice}\n"));
        }
        for conflict in &row.conflicts {
            out.push_str(&format!(
                "  Conflict: target={} peers={} ({})\n",
                conflict.target,
                conflict.peers.join(","),
                conflict.detail
            ));
        }
        for uncertainty in &row.uncertainty {
            out.push_str(&format!("  Uncertainty: {uncertainty}\n"));
        }
        for requirement in &row.requirements {
            out.push_str(&format!("  Requires: {requirement}\n"));
        }
        if row.qualified_managed_plugin {
            out.push_str("  Managed plugin: qualified managed plugin; owned by parent native mod\n");
        }
        for action in &row.allowed_actions {
            out.push_str(&format!(
                "  Action: {} available={} startup_owner={} reason={}\n",
                action.id, action.available, action.startup_owner, action.reason
            ));
        }
    }
    out
}

pub fn to_json_pretty(view: &InstalledView) -> Result<String> {
    let mut text = serde_json::to_string_pretty(view)
        .context(|| "Could not serialise the installed view".to_owned())?;
    text.push('\n');
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(label: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "pndm-installed-{label}-{}-{stamp}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn write(root: &Path, rel: &str, bytes: &[u8]) {
        let path = root.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, bytes).unwrap();
    }

    fn game_root(label: &str) -> PathBuf {
        let root = temp_dir(label);
        fs::create_dir_all(root.join(PROJECT).join("Binaries").join("Win64")).unwrap();
        fs::create_dir_all(root.join(PROJECT).join("Content").join("Paks")).unwrap();
        fs::create_dir_all(root.join("Mods")).unwrap();
        root
    }

    fn valid_manifest(id: &str) -> Vec<u8> {
        format!(
            r#"{{"format":1,"id":"{id}","name":"{id}","version":"1.0.0","api":"^1.4"}}"#
        )
        .into_bytes()
    }

    fn view(root: &Path) -> InstalledView {
        inspect_installed(root, &InstalledOptions::default()).unwrap()
    }

    fn row<'a>(view: &'a InstalledView, needle: &str) -> &'a ExternalRow {
        view.rows
            .iter()
            .find(|r| r.location.contains(needle) || r.name.contains(needle))
            .unwrap_or_else(|| panic!("missing row {needle}; rows={:?}", view.rows.iter().map(|r| &r.location).collect::<Vec<_>>()))
    }

    #[test]
    fn v1_same_name_native_and_external_stay_distinct() {
        let root = game_root("v1");
        write(&root, "Mods/SameName/mod.json", &valid_manifest("SameName"));
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/SameName/Scripts/main.lua", b"print('inert')\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/SameName/enabled.txt", b"");
        let v = view(&root);
        assert_eq!(v.managed.native_mods, 1);
        let ext = row(&v, "SameName");
        assert_eq!(ext.name, "SameName");
        assert!(ext.key.starts_with("external:"));
        assert_ne!(ext.key, "SameName");
        assert_eq!(ext.configuration, "enabled");
        assert_eq!(ext.runtime, "missing");
        assert_eq!(ext.startup_owner, "Unresolved: script runtime missing on disk");
        let toggle = ext.allowed_actions.iter().find(|a| a.id == "toggle").unwrap();
        assert!(!toggle.available);
        assert!(v.rows.iter().all(|r| r.kind != "native_mod"));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v2_roots_scope_stock_excluded_and_explicit_root_read_only() {
        let root = game_root("v2");
        let stock = b"stock-inert";
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/PUKEY_GODDESS_SHOT_TRICK-Windows.pak", stock);
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/PUKEY_GODDESS_SHOT_TRICK-Windows.utoc", stock);
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/PUKEY_GODDESS_SHOT_TRICK-Windows.ucas", stock);
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_P.pak", b"x");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_P.utoc", b"x");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_P.ucas", b"x");
        let extra = temp_dir("v2-extra");
        write(&extra, "LocalPack_P.pak", b"1");
        write(&extra, "LocalPack_P.utoc", b"1");
        write(&extra, "LocalPack_P.ucas", b"1");
        let opts = InstalledOptions {
            explicit_roots: vec![extra.clone()],
            ..Default::default()
        };
        let v = inspect_installed(&root, &opts).unwrap();
        assert!(v.managed.stock_excluded >= 1);
        assert!(v.rows.iter().any(|r| r.name.contains("UserPack_P")));
        assert!(v.rows.iter().any(|r| r.root_kind == RootKind::Explicit && r.location.contains("LocalPack_P") || r.name.contains("LocalPack_P")));
        assert!(v.rows.iter().all(|r| r.kind != "stock_content"));
        let explicit = v.rows.iter().filter(|r| r.root_kind == RootKind::Explicit).next().unwrap();
        assert!(explicit.allowed_actions.iter().find(|a| a.id == "toggle").unwrap().available == false);
        // canonical alias deduplicated with provenance
        let alias_opts = InstalledOptions {
            explicit_roots: vec![root.join("Mods")],
            ..Default::default()
        };
        let av = inspect_installed(&root, &alias_opts).unwrap();
        assert_eq!(av.roots.iter().filter(|r| r.location.ends_with("/Mods")).count(), 1);
        assert!(av.notices.iter().any(|n| n.contains("aliases")));
        fs::remove_dir_all(root).ok();
        fs::remove_dir_all(extra).ok();
    }

    #[test]
    fn v3_cooked_names_patch_suffix_preserved_and_partial_incomplete() {
        let root = game_root("v3");
        for stem in ["zPack_999_P", "aPack_999_P"] {
            for ext in ["pak", "utoc", "ucas"] {
                write(
                    &root,
                    &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Dir/{stem}.{ext}"),
                    b"inert",
                );
            }
        }
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Part_P.pak", b"inert");
        let v = view(&root);
        let z = row(&v, "zPack_999_P");
        assert!(z.location.ends_with("~mods/Dir/zPack_999_P.pak"));
        assert_eq!(z.name, "zPack_999_P");
        assert!(!z.name.contains("PNDM_"));
        assert_eq!(z.priority, "unknown");
        assert_eq!(z.winner, "unknown");
        assert_eq!(z.runtime, "unconfirmed");
        let part = row(&v, "Part_P");
        assert_eq!(part.runtime, "missing");
        assert_eq!(part.decision, "unsupported");
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v4_duplicate_names_are_not_conflicts_but_same_target_is() {
        let root = game_root("v4");
        // Duplicate name different directories/targets: no conflict.
        for dir in ["A", "B"] {
            for ext in ["pak", "utoc", "ucas"] {
                write(
                    &root,
                    &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/{dir}/Pack.{ext}"),
                    b"inert",
                );
            }
        }
        let v = view(&root);
        let packs: Vec<&ExternalRow> = v
            .rows
            .iter()
            .filter(|r| r.name == "Pack")
            .collect();
        assert_eq!(packs.len(), 2);
        assert!(packs.iter().all(|r| r.conflicts.is_empty()));
        assert!(packs.iter().all(|r| r.decision != "collision"));

        // Same exact target via two roots (~mods and explicit root? Use Mods root
        // local wrapper targeting same? Simpler: direct Paks stock file included
        // with include_stock plus ~mods? Different targets. Use explicit root
        // whose layout explicitly encodes Paks/~mods target in H45 original target,
        // plus ~mods installed file at same target.)
        let dup = game_root("v4-dup");
        for ext in ["pak", "utoc", "ucas"] {
            write(&dup, &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Pack.{ext}"), b"inert");
        }
        let explicit = temp_dir("v4-explicit");
        write(
            &explicit,
            &format!("Other/Content/Paks/~mods/Pack.pak"),
            b"inert",
        );
        let opts = InstalledOptions {
            explicit_roots: vec![explicit.clone()],
            ..Default::default()
        };
        // Explicit root's pak group source and April target from H45 original target
        // includes the project prefix; our external target join detects overlap.
        let dv = inspect_installed(&dup, &opts).unwrap();
        let conflicted: Vec<&ExternalRow> =
            dv.rows.iter().filter(|r| !r.conflicts.is_empty()).collect();
        assert!(!conflicted.is_empty(), "expected same-target conflict rows={:?}", dv.rows.iter().map(|r| (&r.location, &r.targets)).collect::<Vec<_>>());
        assert!(conflicted.iter().all(|r| r.decision == "collision"));
        assert!(conflicted.iter().all(|r| r.next_action.contains("unverified")));
        fs::remove_dir_all(root).ok();
        fs::remove_dir_all(dup).ok();
        fs::remove_dir_all(explicit).ok();
    }

    #[test]
    fn v6_markers_and_missing_runtime_never_loaded() {
        let root = game_root("v6");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Bare/Scripts/main.lua", b"-- inert\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Enabled/Scripts/main.lua", b"-- inert\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Enabled/enabled.txt", b"");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Disabled/Scripts/main.lua", b"-- inert\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt", b"Disabled : 0\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Conflict/Scripts/main.lua", b"-- inert\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Conflict/enabled.txt", b"");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt", b"Disabled : 0\nConflict : 0\n");
        let v = view(&root);
        assert_eq!(row(&v, "Bare").configuration, "unknown");
        assert_eq!(row(&v, "Enabled").configuration, "enabled");
        assert_eq!(row(&v, "Disabled").configuration, "disabled");
        assert_eq!(row(&v, "Conflict").configuration, "conflicting");
        assert!(v.rows.iter().all(|r| r.runtime == "missing"));
        assert!(v.rows.iter().all(|r| r.runtime != "loaded"));
        // version-specific override becomes unconfirmed, not guessed
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods-1.2.txt", b"Enabled : 0\n");
        let v2 = view(&root);
        assert_eq!(row(&v2, "Enabled").configuration, "override_unconfirmed");
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v7_runtime_proxy_classes_and_managed_plugin_distinguished() {
        let root = game_root("v7");
        write(&root, &format!("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/{RT_DLL}"), b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll", b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/AsiLoader.ini", b"[loader]\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/example.asi", b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script/Scripts/main.lua", b"-- inert\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script/enabled.txt", b"");
        // Qualified managed plugin wrapped in a valid manifest folder.
        write(&root, "Mods/Managed/mod.json", &valid_manifest("Managed"));
        write(&root, "Mods/Managed/Binaries/Win64/dwmapi.dll", b"MZ");
        let v = view(&root);
        let script = row(&v, "Script");
        assert_eq!(script.runtime, "unconfirmed");
        assert!(script.startup_owner.contains("script runtime"));
        assert!(v.rows.iter().any(|r| r.kind == "asi_host" || r.kind == "proxy_bundle"));
        assert!(v.rows.iter().any(|r| r.kind == "asi_plugin"));
        let managed = v.rows.iter().find(|r| r.qualified_managed_plugin).unwrap();
        assert!(managed.startup_owner.contains("PandemoniumLoader"));
        assert!(v.proxy_conflicts.iter().any(|r| r.kind == "proxy_bundle" || r.kind == "asi_host"));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v8_exclusions_and_unproven_prefix_and_user_named_backup() {
        let root = game_root("v8");
        // Managed staged copies with matching sidecar.
        for ext in ["pak", "utoc", "ucas"] {
            write(
                &root,
                &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/PNDM_A_P.{ext}"),
                b"staged",
            );
            write(
                &root,
                &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/PNDM_A_P.{ext}.pndmsig"),
                b"v2:1:0",
            );
        }
        // Unproven PNDM_ prefix without sidecar stays visible with uncertainty.
        for ext in ["pak", "utoc", "ucas"] {
            write(
                &root,
                &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/PNDM_Unknown_P.{ext}"),
                b"user",
            );
        }
        // User mod named backup is visible; loader backup dir is excluded when explicit root scans loader.
        write(&root, "Mods/backup/mod.json", &valid_manifest("backup"));
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/legacy-backup-1/foo.txt", b"old");
        write(&root, "Mods/Staged/paks/Local_P.pak", b"local");
        write(&root, "Mods/Staged/paks/Local_P.utoc", b"local");
        write(&root, "Mods/Staged/paks/Local_P.ucas", b"local");
        write(&root, "Mods/examples/Sample/Scripts/main.lua", b"-- inert\n");
        let loader = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader");
        let opts = InstalledOptions {
            explicit_roots: vec![loader.clone()],
            ..Default::default()
        };
        let v = inspect_installed(&root, &opts).unwrap();
        assert_eq!(v.managed.managed_staged_excluded, 1);
        let unproven = row(&v, "PNDM_Unknown_P");
        assert!(unproven.uncertainty.iter().any(|u| u.contains("without a matching .pndmsig")));
        // Named backup user mod is managed native (in native_mods), not a loader backup;
        // the loader legacy backup is excluded through the explicit loader root.
        assert!(v.native_mods.iter().any(|id| id.contains("backup")));
        assert_eq!(v.managed.loader_backups_excluded, 1);
        assert!(!v.rows.iter().any(|r| r.location.contains("legacy-backup-1")));
        assert!(v.managed.templates_excluded >= 1);
        assert!(!v.rows.iter().any(|r| r.location.contains("Mods/examples/Sample")));
        let local = row(&v, "Staged/paks/Local_P");
        assert!(!local.qualified_managed_plugin);
        assert_eq!(local.decision, "possible_local_pak_wrapper");
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v9_proven_duplicate_bundle_collapses_distinct_same_name_stays() {
        let root = game_root("v9");
        for rel in ["Mods/Dup", "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup"] {
            write(&root, &format!("{rel}/Scripts/main.lua"), b"print('same')\n");
            write(&root, &format!("{rel}/enabled.txt"), b"");
        }
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Other/Dup/Scripts/main.lua", b"print('other')\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Other/Dup/enabled.txt", b"");
        let v = view(&root);
        assert!(v.managed.duplicate_bundles_excluded >= 1);
        assert!(v.notices.iter().any(|n| n.contains("proven duplicate bundle")));
        // Distinct same-name bundle remains (Script runtime component + nested).
        assert!(v.rows.iter().any(|r| r.location.contains("Other/Dup")));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v11_preview_and_json_are_read_only_deterministic_and_bounded() {
        let root = game_root("v11");
        write(&root, "Mods/Script/Scripts/main.lua", b"print('canary')\n");
        write(&root, "Mods/Script/enabled.txt", b"");
        let before = snapshot(&root);
        let v1 = view(&root);
        let v2 = view(&root);
        assert_eq!(v1, v2);
        assert_eq!(snapshot(&root), before);
        let preview = preview_installed(&v1);
        let json = to_json_pretty(&v1).unwrap();
        assert!(preview.contains("Priority: unknown"));
        assert!(preview.contains("Winner: unknown"));
        assert!(preview.contains("configured enabled") || preview.contains("enabled"));
        assert!(json.contains(REPORT_KIND));
        // A zero row cap truncates explicitly and never hides the reason.
        let opts = InstalledOptions {
            max_rows: 0,
            ..Default::default()
        };
        let capped = inspect_installed(&root, &opts).unwrap();
        assert!(capped.rows.is_empty());
        assert!(capped.truncated);
        assert!(!capped.truncation_reasons.is_empty());
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v12_proxy_conflict_preview_and_legacy_distinct_without_writes() {
        let root = game_root("v12");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll", b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/AsiLoader.ini", b"[loader]\n");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/plugin.asi", b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/dwmapi.dll", b"MZ");
        let before = snapshot(&root);
        let v = view(&root);
        assert!(!v.proxy_conflicts.is_empty());
        let preview = preview_installed(&v);
        assert!(preview.contains("Proxy conflicts (before launch"));
        assert!(preview.contains("startup_owner="));
        assert!(preview.contains("next_action="));
        // Legacy detection is separate and advisory; a legacy proxy layout alone
        // is not mislabelled as proven external ownership/migration here.
        let legacy = crate::legacy::detect(&root);
        assert!(legacy.is_none() || v.proxy_conflicts.iter().all(|r| r.decision != "migrated"));
        assert_eq!(snapshot(&root), before);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn v13_invalid_manifests_stay_invalid_manifest_manual_never_native() {
        let root = game_root("v13");
        let invalid_cases = [
            (
                "DupDeps",
                r#"{"format":1,"id":"DupDeps","name":"DupDeps","version":"1.0.0","api":"^1.4","dependencies":["A","A"]}"#,
            ),
            (
                "SelfAfter",
                r#"{"format":1,"id":"SelfAfter","name":"SelfAfter","version":"1.0.0","api":"^1.4","loadAfter":["SelfAfter"]}"#,
            ),
            (
                "ApiConflict",
                r#"{"format":1,"id":"ApiConflict","name":"ApiConflict","version":"1.0.0","api":"^1.5","apiVersion":"^1.4"}"#,
            ),
            (
                "BadStage",
                r#"{"format":1,"id":"BadStage","name":"BadStage","version":"1.0.0","api":"^1.4","loadStage":"late"}"#,
            ),
        ];
        for (id, json) in invalid_cases {
            write(&root, &format!("Mods/{id}/mod.json"), json.as_bytes());
            write(&root, &format!("Mods/{id}/main.lua"), b"-- inert\n");
        }
        // Valid control, including apiVersion-only alias, must stay managed native.
        write(
            &root,
            "Mods/Valid/mod.json",
            br#"{"format":1,"id":"Valid","name":"Valid","version":"1.0.0","apiVersion":"^1.4","dependencies":["Dep_A"],"loadAfter":["Opt_A"]}"#,
        );
        write(&root, "Mods/Valid/main.lua", b"-- inert\n");
        let v = view(&root);
        for (id, _) in invalid_cases {
            let row = row(&v, id);
            assert_eq!(row.kind, "invalid_manifest", "{id}");
            assert_eq!(row.decision, "manual", "{id}");
            assert!(row.next_action.contains("invalid_manifest") || row.next_action.contains("invalid manifest"), "{id}: {}", row.next_action);
        }
        assert_eq!(v.managed.native_mods, 1);
        assert!(v.rows.iter().all(|r| r.kind != "native_mod"));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn budget_caps_marker_reads_and_entries_with_explicit_truncation() {
        let root = game_root("budget-marker");
        write(
            &root,
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script/Scripts/main.lua",
            b"-- inert\n",
        );
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script/enabled.txt", b"");
        write(
            &root,
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt",
            b"Script : 1\nOther : 0\n",
        );
        // Marker text exceeds a 4-byte cap: read skipped, conservative config, truncation marked.
        let opts = InstalledOptions {
            max_marker_bytes: 4,
            ..Default::default()
        };
        let v = inspect_installed(&root, &opts).unwrap();
        let script = row(&v, "Script");
        assert_eq!(script.configuration, "override_unconfirmed");
        assert!(script.configuration_detail.contains("budget"));
        assert!(v.truncated);
        assert!(v.truncation_reasons.iter().any(|r| r.contains("marker file") && r.contains("exceeds")));

        // Auxiliary root entry cap 1 with several root entries: incomplete listing is marked.
        let opts2 = InstalledOptions {
            max_aux_entries_per_root: 1,
            ..Default::default()
        };
        let v2 = inspect_installed(&root, &opts2).unwrap();
        assert!(v2.truncated);
        assert!(v2.truncation_reasons.iter().any(|r| r.contains("auxiliary entry cap")));
        assert_eq!(row(&v2, "Script").configuration, "override_unconfirmed");

        // Global auxiliary read budget exhausted across marker/fingerprint work.
        let opts3 = InstalledOptions {
            max_total_read_bytes: 8,
            ..Default::default()
        };
        let v3 = inspect_installed(&root, &opts3).unwrap();
        assert!(v3.truncated);
        assert!(v3.truncation_reasons.iter().any(|r| r.contains("auxiliary read budget")));
        assert_eq!(row(&v3, "Script").configuration, "override_unconfirmed");
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn budget_caps_duplicate_fingerprints_without_false_exclusion() {
        let root = game_root("budget-dup");
        for rel in ["Mods/Dup", "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Dup"] {
            write(&root, &format!("{rel}/Scripts/main.lua"), b"print('same')\n");
            write(&root, &format!("{rel}/enabled.txt"), b"");
        }
        // Enough budget: proven duplicate collapses.
        let full = view(&root);
        assert_eq!(full.managed.duplicate_bundles_excluded, 1);
        assert!(!full.truncated);

        // Tiny total read budget: fingerprint reads refused, duplicates stay visible.
        let opts = InstalledOptions {
            max_total_read_bytes: 8,
            ..Default::default()
        };
        let small = inspect_installed(&root, &opts).unwrap();
        assert_eq!(small.managed.duplicate_bundles_excluded, 0);
        assert!(small.truncated);
        assert!(small.truncation_reasons.iter().any(|r| r.contains("auxiliary read budget")));
        let dup_rows = small
            .rows
            .iter()
            .filter(|r| r.location.contains("/Mods/Dup/"))
            .count();
        assert!(dup_rows >= 2, "both bundles must stay visible when proof is budget-limited");

        // Tiny per-component cap: no false exact-equality claim.
        let opts2 = InstalledOptions {
            max_fingerprint_component_bytes: 2,
            ..Default::default()
        };
        let capped = inspect_installed(&root, &opts2).unwrap();
        assert_eq!(capped.managed.duplicate_bundles_excluded, 0);
        assert!(capped.truncated);
        assert!(capped
            .truncation_reasons
            .iter()
            .any(|r| r.contains("duplicate-bundle proof skipped") && r.contains("per-component cap")));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn three_way_same_target_conflict_reports_all_peers_unverified() {
        let root = game_root("conflict3");
        for ext in ["pak", "utoc", "ucas"] {
            write(
                &root,
                &format!("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/Pack.{ext}"),
                b"installed",
            );
        }
        let extra1 = temp_dir("conflict3-extra1");
        let extra2 = temp_dir("conflict3-extra2");
        for extra in [&extra1, &extra2] {
            for ext in ["pak", "utoc", "ucas"] {
                write(
                    extra,
                    &format!("Other/Content/Paks/~mods/Pack.{ext}"),
                    b"incoming",
                );
            }
        }
        let opts = InstalledOptions {
            explicit_roots: vec![extra1.clone(), extra2.clone()],
            ..Default::default()
        };
        let v = inspect_installed(&root, &opts).unwrap();
        let conflicted: Vec<&ExternalRow> = v
            .rows
            .iter()
            .filter(|r| r.conflicts.iter().any(|c| c.target.ends_with("/~mods/Pack.pak")))
            .collect();
        assert_eq!(conflicted.len(), 3);
        for row in &conflicted {
            assert_eq!(row.decision, "collision");
            let record = row
                .conflicts
                .iter()
                .find(|c| c.target.ends_with("/~mods/Pack.pak"))
                .unwrap();
            assert_eq!(record.peers.len(), 3);
            assert!(record.detail.contains("unverified"));
        }
        fs::remove_dir_all(root).ok();
        fs::remove_dir_all(extra1).ok();
        fs::remove_dir_all(extra2).ok();
    }

    #[test]
    fn preview_and_json_share_fields_including_source_evidence_and_targets() {
        let root = game_root("preview-parity");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll", b"MZ");
        write(&root, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/AsiLoader.ini", b"[loader]\n");
        write(&root, "Mods/Managed/mod.json", &valid_manifest("Managed"));
        let v = view(&root);
        let preview = preview_installed(&v);
        let json = to_json_pretty(&v).unwrap();
        assert!(preview.contains("Native mods: Managed"));
        assert!(preview.contains("H45 decision:"));
        assert!(preview.contains("H45 id:"));
        assert!(preview.contains("Source:"));
        assert!(preview.contains("Original target:"));
        assert!(preview.contains("Evidence:"));
        assert!(preview.contains("Notice:"));
        assert!(preview.contains("Free bytes ignored:"));
        for field in ["h45_decision", "h45_id", "source", "evidence", "original_targets",
                      "notices", "free_bytes_ignored", "native_mods"] {
            assert!(json.contains(&format!("\"{field}\"")), "JSON field {field}");
        }
        // No writes and deterministic parity.
        assert_eq!(preview_installed(&view(&root)), preview);
        assert!(!root.join("install.json").exists());
        fs::remove_dir_all(root).ok();
    }

    fn snapshot(root: &Path) -> Vec<(String, Vec<u8>)> {
        fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
            let mut entries: Vec<_> = fs::read_dir(dir).unwrap().flatten().collect();
            entries.sort_by_key(|e| e.path());
            for entry in entries {
                let path = entry.path();
                if path.is_dir() {
                    walk(base, &path, out);
                } else {
                    let rel = path
                        .strip_prefix(base)
                        .unwrap()
                        .to_string_lossy()
                        .replace('\\', "/");
                    out.push((rel, fs::read(&path).unwrap()));
                }
            }
        }
        let mut out = Vec::new();
        walk(root, root, &mut out);
        out
    }
}
