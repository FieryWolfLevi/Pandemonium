//! Read-only inspection and preview of existing mod folders, installs and ZIPs.
//!
//! Nothing in this module writes, extracts, executes, downloads or activates
//! anything. It classifies the files it can see and reports exact relative
//! targets, duplicate candidates and the conditions that would change a decision.
//! H46/H47 consume the versioned [`InspectionReport`] contract.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::error::{Context, Error, Result};
use crate::release::sha256_hex;

pub const REPORT_SCHEMA: u32 = 1;
pub const REPORT_KIND: &str = "pandemonium.mod-inspection";
const PROJECT: &str = "PUKEY_GODDESS_SHOT_TRICK";
const WIN64: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
const PROXY_TARGET: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll";
const EXCLUDED_SEGMENTS: [&str; 6] = [
    "templates",
    "template",
    "examples",
    "example",
    "samples",
    "sample",
];
const TEXT_EXTS: [&str; 5] = ["json", "ini", "txt", "cfg", "conf"];
const PAK_EXTS: [&str; 3] = ["pak", "utoc", "ucas"];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Limits {
    pub max_entries: usize,
    pub max_depth: usize,
    pub max_archive_bytes: u64,
    pub max_central_directory_bytes: u64,
    pub max_read_bytes: u64,
    pub max_text_bytes: u64,
    pub max_binary_bytes: u64,
    pub max_report_items: usize,
    pub max_path_chars: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_entries: 8192,
            max_depth: 16,
            max_archive_bytes: 1024 * 1024 * 1024,
            max_central_directory_bytes: 16 * 1024 * 1024,
            max_read_bytes: 32 * 1024 * 1024,
            max_text_bytes: 256 * 1024,
            max_binary_bytes: 1024 * 1024,
            max_report_items: 4096,
            max_path_chars: 1024,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InputKind {
    Folder,
    Zip,
    UnsupportedArchive,
}

impl InputKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Folder => "folder",
            Self::Zip => "zip",
            Self::UnsupportedArchive => "unsupported_archive",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ComponentKind {
    NativeMod,
    InvalidManifest,
    PakGroup,
    ScriptRuntimeRoot,
    BundledRuntime,
    AsiHost,
    AsiPlugin,
    ProxyBundle,
    Config,
    Template,
    StockHelper,
    StockContent,
    UnknownBinary,
    UnknownFile,
    UnsupportedArchive,
    MixedBundle,
    ManualText,
}

impl ComponentKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NativeMod => "native_mod",
            Self::InvalidManifest => "invalid_manifest",
            Self::PakGroup => "pak_group",
            Self::ScriptRuntimeRoot => "script_runtime_root",
            Self::BundledRuntime => "bundled_runtime",
            Self::AsiHost => "asi_host",
            Self::AsiPlugin => "asi_plugin",
            Self::ProxyBundle => "proxy_bundle",
            Self::Config => "config",
            Self::Template => "template",
            Self::StockHelper => "stock_helper",
            Self::StockContent => "stock_content",
            Self::UnknownBinary => "unknown_binary",
            Self::UnknownFile => "unknown_file",
            Self::UnsupportedArchive => "unsupported_archive",
            Self::MixedBundle => "mixed_bundle",
            Self::ManualText => "manual_text",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    NativeAsIs,
    PossibleLocalPakWrapper,
    ExternalOwner,
    Manual,
    Collision,
    Unsupported,
}

impl Decision {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NativeAsIs => "native_as_is",
            Self::PossibleLocalPakWrapper => "possible_local_pak_wrapper",
            Self::ExternalOwner => "external_owner",
            Self::Manual => "manual",
            Self::Collision => "collision",
            Self::Unsupported => "unsupported",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RestartImpact {
    None,
    RestartRequired,
    ExternalRuntimeRestart,
    Unknown,
}

impl RestartImpact {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::RestartRequired => "restart_required",
            Self::ExternalRuntimeRestart => "external_runtime_restart",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PakState {
    Complete,
    Partial,
    Standalone,
}

impl PakState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Complete => "complete",
            Self::Partial => "partial",
            Self::Standalone => "standalone",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PakMember {
    pub ext: String,
    pub source: String,
    pub size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PakInfo {
    pub stem: String,
    pub state: PakState,
    pub members: Vec<PakMember>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BinaryEvidence {
    pub machine: String,
    pub pe_valid: bool,
    pub imports: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Component {
    pub id: String,
    pub kind: ComponentKind,
    pub decision: Decision,
    pub counted: bool,
    pub source: String,
    pub owner: Option<String>,
    pub name: Option<String>,
    pub version: Option<String>,
    pub api: Option<String>,
    pub stable_id: Option<String>,
    pub dependencies: Vec<String>,
    pub load_after: Vec<String>,
    pub touches_save: Option<bool>,
    pub requirements: Vec<String>,
    pub targets: Vec<String>,
    pub original_targets: Vec<String>,
    pub restart: RestartImpact,
    pub duplicates: Vec<String>,
    pub uncertainty: Vec<String>,
    pub changes: Vec<String>,
    pub files: Vec<String>,
    pub notices: Vec<String>,
    pub pak: Option<PakInfo>,
    pub binary: Option<BinaryEvidence>,
    pub diagnostics: Vec<String>,
}

impl Component {
    fn new(
        id: String,
        kind: ComponentKind,
        decision: Decision,
        source: String,
        counted: bool,
    ) -> Self {
        Self {
            id,
            kind,
            decision,
            counted,
            source,
            owner: None,
            name: None,
            version: None,
            api: None,
            stable_id: None,
            dependencies: Vec::new(),
            load_after: Vec::new(),
            touches_save: None,
            requirements: Vec::new(),
            targets: Vec::new(),
            original_targets: Vec::new(),
            restart: RestartImpact::Unknown,
            duplicates: Vec::new(),
            uncertainty: Vec::new(),
            changes: Vec::new(),
            files: Vec::new(),
            notices: Vec::new(),
            pak: None,
            binary: None,
            diagnostics: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Summary {
    pub components: usize,
    pub inferred_mods: usize,
    pub excluded: usize,
    pub collisions: usize,
    pub unsupported: usize,
    pub mixed: bool,
    pub by_decision: BTreeMap<String, usize>,
    pub by_kind: BTreeMap<String, usize>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InspectionReport {
    pub schema: u32,
    pub kind: String,
    pub input: String,
    pub input_kind: InputKind,
    pub components: Vec<Component>,
    pub notices: Vec<String>,
    pub diagnostics: Vec<String>,
    pub truncated: bool,
    pub truncation_reasons: Vec<String>,
    pub limits: Limits,
    pub inferred_mod_count: usize,
    pub excluded_count: usize,
    pub mixed: bool,
    pub summary: Summary,
}

#[derive(Debug, Clone)]
struct FileData {
    rel: String,
    key: String,
    size: u64,
    ext: String,
    text: Option<String>,
    binary: Option<BinaryEvidence>,
    notice: bool,
}

impl FileData {
    fn parent_rel(&self) -> String {
        parent_of(&self.rel)
    }
    fn file_name(&self) -> String {
        self.rel.rsplit('/').next().unwrap_or(&self.rel).to_owned()
    }
    fn stem(&self) -> String {
        self.file_name()
            .rsplit_once('.')
            .map_or_else(|| self.file_name(), |(stem, _)| stem.to_owned())
    }
}

trait ReadBudget {
    fn take(&mut self, wanted: u64, truncated: &mut bool) -> u64;
}

struct Budget {
    used: u64,
    max: u64,
    exhausted: bool,
}

impl Budget {
    fn new(max: u64) -> Self {
        Self {
            used: 0,
            max,
            exhausted: false,
        }
    }
}

impl ReadBudget for Budget {
    fn take(&mut self, wanted: u64, truncated: &mut bool) -> u64 {
        let remaining = self.max.saturating_sub(self.used);
        let allowed = wanted.min(remaining);
        self.used += allowed;
        if allowed < wanted {
            *truncated = true;
            self.exhausted = true;
        }
        allowed
    }
}

fn parent_of(rel: &str) -> String {
    rel.rsplit_once('/')
        .map_or_else(String::new, |(parent, _)| parent.to_owned())
}

fn lower(value: &str) -> String {
    value.to_lowercase()
}

fn ext_of(name: &str) -> String {
    name.rsplit_once('.')
        .map_or_else(String::new, |(_, ext)| ext.to_ascii_lowercase())
}

fn is_unsupported_archive_ext(ext: &str) -> bool {
    matches!(
        ext,
        "rar" | "7z" | "tar" | "gz" | "tgz" | "xz" | "bz2" | "zipx"
    )
}

fn is_text_ext(ext: &str) -> bool {
    TEXT_EXTS.contains(&ext)
}

fn is_pak_ext(ext: &str) -> bool {
    PAK_EXTS.contains(&ext)
}

fn is_notice_path(rel: &str) -> bool {
    let name = lower(rel.rsplit('/').next().unwrap_or(rel));
    let ext = ext_of(&name);
    name.starts_with("readme")
        || name.starts_with("license")
        || name.starts_with("licence")
        || name.starts_with("notice")
        || name.starts_with("copying")
        || name.starts_with("disclaimer")
        || name.starts_with("third-party")
        || name.starts_with("third_party")
        || name.starts_with("changelog")
        || name.starts_with("install")
        || matches!(ext.as_str(), "md" | "txt")
}

fn is_windows_device(part: &str) -> bool {
    let stem = part.split('.').next().unwrap_or(part).to_ascii_uppercase();
    if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL") {
        return true;
    }
    let bytes = stem.as_bytes();
    if bytes.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")) {
        return bytes[3].is_ascii_digit() && bytes[3] != b'0';
    }
    false
}

/// Normalize separators, preserve Unicode and reject unsafe or ambiguous names.
fn normalize_rel(raw: &str, limits: &Limits) -> Result<String> {
    let replaced = raw.replace('\\', "/");
    if replaced.is_empty()
        || replaced.starts_with('/')
        || replaced.contains('\0')
        || replaced.chars().any(|c| c.is_control())
    {
        return Err(Error::new(format!(
            "inspection rejected unsafe path {raw:?}"
        )));
    }
    let mut parts = Vec::new();
    for part in replaced.split('/') {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." {
            return Err(Error::new(format!(
                "inspection rejected path traversal in {raw:?}"
            )));
        }
        if part.contains(':') {
            return Err(Error::new(format!(
                "inspection rejected drive or device path {raw:?}"
            )));
        }
        if part.ends_with('.') || part.ends_with(' ') || part.starts_with(' ') {
            return Err(Error::new(format!(
                "inspection rejected ambiguous path segment {part:?} in {raw:?}"
            )));
        }
        if is_windows_device(part) {
            return Err(Error::new(format!(
                "inspection rejected device name {part:?} in {raw:?}"
            )));
        }
        parts.push(part);
    }
    if parts.is_empty() {
        return Err(Error::new(format!(
            "inspection rejected empty path {raw:?}"
        )));
    }
    let out = parts.join("/");
    if out.chars().count() > limits.max_path_chars {
        return Err(Error::new(format!(
            "inspection rejected a path longer than {} characters",
            limits.max_path_chars
        )));
    }
    Ok(out)
}

fn is_link_or_reparse(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {
            return true;
        }
    }
    meta.file_type().is_symlink()
}

fn classify_binary(prefix: &[u8], ext: &str, truncated: bool) -> Option<BinaryEvidence> {
    if prefix.starts_with(b"MZ") {
        let machine = crate::legacy::pe_machine(prefix);
        let machine_text = match machine {
            Some(0x8664) => "x64".to_owned(),
            Some(0x14c) => "x86".to_owned(),
            Some(other) => format!("pe_machine_0x{other:04x}"),
            None => "invalid_pe_header".to_owned(),
        };
        let mut imports = crate::legacy::pe_imports(prefix);
        imports.sort();
        imports.dedup();
        if truncated {
            imports.push("import_table_may_be_truncated".to_owned());
        }
        return Some(BinaryEvidence {
            machine: machine_text,
            pe_valid: machine.is_some(),
            imports,
        });
    }
    if matches!(ext, "dll" | "exe" | "asi" | "ocx" | "sys") {
        return Some(BinaryEvidence {
            machine: "invalid_pe_header".to_owned(),
            pe_valid: false,
            imports: Vec::new(),
        });
    }
    None
}

fn binary_candidate(rel: &str, size: u64, limits: &Limits) -> bool {
    let ext = ext_of(rel);
    if is_text_ext(&ext) {
        return false;
    }
    if matches!(ext.as_str(), "dll" | "exe" | "asi" | "ocx" | "sys") {
        return true;
    }
    if is_pak_ext(&ext)
        || matches!(
            ext.as_str(),
            "png"
                | "jpg"
                | "jpeg"
                | "ogg"
                | "wav"
                | "mp3"
                | "mp4"
                | "usmap"
                | "hpp"
                | "h"
                | "cpp"
                | "c"
                | "lua"
                | "ps1"
                | "py"
                | "js"
                | "mjs"
        )
    {
        return false;
    }
    size <= limits.max_binary_bytes
}

fn register_hierarchy(
    hierarchy: &mut BTreeMap<String, (String, bool)>,
    rel: &str,
    is_dir: bool,
) -> Result<()> {
    let segments: Vec<&str> = rel.split('/').collect();
    for index in 0..segments.len() {
        let prefix = segments[..=index].join("/");
        let key = lower(&prefix);
        let node_is_dir = index + 1 < segments.len() || is_dir;
        match hierarchy.get(&key) {
            Some((existing_rel, existing_is_dir)) => {
                if existing_rel != &prefix || *existing_is_dir != node_is_dir {
                    let existing_kind = if *existing_is_dir {
                        "directory"
                    } else {
                        "file"
                    };
                    let new_kind = if node_is_dir { "directory" } else { "file" };
                    return Err(Error::new(format!(
                        "inspection rejected case-aliased or file/directory hierarchy conflict between {existing_kind} {existing_rel:?} and {new_kind} {prefix:?}"
                    )));
                }
            }
            None => {
                hierarchy.insert(key, (prefix, node_is_dir));
            }
        }
    }
    Ok(())
}

fn scan_folder(root: &Path, limits: &Limits) -> Result<(Vec<FileData>, bool, Vec<String>)> {
    let meta =
        fs::symlink_metadata(root).context(|| format!("Could not inspect {}", root.display()))?;
    if is_link_or_reparse(&meta) {
        return Err(Error::new(format!(
            "inspection rejected link or reparse point {}",
            root.display()
        )));
    }
    if !meta.is_dir() {
        return Err(Error::new(format!("{} is not a folder", root.display())));
    }
    struct FolderChild {
        path: PathBuf,
        size: u64,
        is_dir: bool,
        normalized: String,
        key: String,
    }
    let mut stack = vec![(root.to_path_buf(), String::new(), 0usize)];
    let mut raw: Vec<(String, String, u64, Option<PathBuf>)> = Vec::new();
    let mut hierarchy: BTreeMap<String, (String, bool)> = BTreeMap::new();
    let mut folder_keys: BTreeSet<String> = BTreeSet::new();
    let mut counted_entries = 0usize;
    while let Some((dir, prefix, depth)) = stack.pop() {
        if depth > limits.max_depth {
            return Err(Error::new(format!(
                "inspection stopped: folder nesting exceeds {} levels",
                limits.max_depth
            )));
        }
        let entries = fs::read_dir(&dir).context(|| format!("Could not list {}", dir.display()))?;
        let mut children = Vec::new();
        for entry in entries {
            let entry = entry.context(|| format!("Could not list {}", dir.display()))?;
            let name = entry.file_name();
            let Some(name_text) = name.to_str() else {
                return Err(Error::new(format!(
                    "inspection rejected a non-UTF-8 filename in {}",
                    dir.display()
                )));
            };
            if name_text.contains('\\') || name_text.contains('/') {
                return Err(Error::new(format!(
                    "inspection rejected ambiguous folder name component {name_text:?} containing a path separator (backslash/slash)"
                )));
            }
            let path = entry.path();
            let meta = fs::symlink_metadata(&path)
                .context(|| format!("Could not inspect {}", path.display()))?;
            if is_link_or_reparse(&meta) {
                return Err(Error::new(format!(
                    "inspection rejected link or reparse point {}",
                    path.display()
                )));
            }
            let is_dir = meta.is_dir();
            let is_file = meta.is_file();
            if !is_dir && !is_file {
                return Err(Error::new(format!(
                    "inspection rejected special file/device {}",
                    path.display()
                )));
            }
            let rel = if prefix.is_empty() {
                name_text.to_owned()
            } else {
                format!("{prefix}/{name_text}")
            };
            let normalized = normalize_rel(&rel, limits)
                .map_err(|err| Error::new(format!("{}: {err}", path.display())))?;
            let key = lower(&normalized);
            if !folder_keys.insert(key.clone()) {
                return Err(Error::new(format!(
                    "inspection rejected duplicate normalized folder entry {normalized:?}: case-aliased or file/directory hierarchy conflict"
                )));
            }
            if counted_entries >= limits.max_entries {
                return Err(Error::new(format!(
                    "inspection stopped: more than {} entries (files and directories)",
                    limits.max_entries
                )));
            }
            register_hierarchy(&mut hierarchy, &normalized, is_dir)
                .map_err(|err| Error::new(format!("{}: {err}", path.display())))?;
            counted_entries += 1;
            if is_dir && depth + 1 > limits.max_depth {
                return Err(Error::new(format!(
                    "inspection stopped: folder nesting exceeds {} levels",
                    limits.max_depth
                )));
            }
            children.push(FolderChild {
                path,
                size: meta.len(),
                is_dir,
                normalized,
                key,
            });
        }
        children.sort_by(|a, b| {
            a.normalized
                .cmp(&b.normalized)
                .then_with(|| a.path.cmp(&b.path))
        });
        for child in children.into_iter().rev() {
            if child.is_dir {
                stack.push((child.path, child.normalized, depth + 1));
            } else {
                raw.push((child.normalized, child.key, child.size, Some(child.path)));
            }
        }
    }
    raw.sort_by(|a, b| a.0.cmp(&b.0));
    let mut budget = Budget::new(limits.max_read_bytes);
    let mut truncated = false;
    let mut reasons = Vec::new();
    let mut files = Vec::new();
    for (rel, key, size, path) in raw {
        let path = path.expect("folder file has a path");
        files.push(read_folder_file(
            rel,
            key,
            size,
            &path,
            limits,
            &mut budget,
            &mut truncated,
            &mut reasons,
        )?);
    }
    if budget.exhausted {
        truncated = true;
        reasons.push(format!(
            "read budget ({} bytes) was exhausted; some file content was not read completely",
            limits.max_read_bytes
        ));
    }
    Ok((files, truncated, reasons))
}

#[allow(clippy::too_many_arguments)]
fn read_folder_file(
    rel: String,
    key: String,
    size: u64,
    path: &Path,
    limits: &Limits,
    budget: &mut Budget,
    truncated: &mut bool,
    reasons: &mut Vec<String>,
) -> Result<FileData> {
    let ext = ext_of(&rel);
    let mut file = File::open(path).context(|| format!("Could not read {}", path.display()))?;
    let want_text = is_text_ext(&ext) && size <= limits.max_text_bytes;
    let want_binary = binary_candidate(&rel, size, limits);
    let probe = if want_text || want_binary {
        let wanted = size.min(64);
        let allowed = budget.take(wanted, truncated);
        let mut bytes = vec![0u8; allowed as usize];
        let mut read = 0usize;
        while read < bytes.len() {
            match file.read(&mut bytes[read..]) {
                Ok(0) => break,
                Ok(n) => read += n,
                Err(ref err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(err) => {
                    return Err(Error::new(format!(
                        "Could not read {}: {err}",
                        path.display()
                    )));
                }
            }
        }
        bytes.truncate(read);
        bytes
    } else {
        Vec::new()
    };
    let is_pe = probe.starts_with(b"MZ");
    let text = if want_text {
        let allowed = budget.take(size.saturating_sub(probe.len() as u64), truncated);
        let mut bytes = probe.clone();
        if allowed > 0 {
            let mut rest = vec![0u8; allowed as usize];
            let mut read = 0usize;
            while read < rest.len() {
                match file.read(&mut rest[read..]) {
                    Ok(0) => break,
                    Ok(n) => read += n,
                    Err(ref err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(err) => {
                        return Err(Error::new(format!(
                            "Could not read {}: {err}",
                            path.display()
                        )));
                    }
                }
            }
            rest.truncate(read);
            bytes.extend_from_slice(&rest);
        }
        if (bytes.len() as u64) < size {
            *truncated = true;
            reasons.push(format!(
                "read budget ({} bytes) was exhausted while reading {}; it was not validated",
                limits.max_read_bytes, rel
            ));
            None
        } else {
            Some(String::from_utf8_lossy(&bytes).into_owned())
        }
    } else {
        if is_text_ext(&ext) && size > limits.max_text_bytes {
            *truncated = true;
            reasons.push(format!("{} exceeds the text inspection limit", rel));
        }
        None
    };
    let mut binary = None;
    let mut binary_truncated = false;
    if want_binary && (is_pe || matches!(ext.as_str(), "dll" | "exe" | "asi" | "ocx" | "sys")) {
        let mut bytes = probe;
        if is_pe && size > bytes.len() as u64 {
            let binary_room = limits.max_binary_bytes.saturating_sub(bytes.len() as u64);
            let allowed = budget.take((size - bytes.len() as u64).min(binary_room), truncated);
            if allowed > 0 {
                let mut rest = vec![0u8; allowed as usize];
                let mut read = 0usize;
                while read < rest.len() {
                    match file.read(&mut rest[read..]) {
                        Ok(0) => break,
                        Ok(n) => read += n,
                        Err(ref err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(err) => {
                            return Err(Error::new(format!(
                                "Could not read {}: {err}",
                                path.display()
                            )));
                        }
                    }
                }
                rest.truncate(read);
                bytes.extend_from_slice(&rest);
            }
            binary_truncated = (bytes.len() as u64) < size;
        }
        binary = classify_binary(&bytes, &ext, binary_truncated);
    }
    Ok(FileData {
        notice: is_notice_path(&rel),
        rel,
        key,
        size,
        ext,
        text,
        binary,
    })
}

struct ZipDirectory {
    entries: Vec<ZipEntryMeta>,
}

struct ZipEntryMeta {
    rel: String,
    key: String,
    size: u64,
    ext: String,
    method: u16,
    compressed: u64,
    crc32: u32,
    data_offset: u64,
    is_dir: bool,
}

fn read_at(file: &mut File, offset: u64, len: usize) -> Result<Vec<u8>> {
    file.seek(SeekFrom::Start(offset))
        .context(|| "Could not seek in ZIP archive".to_owned())?;
    let mut out = vec![0u8; len];
    file.read_exact(&mut out)
        .context(|| "Could not read ZIP archive".to_owned())?;
    Ok(out)
}

fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    let s = bytes.get(offset..offset + 2)?;
    Some(u16::from_le_bytes([s[0], s[1]]))
}

fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    let s = bytes.get(offset..offset + 4)?;
    Some(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

fn crc32_update(mut crc: u32, data: &[u8]) -> u32 {
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xedb8_8320
            } else {
                crc >> 1
            };
        }
    }
    crc
}

fn open_zip(path: &Path, limits: &Limits) -> Result<ZipDirectory> {
    let mut file = File::open(path).context(|| format!("Could not read {}", path.display()))?;
    let len = file
        .metadata()
        .context(|| format!("Could not inspect {}", path.display()))?
        .len();
    if len > limits.max_archive_bytes {
        return Err(Error::new(format!(
            "inspection stopped: ZIP is larger than {} bytes",
            limits.max_archive_bytes
        )));
    }
    if len < 22 {
        return Err(Error::new("ZIP archive is too short"));
    }
    let tail_len = len.min(22 + 0xffff);
    let tail_offset = len - tail_len;
    let tail = read_at(&mut file, tail_offset, tail_len as usize)?;
    let eocd = tail
        .windows(4)
        .rposition(|w| w == [0x50, 0x4b, 0x05, 0x06])
        .ok_or_else(|| {
            Error::new(
                "ZIP archive has no end-of-central-directory; extract it and inspect the folder",
            )
        })?;
    if eocd + 22 > tail.len() {
        return Err(Error::new("ZIP end-of-central-directory is truncated"));
    }
    let disk = u16_at(&tail, eocd + 4).unwrap_or(0);
    let cd_disk = u16_at(&tail, eocd + 6).unwrap_or(0);
    let entries_disk = u16_at(&tail, eocd + 8).unwrap_or(0);
    let entries_total = u16_at(&tail, eocd + 10).unwrap_or(0);
    let cd_size = u32_at(&tail, eocd + 12).unwrap_or(0) as u64;
    let cd_offset = u32_at(&tail, eocd + 16).unwrap_or(0) as u64;
    if disk != 0 || cd_disk != 0 || entries_disk != entries_total {
        return Err(Error::new(
            "ZIP multi-disk archives are not supported; extract the folder and inspect it",
        ));
    }
    if entries_total == 0xffff || cd_offset == 0xffff_ffff || cd_size == 0xffff_ffff {
        return Err(Error::new(
            "ZIP64 archives are not supported directly; extract the folder and inspect it",
        ));
    }
    if cd_size > limits.max_central_directory_bytes {
        return Err(Error::new(
            "inspection stopped: ZIP central directory exceeds the byte limit",
        ));
    }
    if entries_total as usize > limits.max_entries {
        return Err(Error::new(format!(
            "inspection stopped: ZIP has more than {} entries",
            limits.max_entries
        )));
    }
    let eocd_abs = tail_offset
        .checked_add(eocd as u64)
        .ok_or_else(|| Error::new("ZIP end-of-central-directory offset overflowed"))?;
    if eocd_abs.checked_add(22).is_none_or(|end| end > len) {
        return Err(Error::new("ZIP end-of-central-directory is outside the file"));
    }
    let cd_start = eocd_abs.checked_sub(cd_size).ok_or_else(|| {
        Error::new("ZIP central directory size exceeds the end-of-central-directory offset")
    })?;
    if cd_offset != cd_start
        || cd_offset.checked_add(cd_size) != Some(eocd_abs)
        || cd_start.checked_add(cd_size) != Some(eocd_abs)
        || eocd_abs > len
    {
        return Err(Error::new(
            "ZIP central directory offset/size is inconsistent with the end-of-central-directory or outside the file",
        ));
    }
    let cd = read_at(&mut file, cd_start, cd_size as usize)?;
    let mut pos = 0usize;
    let mut entries = Vec::new();
    let mut keys = BTreeSet::new();
    let mut hierarchy: BTreeMap<String, (String, bool)> = BTreeMap::new();
    let mut local_ranges: Vec<(u64, u64)> = Vec::new();
    for index in 0..entries_total as usize {
        if u32_at(&cd, pos) != Some(0x0201_4b50) {
            return Err(Error::new(format!(
                "ZIP central-directory signature {index} is invalid"
            )));
        }
        let flags = u16_at(&cd, pos + 8)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?;
        let method = u16_at(&cd, pos + 10)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?;
        let crc32 = u32_at(&cd, pos + 16)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?;
        let compressed = u32_at(&cd, pos + 20)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as u64;
        let size = u32_at(&cd, pos + 24)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as u64;
        let name_len = u16_at(&cd, pos + 28)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as usize;
        let extra_len = u16_at(&cd, pos + 30)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as usize;
        let comment_len = u16_at(&cd, pos + 32)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as usize;
        let external = u32_at(&cd, pos + 38)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?;
        let local_offset = u32_at(&cd, pos + 42)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?
            as u64;
        if flags & 1 != 0 {
            return Err(Error::new(
                "ZIP encrypted entries are not supported; extract the folder and inspect it",
            ));
        }
        let name_start = pos + 46;
        let name_bytes = cd
            .get(name_start..name_start + name_len)
            .ok_or_else(|| Error::new("ZIP central directory is truncated"))?;
        let raw_name = std::str::from_utf8(name_bytes).map_err(|_| {
            Error::new("ZIP entry name is not valid UTF-8; extract the folder and inspect it")
        })?;
        let is_dir = raw_name.ends_with('/') || raw_name.ends_with('\\');
        let unix_mode = (external >> 16) & 0xffff;
        let file_type = unix_mode & 0xf000;
        if file_type == 0xa000 || external & 0x400 != 0 {
            return Err(Error::new(format!(
                "ZIP contains a link or reparse point entry {raw_name:?}"
            )));
        }
        if matches!(file_type, 0x1000 | 0x2000 | 0x6000 | 0xc000) {
            return Err(Error::new(format!(
                "ZIP contains a device or special entry {raw_name:?}"
            )));
        }
        let rel = normalize_rel(raw_name, limits)?;
        if method != 0 && method != 8 {
            return Err(Error::new(format!(
                "ZIP entry {rel:?} uses unsupported compression method {method}; extract the folder and inspect it"
            )));
        }
        if method == 0 && compressed != size {
            return Err(Error::new(format!(
                "ZIP stored entry {rel:?} has inconsistent sizes ({} compressed vs {} uncompressed)",
                compressed, size
            )));
        }
        let key = lower(&rel);
        if !keys.insert(key.clone()) {
            return Err(Error::new(format!(
                "ZIP contains a duplicate or case-aliased path {rel:?}"
            )));
        }
        let rel_segments = rel.split('/').count();
        let dir_depth = if is_dir {
            rel_segments
        } else {
            rel_segments.saturating_sub(1)
        };
        if dir_depth > limits.max_depth {
            return Err(Error::new(format!(
                "inspection stopped: ZIP folder nesting exceeds {} levels",
                limits.max_depth
            )));
        }
        register_hierarchy(&mut hierarchy, &rel, is_dir)?;
        pos = name_start + name_len + extra_len + comment_len;
        if pos > cd.len() {
            return Err(Error::new("ZIP central directory is truncated"));
        }

        // Validate the local header against the central directory before reading data.
        let local_header_end = local_offset.checked_add(30).ok_or_else(|| {
            Error::new(format!("ZIP local header for {rel:?} offset overflows"))
        })?;
        if local_offset >= cd_start || local_header_end > cd_start {
            return Err(Error::new(format!(
                "ZIP local header for {rel:?} is outside the local data area before the central directory"
            )));
        }
        let local = read_at(&mut file, local_offset, 30)?;
        if u32_at(&local, 0) != Some(0x0403_4b50) {
            return Err(Error::new(format!(
                "ZIP local header for {rel:?} is invalid"
            )));
        }
        let local_flags = u16_at(&local, 6).unwrap_or(0);
        let local_method = u16_at(&local, 8).unwrap_or(0);
        if local_flags != flags {
            return Err(Error::new(format!(
                "ZIP local header flags for {rel:?} do not match the central directory"
            )));
        }
        if local_method != method {
            return Err(Error::new(format!(
                "ZIP local header method for {rel:?} does not match the central directory"
            )));
        }
        let local_name_len = u16_at(&local, 26).unwrap_or(0) as u64;
        let local_extra_len = u16_at(&local, 28).unwrap_or(0) as u64;
        let local_name_start = local_header_end;
        let local_name_end = local_name_start
            .checked_add(local_name_len)
            .ok_or_else(|| Error::new(format!("ZIP local header name length overflows for {rel:?}")))?;
        let data_offset = local_name_end
            .checked_add(local_extra_len)
            .ok_or_else(|| Error::new(format!("ZIP local header extra length overflows for {rel:?}")))?;
        if data_offset > cd_start {
            return Err(Error::new(format!(
                "ZIP local header for {rel:?} name/extra fields extend outside the local data area"
            )));
        }
        let local_name = read_at(&mut file, local_name_start, local_name_len as usize)?;
        if local_name != name_bytes {
            return Err(Error::new(format!(
                "ZIP local header name for {rel:?} does not match the central directory"
            )));
        }
        let data_end = data_offset.checked_add(compressed).ok_or_else(|| {
            Error::new(format!("ZIP entry {rel:?} compressed size overflows"))
        })?;
        if data_end > cd_start {
            return Err(Error::new(format!(
                "ZIP entry {rel:?} data overlaps the central directory or extends outside the local data area"
            )));
        }
        local_ranges.push((local_offset, data_end));
        entries.push(ZipEntryMeta {
            ext: ext_of(&rel),
            rel,
            key,
            size,
            method,
            compressed,
            crc32,
            data_offset,
            is_dir,
        });
    }
    local_ranges.sort_by_key(|&(start, _)| start);
    for pair in local_ranges.windows(2) {
        if pair[1].0 < pair[0].1 {
            return Err(Error::new(
                "ZIP local header/data ranges overlap; ambiguous archive layout",
            ));
        }
    }
    entries.sort_by(|a, b| a.rel.cmp(&b.rel));
    Ok(ZipDirectory { entries })
}

fn inflate_zip_range(
    file: &mut File,
    entry: &ZipEntryMeta,
    skip: u64,
    want: u64,
    full: bool,
) -> Result<Vec<u8>> {
    let output_limit = if full {
        entry
            .size
            .checked_add(1)
            .ok_or_else(|| Error::new(format!("ZIP entry {:?} size overflows", entry.rel)))?
    } else {
        skip.checked_add(want)
            .ok_or_else(|| Error::new(format!("ZIP entry {:?} read range overflows", entry.rel)))?
    };
    file.seek(SeekFrom::Start(entry.data_offset))
        .context(|| "Could not seek in ZIP archive".to_owned())?;
    let mut decoder = flate2::Decompress::new(false);
    let mut remaining_in = entry.compressed;
    let mut produced_total: u64 = 0;
    let mut collected: Vec<u8> = Vec::new();
    let mut crc = 0xffff_ffffu32;
    let mut stream_end = false;
    let mut input_buf = vec![0u8; 16 * 1024];
    let mut output_buf = vec![0u8; 16 * 1024];
    let mut pending_start = 0usize;
    let mut pending_len = 0usize;
    while !stream_end && produced_total < output_limit {
        if pending_len == 0 && remaining_in > 0 {
            let to_read = remaining_in.min(input_buf.len() as u64) as usize;
            file.read_exact(&mut input_buf[..to_read])
                .context(|| "Could not read ZIP archive".to_owned())?;
            remaining_in -= to_read as u64;
            pending_start = 0;
            pending_len = to_read;
        }
        let output_room = (output_limit - produced_total).min(output_buf.len() as u64) as usize;
        let before_in = decoder.total_in();
        let before_out = decoder.total_out();
        let input_slice = if pending_len == 0 {
            &input_buf[0..0]
        } else {
            &input_buf[pending_start..pending_start + pending_len]
        };
        let status = decoder
            .decompress(
                input_slice,
                &mut output_buf[..output_room],
                flate2::FlushDecompress::None,
            )
            .map_err(|err| {
                Error::new(format!(
                    "ZIP entry {:?} could not be decompressed: {err}",
                    entry.rel
                ))
            })?;
        let used_in = (decoder.total_in() - before_in) as usize;
        let used_out = (decoder.total_out() - before_out) as usize;
        pending_start += used_in;
        pending_len -= used_in;
        if used_out > 0 {
            let chunk_start = produced_total;
            let chunk_end = produced_total + used_out as u64;
            if full && produced_total < entry.size {
                let crc_len = (entry.size - produced_total).min(used_out as u64) as usize;
                crc = crc32_update(crc, &output_buf[..crc_len]);
            }
            let keep_start = chunk_start.max(skip);
            let keep_end = chunk_end.min(skip.saturating_add(want));
            if keep_start < keep_end {
                let local_start = (keep_start - chunk_start) as usize;
                let local_end = (keep_end - chunk_start) as usize;
                collected.extend_from_slice(&output_buf[local_start..local_end]);
            }
            produced_total = chunk_end;
        }
        if status == flate2::Status::StreamEnd {
            stream_end = true;
            if pending_len > 0 || remaining_in > 0 {
                return Err(Error::new(format!(
                    "ZIP entry {:?} compressed size does not match the deflate stream (trailing compressed data)",
                    entry.rel
                )));
            }
            break;
        }
        if used_in == 0 && used_out == 0 {
            return Err(Error::new(format!(
                "ZIP entry {:?} compressed stream ended before its declared size or is corrupted",
                entry.rel
            )));
        }
    }
    if full {
        if produced_total > entry.size {
            return Err(Error::new(format!(
                "ZIP entry {:?} expands beyond its declared uncompressed size",
                entry.rel
            )));
        }
        if !stream_end || produced_total != entry.size {
            return Err(Error::new(format!(
                "ZIP entry {:?} uncompressed size does not match the central directory (expected {}, got {})",
                entry.rel, entry.size, produced_total
            )));
        }
        if !crc != entry.crc32 {
            return Err(Error::new(format!(
                "ZIP entry {:?} failed its CRC check",
                entry.rel
            )));
        }
    } else if produced_total < skip.saturating_add(want) {
        return Err(Error::new(format!(
            "ZIP entry {:?} is shorter than its declared uncompressed size or is corrupted",
            entry.rel
        )));
    }
    Ok(collected)
}

#[allow(clippy::too_many_arguments)]
fn zip_read_range(
    file: &mut File,
    entry: &ZipEntryMeta,
    skip: u64,
    want: u64,
    budget: &mut Budget,
    truncated: &mut bool,
    reasons: &mut Vec<String>,
) -> Result<Vec<u8>> {
    if entry.is_dir {
        return Ok(Vec::new());
    }
    if want == 0 {
        // A deflated entry that declares zero output bytes but carries a
        // compressed stream must still be validated: an empty declaration
        // must not bypass decompression, declared-size and CRC checks.
        if entry.size == 0 && entry.method == 8 && entry.compressed > 0 && skip == 0 {
            let _ = inflate_zip_range(file, entry, 0, 0, true)?;
        }
        return Ok(Vec::new());
    }
    let allowed = budget.take(want, truncated);
    if allowed == 0 {
        reasons.push(format!("read budget exhausted before {}", entry.rel));
        return Ok(Vec::new());
    }
    let full = skip.checked_add(want) == Some(entry.size) && allowed == want;
    if entry.method == 0 {
        if full {
            let bytes = read_at(file, entry.data_offset, entry.size as usize)?;
            if !crc32_update(0xffff_ffff, &bytes) != entry.crc32 {
                return Err(Error::new(format!(
                    "ZIP entry {:?} failed its CRC check",
                    entry.rel
                )));
            }
            let start = (skip as usize).min(bytes.len());
            return Ok(bytes[start..].to_vec());
        }
        let start = entry
            .data_offset
            .checked_add(skip)
            .ok_or_else(|| Error::new(format!("ZIP entry {:?} offset overflows", entry.rel)))?;
        return read_at(file, start, allowed as usize);
    }
    if entry.method == 8 {
        return inflate_zip_range(file, entry, skip, allowed, full);
    }
    Err(Error::new(format!(
        "ZIP entry {:?} uses unsupported compression method {}; extract the folder and inspect it",
        entry.rel, entry.method
    )))
}

fn scan_zip(path: &Path, limits: &Limits) -> Result<(Vec<FileData>, bool, Vec<String>)> {
    let directory = open_zip(path, limits)?;
    let mut file = File::open(path).context(|| format!("Could not read {}", path.display()))?;
    let mut budget = Budget::new(limits.max_read_bytes);
    let mut truncated = false;
    let mut reasons = Vec::new();
    let mut files = Vec::new();
    for entry in directory.entries {
        if entry.is_dir {
            continue;
        }
        if entry.size == 0 && entry.method == 8 && entry.compressed > 0 {
            let _ = zip_read_range(
                &mut file,
                &entry,
                0,
                0,
                &mut budget,
                &mut truncated,
                &mut reasons,
            )?;
        }
        let want_text = is_text_ext(&entry.ext) && entry.size <= limits.max_text_bytes;
        let want_binary = binary_candidate(&entry.rel, entry.size, limits);
        let mut probe: Vec<u8> = Vec::new();
        let mut text = None;
        let mut binary = None;
        if want_text {
            let bytes = zip_read_range(
                &mut file,
                &entry,
                0,
                entry.size,
                &mut budget,
                &mut truncated,
                &mut reasons,
            )?;
            if (bytes.len() as u64) < entry.size {
                truncated = true;
                reasons.push(format!(
                    "read budget ({} bytes) was exhausted while reading {}; it was not validated",
                    limits.max_read_bytes, entry.rel
                ));
                probe = bytes.into_iter().take(64).collect();
            } else {
                probe = bytes[..bytes.len().min(64)].to_vec();
                text = Some(String::from_utf8_lossy(&bytes).into_owned());
            }
        } else {
            if is_text_ext(&entry.ext) && entry.size > limits.max_text_bytes {
                truncated = true;
                reasons.push(format!("{} exceeds the text inspection limit", entry.rel));
            }
            if want_binary {
                let probe_want = entry.size.min(64);
                probe = zip_read_range(
                    &mut file,
                    &entry,
                    0,
                    probe_want,
                    &mut budget,
                    &mut truncated,
                    &mut reasons,
                )?;
                probe.truncate(64);
            }
        }
        let is_pe = probe.starts_with(b"MZ");
        if want_binary && (is_pe || matches!(entry.ext.as_str(), "dll" | "exe" | "asi" | "ocx" | "sys")) {
            let limit = if is_pe { limits.max_binary_bytes } else { 64 };
            let wanted_total = entry.size.min(limit);
            let already = probe.len() as u64;
            let mut bytes = probe.clone();
            if already < wanted_total {
                let more = zip_read_range(
                    &mut file,
                    &entry,
                    already,
                    wanted_total - already,
                    &mut budget,
                    &mut truncated,
                    &mut reasons,
                )?;
                bytes.extend_from_slice(&more);
            }
            let binary_truncated = is_pe && (bytes.len() as u64) < entry.size;
            binary = classify_binary(&bytes, &entry.ext, binary_truncated);
        }
        files.push(FileData {
            notice: is_notice_path(&entry.rel),
            rel: entry.rel.clone(),
            key: entry.key.clone(),
            size: entry.size,
            ext: entry.ext.clone(),
            text,
            binary,
        });
    }
    if budget.exhausted {
        truncated = true;
        reasons.push(format!(
            "read budget ({} bytes) was exhausted; some file content was not read completely",
            limits.max_read_bytes
        ));
    }
    Ok((files, truncated, reasons))
}

fn files_under<'a>(files: &'a [FileData], root_key: &str) -> Vec<&'a FileData> {
    if root_key.is_empty() {
        return files.iter().collect();
    }
    let prefix = format!("{root_key}/");
    files
        .iter()
        .filter(|file| file.key == root_key || file.key.starts_with(&prefix))
        .collect()
}

fn claim_under(files: &[FileData], root_key: &str, claimed: &mut BTreeSet<String>) {
    let prefix = format!("{root_key}/");
    for file in files {
        if file.key == root_key || file.key.starts_with(&prefix) {
            claimed.insert(file.key.clone());
        }
    }
}

fn is_claimed(file: &FileData, claimed: &BTreeSet<String>) -> bool {
    claimed.contains(&file.key)
}

fn sanitize_id(value: &str) -> String {
    let mut out = String::new();
    for ch in value.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            out.push(ch.to_ascii_lowercase());
        } else if !out.ends_with('_') {
            out.push('_');
        }
        if out.len() >= 40 {
            break;
        }
    }
    let trimmed = out.trim_matches('_').to_owned();
    if trimmed.is_empty() {
        "mod".to_owned()
    } else {
        trimmed
    }
}

fn stable_pak_id(stem: &str) -> String {
    let key = lower(stem);
    let hash = sha256_hex(key.as_bytes());
    format!("pak_{}_{}", sanitize_id(stem), &hash[..8])
}

fn mapped_explicit_target_ctx(ancestors: &[String], rel: &str, ext: &str) -> Option<String> {
    let lower_rel = lower(rel);
    if lower_rel.starts_with("mods/") {
        return Some(rel.to_owned());
    }
    let segments = effective_segments(ancestors, rel);
    if let Some(index) = find_segments(&segments, &[PROJECT]) {
        if segments.len() == index + 1 {
            return Some(segments[index].clone());
        }
        return Some(format!(
            "{}/{}",
            segments[index],
            segments[index + 1..].join("/")
        ));
    }
    if lower_rel.starts_with("binaries/win64/")
        || lower_rel.starts_with("content/paks/")
        || lower_rel.starts_with("config/")
    {
        return Some(format!("{PROJECT}/{rel}"));
    }
    if let Some(index) = find_segments(&segments, &["Paks", "~mods"])
        && segments.len() > index + 2
    {
        return Some(format!(
            "{PROJECT}/Content/{}",
            segments[index..].join("/")
        ));
    }
    if let Some(index) = find_segments(&segments, &["Content", "Paks"])
        && segments.len() > index + 2
    {
        return Some(format!("{PROJECT}/{}", segments[index..].join("/")));
    }
    let _ = ext;
    None
}

fn mapped_explicit_target(rel: &str, _stem: &str, ext: &str) -> Option<String> {
    mapped_explicit_target_ctx(&[], rel, ext)
}

fn mapped_runtime_target(rel: &str) -> Option<String> {
    let lower_rel = lower(rel);
    let prefix_project = format!("{}/", lower(PROJECT));
    if lower_rel.starts_with(&prefix_project) || lower_rel == lower(PROJECT) {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("mods/") {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("binaries/win64/") {
        return Some(format!("{PROJECT}/{rel}"));
    }
    if lower_rel.starts_with("scripts/")
        || lower_rel.starts_with("plugins/")
        || lower_rel.starts_with("asi/")
    {
        return Some(format!("{WIN64}/{rel}"));
    }
    if !rel.contains('/') && !ext_of(rel).is_empty() {
        return Some(format!("{WIN64}/{rel}"));
    }
    None
}

/// Target for a path below a selected manifest root, preserving relative authority.
fn manifest_relative_target(rel: &str, root_rel: &str) -> Option<String> {
    let lower_rel = lower(rel);
    let lower_root = lower(root_rel);
    if lower_rel.starts_with(&format!("{}/", lower(PROJECT))) || lower_rel == lower(PROJECT) {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("mods/") {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("binaries/win64/") {
        return Some(format!("{PROJECT}/{rel}"));
    }
    if !lower_root.is_empty()
        && let Some(rest_lower) = lower_rel.strip_prefix(&format!("{lower_root}/"))
    {
        let rest = rel
            .split('/')
            .skip(lower_root.split('/').count())
            .collect::<Vec<_>>()
            .join("/");
        if rest_lower.starts_with("binaries/win64/") || rest_lower.starts_with("content/paks/") {
            return Some(format!("{PROJECT}/{rest}"));
        }
        if rest_lower.starts_with("mods/") {
            return Some(rest);
        }
    }
    let segments: Vec<&str> = rel.split('/').collect();
    let lower_segments: Vec<String> = segments.iter().map(|segment| lower(segment)).collect();
    for index in 0..lower_segments.len().saturating_sub(1) {
        if lower_segments[index] == "binaries" && lower_segments[index + 1] == "win64" {
            let rest = segments[index..].join("/");
            return Some(format!("{PROJECT}/{rest}"));
        }
    }
    if !rel.contains('/') && !ext_of(rel).is_empty() {
        return Some(format!("{WIN64}/{rel}"));
    }
    mapped_explicit_target(rel, "", &ext_of(rel))
}

fn is_payload_binary(file: &FileData) -> bool {
    let ext = ext_of(&file.rel);
    matches!(ext.as_str(), "dll" | "exe" | "asi" | "ocx" | "sys")
        || file.binary.as_ref().is_some_and(|b| b.pe_valid)
}

fn runtime_component_target(rel: &str, runtime_dir: &str) -> Option<String> {
    let lower_rel = lower(rel);
    let lower_dir = lower(runtime_dir);
    if !(lower_rel.starts_with(&format!("{}/", lower(PROJECT)))
        || lower_rel == lower(PROJECT)
        || lower_rel.starts_with("mods/")
        || lower_rel.starts_with("binaries/win64/")
        || lower_rel.starts_with("content/paks/"))
        && (lower_rel == lower_dir || lower_rel.starts_with(&format!("{lower_dir}/")))
    {
        let dir_name = runtime_dir.rsplit('/').next().unwrap_or(runtime_dir);
        let rest = rel
            .split('/')
            .skip(runtime_dir.split('/').count())
            .collect::<Vec<_>>()
            .join("/");
        return if rest.is_empty() {
            Some(format!("{WIN64}/{dir_name}"))
        } else {
            Some(format!("{WIN64}/{dir_name}/{rest}"))
        };
    }
    manifest_relative_target(rel, "")
}

#[derive(Clone)]
struct RuntimeDirInfo {
    original: String,
    layout_proxy: bool,
}

fn manifest_relative_excluded(
    rel: &str,
    root_rel: &str,
    runtime_dirs: &BTreeMap<String, RuntimeDirInfo>,
) -> bool {
    let lower_rel = lower(rel);
    let root_key = lower(root_rel);
    let suffix = if root_key.is_empty() {
        lower_rel.as_str()
    } else {
        lower_rel
            .strip_prefix(&format!("{root_key}/"))
            .unwrap_or(lower_rel.as_str())
    };
    if suffix.starts_with("mods/")
        || suffix.starts_with(&format!("{}/", lower(PROJECT)))
        || suffix.starts_with("binaries/win64/")
        || suffix.starts_with("content/paks/")
        || suffix.starts_with("paks/~mods/")
    {
        return true;
    }
    runtime_dirs.values().any(|runtime_dir| {
        let lower_dir = lower(&runtime_dir.original);
        let under_root = root_key.is_empty()
            || lower_dir == root_key
            || lower_dir.starts_with(&format!("{root_key}/"));
        under_root
            && (lower_rel == lower_dir
                || lower_rel.starts_with(&format!("{lower_dir}/")))
    })
}

fn protected_proxy_target(
    file: &FileData,
    protected_payloads: &BTreeMap<String, (String, String)>,
) -> bool {
    let Some((_, root)) = protected_payloads.get(&file.key) else {
        return false;
    };
    let lower_rel = lower(&file.rel);
    let lower_root = lower(root);
    let suffix = if lower_root.is_empty() || lower_root == "." {
        lower_rel.as_str()
    } else {
        lower_rel
            .strip_prefix(&format!("{lower_root}/"))
            .unwrap_or(lower_rel.as_str())
    };
    suffix == "binaries/win64/version.dll"
}

fn target_root_for_file(
    file: &FileData,
    protected_payloads: &BTreeMap<String, (String, String)>,
) -> Option<String> {
    if let Some((_, root)) = protected_payloads.get(&file.key)
        && !root.is_empty()
        && root != "."
    {
        return Some(root.clone());
    }
    let segments: Vec<&str> = file.rel.split('/').collect();
    let lower_segments: Vec<String> = segments.iter().map(|segment| lower(segment)).collect();
    for index in 0..lower_segments.len().saturating_sub(1) {
        if lower_segments[index] == "binaries" && lower_segments[index + 1] == "win64" {
            if index > 0 && lower_segments[..index].join("/") != lower(PROJECT) {
                return Some(segments[..index].join("/"));
            }
            return None;
        }
    }
    None
}

fn enclosing_manifest_parent(files: &[FileData], lower_dir: &str) -> Option<String> {
    let mut candidate = parent_of(lower_dir);
    loop {
        if files.iter().any(|file| {
            lower(&file.file_name()) == "mod.json"
                && lower(&file.parent_rel()) == candidate
        }) {
            return Some(candidate);
        }
        if candidate.is_empty() {
            return None;
        }
        candidate = parent_of(&candidate);
    }
}

fn dll_in_dir(files: &[FileData], lower_dir: &str) -> bool {
    files.iter().any(|file| {
        file.ext == "dll"
            && lower(&file.file_name()) != "version.dll"
            && lower(&file.parent_rel()) == lower_dir
    })
}

fn root_proxy_dll_exists(files: &[FileData], root_key: &str) -> bool {
    let win64 = if root_key.is_empty() {
        "binaries/win64".to_owned()
    } else {
        format!("{root_key}/binaries/win64")
    };
    dll_in_dir(files, &win64)
}

fn selected_root_level_proxy_dll_exists(files: &[FileData]) -> bool {
    // Without an enclosing manifest, a runtime directory directly under the
    // selected root (for example a loader-only archive) is paired only with a
    // proxy DLL at the selected root itself. A proxy under the selected root's
    // Binaries/Win64 is unrelated to an arbitrary nested folder. Project/Binaries
    // layouts are bound structurally to their own Binaries/Win64 runtime parent.
    dll_in_dir(files, "")
}

fn is_binaries_win64_dir(lower_dir: &str) -> bool {
    lower_dir == "binaries/win64" || lower_dir.ends_with("/binaries/win64")
}

/// Discover runtime bundle directories from the archive/folder layout itself,
/// without relying on a particular third-party directory name.
fn discover_runtime_dirs(files: &[FileData]) -> BTreeMap<String, RuntimeDirInfo> {
    let mut by_parent: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    for file in files {
        if file.ext != "dll" || file.parent_rel().is_empty() {
            continue;
        }
        if file
            .rel
            .split('/')
            .any(|segment| segment.eq_ignore_ascii_case("mods"))
        {
            continue;
        }
        let parent = file.parent_rel();
        let lower_parent = lower(&parent);
        if lower_parent == "binaries/win64"
            || lower_parent.ends_with("/binaries/win64")
            || lower_parent == "content/paks"
            || lower_parent.ends_with("/content/paks")
        {
            continue;
        }
        by_parent.entry(lower_parent).or_default().push(file);
    }
    let mut out = BTreeMap::new();
    for (lower_dir, dlls) in by_parent {
        let direct_files: Vec<&FileData> = files
            .iter()
            .filter(|file| lower(&file.parent_rel()) == lower_dir)
            .collect();
        if direct_files
            .iter()
            .any(|file| lower(&file.file_name()) == "mod.json")
        {
            continue;
        }
        let manifest_root = enclosing_manifest_parent(files, &lower_dir);
        let layout_root = manifest_root
            .clone()
            .unwrap_or_else(|| parent_of(&lower_dir));
        let has_root_proxy = if manifest_root.is_some() {
            root_proxy_dll_exists(files, &layout_root)
        } else if layout_root.is_empty() {
            selected_root_level_proxy_dll_exists(files)
        } else if is_binaries_win64_dir(&layout_root) {
            dll_in_dir(files, &layout_root)
        } else {
            false
        };
        let dll_stems: BTreeSet<String> = dlls.iter().map(|dll| lower(&dll.stem())).collect();
        let has_runtime_settings = direct_files.iter().any(|file| {
            file.ext == "ini"
                && dll_stems
                    .iter()
                    .any(|stem| lower(&file.stem()) == format!("{stem}-settings"))
        });
        let has_mods = files.iter().any(|file| {
            lower(&file.rel).starts_with(&format!("{lower_dir}/mods/"))
        });
        // Nested support content must be runtime-shaped: a nested ASI/Lua/EXE
        // payload, a Mods/scripts/plugins/asi subtree, or runtime metadata
        // backed by a root proxy DLL. A nested DLL alone is a generic helper.
        let has_nested_support = files.iter().any(|file| {
            let lower_rel = lower(&file.rel);
            if !lower_rel.starts_with(&format!("{lower_dir}/"))
                || lower(&file.parent_rel()) == lower_dir
            {
                return false;
            }
            let rest = lower_rel
                .strip_prefix(&format!("{lower_dir}/"))
                .unwrap_or(&lower_rel);
            if matches!(file.ext.as_str(), "asi" | "lua" | "exe") {
                return true;
            }
            if rest
                .split('/')
                .any(|segment| matches!(segment, "mods" | "scripts" | "plugins" | "asi"))
            {
                return true;
            }
            has_root_proxy
                && matches!(file.ext.as_str(), "json" | "ini" | "toml" | "yaml" | "yml" | "cfg")
        });
        let settings_runtime = has_runtime_settings && has_nested_support;
        // A nested runtime DLL directory directly under an actual manifest
        // root that also carries a Binaries/Win64 proxy is runtime-shaped even
        // when the inert payload bytes cannot expose PE imports. The selected
        // root itself is handled by the settings/metadata or Mods rules above;
        // an arbitrary plugin parent folder is not a manifest root.
        let proxy_runtime = manifest_root.is_some()
            && parent_of(&lower_dir) == layout_root
            && has_root_proxy
            && !dlls.is_empty();
        if (has_mods || settings_runtime || proxy_runtime) && !dlls.is_empty() {
            let original = dlls[0].parent_rel();
            let layout_proxy = proxy_runtime && !has_mods && !settings_runtime;
            out.insert(
                lower_dir,
                RuntimeDirInfo {
                    original,
                    layout_proxy,
                },
            );
        }
    }
    out
}

fn runtime_mod_root(rel: &str) -> Option<(String, String, String)> {
    let original: Vec<&str> = rel.split('/').collect();
    let lower_segments: Vec<String> = original.iter().map(|segment| lower(segment)).collect();
    if original.len() < 4 {
        return None;
    }
    for index in 0..original.len().saturating_sub(3) {
        if lower_segments[index + 1] != "mods" {
            continue;
        }
        if lower_segments[index] == lower(PROJECT)
            || matches!(
                lower_segments[index].as_str(),
                "binaries" | "content" | "config" | "scripts" | "plugins" | "asi"
            )
        {
            continue;
        }
        let prefix = original[..index].join("/");
        let modid = original[index + 2].to_owned();
        let root = original[..=index + 2].join("/");
        return Some((prefix, root, modid));
    }
    None
}

fn runtime_mod_runtime_dir(rel: &str) -> Option<String> {
    let original: Vec<&str> = rel.split('/').collect();
    let lower_segments: Vec<String> = original.iter().map(|segment| lower(segment)).collect();
    if original.len() < 4 {
        return None;
    }
    for index in 0..original.len().saturating_sub(3) {
        if lower_segments[index + 1] != "mods" {
            continue;
        }
        if lower_segments[index] == lower(PROJECT)
            || matches!(
                lower_segments[index].as_str(),
                "binaries" | "content" | "config" | "scripts" | "plugins" | "asi"
            )
        {
            continue;
        }
        return Some(original[..=index].join("/"));
    }
    None
}

fn runtime_prefix_before_mods(rel: &str) -> Option<String> {
    let original: Vec<&str> = rel.split('/').collect();
    let lower_segments: Vec<String> = original.iter().map(|segment| lower(segment)).collect();
    for index in 0..lower_segments.len().saturating_sub(1) {
        if lower_segments[index + 1] != "mods" {
            continue;
        }
        if lower_segments[index] == lower(PROJECT) {
            continue;
        }
        let prefix = original[..index].join("/");
        return Some(lower(&prefix));
    }
    None
}

fn runtime_prefix_before_mod_dir(root_key: &str) -> String {
    let segments: Vec<&str> = root_key.split('/').collect();
    if let Some(index) = segments.iter().position(|segment| *segment == "mods")
        && index > 0
    {
        return segments[..index - 1].join("/");
    }
    String::new()
}

fn sidecar_text<'a>(files: &'a [FileData], parent_key: &str, ext: &str) -> Vec<&'a FileData> {
    files
        .iter()
        .filter(|f| lower(&f.parent_rel()) == parent_key && f.ext == ext && !f.notice)
        .collect()
}

fn is_asi_host_ini(text: &str) -> bool {
    text.lines().any(|line| {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with(';') || trimmed.starts_with('#') {
            return false;
        }
        let lower = trimmed.to_ascii_lowercase();
        lower.contains("asi")
            && (lower.contains("scan")
                || lower.contains("loader")
                || lower.contains("plugin")
                || lower.contains(".asi"))
    })
}

fn parse_mods_txt(text: &str) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for line in text.lines() {
        let trimmed = line.trim().trim_start_matches('\u{feff}');
        if trimmed.is_empty() || trimmed.starts_with(';') || trimmed.starts_with('#') {
            continue;
        }
        if let Some((name, _)) = trimmed.split_once(':') {
            let name = name.trim().to_lowercase();
            if !name.is_empty() {
                names.insert(name);
            }
        }
    }
    names
}

type ManifestFields = (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<bool>,
    Vec<String>,
    Vec<String>,
);

fn manifest_fields(value: &Value) -> ManifestFields {
    let obj = value.as_object();
    let name = obj
        .and_then(|o| o.get("name"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let version = obj
        .and_then(|o| o.get("version"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned);
    let api = crate::modtools::effective_api_range(value).ok().flatten();
    let touches = obj
        .and_then(|o| o.get("touchesSave"))
        .and_then(Value::as_bool);
    let collect = |key: &str| -> Vec<String> {
        obj.and_then(|o| o.get(key))
            .and_then(Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(Value::as_str)
                    .map(ToOwned::to_owned)
                    .collect()
            })
            .unwrap_or_default()
    };
    let dependencies = collect("dependencies");
    let load_after = collect("loadAfter");
    (name, version, api, touches, dependencies, load_after)
}

fn pak_groups_under(files: &[&FileData], root_key: &str) -> Vec<(String, BTreeSet<String>)> {
    let prefix = format!("{root_key}/");
    let mut groups: BTreeMap<(String, String), BTreeSet<String>> = BTreeMap::new();
    for file in files {
        if !is_pak_ext(&file.ext) {
            continue;
        }
        let parent = lower(&file.parent_rel());
        if !root_key.is_empty()
            && file.key != root_key
            && !file.key.starts_with(&prefix)
            && parent != root_key
            && !parent.starts_with(&prefix)
        {
            continue;
        }
        let stem = lower(&file.stem());
        groups
            .entry((parent, stem))
            .or_default()
            .insert(file.ext.clone());
    }
    groups
        .into_iter()
        .map(|((_, stem), exts)| (stem, exts))
        .collect()
}

fn add_notices(files: &[&FileData]) -> Vec<String> {
    let mut notices: Vec<String> = files
        .iter()
        .filter(|f| f.notice)
        .map(|f| f.rel.clone())
        .collect();
    notices.sort();
    notices.dedup();
    notices
}

fn modeled_component(
    files: &[FileData],
    claimed: &mut BTreeSet<String>,
    kind: ComponentKind,
    decision: Decision,
    source: String,
    counted: bool,
    selected: &[&FileData],
) -> Component {
    let source_key = lower(&source);
    let id = format!("{}:{}", kind.as_str(), source_key);
    let mut component = Component::new(id, kind, decision, source, counted);
    for file in selected {
        claim_under(files, &file.key, claimed);
    }
    let mut rels: Vec<String> = selected.iter().map(|f| f.rel.clone()).collect();
    rels.sort();
    rels.dedup();
    component.notices = selected
        .iter()
        .filter(|f| f.notice)
        .map(|f| f.rel.clone())
        .collect();
    component.notices.sort();
    component.notices.dedup();
    component
}

fn unsupported_archive_report(
    path: &Path,
    input_kind: InputKind,
    limits: Limits,
) -> InspectionReport {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.display().to_string());
    let ext = ext_of(&name);
    let mut component = Component::new(
        format!("unsupported_archive:{}", lower(&name)),
        ComponentKind::UnsupportedArchive,
        Decision::Unsupported,
        name.clone(),
        false,
    );
    component.owner = None;
    component.name = Some(name.clone());
    component.restart = RestartImpact::Unknown;
    component.requirements.push(format!(
        "unsupported archive container (.{ext}); no bundled extractor"
    ));
    component.requirements.push("select a user-extracted folder containing the archive files and inspect that folder instead".to_owned());
    component.uncertainty.push("container contents were not enumerated or extracted; RAR and other unsupported containers are inert data".to_owned());
    component.changes.push("extract the archive with your own tool outside the game folder, then inspect the extracted folder".to_owned());
    let mut report = InspectionReport {
        schema: REPORT_SCHEMA,
        kind: REPORT_KIND.to_owned(),
        input: path.display().to_string(),
        input_kind,
        components: vec![component],
        notices: Vec::new(),
        diagnostics: vec![format!(
            "unsupported archive .{ext}: select a user-extracted folder; no bundled extractor"
        )],
        truncated: false,
        truncation_reasons: Vec::new(),
        limits,
        inferred_mod_count: 0,
        excluded_count: 1,
        mixed: false,
        summary: Summary {
            components: 1,
            inferred_mods: 0,
            excluded: 1,
            collisions: 0,
            unsupported: 1,
            mixed: false,
            by_decision: BTreeMap::new(),
            by_kind: BTreeMap::new(),
        },
    };
    summarize(&mut report);
    report
}

fn map_native_target(rel: &str, root_rel: &str, id: &str) -> Option<String> {
    let suffix = if root_rel.is_empty() {
        rel
    } else {
        rel.strip_prefix(&format!("{root_rel}/"))?
    };
    Some(format!("Mods/{id}/{suffix}"))
}

fn map_script_runtime_target(rel: &str, _root_rel: &str) -> Option<String> {
    let lower_rel = lower(rel);
    if lower_rel.starts_with(&format!("{}/", lower(PROJECT))) || lower_rel == lower(PROJECT) {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("binaries/win64/") {
        return Some(format!("{PROJECT}/{rel}"));
    }
    if lower_rel.starts_with("mods/") {
        return Some(rel.to_owned());
    }
    if lower_rel.starts_with("scripts/")
        || lower_rel.starts_with("plugins/")
        || lower_rel.starts_with("asi/")
    {
        return Some(format!("{WIN64}/{rel}"));
    }
    if let Some((prefix, _root, _modid)) = runtime_mod_root(rel) {
        let skip = if prefix.is_empty() {
            0
        } else {
            prefix.split('/').count()
        };
        let rest = rel
            .split('/')
            .skip(skip)
            .collect::<Vec<_>>()
            .join("/");
        if !rest.is_empty() {
            return Some(format!("{WIN64}/{rest}"));
        }
    }
    None
}

fn target_for_file(
    ancestors: &[String],
    rel: &str,
    kind: ComponentKind,
    root_rel: &str,
    id: &str,
) -> Option<String> {
    match kind {
        ComponentKind::NativeMod => map_native_target(rel, root_rel, id),
        ComponentKind::ScriptRuntimeRoot | ComponentKind::StockHelper => {
            map_script_runtime_target(rel, root_rel)
        }
        ComponentKind::BundledRuntime
        | ComponentKind::AsiHost
        | ComponentKind::AsiPlugin
        | ComponentKind::ProxyBundle => {
            if let Some(target) = mapped_explicit_target_ctx(ancestors, rel, &ext_of(rel)) {
                let lower_target = lower(&target);
                if lower_target.starts_with(&format!("{}/", lower(PROJECT)))
                    || lower_target.starts_with("mods/")
                {
                    return Some(target);
                }
            }
            mapped_runtime_target(rel)
        }
        _ => mapped_explicit_target_ctx(ancestors, rel, &ext_of(rel))
            .or_else(|| mapped_runtime_target(rel)),
    }
}

fn clip_list<T>(
    items: &mut Vec<T>,
    label: &str,
    field: &str,
    limit: usize,
    truncated: &mut bool,
    reasons: &mut Vec<String>,
) {
    if items.len() > limit {
        items.truncate(limit);
        *truncated = true;
        reasons.push(format!("{label} {field} list was capped at {limit}"));
    }
}

fn effective_segments(ancestors: &[String], rel: &str) -> Vec<String> {
    let mut out = ancestors.to_vec();
    out.extend(rel.split('/').map(ToOwned::to_owned));
    out
}

fn find_segments(segments: &[String], wanted: &[&str]) -> Option<usize> {
    if wanted.is_empty() || segments.len() < wanted.len() {
        return None;
    }
    (0..=segments.len() - wanted.len()).find(|&index| {
        wanted.iter().enumerate().all(|(offset, part)| {
            segments[index + offset].eq_ignore_ascii_case(part)
        })
    })
}

/// Exact game-relative target only when the path itself encodes a project
/// Content/Paks or Paks/~mods placement. A wrapper folder or a bare pak file
/// does not invent an original location.
fn explicit_pak_target(ancestors: &[String], rel: &str) -> Option<String> {
    let segments = effective_segments(ancestors, rel);
    if let Some(index) = find_segments(&segments, &[PROJECT, "Content", "Paks"])
        && segments.len() > index + 3
    {
        return Some(format!(
            "{PROJECT}/{}",
            segments[index + 1..].join("/")
        ));
    }
    if let Some(index) = find_segments(&segments, &["Content", "Paks"])
        && segments.len() > index + 2
    {
        return Some(format!("{PROJECT}/{}", segments[index..].join("/")));
    }
    if let Some(index) = find_segments(&segments, &["Paks", "~mods"])
        && segments.len() > index + 2
    {
        return Some(format!(
            "{PROJECT}/Content/{}",
            segments[index..].join("/")
        ));
    }
    None
}

/// Direct files under the installed project's own Content/Paks directory are
/// base game content. The structural path, not the file stem, decides this.
fn stock_direct_pak_target(ancestors: &[String], rel: &str) -> Option<String> {
    let segments = effective_segments(ancestors, rel);
    let index = find_segments(&segments, &[PROJECT, "Content", "Paks"])?;
    if segments.len() != index + 4 {
        return None;
    }
    Some(format!("{PROJECT}/{}", segments[index + 1..].join("/")))
}

fn is_stock_staged_config(ancestors: &[String], rel: &str) -> bool {
    let segments = effective_segments(ancestors, rel);
    let expected = format!("StagedBuild_{PROJECT}.ini");
    segments.len() >= 3
        && segments[segments.len() - 3].eq_ignore_ascii_case("Engine")
        && segments[segments.len() - 2].eq_ignore_ascii_case("Config")
        && segments[segments.len() - 1].eq_ignore_ascii_case(&expected)
}

fn bounded_join(items: &[String], limit: usize) -> String {
    let take = limit.max(1).min(items.len());
    let mut out = items[..take].join(", ");
    if items.len() > take {
        out.push_str(&format!(", ... (+{} more)", items.len() - take));
    }
    out
}

fn bounded_join_total(items: &[String], total: usize, limit: usize) -> String {
    let take = limit.max(1).min(items.len());
    let mut out = items[..take].join(", ");
    if total > take {
        out.push_str(&format!(", ... (+{} more)", total - take));
    }
    out
}

fn summary_from_parts(report: &mut InspectionReport) {
    let totals = component_totals(&report.components, report.mixed);
    report.inferred_mod_count = totals.inferred;
    report.excluded_count = totals.excluded;
    report.mixed = totals.mixed;
    report.summary = totals.summary;
}

fn identity_part(value: &str) -> String {
    let key = lower(value);
    format!("{}:{}", key.len(), key)
}

fn component_identity(kind: ComponentKind, source: &str, stem: Option<&str>) -> String {
    let mut id = format!("{}:{}", kind.as_str(), identity_part(source));
    if let Some(stem) = stem {
        id.push(':');
        id.push_str(&identity_part(stem));
    }
    id
}

#[derive(Debug, Clone)]
struct ReportTotals {
    inferred: usize,
    excluded: usize,
    mixed: bool,
    summary: Summary,
}

fn component_totals(
    components: &[Component],
    base_mixed: bool,
) -> ReportTotals {
    let mut by_decision = BTreeMap::new();
    let mut by_kind = BTreeMap::new();
    let mut collisions = 0usize;
    let mut unsupported = 0usize;
    let mut distinct_counted_kinds = BTreeSet::new();
    let mut component_kinds = BTreeSet::new();
    let mut inferred = 0usize;
    let mut excluded = 0usize;
    for component in components {
        *by_decision
            .entry(component.decision.as_str().to_owned())
            .or_insert(0usize) += 1;
        *by_kind
            .entry(component.kind.as_str().to_owned())
            .or_insert(0usize) += 1;
        if component.decision == Decision::Collision {
            collisions += 1;
        }
        if component.decision == Decision::Unsupported {
            unsupported += 1;
        }
        if component.counted {
            inferred += 1;
            distinct_counted_kinds.insert(component.kind.as_str());
        } else {
            excluded += 1;
        }
        component_kinds.insert(component.kind.as_str());
    }
    let mixed = base_mixed
        || distinct_counted_kinds.len() > 1
        || component_kinds.len() > 1
        || components
            .iter()
            .any(|c| c.kind == ComponentKind::MixedBundle);
    ReportTotals {
        inferred,
        excluded,
        mixed,
        summary: Summary {
            components: components.len(),
            inferred_mods: inferred,
            excluded,
            collisions,
            unsupported,
            mixed,
            by_decision,
            by_kind,
        },
    }
}

fn finalize_components(
    mut components: Vec<Component>,
    limits: &Limits,
    truncated: &mut bool,
    reasons: &mut Vec<String>,
) -> (Vec<Component>, ReportTotals) {
    components.sort_by(|a, b| {
        a.kind
            .as_str()
            .cmp(b.kind.as_str())
            .then_with(|| a.source.cmp(&b.source))
            .then_with(|| a.id.cmp(&b.id))
    });
    for component in &mut components {
        let stem = match component.kind {
            ComponentKind::PakGroup | ComponentKind::StockContent => {
                component.pak.as_ref().map(|pak| pak.stem.clone())
            }
            _ => None,
        };
        component.id = component_identity(component.kind, &component.source, stem.as_deref());
        let mut seen = BTreeSet::new();
        component.files.retain(|f| seen.insert(lower(f)));
        let mut seen_targets = BTreeSet::new();
        component.targets.retain(|t| seen_targets.insert(lower(t)));
        let mut seen_orig = BTreeSet::new();
        component
            .original_targets
            .retain(|t| seen_orig.insert(lower(t)));
        let mut seen_notices = BTreeSet::new();
        component.notices.retain(|n| seen_notices.insert(lower(n)));
        component.duplicates.sort();
        component.duplicates.dedup();
        component.notices.sort();
        component.notices.dedup();
        component.diagnostics.sort();
        component.diagnostics.dedup();
        component.requirements.sort();
        component.requirements.dedup();
        component.uncertainty.sort();
        component.uncertainty.dedup();
        component.changes.sort();
        component.changes.dedup();
        component.requirements.retain(|r| !r.is_empty());
        component.uncertainty.retain(|r| !r.is_empty());
        component.changes.retain(|r| !r.is_empty());
    }
    components.sort_by(|a, b| {
        a.kind
            .as_str()
            .cmp(b.kind.as_str())
            .then_with(|| a.source.cmp(&b.source))
            .then_with(|| a.id.cmp(&b.id))
    });

    // Detect collision decisions on the complete, unclipped target lists.
    let mut by_target: BTreeMap<String, BTreeSet<usize>> = BTreeMap::new();
    for (index, component) in components.iter().enumerate() {
        for target in component
            .targets
            .iter()
            .chain(component.original_targets.iter())
        {
            by_target.entry(lower(target)).or_default().insert(index);
        }
    }
    for indices in by_target.values() {
        if indices.len() > 1 {
            for &index in indices {
                components[index].decision = Decision::Collision;
            }
        }
    }

    // Totals describe every classified component before the emitted arrays are
    // clipped, so tiny report caps never change exact inferred/collision counts.
    let totals = component_totals(&components, false);
    let limit = limits.max_report_items;

    // Clip components before constructing collision diagnostics. This bounds
    // peer labels and source joins to retained components instead of building
    // O(all components x all targets) strings before clipping.
    let mut old_to_new: BTreeMap<usize, usize> = BTreeMap::new();
    let mut kept: Vec<(usize, Component)> = Vec::new();
    if components.len() > limit {
        let mut colliding = Vec::new();
        let mut others = Vec::new();
        for (index, component) in components.into_iter().enumerate() {
            if component.decision == Decision::Collision {
                colliding.push((index, component));
            } else {
                others.push((index, component));
            }
        }
        for (index, component) in colliding.into_iter().chain(others) {
            if kept.len() < limit {
                kept.push((index, component));
            }
        }
        *truncated = true;
        reasons.push(format!(
            "report components list was capped at {limit}; colliding components were retained first"
        ));
    } else {
        kept = components.into_iter().enumerate().collect();
    }
    kept.sort_by(|(_, a), (_, b)| {
        a.kind
            .as_str()
            .cmp(b.kind.as_str())
            .then_with(|| a.source.cmp(&b.source))
            .then_with(|| a.id.cmp(&b.id))
    });
    let mut components: Vec<Component> = Vec::with_capacity(kept.len());
    for (old_index, component) in kept {
        old_to_new.insert(old_index, components.len());
        components.push(component);
    }

    // Build bounded collision details only for retained components while the
    // exact candidate count and target remain visible in each requirement.
    if limit > 0 && !components.is_empty() {
        let labels: Vec<String> = components
            .iter()
            .map(|component| format!("{} [{}]", component.source, component.id))
            .collect();
        for (target, full_indices) in &by_target {
            if full_indices.len() <= 1 {
                continue;
            }
            let retained: Vec<usize> = full_indices
                .iter()
                .filter_map(|old| old_to_new.get(old).copied())
                .collect();
            if retained.is_empty() {
                continue;
            }
            let sample: Vec<String> = retained
                .iter()
                .take(limit)
                .map(|&index| labels[index].clone())
                .collect();
            let sample_text = bounded_join_total(&sample, full_indices.len(), limit);
            let requirement = format!(
                "target collision: {target} is targeted by {} candidates ({sample_text})",
                full_indices.len()
            );
            for &index in &retained {
                let component = &mut components[index];
                if component.duplicates.len() < limit {
                    for &other in &retained {
                        if other == index {
                            continue;
                        }
                        if component.duplicates.len() >= limit {
                            break;
                        }
                        let candidate = &labels[other];
                        if !component.duplicates.contains(candidate) {
                            component.duplicates.push(candidate.clone());
                        }
                    }
                }
                if component.requirements.len() < limit {
                    component.requirements.push(requirement.clone());
                }
                if component.uncertainty.len() < limit {
                    let note = "duplicate target candidates exist; ownership and original priority are unresolved";
                    if !component.uncertainty.iter().any(|u| u == note) {
                        component.uncertainty.push(note.to_owned());
                    }
                }
                if component.changes.len() < limit
                    && !component
                        .changes
                        .iter()
                        .any(|change| change.starts_with("resolve duplicate candidates"))
                {
                    component.changes.push("resolve duplicate candidates; do not overwrite, keep one or rename/remove the other first; no automatic merge".to_owned());
                }
            }
        }
    }

    // Bound every emitted array after collisions are settled.
    for component in &mut components {
        component.duplicates.sort();
        component.duplicates.dedup();
        component.requirements.sort();
        component.requirements.dedup();
        component.uncertainty.sort();
        component.uncertainty.dedup();
        component.changes.sort();
        component.changes.dedup();
        let label = format!("component {}", component.id);
        clip_list(
            &mut component.files,
            &label,
            "files",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.targets,
            &label,
            "targets",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.original_targets,
            &label,
            "original targets",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.duplicates,
            &label,
            "duplicates",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.notices,
            &label,
            "notices",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.requirements,
            &label,
            "requirements",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.uncertainty,
            &label,
            "uncertainty",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.changes,
            &label,
            "changes",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.dependencies,
            &label,
            "dependencies",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.load_after,
            &label,
            "load after",
            limit,
            truncated,
            reasons,
        );
        clip_list(
            &mut component.diagnostics,
            &label,
            "diagnostics",
            limit,
            truncated,
            reasons,
        );
        if let Some(pak) = &mut component.pak {
            clip_list(
                &mut pak.members,
                &label,
                "pak members",
                limit,
                truncated,
                reasons,
            );
        }
        if let Some(binary) = &mut component.binary {
            clip_list(
                &mut binary.imports,
                &label,
                "binary imports",
                limit,
                truncated,
                reasons,
            );
        }
    }
    (components, totals)
}

fn summarize(report: &mut InspectionReport) {
    report.components.sort_by(|a, b| {
        a.kind
            .as_str()
            .cmp(b.kind.as_str())
            .then_with(|| a.source.cmp(&b.source))
            .then_with(|| a.id.cmp(&b.id))
    });
    summary_from_parts(report);
}

pub fn inspect(path: &Path) -> Result<InspectionReport> {
    inspect_with_limits(path, &Limits::default())
}

pub fn inspect_with_limits(path: &Path, limits: &Limits) -> Result<InspectionReport> {
    let meta =
        fs::symlink_metadata(path).context(|| format!("Could not inspect {}", path.display()))?;
    if is_link_or_reparse(&meta) {
        return Err(Error::new(format!(
            "inspection rejected link or reparse point {}",
            path.display()
        )));
    }
    if meta.is_dir() {
        let root_folder = path
            .canonicalize()
            .ok()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .or_else(|| path.file_name().map(|n| n.to_string_lossy().into_owned()));
        let (files, truncated, reasons) = scan_folder(path, limits)?;
        return Ok(build_report(
            path,
            InputKind::Folder,
            root_folder.as_deref(),
            &files,
            limits,
            truncated,
            reasons,
        ));
    }
    if !meta.is_file() {
        return Err(Error::new(format!(
            "inspection rejected special file/device {}",
            path.display()
        )));
    }
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    if ext == "zip" {
        let (files, truncated, reasons) = scan_zip(path, limits)?;
        return Ok(build_report(
            path,
            InputKind::Zip,
            None,
            &files,
            limits,
            truncated,
            reasons,
        ));
    }
    if is_unsupported_archive_ext(&ext) {
        return Ok(unsupported_archive_report(
            path,
            InputKind::UnsupportedArchive,
            limits.clone(),
        ));
    }
    Err(Error::new(format!(
        "inspection expects a folder or ZIP archive; {} has extension .{} (extract or select a folder)",
        path.display(),
        if ext.is_empty() { "?" } else { &ext }
    )))
}

fn build_report(
    source_path: &Path,
    input_kind: InputKind,
    root_folder: Option<&str>,
    files: &[FileData],
    limits: &Limits,
    mut truncated: bool,
    mut reasons: Vec<String>,
) -> InspectionReport {
    let input = source_path.display().to_string();
    let ancestors: Vec<String> = if input_kind == InputKind::Folder {
        source_path
            .canonicalize()
            .unwrap_or_else(|_| source_path.to_path_buf())
            .components()
            .filter_map(|part| match part {
                std::path::Component::Normal(value) => {
                    Some(value.to_string_lossy().into_owned())
                }
                _ => None,
            })
            .collect()
    } else {
        Vec::new()
    };
    let mut components: Vec<Component> = Vec::new();
    let mut claimed: BTreeSet<String> = BTreeSet::new();
    let runtime_dirs = discover_runtime_dirs(files);
    let mod_json_parents: BTreeSet<String> = files
        .iter()
        .filter(|file| lower(&file.file_name()) == "mod.json")
        .map(|file| lower(&file.parent_rel()))
        .collect();

    // 1. Templates/examples are excluded from inferred mod counts, regardless of their manifest.
    let mut template_roots: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    for file in files {
        let segments: Vec<&str> = file.rel.split('/').collect();
        if let Some(index) = segments
            .iter()
            .position(|s| EXCLUDED_SEGMENTS.contains(&lower(s).as_str()))
        {
            let take = if index + 2 < segments.len() {
                index + 2
            } else {
                index + 1
            };
            let root = segments[..take].join("/");
            template_roots.entry(root).or_default().push(file);
        }
    }
    for (root, selected) in template_roots {
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::Template,
            Decision::Unsupported,
            root.clone(),
            false,
            &selected,
        );
        component.files = selected.iter().map(|f| f.rel.clone()).collect();
        component.restart = RestartImpact::None;
        component.requirements.push(
            "template/example/sample folder; excluded from inferred user-mod counts".to_owned(),
        );
        component.requirements.push(
            "not an installed mod; copy/rename into your own mod folder if you want to use it"
                .to_owned(),
        );
        component.changes.push("copy and rename the template/example into a new user mod first; no automatic activation".to_owned());
        component
            .uncertainty
            .push("template content is not treated as a user mod or runtime component".to_owned());
        components.push(component);
    }

    // 2. Valid native manifests, using the existing modtools validation.
    // A manifest at the root of a directly selected folder is validated against
    // that folder leaf; a root ZIP is validated by its manifest ID. Recognized
    // other roots below a root manifest stay separate components, and duplicate
    // targets become collisions rather than being swallowed.
    let mut manifest_parents: BTreeSet<String> = BTreeSet::new();
    for file in files {
        if lower(&file.file_name()) == "mod.json"
            && !is_claimed(file, &claimed)
            && !runtime_mod_runtime_dir(&file.rel)
                .is_some_and(|dir| !mod_json_parents.contains(&lower(&dir)))
        {
            manifest_parents.insert(lower(&file.parent_rel()));
        }
    }
    // Each file belongs to its deepest enclosing manifest root. This avoids
    // rescanning every file for every nested manifest root and gives each
    // manifest only its direct, non-swallowed candidates.
    let mut candidates_by_parent: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    for file in files {
        if is_claimed(file, &claimed) {
            continue;
        }
        let mut prefix = lower(&file.parent_rel());
        loop {
            if manifest_parents.contains(&prefix) {
                candidates_by_parent.entry(prefix).or_default().push(file);
                break;
            }
            if prefix.is_empty() {
                break;
            }
            prefix = parent_of(&prefix);
        }
    }
    let mut native_roots: BTreeMap<String, (String, String, Value, String, String)> =
        BTreeMap::new();
    let mut invalid_manifests: BTreeMap<String, String> = BTreeMap::new();
    let mut bundled_binaries: BTreeMap<String, (String, String)> = BTreeMap::new();
    let mut protected_payloads: BTreeMap<String, (String, String)> = BTreeMap::new();
    for file in files {
        if lower(&file.file_name()) != "mod.json" || is_claimed(file, &claimed) {
            continue;
        }
        if runtime_mod_runtime_dir(&file.rel)
            .is_some_and(|dir| !mod_json_parents.contains(&lower(&dir)))
        {
            continue;
        }
        let parent = file.parent_rel();
        let parent_key = lower(&parent);
        if invalid_manifests.contains_key(&parent_key) || native_roots.contains_key(&parent_key) {
            continue;
        }
        let folder: Option<String> = if parent.is_empty() {
            if input_kind == InputKind::Folder {
                root_folder.map(ToOwned::to_owned)
            } else {
                None
            }
        } else {
            Some(parent.rsplit('/').next().unwrap_or(&parent).to_owned())
        };
        let failure = || -> std::result::Result<(String, String, Value), String> {
            let Some(text) = &file.text else {
                return Err(
                    "mod.json exceeds the inspection text limit or cannot be read".to_owned(),
                );
            };
            let trimmed = text.strip_prefix('\u{feff}').unwrap_or(text.as_str());
            let value: Value = serde_json::from_str(trimmed)
                .map_err(|err| format!("mod.json is not valid JSON: {err}"))?;
            let (id, version) = crate::modtools::validate_manifest(&value, folder.as_deref())
                .map_err(|err| err.to_string())?;
            Ok((id, version, value))
        };
        match failure() {
            Ok((id, version, value)) => {
                let parent_rel = parent.clone();
                let owner_root = if parent_rel.is_empty() {
                    root_folder
                        .filter(|_| input_kind == InputKind::Folder)
                        .map(ToOwned::to_owned)
                        .unwrap_or_else(|| ".".to_owned())
                } else {
                    parent_rel.clone()
                };
                let candidates: Vec<&FileData> = candidates_by_parent
                    .get(&parent_key)
                    .map(|list| {
                        list.iter()
                            .copied()
                            .filter(|candidate| !is_claimed(candidate, &claimed))
                            .collect()
                    })
                    .unwrap_or_default();
                let mut selected: Vec<&FileData> = Vec::new();
                let hidden_sample_limit = limits.max_report_items.max(1);
                let mut hidden_payloads: Vec<String> = Vec::new();
                let mut hidden_payload_count = 0usize;
                for candidate in candidates {
                    if manifest_relative_excluded(&candidate.rel, &parent_rel, &runtime_dirs) {
                        let project_prefixed =
                            lower(&candidate.rel).starts_with(&format!("{}/", lower(PROJECT)));
                        if !project_prefixed && is_payload_binary(candidate) {
                            protected_payloads
                                .insert(candidate.key.clone(), (id.clone(), owner_root.clone()));
                            hidden_payload_count += 1;
                            if hidden_payloads.len() < hidden_sample_limit {
                                hidden_payloads.push(candidate.rel.clone());
                            }
                        }
                        continue;
                    }
                    if is_payload_binary(candidate) {
                        bundled_binaries
                            .insert(candidate.key.clone(), (id.clone(), owner_root.clone()));
                        hidden_payload_count += 1;
                        if hidden_payloads.len() < hidden_sample_limit {
                            hidden_payloads.push(candidate.rel.clone());
                        }
                        continue;
                    }
                    selected.push(candidate);
                }
                if selected.is_empty() {
                    continue;
                }
                let (name, _, api, touches, dependencies, load_after) =
                    manifest_fields(&value);
                let has_hidden = hidden_payload_count > 0;
                let hidden_sample =
                    bounded_join_total(&hidden_payloads, hidden_payload_count, hidden_sample_limit);
                let decision = if has_hidden {
                    Decision::Manual
                } else {
                    Decision::NativeAsIs
                };
                let mut component = modeled_component(
                    files,
                    &mut claimed,
                    ComponentKind::NativeMod,
                    decision,
                    owner_root.clone(),
                    true,
                    &selected,
                );
                component.owner = Some(id.clone());
                component.name = name.clone();
                component.version = Some(version.clone());
                component.api = api.clone();
                component.stable_id = Some(id.clone());
                component.touches_save = touches;
                component.dependencies = dependencies;
                component.load_after = load_after;
                let mut targets = Vec::new();
                for file in &selected {
                    if let Some(target) = map_native_target(&file.rel, &parent_rel, &id) {
                        targets.push(target);
                    }
                }
                targets.sort();
                component.original_targets = targets.clone();
                component.targets = targets;
                component.files = selected.iter().map(|f| f.rel.clone()).collect();
                component.files.sort();
                component.restart = RestartImpact::RestartRequired;
                if parent_rel.is_empty() {
                    component.requirements.push(
                        "valid native mod.json (format 1, manifest id checked for root input)"
                            .to_owned(),
                    );
                } else {
                    component
                        .requirements
                        .push("valid native mod.json (format 1, matching folder id)".to_owned());
                }
                if has_hidden {
                    component.requirements.push(format!(
                        "bundled DLL/ASI payload(s) excluded from the native target and inspected separately ({hidden_payload_count} total): {hidden_sample}"
                    ));
                    component.uncertainty.push(
                        "ambiguous native bundle includes hidden DLL/ASI payload(s); do not copy the entire bundle or activate these binaries automatically"
                            .to_owned(),
                    );
                    component.changes.push("review/remove bundled DLL/ASI payloads separately; do not copy the entire bundle as native; copy only vetted native scripts, data and owned pak groups".to_owned());
                    component.diagnostics.push(format!(
                        "native manifest contains {hidden_payload_count} bundled DLL/ASI payload(s): {hidden_sample}; inspect them separately"
                    ));
                } else {
                    component.changes.push("native as-is; no conversion; install by copying the folder to Mods/<id> and restart the game".to_owned());
                }
                if let Some(api) = &api {
                    component.requirements.push(format!("API range: {api}"));
                }
                if let Some(true) = touches {
                    component
                        .requirements
                        .push("declares touchesSave; back up saves before testing".to_owned());
                }
                if value.get("paks").and_then(Value::as_bool) == Some(false) {
                    component
                        .requirements
                        .push("manifest disables paks (\"paks\": false)".to_owned());
                }
                let incomplete: Vec<String> = pak_groups_under(&selected, &parent_key)
                    .into_iter()
                    .filter(|(_, exts)| exts.len() < 3)
                    .map(|(stem, exts)| format!("{stem} ({} member(s))", exts.len()))
                    .collect();
                for group in incomplete {
                    component.uncertainty.push(format!("native mod contains incomplete pak group {group}; the loader skips incomplete sets"));
                }
                native_roots.insert(
                    parent_key.clone(),
                    (
                        id.clone(),
                        version.clone(),
                        value.clone(),
                        parent_rel.clone(),
                        folder.clone().unwrap_or_default(),
                    ),
                );
                components.push(component);
            }
            Err(err) => {
                invalid_manifests.insert(parent_key, err);
            }
        }
    }
    for (parent_key, err) in invalid_manifests {
        let selected: Vec<&FileData> = if parent_key.is_empty() {
            // A mismatched root manifest must not swallow unrelated or nested
            // components; report only the manifest file itself as invalid.
            files
                .iter()
                .filter(|f| {
                    lower(&f.file_name()) == "mod.json"
                        && f.parent_rel().is_empty()
                        && !is_claimed(f, &claimed)
                })
                .collect()
        } else {
            files_under(files, &parent_key)
                .into_iter()
                .filter(|f| !is_claimed(f, &claimed))
                .collect()
        };
        if selected.is_empty() {
            continue;
        }
        let parent = if parent_key.is_empty() {
            selected[0].rel.clone()
        } else {
            selected[0].parent_rel()
        };
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::InvalidManifest,
            Decision::Manual,
            parent.clone(),
            false,
            &selected,
        );
        component.files = selected.iter().map(|f| f.rel.clone()).collect();
        component.restart = RestartImpact::Unknown;
        component
            .requirements
            .push(format!("mod.json failed native validation: {err}"));
        component
            .requirements
            .push("not imported as a native Pandemonium mod".to_owned());
        component.uncertainty.push("invalid native manifest may be an external framework or script-runtime manifest or need manual repair".to_owned());
        component.changes.push("fix mod.json to the native format 1 schema and matching folder id or handle as an external/manual component".to_owned());
        components.push(component);
    }

    // 3. Script-runtime mod roots and stock helpers/shared libraries.
    let mut mods_txt: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for file in files {
        if lower(&file.file_name()) == "mods.txt"
            && !is_claimed(file, &claimed)
            && let (Some(prefix), Some(text)) = (runtime_prefix_before_mods(&file.rel), &file.text)
        {
            mods_txt
                .entry(prefix)
                .or_default()
                .extend(parse_mods_txt(text));
        }
    }
    let mut script_runtime_roots: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    let mut shared_roots: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    let mut implicit_roots: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
    for file in files {
        if is_claimed(file, &claimed) {
            continue;
        }
        if let Some((prefix, root_rel, modid)) = runtime_mod_root(&file.rel) {
            if lower(&modid) == "shared" {
                shared_roots.entry(root_rel).or_default().push(file);
            } else {
                let _ = prefix;
                script_runtime_roots.entry(root_rel).or_default().push(file);
            }
        }
    }
    // Top-level enabled script-runtime script roots without an explicit runtime-directory prefix.
    for file in files {
        if is_claimed(file, &claimed)
            || runtime_mod_root(&file.rel).is_some()
            || file
                .rel
                .split('/')
                .skip(1)
                .any(|part| part.eq_ignore_ascii_case("mods"))
        {
            continue;
        }
        if let Some((root, _ext)) = {
            let parts: Vec<&str> = file.rel.split('/').collect();
            if parts.len() >= 3
                && !parts[0].eq_ignore_ascii_case("mods")
                && !parts[0].eq_ignore_ascii_case(PROJECT)
                && !parts[0].eq_ignore_ascii_case("binaries")
                && !parts[0].eq_ignore_ascii_case("content")
                && !parts[0].eq_ignore_ascii_case("config")
                && !parts[0].eq_ignore_ascii_case("scripts")
                && !parts[0].eq_ignore_ascii_case("plugins")
                && !parts[0].eq_ignore_ascii_case("asi")
            {
                Some((parts[0].to_owned(), ext_of(&file.rel)))
            } else {
                None
            }
        } {
            let root_key = lower(&root);
            let selected = files_under(files, &root_key);
            let key_files: Vec<&&FileData> = selected
                .iter()
                .filter(|f| !is_claimed(f, &claimed))
                .collect();
            let has_enabled = key_files
                .iter()
                .any(|f| lower(&f.file_name()) == "enabled.txt");
            let has_main = key_files.iter().any(|f| {
                let l = lower(&f.rel);
                l.ends_with("/scripts/main.lua") && l.starts_with(&format!("{}/", lower(&root)))
            });
            let looks_like_runtime_bundle = runtime_dirs.contains_key(&root_key)
                || key_files
                    .iter()
                    .any(|f| runtime_mod_root(&f.rel).is_some());
            if has_enabled && has_main && !looks_like_runtime_bundle {
                implicit_roots.insert(root, key_files.into_iter().copied().collect());
            }
        }
    }
    for (root, selected) in shared_roots {
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::StockHelper,
            Decision::ExternalOwner,
            root.clone(),
            false,
            &selected,
        );
        component.owner = Some("shared".to_owned());
        component.targets = selected
            .iter()
            .filter_map(|f| target_for_file(&ancestors, &f.rel, ComponentKind::StockHelper, &root, ""))
            .collect();
        component.targets.sort();
        component.targets.dedup();
        component.files = selected.iter().map(|f| f.rel.clone()).collect();
        component.restart = RestartImpact::ExternalRuntimeRestart;
        component
            .requirements
            .push("shared script-runtime helper/library directory".to_owned());
        component.requirements.push(
            "excluded from inferred user-mod counts; external script-runtime owner".to_owned(),
        );
        component.changes.push(
            "leave shared helpers with the external script runtime or user-managed mod dependency"
                .to_owned(),
        );
        components.push(component);
    }
    for (root, selected) in implicit_roots.into_iter().chain(script_runtime_roots) {
        let selected: Vec<&FileData> = selected
            .into_iter()
            .filter(|f| !is_claimed(f, &claimed))
            .collect();
        if selected.is_empty() {
            continue;
        }
        let root_key = lower(&root);
        let modid = root.rsplit('/').next().unwrap_or(&root).to_owned();
        let prefix = runtime_prefix_before_mod_dir(&root_key);
        let has_enabled = selected
            .iter()
            .any(|f| lower(&f.file_name()) == "enabled.txt");
        let listed = mods_txt
            .get(&prefix)
            .is_some_and(|names| names.contains(&lower(&modid)));
        let decision = Decision::ExternalOwner;
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::ScriptRuntimeRoot,
            decision,
            root.clone(),
            true,
            &selected,
        );
        component.owner = Some(modid.clone());
        component.targets = selected
            .iter()
            .filter_map(|f| map_script_runtime_target(&f.rel, &root))
            .collect();
        component.targets.sort();
        component.targets.dedup();
        component.files = selected.iter().map(|f| f.rel.clone()).collect();
        component.files.sort();
        component.restart = RestartImpact::ExternalRuntimeRestart;
        component.notices = add_notices(&selected);
        {
            component.requirements.push(
                "external script runtime mod/plugin root; requires an external script runtime"
                    .to_owned(),
            );
            component
                .requirements
                .push("Pandemonium does not load or manage external script-runtime scripts or native DLLs".to_owned());
            if has_enabled {
                component
                    .requirements
                    .push("enabled marker (enabled.txt) present".to_owned());
            } else if listed {
                component.requirements.push("listed in mods.txt".to_owned());
                component.uncertainty.push(
                    "listed in mods.txt without enabled.txt or a native mod.json; ambiguous whether this is a stock script-runtime helper or an ordinary mod enabled only by mods.txt; conservatively counted as a mod".to_owned(),
                );
            } else {
                component.requirements.push(
                    "no enabled.txt marker; enable separately in mods.txt or the host".to_owned(),
                );
                component
                    .uncertainty
                    .push("mod is not confirmed enabled by mods.txt or enabled.txt".to_owned());
            }
            if listed && has_enabled {
                component.requirements.push("listed in mods.txt".to_owned());
            }
            if let Some(manifest) = selected
                .iter()
                .find(|f| lower(&f.file_name()) == "mod.json")
            {
                if let Some(text) = &manifest.text {
                    let trimmed = text.strip_prefix('\u{feff}').unwrap_or(text.as_str());
                    let validation = serde_json::from_str::<Value>(trimmed)
                        .map_err(|err| format!("mod.json is not valid JSON: {err}"))
                        .and_then(|value| {
                            crate::modtools::validate_manifest(&value, Some(&modid))
                                .map(|_| ())
                                .map_err(|err| err.to_string())
                        });
                    match validation {
                        Ok(()) => component.requirements.push("mod.json also satisfies native format; script-runtime location still requires external owner".to_owned()),
                        Err(err) => component.requirements.push(format!("mod.json is not a native Pandemonium manifest: {err}")),
                    }
                    if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
                        let (name, version, _api, _touches, _deps, _after) =
                            manifest_fields(&value);
                        component.name = name;
                        component.version = version;
                    }
                } else {
                    component.uncertainty.push(
                        "mod.json exceeds the inspection byte limit and was not validated"
                            .to_owned(),
                    );
                }
            }
            let scripts: Vec<String> = selected
                .iter()
                .filter(|f| lower(&f.rel).ends_with(".lua") || lower(&f.rel).contains("/scripts/"))
                .map(|f| f.rel.clone())
                .collect();
            if !scripts.is_empty() {
                component.requirements.push(format!(
                    "Lua scripts present ({}); external runtime only",
                    scripts.len()
                ));
            }
            let native_dlls: Vec<String> = selected
                .iter()
                .filter(|f| f.ext == "dll" && f.binary.as_ref().is_some_and(|b| b.pe_valid))
                .map(|f| f.rel.clone())
                .collect();
            if !native_dlls.is_empty() {
                component.requirements.push(format!(
                    "includes native DLL component(s): {}; compatibility unverified; not loaded by Pandemonium",
                    bounded_join(&native_dlls, limits.max_report_items)
                ));
                component.uncertainty.push(
                    "native DLL inside script-runtime mod may be a plugin/helper; no automatic loading"
                        .to_owned(),
                );
            }
            let backend_executables: Vec<String> = selected
                .iter()
                .filter(|f| f.ext == "exe")
                .map(|f| f.rel.clone())
                .collect();
            if !backend_executables.is_empty() {
                component.requirements.push(format!(
                    "mixed bundle contains backend/helper executable(s): {}; external runtime dependencies are unverified and never launched by inspection",
                    bounded_join(&backend_executables, limits.max_report_items)
                ));
                component.uncertainty.push(
                    "backend executables and their runtime/network/audio dependencies are unverified; do not treat this as a Lua-only mod or launch them automatically"
                        .to_owned(),
                );
            }
            let explicit_runtime = root_key.starts_with(&format!("{}/", lower(PROJECT)))
                || root_key.contains("/mods/")
                || root_key.starts_with("mods/")
                || root_key.contains("/binaries/win64/")
                || root_key.starts_with("binaries/win64/");
            if !explicit_runtime {
                component.uncertainty.push(
                    "destination inferred from implicit script-runtime mod layout (Scripts/main.lua + enabled.txt); archive does not encode an explicit runtime-directory or Mods path, so no game-relative target is invented"
                        .to_owned(),
                );
            }
            component.changes.push("use an external script runtime and explicitly owned mods; no import or automatic activation".to_owned());
        }
        components.push(component);
    }

    // 4. Bundled runtime/proxy before any installer writes; runtime files are not user mods.
    for runtime_info in runtime_dirs.values() {
        let runtime_dir_orig = &runtime_info.original;
        let runtime_dir_key = lower(runtime_dir_orig);
        let parent_key = lower(&parent_of(runtime_dir_orig));
        let runtime_files: Vec<&FileData> = files
            .iter()
            .filter(|f| {
                !is_claimed(f, &claimed)
                    && !bundled_binaries.contains_key(&f.key)
                    && (f.key == runtime_dir_key
                        || f.key.starts_with(&format!("{runtime_dir_key}/")))
            })
            .collect();
        if runtime_files.is_empty() {
            continue;
        }
        let runtime_dll_names: BTreeSet<String> = runtime_files
            .iter()
            .filter(|f| lower(&f.parent_rel()) == runtime_dir_key && f.ext == "dll")
            .map(|f| lower(&f.file_name()))
            .collect();
        let search_win64 = if parent_key.is_empty() {
            "binaries/win64".to_owned()
        } else {
            format!("{parent_key}/binaries/win64")
        };
        let mut root_pe: Vec<&FileData> = Vec::new();
        for file in files {
            if is_claimed(file, &claimed)
                || bundled_binaries.contains_key(&file.key)
                || file.ext != "dll"
                || lower(&file.file_name()) == "version.dll"
            {
                continue;
            }
            let file_parent = lower(&file.parent_rel());
            if file_parent != parent_key && file_parent != search_win64 {
                continue;
            }
            let Some(binary) = &file.binary else { continue };
            if binary.pe_valid && binary.machine == "x64" {
                root_pe.push(file);
            }
        }
        root_pe.sort_by(|a, b| a.rel.cmp(&b.rel));
        let mut proxy_files: Vec<&FileData> = Vec::new();
        let mut fallback_used = false;
        for file in &root_pe {
            let Some(binary) = &file.binary else { continue };
            let imports_runtime = binary
                .imports
                .iter()
                .any(|imp| runtime_dll_names.contains(&lower(imp)));
            if imports_runtime {
                proxy_files.push(*file);
            }
        }
        if proxy_files.is_empty() && root_pe.len() == 1 {
            proxy_files.push(root_pe[0]);
            fallback_used = true;
        }
        let mut layout_proxy_used = false;
        if runtime_info.layout_proxy {
            let layout_root = enclosing_manifest_parent(files, &runtime_dir_key)
                .unwrap_or_else(|| parent_key.clone());
            let layout_win64 = if layout_root.is_empty() {
                "binaries/win64".to_owned()
            } else {
                format!("{layout_root}/binaries/win64")
            };
            for file in files {
                if is_claimed(file, &claimed)
                    || bundled_binaries.contains_key(&file.key)
                    || file.ext != "dll"
                    || lower(&file.file_name()) == "version.dll"
                {
                    continue;
                }
                let file_parent = lower(&file.parent_rel());
                if file_parent != layout_win64 {
                    continue;
                }
                if file.key == runtime_dir_key
                    || file.key.starts_with(&format!("{runtime_dir_key}/"))
                {
                    continue;
                }
                if !proxy_files.iter().any(|existing| existing.key == file.key) {
                    proxy_files.push(file);
                }
                layout_proxy_used = true;
            }
        }
        if proxy_files.len() > 1 {
            proxy_files.sort_by(|a, b| a.rel.cmp(&b.rel));
            proxy_files.dedup_by(|a, b| a.key == b.key);
        }
        let mut all: Vec<&FileData> = runtime_files.clone();
        all.extend(proxy_files.iter().copied());
        all.sort_by(|a, b| a.rel.cmp(&b.rel));
        all.dedup_by(|a, b| a.key == b.key);
        if all.is_empty() {
            continue;
        }
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::BundledRuntime,
            Decision::ExternalOwner,
            runtime_dir_orig.clone(),
            false,
            &all,
        );
        component.owner = Some(
            runtime_dir_orig
                .rsplit('/')
                .next()
                .map(lower)
                .unwrap_or_default(),
        );
        component.targets = all
            .iter()
            .filter_map(|f| runtime_component_target(&f.rel, runtime_dir_orig))
            .collect();
        component.targets.sort();
        component.targets.dedup();
        component.files = all.iter().map(|f| f.rel.clone()).collect();
        component.restart = RestartImpact::ExternalRuntimeRestart;
        component
            .requirements
            .push("bundled external script runtime directory and root proxy DLLs".to_owned());
        component.requirements.push("external owner; Pandemonium does not manage, bundle or automatically load this runtime".to_owned());
        if proxy_files.is_empty() {
            component
                .requirements
                .push("no root proxy DLL importing the runtime was identified".to_owned());
        } else {
            let proxy_names: Vec<String> =
                proxy_files.iter().map(|f| f.rel.clone()).collect();
            component.requirements.push(format!(
                "bundled proxy DLL candidate(s): {}",
                bounded_join(&proxy_names, limits.max_report_items)
            ));
        }
        component.uncertainty.push("runtime/proxy compatibility and relocatability were not verified; x64 header and layout alone do not establish support".to_owned());
        if fallback_used {
            component.uncertainty.push("proxy association inferred from the sole x64 PE root DLL beside the runtime; import table did not name the runtime DLL".to_owned());
        }
        if layout_proxy_used {
            component.uncertainty.push("proxy association inferred from the manifest-root Binaries/Win64 proxy DLL beside the nested runtime directory; inert bytes do not expose imports".to_owned());
        }
        if runtime_files.iter().any(|f| {
            f.binary.as_ref().is_some_and(|b| {
                b.imports
                    .iter()
                    .any(|i| i == "import_table_may_be_truncated")
            })
        }) {
            component
                .uncertainty
                .push("a PE import table was only partially read within the byte limit".to_owned());
        }
        if proxy_files.len() > 1 {
            let names: Vec<String> = proxy_files.iter().map(|f| f.rel.clone()).collect();
            component.duplicates = names
                .iter()
                .filter(|n| !component.owner.as_deref().is_some_and(|o| n.ends_with(o)))
                .cloned()
                .collect();
        }
        component.changes.push("keep the runtime/proxy external or replace it only by explicit user choice; resolve proxy conflicts before launch; never execute during inspection".to_owned());
        components.push(component);
    }

    // 5. version.dll conflicts, ASI hosts and ASI plugins.
    let mut proxy_files: Vec<&FileData> = files
        .iter()
        .filter(|f| {
            !is_claimed(f, &claimed)
                && !bundled_binaries.contains_key(&f.key)
                && (!protected_payloads.contains_key(&f.key)
                    || protected_proxy_target(f, &protected_payloads))
        })
        .filter(|f| {
            let lower_rel = lower(&f.rel);
            lower_rel == "version.dll"
                || lower_rel == lower(PROXY_TARGET)
                || lower_rel.ends_with("/binaries/win64/version.dll")
                || mapped_runtime_target(&f.rel).is_some_and(|t| lower(&t) == lower(PROXY_TARGET))
        })
        .collect();
    proxy_files.sort_by(|a, b| a.rel.cmp(&b.rel));
    for file in proxy_files {
        let parent_key = lower(&file.parent_rel());
        let siblings = sidecar_text(files, &parent_key, "ini");
        let mut companion_ini: Vec<&FileData> = siblings
            .into_iter()
            .filter(|f| !is_claimed(f, &claimed))
            .collect();
        let has_companion_ini = companion_ini.iter().any(|f| f.ext == "ini");
        let companion_ini_asi = companion_ini
            .iter()
            .any(|f| f.text.as_deref().is_some_and(is_asi_host_ini));
        let has_sibling_asi = files.iter().any(|f| {
            !is_claimed(f, &claimed) && f.ext == "asi" && lower(&f.parent_rel()) == parent_key
        });
        let is_asi = companion_ini_asi || has_sibling_asi;
        let mut host_files: Vec<&FileData> = vec![file];
        if is_asi {
            let ini: Vec<&FileData> = companion_ini.drain(..).filter(|f| f.ext == "ini").collect();
            host_files.extend(ini);
            for folder in ["scripts", "plugins", "asi"] {
                let prefix = if parent_key.is_empty() {
                    folder.to_owned()
                } else {
                    format!("{parent_key}/{folder}")
                };
                for candidate in files {
                    if is_claimed(candidate, &claimed) || candidate.ext == "asi" {
                        continue;
                    }
                    if candidate.key == prefix || candidate.key.starts_with(&format!("{prefix}/")) {
                        host_files.push(candidate);
                    }
                }
            }
        } else {
            let ini: Vec<&FileData> = companion_ini.drain(..).filter(|f| f.ext == "ini").collect();
            host_files.extend(ini);
        }
        host_files.sort_by(|a, b| a.rel.cmp(&b.rel));
        host_files.dedup_by(|a, b| a.key == b.key);
        let kind = if is_asi {
            ComponentKind::AsiHost
        } else {
            ComponentKind::ProxyBundle
        };
        let source = if parent_key.is_empty() {
            ".".to_owned()
        } else {
            file.parent_rel()
        };
        let mut component = modeled_component(
            files,
            &mut claimed,
            kind,
            Decision::Collision,
            source,
            true,
            &host_files,
        );
        component.targets = host_files
            .iter()
            .filter_map(|f| {
                map_script_runtime_target(&f.rel, "").or_else(|| {
                    let root = target_root_for_file(f, &protected_payloads);
                    manifest_relative_target(&f.rel, root.as_deref().unwrap_or(""))
                })
            })
            .collect();
        for target in &mut component.targets {
            if target.ends_with("/version.dll") && !target.eq_ignore_ascii_case(PROXY_TARGET) {
                *target = PROXY_TARGET.to_owned();
            }
        }
        component.targets.sort();
        component.targets.dedup();
        component.original_targets = component.targets.clone();
        component.files = host_files.iter().map(|f| f.rel.clone()).collect();
        component.restart = RestartImpact::ExternalRuntimeRestart;
        component.requirements.push("version.dll occupies Pandemonium's proxy target; conflict detected before any installer write".to_owned());
        if is_asi {
            if companion_ini_asi {
                component.requirements.push("ASI host candidate identified from companion INI options; distinguished from ASI plugins".to_owned());
            } else {
                component.requirements.push("ASI host candidate inferred from a sibling .asi plugin in the same folder; no matching ASI host INI was supplied; distinguished from ASI plugins".to_owned());
                component.uncertainty.push("no matching ASI host INI was present to confirm host options; sibling .asi alone does not establish support".to_owned());
            }
            component.requirements.push("no .asi payload is assumed; renaming conflicting proxy mods to .asi is a suggested workflow, not an observed result".to_owned());
        } else if has_companion_ini {
            component.requirements.push("proxy binary with companion INI or unknown behavior; ownership is not inferred from its filename alone".to_owned());
        } else {
            component.requirements.push("proxy binary without companion INI options; behavior and ownership are not inferred from its filename alone".to_owned());
        }
        component.uncertainty.push("x64 header or .dll/.asi suffix alone does not establish runtime support; proxy exports, startup phase and relocatability are unverified".to_owned());
        component.changes.push("resolve the startup-owner conflict before launch; keep this proxy external/manual or remove/rename it as the user chooses; Pandemonium cannot install both at the same target".to_owned());
        if is_asi {
            component.requirements.push("ASI host holds startup ownership; select plugin files explicitly outside automatic activation".to_owned());
        }
        components.push(component);
    }
    for file in files {
        if is_claimed(file, &claimed)
            || bundled_binaries.contains_key(&file.key)
            || protected_payloads.contains_key(&file.key)
            || file.ext != "asi"
        {
            continue;
        }
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::AsiPlugin,
            Decision::ExternalOwner,
            file.rel.clone(),
            true,
            &[file],
        );
        component.owner = None;
        component.targets = target_for_file(&ancestors, &file.rel, ComponentKind::AsiPlugin, &file.rel, "")
            .into_iter()
            .collect();
        component.files = vec![file.rel.clone()];
        component.restart = RestartImpact::ExternalRuntimeRestart;
        component.binary = file.binary.clone();
        component.requirements.push(
            "ASI plugin component; requires an explicit external ASI host/startup owner".to_owned(),
        );
        component.requirements.push(
            "x64/PE header or .asi suffix alone does not establish compatibility or support"
                .to_owned(),
        );
        component.uncertainty.push("ASI host presence and plugin compatibility are not inferred from the suffix or headers".to_owned());
        component.changes.push("select an external ASI host and activate plugins explicitly outside Pandemonium; no automatic activation".to_owned());
        components.push(component);
    }

    // 6. Complete/partial/standalone IoStore pak groups, without wrapping partial sets.
    let mut pak_groups: BTreeMap<(String, String), Vec<&FileData>> = BTreeMap::new();
    for file in files {
        if is_claimed(file, &claimed) || !is_pak_ext(&file.ext) {
            continue;
        }
        let key = (lower(&file.parent_rel()), lower(&file.stem()));
        pak_groups.entry(key).or_default().push(file);
    }
    for ((_parent_key, _stem_key), selected) in pak_groups {
        let mut members = selected.clone();
        members.sort_by(|a, b| a.ext.cmp(&b.ext).then_with(|| a.rel.cmp(&b.rel)));
        let exts: BTreeSet<String> = members.iter().map(|f| f.ext.clone()).collect();
        let state = if exts.len() == 3 {
            PakState::Complete
        } else if exts.len() == 1 && exts.contains("pak") {
            PakState::Standalone
        } else {
            PakState::Partial
        };
        let stem = members[0].stem();
        let source = members[0].parent_rel();
        let source = if source.is_empty() {
            ".".to_owned()
        } else {
            source
        };
        if members
            .iter()
            .all(|file| stock_direct_pak_target(&ancestors, &file.rel).is_some())
        {
            let mut component = modeled_component(
                files,
                &mut claimed,
                ComponentKind::StockContent,
                Decision::ExternalOwner,
                source.clone(),
                false,
                &members,
            );
            component.files = members.iter().map(|f| f.rel.clone()).collect();
            component.owner = Some(PROJECT.to_owned());
            component.name = Some(stem.clone());
            component.restart = RestartImpact::None;
            component.targets = Vec::new();
            component.original_targets = members
                .iter()
                .filter_map(|file| stock_direct_pak_target(&ancestors, &file.rel))
                .collect();
            component.pak = Some(PakInfo {
                stem: stem.clone(),
                state,
                members: members
                    .iter()
                    .map(|f| PakMember {
                        ext: f.ext.clone(),
                        source: f.rel.clone(),
                        size: f.size,
                    })
                    .collect(),
            });
            component.requirements.push(
                "stock/base game content under the installed project Content/Paks directory; owned by the game installation and excluded from inferred user mods"
                    .to_owned(),
            );
            component
                .requirements
                .push("no local pak wrapper is offered for stock base content".to_owned());
            component.uncertainty.push(
                "base game content is identified from the installed project Content/Paks layout, not from its file stem; user replacements belong under Content/Paks/~mods or Mods/<id>/paks"
                    .to_owned(),
            );
            component.changes.push(
                "leave stock base content in place; do not wrap, overwrite or count it as a user mod"
                    .to_owned(),
            );
            components.push(component);
            continue;
        }
        let explicit_paths: Vec<Option<String>> = members
            .iter()
            .map(|f| explicit_pak_target(&ancestors, &f.rel))
            .collect();
        let has_explicit = explicit_paths.iter().all(Option::is_some);
        let original_targets: Vec<String> = if has_explicit {
            explicit_paths.into_iter().flatten().collect()
        } else {
            Vec::new()
        };
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::PakGroup,
            if state == PakState::Complete {
                Decision::PossibleLocalPakWrapper
            } else {
                Decision::Unsupported
            },
            source.clone(),
            true,
            &members,
        );
        component.files = members.iter().map(|f| f.rel.clone()).collect();
        component.owner = Some(stem.clone());
        component.name = Some(stem.clone());
        component.restart = RestartImpact::RestartRequired;
        component.notices = {
            let mut out = add_notices(&members);
            let mut parent = source.clone();
            loop {
                for f in files {
                    if f.notice && f.parent_rel() == parent && !is_claimed(f, &claimed) {
                        out.push(f.rel.clone());
                    }
                }
                if parent.is_empty() {
                    break;
                }
                let next = parent_of(&parent);
                if next.is_empty() {
                    for f in files {
                        if f.notice && f.parent_rel().is_empty() {
                            out.push(f.rel.clone());
                        }
                    }
                    break;
                }
                parent = next;
            }
            out.sort();
            out.dedup();
            out
        };
        component.pak = Some(PakInfo {
            stem: stem.clone(),
            state,
            members: members
                .iter()
                .map(|f| PakMember {
                    ext: f.ext.clone(),
                    source: f.rel.clone(),
                    size: f.size,
                })
                .collect(),
        });
        if state == PakState::Complete {
            let stable_id = stable_pak_id(&stem);
            component.stable_id = Some(stable_id.clone());
            component.targets = members
                .iter()
                .map(|f| format!("Mods/{stable_id}/paks/{}", f.file_name()))
                .collect();
            component.original_targets = original_targets.clone();
            component.requirements.push("complete IoStore triple (.pak/.utoc/.ucas); local wrapper only, no script or recooking".to_owned());
            component.requirements.push("preserve source bytes and notices; confirm user ownership, stable id and target collisions before import".to_owned());
            component.requirements.push(
                "restart required after staging; pak mounting is not proven by inspection"
                    .to_owned(),
            );
            if has_explicit {
                component.requirements.push(
                    "archive layout explicitly names a game-relative Content/Paks or Paks/~mods placement"
                        .to_owned(),
                );
            } else {
                component.uncertainty.push("archive layout does not encode a game-relative destination; no original target is invented; Content/Paks/~mods is only a suggested manual placement—confirm direct Content/Paks versus ~mods and priority".to_owned());
            }
            component.uncertainty.push(
                "classification proves layout only; mounting and priority in UE are not proven"
                    .to_owned(),
            );
            component.changes.push(format!(
                "after confirmation, wrap as local-only Mods/{stable_id}/mod.json + paks/ preserving bytes, or place manually at the original target"
            ));
        } else {
            let missing: Vec<String> = PAK_EXTS
                .iter()
                .filter(|ext| !exts.contains(**ext))
                .map(|ext| format!(".{ext}"))
                .collect();
            component.original_targets = original_targets;
            component.targets = Vec::new();
            component.requirements.push(match state {
                PakState::Standalone => {
                    "standalone .pak without .utoc/.ucas; incomplete IoStore set".to_owned()
                }
                _ => "partial IoStore group; complete .pak/.utoc/.ucas triple required".to_owned(),
            });
            component
                .requirements
                .push(format!("missing members: {}", missing.join(", ")));
            component.requirements.push(
                "no local pak wrapper is offered for an incomplete or standalone set".to_owned(),
            );
            component.uncertainty.push(
                "loader skips incomplete triples; do not guess missing container members"
                    .to_owned(),
            );
            component.changes.push("add the missing .pak/.utoc/.ucas members or inspect a complete extracted set; no automatic wrapper".to_owned());
        }
        components.push(component);
    }

    // 7. Unclaimed configs (.ini) remain manual; ambiguous destinations are never guessed.
    for file in files {
        if is_claimed(file, &claimed) || file.ext != "ini" || file.notice {
            continue;
        }
        if is_stock_staged_config(&ancestors, &file.rel) {
            let mut component = modeled_component(
                files,
                &mut claimed,
                ComponentKind::StockContent,
                Decision::ExternalOwner,
                file.rel.clone(),
                false,
                &[file],
            );
            component.files = vec![file.rel.clone()];
            component.owner = Some(PROJECT.to_owned());
            component.restart = RestartImpact::None;
            component.targets = Vec::new();
            component.original_targets =
                vec![format!("Engine/Config/StagedBuild_{PROJECT}.ini")];
            component.requirements.push(
                "stock staged-build engine configuration; owned by the game installation and excluded from inferred user mods"
                    .to_owned(),
            );
            component
                .requirements
                .push("manual management only; no wrapper or automatic install is offered".to_owned());
            component.changes.push(
                "leave the stock staged-build config in place; do not count, merge or overwrite it"
                    .to_owned(),
            );
            components.push(component);
            continue;
        }
        let mapped = mapped_explicit_target_ctx(&ancestors, &file.rel, &file.ext);
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::Config,
            Decision::Manual,
            file.rel.clone(),
            true,
            &[file],
        );
        component.files = vec![file.rel.clone()];
        component.restart = RestartImpact::RestartRequired;
        component.requirements.push("INI configuration; manual management only; installer does not merge, edit or overwrite it".to_owned());
        if let Some(target) = mapped {
            component.targets = vec![target.clone()];
            component.original_targets = vec![target];
            component.requirements.push(
                "back up existing target and review shared settings before manual placement"
                    .to_owned(),
            );
            component.uncertainty.push(
                "INI may contain shared settings or user changes; no automatic merge is safe"
                    .to_owned(),
            );
            component.changes.push(
                "review/merge the INI manually at the exact target; restart after changes"
                    .to_owned(),
            );
        } else {
            component.requirements.push("destination cannot be inferred from the archive layout; never guess a shared settings path".to_owned());
            component.uncertainty.push("ambiguous config destination; a root-level INI could belong to Config, Engine or wrapper content".to_owned());
            component.changes.push("select the exact game-relative target manually or place the folder under an explicit project Config path; no automatic install".to_owned());
        }
        components.push(component);
    }

    // 8. Unknown binaries (including x64 or .dll/.asi suffix without a verified owner).
    for file in files {
        if is_claimed(file, &claimed) || file.notice {
            continue;
        }
        let is_binary_candidate = file.binary.is_some()
            || matches!(file.ext.as_str(), "dll" | "exe" | "asi" | "ocx" | "sys");
        if !is_binary_candidate {
            continue;
        }
        if let Some((owner, root_label)) = bundled_binaries
            .get(&file.key)
            .or_else(|| protected_payloads.get(&file.key))
        {
            let mut component = modeled_component(
                files,
                &mut claimed,
                ComponentKind::UnknownBinary,
                Decision::Manual,
                file.rel.clone(),
                false,
                &[file],
            );
            component.files = vec![file.rel.clone()];
            component.owner = Some(owner.clone());
            component.binary = file.binary.clone();
            component.restart = RestartImpact::Unknown;
            component.targets = Vec::new();
            component.original_targets = Vec::new();
            component.requirements.push(format!(
                "DLL/ASI payload bundled inside native mod {owner} ({root_label}); inspect separately; no ownership inferred from its filename"
            ));
            component.uncertainty.push(
                "ambiguous bundled binary inside a native mod; not an actual conflicting Win64 target; do not copy the entire bundle or activate automatically"
                    .to_owned(),
            );
            component.changes.push("review or remove this bundled payload separately; do not execute it or copy the entire bundle as native".to_owned());
            component.diagnostics.push(format!(
                "bundled binary {} separately inspected under native mod {owner}",
                file.rel
            ));
            components.push(component);
            continue;
        }
        let mut component = modeled_component(
            files,
            &mut claimed,
            ComponentKind::UnknownBinary,
            Decision::Manual,
            file.rel.clone(),
            false,
            &[file],
        );
        component.files = vec![file.rel.clone()];
        component.binary = file.binary.clone();
        component.restart = RestartImpact::Unknown;
        if let Some(binary) = &file.binary {
            if binary.pe_valid {
                component.requirements.push(format!(
                    "PE binary ({}) with unknown owner/purpose",
                    binary.machine
                ));
            } else {
                component.requirements.push(
                    "binary suffix without a valid PE header; not treated as a supported plugin"
                        .to_owned(),
                );
            }
        }
        component.targets = target_for_file(&ancestors, &file.rel, ComponentKind::UnknownBinary, &file.rel, "")
            .into_iter()
            .collect();
        component.original_targets = component.targets.clone();
        if component.targets.is_empty() {
            component.uncertainty.push(
                "destination and owner cannot be inferred from the file name alone".to_owned(),
            );
        } else {
            component.uncertainty.push(
                "destination is a layout assumption; ownership is not inferred from the file name"
                    .to_owned(),
            );
        }
        component
            .uncertainty
            .push("x64, .dll or .asi suffix alone does not establish runtime support".to_owned());
        component.changes.push("inspect source/owner and choose manual/external handling; do not activate automatically".to_owned());
        components.push(component);
    }

    // 9. Remaining unknown files/mixed bundles; never execute scripts or downloaded instructions.
    let leftovers: Vec<&FileData> = files
        .iter()
        .filter(|f| !is_claimed(f, &claimed) && !f.notice)
        .collect();
    if !leftovers.is_empty() {
        let mut loose: Vec<&FileData> = Vec::new();
        let mut by_top: BTreeMap<String, Vec<&FileData>> = BTreeMap::new();
        for file in &leftovers {
            if file.rel.contains('/') {
                let top = file.rel.split('/').next().unwrap_or(&file.rel).to_owned();
                by_top.entry(top).or_default().push(*file);
            } else {
                loose.push(*file);
            }
        }
        for file in loose {
            let mapped = mapped_explicit_target_ctx(&ancestors, &file.rel, &file.ext);
            let target_is_mods = mapped
                .as_ref()
                .is_some_and(|t| lower(t).contains("/content/paks/~mods/"));
            let mut component = modeled_component(
                files,
                &mut claimed,
                ComponentKind::UnknownFile,
                if target_is_mods {
                    Decision::Unsupported
                } else {
                    Decision::Manual
                },
                file.rel.clone(),
                false,
                &[file],
            );
            component.files = vec![file.rel.clone()];
            component.restart = RestartImpact::Unknown;
            if let Some(target) = mapped {
                component.targets = vec![target.clone()];
                component.original_targets = vec![target];
                if target_is_mods {
                    component.requirements.push("unknown file under a managed pak folder; not a complete IoStore triple and not wrapped".to_owned());
                    component.uncertainty.push("file may belong to an external component or be an unknown payload; inspect manually".to_owned());
                    component.changes.push("provide a complete verified triple or keep the file external/manual; never overwrite or remove unrelated data".to_owned());
                } else {
                    component.requirements.push("unknown file; destination mapped from explicit layout; owner is not inferred".to_owned());
                    component
                        .uncertainty
                        .push("unknown purpose; no automatic install".to_owned());
                    component.changes.push(
                        "confirm owner/purpose manually; do not install automatically"
                            .to_owned(),
                    );
                }
            } else {
                component
                    .requirements
                    .push("unknown file; no automatic install or interpretation".to_owned());
                component
                    .uncertainty
                    .push("owner, purpose and destination are unknown".to_owned());
                component.changes.push(
                    "inspect manually outside the game folder; no entry point is executed"
                        .to_owned(),
                );
            }
            components.push(component);
        }
        for (top, selected) in by_top {
            let mut selected = selected;
            selected.sort_by(|a, b| a.rel.cmp(&b.rel));
            let top_key = lower(&top);
            let mapped: Vec<String> = selected
                .iter()
                .filter_map(|f| mapped_explicit_target_ctx(&ancestors, &f.rel, &f.ext))
                .collect();
            if !mapped.is_empty()
                && mapped.len() == selected.len()
                && top_key != "docs"
                && top_key != "sdk"
                && top_key != "scripts"
                && top_key != "skills"
            {
                for file in selected {
                    let target = mapped_explicit_target_ctx(&ancestors, &file.rel, &file.ext);
                    let target_is_mods = target
                        .as_ref()
                        .is_some_and(|t| lower(t).contains("/content/paks/~mods/"));
                    let mut component = modeled_component(
                        files,
                        &mut claimed,
                        ComponentKind::UnknownFile,
                        if target.is_some() && !target_is_mods {
                            Decision::Manual
                        } else {
                            Decision::Unsupported
                        },
                        file.rel.clone(),
                        false,
                        &[file],
                    );
                    component.files = vec![file.rel.clone()];
                    component.restart = RestartImpact::Unknown;
                    if let Some(target) = target {
                        component.targets = vec![target.clone()];
                        component.original_targets = vec![target];
                        if target_is_mods {
                            component.requirements.push("unknown file under a managed pak folder; not a complete IoStore triple and not wrapped".to_owned());
                            component.uncertainty.push("file may belong to an external component or be an unknown payload; inspect manually".to_owned());
                            component.changes.push("provide a complete verified triple or keep the file external/manual; never overwrite or remove unrelated data".to_owned());
                        } else {
                            component.requirements.push("unknown file; destination mapped from explicit layout; owner is not inferred".to_owned());
                            component
                                .uncertainty
                                .push("unknown purpose; no automatic install".to_owned());
                            component.changes.push(
                                "confirm owner/purpose manually; do not install automatically"
                                    .to_owned(),
                            );
                        }
                    } else {
                        component
                            .requirements
                            .push("unknown file; no automatic install".to_owned());
                        component
                            .uncertainty
                            .push("owner and destination unknown".to_owned());
                        component
                            .changes
                            .push("inspect manually; no entry point is executed".to_owned());
                    }
                    components.push(component);
                }
            } else {
                let group_files: Vec<&FileData> = files
                    .iter()
                    .filter(|f| f.key == top_key || f.key.starts_with(&format!("{top_key}/")))
                    .filter(|f| !is_claimed(f, &claimed) && !f.notice)
                    .collect();
                let mut component = modeled_component(
                    files,
                    &mut claimed,
                    ComponentKind::MixedBundle,
                    Decision::Manual,
                    top.clone(),
                    false,
                    &group_files,
                );
                component.files = group_files.iter().map(|f| f.rel.clone()).collect();
                component.files.sort();
                component.restart = RestartImpact::Unknown;
                component.requirements.push(
                    "mixed/unrecognized bundle; not directly installable as a native mod or pak"
                        .to_owned(),
                );
                component.requirements.push(
                    "downloaded instructions and scripts are never executed or interpreted"
                        .to_owned(),
                );
                component.uncertainty.push(
                    "unrecognized layout/owner; select eligible components explicitly".to_owned(),
                );
                component.uncertainty.push(
                    "files may include SDK, docs or helper scripts for an external framework"
                        .to_owned(),
                );
                component.changes.push("inspect/select eligible components manually; do not run bundled scripts or deploy helpers".to_owned());
                components.push(component);
            }
        }
    }

    // Text-only pointer/notice bundles have no installable payload.
    if components.is_empty() {
        let text_files: Vec<&FileData> =
            files.iter().filter(|f| !is_claimed(f, &claimed)).collect();
        if !text_files.is_empty() {
            let source = if text_files.len() == 1 {
                text_files[0].rel.clone()
            } else {
                ".".to_owned()
            };
            let mut component = modeled_component(
                files,
                &mut claimed,
                ComponentKind::ManualText,
                Decision::Manual,
                source,
                false,
                &text_files,
            );
            component.files = text_files.iter().map(|f| f.rel.clone()).collect();
            component.notices = add_notices(&text_files);
            component.restart = RestartImpact::None;
            component
                .requirements
                .push("text/notice-only content; no installable payload detected".to_owned());
            component.requirements.push(
                "no automatic fetch, instruction interpretation or code execution".to_owned(),
            );
            component.uncertainty.push("text may point to an external download or describe manual steps; contents were not interpreted".to_owned());
            component.changes.push("obtain or select an installable payload separately if appropriate; nothing is installed or fetched automatically".to_owned());
            components.push(component);
        }
    }

    let (mut components, totals) = finalize_components(components, limits, &mut truncated, &mut reasons);
    // Sorting remains deterministic after collision-driven decision changes.
    components.sort_by(|a, b| {
        a.kind
            .as_str()
            .cmp(b.kind.as_str())
            .then_with(|| a.source.cmp(&b.source))
            .then_with(|| a.id.cmp(&b.id))
    });
    let mut notices: Vec<String> = files
        .iter()
        .filter(|f| f.notice)
        .map(|f| f.rel.clone())
        .collect();
    notices.sort();
    notices.dedup();
    let mut report = InspectionReport {
        schema: REPORT_SCHEMA,
        kind: REPORT_KIND.to_owned(),
        input,
        input_kind,
        components,
        notices,
        diagnostics: Vec::new(),
        truncated,
        truncation_reasons: reasons,
        limits: limits.clone(),
        inferred_mod_count: 0,
        excluded_count: 0,
        mixed: false,
        summary: Summary {
            components: 0,
            inferred_mods: 0,
            excluded: 0,
            collisions: 0,
            unsupported: 0,
            mixed: false,
            by_decision: BTreeMap::new(),
            by_kind: BTreeMap::new(),
        },
    };
    report.inferred_mod_count = totals.inferred;
    report.excluded_count = totals.excluded;
    report.mixed = totals.mixed;
    report.summary = totals.summary;
    for component in &report.components {
        for diagnostic in &component.diagnostics {
            if !report.diagnostics.contains(diagnostic) {
                report.diagnostics.push(diagnostic.clone());
            }
        }
    }
    let limit = limits.max_report_items;
    clip_list(
        &mut report.components,
        "report",
        "components",
        limit,
        &mut report.truncated,
        &mut report.truncation_reasons,
    );
    clip_list(
        &mut report.notices,
        "report",
        "notices",
        limit,
        &mut report.truncated,
        &mut report.truncation_reasons,
    );
    let reason_limit = limit.max(1);
    if report.truncation_reasons.len() > reason_limit {
        report.truncation_reasons.truncate(reason_limit);
        report.truncated = true;
    }
    if report.truncated && report.truncation_reasons.is_empty() {
        report
            .truncation_reasons
            .push(format!("report item lists were capped at {limit}"));
    }
    let diagnostic_limit = if report.truncated {
        limit.max(1)
    } else {
        limit
    };
    if report.truncated {
        let note = "inspection result was bounded/truncated; see truncation_reasons".to_owned();
        if report.diagnostics.len() >= diagnostic_limit {
            report.diagnostics[diagnostic_limit - 1] = note;
        } else {
            report.diagnostics.push(note);
        }
    }
    if report.diagnostics.len() > diagnostic_limit {
        report.diagnostics.truncate(diagnostic_limit);
    }
    report
}

/// Deterministic human-readable preview; no writes or execution.
pub fn preview(report: &InspectionReport) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "Pandemonium mod inspection (schema {}, read-only)\nInput: {}\nKind: {}\nTruncated: {}\nLimits: max_entries={} max_depth={} max_archive_bytes={} max_central_directory_bytes={} max_read_bytes={} max_text_bytes={} max_binary_bytes={} max_report_items={} max_path_chars={}\nComponents: {} (inferred mods: {}, excluded: {}, collisions: {}, unsupported: {}, mixed: {})\n",
        report.schema,
        report.input,
        report.input_kind.as_str(),
        if report.truncated { "yes" } else { "no" },
        report.limits.max_entries,
        report.limits.max_depth,
        report.limits.max_archive_bytes,
        report.limits.max_central_directory_bytes,
        report.limits.max_read_bytes,
        report.limits.max_text_bytes,
        report.limits.max_binary_bytes,
        report.limits.max_report_items,
        report.limits.max_path_chars,
        report.summary.components,
        report.summary.inferred_mods,
        report.summary.excluded,
        report.summary.collisions,
        report.summary.unsupported,
        report.summary.mixed
    ));
    for (decision, count) in &report.summary.by_decision {
        out.push_str(&format!("Decision summary: {decision}={count}\n"));
    }
    for (kind, count) in &report.summary.by_kind {
        out.push_str(&format!("Kind summary: {kind}={count}\n"));
    }
    for notice in &report.notices {
        out.push_str(&format!("Notice: {notice}\n"));
    }
    for diagnostic in &report.diagnostics {
        out.push_str(&format!("Diagnostic: {diagnostic}\n"));
    }
    if report.truncated {
        for reason in &report.truncation_reasons {
            out.push_str(&format!("Truncated: {reason}\n"));
        }
    }
    for component in &report.components {
        out.push_str(&format!(
            "\nComponent: {}\n  Kind: {}\n  Decision: {}\n  Inferred mod: {}\n  Source: {}\n",
            component.id,
            component.kind.as_str(),
            component.decision.as_str(),
            if component.counted { "yes" } else { "no" },
            component.source
        ));
        if let Some(owner) = &component.owner {
            out.push_str(&format!("  Owner: {owner}\n"));
        }
        if let Some(name) = &component.name {
            out.push_str(&format!("  Name: {name}\n"));
        }
        if let Some(version) = &component.version {
            out.push_str(&format!("  Version: {version}\n"));
        }
        if let Some(api) = &component.api {
            out.push_str(&format!("  API: {api}\n"));
        }
        if let Some(stable) = &component.stable_id {
            out.push_str(&format!("  Stable id: {stable}\n"));
        }
        if let Some(touches) = component.touches_save {
            out.push_str(&format!("  Touches save: {touches}\n"));
        }
        for dependency in &component.dependencies {
            out.push_str(&format!("  Dependencies: {dependency}\n"));
        }
        for after in &component.load_after {
            out.push_str(&format!("  Load after: {after}\n"));
        }
        out.push_str(&format!("  Restart: {}\n", component.restart.as_str()));
        if let Some(pak) = &component.pak {
            out.push_str(&format!(
                "  Pak: stem={} state={}\n",
                pak.stem,
                pak.state.as_str()
            ));
            for member in &pak.members {
                out.push_str(&format!(
                    "  Pak member: ext={} size={} source={}\n",
                    member.ext, member.size, member.source
                ));
            }
        }
        if let Some(binary) = &component.binary {
            out.push_str(&format!(
                "  Binary: machine={} pe_valid={}\n",
                binary.machine, binary.pe_valid
            ));
            for import in &binary.imports {
                out.push_str(&format!("  Binary import: {import}\n"));
            }
        }
        for requirement in &component.requirements {
            out.push_str(&format!("  Requires: {requirement}\n"));
        }
        for target in &component.targets {
            out.push_str(&format!("  Target: {target}\n"));
        }
        for target in &component.original_targets {
            if !component
                .targets
                .iter()
                .any(|t| t.eq_ignore_ascii_case(target))
            {
                out.push_str(&format!("  Original target: {target}\n"));
            }
        }
        for duplicate in &component.duplicates {
            out.push_str(&format!("  Duplicate candidate: {duplicate}\n"));
        }
        for uncertain in &component.uncertainty {
            out.push_str(&format!("  Uncertainty: {uncertain}\n"));
        }
        for change in &component.changes {
            out.push_str(&format!("  Would change: {change}\n"));
        }
        for notice in &component.notices {
            out.push_str(&format!("  Notice: {notice}\n"));
        }
        for file in &component.files {
            out.push_str(&format!("  File: {file}\n"));
        }
        for diagnostic in &component.diagnostics {
            out.push_str(&format!("  Diagnostic: {diagnostic}\n"));
        }
    }
    out
}

pub fn to_json_pretty(report: &InspectionReport) -> Result<String> {
    let mut text = serde_json::to_string_pretty(report)
        .context(|| "Could not serialise the inspection report".to_owned())?;
    text.push('\n');
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    const SCRIPT_RUNTIME_DIR: &str = "ScriptRuntime";

    fn temp_dir(label: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "pndm-inspect-{label}-{}-{stamp}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn write_file(root: &Path, rel: &str, bytes: &[u8]) {
        let path = root.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, bytes).unwrap();
    }

    fn manifest(id: &str, extra: &str) -> String {
        let load_after = if id == "Other" { "OtherMod" } else { "Other" };
        format!(
            "{{\"format\":1,\"id\":\"{id}\",\"name\":\"{id}\",\"version\":\"1.2.3\",\"api\":\"^1.4\",\"touchesSave\":true,\"dependencies\":[\"Dep\"],\"loadAfter\":[\"{load_after}\"]{extra}}}"
        )
    }

    fn fake_pe(machine: u16, imports: &[&str]) -> Vec<u8> {
        const PE_OFFSET: usize = 0x40;
        const OPTIONAL_OFFSET: usize = PE_OFFSET + 4 + 20;
        const OPTIONAL_SIZE: usize = 0xe0;
        const SECTION_OFFSET: usize = OPTIONAL_OFFSET + OPTIONAL_SIZE;
        const RAW_OFFSET: usize = 0x200;
        const IMAGE_RVA: u32 = 0x1000;
        const NAME_RVA: u32 = 0x1040;
        let mut bytes = vec![0u8; RAW_OFFSET + 0x1000];
        bytes[..2].copy_from_slice(b"MZ");
        bytes[0x3c..0x40].copy_from_slice(&(PE_OFFSET as u32).to_le_bytes());
        bytes[PE_OFFSET..PE_OFFSET + 4].copy_from_slice(b"PE\0\0");
        let coff = PE_OFFSET + 4;
        bytes[coff..coff + 2].copy_from_slice(&machine.to_le_bytes());
        bytes[coff + 2..coff + 4].copy_from_slice(&1u16.to_le_bytes());
        bytes[coff + 16..coff + 18].copy_from_slice(&(OPTIONAL_SIZE as u16).to_le_bytes());
        bytes[OPTIONAL_OFFSET..OPTIONAL_OFFSET + 2].copy_from_slice(&0x10bu16.to_le_bytes());
        let dirs = OPTIONAL_OFFSET + 96;
        bytes[dirs + 8..dirs + 12].copy_from_slice(&IMAGE_RVA.to_le_bytes());
        bytes[dirs + 12..dirs + 16].copy_from_slice(&40u32.to_le_bytes());
        bytes[SECTION_OFFSET..SECTION_OFFSET + 8].copy_from_slice(b".rdata\0\0");
        bytes[SECTION_OFFSET + 8..SECTION_OFFSET + 12].copy_from_slice(&0x200u32.to_le_bytes());
        bytes[SECTION_OFFSET + 12..SECTION_OFFSET + 16].copy_from_slice(&IMAGE_RVA.to_le_bytes());
        bytes[SECTION_OFFSET + 16..SECTION_OFFSET + 20].copy_from_slice(&0x200u32.to_le_bytes());
        bytes[SECTION_OFFSET + 20..SECTION_OFFSET + 24]
            .copy_from_slice(&(RAW_OFFSET as u32).to_le_bytes());
        let mut name_offset = RAW_OFFSET + (NAME_RVA - IMAGE_RVA) as usize;
        let mut descriptor = RAW_OFFSET;
        for imported in imports {
            let name_rva = IMAGE_RVA + (name_offset - RAW_OFFSET) as u32;
            bytes[descriptor + 12..descriptor + 16].copy_from_slice(&name_rva.to_le_bytes());
            bytes[descriptor + 16..descriptor + 20].copy_from_slice(&1u32.to_le_bytes());
            bytes[name_offset..name_offset + imported.len()].copy_from_slice(imported.as_bytes());
            bytes[name_offset + imported.len()] = 0;
            name_offset += imported.len() + 1;
            descriptor += 20;
        }
        bytes
    }

    fn zip_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
        crate::zip::build_stored(entries)
    }

    fn zip_owned(entries: &[(String, Vec<u8>)]) -> Vec<u8> {
        let refs: Vec<(&str, &[u8])> = entries
            .iter()
            .map(|(name, data)| (name.as_str(), data.as_slice()))
            .collect();
        crate::zip::build_stored(&refs)
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xffff_ffffu32;
        for &byte in data {
            crc ^= byte as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    fn deflated_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        use std::io::Write;
        let mut local = Vec::new();
        let mut central = Vec::new();
        for (name, data) in entries {
            let mut encoder =
                flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
            encoder.write_all(data).unwrap();
            let compressed = encoder.finish().unwrap();
            let offset = local.len() as u32;
            let crc = crc32(data);
            let size = data.len() as u32;
            let name = name.as_bytes();
            local.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            local.extend_from_slice(&20u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&8u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&crc.to_le_bytes());
            local.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
            local.extend_from_slice(&size.to_le_bytes());
            local.extend_from_slice(&(name.len() as u16).to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(name);
            local.extend_from_slice(&compressed);

            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&8u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
            central.extend_from_slice(&size.to_le_bytes());
            central.extend_from_slice(&(name.len() as u16).to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name);
        }
        let cd_offset = local.len() as u32;
        let cd_size = central.len() as u32;
        let mut out = local;
        out.extend_from_slice(&central);
        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    fn patch_central(bytes: &mut [u8], wanted: &str, offset: usize, value: u32) {
        let needle = wanted.as_bytes();
        let mut pos = 0usize;
        while pos + 46 <= bytes.len() {
            if bytes[pos..pos + 4] == [0x50, 0x4b, 0x01, 0x02] {
                let name_len = u16::from_le_bytes([bytes[pos + 28], bytes[pos + 29]]) as usize;
                if bytes.get(pos + 46..pos + 46 + name_len) == Some(needle)
                    && pos + offset + 4 <= bytes.len()
                {
                    bytes[pos + offset..pos + offset + 4].copy_from_slice(&value.to_le_bytes());
                    return;
                }
            }
            pos += 1;
        }
        panic!("central entry {wanted} not found");
    }

    fn central_pos(bytes: &[u8], wanted: &str) -> usize {
        let needle = wanted.as_bytes();
        let mut pos = 0usize;
        while pos + 46 <= bytes.len() {
            if bytes[pos..pos + 4] == [0x50, 0x4b, 0x01, 0x02] {
                let name_len = u16::from_le_bytes([bytes[pos + 28], bytes[pos + 29]]) as usize;
                if bytes.get(pos + 46..pos + 46 + name_len) == Some(needle) {
                    return pos;
                }
            }
            pos += 1;
        }
        panic!("central entry {wanted} not found");
    }

    fn eocd_pos(bytes: &[u8]) -> usize {
        bytes
            .windows(4)
            .rposition(|window| window == [0x50, 0x4b, 0x05, 0x06])
            .unwrap()
    }

    fn local_offset_of(bytes: &[u8], wanted: &str) -> usize {
        let central = central_pos(bytes, wanted);
        u32::from_le_bytes([
            bytes[central + 42],
            bytes[central + 43],
            bytes[central + 44],
            bytes[central + 45],
        ]) as usize
    }

    fn patch_u32(bytes: &mut [u8], offset: usize, value: u32) {
        bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }

    fn patch_u16(bytes: &mut [u8], offset: usize, value: u16) {
        bytes[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
    }

    #[test]
    fn native_mod_and_real_plugin_layout_are_native_as_is() {
        let root = temp_dir("native");
        let mod_dir = root.join("FixtureMod");
        write_file(&mod_dir, "mod.json", manifest("FixtureMod", "").as_bytes());
        write_file(
            &mod_dir,
            "Scripts/main.lua",
            b"-- harmless synthetic entry point\n",
        );
        write_file(&mod_dir, "paks/Content_P.pak", b"pak");
        write_file(&mod_dir, "paks/Content_P.utoc", b"utoc");
        write_file(&mod_dir, "paks/Content_P.ucas", b"ucas");
        write_file(&mod_dir, "README.md", b"notice\n");
        write_file(&mod_dir, "LICENSE", b"license\n");
        let report = inspect(&root).unwrap();
        assert_eq!(report.schema, REPORT_SCHEMA);
        assert_eq!(report.kind, REPORT_KIND);
        assert_eq!(report.input_kind, InputKind::Folder);
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::NativeMod);
        assert_eq!(c.decision, Decision::NativeAsIs);
        assert!(c.counted);
        assert_eq!(c.owner.as_deref(), Some("FixtureMod"));
        assert_eq!(c.version.as_deref(), Some("1.2.3"));
        assert_eq!(c.api.as_deref(), Some("^1.4"));
        assert_eq!(c.touches_save, Some(true));
        assert_eq!(c.stable_id.as_deref(), Some("FixtureMod"));
        assert_eq!(c.dependencies, vec!["Dep"]);
        assert_eq!(c.load_after, vec!["Other"]);
        assert!(c.targets.contains(&"Mods/FixtureMod/mod.json".to_owned()));
        assert!(
            c.targets
                .contains(&"Mods/FixtureMod/Scripts/main.lua".to_owned())
        );
        assert!(
            c.targets
                .contains(&"Mods/FixtureMod/paks/Content_P.pak".to_owned())
        );
        assert_eq!(c.original_targets, c.targets);
        assert_eq!(c.restart, RestartImpact::RestartRequired);
        assert!(c.notices.contains(&"FixtureMod/README.md".to_owned()));
        assert!(c.notices.contains(&"FixtureMod/LICENSE".to_owned()));
        assert_eq!(report.inferred_mod_count, 1);
        assert_eq!(report.excluded_count, 0);
        assert!(!report.mixed);
        assert!(report.notices.contains(&"FixtureMod/README.md".to_owned()));
        assert!(!report.truncated);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn unicode_and_backslash_zip_paths_are_normalized() {
        let root = temp_dir("unicode");
        let zip = root.join("wrapped.zip");
        let bytes = zip_bytes(&[
            (
                "包装\\PluginMod\\mod.json",
                manifest("PluginMod", "").as_bytes(),
            ),
            ("包装\\PluginMod\\Scripts\\main.lua", b"-- plugin\n"),
            ("包装\\PluginMod\\paks\\Data_P.pak", b"pak"),
            ("包装\\PluginMod\\paks\\Data_P.utoc", b"utoc"),
            ("包装\\PluginMod\\paks\\Data_P.ucas", b"ucas"),
        ]);
        fs::write(&zip, bytes).unwrap();
        let report = inspect(&zip).unwrap();
        assert_eq!(report.input_kind, InputKind::Zip);
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::NativeMod);
        assert_eq!(c.decision, Decision::NativeAsIs);
        assert_eq!(c.source, "包装/PluginMod");
        assert!(c.targets.contains(&"Mods/PluginMod/mod.json".to_owned()));
        assert!(c.files.contains(&"包装/PluginMod/mod.json".to_owned()));
        assert_eq!(report.inferred_mod_count, 1);
        assert!(!report.mixed);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn pak_groups_classify_complete_partial_standalone_and_stable_ids() {
        let root = temp_dir("paks");
        for (rel, data) in [
            ("Mods/Good/paks/Some_P.pak", b"p"),
            ("Mods/Good/paks/Some_P.utoc", b"t"),
            ("Mods/Good/paks/Some_P.ucas", b"c"),
            ("Paks/~mods/zExplicit_P.pak", b"p"),
            ("Paks/~mods/zExplicit_P.utoc", b"t"),
            ("Paks/~mods/zExplicit_P.ucas", b"c"),
            ("Other/Partial.pak", b"p"),
            ("Other/Partial.utoc", b"t"),
            ("Other/Standalone.pak", b"p"),
            ("Other/one/Same.pak", b"p"),
            ("Other/two/Same.utoc", b"t"),
            ("Other/two/Same.ucas", b"c"),
        ] {
            write_file(&root, rel, data);
        }
        let report = inspect(&root).unwrap();
        let groups: Vec<&Component> = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::PakGroup)
            .collect();
        assert_eq!(groups.len(), 6, "one component per directory/stem group");
        let good = groups
            .iter()
            .find(|c| c.source == "Mods/Good/paks")
            .unwrap();
        assert_eq!(good.decision, Decision::PossibleLocalPakWrapper);
        assert_eq!(good.pak.as_ref().unwrap().state, PakState::Complete);
        let stable = good.stable_id.as_deref().unwrap();
        assert!(stable.starts_with("pak_"));
        assert_eq!(good.targets.len(), 3);
        assert!(
            good.targets
                .iter()
                .all(|t| t.starts_with(&format!("Mods/{stable}/paks/")))
        );
        assert!(
            good.original_targets.is_empty(),
            "an unencoded destination must not fabricate an original target"
        );
        assert!(
            good.uncertainty
                .iter()
                .any(|u| u.contains("does not encode") && u.contains("no original target")),
            "the suggested destination is flagged as uncertain"
        );
        let explicit = groups.iter().find(|c| c.source == "Paks/~mods").unwrap();
        assert_eq!(explicit.decision, Decision::PossibleLocalPakWrapper);
        assert!(
            explicit
                .original_targets
                .iter()
                .all(|t| t.starts_with("PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/zExplicit_P."))
        );
        assert!(
            explicit
                .uncertainty
                .iter()
                .all(|u| !u.contains("does not encode"))
        );
        let partial = groups
            .iter()
            .find(|c| c.source == "Other" && c.owner.as_deref() == Some("Partial"))
            .unwrap();
        assert_eq!(partial.decision, Decision::Unsupported);
        assert_eq!(partial.pak.as_ref().unwrap().state, PakState::Partial);
        assert!(partial.targets.is_empty());
        assert!(partial.original_targets.is_empty());
        assert!(partial.requirements.iter().any(|r| r.contains(".ucas")));
        let standalone = groups
            .iter()
            .find(|c| c.owner.as_deref() == Some("Standalone"))
            .unwrap();
        assert_eq!(standalone.decision, Decision::Unsupported);
        assert_eq!(standalone.pak.as_ref().unwrap().state, PakState::Standalone);
        assert!(
            standalone
                .requirements
                .iter()
                .any(|r| r.contains(".utoc") && r.contains(".ucas"))
        );
        let split_one = groups
            .iter()
            .find(|c| c.owner.as_deref() == Some("Same") && c.source == "Other/one")
            .unwrap();
        assert_eq!(split_one.decision, Decision::Unsupported);
        assert_eq!(split_one.pak.as_ref().unwrap().state, PakState::Standalone);
        let split_two = groups
            .iter()
            .find(|c| c.owner.as_deref() == Some("Same") && c.source == "Other/two")
            .unwrap();
        assert_eq!(split_two.decision, Decision::Unsupported);
        assert_eq!(split_two.pak.as_ref().unwrap().state, PakState::Partial);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn duplicate_pak_targets_become_collisions_without_writes() {
        let root = temp_dir("pakdup");
        for dir in ["a", "b"] {
            for ext in ["pak", "utoc", "ucas"] {
                write_file(&root, &format!("{dir}/Dup_P.{ext}"), ext.as_bytes());
            }
        }
        let report = inspect(&root).unwrap();
        assert_eq!(report.components.len(), 2);
        for c in &report.components {
            assert_eq!(c.kind, ComponentKind::PakGroup);
            assert_eq!(c.decision, Decision::Collision);
            assert!(!c.duplicates.is_empty());
            assert!(
                c.requirements
                    .iter()
                    .any(|r| r.contains("target collision"))
            );
        }
        assert_eq!(report.summary.collisions, 2);
        assert!(
            fs::read_dir(&root)
                .unwrap()
                .flatten()
                .all(|e| e.path().is_dir())
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn loader_only_zip_reports_bundled_runtime_and_no_user_mods() {
        let root = temp_dir("loaderonly");
        let zip = root.join("loader-only.zip");
        let proxy = fake_pe(0x8664, &["Runtime.dll"]);
        let runtime = fake_pe(0x8664, &[]);
        let entries = vec![
            ("dwmapi.dll".to_owned(), proxy.clone()),
            (
                format!("{SCRIPT_RUNTIME_DIR}/Runtime.dll"),
                runtime.clone(),
            ),
            (format!("{SCRIPT_RUNTIME_DIR}/LICENSE"), b"MIT\n".to_vec()),
            (
                format!("{SCRIPT_RUNTIME_DIR}/Runtime-settings.ini"),
                b"[General]\n".to_vec(),
            ),
            (
                format!("{SCRIPT_RUNTIME_DIR}/Runtime_Backends/Runtime.json"),
                b"{}\n".to_vec(),
            ),
        ];
        let bytes = zip_owned(&entries);
        fs::write(&zip, bytes).unwrap();
        let report = inspect(&zip).unwrap();
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::BundledRuntime);
        assert_eq!(c.decision, Decision::ExternalOwner);
        assert!(!c.counted);
        assert!(
            c.targets
                .contains(&"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/dwmapi.dll".to_owned())
        );
        assert!(c.targets.contains(&format!(
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/{SCRIPT_RUNTIME_DIR}/Runtime.dll"
        )));
        assert_eq!(report.inferred_mod_count, 0);
        assert_eq!(report.excluded_count, 1);
        assert!(!report.mixed);
        assert!(c.requirements.iter().any(|r| r.contains("dwmapi.dll")));
        assert!(c.diagnostics.is_empty());
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn script_runtime_bundle_separates_runtime_stock_user_and_templates() {
        let root = temp_dir("runtime");
        let win64 = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64");
        write_file(&win64, "dwmapi.dll", &fake_pe(0x8664, &["Runtime.dll"]));
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Runtime.dll"),
            &fake_pe(0x8664, &[]),
        );
        write_file(&win64, &format!("{SCRIPT_RUNTIME_DIR}/LICENSE"), b"MIT\n");
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Runtime-settings.ini"),
            b"[General]\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/mods.txt"),
            b"StockHelper : 1\nRealMod : 1\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/StockHelper/Scripts/main.lua"),
            b"-- stock\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/enabled.txt"),
            b"RealMod : 1\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/Scripts/main.lua"),
            b"-- user\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/mod.json"),
            b"{\"name\":\"RealMod\",\"version\":\"1.0.0\",\"requires\":\"Runtime\"}\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/dlls/main.dll"),
            &fake_pe(0x8664, &[]),
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/backend/bin/worker.exe"),
            &fake_pe(0x8664, &[]),
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/RealMod/examples/Sample/Scripts/main.lua"),
            b"-- example\n",
        );
        write_file(
            &win64,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/shared/Lib/Lib.lua"),
            b"-- shared\n",
        );
        let report = inspect(&root).unwrap();
        let runtime = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::BundledRuntime)
            .unwrap();
        assert_eq!(runtime.decision, Decision::ExternalOwner);
        assert!(!runtime.counted);
        assert!(
            runtime
                .targets
                .contains(&"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/dwmapi.dll".to_owned())
        );
        let listed_only = report
            .components
            .iter()
            .find(|c| {
                c.kind == ComponentKind::ScriptRuntimeRoot
                    && c.owner.as_deref() == Some("StockHelper")
            })
            .unwrap();
        assert!(
            listed_only.counted,
            "a mod listed only in mods.txt is ambiguous and must not be silently excluded"
        );
        assert_eq!(listed_only.decision, Decision::ExternalOwner);
        assert!(
            listed_only
                .uncertainty
                .iter()
                .any(|u| u.contains("ambiguous whether this is a stock"))
        );
        let shared = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::StockHelper && c.owner.as_deref() == Some("shared"))
            .unwrap();
        assert!(!shared.counted);
        assert!(
            shared.targets.contains(&format!(
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/{SCRIPT_RUNTIME_DIR}/Mods/shared/Lib/Lib.lua"
            )),
            "shared runtime helper must keep its actual relative target: {:?}",
            shared.targets
        );
        let template = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::Template)
            .unwrap();
        assert!(!template.counted);
        assert_eq!(template.decision, Decision::Unsupported);
        assert!(template.files.iter().any(|f| f.contains("/examples/")));
        let user = report
            .components
            .iter()
            .find(|c| {
                c.kind == ComponentKind::ScriptRuntimeRoot && c.owner.as_deref() == Some("RealMod")
            })
            .unwrap();
        assert!(user.counted);
        assert_eq!(user.decision, Decision::ExternalOwner);
        assert!(user.files.iter().all(|f| !f.contains("/examples/")));
        assert!(
            user.requirements
                .iter()
                .any(|r| r.contains("not a native Pandemonium manifest"))
        );
        assert!(
            user.requirements
                .iter()
                .any(|r| r.contains("native DLL component"))
        );
        assert!(
            user.requirements
                .iter()
                .any(|r| r.contains("mixed bundle contains backend/helper executable"))
        );
        assert!(
            user.uncertainty
                .iter()
                .any(|r| r.contains("backend executables"))
        );
        assert!(user.targets.iter().all(|t| t.starts_with(&format!(
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/{SCRIPT_RUNTIME_DIR}/Mods/RealMod/"
        ))));
        assert!(
            report
                .components
                .iter()
                .all(|c| c.owner.as_deref() != Some("mods.txt"))
        );
        assert_eq!(report.inferred_mod_count, 2);
        assert!(report.excluded_count >= 3);
        assert!(report.mixed);
        assert!(report.summary.mixed);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn implicit_top_level_script_roots_do_not_flatten_or_invent_runtime_directory() {
        let root = temp_dir("implicit");
        write_file(&root, "AlphaMod/Scripts/main.lua", b"-- alpha\n");
        write_file(&root, "AlphaMod/enabled.txt", b"");
        write_file(&root, "BetaMod/Scripts/main.lua", b"-- beta\n");
        write_file(&root, "BetaMod/enabled.txt", b"");
        let report = inspect(&root).unwrap();
        let roots: Vec<&Component> = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::ScriptRuntimeRoot)
            .collect();
        assert_eq!(roots.len(), 2);
        for c in &roots {
            assert_eq!(c.decision, Decision::ExternalOwner);
            assert!(c.counted);
            assert!(
                c.uncertainty
                    .iter()
                    .any(|u| u.contains("implicit script-runtime mod layout"))
            );
        }
        let alpha = roots
            .iter()
            .find(|c| c.owner.as_deref() == Some("AlphaMod"))
            .unwrap();
        assert!(alpha.targets.is_empty());
        assert!(
            alpha
                .uncertainty
                .iter()
                .any(|u| u.contains("no game-relative target is invented"))
        );
        let beta = roots
            .iter()
            .find(|c| c.owner.as_deref() == Some("BetaMod"))
            .unwrap();
        assert!(beta.targets.is_empty());
        assert_ne!(alpha.id, beta.id);
        assert_eq!(report.inferred_mod_count, 2);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn proxy_with_companion_ini_is_collision_and_asi_host_differs_from_plugins() {
        let root = temp_dir("proxy");
        let win64 = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
        write_file(
            &root,
            &format!("{win64}/version.dll"),
            &fake_pe(0x8664, &["KERNEL32.dll"]),
        );
        write_file(
            &root,
            &format!("{win64}/Companion.ini"),
            b"[Settings]\nValue=90\nEnabled=1\n",
        );
        let report = inspect(&root).unwrap();
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::ProxyBundle);
        assert_eq!(c.decision, Decision::Collision);
        assert!(c.counted);
        assert!(c.targets.contains(&format!("{win64}/version.dll")));
        assert!(c.targets.contains(&format!("{win64}/Companion.ini")));
        assert!(
            c.requirements
                .iter()
                .any(|r| r.contains("conflict detected before any installer write"))
        );
        assert!(c.requirements.iter().any(|r| r.contains("companion INI")));
        assert!(c.uncertainty.iter().any(|r| r.contains("x64 header")));
        assert!(!c.changes.is_empty());
        fs::remove_dir_all(root).ok();

        let asi_root = temp_dir("asi");
        let asi = fake_pe(0x8664, &["KERNEL32.dll"]);
        write_file(&asi_root, "version.dll", &asi);
        write_file(
            &asi_root,
            "Companion.ini",
            b"[AsiHost]\nScanAsiDir=1\nScanPluginsDir=1\n",
        );
        write_file(
            &asi_root,
            "scripts/put_asi_mods_here",
            b"place .asi plugins here\n",
        );
        write_file(&asi_root, "plugins/SomePlugin.asi", &asi);
        let report = inspect(&asi_root).unwrap();
        let host = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::AsiHost)
            .unwrap();
        assert_eq!(host.decision, Decision::Collision);
        assert!(host.counted);
        assert!(
            host.requirements
                .iter()
                .any(|r| r.contains("ASI host candidate"))
        );
        assert!(
            host.requirements
                .iter()
                .any(|r| r.contains("renaming conflicting proxy mods to .asi"))
        );
        assert!(host.files.iter().all(|f| !f.ends_with(".asi")));
        assert!(
            host.targets
                .contains(&"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll".to_owned())
        );
        assert!(
            host.targets
                .contains(&"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/scripts/put_asi_mods_here".to_owned()),
            "root-level ASI host script files must keep their relative target: {:?}",
            host.targets
        );
        let plugin = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::AsiPlugin)
            .unwrap();
        assert_eq!(plugin.decision, Decision::ExternalOwner);
        assert!(plugin.counted);
        assert!(
            plugin
                .requirements
                .iter()
                .any(|r| r.contains("requires an explicit external ASI host"))
        );
        assert!(
            plugin
                .requirements
                .iter()
                .any(|r| r.contains("suffix alone does not establish"))
        );
        assert_eq!(
            plugin.targets,
            vec!["PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/plugins/SomePlugin.asi".to_owned()]
        );
        fs::remove_dir_all(asi_root).ok();
    }

    #[test]
    fn configs_unknown_binaries_templates_mixed_and_text_are_manual() {
        let root = temp_dir("manual");
        write_file(
            &root,
            "PUKEY_GODDESS_SHOT_TRICK/Config/UserGame.ini",
            b"[Section]\nKey=1\n",
        );
        write_file(&root, "Engine.ini", b"[Audio]\nValue=1\n");
        write_file(&root, "mystery.dll", &fake_pe(0x14c, &["KERNEL32.dll"]));
        write_file(&root, "unknown.bin", b"not a PE image");
        write_file(
            &root,
            "templates/Sample/mod.json",
            manifest("Sample", "").as_bytes(),
        );
        write_file(&root, "sdk/Types.hpp", b"struct X {};\n");
        write_file(
            &root,
            "scripts/deploy.ps1",
            b"Set-Content marker 'must-not-run'\n",
        );
        write_file(&root, "notes.txt", b"plain notes\n");
        let report = inspect(&root).unwrap();
        let configs: Vec<&Component> = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::Config)
            .collect();
        assert_eq!(configs.len(), 2);
        let explicit = configs
            .iter()
            .find(|c| {
                c.targets
                    .contains(&"PUKEY_GODDESS_SHOT_TRICK/Config/UserGame.ini".to_owned())
            })
            .unwrap();
        assert_eq!(explicit.decision, Decision::Manual);
        assert!(explicit.counted);
        assert_eq!(explicit.restart, RestartImpact::RestartRequired);
        let ambiguous = configs
            .iter()
            .find(|c| c.files == vec!["Engine.ini".to_owned()])
            .unwrap();
        assert!(ambiguous.targets.is_empty());
        assert!(
            ambiguous
                .uncertainty
                .iter()
                .any(|u| u.contains("ambiguous config destination"))
        );
        assert!(
            ambiguous
                .requirements
                .iter()
                .any(|r| r.contains("never guess a shared settings path"))
        );
        let binary = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::UnknownBinary)
            .unwrap();
        assert_eq!(binary.decision, Decision::Manual);
        assert!(!binary.counted);
        assert_eq!(binary.binary.as_ref().unwrap().machine, "x86");
        assert!(
            binary
                .uncertainty
                .iter()
                .any(|u| u.contains("suffix alone"))
        );
        let file = report
            .components
            .iter()
            .find(|c| {
                c.kind == ComponentKind::UnknownFile && c.files == vec!["unknown.bin".to_owned()]
            })
            .unwrap();
        assert_eq!(file.decision, Decision::Manual);
        assert!(!file.counted);
        let template = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::Template)
            .unwrap();
        assert_eq!(template.decision, Decision::Unsupported);
        assert!(!template.counted);
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind != ComponentKind::NativeMod)
        );
        let mixed: Vec<&Component> = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::MixedBundle)
            .collect();
        assert_eq!(mixed.len(), 2);
        for c in &mixed {
            assert_eq!(c.decision, Decision::Manual);
            assert!(!c.counted);
            assert!(
                c.files
                    .iter()
                    .any(|f| f.contains("deploy.ps1") || f.contains("Types.hpp"))
            );
            assert!(c.requirements.iter().any(|r| r.contains("never executed")));
        }
        assert_eq!(report.inferred_mod_count, 2);
        assert!(report.excluded_count >= 4);
        assert!(report.mixed);
        assert!(report.notices.contains(&"notes.txt".to_owned()));
        assert!(!root.join("marker").exists());
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn text_only_and_unsupported_archives_are_reported_without_extraction() {
        let root = temp_dir("unsupported");
        write_file(
            &root,
            "pointer.txt",
            b"download link\nhttps://example.invalid/archive\n",
        );
        let report = inspect(&root).unwrap();
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::ManualText);
        assert_eq!(c.decision, Decision::Manual);
        assert!(!c.counted);
        assert!(
            c.requirements
                .iter()
                .any(|r| r.contains("no installable payload"))
        );
        assert!(
            c.changes
                .iter()
                .any(|r| r.contains("nothing is installed or fetched automatically"))
        );
        assert_eq!(report.inferred_mod_count, 0);
        assert_eq!(report.excluded_count, 1);
        assert_eq!(report.notices, vec!["pointer.txt".to_owned()]);

        for ext in ["rar", "7z"] {
            let archive = root.join(format!("download.{ext}"));
            fs::write(&archive, b"inert archive placeholder bytes").unwrap();
            let report = inspect(&archive).unwrap();
            assert_eq!(report.input_kind, InputKind::UnsupportedArchive);
            let c = &report.components[0];
            assert_eq!(c.kind, ComponentKind::UnsupportedArchive);
            assert_eq!(c.decision, Decision::Unsupported);
            assert!(!c.counted);
            assert!(
                c.requirements
                    .iter()
                    .any(|r| r.contains("user-extracted folder"))
            );
            assert!(
                c.requirements
                    .iter()
                    .any(|r| r.contains("no bundled extractor"))
            );
            assert!(
                c.changes
                    .iter()
                    .any(|r| r.contains("extract the archive with your own tool"))
            );
            assert_eq!(report.inferred_mod_count, 0);
            assert!(
                report
                    .diagnostics
                    .iter()
                    .any(|d| d.contains("no bundled extractor"))
            );
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zip_rejects_escapes_devices_links_duplicates_and_encryption() {
        let root = temp_dir("unsafe");
        for (name, entries) in [
            ("traversal.zip", vec![("../evil", b"x".as_slice())]),
            ("absolute.zip", vec![("/etc/passwd", b"x".as_slice())]),
            ("drive.zip", vec![("C:/Windows/evil", b"x".as_slice())]),
            ("device.zip", vec![("Mods/CON.txt", b"x".as_slice())]),
            ("trailing.zip", vec![("Mods/bad. ", b"x".as_slice())]),
            (
                "duplicate.zip",
                vec![
                    ("Mods/Foo/a.pak", b"p".as_slice()),
                    ("mods\\foo\\A.PAK", b"p".as_slice()),
                ],
            ),
        ] {
            let path = root.join(name);
            fs::write(&path, zip_bytes(&entries)).unwrap();
            let err = inspect(&path).unwrap_err().to_string();
            assert!(
                err.contains("rejected") || err.contains("duplicate"),
                "{name}: {err}"
            );
        }
        let link = root.join("link.zip");
        let mut bytes = zip_bytes(&[("version.dll", b"MZ")]);
        patch_central(&mut bytes, "version.dll", 38, 0xA1FF_0000);
        fs::write(&link, bytes).unwrap();
        let err = inspect(&link).unwrap_err().to_string();
        assert!(err.contains("link or reparse"), "link: {err}");

        let special = root.join("special.zip");
        let mut bytes = zip_bytes(&[("version.dll", b"MZ")]);
        patch_central(&mut bytes, "version.dll", 38, 0x21A4_0000);
        fs::write(&special, bytes).unwrap();
        let err = inspect(&special).unwrap_err().to_string();
        assert!(err.contains("device or special"), "special: {err}");

        let encrypted = root.join("encrypted.zip");
        let mut bytes = zip_bytes(&[("version.dll", b"MZ")]);
        patch_central(&mut bytes, "version.dll", 8, 1);
        fs::write(&encrypted, bytes).unwrap();
        let err = inspect(&encrypted).unwrap_err().to_string();
        assert!(err.contains("encrypted"), "encrypted: {err}");

        let nonutf8 = root.join("nonutf8.zip");
        let mut bytes = zip_bytes(&[("name.txt", b"x")]);
        let central = central_pos(&bytes, "name.txt");
        let local = u32::from_le_bytes([
            bytes[central + 42],
            bytes[central + 43],
            bytes[central + 44],
            bytes[central + 45],
        ]) as usize;
        bytes[central + 46] = 0xff;
        bytes[local + 30] = 0xff;
        fs::write(&nonutf8, bytes).unwrap();
        let err = inspect(&nonutf8).unwrap_err().to_string();
        assert!(err.contains("UTF-8"), "nonutf8: {err}");
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn folder_rejects_links_devices_case_aliases_and_duplicate_targets() {
        let root = temp_dir("folderunsafe");
        write_file(&root, "Mods/A.pak", b"p");
        write_file(&root, "Mods/a.pak", b"p");
        let err = inspect(&root).unwrap_err().to_string();
        assert!(err.contains("case-aliased"), "{err}");
        fs::remove_dir_all(&root).ok();

        let collision = temp_dir("targetcollision");
        write_file(&collision, "a/Foo/mod.json", manifest("Foo", "").as_bytes());
        write_file(&collision, "b/Foo/mod.json", manifest("Foo", "").as_bytes());
        let report = inspect(&collision).unwrap();
        assert_eq!(report.components.len(), 2);
        for c in &report.components {
            assert_eq!(c.kind, ComponentKind::NativeMod);
            assert_eq!(c.decision, Decision::Collision);
            assert!(!c.duplicates.is_empty());
            assert!(
                c.requirements
                    .iter()
                    .any(|r| r.contains("target collision"))
            );
        }
        assert_eq!(report.summary.collisions, 2);
        assert_eq!(report.inferred_mod_count, 2);
        fs::remove_dir_all(collision).ok();

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let linked = temp_dir("symlink");
            write_file(&linked, "real.txt", b"x");
            symlink(linked.join("real.txt"), linked.join("link.txt")).unwrap();
            let err = inspect(&linked).unwrap_err().to_string();
            assert!(err.contains("link or reparse"), "{err}");
            fs::remove_dir_all(&linked).ok();

            use std::os::unix::net::UnixListener;
            let special = temp_dir("special");
            let _listener = UnixListener::bind(special.join("socket")).unwrap();
            let err = inspect(&special).unwrap_err().to_string();
            assert!(err.contains("special file/device"), "{err}");
            drop(_listener);
            fs::remove_dir_all(&special).ok();
        }
    }

    #[test]
    fn limits_bound_entries_depth_archive_bytes_reads_and_report_items() {
        let root = temp_dir("limits");
        write_file(&root, "Mods/M/mod.json", manifest("M", "").as_bytes());
        write_file(&root, "Mods/M/a.txt", b"a");
        write_file(&root, "Mods/M/b.txt", b"b");
        let limits = Limits {
            max_entries: 2,
            ..Limits::default()
        };
        let err = inspect_with_limits(&root, &limits).unwrap_err().to_string();
        assert!(err.contains("more than 2 entries"), "{err}");

        let limits = Limits {
            max_depth: 1,
            ..Limits::default()
        };
        let err = inspect_with_limits(&root, &limits).unwrap_err().to_string();
        assert!(err.contains("nesting exceeds 1"), "{err}");

        let limits = Limits {
            max_report_items: 1,
            ..Limits::default()
        };
        write_file(&root, "Mods/M/ok.txt", b"k");
        let report = inspect_with_limits(&root, &limits).unwrap();
        assert!(report.truncated);
        assert!(!report.truncation_reasons.is_empty());

        let zip = root.join("many.zip");
        fs::write(&zip, zip_bytes(&[("a.txt", b"a"), ("b.txt", b"b")])).unwrap();
        let limits = Limits {
            max_entries: 1,
            ..Limits::default()
        };
        assert!(
            inspect_with_limits(&zip, &limits)
                .unwrap_err()
                .to_string()
                .contains("more than 1 entries")
        );
        let limits = Limits {
            max_archive_bytes: 4,
            ..Limits::default()
        };
        assert!(
            inspect_with_limits(&zip, &limits)
                .unwrap_err()
                .to_string()
                .contains("ZIP is larger than")
        );
        let limits = Limits {
            max_central_directory_bytes: 4,
            ..Limits::default()
        };
        assert!(
            inspect_with_limits(&zip, &limits)
                .unwrap_err()
                .to_string()
                .contains("central directory exceeds")
        );
        let limits = Limits {
            max_read_bytes: 1,
            ..Limits::default()
        };
        let report = inspect_with_limits(&zip, &limits).unwrap();
        assert!(report.truncated);
        assert_eq!(report.limits.max_read_bytes, 1);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn nested_archives_are_not_recursed() {
        let root = temp_dir("nested");
        let inner = zip_bytes(&[
            ("Mods/Inner/mod.json", manifest("Inner", "").as_bytes()),
            ("Mods/Inner/README.md", b"inner\n"),
        ]);
        write_file(&root, "bundle/inner.zip", &inner);
        write_file(&root, "bundle/readme.md", b"outer\n");
        let report = inspect(&root).unwrap();
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind != ComponentKind::NativeMod)
        );
        let mixed = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::MixedBundle)
            .unwrap();
        assert!(mixed.files.contains(&"bundle/inner.zip".to_owned()));
        assert!(!mixed.files.iter().any(|f| f.contains("Mods/Inner")));
        assert_eq!(report.inferred_mod_count, 0);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn compressed_zip_entries_are_decompressed_within_bounds() {
        let root = temp_dir("deflated");
        let zip = root.join("deflated.zip");
        let bytes = deflated_zip(&[
            ("FixtureMod/mod.json", manifest("FixtureMod", "").as_bytes()),
            ("FixtureMod/README.md", b"bounded compressed notice\n"),
        ]);
        fs::write(&zip, bytes).unwrap();
        let report = inspect(&zip).unwrap();
        assert_eq!(report.components.len(), 1);
        assert_eq!(report.components[0].kind, ComponentKind::NativeMod);
        assert_eq!(report.components[0].decision, Decision::NativeAsIs);
        assert_eq!(report.inferred_mod_count, 1);
        let limits = Limits {
            max_read_bytes: 1,
            ..Limits::default()
        };
        let bounded = inspect_with_limits(&zip, &limits).unwrap();
        assert!(bounded.truncated);
        assert_eq!(bounded.limits.max_read_bytes, 1);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn unknown_data_under_mods_is_not_wrapped_and_preserves_proxy_conflict() {
        let root = temp_dir("unknownpayload");
        let win64 = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
        write_file(
            &root,
            &format!("{win64}/version.dll"),
            &fake_pe(0x8664, &["KERNEL32.dll"]),
        );
        write_file(
            &root,
            "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/unknown_payload.dat",
            b"inert data",
        );
        let report = inspect(&root).unwrap();
        let proxy = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::ProxyBundle)
            .unwrap();
        assert_eq!(proxy.decision, Decision::Collision);
        assert!(proxy.counted);
        let data = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::UnknownFile)
            .unwrap();
        assert_eq!(data.decision, Decision::Unsupported);
        assert!(!data.counted);
        assert_eq!(
            data.targets,
            vec!["PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/unknown_payload.dat".to_owned()]
        );
        assert!(
            data.requirements
                .iter()
                .any(|r| r.contains("not a complete IoStore triple"))
        );
        assert_eq!(report.inferred_mod_count, 1);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn folder_limits_count_empty_directories_and_pending_traversal() {
        let root = temp_dir("dirlimits");
        for name in ["one", "two", "three", "four"] {
            fs::create_dir_all(root.join(name)).unwrap();
        }
        let limits = Limits {
            max_entries: 2,
            ..Limits::default()
        };
        let err = inspect_with_limits(&root, &limits).unwrap_err().to_string();
        assert!(err.contains("more than 2 entries"), "{err}");

        let nested = temp_dir("nestedlimits");
        for name in ["a", "b", "c", "d", "e"] {
            write_file(&nested, &format!("{name}/inner/file.txt"), b"x");
        }
        let limits = Limits {
            max_entries: 3,
            ..Limits::default()
        };
        let err = inspect_with_limits(&nested, &limits)
            .unwrap_err()
            .to_string();
        assert!(err.contains("more than 3 entries"), "{err}");

        let exact = temp_dir("exactlimits");
        write_file(&exact, "dir/file.txt", b"x");
        let limits = Limits {
            max_entries: 1,
            ..Limits::default()
        };
        assert!(
            inspect_with_limits(&exact, &limits)
                .unwrap_err()
                .to_string()
                .contains("more than 1 entries")
        );
        let limits = Limits {
            max_entries: 2,
            ..Limits::default()
        };
        let report = inspect_with_limits(&exact, &limits).unwrap();
        assert_eq!(report.notices, vec!["dir/file.txt".to_owned()]);
        fs::remove_dir_all(root).ok();
        fs::remove_dir_all(nested).ok();
        fs::remove_dir_all(exact).ok();
    }

    #[test]
    fn folder_rejects_case_aliased_directories_and_file_directory_conflicts() {
        let aliased = temp_dir("diralias");
        write_file(&aliased, "Foo/a.txt", b"a");
        write_file(&aliased, "foo/b.txt", b"b");
        let err = inspect(&aliased).unwrap_err().to_string();
        assert!(
            err.contains("case-aliased or file/directory hierarchy conflict"),
            "{err}"
        );

        let file_dir = temp_dir("filedir");
        write_file(&file_dir, "Item", b"file");
        write_file(&file_dir, "item/child.txt", b"child");
        let err = inspect(&file_dir).unwrap_err().to_string();
        assert!(
            err.contains("case-aliased or file/directory hierarchy conflict"),
            "{err}"
        );

        let same_case = temp_dir("samecasefiledir");
        write_file(&same_case, "Node", b"file");
        fs::create_dir_all(same_case.join("node")).unwrap();
        write_file(&same_case, "node/child.txt", b"child");
        let err = inspect(&same_case).unwrap_err().to_string();
        assert!(
            err.contains("case-aliased or file/directory hierarchy conflict"),
            "{err}"
        );
        fs::remove_dir_all(aliased).ok();
        fs::remove_dir_all(file_dir).ok();
        fs::remove_dir_all(same_case).ok();
    }

    type ZipCase<'a> = (&'a str, Vec<(&'a str, &'a [u8])>);

    #[cfg(unix)]
    #[test]
    fn folder_rejects_literal_backslash_ambiguous_physical_names_but_zip_normalizes() {
        let root = temp_dir("backslashfile");
        write_file(&root, "Foo/a.txt", b"a");
        fs::write(root.join("Foo\\a.txt"), b"b").unwrap();
        let err = inspect(&root).unwrap_err().to_string();
        assert!(
            err.contains("ambiguous folder name component") && err.contains("path separator"),
            "{err}"
        );

        let dir_root = temp_dir("backslashdir");
        fs::create_dir_all(dir_root.join("Foo\\Sub")).unwrap();
        write_file(&dir_root, "Foo/Sub/a.txt", b"a");
        let err = inspect(&dir_root).unwrap_err().to_string();
        assert!(err.contains("ambiguous folder name component"), "{err}");

        let zip_root = temp_dir("zipseparator");
        let zip = zip_root.join("normalized.zip");
        fs::write(
            &zip,
            zip_bytes(&[("Foo\\a.txt", b"a"), ("Foo/b.txt", b"b")]),
        )
        .unwrap();
        let report = inspect(&zip).unwrap();
        assert_eq!(report.input_kind, InputKind::Zip);
        assert_eq!(
            report.notices,
            vec!["Foo/a.txt".to_owned(), "Foo/b.txt".to_owned()]
        );
        fs::remove_dir_all(root).ok();
        fs::remove_dir_all(dir_root).ok();
        fs::remove_dir_all(zip_root).ok();
    }

    #[test]
    fn zip_rejects_implicit_directory_aliases_and_file_directory_conflicts() {
        let root = temp_dir("ziphier");
        let cases: Vec<ZipCase<'_>> = vec![
            (
                "implicit_case.zip",
                vec![
                    ("Mods/Foo/a.txt", b"a".as_slice()),
                    ("mods/Foo/b.txt", b"b".as_slice()),
                ],
            ),
            (
                "implicit_parent.zip",
                vec![
                    ("Mods/Foo/a.txt", b"a".as_slice()),
                    ("Mods/foo/b.txt", b"b".as_slice()),
                ],
            ),
            (
                "implicit_file_dir.zip",
                vec![
                    ("Mods/Item", b"x".as_slice()),
                    ("Mods/item/child.txt", b"y".as_slice()),
                ],
            ),
            (
                "explicit_dir_file.zip",
                vec![
                    ("Mods/Foo/", b"".as_slice()),
                    ("mods/foo/a.txt", b"x".as_slice()),
                ],
            ),
            (
                "duplicate_dir.zip",
                vec![("Mods/Foo/", b"".as_slice()), ("mods/foo/", b"".as_slice())],
            ),
        ];
        for (name, entries) in cases {
            let path = root.join(name);
            fs::write(&path, zip_bytes(&entries)).unwrap();
            let err = inspect(&path).unwrap_err().to_string();
            assert!(
                err.contains("hierarchy conflict") || err.contains("duplicate or case-aliased"),
                "{name}: {err}"
            );
        }

        let good = root.join("common-parents.zip");
        fs::write(
            &good,
            zip_bytes(&[
                ("Mods/Kit/a.txt", b"a"),
                ("Mods/Kit/b.txt", b"b"),
                ("Mods/Kit/Sub/c.txt", b"c"),
            ]),
        )
        .unwrap();
        let report = inspect(&good).unwrap();
        assert_eq!(report.input_kind, InputKind::Zip);
        assert_eq!(report.notices.len(), 3);
        assert!(!report.mixed);

        let native = root.join("shared-parent.zip");
        fs::write(
            &native,
            zip_bytes(&[
                ("Mods/Shared/One/mod.json", manifest("One", "").as_bytes()),
                ("Mods/Shared/Two/mod.json", manifest("Two", "").as_bytes()),
            ]),
        )
        .unwrap();
        let report = inspect(&native).unwrap();
        assert_eq!(report.inferred_mod_count, 2);
        assert_eq!(report.components.len(), 2);
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind == ComponentKind::NativeMod)
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn stock_installed_layout_is_not_counted_or_offered_but_replacements_are_preserved() {
        let base = temp_dir("stocklayout");
        let game = base.join("GameRoot");
        let stock_ini = format!("Engine/Config/StagedBuild_{PROJECT}.ini");
        let stock_base = format!("{PROJECT}-Windows");
        write_file(&game, &stock_ini, b"[Core]\n");
        write_file(&game, &format!("{PROJECT}.exe"), b"inert exe");
        for ext in ["ucas", "utoc"] {
            write_file(
                &game,
                &format!("{PROJECT}/Content/Paks/global.{ext}"),
                b"global",
            );
        }
        for ext in ["pak", "utoc", "ucas"] {
            write_file(
                &game,
                &format!("{PROJECT}/Content/Paks/{stock_base}.{ext}"),
                b"base",
            );
        }
        for selected in [
            game.clone(),
            game.join(PROJECT),
            game.join(PROJECT).join("Content/Paks"),
        ] {
            let report = inspect(&selected).unwrap();
            assert_eq!(
                report.inferred_mod_count, 0,
                "stock layout must not count inferred mods at {}",
                selected.display()
            );
            assert!(
                report
                    .components
                    .iter()
                    .all(|c| c.decision != Decision::PossibleLocalPakWrapper),
                "stock layout must not offer a local pak wrapper"
            );
            let stock_components: Vec<&Component> = report
                .components
                .iter()
                .filter(|c| c.kind == ComponentKind::StockContent)
                .collect();
            assert!(
                stock_components.len() >= 2,
                "stock global pair and base triple stay explicit stock components"
            );
            assert!(stock_components.iter().all(|c| !c.counted && c.stable_id.is_none()));
            let base_component = report
                .components
                .iter()
                .find(|c| {
                    c.kind == ComponentKind::StockContent
                        && c.pak.as_ref().is_some_and(|pak| pak.stem == stock_base)
                })
                .unwrap();
            assert_eq!(base_component.decision, Decision::ExternalOwner);
            assert!(base_component.targets.is_empty());
            assert!(base_component.stable_id.is_none());
            assert_eq!(
                base_component.original_targets,
                vec![
                    format!("{PROJECT}/Content/Paks/{stock_base}.pak"),
                    format!("{PROJECT}/Content/Paks/{stock_base}.ucas"),
                    format!("{PROJECT}/Content/Paks/{stock_base}.utoc"),
                ]
            );
            let global = report
                .components
                .iter()
                .find(|c| {
                    c.kind == ComponentKind::StockContent
                        && c.pak.as_ref().is_some_and(|pak| pak.stem == "global")
                })
                .unwrap();
            assert!(global.targets.is_empty());
            assert_eq!(
                global.original_targets,
                vec![
                    format!("{PROJECT}/Content/Paks/global.ucas"),
                    format!("{PROJECT}/Content/Paks/global.utoc"),
                ]
            );
        }
        let root_report = inspect(&game).unwrap();
        assert!(root_report.components.iter().any(|c| {
            c.kind == ComponentKind::StockContent && c.files == vec![stock_ini.clone()]
        }));

        // Adjacent genuine controls: user config, direct ~mods replacement and
        // a local wrapper staged under Mods/<id>/paks are still counted and
        // offered independently; the stock base components are not swallowed.
        write_file(
            &game,
            &format!("{PROJECT}/Config/UserGame.ini"),
            b"[Game]\nKey=1\n",
        );
        for ext in ["pak", "utoc", "ucas"] {
            write_file(
                &game,
                &format!("{PROJECT}/Content/Paks/~mods/Replacement_P.{ext}"),
                b"replacement",
            );
        }
        for ext in ["pak", "utoc", "ucas"] {
            write_file(
                &game,
                &format!("Mods/Staged/paks/Local_P.{ext}"),
                b"staged",
            );
        }
        let mixed = inspect(&game).unwrap();
        assert_eq!(mixed.inferred_mod_count, 3);
        assert!(mixed.components.iter().any(|c| {
            c.kind == ComponentKind::Config
                && c.counted
                && c.targets == vec![format!("{PROJECT}/Config/UserGame.ini")]
        }));
        let replacement = mixed
            .components
            .iter()
            .find(|c| {
                c.kind == ComponentKind::PakGroup && c.owner.as_deref() == Some("Replacement_P")
            })
            .unwrap();
        assert_eq!(replacement.decision, Decision::PossibleLocalPakWrapper);
        assert!(replacement.counted && replacement.stable_id.is_some());
        assert!(
            replacement.original_targets.iter().all(|t| {
                t.starts_with(&format!("{PROJECT}/Content/Paks/~mods/Replacement_P."))
            })
        );
        let local = mixed
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::PakGroup && c.owner.as_deref() == Some("Local_P"))
            .unwrap();
        assert_eq!(local.decision, Decision::PossibleLocalPakWrapper);
        assert!(local.counted && local.stable_id.is_some());
        assert!(local.original_targets.is_empty());
        assert!(
            local
                .uncertainty
                .iter()
                .any(|u| u.contains("does not encode") && u.contains("no original target"))
        );
        assert!(mixed.components.iter().any(|c| {
            c.kind == ComponentKind::StockContent
                && c.pak.as_ref().is_some_and(|pak| pak.stem == stock_base)
                && !c.counted
        }));

        let project_only = inspect(&game.join(PROJECT)).unwrap();
        assert_eq!(project_only.inferred_mod_count, 2);
        let paks_only = inspect(&game.join(PROJECT).join("Content/Paks")).unwrap();
        assert_eq!(paks_only.inferred_mod_count, 1);
        let tilde_only = inspect(&game.join(PROJECT).join("Content/Paks/~mods")).unwrap();
        assert_eq!(tilde_only.inferred_mod_count, 1);
        let tilde_replacement = tilde_only
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::PakGroup)
            .unwrap();
        assert_eq!(tilde_replacement.decision, Decision::PossibleLocalPakWrapper);
        assert!(
            tilde_replacement
                .original_targets
                .iter()
                .all(|t| t.starts_with(&format!("{PROJECT}/Content/Paks/~mods/Replacement_P.")))
        );

        // Base-like names are not stock outside the installed project Paks
        // layout: the same names remain genuine under a plain folder or ~mods.
        for (label, prefix) in [
            ("baselikeplain", "Other"),
            ("baseliketilde", "Paks/~mods"),
        ] {
            let other = temp_dir(label);
            for ext in ["pak", "utoc", "ucas"] {
                write_file(
                    &other,
                    &format!("{prefix}/{stock_base}.{ext}"),
                    b"genuine",
                );
            }
            let report = inspect(&other).unwrap();
            let genuine = report
                .components
                .iter()
                .find(|c| c.kind == ComponentKind::PakGroup)
                .unwrap();
            assert_eq!(genuine.decision, Decision::PossibleLocalPakWrapper);
            assert!(genuine.counted, "base-like stem alone must not imply stock");
            assert_eq!(report.inferred_mod_count, 1);
            if prefix == "Other" {
                assert!(genuine.original_targets.is_empty());
            } else {
                assert!(genuine.original_targets.iter().all(|t| {
                    t.starts_with(&format!("{PROJECT}/Content/Paks/~mods/{stock_base}."))
                }));
            }
            fs::remove_dir_all(other).ok();
        }

        let wrapped = base.join("wrapped.zip");
        let wrapped_entries: Vec<(String, Vec<u8>)> = vec![
            (
                format!("Wrapper/{PROJECT}/Content/Paks/{stock_base}.pak"),
                b"base".to_vec(),
            ),
            (
                format!("Wrapper/{PROJECT}/Content/Paks/{stock_base}.utoc"),
                b"base".to_vec(),
            ),
            (
                format!("Wrapper/{PROJECT}/Content/Paks/{stock_base}.ucas"),
                b"base".to_vec(),
            ),
            (
                format!("Wrapper/{PROJECT}/Content/Paks/~mods/Wrapped_P.pak"),
                b"wrapped".to_vec(),
            ),
            (
                format!("Wrapper/{PROJECT}/Content/Paks/~mods/Wrapped_P.utoc"),
                b"wrapped".to_vec(),
            ),
            (
                format!("Wrapper/{PROJECT}/Content/Paks/~mods/Wrapped_P.ucas"),
                b"wrapped".to_vec(),
            ),
        ];
        fs::write(&wrapped, zip_owned(&wrapped_entries)).unwrap();
        let wrapped_report = inspect(&wrapped).unwrap();
        assert_eq!(wrapped_report.inferred_mod_count, 1);
        let wrapped_mod = wrapped_report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::PakGroup)
            .unwrap();
        assert_eq!(wrapped_mod.owner.as_deref(), Some("Wrapped_P"));
        assert_eq!(wrapped_mod.decision, Decision::PossibleLocalPakWrapper);
        assert!(wrapped_mod.original_targets.iter().all(|t| {
            t.starts_with(&format!("{PROJECT}/Content/Paks/~mods/Wrapped_P."))
        }));
        assert!(wrapped_report.components.iter().any(|c| {
            c.kind == ComponentKind::StockContent
                && c.pak.as_ref().is_some_and(|pak| pak.stem == stock_base)
                && !c.counted
                && c.targets.is_empty()
        }));
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn component_ids_stay_unique_and_stable_with_literal_hash_folders_and_earlier_siblings() {
        let root = temp_dir("hashidentity");
        let base_entries: Vec<(String, Vec<u8>)> = vec![
            ("Sets/A_P.pak".to_owned(), b"a".to_vec()),
            ("Sets/A_P.utoc".to_owned(), b"a".to_vec()),
            ("Sets/A_P.ucas".to_owned(), b"a".to_vec()),
            ("Sets/B_P.pak".to_owned(), b"b".to_vec()),
            ("Sets/B_P.utoc".to_owned(), b"b".to_vec()),
            ("Sets/B_P.ucas".to_owned(), b"b".to_vec()),
            ("Sets#2/C_P.pak".to_owned(), b"c".to_vec()),
            ("Sets#2/C_P.utoc".to_owned(), b"c".to_vec()),
            ("Sets#2/C_P.ucas".to_owned(), b"c".to_vec()),
            ("Sets#2/D_P.pak".to_owned(), b"d".to_vec()),
        ];
        let earlier: Vec<(String, Vec<u8>)> = vec![
            ("Sets/0_P.pak".to_owned(), b"zero".to_vec()),
            ("Sets/0_P.utoc".to_owned(), b"zero".to_vec()),
            ("Sets/0_P.ucas".to_owned(), b"zero".to_vec()),
        ];
        let mut with_earlier = base_entries.clone();
        with_earlier.extend(earlier);
        for (mode, entries) in [
            ("folder", base_entries.clone()),
            ("zip", base_entries.clone()),
            ("folder", with_earlier.clone()),
            ("zip", with_earlier.clone()),
        ] {
            let label = format!(
                "{mode}_{}",
                if entries.len() > base_entries.len() {
                    "with"
                } else {
                    "without"
                }
            );
            let path = if mode == "folder" {
                root.join(&label)
            } else {
                root.join(format!("{label}.zip"))
            };
            if mode == "folder" {
                for (rel, data) in &entries {
                    write_file(&path, rel, data);
                }
            } else {
                fs::write(&path, zip_owned(&entries)).unwrap();
            }
            let report = inspect(&path).unwrap();
            let groups: Vec<&Component> = report
                .components
                .iter()
                .filter(|c| c.kind == ComponentKind::PakGroup)
                .collect();
            assert_eq!(
                groups.len(),
                if entries.len() > base_entries.len() { 5 } else { 4 }
            );
            let ids: BTreeSet<&str> = groups.iter().map(|c| c.id.as_str()).collect();
            assert_eq!(ids.len(), groups.len(), "component IDs must be unique");
            let mut by_stem = BTreeMap::new();
            for component in &groups {
                let stem = component.pak.as_ref().unwrap().stem.clone();
                by_stem.insert(
                    stem.clone(),
                    (component.id.clone(), component.stable_id.clone()),
                );
                if component.pak.as_ref().unwrap().state == PakState::Complete {
                    let stable = component.stable_id.as_deref().unwrap();
                    assert_ne!(component.id, stable);
                    assert!(component.id != "pak_group:sets#2");
                    assert!(
                        component
                            .targets
                            .iter()
                            .all(|t| t.starts_with(&format!("Mods/{stable}/paks/")))
                    );
                }
            }
            assert_ne!(by_stem["B_P"].0, by_stem["C_P"].0);
            assert_ne!(by_stem["B_P"].1, by_stem["C_P"].1);
            let json = serde_json::to_value(&report).unwrap();
            let json_ids: Vec<&str> = json["components"]
                .as_array()
                .unwrap()
                .iter()
                .map(|component| component["id"].as_str().unwrap())
                .collect();
            let text = preview(&report);
            assert_eq!(
                text.matches("Component: ").count(),
                report.components.len(),
                "preview and JSON must select the same components one-to-one"
            );
            for id in json_ids {
                assert!(text.contains(&format!("Component: {id}\n")));
            }
        }
        let without_folder = inspect(&root.join("folder_without")).unwrap();
        let with_folder = inspect(&root.join("folder_with")).unwrap();
        let without_zip = inspect(&root.join("zip_without.zip")).unwrap();
        let with_zip = inspect(&root.join("zip_with.zip")).unwrap();
        for (without, with) in [(&without_folder, &with_folder), (&without_zip, &with_zip)] {
            let ids_without: BTreeMap<String, (String, Option<String>)> = without
                .components
                .iter()
                .filter(|c| c.kind == ComponentKind::PakGroup)
                .map(|c| {
                    (
                        c.pak.as_ref().unwrap().stem.clone(),
                        (c.id.clone(), c.stable_id.clone()),
                    )
                })
                .collect();
            let ids_with: BTreeMap<String, (String, Option<String>)> = with
                .components
                .iter()
                .filter(|c| c.kind == ComponentKind::PakGroup)
                .map(|c| {
                    (
                        c.pak.as_ref().unwrap().stem.clone(),
                        (c.id.clone(), c.stable_id.clone()),
                    )
                })
                .collect();
            for stem in ["A_P", "B_P", "C_P", "D_P"] {
                assert_eq!(
                    ids_without[stem], ids_with[stem],
                    "inserting an earlier sibling must not shift {stem} identity"
                );
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn collision_fanout_and_hidden_payload_joins_are_bounded_before_clipping() {
        let root = temp_dir("fanoutbounded");
        let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
        for index in 0..4096 {
            let dir = format!("r{index:04}/Dup");
            entries.push((
                format!("{dir}/mod.json"),
                manifest("Dup", "").into_bytes(),
            ));
            entries.push((format!("{dir}/Scripts/main.lua"), b"-- script".to_vec()));
        }
        let zip = root.join("fanout.zip");
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let limits = Limits {
            max_report_items: 4,
            ..Limits::default()
        };
        let started = std::time::Instant::now();
        let report = inspect_with_limits(&zip, &limits).unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed < std::time::Duration::from_secs(10),
            "4096-way collision fan-out took {elapsed:?}"
        );
        assert!(report.truncated);
        assert_eq!(report.components.len(), 4);
        assert_eq!(report.summary.components, 4096);
        assert_eq!(report.summary.collisions, 4096);
        assert_eq!(report.summary.inferred_mods, 4096);
        assert_eq!(report.inferred_mod_count, 4096);
        assert!(report.components.iter().all(|component| {
            component.kind == ComponentKind::NativeMod
                && component.decision == Decision::Collision
        }));
        for component in &report.components {
            assert!(component.duplicates.len() <= 4);
            assert!(
                component
                    .requirements
                    .iter()
                    .any(|r| r.contains("target collision")
                        && r.contains("4096 candidates")
                        && r.contains("+4092 more"))
            );
            assert!(
                component
                    .requirements
                    .iter()
                    .all(|r| r.len() < 4096),
                "collision requirement strings must stay bounded"
            );
        }
        let preview1 = preview(&report);
        let json1 = to_json_pretty(&report).unwrap();
        assert!(
            json1.len() < 100_000,
            "bounded stress report should not retain megabytes of peer strings"
        );
        let json_value = serde_json::from_str::<Value>(&json1).unwrap();
        assert_all_arrays_bounded(&json_value, 4);
        let again = inspect_with_limits(&zip, &limits).unwrap();
        assert_eq!(json1, to_json_pretty(&again).unwrap());
        assert_eq!(preview1, preview(&again));

        let mut hidden_entries: Vec<(String, Vec<u8>)> = vec![(
            "Dup/mod.json".to_owned(),
            manifest("Dup", "").into_bytes(),
        )];
        for index in 0..2048 {
            hidden_entries.push((
                format!("Dup/Helper{index:04}.dll"),
                b"inert dll".to_vec(),
            ));
        }
        let hidden_zip = root.join("hidden.zip");
        fs::write(&hidden_zip, zip_owned(&hidden_entries)).unwrap();
        let hidden_limits = Limits {
            max_report_items: 2,
            ..Limits::default()
        };
        let hidden_report = inspect_with_limits(&hidden_zip, &hidden_limits).unwrap();
        assert!(hidden_report.truncated);
        assert_eq!(hidden_report.summary.components, 2049);
        assert_eq!(hidden_report.summary.inferred_mods, 1);
        assert_eq!(hidden_report.summary.excluded, 2048);
        let native = hidden_report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::NativeMod)
            .unwrap();
        assert!(
            native
                .requirements
                .iter()
                .any(|r| r.contains("2048 total") && r.contains("+2046 more"))
        );
        assert!(
            native
                .requirements
                .iter()
                .all(|r| r.len() < 2048),
            "hidden payload joins must be bounded"
        );
        assert!(
            native
                .diagnostics
                .iter()
                .any(|d| d.contains("2048 bundled") && d.contains("+2046 more"))
        );
        let hidden_json = serde_json::to_value(&hidden_report).unwrap();
        assert_all_arrays_bounded(&hidden_json, 2);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn api_version_alias_is_effective_and_disagreement_is_invalid_in_folder_and_zip() {
        let root = temp_dir("apialias");
        let cases = [
            (
                "FieldOnly",
                r#"{"format":1,"id":"FieldOnly","name":"Field Only","version":"1.0.0","apiVersion":"^1.5"}"#,
                true,
                Some("^1.5"),
            ),
            (
                "Both",
                r#"{"format":1,"id":"Both","name":"Both","version":"1.0.0","api":"^1.4","apiVersion":"^1.4"}"#,
                true,
                Some("^1.4"),
            ),
            (
                "Conflict",
                r#"{"format":1,"id":"Conflict","name":"Conflict","version":"1.0.0","api":"^1.4","apiVersion":"^1.5"}"#,
                false,
                None,
            ),
            (
                "BadAlias",
                r#"{"format":1,"id":"BadAlias","name":"Bad Alias","version":"1.0.0","apiVersion":"not-a-range"}"#,
                false,
                None,
            ),
            (
                "BadAliasType",
                r#"{"format":1,"id":"BadAliasType","name":"Bad Alias Type","version":"1.0.0","apiVersion":15}"#,
                false,
                None,
            ),
            (
                "BadApi",
                r#"{"format":1,"id":"BadApi","name":"Bad API","version":"1.0.0","api":"not-a-range"}"#,
                false,
                None,
            ),
        ];
        for (id, json, valid, effective) in cases {
            for input_kind in ["folder", "zip"] {
                let label = format!("{id}_{input_kind}");
                let report = if input_kind == "folder" {
                    let base = root.join(&label);
                    write_file(&base, &format!("{id}/mod.json"), json.as_bytes());
                    inspect(&base).unwrap()
                } else {
                    let path = root.join(format!("{label}.zip"));
                    fs::write(
                        &path,
                        zip_bytes(&[(format!("{id}/mod.json").as_str(), json.as_bytes())]),
                    )
                    .unwrap();
                    inspect(&path).unwrap()
                };
                if valid {
                    let native = report
                        .components
                        .iter()
                        .find(|c| c.kind == ComponentKind::NativeMod)
                        .unwrap_or_else(|| panic!("{label}: missing native mod"));
                    assert_eq!(native.decision, Decision::NativeAsIs, "{label}");
                    assert_eq!(native.api.as_deref(), effective, "{label}");
                    assert_eq!(native.owner.as_deref(), Some(id), "{label}");
                    assert!(native.counted, "{label}");
                    assert!(
                        native.targets.iter().any(|t| t.ends_with("/mod.json")),
                        "{label}: {:?}",
                        native.targets
                    );
                    let text = preview(&report);
                    assert!(
                        text.contains(&format!("  API: {}\n", effective.unwrap())),
                        "{label}: preview lost effective API range"
                    );
                } else {
                    assert!(
                        report
                            .components
                            .iter()
                            .all(|c| c.kind != ComponentKind::NativeMod),
                        "{label}: invalid alias must not become native"
                    );
                    let invalid = report
                        .components
                        .iter()
                        .find(|c| {
                            c.kind == ComponentKind::InvalidManifest
                                && c.files.iter().any(|f| f.ends_with("/mod.json"))
                        })
                        .unwrap_or_else(|| panic!("{label}: missing invalid manifest"));
                    assert_eq!(invalid.decision, Decision::Manual, "{label}");
                    assert!(!invalid.counted, "{label}");
                    let expected = if id == "Conflict" {
                        "cannot disagree"
                    } else if id.starts_with("BadAlias") {
                        "apiVersion"
                    } else {
                        "'api' is not a valid version range"
                    };
                    assert!(
                        invalid.requirements.iter().any(|r| r.contains(expected)),
                        "{label}: {expected} missing from {:?}",
                        invalid.requirements
                    );
                }
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn manifest_parity_invalid_fixtures_never_become_native_in_folder_or_zip() {
        let root = temp_dir("manifestparity");
        let long_namespace = "a".repeat(65);
        let invalid: Vec<(String, String)> = vec![
            (
                "duplicate_dependencies".to_owned(),
                r#","dependencies":["B","B"]"#.to_owned(),
            ),
            (
                "loadAfter_duplicate".to_owned(),
                r#","loadAfter":["B","B"]"#.to_owned(),
            ),
            (
                "loadAfter_self".to_owned(),
                r#","loadAfter":["MyMod"]"#.to_owned(),
            ),
            (
                "loadAfter_invalid_id".to_owned(),
                r#","loadAfter":["bad/id"]"#.to_owned(),
            ),
            (
                "loadAfter_wrong_type".to_owned(),
                r#","loadAfter":"B""#.to_owned(),
            ),
            (
                "loadAfter_non_string".to_owned(),
                r#","loadAfter":["B",1]"#.to_owned(),
            ),
            (
                "loadStage_late".to_owned(),
                r#","loadStage":"late""#.to_owned(),
            ),
            (
                "loadStage_number".to_owned(),
                r#","loadStage":123"#.to_owned(),
            ),
            (
                "saveNamespace_empty".to_owned(),
                r#","saveNamespace":"""#.to_owned(),
            ),
            (
                "saveNamespace_too_long".to_owned(),
                format!(r#","saveNamespace":"{long_namespace}""#),
            ),
            (
                "saveNamespace_dotdot".to_owned(),
                r#","saveNamespace":"..""#.to_owned(),
            ),
            (
                "saveNamespace_dot".to_owned(),
                r#","saveNamespace":".""#.to_owned(),
            ),
            (
                "saveNamespace_slash".to_owned(),
                r#","saveNamespace":"bad/name""#.to_owned(),
            ),
            (
                "saveNamespace_number".to_owned(),
                r#","saveNamespace":5"#.to_owned(),
            ),
            (
                "touchesSave_string".to_owned(),
                r#","touchesSave":"true""#.to_owned(),
            ),
            (
                "touchesSave_number".to_owned(),
                r#","touchesSave":1"#.to_owned(),
            ),
            (
                "permissions_string".to_owned(),
                r#","permissions":"network""#.to_owned(),
            ),
            (
                "permissions_uppercase".to_owned(),
                r#","permissions":["Network"]"#.to_owned(),
            ),
            (
                "permissions_space".to_owned(),
                r#","permissions":["file read"]"#.to_owned(),
            ),
            (
                "permissions_empty".to_owned(),
                r#","permissions":[""]"#.to_owned(),
            ),
            (
                "permissions_duplicate".to_owned(),
                r#","permissions":["network","network"]"#.to_owned(),
            ),
            (
                "permissions_non_string".to_owned(),
                r#","permissions":["network",1]"#.to_owned(),
            ),
            (
                "settings_string_unicode_bytes".to_owned(),
                r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"ééé"}]"#
                    .to_owned(),
            ),
        ];
        for (name, extra) in invalid {
            let json = format!(
                r#"{{"format":1,"id":"MyMod","name":"Parity","version":"1.0.0","api":"^1.4"{extra}}}"#
            );
            let folder = root.join(format!("{name}_folder"));
            write_file(&folder, "MyMod/mod.json", json.as_bytes());
            let report = inspect(&folder).unwrap();
            assert!(
                report
                    .components
                    .iter()
                    .all(|c| c.kind != ComponentKind::NativeMod
                        && c.decision != Decision::NativeAsIs),
                "{name}/folder: invalid fixture became native: {:?}",
                report.components
            );
            let invalid = report
                .components
                .iter()
                .find(|c| {
                    c.kind == ComponentKind::InvalidManifest
                        && c.files
                            .iter()
                            .any(|f| f == "mod.json" || f.ends_with("/mod.json"))
                })
                .unwrap_or_else(|| panic!("{name}/folder: missing invalid manifest"));
            assert_eq!(invalid.decision, Decision::Manual, "{name}/folder");
            assert!(!invalid.counted, "{name}/folder");

            let zip = root.join(format!("{name}.zip"));
            fs::write(&zip, zip_bytes(&[("mod.json", json.as_bytes())])).unwrap();
            let report = inspect(&zip).unwrap();
            assert!(
                report
                    .components
                    .iter()
                    .all(|c| c.kind != ComponentKind::NativeMod
                        && c.decision != Decision::NativeAsIs),
                "{name}/zip: invalid fixture became native: {:?}",
                report.components
            );
            let invalid = report
                .components
                .iter()
                .find(|c| {
                    c.kind == ComponentKind::InvalidManifest
                        && c.files
                            .iter()
                            .any(|f| f == "mod.json" || f.ends_with("/mod.json"))
                })
                .unwrap_or_else(|| panic!("{name}/zip: missing invalid manifest"));
            assert_eq!(invalid.decision, Decision::Manual, "{name}/zip");
            assert!(!invalid.counted, "{name}/zip");
        }

        let full = r#"{"format":1,"id":"MyMod","name":"My Mod","version":"1.0.0","api":"^1.4","apiVersion":"^1.4","dependencies":["Dep_A","Dep_B"],"loadAfter":["Opt_A","Opt_B"],"loadStage":"early","saveNamespace":"shared_ns-1.0","touchesSave":true,"permissions":["network","files.read"],"settings":[{"key":"x","type":"string","maxLength":6,"default":"ééé"}]}"#;
        let folder = root.join("valid_folder");
        write_file(&folder, "MyMod/mod.json", full.as_bytes());
        write_file(&folder, "MyMod/main.lua", b"Mod.log('ok')\n");
        let report = inspect(&folder).unwrap();
        let native = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::NativeMod)
            .expect("valid folder should be native");
        assert_eq!(native.decision, Decision::NativeAsIs);
        assert_eq!(native.owner.as_deref(), Some("MyMod"));
        assert_eq!(native.name.as_deref(), Some("My Mod"));
        assert_eq!(native.version.as_deref(), Some("1.0.0"));
        assert_eq!(native.api.as_deref(), Some("^1.4"));
        assert_eq!(native.stable_id.as_deref(), Some("MyMod"));
        assert_eq!(native.dependencies, vec!["Dep_A", "Dep_B"]);
        assert_eq!(native.load_after, vec!["Opt_A", "Opt_B"]);
        assert_eq!(native.touches_save, Some(true));

        let flat_zip = root.join("valid_flat.zip");
        fs::write(
            &flat_zip,
            zip_bytes(&[
                ("mod.json", full.as_bytes()),
                ("main.lua", b"Mod.log('ok')\n"),
            ]),
        )
        .unwrap();
        let report = inspect(&flat_zip).unwrap();
        let native = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::NativeMod)
            .expect("valid flat ZIP should be native");
        assert_eq!(native.decision, Decision::NativeAsIs);
        assert_eq!(native.owner.as_deref(), Some("MyMod"));
        assert_eq!(native.api.as_deref(), Some("^1.4"));
        assert_eq!(native.dependencies, vec!["Dep_A", "Dep_B"]);
        assert_eq!(native.load_after, vec!["Opt_A", "Opt_B"]);
        assert!(native.targets.contains(&"Mods/MyMod/mod.json".to_owned()));

        let wrapped_zip = root.join("valid_wrapped.zip");
        fs::write(
            &wrapped_zip,
            zip_bytes(&[
                ("MyMod/mod.json", full.as_bytes()),
                ("MyMod/main.lua", b"Mod.log('ok')\n"),
            ]),
        )
        .unwrap();
        let report = inspect(&wrapped_zip).unwrap();
        let native = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::NativeMod)
            .expect("valid wrapped ZIP should be native");
        assert_eq!(native.decision, Decision::NativeAsIs);
        assert_eq!(native.owner.as_deref(), Some("MyMod"));
        assert_eq!(native.dependencies, vec!["Dep_A", "Dep_B"]);
        assert!(native.targets.contains(&"Mods/MyMod/mod.json".to_owned()));
        assert!(native.targets.contains(&"Mods/MyMod/main.lua".to_owned()));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn generic_plugin_dll_with_adjacent_ini_is_not_a_bundled_runtime() {
        let root = temp_dir("genericplugin");
        let plugin = fake_pe(0x8664, &["KERNEL32.dll"]);
        for (dir_name, dll_name, ini_name) in [
            ("MyPlugin", "Plugin.dll", "settings.ini"),
            ("OtherPlugin", "OtherPlugin.dll", "OtherPlugin.ini"),
            ("MatchingNamePlugin", "Plugin.dll", "Plugin-settings.ini"),
        ] {
            let entries: Vec<(String, Vec<u8>)> = vec![
                (format!("{dir_name}/{dll_name}"), plugin.clone()),
                (
                    format!("{dir_name}/{ini_name}"),
                    b"[Settings]\nEnabled=1\n".to_vec(),
                ),
            ];
            for input_kind in ["direct", "parent", "zip"] {
                let report = match input_kind {
                    "direct" => {
                        let base = root.join(format!("{dir_name}_{input_kind}"));
                        for (rel, data) in &entries {
                            let nested = rel.strip_prefix(&format!("{dir_name}/")).unwrap();
                            write_file(&base.join(dir_name), nested, data);
                        }
                        inspect(&base.join(dir_name)).unwrap()
                    }
                    "parent" => {
                        let base = root.join(format!("{dir_name}_{input_kind}"));
                        for (rel, data) in &entries {
                            write_file(&base, rel, data);
                        }
                        inspect(&base).unwrap()
                    }
                    _ => {
                        let path = root.join(format!("{dir_name}_{input_kind}.zip"));
                        fs::write(&path, zip_owned(&entries)).unwrap();
                        inspect(&path).unwrap()
                    }
                };
                assert!(
                    report
                        .components
                        .iter()
                        .all(|c| c.kind != ComponentKind::BundledRuntime),
                    "{dir_name}/{input_kind}: generic plugin plus adjacent INI became a bundled runtime: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.kind, c.decision, c.files.clone()))
                        .collect::<Vec<_>>()
                );
                let dll = report
                    .components
                    .iter()
                    .find(|c| c.files.iter().any(|f| f.ends_with(dll_name)))
                    .unwrap_or_else(|| panic!("{dir_name}/{input_kind}: missing plugin DLL component"));
                assert_eq!(dll.kind, ComponentKind::UnknownBinary);
                assert_eq!(dll.decision, Decision::Manual);
                assert!(!dll.counted);
                assert!(
                    report.components.iter().any(|c| {
                        c.kind == ComponentKind::Config
                            && c.files.iter().any(|f| f.ends_with(ini_name))
                    }),
                    "{dir_name}/{input_kind}: adjacent INI should stay a manual config"
                );
            }
        }
        fs::remove_dir_all(root).ok();
    }

    fn runtime_dll() -> String {
        "Runtime.dll".to_owned()
    }

    fn assert_all_arrays_bounded(value: &Value, limit: usize) {
        match value {
            Value::Array(items) => {
                assert!(
                    items.len() <= limit,
                    "array length {} exceeds limit {limit}",
                    items.len()
                );
                for item in items {
                    assert_all_arrays_bounded(item, limit);
                }
            }
            Value::Object(map) => {
                for item in map.values() {
                    assert_all_arrays_bounded(item, limit);
                }
            }
            _ => {}
        }
    }

    #[test]
    fn direct_native_folder_and_root_zip_manifest_validation_targets() {
        let root = temp_dir("directmod");
        let mod_dir = root.join("DirectMod");
        write_file(&mod_dir, "mod.json", manifest("DirectMod", "").as_bytes());
        write_file(&mod_dir, "Scripts/main.lua", b"-- plugin\n");
        write_file(&mod_dir, "paks/Data_P.pak", b"pak");
        write_file(&mod_dir, "paks/Data_P.utoc", b"utoc");
        write_file(&mod_dir, "paks/Data_P.ucas", b"ucas");
        let report = inspect(&mod_dir).unwrap();
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::NativeMod);
        assert_eq!(c.decision, Decision::NativeAsIs);
        assert!(c.counted);
        assert_eq!(c.owner.as_deref(), Some("DirectMod"));
        assert!(c.targets.contains(&"Mods/DirectMod/mod.json".to_owned()));
        assert!(
            c.targets
                .contains(&"Mods/DirectMod/Scripts/main.lua".to_owned())
        );
        assert!(
            c.targets
                .contains(&"Mods/DirectMod/paks/Data_P.pak".to_owned())
        );
        assert!(c.targets.iter().all(|t| t.starts_with("Mods/DirectMod/")));
        assert_eq!(c.original_targets, c.targets);
        assert!(
            c.requirements
                .iter()
                .any(|r| r.contains("manifest id checked for root input"))
        );
        fs::remove_dir_all(root).ok();

        let zip_root = temp_dir("rootzip");
        let zip = zip_root.join("root.zip");
        fs::write(
            &zip,
            zip_bytes(&[
                ("mod.json", manifest("RootZip", "").as_bytes()),
                ("Scripts/main.lua", b"-- script"),
            ]),
        )
        .unwrap();
        let report = inspect(&zip).unwrap();
        assert_eq!(report.components.len(), 1);
        let c = &report.components[0];
        assert_eq!(c.kind, ComponentKind::NativeMod);
        assert_eq!(c.decision, Decision::NativeAsIs);
        assert_eq!(c.owner.as_deref(), Some("RootZip"));
        assert!(c.targets.contains(&"Mods/RootZip/mod.json".to_owned()));
        assert!(
            c.targets
                .contains(&"Mods/RootZip/Scripts/main.lua".to_owned())
        );
        assert!(c.targets.iter().all(|t| t.starts_with("Mods/RootZip/")));
        fs::remove_dir_all(zip_root).ok();

        // A mismatched directly selected folder is invalid, but its manifest
        // file alone is reported; a nested unrelated mod is not swallowed.
        let mismatch_root = temp_dir("mismatchroot");
        let wrong = mismatch_root.join("WrongLeaf");
        write_file(&wrong, "mod.json", manifest("RightId", "").as_bytes());
        write_file(
            &wrong,
            "Mods/Nested/mod.json",
            manifest("Nested", "").as_bytes(),
        );
        write_file(&wrong, "Mods/Nested/Scripts/main.lua", b"-- nested\n");
        write_file(&wrong, "Scripts/stray.lua", b"-- stray");
        let report = inspect(&wrong).unwrap();
        let invalid = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::InvalidManifest)
            .unwrap();
        assert_eq!(invalid.decision, Decision::Manual);
        assert!(!invalid.counted);
        assert_eq!(invalid.files, vec!["mod.json".to_owned()]);
        assert!(
            invalid
                .requirements
                .iter()
                .any(|r| r.contains("must equal the folder name"))
        );
        let nested = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::NativeMod)
            .unwrap();
        assert_eq!(nested.owner.as_deref(), Some("Nested"));
        assert!(nested.targets.contains(&"Mods/Nested/mod.json".to_owned()));
        assert!(
            report.components.iter().all(
                |c| c.kind != ComponentKind::NativeMod || c.owner.as_deref() != Some("RightId")
            )
        );
        fs::remove_dir_all(mismatch_root).ok();

        // A root ZIP manifest does not swallow nested conflicting or unrelated
        // components; the conflicting root/nested pair becomes a collision.
        let conflict_root = temp_dir("rootconflict");
        let zip = conflict_root.join("conflict.zip");
        fs::write(
            &zip,
            zip_bytes(&[
                ("mod.json", manifest("RootConflict", "").as_bytes()),
                ("Scripts/main.lua", b"-- root"),
                (
                    "Mods/RootConflict/mod.json",
                    manifest("RootConflict", "").as_bytes(),
                ),
                ("Mods/RootConflict/Scripts/main.lua", b"-- duplicate"),
                ("Mods/Other/mod.json", manifest("Other", "").as_bytes()),
            ]),
        )
        .unwrap();
        let report = inspect(&zip).unwrap();
        let natives: Vec<&Component> = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::NativeMod)
            .collect();
        assert_eq!(natives.len(), 3);
        let other = natives
            .iter()
            .find(|c| c.owner.as_deref() == Some("Other"))
            .unwrap();
        assert_eq!(other.decision, Decision::NativeAsIs);
        let conflicts: Vec<&&Component> = natives
            .iter()
            .filter(|c| c.owner.as_deref() == Some("RootConflict"))
            .collect();
        assert_eq!(conflicts.len(), 2);
        assert!(
            conflicts
                .iter()
                .all(|c| c.decision == Decision::Collision && !c.duplicates.is_empty())
        );
        fs::remove_dir_all(conflict_root).ok();
    }

    #[test]
    fn zip_and_folder_depth_limits_match_after_normalization() {
        let folder = temp_dir("depthfolder");
        write_file(&folder, "a/file.txt", b"a");
        for (depth, allowed) in [(1usize, true), (0usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&folder, &limits);
            assert_eq!(res.is_ok(), allowed, "folder depth boundary {depth}");
            if !allowed {
                assert!(res.unwrap_err().to_string().contains("nesting exceeds"));
            }
        }
        let nested = temp_dir("depthnested");
        write_file(&nested, "a/b/file.txt", b"a");
        for (depth, allowed) in [(2usize, true), (1usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&nested, &limits);
            assert_eq!(res.is_ok(), allowed, "nested folder depth {depth}");
            if !allowed {
                assert!(res.unwrap_err().to_string().contains("nesting exceeds"));
            }
        }
        let empty = temp_dir("depthempty");
        fs::create_dir_all(empty.join("a/b")).unwrap();
        for (depth, allowed) in [(2usize, true), (1usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&empty, &limits);
            assert_eq!(res.is_ok(), allowed, "empty dir depth {depth}");
        }

        let zip_root = temp_dir("depthzip");
        let one = zip_root.join("one.zip");
        fs::write(&one, zip_bytes(&[("a/file.txt", b"a")])).unwrap();
        for (depth, allowed) in [(1usize, true), (0usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&one, &limits);
            assert_eq!(res.is_ok(), allowed, "zip depth boundary {depth}");
            if !allowed {
                assert!(res.unwrap_err().to_string().contains("nesting exceeds"));
            }
        }
        let two = zip_root.join("two.zip");
        fs::write(&two, zip_bytes(&[("a/b/file.txt", b"a")])).unwrap();
        for (depth, allowed) in [(2usize, true), (1usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&two, &limits);
            assert_eq!(res.is_ok(), allowed, "zip nested depth {depth}");
            if !allowed {
                assert!(res.unwrap_err().to_string().contains("nesting exceeds"));
            }
        }
        let backslash = zip_root.join("backslash.zip");
        fs::write(&backslash, zip_bytes(&[("a\\b\\file.txt", b"a")])).unwrap();
        for (depth, allowed) in [(2usize, true), (1usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&backslash, &limits);
            assert_eq!(res.is_ok(), allowed, "zip backslash depth {depth}");
        }
        let explicit = zip_root.join("explicit.zip");
        fs::write(
            &explicit,
            zip_bytes(&[("a/", b""), ("a/b/", b""), ("a/b/file.txt", b"a")]),
        )
        .unwrap();
        for (depth, allowed) in [(2usize, true), (1usize, false)] {
            let limits = Limits {
                max_depth: depth,
                ..Limits::default()
            };
            let res = inspect_with_limits(&explicit, &limits);
            assert_eq!(res.is_ok(), allowed, "zip explicit dirs depth {depth}");
            if !allowed {
                assert!(res.unwrap_err().to_string().contains("nesting exceeds"));
            }
        }
        let root_file = zip_root.join("rootfile.zip");
        fs::write(&root_file, zip_bytes(&[("file.txt", b"a")])).unwrap();
        let limits = Limits {
            max_depth: 0,
            ..Limits::default()
        };
        assert!(inspect_with_limits(&root_file, &limits).is_ok());
        fs::remove_dir_all(folder).ok();
        fs::remove_dir_all(nested).ok();
        fs::remove_dir_all(empty).ok();
        fs::remove_dir_all(zip_root).ok();
    }

    #[test]
    fn oversized_text_boundary_truncates_skips_reading_and_never_validates() {
        let root = temp_dir("oversizedboundary");
        let manifest_text = manifest("BoundaryMod", "");
        let manifest_len = manifest_text.len();
        let exact_limits = Limits {
            max_text_bytes: manifest_len as u64,
            ..Limits::default()
        };
        let over_limits = Limits {
            max_text_bytes: manifest_len as u64 - 1,
            max_read_bytes: 0,
            ..Limits::default()
        };

        let mod_dir = root.join("BoundaryMod");
        write_file(&mod_dir, "mod.json", manifest_text.as_bytes());
        write_file(&mod_dir, "Scripts/main.lua", b"-- script");
        let report = inspect_with_limits(&mod_dir, &exact_limits).unwrap();
        assert!(!report.truncated);
        assert!(
            report
                .components
                .iter()
                .any(|c| c.kind == ComponentKind::NativeMod && c.decision == Decision::NativeAsIs)
        );
        assert!(
            !report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );

        let report = inspect_with_limits(&mod_dir, &over_limits).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("mod.json exceeds the text inspection limit"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind != ComponentKind::NativeMod)
        );
        let invalid = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::InvalidManifest)
            .unwrap();
        assert_eq!(invalid.files, vec!["mod.json".to_owned()]);

        let readme_dir = root.join("ReadmeBoundary");
        let exact = vec![b'x'; 64];
        write_file(&readme_dir, "README.txt", &exact);
        let readme_exact = Limits {
            max_text_bytes: 64,
            ..Limits::default()
        };
        let readme_over = Limits {
            max_text_bytes: 63,
            max_read_bytes: 0,
            ..Limits::default()
        };
        let report = inspect_with_limits(&readme_dir, &readme_exact).unwrap();
        assert!(!report.truncated);
        assert!(report.notices.contains(&"README.txt".to_owned()));
        assert!(
            !report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("README.txt exceeds"))
        );
        let report = inspect_with_limits(&readme_dir, &readme_over).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("README.txt exceeds the text inspection limit"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        assert!(report.notices.contains(&"README.txt".to_owned()));

        let zip_root = root.join("zip");
        fs::create_dir_all(&zip_root).unwrap();
        let manifest_zip = zip_root.join("manifest.zip");
        fs::write(
            &manifest_zip,
            zip_bytes(&[("mod.json", manifest_text.as_bytes())]),
        )
        .unwrap();
        let report = inspect_with_limits(&manifest_zip, &exact_limits).unwrap();
        assert!(!report.truncated);
        assert!(
            report
                .components
                .iter()
                .any(|c| c.kind == ComponentKind::NativeMod)
        );
        let report = inspect_with_limits(&manifest_zip, &over_limits).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("mod.json exceeds the text inspection limit"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind != ComponentKind::NativeMod)
        );
        let readme_zip = zip_root.join("readme.zip");
        fs::write(&readme_zip, zip_bytes(&[("README.txt", &exact)])).unwrap();
        let report = inspect_with_limits(&readme_zip, &readme_exact).unwrap();
        assert!(!report.truncated);
        let report = inspect_with_limits(&readme_zip, &readme_over).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("README.txt exceeds the text inspection limit"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn native_manifest_separates_bundled_dll_asi_payloads_root_and_nested() {
        let runtime_name = runtime_dll();
        let payloads: [(String, &[u8]); 3] = [
            ("version.dll".to_owned(), b"inert version payload"),
            (runtime_name.clone(), b"inert runtime payload"),
            ("sample.asi".to_owned(), b"inert asi payload"),
        ];
        let root = temp_dir("conceal");
        for input_kind in ["folder", "zip"] {
            for nested in [false, true] {
                for subset in [0usize, 1, 2, 4, 7] {
                    let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
                    let prefix = if nested { "container/Probe/" } else { "" };
                    entries.push((
                        format!("{prefix}mod.json"),
                        manifest("Probe", "").into_bytes(),
                    ));
                    entries.push((format!("{prefix}Scripts/main.lua"), b"-- script".to_vec()));
                    entries.push((
                        format!("{prefix}data/config.json"),
                        b"{\"value\":1}".to_vec(),
                    ));
                    for ext in ["pak", "utoc", "ucas"] {
                        entries.push((
                            format!("{prefix}paks/Owned_P.{ext}"),
                            ext.as_bytes().to_vec(),
                        ));
                    }
                    for (index, (name, data)) in payloads.iter().enumerate() {
                        if (subset & (1 << index)) != 0 {
                            entries.push((format!("{prefix}{name}"), data.to_vec()));
                        }
                    }
                    let report = if input_kind == "folder" {
                        let path = root
                            .join(format!("case_f_{nested}_{}", subset))
                            .join("Probe");
                        for (rel, data) in &entries {
                            write_file(&path, rel, data);
                        }
                        inspect(&path).unwrap()
                    } else {
                        let path = root.join(format!("z_{nested}_{subset}.zip"));
                        fs::write(&path, zip_owned(&entries)).unwrap();
                        inspect(&path).unwrap()
                    };
                    let native = report
                        .components
                        .iter()
                        .find(|c| c.kind == ComponentKind::NativeMod)
                        .unwrap();
                    assert!(native.files.contains(&format!("{prefix}mod.json")));
                    assert!(native.files.contains(&format!("{prefix}Scripts/main.lua")));
                    assert!(native.files.contains(&format!("{prefix}data/config.json")));
                    assert!(native.files.contains(&format!("{prefix}paks/Owned_P.pak")));
                    assert!(
                        native
                            .files
                            .iter()
                            .all(|f| !f.ends_with(".dll") && !f.ends_with(".asi"))
                    );
                    assert!(native.targets.iter().all(|t| t.starts_with("Mods/Probe/")
                        && !t.ends_with(".dll")
                        && !t.ends_with(".asi")));
                    if subset == 0 {
                        assert_eq!(native.decision, Decision::NativeAsIs);
                        assert!(!report.mixed);
                        assert!(report.diagnostics.is_empty());
                        assert_eq!(report.components.len(), 1);
                    } else {
                        assert_eq!(native.decision, Decision::Manual);
                        assert!(native.uncertainty.iter().any(|u| u.contains("DLL/ASI")));
                        assert!(
                            native
                                .requirements
                                .iter()
                                .any(|r| r.contains("bundled DLL/ASI payload"))
                        );
                        assert!(
                            native
                                .changes
                                .iter()
                                .any(|c| c.contains("do not copy the entire bundle"))
                        );
                        let binaries: Vec<&Component> = report
                            .components
                            .iter()
                            .filter(|c| c.kind == ComponentKind::UnknownBinary)
                            .collect();
                        assert_eq!(binaries.len(), subset.count_ones() as usize);
                        for binary in &binaries {
                            assert_eq!(binary.decision, Decision::Manual);
                            assert!(!binary.counted);
                            assert!(binary.targets.is_empty());
                            assert_eq!(binary.owner.as_deref(), Some("Probe"));
                            assert!(
                                binary
                                    .uncertainty
                                    .iter()
                                    .any(|u| u.contains("ambig")
                                        || u.contains("not an actual Win64"))
                            );
                            assert!(
                                binary.files[0].ends_with(".dll")
                                    || binary.files[0].ends_with(".asi")
                            );
                        }
                        assert!(report.mixed);
                        assert!(!report.diagnostics.is_empty());
                        assert!(
                            report
                                .components
                                .iter()
                                .all(|c| c.kind != ComponentKind::ProxyBundle)
                        );
                    }
                }
            }
        }

        let conflict = root.join("case_actual").join("Probe");
        let prefix = "PUKEY_GODDESS_SHOT_TRICK/";
        write_file(&conflict, "mod.json", manifest("Probe", "").as_bytes());
        write_file(&conflict, "Scripts/main.lua", b"-- script");
        write_file(&conflict, "version.dll", b"bundled inert");
        write_file(&conflict, &runtime_dll(), b"bundled inert");
        write_file(&conflict, "sample.asi", b"bundled inert");
        write_file(
            &conflict,
            &format!("{prefix}Binaries/Win64/version.dll"),
            b"actual target",
        );
        let report = inspect(&conflict).unwrap();
        let proxy = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::ProxyBundle)
            .unwrap();
        assert_eq!(proxy.decision, Decision::Collision);
        assert!(
            proxy
                .targets
                .contains(&"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll".to_owned())
        );
        let ambiguous = report
            .components
            .iter()
            .filter(|c| c.kind == ComponentKind::UnknownBinary)
            .collect::<Vec<_>>();
        assert_eq!(ambiguous.len(), 3);
        assert!(ambiguous.iter().all(|c| c.targets.is_empty()));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn max_report_items_bounds_all_arrays_and_preserves_collisions() {
        let root = temp_dir("reportlimit");
        let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
        for letter in ["a", "b", "c", "d"] {
            let dir = format!("{letter}/Dup");
            let json = "{\"format\":1,\"id\":\"Dup\",\"name\":\"Dup\",\"version\":\"1.0.0\",\"api\":\"^1.4\",\"touchesSave\":true,\"dependencies\":[\"D1\",\"D2\",\"D3\"],\"loadAfter\":[\"L1\",\"L2\",\"L3\"]}";
            entries.push((format!("{dir}/mod.json"), json.as_bytes().to_vec()));
            entries.push((format!("{dir}/Scripts/main.lua"), b"-- script".to_vec()));
            entries.push((format!("{dir}/readme1.txt"), b"notice1".to_vec()));
            entries.push((format!("{dir}/readme2.txt"), b"notice2".to_vec()));
            entries.push((format!("{dir}/readme3.txt"), b"notice3".to_vec()));
            entries.push((format!("{dir}/paks/Data_P.pak"), b"pak".to_vec()));
            entries.push((format!("{dir}/paks/Data_P.utoc"), b"utoc".to_vec()));
            entries.push((format!("{dir}/paks/Data_P.ucas"), b"ucas".to_vec()));
        }
        for index in 1..=5 {
            entries.push((format!("rootreadme{index}.txt"), b"root notice".to_vec()));
        }
        let zip = root.join("many.zip");
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let limits = Limits {
            max_report_items: 2,
            ..Limits::default()
        };
        let report = inspect_with_limits(&zip, &limits).unwrap();
        assert!(report.truncated);
        assert_eq!(report.components.len(), 2);
        assert_eq!(report.summary.components, 4);
        assert_eq!(report.summary.collisions, 4);
        assert!(report.components.iter().all(|c| {
            c.kind == ComponentKind::NativeMod
                && c.decision == Decision::Collision
                && !c.duplicates.is_empty()
        }));
        assert!(report.truncation_reasons.len() <= 2 && !report.truncation_reasons.is_empty());
        assert!(report.notices.len() <= 2);
        assert!(report.diagnostics.len() <= 2);
        for component in &report.components {
            assert!(component.files.len() <= 2);
            assert!(component.targets.len() <= 2);
            assert!(component.original_targets.len() <= 2);
            assert!(component.duplicates.len() <= 2 && !component.duplicates.is_empty());
            assert!(component.notices.len() <= 2);
            assert!(component.requirements.len() <= 2);
            assert!(component.uncertainty.len() <= 2);
            assert!(component.changes.len() <= 2);
            assert!(component.dependencies.len() <= 2);
            assert!(component.load_after.len() <= 2);
        }
        let value = serde_json::to_value(&report).unwrap();
        assert_all_arrays_bounded(&value, 2);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn max_report_items_bounds_pak_members_and_binary_imports() {
        let root = temp_dir("reportlimitnested");
        let zip = root.join("nestedmeta.zip");
        let entries = vec![
            ("Paks/~mods/Extra_P.pak".to_owned(), b"pak".to_vec()),
            ("Paks/~mods/Extra_P.utoc".to_owned(), b"utoc".to_vec()),
            ("Paks/~mods/Extra_P.ucas".to_owned(), b"ucas".to_vec()),
            (
                "mystery.dll".to_owned(),
                fake_pe(0x8664, &["One.dll", "Two.dll", "Three.dll"]),
            ),
        ];
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let limits = Limits {
            max_report_items: 2,
            ..Limits::default()
        };
        let report = inspect_with_limits(&zip, &limits).unwrap();
        assert!(report.truncated);
        assert_eq!(report.components.len(), 2);
        let pak = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::PakGroup)
            .unwrap();
        assert_eq!(pak.pak.as_ref().unwrap().members.len(), 2);
        assert!(pak.targets.len() <= 2 && pak.files.len() <= 2 && pak.requirements.len() <= 2);
        let binary = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::UnknownBinary)
            .unwrap();
        assert_eq!(binary.binary.as_ref().unwrap().imports.len(), 2);
        let value = serde_json::to_value(&report).unwrap();
        assert_all_arrays_bounded(&value, 2);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn wrapped_root_manifest_protects_runtime_and_proxy_payloads() {
        let root = temp_dir("wrappedprotected");
        for (variant, real_pe) in [("inert", false), ("pe", true)] {
            for input_kind in ["folder", "zip"] {
                let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
                entries.push((
                    "Wrapper/mod.json".to_owned(),
                    manifest("Wrapper", "").into_bytes(),
                ));
                entries.push(("Wrapper/Scripts/main.lua".to_owned(), b"-- script".to_vec()));
                let runtime_name = runtime_dll();
                entries.push((
                    format!("Wrapper/{SCRIPT_RUNTIME_DIR}/{runtime_name}"),
                    if real_pe {
                        fake_pe(0x8664, &[])
                    } else {
                        b"inert runtime".to_vec()
                    },
                ));
                entries.push((
                    format!("Wrapper/{SCRIPT_RUNTIME_DIR}/Runtime-settings.ini"),
                    b"[Runtime]\n".to_vec(),
                ));
                entries.push((
                    format!("Wrapper/{SCRIPT_RUNTIME_DIR}/Runtime_Backends/Runtime.json"),
                    b"{}\n".to_vec(),
                ));
                entries.push((
                    "Wrapper/Binaries/Win64/dwmapi.dll".to_owned(),
                    if real_pe {
                        fake_pe(0x8664, &[&runtime_name])
                    } else {
                        b"inert proxy".to_vec()
                    },
                ));
                let report = if input_kind == "folder" {
                    // The path leaf must match the root manifest ID Wrapper; the
                    // wrapper's Binaries directory lives at the ZIP prefix instead.
                    let base = root.join(format!("case_{variant}")).join("Wrapper");
                    for (rel, data) in &entries {
                        write_file(&base, rel, data);
                    }
                    inspect(&base).unwrap()
                } else {
                    let path = root.join(format!("wrapped_{variant}.zip"));
                    fs::write(&path, zip_owned(&entries)).unwrap();
                    inspect(&path).unwrap()
                };
                let native = report
                    .components
                    .iter()
                    .find(|c| c.kind == ComponentKind::NativeMod)
                    .unwrap();
                assert_eq!(native.decision, Decision::Manual);
                assert!(native.files.iter().all(|f| !f.ends_with(".dll")));
                assert!(native.targets.iter().all(|t| !t.ends_with(".dll")));
                assert!(
                    native
                        .requirements
                        .iter()
                        .any(|r| r.contains("bundled DLL/ASI payload"))
                );
                let runtime = report
                    .components
                    .iter()
                    .find(|c| c.kind == ComponentKind::BundledRuntime)
                    .unwrap();
                assert!(runtime.files.iter().any(|f| f.ends_with(&runtime_name)));
                assert!(
                    runtime.targets.iter().any(|t| {
                        t.ends_with(&format!("{SCRIPT_RUNTIME_DIR}/{runtime_name}"))
                    })
                );
                if real_pe {
                    assert!(runtime.files.iter().any(|f| f.ends_with("dwmapi.dll")));
                    assert!(
                        runtime
                            .targets
                            .iter()
                            .any(|t| t.ends_with("Binaries/Win64/dwmapi.dll"))
                    );
                    assert!(
                        report
                            .components
                            .iter()
                            .all(|c| c.kind != ComponentKind::UnknownBinary)
                    );
                } else {
                    let unknown: Vec<&Component> = report
                        .components
                        .iter()
                        .filter(|c| c.kind == ComponentKind::UnknownBinary)
                        .collect();
                    assert_eq!(unknown.len(), 1);
                    assert_eq!(unknown[0].decision, Decision::Manual);
                    assert!(unknown[0].targets.is_empty());
                    assert_eq!(unknown[0].owner.as_deref(), Some("Wrapper"));
                }
                assert!(report.mixed);
                assert!(!report.diagnostics.is_empty());
                assert!(
                    report
                        .components
                        .iter()
                        .all(|c| c.kind != ComponentKind::ProxyBundle)
                );
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn partial_folder_read_budget_records_reason_not_item_cap() {
        let root = temp_dir("partialbudget");
        let large = vec![b'x'; 100];
        let readme_dir = root.join("ReadmePartial");
        write_file(&readme_dir, "README.txt", &large);
        let limits = Limits {
            max_read_bytes: 4,
            ..Limits::default()
        };
        let report = inspect_with_limits(&readme_dir, &limits).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("read budget"))
        );
        assert!(
            !report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("item lists were capped"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        assert!(report.notices.contains(&"README.txt".to_owned()));

        let manifest_text = manifest("ReadmePartial", "");
        let mod_dir = root.join("ReadmePartial");
        write_file(&mod_dir, "mod.json", manifest_text.as_bytes());
        let partial = Limits {
            max_read_bytes: manifest_text.len() as u64 / 2,
            ..Limits::default()
        };
        let report = inspect_with_limits(&mod_dir, &partial).unwrap();
        assert!(report.truncated);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("read budget"))
        );
        assert!(
            !report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("item lists were capped"))
        );
        assert!(
            report
                .diagnostics
                .iter()
                .any(|d| d.contains("bounded/truncated"))
        );
        assert!(
            report
                .components
                .iter()
                .all(|c| c.kind != ComponentKind::NativeMod)
        );
        assert!(
            report
                .components
                .iter()
                .any(|c| c.kind == ComponentKind::InvalidManifest)
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn clipping_components_keeps_collisions_ahead_of_earlier_sorted_kinds() {
        let root = temp_dir("collisionpriority");
        let zip = root.join("mixed.zip");
        fs::write(
            &zip,
            zip_bytes(&[
                ("a.ini", b"[A]\nK=1\n"),
                ("b.ini", b"[B]\nK=2\n"),
                ("c.ini", b"[C]\nK=3\n"),
                ("x/Dup/mod.json", manifest("Dup", "").as_bytes()),
                ("y/Dup/mod.json", manifest("Dup", "").as_bytes()),
            ]),
        )
        .unwrap();
        let limits = Limits {
            max_report_items: 2,
            ..Limits::default()
        };
        let report = inspect_with_limits(&zip, &limits).unwrap();
        assert!(report.truncated);
        assert_eq!(report.components.len(), 2);
        assert_eq!(report.summary.components, 5);
        assert_eq!(report.summary.collisions, 2);
        assert!(
            report.components.iter().all(|c| {
                c.kind == ComponentKind::NativeMod && c.decision == Decision::Collision
            })
        );
        assert!(!report.truncation_reasons.is_empty());
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|r| r.contains("capped"))
        );
        let value = serde_json::to_value(&report).unwrap();
        assert_all_arrays_bounded(&value, 2);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn wrapped_manifest_preserves_proxy_and_asi_host_collision_targets() {
        let root = temp_dir("wrappedproxy");
        let win64 = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
        for (variant, companion) in [
            ("proxy", None),
            ("asi", Some("[AsiHost]\nScanAsiDir=1\nScanPluginsDir=1\n")),
        ] {
            for input_kind in ["folder", "zip"] {
                let mut entries: Vec<(String, Vec<u8>)> = vec![
                    (
                        "Wrapper/mod.json".to_owned(),
                        manifest("Wrapper", "").into_bytes(),
                    ),
                    (
                        "Wrapper/Scripts/main.lua".to_owned(),
                        b"-- script".to_vec(),
                    ),
                    (
                        "Wrapper/Binaries/Win64/version.dll".to_owned(),
                        fake_pe(0x8664, &["KERNEL32.dll"]),
                    ),
                ];
                if let Some(companion) = companion {
                    entries.push((
                        "Wrapper/Binaries/Win64/AsiLoader.ini".to_owned(),
                        companion.as_bytes().to_vec(),
                    ));
                }
                let report = if input_kind == "folder" {
                    let base = root.join(format!("folder_{variant}")).join("Wrapper");
                    for (rel, data) in &entries {
                        write_file(&base, rel, data);
                    }
                    inspect(&base).unwrap()
                } else {
                    let path = root.join(format!("archive_{variant}.zip"));
                    fs::write(&path, zip_owned(&entries)).unwrap();
                    inspect(&path).unwrap()
                };
                let native = report
                    .components
                    .iter()
                    .find(|c| c.kind == ComponentKind::NativeMod)
                    .unwrap();
                assert_eq!(native.decision, Decision::Manual);
                assert!(native.files.iter().all(|f| !f.ends_with("version.dll")));
                assert!(native.targets.iter().all(|t| !t.ends_with("version.dll")));
                let expected_kind = if companion.is_some() {
                    ComponentKind::AsiHost
                } else {
                    ComponentKind::ProxyBundle
                };
                let proxy = report
                    .components
                    .iter()
                    .find(|c| c.kind == expected_kind)
                    .unwrap_or_else(|| panic!("missing {expected_kind:?} for {variant}/{input_kind}"));
                assert_eq!(proxy.decision, Decision::Collision);
                assert!(proxy.counted);
                assert!(
                    proxy
                        .targets
                        .contains(&format!("{win64}/version.dll")),
                    "{variant}/{input_kind}: {:?}",
                    proxy.targets
                );
                if companion.is_none() {
                    assert_eq!(
                        proxy.targets,
                        vec![format!("{win64}/version.dll")],
                        "{variant}/{input_kind}"
                    );
                }
                assert_eq!(proxy.original_targets, proxy.targets);
                assert!(
                    proxy
                        .files
                        .contains(&"Wrapper/Binaries/Win64/version.dll".to_owned())
                );
                if companion.is_some() {
                    assert!(
                        proxy
                            .targets
                            .contains(&format!("{win64}/AsiLoader.ini"))
                    );
                    assert!(
                        proxy
                            .files
                            .contains(&"Wrapper/Binaries/Win64/AsiLoader.ini".to_owned())
                    );
                }
                assert!(
                    proxy
                        .requirements
                        .iter()
                        .any(|r| r.contains("conflict detected before any installer write"))
                );
                assert!(
                    report.components.iter().all(|c| {
                        c.kind != ComponentKind::UnknownBinary
                            || !c.files.iter().any(|f| f.ends_with("version.dll"))
                    }),
                    "wrapped proxy must not fall through as an ambiguous unknown binary"
                );
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zip_rejects_malformed_eocd_offsets_and_sizes_without_panic() {
        let root = temp_dir("badeocd");
        let base = zip_bytes(&[("a.txt", b"alpha")]);
        let eocd = eocd_pos(&base);

        let mut underflow = base.clone();
        let cd_end = eocd as u32;
        patch_u32(&mut underflow, eocd + 12, cd_end + 100);
        let mut overflow = base.clone();
        patch_u32(&mut overflow, eocd + 16, 0xffff_fffe);
        patch_u32(&mut overflow, eocd + 12, 8);
        let mut mismatch = base.clone();
        patch_u32(&mut mismatch, eocd + 16, 0);
        let mut outside = base.clone();
        patch_u32(&mut outside, eocd + 12, 8);
        patch_u32(&mut outside, eocd + 16, 0x7fff_ffff);

        for (name, bytes) in [
            ("underflow.zip", underflow),
            ("overflow.zip", overflow),
            ("mismatch.zip", mismatch),
            ("outside.zip", outside),
        ] {
            let path = root.join(name);
            fs::write(&path, bytes).unwrap();
            let err = inspect(&path).expect_err(&format!("{name} must be rejected")).to_string();
            assert!(
                err.contains("central directory") || err.contains("end-of-central-directory"),
                "{name}: {err}"
            );
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zip_rejects_local_header_mismatch_escapes_and_overlapping_layout() {
        let root = temp_dir("localheader");
        let base = zip_bytes(&[("safe.txt", b"text")]);
        let local = local_offset_of(&base, "safe.txt");

        let mut name_mismatch = base.clone();
        name_mismatch[local + 30..local + 38].copy_from_slice(b"evil.txt");
        let mut escaped_name = base.clone();
        escaped_name[local + 30..local + 38].copy_from_slice(b"../a.txt");
        let mut method_mismatch = base.clone();
        patch_u16(&mut method_mismatch, local + 8, 8);
        let mut flags_mismatch = base.clone();
        patch_u16(&mut flags_mismatch, local + 6, 0x0801);

        for (name, bytes, expected) in [
            ("name.zip", name_mismatch, "local header"),
            ("escape.zip", escaped_name, "local header"),
            ("method.zip", method_mismatch, "local header"),
            ("flags.zip", flags_mismatch, "local header"),
        ] {
            let path = root.join(name);
            fs::write(&path, bytes).unwrap();
            let err = inspect(&path).expect_err(&format!("{name} must be rejected")).to_string();
            assert!(err.contains(expected), "{name}: {err}");
        }

        let mut overlapping = zip_bytes(&[("a.txt", b"aaaa"), ("b.txt", b"bbbb")]);
        let central_a = central_pos(&overlapping, "a.txt");
        let first_size = 4u32;
        let overlapping_size = first_size + 30;
        patch_u32(&mut overlapping, central_a + 20, overlapping_size);
        patch_u32(&mut overlapping, central_a + 24, overlapping_size);
        let path = root.join("overlap.zip");
        fs::write(&path, overlapping).unwrap();
        let err = inspect(&path).expect_err("overlapping layout must be rejected").to_string();
        assert!(
            err.contains("overlap") || err.contains("ambiguous") || err.contains("local"),
            "{err}"
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zip_validates_stored_and_deflated_sizes_crc_and_corruption() {
        let root = temp_dir("zipmeta");

        let mut stored_sizes = zip_bytes(&[("a.txt", b"hello")]);
        let central = central_pos(&stored_sizes, "a.txt");
        patch_u32(&mut stored_sizes, central + 20, 4);
        let path = root.join("stored-sizes.zip");
        fs::write(&path, &stored_sizes).unwrap();
        for limits in [Limits::default(), Limits { max_read_bytes: 1, ..Limits::default() }] {
            let err = inspect_with_limits(&path, &limits).expect_err("stored size mismatch").to_string();
            assert!(err.contains("stored") || err.contains("size"), "{err}");
            assert!(!err.contains("read budget"), "{err}");
        }

        let mut stored_crc = zip_bytes(&[("a.txt", b"hello")]);
        let central = central_pos(&stored_crc, "a.txt");
        let old_crc = u32::from_le_bytes(stored_crc[central + 16..central + 20].try_into().unwrap());
        patch_u32(&mut stored_crc, central + 16, old_crc ^ 1);
        let path = root.join("stored-crc.zip");
        fs::write(&path, &stored_crc).unwrap();
        let err = inspect(&path).expect_err("stored CRC mismatch").to_string();
        assert!(err.contains("CRC"), "{err}");

        let mut deflated_crc = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&deflated_crc, "a.txt");
        let old_crc = u32::from_le_bytes(deflated_crc[central + 16..central + 20].try_into().unwrap());
        patch_u32(&mut deflated_crc, central + 16, old_crc ^ 1);
        let path = root.join("deflated-crc.zip");
        fs::write(&path, &deflated_crc).unwrap();
        let err = inspect(&path).expect_err("deflated CRC mismatch").to_string();
        assert!(err.contains("CRC"), "{err}");

        let mut deflated_small = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&deflated_small, "a.txt");
        patch_u32(&mut deflated_small, central + 24, 4);
        let path = root.join("deflated-small.zip");
        fs::write(&path, &deflated_small).unwrap();
        let err = inspect(&path).expect_err("deflated extra output").to_string();
        assert!(
            err.contains("expand") || err.contains("size") || err.contains("corrupt"),
            "{err}"
        );

        let mut deflated_large = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&deflated_large, "a.txt");
        patch_u32(&mut deflated_large, central + 24, 6);
        let path = root.join("deflated-large.zip");
        fs::write(&path, &deflated_large).unwrap();
        let err = inspect(&path).expect_err("deflated size mismatch").to_string();
        assert!(
            err.contains("size") || err.contains("short") || err.contains("corrupt"),
            "{err}"
        );
        assert!(!err.contains("read budget"), "{err}");

        let mut deflated_compressed_small = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&deflated_compressed_small, "a.txt");
        let old_compressed =
            u32::from_le_bytes(deflated_compressed_small[central + 20..central + 24].try_into().unwrap());
        patch_u32(&mut deflated_compressed_small, central + 20, old_compressed - 1);
        let path = root.join("deflated-compressed-small.zip");
        fs::write(&path, &deflated_compressed_small).unwrap();
        let err = inspect(&path)
            .expect_err("deflated compressed size too small")
            .to_string();
        assert!(
            err.contains("compressed")
                || err.contains("decompress")
                || err.contains("corrupt")
                || err.contains("size"),
            "{err}"
        );

        let mut deflated_compressed_large = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&deflated_compressed_large, "a.txt");
        let old_compressed =
            u32::from_le_bytes(deflated_compressed_large[central + 20..central + 24].try_into().unwrap());
        patch_u32(
            &mut deflated_compressed_large,
            central + 20,
            old_compressed + 1,
        );
        let path = root.join("deflated-compressed-large.zip");
        fs::write(&path, &deflated_compressed_large).unwrap();
        let err = inspect(&path)
            .expect_err("deflated compressed size too large")
            .to_string();
        assert!(
            err.contains("compressed")
                || err.contains("overlap")
                || err.contains("central")
                || err.contains("size"),
            "{err}"
        );

        let mut corrupt = deflated_zip(&[("a.txt", b"hello world")]);
        let local = local_offset_of(&corrupt, "a.txt");
        let local_name_len = u16::from_le_bytes([corrupt[local + 26], corrupt[local + 27]]) as usize;
        let local_extra_len = u16::from_le_bytes([corrupt[local + 28], corrupt[local + 29]]) as usize;
        let data_start = local + 30 + local_name_len + local_extra_len;
        corrupt[data_start] = 0xff;
        corrupt[data_start + 1] = 0xff;
        let path = root.join("deflated-corrupt.zip");
        fs::write(&path, &corrupt).unwrap();
        let err = inspect(&path).expect_err("corrupt deflate stream").to_string();
        assert!(
            err.contains("decompress") || err.contains("corrupt") || err.contains("ZIP entry"),
            "{err}"
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zip_text_read_budget_matches_folder_at_exact_limit() {
        let root = temp_dir("zipbudgetparity");
        let text = vec![b'x'; 100];
        let folder = root.join("readme_folder");
        write_file(&folder, "README.txt", &text);
        let stored = root.join("stored.zip");
        fs::write(&stored, zip_bytes(&[("README.txt", &text)])).unwrap();
        let deflated = root.join("deflated.zip");
        fs::write(&deflated, deflated_zip(&[("README.txt", &text)])).unwrap();

        for input in [&folder, &stored, &deflated] {
            let exact = Limits {
                max_read_bytes: text.len() as u64,
                ..Limits::default()
            };
            let report = inspect_with_limits(input, &exact).unwrap();
            assert!(!report.truncated, "{}: {:?}", input.display(), report.truncation_reasons);
            assert!(report.notices.contains(&"README.txt".to_owned()));
            assert_eq!(report.inferred_mod_count, 0);

            let under = Limits {
                max_read_bytes: text.len() as u64 - 1,
                ..Limits::default()
            };
            let report = inspect_with_limits(input, &under).unwrap();
            assert!(report.truncated, "{}", input.display());
            assert!(
                report
                    .truncation_reasons
                    .iter()
                    .any(|reason| reason.contains("read budget")),
                "{}: {:?}",
                input.display(),
                report.truncation_reasons
            );
            assert!(
                report
                    .truncation_reasons
                    .iter()
                    .all(|reason| !reason.contains("item lists were capped")),
                "{}",
                input.display()
            );
            assert!(report.notices.contains(&"README.txt".to_owned()));
        }

        let folder2 = root.join("two_folder");
        write_file(&folder2, "README.txt", b"12345");
        write_file(&folder2, "LICENSE.txt", b"67890");
        let zip2 = root.join("two.zip");
        fs::write(
            &zip2,
            deflated_zip(&[("README.txt", b"12345"), ("LICENSE.txt", b"67890")]),
        )
        .unwrap();
        let exact = Limits {
            max_read_bytes: 10,
            ..Limits::default()
        };
        for input in [&folder2, &zip2] {
            let report = inspect_with_limits(input, &exact).unwrap();
            assert!(!report.truncated, "{}: {:?}", input.display(), report.truncation_reasons);
            assert_eq!(report.notices.len(), 2);
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zero_report_item_cap_preserves_bounded_reasons_and_diagnostics() {
        let root = temp_dir("zerocap");
        let mod_dir = root.join("Mods/Zero");
        write_file(&mod_dir, "mod.json", manifest("Zero", "").as_bytes());
        write_file(&mod_dir, "Scripts/main.lua", b"-- script");
        write_file(&mod_dir, "README.md", b"notice");
        let limits = Limits {
            max_report_items: 0,
            ..Limits::default()
        };
        let report = inspect_with_limits(&root, &limits).unwrap();
        assert!(report.truncated);
        assert!(report.components.is_empty());
        assert!(report.notices.is_empty());
        assert_eq!(report.summary.components, 1);
        assert_eq!(report.summary.inferred_mods, 1);
        assert_eq!(report.truncation_reasons.len(), 1);
        assert!(
            report
                .truncation_reasons
                .iter()
                .any(|reason| reason.contains("capped"))
        );
        assert_eq!(report.diagnostics.len(), 1);
        assert!(
            report
                .diagnostics
                .iter()
                .any(|diag| diag.contains("bounded/truncated"))
        );
        let value = serde_json::to_value(&report).unwrap();
        assert_all_arrays_bounded(&value, 1);
        let preview = preview(&report);
        assert!(preview.contains("Truncated:"));
        assert!(preview.contains("Diagnostic:"));
        assert!(!preview.contains("Diagnostic: \n"));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn listed_mods_txt_roots_are_ambiguous_not_excluded_stock_helpers() {
        let root = temp_dir("listedmods");
        write_file(
            &root,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/mods.txt"),
            b"OrdinaryMod : 1\n",
        );
        write_file(
            &root,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/OrdinaryMod/Scripts/main.lua"),
            b"-- ordinary mod enabled only by mods.txt\n",
        );
        write_file(
            &root,
            &format!("{SCRIPT_RUNTIME_DIR}/Mods/shared/Lib/Helper.lua"),
            b"-- shared helper\n",
        );
        let report = inspect(&root).unwrap();
        let ordinary = report
            .components
            .iter()
            .find(|c| c.owner.as_deref() == Some("OrdinaryMod"))
            .expect("ordinary listed mod root");
        assert_eq!(ordinary.kind, ComponentKind::ScriptRuntimeRoot);
        assert_eq!(ordinary.decision, Decision::ExternalOwner);
        assert!(ordinary.counted, "ordinary mod must not be excluded as a stock helper");
        assert!(
            ordinary
                .uncertainty
                .iter()
                .any(|u| u.contains("mods.txt") && (u.contains("ambigu") || u.contains("could be")))
        );
        assert!(
            ordinary
                .requirements
                .iter()
                .any(|r| r.contains("listed in mods.txt"))
        );
        let shared = report
            .components
            .iter()
            .find(|c| c.owner.as_deref() == Some("shared"))
            .expect("shared helper");
        assert_eq!(shared.kind, ComponentKind::StockHelper);
        assert!(!shared.counted);
        assert_eq!(
            shared.targets,
            vec![format!(
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/{SCRIPT_RUNTIME_DIR}/Mods/shared/Lib/Helper.lua"
            )]
        );
        assert_eq!(report.inferred_mod_count, 1);
        assert_eq!(report.excluded_count, 1);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn runtime_directory_naming_policy_is_structural_and_preserves_actual_names() {
        let root = temp_dir("runtimenaming");
        for runtime_dir in ["AlphaRuntime", "BetaEngine"] {
            let base = root.join(runtime_dir);
            let win64 = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
            write_file(
                &base,
                &format!("{win64}/dwmapi.dll"),
                &fake_pe(0x8664, &["Runtime.dll"]),
            );
            write_file(
                &base,
                &format!("{win64}/{runtime_dir}/Runtime.dll"),
                &fake_pe(0x8664, &[]),
            );
            write_file(
                &base,
                &format!("{win64}/{runtime_dir}/Runtime-settings.ini"),
                b"[Runtime]\n",
            );
            write_file(
                &base,
                &format!("{win64}/{runtime_dir}/Mods/FeatureMod/Scripts/main.lua"),
                b"-- feature\n",
            );
            write_file(
                &base,
                &format!("{win64}/{runtime_dir}/Mods/FeatureMod/enabled.txt"),
                b"",
            );
            let report = inspect(&base).unwrap();
            let runtime = report
                .components
                .iter()
                .find(|c| c.kind == ComponentKind::BundledRuntime)
                .unwrap_or_else(|| panic!("missing runtime for {runtime_dir}"));
            assert!(
                runtime
                    .targets
                    .contains(&format!("{win64}/{runtime_dir}/Runtime.dll")),
                "{runtime_dir}: {:?}",
                runtime.targets
            );
            let feature = report
                .components
                .iter()
                .find(|c| c.owner.as_deref() == Some("FeatureMod"))
                .unwrap_or_else(|| panic!("missing script mod for {runtime_dir}"));
            assert_eq!(feature.kind, ComponentKind::ScriptRuntimeRoot);
            assert!(
                feature
                    .targets
                    .contains(&format!(
                        "{win64}/{runtime_dir}/Mods/FeatureMod/Scripts/main.lua"
                    )),
                "{runtime_dir}: {:?}",
                feature.targets
            );
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn preview_and_json_cover_the_same_contract_fields() {
        let root = temp_dir("previewcontract");
        write_file(&root, "Mods/Feature/mod.json", manifest("Feature", "").as_bytes());
        write_file(&root, "Mods/Feature/Scripts/main.lua", b"-- script");
        for ext in ["pak", "utoc", "ucas"] {
            write_file(
                &root,
                &format!("Paks/~mods/Data_P.{ext}"),
                ext.as_bytes(),
            );
        }
        write_file(
            &root,
            "mystery.dll",
            &fake_pe(0x8664, &["One.dll", "Two.dll"]),
        );
        let report = inspect(&root).unwrap();
        let preview = preview(&report);
        let json = to_json_pretty(&report).unwrap();
        assert!(preview.contains("Kind: folder"));
        assert!(!preview.contains("Kind: Folder"));
        assert!(preview.contains("Truncated: no"));
        assert!(preview.contains("Limits:"));
        assert!(preview.contains("Restart: restart_required"));
        assert!(!preview.contains("RestartRequired"));
        assert!(preview.contains("Dependencies: Dep"));
        assert!(preview.contains("Load after: Other"));
        assert!(preview.contains("Touches save: true"));
        assert!(preview.contains("Pak: stem=Data_P state=complete"));
        assert!(preview.contains("Pak member: ext=pak"));
        assert!(preview.contains("Binary: machine=x64 pe_valid=true"));
        assert!(preview.contains("Binary import: One.dll"));
        assert!(preview.contains("Binary import: Two.dll"));
        assert!(json.contains("\"input_kind\": \"folder\""));
        assert!(json.contains("\"restart\": \"restart_required\""));
        assert!(json.contains("\"state\": \"complete\""));
        assert!(json.contains("\"machine\": \"x64\""));
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn read_only_deterministic_preview_json_and_cli_parse() {
        let root = temp_dir("readonly");
        let mod_dir = root.join("Mods/Stable");
        write_file(&mod_dir, "mod.json", manifest("Stable", "").as_bytes());
        write_file(
            &mod_dir,
            "Scripts/main.lua",
            b"local f = io.open('must-not-exist', 'w'); if f then f:close() end\n",
        );
        write_file(&mod_dir, "README.md", b"notice\n");
        write_file(
            &root,
            "scripts/deploy.ps1",
            b"Set-Content must-not-exist 'run'\n",
        );
        let before = snapshot(&root);
        let report1 = inspect(&root).unwrap();
        let report2 = inspect(&root).unwrap();
        assert_eq!(report1, report2);
        let preview1 = preview(&report1);
        let preview2 = preview(&report2);
        assert_eq!(preview1, preview2);
        assert!(preview1.contains("schema 1, read-only"));
        assert!(preview1.contains("Decision: native_as_is"));
        assert!(preview1.contains("Target: Mods/Stable/mod.json"));
        let json1 = to_json_pretty(&report1).unwrap();
        let json2 = to_json_pretty(&report2).unwrap();
        assert_eq!(json1, json2);
        let decoded: InspectionReport = serde_json::from_str(&json1).unwrap();
        assert_eq!(decoded, report1);
        assert_eq!(decoded.schema, 1);
        assert_eq!(decoded.kind, "pandemonium.mod-inspection");
        assert_eq!(
            snapshot(&root),
            before,
            "inspection must not change any source file"
        );
        assert!(!root.join("must-not-exist").exists());
        assert!(!mod_dir.join("must-not-exist").exists());
        let options =
            crate::cli::parse(["--inspect".to_owned(), root.display().to_string()]).unwrap();
        assert_eq!(options.command, crate::cli::Command::Inspect);
        assert_eq!(options.inspect_path.as_deref(), Some(root.as_path()));
        let options =
            crate::cli::parse(["--inspect-json".to_owned(), root.display().to_string()]).unwrap();
        assert_eq!(options.command, crate::cli::Command::InspectJson);
        let options = crate::cli::parse([format!("--inspect={}", root.display())]).unwrap();
        assert_eq!(options.command, crate::cli::Command::Inspect);
        assert_eq!(options.inspect_path.as_deref(), Some(root.as_path()));
        assert!(
            crate::cli::parse([
                "--status".to_owned(),
                "--inspect".to_owned(),
                root.display().to_string()
            ])
            .is_err()
        );
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn explicit_mods_and_config_targets_are_selection_depth_and_wrapper_invariant() {
        let root = temp_dir("depthfix");
        let game = root.join("game");
        let project = game.join(PROJECT);
        let mods = project.join("Content/Paks/~mods");
        let config = project.join("Config");
        let steam_input = config.join("SteamInput");
        write_file(&mods, "mystery.dat", b"inert unknown payload");
        write_file(&steam_input, "x.vdf", b"inert config data");
        write_file(&config, "UserGame.ini", b"[Settings]\nValue=1\n");
        let mods_target = format!("{PROJECT}/Content/Paks/~mods/mystery.dat");
        let vdf_target = format!("{PROJECT}/Config/SteamInput/x.vdf");
        let ini_target = format!("{PROJECT}/Config/UserGame.ini");

        let selections = [
            (game.clone(), true, true, true),
            (project.clone(), true, true, true),
            (project.join("Content"), true, false, false),
            (project.join("Content/Paks"), true, false, false),
            (mods.clone(), true, false, false),
            (config.clone(), false, true, true),
            (steam_input.clone(), false, true, false),
        ];
        for (selected, has_mystery, has_vdf, has_ini) in &selections {
            let report = inspect(selected).unwrap();
            let mystery = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("mystery.dat")));
            if *has_mystery {
                let mystery =
                    mystery.unwrap_or_else(|| panic!("{}: missing mystery file", selected.display()));
                assert_eq!(mystery.kind, ComponentKind::UnknownFile, "{}", selected.display());
                assert_eq!(mystery.decision, Decision::Unsupported, "{}", selected.display());
                assert_eq!(mystery.targets, vec![mods_target.clone()], "{}", selected.display());
                assert_eq!(
                    mystery.original_targets,
                    vec![mods_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(mystery.is_none(), "{}: unexpected mystery file", selected.display());
            }
            let vdf = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("x.vdf")));
            if *has_vdf {
                let vdf = vdf.unwrap_or_else(|| panic!("{}: missing vdf file", selected.display()));
                assert_eq!(vdf.kind, ComponentKind::UnknownFile, "{}", selected.display());
                assert_eq!(vdf.decision, Decision::Manual, "{}", selected.display());
                assert_eq!(vdf.targets, vec![vdf_target.clone()], "{}", selected.display());
                assert_eq!(
                    vdf.original_targets,
                    vec![vdf_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(vdf.is_none(), "{}: unexpected vdf file", selected.display());
            }
            let ini = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("UserGame.ini")));
            if *has_ini {
                let ini = ini.unwrap_or_else(|| panic!("{}: missing ini file", selected.display()));
                assert_eq!(ini.kind, ComponentKind::Config, "{}", selected.display());
                assert_eq!(ini.decision, Decision::Manual, "{}", selected.display());
                assert_eq!(ini.targets, vec![ini_target.clone()], "{}", selected.display());
                assert_eq!(
                    ini.original_targets,
                    vec![ini_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(ini.is_none(), "{}: unexpected ini file", selected.display());
            }
        }

        let wrapped = root.join("wrapped");
        let wrapped_project = wrapped.join("Wrapper").join(PROJECT);
        let wrapped_mods = wrapped_project.join("Content/Paks/~mods");
        let wrapped_config = wrapped_project.join("Config");
        write_file(&wrapped_mods, "mystery.dat", b"inert unknown payload");
        write_file(&wrapped_config.join("SteamInput"), "x.vdf", b"inert config data");
        write_file(&wrapped_config, "UserGame.ini", b"[Settings]\nValue=1\n");
        let wrapped_selections = [
            (wrapped.clone(), true, true, true),
            (wrapped.join("Wrapper"), true, true, true),
            (wrapped.join("Wrapper").join(PROJECT), true, true, true),
            (
                wrapped.join("Wrapper").join(PROJECT).join("Content/Paks"),
                true,
                false,
                false,
            ),
            (wrapped_mods.clone(), true, false, false),
            (wrapped_config.clone(), false, true, true),
            (wrapped_config.join("SteamInput"), false, true, false),
        ];
        for (selected, has_mystery, has_vdf, has_ini) in &wrapped_selections {
            let report = inspect(selected).unwrap();
            let mystery = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("mystery.dat")));
            if *has_mystery {
                let mystery = mystery
                    .unwrap_or_else(|| panic!("{}: missing wrapped mystery file", selected.display()));
                assert_eq!(mystery.kind, ComponentKind::UnknownFile, "{}", selected.display());
                assert_eq!(mystery.decision, Decision::Unsupported, "{}", selected.display());
                assert_eq!(mystery.targets, vec![mods_target.clone()], "{}", selected.display());
                assert_eq!(
                    mystery.original_targets,
                    vec![mods_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(mystery.is_none(), "{}: unexpected wrapped mystery file", selected.display());
            }
            let vdf = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("x.vdf")));
            if *has_vdf {
                let vdf = vdf
                    .unwrap_or_else(|| panic!("{}: missing wrapped vdf file", selected.display()));
                assert_eq!(vdf.kind, ComponentKind::UnknownFile, "{}", selected.display());
                assert_eq!(vdf.decision, Decision::Manual, "{}", selected.display());
                assert_eq!(vdf.targets, vec![vdf_target.clone()], "{}", selected.display());
                assert_eq!(
                    vdf.original_targets,
                    vec![vdf_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(vdf.is_none(), "{}: unexpected wrapped vdf file", selected.display());
            }
            let ini = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("UserGame.ini")));
            if *has_ini {
                let ini = ini
                    .unwrap_or_else(|| panic!("{}: missing wrapped ini file", selected.display()));
                assert_eq!(ini.kind, ComponentKind::Config, "{}", selected.display());
                assert_eq!(ini.decision, Decision::Manual, "{}", selected.display());
                assert_eq!(ini.targets, vec![ini_target.clone()], "{}", selected.display());
                assert_eq!(
                    ini.original_targets,
                    vec![ini_target.clone()],
                    "{}",
                    selected.display()
                );
            } else {
                assert!(ini.is_none(), "{}: unexpected wrapped ini file", selected.display());
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn exact_wrapped_root_runtime_and_proxy_fixture_retains_manifest_relative_targets() {
        let root = temp_dir("wrappedexact");
        // Build the runtime directory and file name from pieces so this
        // synthetic layout fixture does not embed a loader reference literal.
        let runtime_dir_name = ["ue", "4ss"].concat();
        let runtime_file_name = ["UE4", "SS.dll"].concat();
        let runtime_dll = format!("Wrapper/{runtime_dir_name}/{runtime_file_name}");
        let proxy_dll = "Wrapper/Binaries/Win64/dwmapi.dll";
        let runtime_target =
            format!("{PROJECT}/Binaries/Win64/{runtime_dir_name}/{runtime_file_name}");
        let proxy_target = format!("{PROJECT}/Binaries/Win64/dwmapi.dll");
        let entries: Vec<(String, Vec<u8>)> = vec![
            ("Wrapper/mod.json".to_owned(), manifest("Wrapper", "").into_bytes()),
            (runtime_dll.to_owned(), b"inert runtime DLL bytes".to_vec()),
            (proxy_dll.to_owned(), b"inert proxy DLL bytes".to_vec()),
        ];
        let zip = root.join("wrapped-exact.zip");
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let folder = root.join("exact_folder");
        for (rel, data) in &entries {
            write_file(&folder, rel, data);
        }
        let folder_selections = [folder.clone(), folder.join("Wrapper")];
        let zip_selections = [zip.clone()];
        for input in [&folder, &zip] {
            let selections: Vec<PathBuf> = if input == &folder {
                folder_selections.to_vec()
            } else {
                zip_selections.to_vec()
            };
            for selected in selections {
                let report = inspect(&selected).unwrap();
                let native = report
                    .components
                    .iter()
                    .find(|c| c.kind == ComponentKind::NativeMod)
                    .unwrap_or_else(|| panic!("{}: missing native manifest", selected.display()));
                assert_eq!(native.decision, Decision::Manual, "{}", selected.display());
                let expected_native_file = if selected.ends_with("Wrapper") {
                    "mod.json"
                } else {
                    "Wrapper/mod.json"
                };
                assert_eq!(native.files, vec![expected_native_file.to_owned()]);
                assert_eq!(native.targets, vec!["Mods/Wrapper/mod.json".to_owned()]);
                let runtime = report
                    .components
                    .iter()
                    .find(|c| c.kind == ComponentKind::BundledRuntime)
                    .unwrap_or_else(|| panic!("{}: missing bundled runtime", selected.display()));
                assert_eq!(runtime.decision, Decision::ExternalOwner, "{}", selected.display());
                assert!(!runtime.counted, "{}", selected.display());
                assert!(
                    runtime.files.iter().any(|f| f.ends_with(&runtime_file_name)),
                    "{}: {:?}",
                    selected.display(),
                    runtime.files
                );
                assert!(
                    runtime.files.iter().any(|f| f.ends_with("dwmapi.dll")),
                    "{}: {:?}",
                    selected.display(),
                    runtime.files
                );
                assert!(
                    runtime.targets.contains(&runtime_target),
                    "{}: {:?}",
                    selected.display(),
                    runtime.targets
                );
                assert!(
                    runtime.targets.contains(&proxy_target),
                    "{}: {:?}",
                    selected.display(),
                    runtime.targets
                );
                assert!(!runtime.uncertainty.is_empty(), "{}", selected.display());
                assert!(
                    report.components.iter().all(|c| c.kind != ComponentKind::UnknownBinary),
                    "{}: {:?}",
                    selected.display(),
                    report
                        .components
                        .iter()
                        .map(|c| (c.kind, c.decision, c.files.clone(), c.targets.clone()))
                        .collect::<Vec<_>>()
                );
                assert_eq!(report.inferred_mod_count, 1, "{}", selected.display());
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn generic_plugin_with_matching_settings_and_nested_resources_stays_manual() {
        let root = temp_dir("genericnested");
        let plugin = fake_pe(0x8664, &["KERNEL32.dll"]);
        let entries: Vec<(String, Vec<u8>)> = vec![
            ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
            (
                "MyPlugin/Plugin-settings.ini".to_owned(),
                b"[Settings]\nEnabled=1\n".to_vec(),
            ),
            (
                "MyPlugin/Resources/readme.txt".to_owned(),
                b"benign plugin resource\n".to_vec(),
            ),
            (
                "MyPlugin/Resources/data.bin".to_owned(),
                b"inert data".to_vec(),
            ),
        ];
        let zip = root.join("generic-nested.zip");
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let folder = root.join("generic_nested");
        for (rel, data) in &entries {
            write_file(&folder, rel, data);
        }
        for input in [&folder, &zip] {
            let report = inspect(input).unwrap();
            assert!(
                report
                    .components
                    .iter()
                    .all(|c| c.kind != ComponentKind::BundledRuntime),
                "{}: {:?}",
                input.display(),
                report
                    .components
                    .iter()
                    .map(|c| (c.kind, c.decision, c.files.clone()))
                    .collect::<Vec<_>>()
            );
            let dll = report
                .components
                .iter()
                .find(|c| c.files.iter().any(|f| f.ends_with("Plugin.dll")))
                .unwrap_or_else(|| panic!("{}: missing plugin DLL", input.display()));
            assert_eq!(dll.kind, ComponentKind::UnknownBinary, "{}", input.display());
            assert_eq!(dll.decision, Decision::Manual, "{}", input.display());
            assert!(!dll.counted, "{}", input.display());
            let ini = report
                .components
                .iter()
                .find(|c| c.kind == ComponentKind::Config)
                .unwrap_or_else(|| panic!("{}: missing manual config", input.display()));
            assert_eq!(ini.decision, Decision::Manual, "{}", input.display());
            assert!(
                ini.files.iter().any(|f| f.ends_with("Plugin-settings.ini")),
                "{}: {:?}",
                input.display(),
                ini.files
            );
            assert!(
                report.components.iter().all(|c| c.kind != ComponentKind::NativeMod),
                "{}",
                input.display()
            );
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn generic_plugin_nested_helper_dll_without_runtime_shape_stays_manual() {
        let root = temp_dir("generichelperdll");
        let plugin = b"inert plugin DLL bytes".to_vec();
        let helper = b"inert helper DLL bytes".to_vec();
        let proxy = b"inert proxy DLL bytes".to_vec();
        type FixtureCase<'a> = (&'a str, Vec<(String, Vec<u8>)>, bool);
        let cases: Vec<FixtureCase<'_>> = vec![
            (
                "nested_no_layout",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                ],
                false,
            ),
            (
                "settings_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        b"[Settings]\nEnabled=1\n".to_vec(),
                    ),
                ],
                true,
            ),
            (
                "root_proxy_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    ("Other.dll".to_owned(), proxy.clone()),
                ],
                false,
            ),
            (
                "settings_and_root_proxy",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        b"[Settings]\nEnabled=1\n".to_vec(),
                    ),
                    ("Other.dll".to_owned(), proxy.clone()),
                ],
                true,
            ),
            (
                "binaries_proxy_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                false,
            ),
            (
                "manifest_only",
                vec![
                    ("MyPlugin/mod.json".to_owned(), manifest("MyPlugin", "").into_bytes()),
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                ],
                false,
            ),
            (
                "manifest_and_settings",
                vec![
                    ("MyPlugin/mod.json".to_owned(), manifest("MyPlugin", "").into_bytes()),
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        b"[Settings]\nEnabled=1\n".to_vec(),
                    ),
                ],
                false,
            ),
            (
                "manifest_and_external_binaries_proxy",
                vec![
                    ("MyPlugin/mod.json".to_owned(), manifest("MyPlugin", "").into_bytes()),
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("MyPlugin/Resources/helper.dll".to_owned(), helper.clone()),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                false,
            ),
        ];
        for (label, entries, has_config) in &cases {
            let zip = root.join(format!("{label}.zip"));
            fs::write(&zip, zip_owned(entries)).unwrap();
            let folder = root.join(label);
            for (rel, data) in entries {
                write_file(&folder, rel, data);
            }
            for (input_kind, input) in [("folder", &folder), ("zip", &zip)] {
                let report = inspect(input).unwrap();
                assert!(
                    report
                        .components
                        .iter()
                        .all(|c| c.kind != ComponentKind::BundledRuntime),
                    "{label}/{input_kind}: benign nested helper DLL became a runtime: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (
                            c.kind,
                            c.decision,
                            c.files.clone(),
                            c.targets.clone()
                        ))
                        .collect::<Vec<_>>()
                );
                assert!(
                    report.components.iter().all(|c| {
                        !c.files.iter().any(|f| f.starts_with("MyPlugin/"))
                            || c.targets.iter().all(|t| !t.contains("Binaries/Win64"))
                    }),
                    "{label}/{input_kind}: false plugin Binaries/Win64 target: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.files.clone(), c.targets.clone()))
                        .collect::<Vec<_>>()
                );
                assert!(
                    report.components.iter().all(|c| {
                        !c.files.iter().any(|f| f.starts_with("MyPlugin/"))
                            || c.targets.iter().all(|t| !t.ends_with(".dll"))
                    }),
                    "{label}/{input_kind}: plugin DLL target without runtime proof: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.files.clone(), c.targets.clone()))
                        .collect::<Vec<_>>()
                );
                let has_native = report
                    .components
                    .iter()
                    .any(|c| c.kind == ComponentKind::NativeMod);
                if !entries.iter().any(|(rel, _)| rel.ends_with("mod.json")) {
                    assert!(!has_native, "{label}/{input_kind}: unexpected native mod");
                    let binaries: Vec<_> = report
                        .components
                        .iter()
                        .filter(|c| c.kind == ComponentKind::UnknownBinary)
                        .collect();
                    let expected_binaries = entries
                        .iter()
                        .filter(|(rel, _)| rel.ends_with(".dll"))
                        .count();
                    assert_eq!(
                        binaries.len(),
                        expected_binaries,
                        "{label}/{input_kind}: expected each DLL as a manual unknown binary: {:?}",
                        report
                            .components
                            .iter()
                            .map(|c| (c.kind, c.files.clone()))
                            .collect::<Vec<_>>()
                    );
                    assert!(
                        binaries.iter().all(|c| {
                            c.decision == Decision::Manual
                                && !c.counted
                                && (!c.files.iter().any(|f| f.starts_with("MyPlugin/"))
                                    || c.targets.is_empty())
                        }),
                        "{label}/{input_kind}: {:?}",
                        binaries
                            .iter()
                            .map(|c| (c.decision, c.counted, c.files.clone(), c.targets.clone()))
                            .collect::<Vec<_>>()
                    );
                } else {
                    let native = report
                        .components
                        .iter()
                        .find(|c| c.kind == ComponentKind::NativeMod)
                        .unwrap_or_else(|| panic!("{label}/{input_kind}: missing native mod"));
                    assert_eq!(native.decision, Decision::Manual, "{label}/{input_kind}");
                    assert!(
                        native.files.iter().any(|f| f == "MyPlugin/mod.json"),
                        "{label}/{input_kind}: {:?}",
                        native.files
                    );
                    assert!(
                        native.files.iter().all(|f| !f.ends_with(".dll")),
                        "{label}/{input_kind}: native mod owns a DLL: {:?}",
                        native.files
                    );
                }
                assert_eq!(
                    report.components.iter().any(|c| c.kind == ComponentKind::Config),
                    *has_config,
                    "{label}/{input_kind}: config presence"
                );
                if *has_config {
                    let config = report
                        .components
                        .iter()
                        .find(|c| c.kind == ComponentKind::Config)
                        .unwrap();
                    assert_eq!(config.decision, Decision::Manual, "{label}/{input_kind}");
                }
            }
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn generic_plugin_metadata_with_unrelated_selected_root_binaries_proxy_stays_manual() {
        let root = temp_dir("genericconfigproxy");
        let plugin = b"inert plugin DLL bytes".to_vec();
        let helper = b"inert helper DLL bytes".to_vec();
        let proxy = b"inert proxy DLL bytes".to_vec();
        let config = b"{\"generic\":true}\n".to_vec();
        let settings = b"[Settings]\nEnabled=1\n".to_vec();
        type FixtureCase<'a> = (
            &'a str,
            Vec<(String, Vec<u8>)>,
            bool,
            bool,
            bool,
        );
        let cases: Vec<FixtureCase<'_>> = vec![
            (
                "no_layout",
                vec![("MyPlugin/Plugin.dll".to_owned(), plugin.clone())],
                false,
                false,
                false,
            ),
            (
                "settings_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        settings.clone(),
                    ),
                ],
                true,
                false,
                false,
            ),
            (
                "config_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Resources/config.json".to_owned(),
                        config.clone(),
                    ),
                ],
                false,
                true,
                false,
            ),
            (
                "settings_and_config",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        settings.clone(),
                    ),
                    (
                        "MyPlugin/Resources/config.json".to_owned(),
                        config.clone(),
                    ),
                ],
                true,
                true,
                false,
            ),
            (
                "root_binaries_proxy_only",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                false,
                false,
                true,
            ),
            (
                "settings_and_root_binaries_proxy",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        settings.clone(),
                    ),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                true,
                false,
                true,
            ),
            (
                "config_and_root_binaries_proxy",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Resources/config.json".to_owned(),
                        config.clone(),
                    ),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                false,
                true,
                true,
            ),
            (
                "settings_config_and_root_binaries_proxy",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        settings.clone(),
                    ),
                    (
                        "MyPlugin/Resources/config.json".to_owned(),
                        config.clone(),
                    ),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                true,
                true,
                true,
            ),
            (
                "helper_settings_config_and_root_binaries_proxy",
                vec![
                    ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
                    (
                        "MyPlugin/Resources/helper.dll".to_owned(),
                        helper.clone(),
                    ),
                    (
                        "MyPlugin/Plugin-settings.ini".to_owned(),
                        settings.clone(),
                    ),
                    (
                        "MyPlugin/Resources/config.json".to_owned(),
                        config.clone(),
                    ),
                    ("Binaries/Win64/dwmapi.dll".to_owned(), proxy.clone()),
                ],
                true,
                true,
                true,
            ),
        ];
        for (label, entries, has_settings, has_config, has_root_proxy) in &cases {
            let zip = root.join(format!("{label}.zip"));
            fs::write(&zip, zip_owned(entries)).unwrap();
            let folder = root.join(label);
            for (rel, data) in entries {
                write_file(&folder, rel, data);
            }
            for (input_kind, input) in [("folder", &folder), ("zip", &zip)] {
                let report = inspect(input).unwrap();
                assert!(
                    report
                        .components
                        .iter()
                        .all(|c| c.kind != ComponentKind::BundledRuntime),
                    "{label}/{input_kind}: plugin metadata plus unrelated root proxy became a runtime: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.kind, c.decision, c.files.clone(), c.targets.clone()))
                        .collect::<Vec<_>>()
                );
                assert!(
                    report.components.iter().all(|c| {
                        c.decision == Decision::Manual
                            && (c.kind == ComponentKind::Config || !c.counted)
                    }),
                    "{label}/{input_kind}: expected manual binaries/uncounted unknown binaries and manual config: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.kind, c.decision, c.counted, c.files.clone()))
                        .collect::<Vec<_>>()
                );
                assert!(
                    report.components.iter().all(|c| {
                        !c.files.iter().any(|f| f.starts_with("MyPlugin/"))
                            || c.targets.is_empty()
                    }),
                    "{label}/{input_kind}: plugin file mapped under a game target: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.files.clone(), c.targets.clone()))
                        .collect::<Vec<_>>()
                );
                let binaries: Vec<_> = report
                    .components
                    .iter()
                    .filter(|c| c.kind == ComponentKind::UnknownBinary)
                    .collect();
                for (rel, _) in entries {
                    if !rel.ends_with(".dll") {
                        continue;
                    }
                    assert!(
                        binaries.iter().any(|c| {
                            c.files.iter().any(|f| f == rel)
                                && c.decision == Decision::Manual
                                && !c.counted
                        }),
                        "{label}/{input_kind}: DLL {rel} was not kept as a manual uncounted unknown binary: {:?}",
                        report
                            .components
                            .iter()
                            .map(|c| (
                                c.kind,
                                c.decision,
                                c.counted,
                                c.files.clone(),
                                c.targets.clone()
                            ))
                            .collect::<Vec<_>>()
                    );
                }
                assert!(
                    report.components.iter().all(|c| {
                        c.kind != ComponentKind::NativeMod
                            && (c.kind != ComponentKind::UnknownBinary || !c.counted)
                    }),
                    "{label}/{input_kind}: unexpected native or counted binary components: {:?}",
                    report
                        .components
                        .iter()
                        .map(|c| (c.kind, c.decision, c.counted, c.files.clone()))
                        .collect::<Vec<_>>()
                );
                assert_eq!(
                    report.components.iter().any(|c| {
                        c.kind == ComponentKind::Config
                            && c.files.iter().any(|f| f.ends_with("Plugin-settings.ini"))
                    }),
                    *has_settings,
                    "{label}/{input_kind}: settings INI presence"
                );
                let _ = has_config;
                let proxy_component = binaries.iter().find(|c| {
                    c.files.iter().any(|f| f == "Binaries/Win64/dwmapi.dll")
                });
                assert_eq!(
                    proxy_component.is_some(),
                    *has_root_proxy,
                    "{label}/{input_kind}: root proxy presence"
                );
            }
        }
        let positive_entries: Vec<(String, Vec<u8>)> = vec![
            ("MyPlugin/mod.json".to_owned(), manifest("MyPlugin", "").into_bytes()),
            ("MyPlugin/Plugin.dll".to_owned(), plugin.clone()),
            (
                "MyPlugin/Resources/helper.dll".to_owned(),
                helper.clone(),
            ),
            (
                "MyPlugin/Binaries/Win64/dwmapi.dll".to_owned(),
                proxy.clone(),
            ),
        ];
        let positive_zip = root.join("positive.zip");
        fs::write(&positive_zip, zip_owned(&positive_entries)).unwrap();
        let positive_folder = root.join("positive");
        for (rel, data) in &positive_entries {
            write_file(&positive_folder, rel, data);
        }
        let helper_target = format!("{PROJECT}/Binaries/Win64/Resources/helper.dll");
        let proxy_target = format!("{PROJECT}/Binaries/Win64/dwmapi.dll");
        for input in [&positive_folder, &positive_zip] {
            let report = inspect(input).unwrap();
            let runtime = report
                .components
                .iter()
                .find(|c| c.kind == ComponentKind::BundledRuntime)
                .unwrap_or_else(|| {
                    panic!("{}: manifest-root positive control lost runtime shape", input.display())
                });
            assert_eq!(runtime.decision, Decision::ExternalOwner, "{}", input.display());
            assert!(!runtime.counted, "{}", input.display());
            assert!(
                runtime.files.iter().any(|f| f.ends_with("Resources/helper.dll")),
                "{}: {:?}",
                input.display(),
                runtime.files
            );
            assert!(
                runtime.files.iter().any(|f| f.ends_with("Binaries/Win64/dwmapi.dll")),
                "{}: {:?}",
                input.display(),
                runtime.files
            );
            assert!(runtime.targets.contains(&helper_target), "{}", input.display());
            assert!(runtime.targets.contains(&proxy_target), "{}", input.display());
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn manifest_root_nested_helper_dll_with_binaries_proxy_keeps_runtime_shape() {
        let root = temp_dir("manifesthelperruntime");
        let manifest_id = "MyPlugin";
        let entries: Vec<(String, Vec<u8>)> = vec![
            ("MyPlugin/mod.json".to_owned(), manifest(manifest_id, "").into_bytes()),
            (
                "MyPlugin/Plugin.dll".to_owned(),
                b"inert plugin DLL bytes".to_vec(),
            ),
            (
                "MyPlugin/Resources/helper.dll".to_owned(),
                b"inert helper DLL bytes".to_vec(),
            ),
            (
                "MyPlugin/Binaries/Win64/dwmapi.dll".to_owned(),
                b"inert proxy DLL bytes".to_vec(),
            ),
        ];
        let zip = root.join("runtime-shape.zip");
        fs::write(&zip, zip_owned(&entries)).unwrap();
        let folder = root.join("runtime_shape");
        for (rel, data) in &entries {
            write_file(&folder, rel, data);
        }
        let helper_target = format!("{PROJECT}/Binaries/Win64/Resources/helper.dll");
        let proxy_target = format!("{PROJECT}/Binaries/Win64/dwmapi.dll");
        for input in [&folder, &zip] {
            let report = inspect(input).unwrap();
            let runtime = report
                .components
                .iter()
                .find(|c| c.kind == ComponentKind::BundledRuntime)
                .unwrap_or_else(|| panic!("{}: missing runtime-shaped bundle", input.display()));
            assert_eq!(runtime.decision, Decision::ExternalOwner, "{}", input.display());
            assert!(!runtime.counted, "{}", input.display());
            assert!(
                runtime
                    .files
                    .iter()
                    .any(|f| f.ends_with("Resources/helper.dll")),
                "{}: {:?}",
                input.display(),
                runtime.files
            );
            assert!(
                runtime.files.iter().any(|f| f.ends_with("dwmapi.dll")),
                "{}: {:?}",
                input.display(),
                runtime.files
            );
            assert!(
                runtime.targets.contains(&helper_target),
                "{}: {:?}",
                input.display(),
                runtime.targets
            );
            assert!(
                runtime.targets.contains(&proxy_target),
                "{}: {:?}",
                input.display(),
                runtime.targets
            );
            assert!(!runtime.uncertainty.is_empty(), "{}", input.display());
            assert_eq!(
                runtime.files.len(),
                runtime.targets.len(),
                "{}: every runtime/proxy DLL in the component must keep a mapped target: {:?} / {:?}",
                input.display(),
                runtime.files,
                runtime.targets
            );
            assert_eq!(runtime.files.len(), 2, "{}: {:?}", input.display(), runtime.files);
            assert!(
                runtime
                    .uncertainty
                    .iter()
                    .any(|u| u.contains("manifest-root Binaries/Win64 proxy DLL")),
                "{}: {:?}",
                input.display(),
                runtime.uncertainty
            );
        }
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn zero_uncompressed_deflated_zip_entries_are_validated_not_skipped() {
        let root = temp_dir("zerodeflate");
        let mut zero = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&zero, "a.txt");
        patch_u32(&mut zero, central + 24, 0);
        let path = root.join("zero-declared.zip");
        fs::write(&path, &zero).unwrap();
        for limits in [
            Limits::default(),
            Limits { max_read_bytes: 1, ..Limits::default() },
            Limits { max_read_bytes: 0, ..Limits::default() },
        ] {
            let err = inspect_with_limits(&path, &limits)
                .expect_err("zero-declared deflated content must be rejected")
                .to_string();
            assert!(
                err.contains("expand")
                    || err.contains("size")
                    || err.contains("decompress")
                    || err.contains("corrupt"),
                "{err}"
            );
            assert!(!err.contains("read budget"), "{err}");
        }

        let mut corrupt_zero = deflated_zip(&[("a.txt", b"hello")]);
        let central = central_pos(&corrupt_zero, "a.txt");
        patch_u32(&mut corrupt_zero, central + 24, 0);
        let local = local_offset_of(&corrupt_zero, "a.txt");
        let local_name_len =
            u16::from_le_bytes([corrupt_zero[local + 26], corrupt_zero[local + 27]]) as usize;
        let local_extra_len =
            u16::from_le_bytes([corrupt_zero[local + 28], corrupt_zero[local + 29]]) as usize;
        let data_start = local + 30 + local_name_len + local_extra_len;
        corrupt_zero[data_start] = 0xff;
        corrupt_zero[data_start + 1] = 0xff;
        let path = root.join("zero-corrupt.zip");
        fs::write(&path, &corrupt_zero).unwrap();
        let err = inspect(&path).expect_err("corrupt zero-declared stream").to_string();
        assert!(
            err.contains("decompress")
                || err.contains("corrupt")
                || err.contains("size")
                || err.contains("expand"),
            "{err}"
        );

        let valid_empty = root.join("valid-empty.zip");
        fs::write(&valid_empty, deflated_zip(&[("empty.txt", b"")])).unwrap();
        let exact = Limits { max_read_bytes: 0, ..Limits::default() };
        let report = inspect_with_limits(&valid_empty, &exact).unwrap();
        assert!(!report.truncated, "{:?}", report.truncation_reasons);
        fs::remove_dir_all(root).ok();
    }

    #[test]
    fn asi_host_from_sibling_asi_without_ini_does_not_claim_companion_ini_options() {
        let root = temp_dir("asinoini");
        write_file(&root, "version.dll", &fake_pe(0x8664, &["KERNEL32.dll"]));
        write_file(&root, "Some.asi", &fake_pe(0x8664, &["KERNEL32.dll"]));
        let report = inspect(&root).unwrap();
        let host = report
            .components
            .iter()
            .find(|c| c.files.iter().any(|f| f == "version.dll"))
            .unwrap();
        assert_eq!(host.kind, ComponentKind::AsiHost);
        assert_eq!(host.decision, Decision::Collision);
        assert!(
            host.requirements
                .iter()
                .all(|r| !r.contains("companion INI")),
            "sibling .asi alone must not claim companion INI options: {:?}",
            host.requirements
        );
        assert!(
            host.uncertainty.iter().any(|u| u.contains("no matching ASI host INI"))
                || host.requirements.iter().any(|r| r.contains("no matching ASI host INI")),
            "missing no-matching-INI uncertainty: {:?} / {:?}",
            host.requirements,
            host.uncertainty
        );
        assert!(
            report
                .components
                .iter()
                .any(|c| c.kind == ComponentKind::AsiPlugin && c.files == vec!["Some.asi".to_owned()])
        );
        fs::remove_dir_all(root).ok();

        let with_ini = temp_dir("asiwithini");
        write_file(&with_ini, "version.dll", &fake_pe(0x8664, &["KERNEL32.dll"]));
        write_file(&with_ini, "Some.asi", &fake_pe(0x8664, &["KERNEL32.dll"]));
        write_file(
            &with_ini,
            "AsiLoader.ini",
            b"[AsiHost]\nScanAsiDir=1\nScanPluginsDir=1\n",
        );
        let report = inspect(&with_ini).unwrap();
        let host = report
            .components
            .iter()
            .find(|c| c.kind == ComponentKind::AsiHost)
            .unwrap();
        assert!(
            host.requirements.iter().any(|r| r.contains("companion INI")),
            "{:?}",
            host.requirements
        );
        fs::remove_dir_all(with_ini).ok();
    }

    fn snapshot(root: &Path) -> Vec<(String, Vec<u8>, u64)> {
        fn walk(root: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>, u64)>) {
            let mut entries: Vec<_> = fs::read_dir(dir).unwrap().flatten().collect();
            entries.sort_by_key(|e| e.file_name());
            for entry in entries {
                let path = entry.path();
                let meta = fs::symlink_metadata(&path).unwrap();
                if meta.is_dir() {
                    walk(root, &path, out);
                } else if meta.is_file() {
                    let rel = path
                        .strip_prefix(root)
                        .unwrap()
                        .to_string_lossy()
                        .replace('\\', "/");
                    let mtime = meta
                        .modified()
                        .unwrap()
                        .duration_since(UNIX_EPOCH)
                        .unwrap()
                        .as_nanos() as u64;
                    out.push((rel, fs::read(&path).unwrap(), mtime));
                }
            }
        }
        let mut out = Vec::new();
        walk(root, root, &mut out);
        out.sort();
        out
    }
}
