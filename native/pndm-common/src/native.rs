//! Explicit per-mod native plugin entries (H49).
//!
//! Pandemonium remains the sole owner of `<Win64>/version.dll`.  The loader
//! never scans the game folder or `Mods/` for executable payloads: only a
//! `mod.json` `nativeEntry` object with an explicit relative path, SHA-256,
//! architecture and role can schedule a `LoadLibrary` call.  User enablement
//! (`state.json` `nativeEnabled`) defaults to off.
//!
//! This module is host-testable (no Windows calls): it validates metadata,
//! path containment, PE x64 architecture, identity pin, companion settings,
//! duplicate component/name conflicts, safe-boot bypass, interrupted-startup
//! recovery, and produces the durable status read by the Mods panel.  The
//! caller supplies the actual mapping closure.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::LoaderPaths;

pub const SCHEMA: u32 = 1;
const MAX_MOD_DIRS: usize = 512;
const MAX_MOD_JSON: u64 = 256 * 1024;
const MAX_PE_READ: usize = 64 * 1024;
const MAX_SETTINGS: usize = 16;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeEntryMeta {
    pub path: String,
    pub sha256: String,
    pub architecture: String,
    pub role: String,
    #[serde(default)]
    pub settings: Vec<String>,
    #[serde(default, rename = "gameBuildSha256")]
    pub game_build_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeEntryResult {
    pub id: String,
    /// `disabled`, `blocked`, `bypassed`, `queued`, `loaded` or `failed`.
    pub phase: String,
    pub reason: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub architecture: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub owner: String,
    #[serde(default)]
    pub restart_required: bool,
    #[serde(default)]
    pub requested: bool,
    #[serde(default)]
    pub settings: Vec<String>,
    #[serde(default)]
    pub game_build_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeStatus {
    pub schema: u32,
    pub pid: u32,
    pub started_at: u64,
    #[serde(default)]
    pub game_exe_sha256: String,
    #[serde(default)]
    pub bypassed: bool,
    #[serde(default)]
    pub bypass_reason: Option<String>,
    #[serde(default)]
    pub interrupted_previous: bool,
    #[serde(default)]
    pub competing_host: Option<String>,
    #[serde(default)]
    pub entries: Vec<NativeEntryResult>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NativeLoad {
    pub id: String,
    pub path: PathBuf,
    pub sha256: String,
}

#[derive(Debug, Clone)]
pub struct NativePlan {
    pub status: NativeStatus,
    pub loads: Vec<NativeLoad>,
    retained_interrupted: Vec<InProgressEntry>,
    prior_marker_present: bool,
    prior_marker_valid: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct InProgressEntry {
    id: String,
    sha256: String,
    path: String,
}

fn now_default() -> (u32, u64) {
    let pid = std::process::id();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    (pid, now)
}

fn sha256_file(path: &Path) -> io::Result<String> {
    let mut file = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        use std::io::Read;
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

fn hex64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn valid_rel_path(value: &str) -> Result<String, String> {
    if value.is_empty() {
        return Err("'path' is empty".into());
    }
    let normalized = value.replace('\\', "/");
    if normalized.starts_with('/')
        || normalized.contains(':')
        || normalized.chars().any(|c| matches!(c, '<' | '>' | '|' | '"' | '?' | '*') || c == '\0')
    {
        return Err(format!("'path' must be a relative path inside the mod folder: {value}"));
    }
    let mut parts = Vec::new();
    for part in normalized.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return Err(format!("'path' contains an empty, '.' or '..' segment (must stay inside the mod folder): {value}"));
        }
        parts.push(part);
    }
    if parts.is_empty() {
        return Err("'path' is empty".into());
    }
    let ext = Path::new(parts.last().unwrap())
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if ext != "dll" && ext != "asi" {
        return Err(format!("'path' must name a .dll or .asi file: {value}"));
    }
    Ok(parts.join("/"))
}

/// Parse and strictly validate the `nativeEntry` object in a parsed mod.json.
pub fn parse_native_entry(mod_json: &Value) -> Option<Result<NativeEntryMeta, String>> {
    let object = mod_json.as_object()?;
    let raw = object.get("nativeEntry")?;
    let Some(entry) = raw.as_object() else {
        return Some(Err("'nativeEntry' must be an object".into()));
    };
    for key in entry.keys() {
        if !matches!(
            key.as_str(),
            "path" | "sha256" | "architecture" | "role" | "settings" | "gameBuildSha256"
        ) {
            return Some(Err(format!("unknown 'nativeEntry' field '{key}'")));
        }
    }
    let required = |key: &str| -> Result<String, String> {
        entry
            .get(key)
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .ok_or_else(|| format!("'nativeEntry.{key}' is required text"))
    };
    let path = match required("path") {
        Ok(value) => match valid_rel_path(&value) {
            Ok(p) => p,
            Err(err) => return Some(Err(format!("nativeEntry.{err}"))),
        },
        Err(err) => return Some(Err(err)),
    };
    let sha256 = match required("sha256") {
        Ok(v) if hex64(&v) => v.to_ascii_lowercase(),
        Ok(_) => return Some(Err("'nativeEntry.sha256' must be 64 hex characters".into())),
        Err(e) => return Some(Err(e)),
    };
    let architecture = match required("architecture") {
        Ok(v) if v == "x64" || v == "x86" || v == "arm64" => v,
        Ok(_) => return Some(Err("'nativeEntry.architecture' must be \"x64\"".into())),
        Err(e) => return Some(Err(e)),
    };
    let role = match required("role") {
        Ok(v) if v == "standalone" || v == "proxy" => v,
        Ok(_) => return Some(Err("'nativeEntry.role' must be \"standalone\" or \"proxy\"".into())),
        Err(e) => return Some(Err(e)),
    };
    let mut settings = Vec::new();
    if let Some(value) = entry.get("settings") {
        let Some(list) = value.as_array() else {
            return Some(Err("'nativeEntry.settings' must be an array".into()));
        };
        if list.len() > MAX_SETTINGS {
            return Some(Err("'nativeEntry.settings' has too many entries".into()));
        }
        let mut seen = BTreeSet::new();
        for (index, item) in list.iter().enumerate() {
            let Some(text) = item.as_str() else {
                return Some(Err(format!(
                    "'nativeEntry.settings' entry #{} must be text",
                    index + 1
                )));
            };
            let normalized = match valid_rel_path(text) {
                Ok(p) => p,
                Err(err) => {
                    // Companion settings are often .ini files, so only apply
                    // relative-path containment here, not the DLL extension rule.
                    let normalized = text.replace('\\', "/");
                    let invalid = text.is_empty()
                        || normalized.starts_with('/')
                        || normalized.contains(':')
                        || normalized.split('/').any(|s| s.is_empty() || s == "." || s == "..")
                        || text.chars().any(|c| matches!(c, '<' | '>' | '|' | '"' | '?' | '*') || c == '\0');
                    if invalid {
                        return Some(Err(format!(
                            "nativeEntry.settings[{}]: {err}",
                            index + 1
                        )));
                    }
                    normalized
                }
            };
            if !seen.insert(normalized.to_ascii_lowercase()) {
                return Some(Err(format!(
                    "'nativeEntry.settings' has duplicate entry '{normalized}'"
                )));
            }
            settings.push(normalized);
        }
    }
    let game_build_sha256 = match entry.get("gameBuildSha256") {
        None => None,
        Some(Value::String(v)) if hex64(v) => Some(v.to_ascii_lowercase()),
        Some(_) => {
            return Some(Err(
                "'nativeEntry.gameBuildSha256' must be 64 hex characters".into(),
            ))
        }
    };
    Some(Ok(NativeEntryMeta {
        path,
        sha256,
        architecture,
        role,
        settings,
        game_build_sha256,
    }))
}

fn normalize_json_view(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut out = serde_json::Map::new();
            for (key, item) in map {
                if !item.is_null() {
                    out.insert(key.clone(), normalize_json_view(item));
                }
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|item| {
                    if item.is_null() {
                        Value::Null
                    } else {
                        normalize_json_view(item)
                    }
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

fn valid_mod_id(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn lua_bad_path(path: &str) -> bool {
    path.starts_with('/')
        || path.starts_with('\\')
        || path.contains("..")
        || (path.len() >= 2
            && path.as_bytes()[0].is_ascii_alphabetic()
            && path.as_bytes()[1] == b':')
        || path
            .chars()
            .any(|c| matches!(c, '<' | '>' | '|' | '"' | '?' | '*'))
}

fn lua_is_https_url(value: &str) -> bool {
    if value.chars().any(char::is_whitespace) {
        return false;
    }
    let Some(rest) = value.strip_prefix("https://") else {
        return false;
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    !host.is_empty() && !host.contains('@')
}

fn lua_is_github_repo(value: &str) -> bool {
    let mut parts = value.split('/');
    let (Some(owner), Some(repo), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let owner_ok = (1..=39).contains(&owner.len())
        && owner
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric())
        && owner
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-')
        && !owner.ends_with('-');
    let repo_ok = (1..=100).contains(&repo.len())
        && repo
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        && repo != "."
        && repo != "..";
    owner_ok && repo_ok
}

fn lua_semver_parse(text: &str) -> Option<(u64, u64, u64, u8)> {
    let trimmed = text.trim();
    let trimmed = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let core = trimmed
        .split_once('-')
        .map(|(head, _)| head)
        .unwrap_or(trimmed);
    let core = core
        .split_once('+')
        .map(|(head, _)| head)
        .unwrap_or(core);
    if core.contains("..") || core.ends_with('.') {
        return None;
    }
    let parts: Vec<&str> = core.split('.').collect();
    if parts.is_empty() || parts.len() > 3 {
        return None;
    }
    let mut nums = [0u64; 3];
    for (index, part) in parts.iter().enumerate() {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        nums[index] = part.parse::<u64>().ok()?;
    }
    // Lua permits empty minor/patch components ("1..2" rejected above, "1." rejected).
    if parts.len() == 1 && core.contains('.') {
        return None;
    }
    Some((nums[0], nums[1], nums[2], parts.len() as u8))
}

fn lua_semver_range_valid(text: &str) -> bool {
    if text.trim().is_empty() {
        return false;
    }
    for tok in text.split_whitespace() {
        if tok == "*" || tok == "x" {
            continue;
        }
        let (op, rest) = if let Some(rest) = tok.strip_prefix(">=") {
            (">=", rest)
        } else if let Some(rest) = tok.strip_prefix("<=") {
            ("<=", rest)
        } else if let Some(rest) = tok.strip_prefix('>') {
            (">", rest)
        } else if let Some(rest) = tok.strip_prefix('<') {
            ("<", rest)
        } else if let Some(rest) = tok.strip_prefix('^') {
            ("^", rest)
        } else if let Some(rest) = tok.strip_prefix('~') {
            ("~", rest)
        } else if let Some(rest) = tok.strip_prefix('=') {
            ("=", rest)
        } else {
            ("=", tok)
        };
        if rest.is_empty() {
            return false;
        }
        let mut stripped = rest.to_string();
        let mut wild = false;
        for _ in 0..2 {
            for suffix in [".x", ".X", ".*"] {
                if stripped.ends_with(suffix) {
                    stripped.truncate(stripped.len() - suffix.len());
                    wild = true;
                    break;
                }
            }
        }
        if lua_semver_parse(&stripped).is_none() {
            return false;
        }
        if wild && op != "=" {
            return false;
        }
    }
    true
}

fn as_lua_list(value: &Value) -> Option<Vec<&Value>> {
    match value {
        Value::Array(items) => Some(items.iter().collect()),
        // Lua decodes a JSON object to a table; ipairs over string keys is empty.
        Value::Object(_) => Some(Vec::new()),
        _ => None,
    }
}

fn number_finite(value: &Value) -> Option<f64> {
    value.as_f64().filter(|n| n.is_finite())
}

fn validate_lua_setting(raw: &Value, index: usize) -> Result<(), String> {
    let where_prefix = format!("settings[{index}]: ");
    let Some(obj) = raw.as_object() else {
        return Err(format!("{where_prefix}setting must be an object"));
    };
    let key = obj
        .get("key")
        .and_then(Value::as_str)
        .filter(|key| valid_mod_id(key))
        .ok_or_else(|| {
            format!(
                "{where_prefix}setting 'key' must be a string of letters, digits or underscores"
            )
        })?;
    let where_ = format!("{where_prefix}setting '{key}': ");
    let kind = obj.get("type").and_then(Value::as_str).unwrap_or("");
    if !matches!(kind, "bool" | "number" | "choice" | "key" | "string") {
        return Err(format!(
            "{where_}'type' must be one of bool, number, choice, key, string"
        ));
    }
    for field in ["label", "description"] {
        if let Some(value) = obj.get(field) {
            if !value.is_string() {
                return Err(format!("{where_}'{field}' must be text"));
            }
        }
    }
    let mut min: Option<f64> = None;
    let mut max: Option<f64> = None;
    let mut step: Option<f64> = None;
    let mut choices: Vec<&str> = Vec::new();
    match kind {
        "number" => {
            for field in ["min", "max", "step"] {
                if let Some(value) = obj.get(field) {
                    let number = number_finite(value).ok_or_else(|| {
                        format!("{where_}'{field}' must be a number")
                    })?;
                    match field {
                        "min" => min = Some(number),
                        "max" => max = Some(number),
                        _ => step = Some(number),
                    }
                }
            }
            if step.is_some_and(|v| v <= 0.0) {
                return Err(format!("{where_}'step' must be greater than 0"));
            }
            if let (Some(lo), Some(hi)) = (min, max) {
                if lo > hi {
                    return Err(format!("{where_}'min' is greater than 'max'"));
                }
            }
        }
        "choice" => {
            let list = obj
                .get("choices")
                .and_then(as_lua_list)
                .filter(|list| !list.is_empty())
                .ok_or_else(|| {
                    format!(
                        "{where_}'choices' must be a non-empty array of strings"
                    )
                })?;
            let mut seen = BTreeSet::new();
            for choice in list {
                let text = choice.as_str().ok_or_else(|| {
                    format!("{where_}'choices' must contain only strings")
                })?;
                if !seen.insert(text) {
                    return Err(format!("{where_}duplicate choice '{text}'"));
                }
                choices.push(text);
            }
        }
        "string" => {
            if let Some(value) = obj.get("maxLength") {
                let number = number_finite(value).filter(|n| *n >= 1.0).ok_or_else(|| {
                    format!("{where_}'maxLength' must be a positive number")
                })?;
                let _ = number.floor() as usize;
            }
        }
        _ => {}
    }
    let default = obj.get("default");
    match kind {
        "bool" => {
            if let Some(value) = default {
                if !value.is_boolean() {
                    return Err(format!(
                        "{where_}invalid 'default': expected true or false"
                    ));
                }
            }
        }
        "number" => {
            if let Some(value) = default {
                if number_finite(value).is_none() {
                    return Err(format!(
                        "{where_}invalid 'default': expected a number"
                    ));
                }
            }
        }
        "choice" => {
            let first = choices
                .first()
                .ok_or_else(|| format!("{where_}'choices' is empty"))?;
            let text = match default {
                Some(value) => value.as_str().ok_or_else(|| {
                    format!(
                        "{where_}invalid 'default': expected one of: {}",
                        choices.join(", ")
                    )
                })?,
                None => first,
            };
            if !choices.contains(&text) {
                return Err(format!(
                    "{where_}invalid 'default': '{text}' is not one of: {}",
                    choices.join(", ")
                ));
            }
        }
        "key" => {
            let text = default.and_then(Value::as_str).ok_or_else(|| {
                format!("{where_}'default' is required for key settings")
            })?;
            if !valid_mod_id(text) {
                return Err(format!(
                    "{where_}invalid 'default': unknown key name {text}"
                ));
            }
        }
        "string" => {
            let text = match default {
                Some(value) => value.as_str().ok_or_else(|| {
                    format!("{where_}invalid 'default': expected text")
                })?,
                None => "",
            };
            let limit = obj
                .get("maxLength")
                .and_then(number_finite)
                .filter(|n| *n >= 1.0)
                .map(|n| n.floor() as usize)
                .unwrap_or(256);
            if text.len() > limit {
                return Err(format!(
                    "{where_}invalid 'default': text is too long (max {limit})"
                ));
            }
        }
        _ => {}
    }
    Ok(())
}

/// Validate mod.json with the loader's `core.manifest` rules before a native
/// DLL from that folder may be executed.  This keeps the Registry's accepted
/// metadata and the loader's native status/panel row in agreement.
fn validate_loader_manifest(value: &Value, folder: &str) -> Result<(), String> {
    let Some(obj) = value.as_object() else {
        return Err("mod.json must contain a JSON object".into());
    };
    if obj.get("format").and_then(number_finite) != Some(1.0) {
        return Err("'format' must be 1".into());
    }
    let id = obj
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| valid_mod_id(id))
        .ok_or_else(|| "'id' is required and may only contain letters, digits and underscores".to_string())?;
    if id != folder {
        return Err(format!("'id' ({id}) must equal the folder name ({folder})"));
    }
    let name = obj
        .get("name")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "'name' is required (non-empty text)".to_string())?;
    let _ = name;
    let version = obj
        .get("version")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "'version' is required (text such as \"1.0.0\")".to_string())?;
    let _ = version;
    for field in ["author", "description"] {
        if let Some(value) = obj.get(field) {
            if !value.is_string() {
                return Err(format!("'{field}' must be text"));
            }
        }
    }
    for field in ["homepage", "issues"] {
        if let Some(value) = obj.get(field) {
            let Some(url) = value.as_str() else {
                return Err(format!("'{field}' must be an https:// URL"));
            };
            if !lua_is_https_url(url) {
                return Err(format!("'{field}' must be an https:// URL"));
            }
        }
    }
    if let Some(value) = obj.get("license") {
        if !value.as_str().is_some_and(|s| !s.is_empty()) {
            return Err("'license' must be text".into());
        }
    }
    if let Some(value) = obj.get("authors") {
        let list = as_lua_list(value).ok_or_else(|| "'authors' must be an array of names".to_string())?;
        for (index, author) in list.iter().enumerate() {
            if !author.as_str().is_some_and(|s| !s.is_empty()) {
                return Err(format!(
                    "'authors' entry #{} must be non-empty text",
                    index + 1
                ));
            }
        }
    }
    if let Some(value) = obj.get("touchesSave") {
        if !value.is_boolean() {
            return Err("'touchesSave' must be true or false".into());
        }
    }
    if let Some(value) = obj.get("permissions") {
        let list = as_lua_list(value)
            .ok_or_else(|| "'permissions' must be an array of permission names".to_string())?;
        let mut seen = BTreeSet::new();
        for (index, permission) in list.iter().enumerate() {
            let valid = permission.as_str().is_some_and(|name| {
                let bytes = name.as_bytes();
                let Some(first) = bytes.first() else {
                    return false;
                };
                first.is_ascii_lowercase()
                    && bytes.iter().all(|b| {
                        b.is_ascii_lowercase()
                            || b.is_ascii_digit()
                            || matches!(b, b'_' | b'.' | b'-')
                    })
            });
            if !valid {
                return Err(format!(
                    "'permissions' entry #{} must be a lowercase name such as \"network\"",
                    index + 1
                ));
            }
            let name = permission.as_str().unwrap();
            if !seen.insert(name) {
                return Err(format!("duplicate permission '{name}'"));
            }
        }
    }
    if let Some(update) = obj.get("update") {
        let Some(u) = update.as_object() else {
            return Err("'update' must be an object".into());
        };
        let has_github = u.contains_key("github");
        let has_url = u.contains_key("url");
        if has_github == has_url {
            return Err("'update' must have either 'github' or 'url' (not both)".into());
        }
        if let Some(github) = u.get("github") {
            let Some(text) = github.as_str() else {
                return Err("'update.github' must look like \"owner/repo\"".into());
            };
            if !lua_is_github_repo(text) {
                return Err("'update.github' must look like \"owner/repo\"".into());
            }
            if let Some(asset) = u.get("asset") {
                let Some(asset) = asset.as_str() else {
                    return Err(format!(
                        "'update.asset' must be a file-name glob such as \"{id}-*.zip\""
                    ));
                };
                if asset.is_empty() || asset.contains('/') || asset.contains('\\') || asset.contains("..") {
                    return Err(format!(
                        "'update.asset' must be a file-name glob such as \"{id}-*.zip\""
                    ));
                }
            }
        } else if let Some(url) = u.get("url") {
            let Some(text) = url.as_str() else {
                return Err("'update.url' must be an https:// URL".into());
            };
            if !lua_is_https_url(text) {
                return Err("'update.url' must be an https:// URL".into());
            }
        }
        for key in u.keys() {
            if !matches!(key.as_str(), "github" | "asset" | "url") {
                return Err(format!("unknown 'update' field '{key}'"));
            }
        }
    }
    let mut api: Option<&str> = None;
    if let Some(value) = obj.get("api") {
        let Some(text) = value.as_str() else {
            return Err("'api' must be a version range such as \"^1.0\"".into());
        };
        if !lua_semver_range_valid(text) {
            return Err(format!("'api' is not a valid version range: {text}"));
        }
        api = Some(text);
    }
    if let Some(value) = obj.get("apiVersion") {
        let Some(text) = value.as_str() else {
            return Err("'apiVersion' must be a version or range such as \"1.0.0\" or \"^1.0\"".into());
        };
        if !lua_semver_range_valid(text) {
            return Err(format!("'apiVersion' is not a valid version or range: {text}"));
        }
        if let Some(previous) = api {
            if previous != text {
                return Err("'api' and 'apiVersion' cannot disagree".into());
            }
        }
    }
    if let Some(value) = obj.get("game") {
        let Some(text) = value.as_str() else {
            return Err("'game' must be a version such as \"1.0.0\"".into());
        };
        if lua_semver_parse(text).is_none() {
            return Err("'game' must be a version such as \"1.0.0\"".into());
        }
    }
    for field in ["lua", "icon"] {
        if let Some(value) = obj.get(field) {
            let Some(path) = value.as_str() else {
                return Err(format!(
                    "'{field}' must be a relative file path inside the mod folder"
                ));
            };
            if path.is_empty() || lua_bad_path(path) {
                return Err(format!(
                    "'{field}' must be a relative file path inside the mod folder"
                ));
            }
        }
    }
    if let Some(value) = obj.get("paks") {
        if !value.is_boolean() {
            return Err("'paks' must be true or false".into());
        }
    }
    if let Some(value) = obj.get("loadStage") {
        if !matches!(value.as_str(), Some("ready" | "early")) {
            return Err("'loadStage' must be \"ready\" or \"early\"".into());
        }
    }
    if let Some(value) = obj.get("saveNamespace") {
        let valid = value.as_str().is_some_and(|text| {
            !text.is_empty()
                && text.len() <= 64
                && text != "."
                && text != ".."
                && text.bytes().all(|b| {
                    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-')
                })
        });
        if !valid {
            return Err("'saveNamespace' must be 1..64 characters of letters, digits, '_', '-', or '.'".into());
        }
    }
    if let Some(value) = obj.get("luaCompat") {
        if value.as_str() != Some("extlua-4.0-subset-v1") {
            return Err("'luaCompat' must be \"extlua-4.0-subset-v1\"".into());
        }
    }
    for field in ["dependencies", "loadAfter"] {
        if let Some(value) = obj.get(field) {
            let label = if field == "dependencies" { "dependency" } else { "loadAfter entry" };
            let self_label = if field == "dependencies" {
                "a mod cannot depend on itself"
            } else {
                "a mod cannot loadAfter itself"
            };
            let list = as_lua_list(value).ok_or_else(|| format!("'{field}' must be an array of mod ids"))?;
            let mut seen = BTreeSet::new();
            for (index, item) in list.iter().enumerate() {
                let Some(dep) = item.as_str().filter(|d| valid_mod_id(d)) else {
                    return Err(format!("'{field}' entry #{} is not a valid mod id", index + 1));
                };
                if dep == id {
                    return Err(self_label.into());
                }
                if !seen.insert(dep) {
                    if field == "dependencies" {
                        return Err(format!("duplicate dependency '{dep}'"));
                    }
                    return Err(format!("duplicate loadAfter entry '{dep}'"));
                }
            }
            let _ = label;
        }
    }
    if let Some(value) = obj.get("settings") {
        let list = as_lua_list(value).ok_or_else(|| "'settings' must be an array".to_string())?;
        let mut seen = BTreeSet::new();
        for (index, setting) in list.iter().enumerate() {
            validate_lua_setting(setting, index + 1)?;
            let key = setting
                .as_object()
                .and_then(|o| o.get("key"))
                .and_then(Value::as_str)
                .unwrap_or("");
            if !seen.insert(key.to_string()) {
                return Err(format!("duplicate setting key '{key}'"));
            }
        }
    }
    // Validate nativeEntry as part of the manifest before a candidate is queued.
    if let Some(Err(err)) = parse_native_entry(value) {
        return Err(err);
    }
    Ok(())
}

/// Result of checking a PE header as an x64 DLL.  Only reads the header, never
/// executes code.
pub fn check_pe_x64_dll(bytes: &[u8]) -> Result<(), String> {
    if bytes.len() < 0x40 || &bytes[0..2] != b"MZ" {
        return Err("not a PE file (missing MZ header)".into());
    }
    let e_lfanew = u32::from_le_bytes([bytes[0x3c], bytes[0x3d], bytes[0x3e], bytes[0x3f]]) as usize;
    if e_lfanew < 0x40 || e_lfanew + 24 > bytes.len() {
        return Err("truncated PE header".into());
    }
    if &bytes[e_lfanew..e_lfanew + 4] != b"PE\0\0" {
        return Err("missing PE signature".into());
    }
    let machine = u16::from_le_bytes([bytes[e_lfanew + 4], bytes[e_lfanew + 5]]);
    if machine != 0x8664 {
        return Err(format!(
            "unsupported PE architecture (machine {machine:#06x}); only x64 is supported"
        ));
    }
    let characteristics =
        u16::from_le_bytes([bytes[e_lfanew + 22], bytes[e_lfanew + 23]]);
    if characteristics & 0x2000 == 0 {
        return Err("PE file is not a DLL".into());
    }
    Ok(())
}

fn inside(root: &Path, candidate: &Path) -> bool {
    let Ok(root) = root.canonicalize() else {
        return false;
    };
    let Ok(candidate) = candidate.canonicalize() else {
        return false;
    };
    candidate.starts_with(&root) && candidate != root
}

fn validate_file_in_mod(
    mod_dir: &Path,
    rel: &str,
    label: &str,
) -> Result<PathBuf, String> {
    let joined = mod_dir.join(rel);
    let meta = match fs::symlink_metadata(&joined) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return Err(format!("missing {label} '{rel}'"));
        }
        Err(err) => return Err(format!("cannot read {label} '{rel}': {err}")),
    };
    if meta.file_type().is_symlink() {
        return Err(format!("{label} '{rel}' must be a regular file, not a symlink"));
    }
    if !meta.is_file() {
        return Err(format!("{label} '{rel}' is not a regular file"));
    }
    if !inside(mod_dir, &joined) {
        return Err(format!("{label} '{rel}' escapes the mod folder"));
    }
    Ok(joined)
}

fn competing_host(paths: &LoaderPaths) -> Option<String> {
    let win64 = paths.project_dir()?.join("Binaries").join("Win64");
    if win64.join("dwmapi.dll").is_file() {
        Some("Win64/dwmapi.dll".into())
    } else {
        None
    }
}

fn read_state(state_path: &Path) -> (BTreeMap<String, bool>, BTreeMap<String, bool>) {
    let mut enabled = BTreeMap::new();
    let mut native_enabled = BTreeMap::new();
    let Ok(text) = fs::read_to_string(state_path) else {
        return (enabled, native_enabled);
    };
    let Ok(value) = serde_json::from_str::<Value>(&text) else {
        return (enabled, native_enabled);
    };
    for (key, map) in [
        ("enabled", &mut enabled),
        ("nativeEnabled", &mut native_enabled),
    ] {
        if let Some(obj) = value.get(key).and_then(Value::as_object) {
            for (id, flag) in obj {
                if let Some(flag) = flag.as_bool() {
                    map.insert(id.clone(), flag);
                }
            }
        }
    }
    (enabled, native_enabled)
}

fn read_in_progress(path: &Path) -> Option<Result<Vec<InProgressEntry>, String>> {
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return None,
        Err(err) => return Some(Err(format!("cannot read startup marker: {err}"))),
    };
    match serde_json::from_str::<Value>(&text) {
        Ok(value) => {
            if value.get("schema").and_then(Value::as_u64) != Some(SCHEMA as u64) {
                return Some(Err("startup marker has an unsupported schema".into()));
            }
            let Some(entries) = value.get("entries").and_then(Value::as_array) else {
                return Some(Err("startup marker has no entry list".into()));
            };
            let mut out = Vec::new();
            for entry in entries {
                let (Some(id), Some(sha256), Some(path)) = (
                    entry.get("id").and_then(Value::as_str),
                    entry.get("sha256").and_then(Value::as_str),
                    entry.get("path").and_then(Value::as_str),
                ) else {
                    return Some(Err("startup marker entry is malformed".into()));
                };
                out.push(InProgressEntry {
                    id: id.to_string(),
                    sha256: sha256.to_string(),
                    path: path.to_string(),
                });
            }
            Some(Ok(out))
        }
        Err(err) => Some(Err(format!("startup marker is not valid JSON: {err}"))),
    }
}

fn write_json_atomic(path: &Path, value: &Value) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut bytes = serde_json::to_vec_pretty(value)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?;
    bytes.push(b'\n');
    let mut tmp = path.as_os_str().to_os_string();
    tmp.push(".tmp");
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    fs::write(&tmp, &bytes)?;
    match fs::rename(&tmp, path) {
        Ok(()) => Ok(()),
        Err(first) => {
            let _ = fs::remove_file(&tmp);
            fs::write(&tmp, &bytes)?;
            if path.exists() {
                fs::remove_file(path)?;
            }
            fs::rename(&tmp, path).map_err(|_| first)
        }
    }
}

pub fn write_status(paths: &LoaderPaths, status: &NativeStatus) -> io::Result<()> {
    let value = serde_json::to_value(status)
        .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?;
    write_json_atomic(&paths.native_status(), &value)
}

pub fn read_status(paths: &LoaderPaths) -> Option<NativeStatus> {
    let text = fs::read_to_string(paths.native_status()).ok()?;
    serde_json::from_str(&text).ok()
}

fn result(
    id: &str,
    phase: &str,
    reason: impl Into<String>,
    meta: Option<&NativeEntryMeta>,
    requested: bool,
) -> NativeEntryResult {
    NativeEntryResult {
        id: id.to_string(),
        phase: phase.to_string(),
        reason: reason.into(),
        path: meta.map(|m| m.path.clone()).unwrap_or_default(),
        sha256: meta.map(|m| m.sha256.clone()).unwrap_or_default(),
        architecture: meta.map(|m| m.architecture.clone()).unwrap_or_default(),
        role: meta.map(|m| m.role.clone()).unwrap_or_default(),
        owner: "PandemoniumLoader (sole Win64 version.dll proxy owner)".to_string(),
        restart_required: false,
        requested,
        settings: meta.map(|m| m.settings.clone()).unwrap_or_default(),
        game_build_sha256: meta.and_then(|m| m.game_build_sha256.clone()),
    }
}

/// Build the complete startup plan without touching any DLL.
pub fn plan(
    paths: &LoaderPaths,
    game_exe_sha256: Option<&str>,
    bypass_reason: Option<&str>,
) -> NativePlan {
    let (pid, started_at) = now_default();
    plan_at(paths, game_exe_sha256, bypass_reason, pid, started_at)
}

pub fn plan_at(
    paths: &LoaderPaths,
    game_exe_sha256: Option<&str>,
    bypass_reason: Option<&str>,
    pid: u32,
    started_at: u64,
) -> NativePlan {
    let (mod_enabled, native_enabled) = read_state(&paths.state());
    let prior = read_in_progress(&paths.native_in_progress());
    let interrupted_previous = prior.is_some();
    let prior_entries: Option<Result<Vec<InProgressEntry>, String>> = prior;
    let mods_dir = paths.mods_dir();
    let host_conflict = competing_host(paths);

    let mut entries: Vec<NativeEntryResult> = Vec::new();
    let mut candidates: Vec<(String, PathBuf, NativeEntryMeta)> = Vec::new();
    let mut dirs: Vec<_> = match fs::read_dir(&mods_dir) {
        Ok(read) => read.flatten().collect(),
        Err(_) => Vec::new(),
    };
    dirs.sort_by_key(|entry| entry.file_name().to_string_lossy().to_ascii_lowercase());
    let mut seen_ids: BTreeSet<String> = BTreeSet::new();
    for dir in dirs.into_iter().take(MAX_MOD_DIRS) {
        let Some(name) = dir.file_name().to_str().map(ToOwned::to_owned) else {
            continue;
        };
        if name.starts_with('_') || name.starts_with('.') {
            continue;
        }
        let Ok(file_type) = dir.file_type() else {
            continue;
        };
        if !file_type.is_dir() || file_type.is_symlink() {
            continue;
        }
        let lower_id = name.to_ascii_lowercase();
        if !seen_ids.insert(lower_id) {
            entries.push(result(
                &name,
                "blocked",
                "duplicate mod folder id (case-insensitive)",
                None,
                native_enabled.get(&name).copied().unwrap_or(false),
            ));
            continue;
        }
        let mod_dir = dir.path();
        let manifest_path = mod_dir.join("mod.json");
        let requested = native_enabled.get(&name).copied().unwrap_or(false);
        let mod_active = mod_enabled.get(&name).copied().unwrap_or(true);
        let text = match fs::read(&manifest_path) {
            Ok(bytes) if bytes.len() as u64 <= MAX_MOD_JSON => {
                String::from_utf8_lossy(&bytes).into_owned()
            }
            Ok(_) => {
                if requested {
                    entries.push(result(
                        &name,
                        "blocked",
                        "mod.json is larger than the metadata limit",
                        None,
                        requested,
                    ));
                }
                continue;
            }
            Err(_) => {
                if requested {
                    entries.push(result(
                        &name,
                        "blocked",
                        "mod.json is missing or unreadable",
                        None,
                        requested,
                    ));
                }
                continue;
            }
        };
        let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
        let value: Value = match serde_json::from_str(text) {
            Ok(value) => normalize_json_view(&value),
            Err(_) => {
                if requested {
                    entries.push(result(
                        &name,
                        "blocked",
                        "mod.json is not valid JSON",
                        None,
                        requested,
                    ));
                }
                continue;
            }
        };
        if let Err(err) = validate_loader_manifest(&value, &name) {
            let has_native = value.get("nativeEntry").is_some();
            if requested || has_native {
                let meta_opt = parse_native_entry(&value).and_then(|parsed| parsed.ok());
                entries.push(result(
                    &name,
                    "blocked",
                    format!("Invalid mod.json: {err}"),
                    meta_opt.as_ref(),
                    requested,
                ));
            }
            continue;
        }
        let Some(parsed) = parse_native_entry(&value) else {
            if requested {
                entries.push(result(
                    &name,
                    "blocked",
                    "native enablement is on but mod.json has no nativeEntry metadata; native files stay inert",
                    None,
                    requested,
                ));
            }
            continue;
        };
        let meta = match parsed {
            Ok(meta) => meta,
            Err(err) => {
                entries.push(result(&name, "blocked", err, None, requested));
                continue;
            }
        };
        if !requested {
            // Validate metadata even while disabled so the panel can show a
            // clear blocked reason before the user enables it.
            let mut pre = result(
                &name,
                "blocked",
                "",
                Some(&meta),
                false,
            );
            match validate_candidate(&mod_dir, &name, &meta, game_exe_sha256) {
                Ok((_, reason)) => {
                    if reason.is_empty() {
                        pre.phase = "disabled".into();
                        pre.reason =
                            "native entry disabled by default; enable Native plugin in the Mods panel (restart required)"
                                .into();
                    } else {
                        pre.reason = reason;
                    }
                }
                Err(err) => pre.reason = err,
            }
            entries.push(pre);
            continue;
        }
        if !mod_active {
            entries.push(result(
                &name,
                "disabled",
                "mod is disabled in state.json; native entry not requested",
                Some(&meta),
                false,
            ));
            continue;
        }
        match validate_candidate(&mod_dir, &name, &meta, game_exe_sha256) {
            Ok((absolute, _)) => {
                entries.push(result(&name, "queued", "waiting for startup", Some(&meta), true));
                candidates.push((name, absolute, meta));
            }
            Err(err) => entries.push(result(&name, "blocked", err, Some(&meta), true)),
        }
    }

    // Duplicate component identity: two requested valid entries sharing a DLL
    // basename (e.g. two standalone version.dll entries) or identical SHA-256
    // would make owner/module identity ambiguous.  Block all duplicates rather
    // than starting an extra runtime instance.
    let mut by_name: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    let mut by_sha: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (index, (_id, _, meta)) in candidates.iter().enumerate() {
        let base = meta
            .path
            .rsplit('/')
            .next()
            .unwrap_or(&meta.path)
            .to_ascii_lowercase();
        by_name.entry(base).or_default().push(index);
        by_sha.entry(meta.sha256.clone()).or_default().push(index);
    }
    let mut duplicate_indices = BTreeSet::new();
    let mut duplicate_reasons: BTreeMap<usize, String> = BTreeMap::new();
    for (base, list) in &by_name {
        if list.len() > 1 {
            let ids: Vec<String> = list
                .iter()
                .map(|&i| candidates[i].0.clone())
                .collect();
            for &i in list {
                duplicate_indices.insert(i);
                duplicate_reasons.insert(
                    i,
                    format!(
                        "duplicate native entry: shared DLL filename '{base}' among {}",
                        ids.join(", ")
                    ),
                );
            }
        }
    }
    for list in by_sha.values() {
        if list.len() > 1 {
            let ids: Vec<String> = list
                .iter()
                .map(|&i| candidates[i].0.clone())
                .collect();
            for &i in list {
                duplicate_indices.insert(i);
                duplicate_reasons.entry(i).or_insert_with(|| {
                    format!(
                        "duplicate native component identity (same SHA-256) among {}",
                        ids.join(", ")
                    )
                });
            }
        }
    }
    // Apply duplicate blocks before bypass / interrupted checks.
    let mut blocked_dupes = BTreeSet::new();
    for &index in &duplicate_indices {
        let (id, _, meta) = &candidates[index];
        let reason = duplicate_reasons
            .get(&index)
            .cloned()
            .unwrap_or_else(|| "duplicate native entry".into());
        if let Some(entry) = entries.iter_mut().find(|e| e.id == *id) {
            entry.phase = "blocked".into();
            entry.reason = reason;
            entry.requested = true;
            blocked_dupes.insert(id.clone());
        }
        let _ = meta;
    }
    let live_candidates: Vec<(String, PathBuf, NativeEntryMeta)> = candidates
        .into_iter()
        .filter(|(id, _, _)| !blocked_dupes.contains(id))
        .collect();

    // Keep durable interrupted markers only for entries that are still
    // present, user-enabled and have the same pinned identity.  Explicit
    // disable, mod removal or a changed nativeEntry identity clears the stale
    // entry so a later re-enable/reinstall starts clean.
    let mut retained_interrupted: Vec<InProgressEntry> = Vec::new();
    if let Some(Ok(prior_entries)) = prior_entries.as_ref() {
        for prior_entry in prior_entries {
            let still_active = entries.iter().any(|entry| {
                entry.id == prior_entry.id
                    && entry.requested
                    && entry.path == prior_entry.path
                    && entry.sha256.eq_ignore_ascii_case(&prior_entry.sha256)
            });
            if still_active {
                retained_interrupted.push(prior_entry.clone());
            }
        }
    }

    let mut loads = Vec::new();
    for (id, absolute, meta) in live_candidates {
        let entry = entries
            .iter_mut()
            .find(|e| e.id == id && e.requested && e.phase == "queued");
        let Some(entry) = entry else {
            continue;
        };
        if let Some(reason) = bypass_reason {
            entry.phase = "bypassed".into();
            entry.reason = format!("safe boot bypass: {reason}");
            continue;
        }
        if let Some(host) = host_conflict.as_deref() {
            entry.phase = "blocked".into();
            entry.reason = format!(
                "competing host present at {host}; keep native entries external until the competing startup owner is removed"
            );
            continue;
        }
        if let Some(prior_entries) = prior_entries.as_ref() {
            match prior_entries {
                Err(err) => {
                    entry.phase = "blocked".into();
                    entry.reason = format!(
                        "previous startup marker is not usable ({err}); inspect/remove {} or use safe boot and restart",
                        paths.native_in_progress().display()
                    );
                    continue;
                }
                Ok(prior_entries) => {
                    if prior_entries.iter().any(|p| {
                        p.id == id
                            && p.path == meta.path
                            && p.sha256.eq_ignore_ascii_case(&meta.sha256)
                    }) {
                        entry.phase = "blocked".into();
                        entry.reason = format!(
                            "previous startup was interrupted while loading this entry; remove {} or disable the native entry and restart",
                            paths.native_in_progress().display()
                        );
                        continue;
                    }
                }
            }
        }
        loads.push(NativeLoad {
            id: id.clone(),
            path: absolute,
            sha256: meta.sha256.clone(),
        });
    }

    entries.sort_by(|a, b| a.id.cmp(&b.id));
    let status = NativeStatus {
        schema: SCHEMA,
        pid,
        started_at,
        game_exe_sha256: game_exe_sha256.unwrap_or("").to_ascii_lowercase(),
        bypassed: bypass_reason.is_some(),
        bypass_reason: bypass_reason.map(ToOwned::to_owned),
        interrupted_previous,
        competing_host: host_conflict,
        entries,
    };
    NativePlan {
        status,
        loads,
        retained_interrupted,
        prior_marker_present: interrupted_previous,
        prior_marker_valid: matches!(&prior_entries, Some(Ok(_))),
    }
}

fn validate_candidate(
    mod_dir: &Path,
    _id: &str,
    meta: &NativeEntryMeta,
    game_exe_sha256: Option<&str>,
) -> Result<(PathBuf, String), String> {
    if meta.role == "proxy" {
        return Err(
            "unsupported proxy role: this DLL requires Win64/version.dll startup ownership; keep it external (Pandemonium stays sole proxy owner)"
                .into(),
        );
    }
    if meta.architecture != "x64" {
        return Err(format!(
            "unsupported declared architecture '{}'; only x64 is supported",
            meta.architecture
        ));
    }
    if let Some(expected) = meta.game_build_sha256.as_deref() {
        let Some(actual) = game_exe_sha256 else {
            return Err(format!(
                "unsupported game build identity: executable SHA-256 unavailable for pinned {expected}"
            ));
        };
        if !expected.eq_ignore_ascii_case(actual) {
            return Err(format!(
                "unsupported game build identity: executable SHA-256 {actual} does not match pinned {expected}"
            ));
        }
    }
    let absolute = validate_file_in_mod(mod_dir, &meta.path, "native entry")?;
    let bytes = fs::File::open(&absolute)
        .and_then(|mut file| {
            use std::io::Read;
            let mut buf = vec![0u8; MAX_PE_READ];
            let mut total = 0;
            loop {
                let n = file.read(&mut buf[total..])?;
                if n == 0 {
                    break;
                }
                total += n;
                if total == buf.len() {
                    break;
                }
            }
            buf.truncate(total);
            Ok(buf)
        })
        .map_err(|err| format!("cannot read native entry '{}': {err}", meta.path))?;
    check_pe_x64_dll(&bytes)?;
    let actual_sha = sha256_file(&absolute)
        .map_err(|err| format!("cannot hash native entry '{}': {err}", meta.path))?;
    if !actual_sha.eq_ignore_ascii_case(&meta.sha256) {
        return Err(format!(
            "identity changed: native entry SHA-256 is {actual_sha}, metadata pins {}",
            meta.sha256
        ));
    }
    for setting in &meta.settings {
        validate_file_in_mod(mod_dir, setting, "companion settings")?;
    }
    Ok((absolute, String::new()))
}

/// Apply a plan: write the durable in-progress marker for current loads while
/// retaining any still-active prior interrupted entries, call `loader` once
/// per queued entry, then clear only the completed current loads from the
/// marker (or remove it when no interrupted entries remain).  Failure of one
/// entry does not stop the others.
pub fn execute<F>(
    paths: &LoaderPaths,
    plan: &mut NativePlan,
    mut loader: F,
) -> io::Result<()>
where
    F: FnMut(&NativeLoad) -> Result<(), String>,
{
    let mut marker_error = None;
    if !plan.loads.is_empty() {
        let mut marker_entries = plan.retained_interrupted.clone();
        for load in &plan.loads {
            let path = plan
                .status
                .entries
                .iter()
                .find(|e| e.id == load.id && e.sha256 == load.sha256)
                .map(|e| e.path.clone())
                .unwrap_or_default();
            marker_entries.push(InProgressEntry {
                id: load.id.clone(),
                sha256: load.sha256.clone(),
                path,
            });
        }
        if let Err(err) = write_marker(
            paths,
            plan.status.pid,
            plan.status.started_at,
            &marker_entries,
        ) {
            for load in &plan.loads {
                if let Some(entry) = plan
                    .status
                    .entries
                    .iter_mut()
                    .find(|e| e.id == load.id && e.sha256 == load.sha256)
                {
                    if entry.phase == "queued" {
                        entry.phase = "failed".into();
                        entry.reason = format!("cannot write native startup marker: {err}");
                    }
                }
            }
            write_status(paths, &plan.status)?;
            return Err(err);
        }
        let logical = plan.loads.clone();
        for load in logical {
            let result = loader(&load);
            if let Some(entry) = plan
                .status
                .entries
                .iter_mut()
                .find(|e| e.id == load.id && e.sha256 == load.sha256)
            {
                match result {
                    Ok(()) => {
                        entry.phase = "loaded".into();
                        entry.reason = "mapped once by PandemoniumLoader for this process; standalone role, no live unload/reload".into();
                    }
                    Err(err) => {
                        entry.phase = "failed".into();
                        entry.reason = err;
                    }
                }
            }
        }
    } else if plan.status.bypassed {
        // Safe boot bypasses before activation: leave the durable marker
        // untouched (its interrupted entries stay blocked on a normal boot).
    } else if !plan.prior_marker_valid {
        // Malformed marker: no current loads were queued (or host/bypass
        // handled above); keep the raw marker so the user can inspect/remove it.
    } else if plan.prior_marker_present || !plan.loads.is_empty() {
        if plan.retained_interrupted.is_empty() {
            if let Err(err) = fs::remove_file(paths.native_in_progress()) {
                if err.kind() != io::ErrorKind::NotFound {
                    marker_error = Some(err);
                }
            }
        } else if let Err(err) = write_marker(
            paths,
            plan.status.pid,
            plan.status.started_at,
            &plan.retained_interrupted,
        ) {
            marker_error = Some(err);
        }
    }
    if !plan.loads.is_empty() && !plan.status.bypassed {
        // Remove completed current loads while preserving active interrupted
        // entries from earlier boots.
        if plan.retained_interrupted.is_empty() {
            if let Err(err) = fs::remove_file(paths.native_in_progress()) {
                if err.kind() != io::ErrorKind::NotFound {
                    marker_error = Some(err);
                }
            }
        } else if let Err(err) = write_marker(
            paths,
            plan.status.pid,
            plan.status.started_at,
            &plan.retained_interrupted,
        ) {
            marker_error = Some(err);
        }
    }
    write_status(paths, &plan.status)?;
    if let Some(err) = marker_error {
        return Err(err);
    }
    Ok(())
}

fn write_marker(
    paths: &LoaderPaths,
    pid: u32,
    started_at: u64,
    entries: &[InProgressEntry],
) -> io::Result<()> {
    let value = json!({
        "schema": SCHEMA,
        "pid": pid,
        "started_at": started_at,
        "entries": entries,
    });
    write_json_atomic(&paths.native_in_progress(), &value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempRoot(PathBuf);
    impl TempRoot {
        fn new(label: &str) -> Self {
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let root = std::env::temp_dir().join(format!(
                "pndm-native-{label}-{}-{stamp}",
                std::process::id()
            ));
            fs::create_dir_all(root.join("Mods")).unwrap();
            Self(root)
        }
        fn paths(&self) -> LoaderPaths {
            LoaderPaths::from_game_root(&self.0)
        }
        fn write(&self, rel: &str, bytes: &[u8]) {
            let path = self.0.join(rel);
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(path, bytes).unwrap();
        }
    }
    impl Drop for TempRoot {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn pe_stub(machine: u16, dll: bool) -> Vec<u8> {
        let mut bytes = vec![0u8; 256];
        bytes[0..2].copy_from_slice(b"MZ");
        let lfanew = 0x80u32;
        bytes[0x3c..0x40].copy_from_slice(&lfanew.to_le_bytes());
        bytes[0x80..0x84].copy_from_slice(b"PE\0\0");
        bytes[0x84..0x86].copy_from_slice(&machine.to_le_bytes());
        let chars: u16 = if dll { 0x2002 } else { 0x0002 };
        bytes[0x96..0x98].copy_from_slice(&chars.to_le_bytes());
        bytes
    }

    fn valid_pe() -> Vec<u8> {
        let mut pe = pe_stub(0x8664, true);
        pe.extend_from_slice(b"inert-fixture-payload");
        pe
    }

    fn sha(bytes: &[u8]) -> String {
        let mut h = Sha256::new();
        h.update(bytes);
        h.finalize().iter().map(|b| format!("{b:02x}")).collect()
    }

    fn meta_json(path: &str, sha: &str, extra: &str) -> String {
        format!(
            r#"{{"format":1,"id":"ID","name":"ID","version":"1","nativeEntry":{{"path":"{path}","sha256":"{sha}","architecture":"x64","role":"standalone"{extra}}}}}"#
        )
    }

    fn add_mod_named(
        root: &TempRoot,
        id: &str,
        path: &str,
        dll_bytes: &[u8],
        extra: &str,
        files: &[(&str, &[u8])],
    ) -> String {
        let sha = sha(dll_bytes);
        let json = meta_json(path, &sha, extra).replace("\"id\":\"ID\"", &format!("\"id\":\"{id}\""));
        root.write(&format!("Mods/{id}/mod.json"), json.as_bytes());
        root.write(&format!("Mods/{id}/{path}"), dll_bytes);
        for (rel, bytes) in files {
            root.write(&format!("Mods/{id}/{rel}"), bytes);
        }
        sha
    }

    fn add_mod(root: &TempRoot, id: &str, dll_bytes: &[u8], extra: &str, files: &[(&str, &[u8])]) -> String {
        add_mod_named(root, id, "version.dll", dll_bytes, extra, files)
    }

    fn enable(root: &TempRoot, ids: &[&str]) {
        let map: BTreeMap<&str, bool> = ids.iter().map(|id| (*id, true)).collect();
        let json = json!({"nativeEnabled": map}).to_string();
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/config/state.json", json.as_bytes());
    }

    #[test]
    fn default_off_and_single_enabled_entry_loads_once_with_settings() {
        let root = TempRoot::new("activation");
        let pe = valid_pe();
        add_mod(&root, "Fov", &pe, r#","settings":["Fov.ini"]"#, &[("Fov.ini", b"effect=1")]);
        // Another DLL is present but has no explicit metadata and stays inert.
        root.write("Mods/Inert/version.dll", &pe);
        root.write("Mods/Inert/mod.json", br#"{"format":1,"id":"Inert","name":"Inert","version":"1"}"#);
        let paths = root.paths();
        let default_plan = plan_at(&paths, Some("aa"), None, 1, 1);
        assert_eq!(default_plan.status.entries.len(), 1);
        assert_eq!(default_plan.status.entries[0].phase, "disabled");
        assert!(default_plan.loads.is_empty());
        enable(&root, &["Fov"]);
        let mut plan = plan_at(&paths, Some("aa"), None, 2, 2);
        assert_eq!(plan.status.entries.len(), 1);
        assert_eq!(plan.status.entries[0].phase, "queued");
        assert_eq!(plan.loads.len(), 1);
        let mut calls = 0;
        execute(&paths, &mut plan, |load| {
            calls += 1;
            assert_eq!(load.id, "Fov");
            assert!(load.path.ends_with("version.dll"));
            Ok(())
        })
        .unwrap();
        assert_eq!(calls, 1);
        let saved = read_status(&paths).unwrap();
        assert_eq!(saved.entries[0].phase, "loaded");
        assert!(!paths.native_in_progress().exists());
        // A second plan in a fresh process uses the persisted state again; one
        // call per process remains the caller's contract.
        let again = plan_at(&paths, Some("aa"), None, 3, 3);
        assert_eq!(again.loads.len(), 1);
    }

    #[test]
    fn path_containment_architecture_identity_and_missing_component_block() {
        let root = TempRoot::new("validate");
        let pe = valid_pe();
        // Escape attempt in metadata.
        root.write(
            "Mods/Escape/mod.json",
            br#"{"format":1,"id":"Escape","name":"Escape","version":"1","nativeEntry":{"path":"../Outside.dll","sha256":"0000000000000000000000000000000000000000000000000000000000000000","architecture":"x64","role":"standalone"}}"#,
        );
        add_mod(&root, "Changed", &pe, "", &[]);
        // Rewrite with a valid x64 DLL whose bytes no longer match the pin.
        let mut changed = pe_stub(0x8664, true);
        changed.extend_from_slice(b"different-payload");
        root.write("Mods/Changed/version.dll", &changed);
        // Wrong architecture (x86 PE).
        let x86 = pe_stub(0x014c, true);
        let x86_sha = sha(&x86);
        root.write(
            "Mods/X86/mod.json",
            format!(r#"{{"format":1,"id":"X86","name":"X86","version":"1","nativeEntry":{{"path":"version.dll","sha256":"{x86_sha}","architecture":"x64","role":"standalone"}}}}"#).as_bytes(),
        );
        root.write("Mods/X86/version.dll", &x86);
        // Missing declared companion settings.
        add_mod(&root, "NoIni", &pe, r#","settings":["missing.ini"]"#, &[]);
        // Symlink escape (Unix only).
        #[cfg(unix)]
        {
            let outside = root.0.join("Outside.dll");
            fs::write(&outside, &pe).unwrap();
            root.write(
                "Mods/Linked/mod.json",
                format!(r#"{{"format":1,"id":"Linked","name":"Linked","version":"1","nativeEntry":{{"path":"version.dll","sha256":"{}","architecture":"x64","role":"standalone"}}}}"#, sha(&pe)).as_bytes(),
            );
            std::os::unix::fs::symlink(&outside, root.0.join("Mods/Linked/version.dll")).unwrap();
        }
        let ids: Vec<&str> = if cfg!(unix) {
            vec!["Escape", "Changed", "X86", "NoIni", "Linked"]
        } else {
            vec!["Escape", "Changed", "X86", "NoIni"]
        };
        enable(&root, &ids);
        let paths = root.paths();
        let plan = plan_at(&paths, None, None, 1, 1);
        assert!(plan.loads.is_empty());
        let get = |id: &str| plan.status.entries.iter().find(|e| e.id == id).unwrap();
        assert_eq!(get("Escape").phase, "blocked");
        assert!(get("Escape").reason.contains("inside the mod folder"));
        assert_eq!(get("Changed").phase, "blocked");
        assert!(get("Changed").reason.contains("identity changed"));
        assert_eq!(get("X86").phase, "blocked");
        assert!(get("X86").reason.contains("x64"));
        assert_eq!(get("NoIni").phase, "blocked");
        assert!(get("NoIni").reason.contains("missing companion settings"));
        if cfg!(unix) {
            assert_eq!(get("Linked").phase, "blocked");
            assert!(get("Linked").reason.contains("symlink"));
        }
    }

    #[test]
    fn unsupported_proxy_build_pin_and_invalid_metadata_stay_inactive() {
        let root = TempRoot::new("proxy");
        let pe = valid_pe();
        let sha = sha(&pe);
        let json = format!(
            r#"{{"format":1,"id":"Proxy","name":"Proxy","version":"1","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"proxy"}}}}"#
        );
        root.write("Mods/Proxy/mod.json", json.as_bytes());
        root.write("Mods/Proxy/version.dll", &pe);
        root.write(
            "Mods/Pinned/mod.json",
            format!(r#"{{"format":1,"id":"Pinned","name":"Pinned","version":"1","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","gameBuildSha256":"{}"}}}}"#, "bb".repeat(32)).as_bytes(),
        );
        root.write("Mods/Pinned/version.dll", &pe);
        root.write(
            "Mods/BadMeta/mod.json",
            br#"{"format":1,"id":"BadMeta","name":"BadMeta","version":"1","nativeEntry":{"path":"version.dll","sha256":"zz","architecture":"x64","role":"standalone"}}"#,
        );
        enable(&root, &["Proxy", "Pinned", "BadMeta"]);
        let plan = plan_at(&root.paths(), Some(&"aa".repeat(32)), None, 1, 1);
        assert!(plan.loads.is_empty());
        let get = |id: &str| plan.status.entries.iter().find(|e| e.id == id).unwrap();
        assert_eq!(get("Proxy").phase, "blocked");
        assert!(get("Proxy").reason.contains("unsupported proxy role"));
        assert_eq!(get("Pinned").phase, "blocked");
        assert!(get("Pinned").reason.contains("unsupported game build"));
        assert_eq!(get("BadMeta").phase, "blocked");
        assert!(get("BadMeta").reason.contains("64 hex"));
    }

    #[test]
    fn duplicates_block_all_but_healthy_peer_still_loads() {
        let root = TempRoot::new("dupes");
        let pe = valid_pe();
        let other = {
            let mut p = pe_stub(0x8664, true);
            p.extend_from_slice(b"other-payload");
            p
        };
        add_mod(&root, "DupA", &pe, "", &[]);
        add_mod(&root, "DupB", &pe, "", &[]);
        add_mod_named(&root, "Healthy", "plugin.dll", &other, "", &[]);
        enable(&root, &["DupA", "DupB", "Healthy"]);
        let paths = root.paths();
        let mut plan = plan_at(&paths, None, None, 1, 1);
        let get = |id: &str| plan.status.entries.iter().find(|e| e.id == id).unwrap();
        assert_eq!(get("DupA").phase, "blocked");
        assert!(get("DupA").reason.contains("duplicate"));
        assert_eq!(get("DupB").phase, "blocked");
        assert_eq!(get("Healthy").phase, "queued");
        assert_eq!(plan.loads.len(), 1);
        assert_eq!(plan.loads[0].id, "Healthy");
        execute(&paths, &mut plan, |_| Ok(())).unwrap();
        let saved = read_status(&paths).unwrap();
        let dup = saved.entries.iter().find(|e| e.id == "DupA").unwrap();
        assert_eq!(dup.phase, "blocked");
        assert_eq!(saved.entries.iter().find(|e| e.id == "Healthy").unwrap().phase, "loaded");
    }

    #[test]
    fn duplicate_basename_three_entries_and_shared_sha_conflicts() {
        let root = TempRoot::new("dupes3");
        let pe = valid_pe();
        for id in ["One", "Two", "Three"] {
            add_mod(&root, id, &pe, "", &[]);
        }
        enable(&root, &["One", "Two", "Three"]);
        let plan = plan_at(&root.paths(), None, None, 1, 1);
        assert!(plan.loads.is_empty());
        for entry in &plan.status.entries {
            assert_eq!(entry.phase, "blocked");
            assert!(entry.reason.contains("duplicate"));
        }
    }

    #[test]
    fn safe_boot_bypasses_before_any_load_and_preserves_marker() {
        let root = TempRoot::new("bypass");
        let pe = valid_pe();
        add_mod(&root, "Fov", &pe, "", &[]);
        enable(&root, &["Fov"]);
        let paths = root.paths();
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", br#"{"schema":1,"pid":1,"started_at":1,"entries":[]}"#);
        let mut plan = plan_at(&paths, None, Some("no-lua safe boot switch"), 2, 2);
        assert!(plan.loads.is_empty());
        assert_eq!(plan.status.entries[0].phase, "bypassed");
        assert!(plan.status.entries[0].reason.contains("safe boot"));
        let mut calls = 0;
        execute(&paths, &mut plan, |_| {
            calls += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(calls, 0);
        assert!(paths.native_in_progress().exists());
        let saved = read_status(&paths).unwrap();
        assert!(saved.bypassed);
        assert_eq!(saved.entries[0].phase, "bypassed");
    }

    #[test]
    fn interrupted_startup_blocks_matching_entry_until_marker_removed() {
        let root = TempRoot::new("interrupted");
        let pe = valid_pe();
        let sha = add_mod(&root, "Fov", &pe, "", &[]);
        enable(&root, &["Fov"]);
        let paths = root.paths();
        let marker = json!({"schema":1,"pid":9,"started_at":1,"entries":[{"id":"Fov","sha256":sha,"path":"version.dll"}]});
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", marker.to_string().as_bytes());
        let plan = plan_at(&paths, None, None, 2, 2);
        assert!(plan.status.interrupted_previous);
        assert!(plan.loads.is_empty());
        let entry = &plan.status.entries[0];
        assert_eq!(entry.phase, "blocked");
        assert!(entry.reason.contains("interrupted"));
        fs::remove_file(paths.native_in_progress()).unwrap();
        let recovered = plan_at(&paths, None, None, 3, 3);
        assert_eq!(recovered.loads.len(), 1);
        // A malformed marker blocks all requested entries safely.
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", b"{broken");
        let unsafe_plan = plan_at(&paths, None, None, 4, 4);
        assert!(unsafe_plan.loads.is_empty());
        assert!(unsafe_plan.status.entries[0].reason.contains("marker"));
    }

    #[test]
    fn loader_failure_is_isolated_and_status_records_both_entries() {
        let root = TempRoot::new("failure");
        let pe1 = valid_pe();
        let pe2 = {
            let mut p = pe_stub(0x8664, true);
            p.extend_from_slice(b"second-plugin");
            p
        };
        add_mod(&root, "Fail", &pe1, "", &[]);
        add_mod_named(&root, "Ok", "ok.dll", &pe2, "", &[]);
        enable(&root, &["Fail", "Ok"]);
        let paths = root.paths();
        let mut plan = plan_at(&paths, None, None, 1, 1);
        execute(&paths, &mut plan, |load| {
            if load.id == "Fail" {
                Err("LoadLibrary failed (win32 error 193)".into())
            } else {
                Ok(())
            }
        })
        .unwrap();
        let saved = read_status(&paths).unwrap();
        let get = |id: &str| saved.entries.iter().find(|e| e.id == id).unwrap();
        assert_eq!(get("Fail").phase, "failed");
        assert!(get("Fail").reason.contains("193"));
        assert_eq!(get("Ok").phase, "loaded");
        assert!(!paths.native_in_progress().exists());
    }

    #[test]
    fn competing_host_blocks_requested_entries_without_mapping() {
        let root = TempRoot::new("host");
        let pe = valid_pe();
        add_mod(&root, "Fov", &pe, "", &[]);
        enable(&root, &["Fov"]);
        root.write(
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/dwmapi.dll",
            b"foreign host fixture",
        );
        let paths = root.paths();
        let mut plan = plan_at(&paths, None, None, 1, 1);
        assert_eq!(plan.status.competing_host.as_deref(), Some("Win64/dwmapi.dll"));
        assert!(plan.loads.is_empty());
        let entry = &plan.status.entries[0];
        assert_eq!(entry.phase, "blocked");
        assert!(entry.reason.contains("competing host"));
        execute(&paths, &mut plan, |_| panic!("must not map under competing host")).unwrap();
        let saved = read_status(&paths).unwrap();
        assert_eq!(saved.entries[0].phase, "blocked");
        assert!(!paths.native_in_progress().exists());
    }

    #[test]
    fn zero_entries_writes_empty_status_and_disabled_mod_skips() {
        let root = TempRoot::new("zero");
        let paths = root.paths();
        let mut plan = plan_at(&paths, None, None, 1, 1);
        assert_eq!(plan.status.entries.len(), 0);
        execute(&paths, &mut plan, |_| Ok(())).unwrap();
        assert!(paths.native_status().is_file());
        let pe = valid_pe();
        add_mod(&root, "Fov", &pe, "", &[]);
        enable(&root, &["Fov"]);
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/config/state.json", br#"{"enabled":{"Fov":false},"nativeEnabled":{"Fov":true}}"#);
        let plan = plan_at(&paths, None, None, 2, 2);
        assert!(plan.loads.is_empty());
        assert_eq!(plan.status.entries[0].phase, "disabled");
    }
    #[test]
    fn interrupted_marker_survives_other_entry_loading() {
        let root = TempRoot::new("interrupted-peer");
        let pe = valid_pe();
        let fov_sha = add_mod(&root, "Fov", &pe, "", &[]);
        let mut peer_pe = pe_stub(0x8664, true);
        peer_pe.extend_from_slice(b"healthy-peer-payload");
        add_mod_named(&root, "Healthy", "plugin.dll", &peer_pe, "", &[]);
        enable(&root, &["Fov", "Healthy"]);
        let paths = root.paths();
        let marker = json!({"schema":1,"pid":9,"started_at":1,"entries":[{"id":"Fov","sha256":fov_sha,"path":"version.dll"}]});
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", marker.to_string().as_bytes());
        let mut first = plan_at(&paths, None, None, 2, 2);
        fn find_entry<'a>(plan: &'a NativePlan, id: &str) -> &'a NativeEntryResult {
            plan.status.entries.iter().find(|e| e.id == id).unwrap()
        }
        assert_eq!(find_entry(&first, "Fov").phase, "blocked");
        assert!(find_entry(&first, "Fov").reason.contains("interrupted"));
        assert_eq!(find_entry(&first, "Healthy").phase, "queued");
        assert_eq!(first.loads.len(), 1);
        assert_eq!(first.loads[0].id, "Healthy");
        execute(&paths, &mut first, |load| {
            assert_eq!(load.id, "Healthy");
            Ok(())
        })
        .unwrap();
        // The healthy peer must not erase the crashed entry's durable marker.
        let retained = read_in_progress(&paths.native_in_progress())
            .expect("marker must survive healthy peer load")
            .expect("marker must stay valid");
        assert_eq!(retained.len(), 1);
        assert_eq!(retained[0].id, "Fov");
        assert_eq!(retained[0].sha256, fov_sha);
        assert_eq!(retained[0].path, "version.dll");
        // The next boot still blocks Fov even though Healthy loaded meanwhile.
        let mut second = plan_at(&paths, None, None, 3, 3);
        assert_eq!(find_entry(&second, "Fov").phase, "blocked");
        assert!(find_entry(&second, "Fov").reason.contains("interrupted"));
        assert_eq!(find_entry(&second, "Healthy").phase, "queued");
        assert_eq!(second.loads.len(), 1);
        execute(&paths, &mut second, |_| Ok(())).unwrap();
        assert!(paths.native_in_progress().exists());
        // Explicit marker removal still recovers Fov.
        fs::remove_file(paths.native_in_progress()).unwrap();
        let recovered = plan_at(&paths, None, None, 4, 4);
        assert_eq!(recovered.loads.iter().map(|l| l.id.as_str()).collect::<Vec<_>>(), vec!["Fov", "Healthy"]);
    }

    #[test]
    fn disabled_or_removed_interrupted_entry_clears_marker_and_re_enable_loads() {
        let root = TempRoot::new("interrupted-recovery");
        let pe = valid_pe();
        let fov_sha = add_mod(&root, "Fov", &pe, "", &[]);
        enable(&root, &["Fov"]);
        let paths = root.paths();
        let marker = json!({"schema":1,"pid":9,"started_at":1,"entries":[{"id":"Fov","sha256":fov_sha,"path":"version.dll"}]});
        // Explicit disable clears the stale durable marker.
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", marker.to_string().as_bytes());
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/config/state.json", br#"{"nativeEnabled":{"Fov":false}}"#);
        let mut disabled = plan_at(&paths, None, None, 2, 2);
        assert_eq!(disabled.status.entries[0].phase, "disabled");
        assert!(disabled.loads.is_empty());
        execute(&paths, &mut disabled, |_| Ok(())).unwrap();
        assert!(!paths.native_in_progress().exists(), "disable must clear stale marker");
        // Re-enabling the same pinned identity loads instead of being blocked.
        enable(&root, &["Fov"]);
        let mut reenabled = plan_at(&paths, None, None, 3, 3);
        assert_eq!(reenabled.loads.len(), 1);
        assert_eq!(reenabled.status.entries[0].phase, "queued");
        execute(&paths, &mut reenabled, |_| Ok(())).unwrap();
        // Removing the mod folder clears the stale marker too.
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", marker.to_string().as_bytes());
        fs::remove_dir_all(root.0.join("Mods/Fov")).unwrap();
        let mut removed = plan_at(&paths, None, None, 4, 4);
        assert!(removed.status.entries.is_empty());
        execute(&paths, &mut removed, |_| Ok(())).unwrap();
        assert!(!paths.native_in_progress().exists(), "removal must clear stale marker");
        // Reinstall same identity loads cleanly.
        add_mod(&root, "Fov", &pe, "", &[]);
        let reinstalled = plan_at(&paths, None, None, 5, 5);
        assert_eq!(reinstalled.loads.len(), 1);
        assert_eq!(reinstalled.status.entries[0].phase, "queued");
        // Partial marker: keep the still-interrupted Peer, drop disabled Fov.
        let peer_pe = {
            let mut p = pe_stub(0x8664, true);
            p.extend_from_slice(b"peer-partial");
            p
        };
        let peer_sha = add_mod_named(&root, "Peer", "peer.dll", &peer_pe, "", &[]);
        enable(&root, &["Fov", "Peer"]);
        let two = json!({"schema":1,"pid":9,"started_at":1,"entries":[
            {"id":"Fov","sha256":fov_sha,"path":"version.dll"},
            {"id":"Peer","sha256":peer_sha,"path":"peer.dll"}
        ]});
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", two.to_string().as_bytes());
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/config/state.json", br#"{"nativeEnabled":{"Fov":false,"Peer":true}}"#);
        let mut partial = plan_at(&paths, None, None, 6, 6);
        let peer = partial.status.entries.iter().find(|e| e.id == "Peer").unwrap();
        assert_eq!(peer.phase, "blocked");
        assert!(peer.reason.contains("interrupted"));
        assert!(partial.loads.is_empty());
        execute(&paths, &mut partial, |_| Ok(())).unwrap();
        let retained = read_in_progress(&paths.native_in_progress()).unwrap().unwrap();
        assert_eq!(retained.len(), 1);
        assert_eq!(retained[0].id, "Peer");
        // Changed metadata identity is stale: new pinned component loads.
        fs::remove_file(paths.native_in_progress()).unwrap();
        let changed_pe = {
            let mut p = pe_stub(0x8664, true);
            p.extend_from_slice(b"changed-new-pin");
            p
        };
        let new_sha = sha(&changed_pe);
        root.write("Mods/Fov/version.dll", &changed_pe);
        let changed_json = meta_json("version.dll", &new_sha, "").replace("\"id\":\"ID\"", "\"id\":\"Fov\"");
        root.write("Mods/Fov/mod.json", changed_json.as_bytes());
        let old_marker = json!({"schema":1,"pid":9,"started_at":1,"entries":[{"id":"Fov","sha256":fov_sha,"path":"version.dll"}]});
        root.write("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/native/in-progress.json", old_marker.to_string().as_bytes());
        enable(&root, &["Fov"]);
        let mut changed_plan = plan_at(&paths, None, None, 7, 7);
        assert_eq!(changed_plan.loads.len(), 1);
        assert_eq!(changed_plan.loads[0].id, "Fov");
        execute(&paths, &mut changed_plan, |_| Ok(())).unwrap();
        assert!(!paths.native_in_progress().exists());
    }

    #[test]
    fn invalid_or_mismatched_manifest_blocks_native_execution() {
        let root = TempRoot::new("invalid-manifest");
        let pe = valid_pe();
        let sha = sha(&pe);
        let entry = format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone"}}"#);
        let cases = [
            ("BadId", format!(r#"{{"format":1,"id":"Other","name":"BadId","version":"1"{entry}}}"#), "must equal the folder name"),
            ("NoName", format!(r#"{{"format":1,"id":"NoName","version":"1"{entry}}}"#), "name"),
            ("NoVersion", format!(r#"{{"format":1,"id":"NoVersion","name":"NoVersion"{entry}}}"#), "version"),
            ("BadFormat", format!(r#"{{"format":2,"id":"BadFormat","name":"BadFormat","version":"1"{entry}}}"#), "format"),
            ("BadApi", format!(r#"{{"format":1,"id":"BadApi","name":"BadApi","version":"1","api":"bad"{entry}}}"#), "api"),
            ("BadSettings", format!(r#"{{"format":1,"id":"BadSettings","name":"BadSettings","version":"1","settings":[{{"key":"x","type":"choice","choices":[]}}]{entry}}}"#), "settings"),
            ("SelfDep", format!(r#"{{"format":1,"id":"SelfDep","name":"SelfDep","version":"1","dependencies":["SelfDep"]{entry}}}"#), "depend on itself"),
        ];
        let mut ids = Vec::new();
        for (id, manifest, _) in &cases {
            root.write(&format!("Mods/{id}/mod.json"), manifest.as_bytes());
            root.write(&format!("Mods/{id}/version.dll"), &pe);
            ids.push(*id);
        }
        let valid_json = format!(r#"{{"format":1,"id":"Valid","name":"Valid","version":"1"{entry}}}"#);
        root.write("Mods/Valid/mod.json", valid_json.as_bytes());
        root.write("Mods/Valid/version.dll", &pe);
        ids.push("Valid");
        enable(&root, &ids);
        let paths = root.paths();
        let mut plan = plan_at(&paths, None, None, 1, 1);
        let get = |id: &str| plan.status.entries.iter().find(|e| e.id == id).unwrap();
        for (id, _, needle) in &cases {
            let e = get(id);
            assert_eq!(e.phase, "blocked", "{id} should be blocked: {e:?}");
            assert!(e.reason.to_lowercase().contains(&needle.to_lowercase()),
                "{id} reason {:?} missing {needle:?}", e.reason);
        }
        assert_eq!(get("Valid").phase, "queued");
        assert_eq!(plan.loads.len(), 1);
        assert_eq!(plan.loads[0].id, "Valid");
        let mut loaded = Vec::new();
        execute(&paths, &mut plan, |load| {
            loaded.push(load.id.clone());
            Ok(())
        })
        .unwrap();
        assert_eq!(loaded, vec!["Valid"]);
        let saved = read_status(&paths).unwrap();
        assert_eq!(saved.entries.iter().find(|e| e.id == "Valid").unwrap().phase, "loaded");
        for (id, _, _) in &cases {
            assert_eq!(saved.entries.iter().find(|e| e.id == *id).unwrap().phase, "blocked");
        }
    }

    #[test]
    fn build_pin_requires_executable_identity() {
        let root = TempRoot::new("build-pin");
        let pe = valid_pe();
        let sha = sha(&pe);
        let pin = "ab".repeat(32);
        let json = format!(r#"{{"format":1,"id":"Pinned","name":"Pinned","version":"1","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","gameBuildSha256":"{pin}"}}}}"#);
        root.write("Mods/Pinned/mod.json", json.as_bytes());
        root.write("Mods/Pinned/version.dll", &pe);
        enable(&root, &["Pinned"]);
        let paths = root.paths();
        let missing = plan_at(&paths, None, None, 1, 1);
        assert_eq!(missing.status.entries[0].phase, "blocked");
        assert!(missing.status.entries[0].reason.contains("unsupported game build"));
        let mismatch = plan_at(&paths, Some(&"cd".repeat(32)), None, 2, 2);
        assert_eq!(mismatch.status.entries[0].phase, "blocked");
        assert!(mismatch.status.entries[0].reason.contains("unsupported game build"));
        let matched = plan_at(&paths, Some(&pin), None, 3, 3);
        assert_eq!(matched.status.entries[0].phase, "queued");
        assert_eq!(matched.loads.len(), 1);
        assert_eq!(
            matched.status.entries[0].game_build_sha256.as_deref(),
            Some(pin.as_str())
        );
    }

    #[test]
    fn valid_rich_loader_manifest_still_loads_native_entry() {
        let root = TempRoot::new("rich-manifest");
        let pe = valid_pe();
        let sha = sha(&pe);
        let json = format!(
            r#"{{"format":1,"id":"Rich","name":"Rich","version":"1.2.3","author":"Ada","description":"d","homepage":"https://example.com/rich","issues":"https://example.com/rich/issues","license":"MIT","authors":["Ada"],"touchesSave":true,"permissions":["network","files.read"],"update":{{"github":"owner/repo","asset":"Rich-*.zip"}},"api":"^1.4.0","apiVersion":"^1.4.0","game":"1.0.2","lua":"main.lua","icon":"icon.png","paks":true,"loadStage":"early","saveNamespace":"rich_ns-1.0","luaCompat":"extlua-4.0-subset-v1","dependencies":["Base"],"loadAfter":["Other"],"settings":[{{"key":"b","type":"bool","default":true}},{{"key":"n","type":"number","min":1,"max":5,"step":1,"default":3}},{{"key":"c","type":"choice","choices":["a","b"],"default":"b"}},{{"key":"k","type":"key","default":"F6"}},{{"key":"s","type":"string","maxLength":4,"default":"ok"}}],"nativeEntry":{{"path":"bin\\Version.Dll","sha256":"{sha}","architecture":"x64","role":"standalone","settings":["bin\\Rich.ini"]}}}}"#
        );
        root.write("Mods/Rich/mod.json", json.as_bytes());
        root.write("Mods/Rich/bin/Version.Dll", &pe);
        root.write("Mods/Rich/bin/Rich.ini", b"[Pandemonium]
effect=rich
");
        enable(&root, &["Rich"]);
        let plan = plan_at(&root.paths(), None, None, 1, 1);
        assert_eq!(plan.status.entries[0].phase, "queued", "{:?}", plan.status.entries[0]);
        assert_eq!(plan.status.entries[0].path, "bin/Version.Dll");
        assert_eq!(plan.loads.len(), 1);
    }

}
