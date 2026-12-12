//! Crash records, safe start and the "current mod" breadcrumb.
//!
//! Everything here is pure (no Windows calls) so it is unit tested on any
//! host.  The loader wires it to the exception handler and to boot.
//!
//! * [`enter_context`] stores the id of the mod (or `loader:<feature>`) that is
//!   running Lua right now in a fixed static buffer.  Reading it needs no
//!   allocation, so the exception handler may use it.
//! * [`format_record`] writes `crash/last.json` into any `fmt::Write`, with no
//!   allocation of its own.
//! * [`CrashRecord::parse`], [`acknowledge`], [`next_streak`] and the state
//!   file editors implement the boot-time decisions.

use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicUsize, Ordering};

use serde_json::{json, Map, Value};

// ---------------------------------------------------------------------------
// Current context ("which mod is running")
// ---------------------------------------------------------------------------

/// Longest stored context id in bytes (longer ids are cut at a char boundary).
pub const CONTEXT_MAX: usize = 64;
/// Prefix of context ids that name a built-in feature, e.g. `loader:title_menu`.
pub const FEATURE_PREFIX: &str = "loader:";

static CONTEXT: [AtomicU8; CONTEXT_MAX] = [const { AtomicU8::new(0) }; CONTEXT_MAX];
static CONTEXT_LEN: AtomicUsize = AtomicUsize::new(0);

fn store_context(bytes: &[u8]) {
    let mut count = bytes.len().min(CONTEXT_MAX);
    // Never store half a UTF-8 character.
    while count > 0 && count < bytes.len() && (bytes[count] & 0xC0) == 0x80 {
        count -= 1;
    }
    CONTEXT_LEN.store(0, Ordering::Release);
    for (slot, byte) in CONTEXT.iter().zip(&bytes[..count]) {
        slot.store(*byte, Ordering::Relaxed);
    }
    CONTEXT_LEN.store(count, Ordering::Release);
}

/// Copy of the current context id (fixed buffer, no allocation).
#[derive(Clone, Copy)]
pub struct ContextBuf {
    bytes: [u8; CONTEXT_MAX],
    len: usize,
}

impl ContextBuf {
    pub fn as_str(&self) -> &str {
        core::str::from_utf8(&self.bytes[..self.len]).unwrap_or("")
    }
}

/// Snapshot the current context.  Safe to call from an exception handler.
pub fn context() -> ContextBuf {
    let len = CONTEXT_LEN.load(Ordering::Acquire).min(CONTEXT_MAX);
    let mut bytes = [0u8; CONTEXT_MAX];
    for (index, slot) in CONTEXT.iter().take(len).enumerate() {
        bytes[index] = slot.load(Ordering::Relaxed);
    }
    ContextBuf { bytes, len }
}

/// Restores the previous context when dropped (callbacks nest).
pub struct ContextGuard {
    previous: ContextBuf,
}

/// Mark `id` as the running mod/feature until the guard is dropped.  An empty
/// id means "no mod" (the loader itself).
pub fn enter_context(id: &str) -> ContextGuard {
    let previous = context();
    store_context(id.as_bytes());
    ContextGuard { previous }
}

impl Drop for ContextGuard {
    fn drop(&mut self) {
        store_context(&self.previous.bytes[..self.previous.len]);
    }
}

/// Replace the current context and return the previous id (for Lua, which
/// restores it itself).
pub fn set_context(id: &str) -> String {
    let previous = context();
    store_context(id.as_bytes());
    previous.as_str().to_string()
}

/// Which mod a Lua function belongs to, from its `short_src:line` source.
///
/// `.../Mods/<id>/Scripts/main.lua:12` -> `<id>`;
/// `.../Scripts/ui/title_menu.lua:3` -> `loader:title_menu`.
pub fn context_from_source(source: &str) -> Option<String> {
    let normalized = source.replace('\\', "/");
    let parts: Vec<&str> = normalized.split('/').collect();
    for (index, part) in parts.iter().enumerate() {
        if part.eq_ignore_ascii_case("Mods") {
            if let Some(id) = parts.get(index + 1) {
                // Need something after the id so `Mods/x.lua` is not a mod.
                if !id.is_empty() && index + 2 < parts.len() {
                    return Some((*id).to_string());
                }
            }
        }
    }
    if let Some(index) = parts.iter().position(|part| *part == "ui") {
        if index > 0 && parts[index - 1] == "Scripts" {
            if let Some(file) = parts.get(index + 1) {
                let name = file.split(':').next().unwrap_or(file);
                let name = name.strip_suffix(".lua").unwrap_or(name);
                if name == "title_menu" {
                    return Some(format!("{FEATURE_PREFIX}{name}"));
                }
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Session mode
// ---------------------------------------------------------------------------

static SESSION_NO_MODS: AtomicBool = AtomicBool::new(false);

/// "Start without any mods this session" (safe-start Cancel).
pub fn set_session_no_mods(value: bool) {
    SESSION_NO_MODS.store(value, Ordering::Release);
}

pub fn session_no_mods() -> bool {
    SESSION_NO_MODS.load(Ordering::Acquire)
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

/// Write `text` as the inside of a JSON string.
pub fn escape_json_into<W: fmt::Write>(out: &mut W, text: &str) -> fmt::Result {
    for ch in text.chars() {
        match ch {
            '"' => out.write_str("\\\"")?,
            '\\' => out.write_str("\\\\")?,
            '\n' => out.write_str("\\n")?,
            '\r' => out.write_str("\\r")?,
            '\t' => out.write_str("\\t")?,
            c if (c as u32) < 0x20 => write!(out, "\\u{:04x}", c as u32)?,
            c => out.write_char(c)?,
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Crash record
// ---------------------------------------------------------------------------

/// Borrowed record fields, formatted without allocating.
pub struct RecordRef<'a> {
    pub time: u64,
    pub code: u32,
    pub step: &'a str,
    pub detail: &'a str,
    pub mod_id: &'a str,
    pub log: &'a str,
    pub acknowledged: bool,
}

/// Write the record as one JSON object (no allocation of its own).
pub fn format_record<W: fmt::Write>(out: &mut W, record: &RecordRef<'_>) -> fmt::Result {
    write!(out, "{{\"time\":{},\"code\":{},\"step\":\"", record.time, record.code)?;
    escape_json_into(out, record.step)?;
    out.write_str("\",\"detail\":\"")?;
    escape_json_into(out, record.detail)?;
    out.write_str("\",\"mod\":\"")?;
    escape_json_into(out, record.mod_id)?;
    out.write_str("\",\"log\":\"")?;
    escape_json_into(out, record.log)?;
    writeln!(out, "\",\"acknowledged\":{}}}", record.acknowledged)
}

/// Owned crash record read back at the next boot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrashRecord {
    pub time: u64,
    pub code: u32,
    pub step: String,
    pub detail: String,
    pub mod_id: String,
    pub log: String,
    pub acknowledged: bool,
}

impl CrashRecord {
    /// Parse `crash/last.json`.  Empty, truncated or foreign files give `None`.
    pub fn parse(text: &str) -> Option<Self> {
        let value: Value = serde_json::from_str(text.trim()).ok()?;
        let object = value.as_object()?;
        let string = |key: &str| {
            object
                .get(key)
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string()
        };
        Some(Self {
            time: object.get("time")?.as_u64()?,
            code: object.get("code")?.as_u64()? as u32,
            step: string("step"),
            detail: string("detail"),
            mod_id: string("mod"),
            log: string("log"),
            acknowledged: object
                .get("acknowledged")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        })
    }

    pub fn to_json(&self) -> String {
        let mut out = String::new();
        let _ = format_record(
            &mut out,
            &RecordRef {
                time: self.time,
                code: self.code,
                step: &self.step,
                detail: &self.detail,
                mod_id: &self.mod_id,
                log: &self.log,
                acknowledged: self.acknowledged,
            },
        );
        out
    }

    /// Who to blame: the mod/feature id, or `loader` when none was running.
    pub fn culprit(&self) -> &str {
        if self.mod_id.is_empty() {
            "loader"
        } else {
            &self.mod_id
        }
    }

    /// The mod or feature id when one is known.
    pub fn culprit_id(&self) -> Option<&str> {
        (!self.mod_id.is_empty()).then_some(self.mod_id.as_str())
    }
}

/// `text` with `"acknowledged": true`; `None` when it is not a record.
pub fn acknowledge(text: &str) -> Option<String> {
    let mut record = CrashRecord::parse(text)?;
    record.acknowledged = true;
    Some(record.to_json())
}

// ---------------------------------------------------------------------------
// Boot decisions
// ---------------------------------------------------------------------------

/// How many boots in a row ended in a crash blamed on the same culprit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Streak {
    pub culprit: String,
    pub count: u32,
}

impl Streak {
    pub fn parse(text: &str) -> Option<Self> {
        let value: Value = serde_json::from_str(text.trim()).ok()?;
        let culprit = value.get("culprit")?.as_str()?.to_string();
        let count = value.get("count")?.as_u64()?.min(u32::MAX as u64) as u32;
        (!culprit.is_empty()).then_some(Self { culprit, count })
    }

    pub fn to_json(&self) -> String {
        format!("{}\n", json!({ "culprit": self.culprit, "count": self.count }))
    }
}

/// Streak after a boot.  `crashed` is the culprit of the previous session's
/// unacknowledged crash record, or `None` when the previous session did not
/// crash (which clears the streak).
pub fn next_streak(previous: Option<&Streak>, crashed: Option<&str>) -> Option<Streak> {
    let culprit = crashed?;
    let count = match previous {
        Some(streak) if streak.culprit == culprit => streak.count.saturating_add(1),
        _ => 1,
    };
    Some(Streak {
        culprit: culprit.to_string(),
        count,
    })
}

/// The feature to switch off automatically: a `loader:<feature>` culprit that
/// crashed twice in a row.
pub fn auto_disable_feature(streak: &Streak) -> Option<&str> {
    if streak.count < 2 {
        return None;
    }
    let feature = streak.culprit.strip_prefix(FEATURE_PREFIX)?;
    (!feature.is_empty()).then_some(feature)
}

/// What the player answered in the safe-start dialog.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Choice {
    /// Start normally.
    Normal,
    /// Start with the crashing mod/feature disabled.
    DisableCulprit,
    /// Start without any mods this session.
    NoMods,
}

fn parse_state(text: Option<&str>) -> Map<String, Value> {
    text.and_then(|text| serde_json::from_str::<Value>(text).ok())
        .and_then(|value| match value {
            Value::Object(map) => Some(map),
            _ => None,
        })
        .unwrap_or_default()
}

fn sub_object<'a>(root: &'a mut Map<String, Value>, key: &str) -> &'a mut Map<String, Value> {
    let entry = root
        .entry(key.to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !entry.is_object() {
        *entry = Value::Object(Map::new());
    }
    match entry {
        Value::Object(map) => map,
        _ => unreachable!(),
    }
}

/// `state.json` text with `enabled[id] = false`; other keys are preserved.
pub fn disable_mod_in_state(text: Option<&str>, id: &str) -> String {
    let mut root = parse_state(text);
    sub_object(&mut root, "enabled").insert(id.to_string(), Value::Bool(false));
    format!("{}\n", Value::Object(root))
}

/// `state.json` text with `features[name] = false` (set it back to `true` to
/// re-enable the feature); other keys are preserved.
pub fn disable_feature_in_state(text: Option<&str>, name: &str) -> String {
    let mut root = parse_state(text);
    sub_object(&mut root, "features").insert(name.to_string(), Value::Bool(false));
    format!("{}\n", Value::Object(root))
}

/// Is `name` still enabled in `state.json`?  Missing means enabled.
pub fn feature_enabled(text: Option<&str>, name: &str) -> bool {
    parse_state(text)
        .get("features")
        .and_then(|features| features.get(name))
        .and_then(Value::as_bool)
        .unwrap_or(true)
}

/// Apply a dialog [`Choice`] to `state.json` text.  `None` when the state file
/// does not need to change.
pub fn apply_choice(choice: Choice, culprit_id: Option<&str>, state: Option<&str>) -> Option<String> {
    if choice != Choice::DisableCulprit {
        return None;
    }
    let id = culprit_id?;
    Some(match id.strip_prefix(FEATURE_PREFIX) {
        Some(feature) if !feature.is_empty() => disable_feature_in_state(state, feature),
        _ => disable_mod_in_state(state, id),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> CrashRecord {
        CrashRecord {
            time: 1_700_000_000,
            code: 0xC000_0005,
            step: "ProcessEvent call".into(),
            detail: "fn=\"A\\B\"\nline".into(),
            mod_id: "MyMod".into(),
            log: "C:\\Game\\PandemoniumLoader.log".into(),
            acknowledged: false,
        }
    }

    #[test]
    fn record_round_trips_with_escaping() {
        let record = sample();
        let json = record.to_json();
        assert_eq!(CrashRecord::parse(&json), Some(record));
    }

    #[test]
    fn parse_rejects_garbage() {
        assert_eq!(CrashRecord::parse(""), None);
        assert_eq!(CrashRecord::parse("{\"time\":1"), None);
        assert_eq!(CrashRecord::parse("[1]"), None);
        assert_eq!(CrashRecord::parse("{\"code\":1}"), None);
    }

    #[test]
    fn acknowledge_marks_record() {
        let json = sample().to_json();
        let acked = acknowledge(&json).unwrap();
        assert!(CrashRecord::parse(&acked).unwrap().acknowledged);
        assert!(acknowledge("nope").is_none());
    }

    #[test]
    fn culprit_defaults_to_loader() {
        let mut record = sample();
        assert_eq!(record.culprit(), "MyMod");
        record.mod_id.clear();
        assert_eq!(record.culprit(), "loader");
        assert_eq!(record.culprit_id(), None);
    }

    #[test]
    fn same_feature_twice_in_a_row_is_disabled() {
        let first = next_streak(None, Some("loader:title_menu")).unwrap();
        assert_eq!(first.count, 1);
        assert_eq!(auto_disable_feature(&first), None);
        let second = next_streak(Some(&first), Some("loader:title_menu")).unwrap();
        assert_eq!(second.count, 2);
        assert_eq!(auto_disable_feature(&second), Some("title_menu"));
    }

    #[test]
    fn streak_resets_on_other_culprit_or_clean_boot() {
        let a = next_streak(None, Some("loader:title_menu")).unwrap();
        let b = next_streak(Some(&a), Some("MyMod")).unwrap();
        assert_eq!(b.count, 1);
        assert!(next_streak(Some(&b), None).is_none());
        // A mod crashing twice is not auto-disabled (the player decides).
        let m2 = next_streak(Some(&b), Some("MyMod")).unwrap();
        assert_eq!(m2.count, 2);
        assert_eq!(auto_disable_feature(&m2), None);
    }

    #[test]
    fn streak_json_round_trips() {
        let streak = Streak { culprit: "MyMod".into(), count: 3 };
        assert_eq!(Streak::parse(&streak.to_json()), Some(streak));
        assert_eq!(Streak::parse("{}"), None);
    }

    #[test]
    fn disabling_a_mod_keeps_other_state() {
        let state = r#"{"enabled":{"A":true},"order":["A","B"],"debug":true}"#;
        let out = disable_mod_in_state(Some(state), "B");
        let value: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(value["enabled"]["A"], true);
        assert_eq!(value["enabled"]["B"], false);
        assert_eq!(value["order"][1], "B");
        assert_eq!(value["debug"], true);
        let fresh = disable_mod_in_state(None, "X");
        assert!(fresh.contains("\"X\":false"));
        let broken = disable_mod_in_state(Some("{nope"), "X");
        assert!(broken.contains("\"X\":false"));
    }

    #[test]
    fn features_can_be_disabled_and_reenabled() {
        let out = disable_feature_in_state(Some("{\"enabled\":{}}"), "title_menu");
        assert!(!feature_enabled(Some(&out), "title_menu"));
        assert!(feature_enabled(Some(&out), "other"));
        assert!(feature_enabled(None, "title_menu"));
        let again = out.replace("false", "true");
        assert!(feature_enabled(Some(&again), "title_menu"));
    }

    #[test]
    fn choices_edit_state() {
        assert_eq!(apply_choice(Choice::Normal, Some("M"), None), None);
        assert_eq!(apply_choice(Choice::NoMods, Some("M"), None), None);
        assert_eq!(apply_choice(Choice::DisableCulprit, None, None), None);
        let mod_state = apply_choice(Choice::DisableCulprit, Some("M"), None).unwrap();
        assert!(mod_state.contains("\"enabled\":{\"M\":false}"));
        let feature_state =
            apply_choice(Choice::DisableCulprit, Some("loader:title_menu"), None).unwrap();
        assert!(feature_state.contains("\"features\":{\"title_menu\":false}"));
    }

    #[test]
    fn context_nests_and_truncates() {
        {
            let _outer = enter_context("ModA");
            assert_eq!(context().as_str(), "ModA");
            {
                let _inner = enter_context("ModB");
                assert_eq!(context().as_str(), "ModB");
            }
            assert_eq!(context().as_str(), "ModA");
        }
        assert_eq!(context().as_str(), "");
        let long = "é".repeat(100);
        let _guard = enter_context(&long);
        let stored = context();
        assert!(stored.as_str().len() <= CONTEXT_MAX);
        assert!(stored.as_str().chars().all(|c| c == 'é'));
    }

    #[test]
    fn context_from_lua_sources() {
        assert_eq!(
            context_from_source("C:\\Game\\Mods\\Cool\\Scripts\\main.lua:12").as_deref(),
            Some("Cool")
        );
        assert_eq!(
            context_from_source("../Mods/Cool/main.lua:1").as_deref(),
            Some("Cool")
        );
        assert_eq!(
            context_from_source("X/PandemoniumLoader/Scripts/ui/title_menu.lua:3").as_deref(),
            Some("loader:title_menu")
        );
        assert_eq!(context_from_source("X/Scripts/core/registry.lua:3"), None);
        assert_eq!(context_from_source("?"), None);
    }
}
