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
use std::path::{Path, PathBuf};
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
static SESSION_SAFE_MODE: AtomicBool = AtomicBool::new(false);

/// "Start without any mods this session" (safe-start Cancel).
pub fn set_session_no_mods(value: bool) {
    SESSION_NO_MODS.store(value, Ordering::Release);
}

pub fn session_no_mods() -> bool {
    SESSION_NO_MODS.load(Ordering::Acquire)
}

/// True when Shift was held during loader startup and Lua mods were disabled
/// for this single boot (no persistent switch file is written).
pub fn set_session_safe_mode(value: bool) {
    SESSION_SAFE_MODE.store(value, Ordering::Release);
}

pub fn session_safe_mode() -> bool {
    SESSION_SAFE_MODE.load(Ordering::Acquire)
}

/// Loader startup mode. `no-lua` remains the strongest switch; Shift is sampled
/// during startup (early before pak staging and again after engine/user32 init)
/// and never persisted, so the next normal launch is unaffected. An early sample
/// skips early pak staging, the background Lua preload thread and guard; bundled
/// Lua modules can still be read synchronously later if no preload exists. A late
/// sample disables Lua mods but cannot undo cooked paks already staged earlier
/// in the same boot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartupMode {
    Normal,
    NoLuaSwitch,
    ShiftSafeMode,
}

pub fn startup_mode(shift_held: bool, no_lua_switch: bool) -> StartupMode {
    if no_lua_switch {
        StartupMode::NoLuaSwitch
    } else if shift_held {
        StartupMode::ShiftSafeMode
    } else {
        StartupMode::Normal
    }
}

impl StartupMode {
    pub fn mods_enabled(self) -> bool {
        matches!(self, StartupMode::Normal)
    }

    pub fn safe_mode_triggered(self) -> bool {
        matches!(self, StartupMode::ShiftSafeMode)
    }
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

/// Strictly parse a crash record while retaining its original JSON object.
///
/// Required fields must have valid types/ranges. Optional string fields must be
/// strings when present (not null/number/bool), and `acknowledged` must be a
/// bool when present. Unknown fields are kept for forward-compatible rewrites.
pub(crate) fn strict_record_value(text: &str) -> Option<(Value, CrashRecord)> {
    let value: Value = serde_json::from_str(text.trim()).ok()?;
    let object = value.as_object()?;
    let time = object.get("time")?.as_u64()?;
    let code = object.get("code")?.as_u64()?;
    if code > u32::MAX as u64 {
        return None;
    }
    let optional_string = |key: &str| -> Option<String> {
        match object.get(key) {
            None => Some(String::new()),
            Some(Value::String(text)) => Some(text.clone()),
            Some(_) => None,
        }
    };
    let step = optional_string("step")?;
    let detail = optional_string("detail")?;
    let mod_id = optional_string("mod")?;
    let log = optional_string("log")?;
    let acknowledged = match object.get("acknowledged") {
        None => false,
        Some(Value::Bool(value)) => *value,
        Some(_) => return None,
    };
    let record = CrashRecord {
        time,
        code: code as u32,
        step,
        detail,
        mod_id,
        log,
        acknowledged,
    };
    Some((value, record))
}

/// `text` with `"acknowledged": true`; `None` when it is not a valid record.
///
/// The original JSON object is updated in place so unknown/forward fields are
/// preserved and malformed/out-of-range records are refused rather than rewritten.
pub fn acknowledge(text: &str) -> Option<String> {
    let (mut value, _) = strict_record_value(text)?;
    let object = value.as_object_mut()?;
    object.insert("acknowledged".to_string(), Value::Bool(true));
    serde_json::to_string(&value).ok()
}

pub(crate) fn same_log_path(left: &str, right: &str) -> bool {
    let left = left.replace('\\', "/");
    let right = right.replace('\\', "/");
    left.eq_ignore_ascii_case(&right)
}

/// The original JSON and canonical managed source of a crash-log claim.
///
/// Keep the parsed JSON rather than reformatting CrashRecord so boot-time
/// log maintenance does not discard unrelated or future record fields.
pub(crate) struct ManagedLogClaim {
    pub(crate) source: PathBuf,
    original: Value,
}

impl ManagedLogClaim {
    /// Serialize the original record with only its log claim changed.
    pub(crate) fn with_log(&self, path: Option<&Path>) -> std::io::Result<String> {
        use std::io;

        let mut value = self.original.clone();
        let object = value.as_object_mut().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "crash record is not an object",
            )
        })?;

        let log = match path {
            Some(path) => path.to_str().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "managed log path is not representable in JSON",
                )
            })?,
            None => "",
        };

        object.insert("log".to_string(), Value::String(log.to_string()));

        serde_json::to_string(&value)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))
    }
}

/// Inspect the boot-time record without changing the permissive public
/// CrashRecord parser used by existing consumers.
///
/// None means a valid record with no managed log claim. Invalid metadata is
/// an error: the caller must not reuse a filename whose ownership is unknown.
pub(crate) fn managed_log_claim(
    text: &str,
    current: &Path,
) -> std::io::Result<Option<ManagedLogClaim>> {
    use std::io;

    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid crash record during log rotation",
        )
    };

    let (value, _) = strict_record_value(text).ok_or_else(invalid)?;
    let object = value.as_object().ok_or_else(invalid)?;

    let log = match object.get("log") {
        None => return Ok(None),
        Some(Value::String(log)) if log.is_empty() => return Ok(None),
        Some(Value::String(log)) => log,
        Some(_) => return Err(invalid()),
    };

    let base = current.to_str().ok_or_else(invalid)?;
    let source = if same_log_path(log, base) {
        current.to_path_buf()
    } else {
        let Some((prefix, suffix)) = log.rsplit_once('.') else {
            return Ok(None);
        };
        if !same_log_path(prefix, base)
            || suffix.is_empty()
            || !suffix.bytes().all(|byte| byte.is_ascii_digit())
        {
            return Ok(None);
        }
        let Ok(index) = suffix.parse::<usize>() else {
            return Ok(None);
        };
        if index == 0 {
            return Ok(None);
        }
        if index <= crate::logfile::PREVIOUS_SESSIONS
            && suffix != index.to_string()
        {
            return Ok(None);
        }
        let mut name = current.as_os_str().to_os_string();
        name.push(".");
        name.push(suffix);
        PathBuf::from(name)
    };

    Ok(Some(ManagedLogClaim {
        source,
        original: value,
    }))
}

/// Where a new crash record must be published.
///
/// Only the startup that owns the loader directory may replace the shared
/// `crash/last.json`. A non-owner process reports to a precomputed isolated
/// file so it cannot overwrite another startup's crash record while that
/// startup is awaiting safe-start acknowledgement.
pub fn crash_record_path(
    crash_dir: &Path,
    owns_startup: bool,
    pid: u32,
) -> PathBuf {
    if owns_startup {
        crash_dir.join("last.json")
    } else {
        crash_dir.join(format!("nonowner-last.{pid}.json"))
    }
}

/// Precomputed durable transaction marker for safe-start metadata recovery.
pub fn safe_start_pending_path(crash_dir: &Path) -> PathBuf {
    crash_dir.join("safe-start.json")
}

/// The `log` claim for a newly written crash record.
///
/// Only a session whose log was opened successfully may be named.  When rotation
/// or opening failed, the new crash record must leave its log claim empty rather
/// than naming the old current log of an earlier session.
pub fn crash_log_claim(session_opened: bool, log_path: &str) -> &str {
    if session_opened {
        log_path
    } else {
        ""
    }
}

/// Lock-owned metadata operations used by safe-start processing.
pub trait MetadataStore {
    fn read_metadata(&self, path: &Path) -> std::io::Result<String>;
    fn write_metadata(&self, path: &Path, text: &str) -> std::io::Result<()>;
    fn remove_metadata(&self, path: &Path) -> std::io::Result<()>;
}

impl MetadataStore for crate::logfile::StartupLock {
    fn read_metadata(&self, path: &Path) -> std::io::Result<String> {
        crate::logfile::StartupLock::read_metadata(self, path)
    }

    fn write_metadata(&self, path: &Path, text: &str) -> std::io::Result<()> {
        crate::logfile::StartupLock::write_metadata(self, path, text)
    }

    fn remove_metadata(&self, path: &Path) -> std::io::Result<()> {
        crate::logfile::StartupLock::remove_metadata(self, path)
    }
}

/// Result of classifying safe-start metadata before any mutation.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct SafeStartInspection {
    /// False when an existing record, streak or pending marker is unreadable,
    /// malformed or out of scope. Safe-start must not write/remove/ack anything.
    pub metadata_valid: bool,
    pub record: Option<CrashRecord>,
    pub(crate) record_value: Option<Value>,
    pub unacknowledged: Option<CrashRecord>,
    pub previous_streak: Option<Streak>,
    pub next_streak: Option<Streak>,
    /// True when a durable pending marker matched this exact unacknowledged
    /// crash, so its target streak must be retried without counting it again.
    pub resumed_pending: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct PendingSafeStart {
    record: Value,
    streak: Streak,
}

fn pending_safe_start_text(record: &Value, streak: &Streak) -> String {
    let value = json!({
        "record": record,
        "streak": { "culprit": streak.culprit, "count": streak.count },
    });
    value.to_string()
}

fn parse_pending_safe_start(text: &str) -> Option<PendingSafeStart> {
    let value: Value = serde_json::from_str(text.trim()).ok()?;
    let object = value.as_object()?;
    if object.len() != 2
        || !object.contains_key("record")
        || !object.contains_key("streak")
    {
        return None;
    }
    let record = object.get("record")?.clone();
    let record_text = serde_json::to_string(&record).ok()?;
    let (_, parsed_record) = strict_record_value(&record_text)?;
    if parsed_record.acknowledged {
        return None;
    }
    let streak_value = object.get("streak")?;
    let streak_text = serde_json::to_string(streak_value).ok()?;
    let streak = Streak::parse(&streak_text)?;
    Some(PendingSafeStart { record, streak })
}

fn same_crash_identity(left: &Value, right: &Value) -> bool {
    let (Some(left), Some(right)) = (left.as_object(), right.as_object()) else {
        return false;
    };
    let mut left = left.clone();
    let mut right = right.clone();
    // `log` is retargeted by rotation and `acknowledged` changes on ack;
    // all other known and unknown fields identify the actual crash.
    left.remove("log");
    right.remove("log");
    left.remove("acknowledged");
    right.remove("acknowledged");
    left == right
}

fn read_existing_metadata<S: MetadataStore + ?Sized>(
    store: &S,
    path: &Path,
) -> std::io::Result<Option<String>> {
    match store.read_metadata(path) {
        Ok(text) => Ok(Some(text)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err),
    }
}

/// Read and validate `state.json` before a safe-start decision may edit it.
///
/// Missing state is valid absence; unreadable, non-object or malformed known
/// fields are refused without falling back to empty state.
pub fn read_state_metadata<S: MetadataStore + ?Sized>(
    store: &S,
    state_path: &Path,
) -> std::io::Result<Option<String>> {
    match read_existing_metadata(store, state_path)? {
        Some(text) if state_metadata_valid(Some(&text)) => Ok(Some(text)),
        Some(_) => Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "state.json is unreadable or malformed",
        )),
        None => Ok(None),
    }
}

fn inspect_safe_start_inner<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
    streak_path: &Path,
    pending_path: Option<&Path>,
) -> SafeStartInspection {
    let (record_value, record) = match read_existing_metadata(store, record_path) {
        Ok(Some(text)) => match strict_record_value(&text) {
            Some((value, record)) => (Some(value), Some(record)),
            None => return SafeStartInspection::default(),
        },
        Ok(None) => (None, None),
        Err(_) => return SafeStartInspection::default(),
    };
    let previous_streak = match read_existing_metadata(store, streak_path) {
        Ok(Some(text)) => match Streak::parse(&text) {
            Some(streak) => Some(streak),
            None => return SafeStartInspection::default(),
        },
        Ok(None) => None,
        Err(_) => return SafeStartInspection::default(),
    };
    let pending = match pending_path {
        Some(path) => match read_existing_metadata(store, path) {
            Ok(Some(text)) => match parse_pending_safe_start(&text) {
                Some(pending) => Some(pending),
                None => return SafeStartInspection::default(),
            },
            Ok(None) => None,
            Err(_) => return SafeStartInspection::default(),
        },
        None => None,
    };
    let unacknowledged = record.clone().filter(|record| !record.acknowledged);
    let mut resumed_pending = false;
    let next_streak = if let Some(unacknowledged) = unacknowledged.as_ref() {
        if let (Some(pending), Some(record_value)) = (pending.as_ref(), record_value.as_ref()) {
            if same_crash_identity(&pending.record, record_value) {
                resumed_pending = true;
                Some(pending.streak.clone())
            } else {
                next_streak(
                    previous_streak.as_ref(),
                    Some(unacknowledged.culprit()),
                )
            }
        } else {
            next_streak(
                previous_streak.as_ref(),
                Some(unacknowledged.culprit()),
            )
        }
    } else {
        None
    };
    SafeStartInspection {
        metadata_valid: true,
        record,
        record_value,
        unacknowledged,
        previous_streak,
        next_streak,
        resumed_pending,
    }
}

/// Read and classify `last.json`/`streak.json` without mutating either.
///
/// A missing file is valid absence. Any existing unreadable or malformed
/// record/streak makes `metadata_valid` false so the caller refuses the whole
/// safe-start transaction instead of deleting malformed streak evidence or
/// rewriting a record whose ownership it could not classify.
pub fn inspect_safe_start<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
    streak_path: &Path,
) -> SafeStartInspection {
    inspect_safe_start_inner(store, record_path, streak_path, None)
}

/// Inspect including the durable pending safe-start transaction marker.
pub fn inspect_safe_start_with_pending<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
    streak_path: &Path,
    pending_path: &Path,
) -> SafeStartInspection {
    inspect_safe_start_inner(store, record_path, streak_path, Some(pending_path))
}

/// Publish or clear the safe-start streak after [`inspect_safe_start`] has
/// classified the metadata. Failures leave existing metadata untouched and are
/// returned so the caller can stop before state/ack updates and retry later.
pub fn prepare_safe_start<S: MetadataStore + ?Sized>(
    store: &S,
    streak_path: &Path,
    next: Option<&Streak>,
) -> std::io::Result<()> {
    match next {
        Some(streak) => store.write_metadata(streak_path, &streak.to_json()),
        None => match store.remove_metadata(streak_path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(err),
        },
    }
}

fn clear_pending<S: MetadataStore + ?Sized>(
    store: &S,
    pending_path: &Path,
) -> std::io::Result<()> {
    match store.remove_metadata(pending_path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Inspect metadata and, only when classification succeeded, publish/clear the
/// safe-start streak. Invalid/unreadable metadata is returned with
/// `metadata_valid = false` before any mutation.
pub fn prepare_checked_safe_start<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
    streak_path: &Path,
) -> std::io::Result<SafeStartInspection> {
    let inspection = inspect_safe_start(store, record_path, streak_path);
    if inspection.metadata_valid {
        prepare_safe_start(store, streak_path, inspection.next_streak.as_ref())?;
    }
    Ok(inspection)
}

/// Full safe-start preparation with a write-ahead pending crash identity.
///
/// For a new unacknowledged crash the marker (`record` + target streak) is
/// published before the streak. A retry of the same unacknowledged crash reuses
/// the marker's target streak, so a state/ack failure never counts that crash a
/// second time or triggers auto-disable early. A different/new crash replaces
/// the marker and counts from the actual streak. With no unacknowledged crash,
/// stale pending marker and streak are cleared.
pub fn prepare_checked_safe_start_with_pending<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
    streak_path: &Path,
    pending_path: &Path,
) -> std::io::Result<SafeStartInspection> {
    let inspection =
        inspect_safe_start_with_pending(store, record_path, streak_path, pending_path);
    if !inspection.metadata_valid {
        return Ok(inspection);
    }
    if let Some(next) = inspection.next_streak.as_ref() {
        if let Some(record_value) = inspection.record_value.as_ref() {
            if !inspection.resumed_pending {
                store.write_metadata(
                    pending_path,
                    &pending_safe_start_text(record_value, next),
                )?;
            }
        }
        prepare_safe_start(store, streak_path, Some(next))?;
    } else {
        clear_pending(store, pending_path)?;
        prepare_safe_start(store, streak_path, None)?;
    }
    Ok(inspection)
}

/// Remove the pending transaction marker after acknowledgement succeeded.
pub fn clear_safe_start_pending<S: MetadataStore + ?Sized>(
    store: &S,
    pending_path: &Path,
) -> std::io::Result<()> {
    clear_pending(store, pending_path)
}

/// Acknowledge the valid unacknowledged crash record under startup ownership.
///
/// Atomic publication keeps the old record if reading/parsing or replacement
/// fails; unknown fields are preserved and the caller can retry next startup.
pub fn acknowledge_safe_start<S: MetadataStore + ?Sized>(
    store: &S,
    record_path: &Path,
) -> std::io::Result<()> {
    let text = store.read_metadata(record_path)?;
    let acked = acknowledge(&text).ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "safe-start crash record is not valid",
        )
    })?;
    store.write_metadata(record_path, &acked)
}

/// Borrowed crash record fields for [`CrashReportTarget::format`].
pub struct CrashReportRef<'a> {
    pub time: u64,
    pub code: u32,
    pub step: &'a str,
    pub detail: &'a str,
    pub mod_id: &'a str,
}

/// Boot-precomputed destination, log claim and formatting for production crash
/// reporting.
///
/// The Windows exception handler only formats into a fixed-capacity buffer and
/// publishes through a single Win32 create/write; all path choice and allocation
/// happens here at boot. Host tests exercise this exact production format and
/// publication seam with injectable file operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrashReportTarget {
    owns_startup: bool,
    record_path: PathBuf,
    log_path: String,
    create_new: bool,
}

impl CrashReportTarget {
    /// Boot-time preparation of the crash-report destination.
    ///
    /// The destination (and its loader ancestry) is checked before the
    /// exception handler precomputes it. An existing linked `last.json`,
    /// linked crash directory or linked loader ancestor refuses the target
    /// entirely so the handler never opens/writes through it.
    pub fn try_new(
        crash_dir: &Path,
        owns_startup: bool,
        pid: u32,
        log_path: &Path,
    ) -> std::io::Result<Self> {
        let record_path = crash_record_path(crash_dir, owns_startup, pid);
        crate::logfile::validate_report_destination(log_path, &record_path)?;
        // Wine resolves Unix file symlinks before Win32 metadata calls can
        // classify them. Refuse an existing destination and use CREATE_NEW
        // for a missing one so the handler never opens through such a link.
        if crate::logfile::wine_existing_crash_record_is_uncertain(&record_path) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "existing crash record cannot be safely classified under Wine",
            ));
        }
        Ok(Self {
            owns_startup,
            record_path,
            log_path: log_path.to_string_lossy().into_owned(),
            create_new: crate::logfile::crash_record_requires_create_new(),
        })
    }

    /// Whether the handler must create (not overwrite) the destination.
    pub fn create_new(&self) -> bool {
        self.create_new
    }

    pub fn record_path(&self) -> &Path {
        &self.record_path
    }

    pub fn owns_startup(&self) -> bool {
        self.owns_startup
    }

    pub fn log_claim(&self, session_opened: bool) -> &str {
        // A non-owner never publishes to the shared record and must never
        // claim the shared session log, regardless of the caller's flag.
        if !self.owns_startup {
            return "";
        }
        crash_log_claim(session_opened, &self.log_path)
    }

    /// Format the production crash record without allocating when `out` is a
    /// fixed stack buffer.
    pub fn format<W: fmt::Write>(
        &self,
        out: &mut W,
        report: &CrashReportRef<'_>,
        session_opened: bool,
    ) -> fmt::Result {
        format_record(
            out,
            &RecordRef {
                time: report.time,
                code: report.code,
                step: report.step,
                detail: report.detail,
                mod_id: report.mod_id,
                log: self.log_claim(session_opened),
                acknowledged: false,
            },
        )
    }

    /// Publish bytes to the precomputed destination through caller-supplied
    /// platform I/O (production uses one Win32 CreateFileW/WriteFile).
    pub fn publish_bytes_with<F>(
        &self,
        bytes: &[u8],
        publish: F,
    ) -> std::io::Result<()>
    where
        F: FnOnce(&Path, &[u8]) -> std::io::Result<()>,
    {
        publish(&self.record_path, bytes)
    }
}

/// Fixed production capacity for crash records, including the bounded
/// fallback with an empty detached log claim.
pub const CRASH_RECORD_CAPACITY: usize = 4096;

/// Fixed-capacity, overflow-checked writer for the production crash record.
/// `fmt::Write` fails instead of silently truncating; callers clear before
/// every fallback and return `None` if no complete valid record fits.
pub struct CrashRecordBuffer {
    bytes: [u8; CRASH_RECORD_CAPACITY],
    len: usize,
}

impl CrashRecordBuffer {
    pub fn new() -> Self {
        Self {
            bytes: [0u8; CRASH_RECORD_CAPACITY],
            len: 0,
        }
    }

    pub fn clear(&mut self) {
        self.len = 0;
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes[..self.len]
    }
}

impl Default for CrashRecordBuffer {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Write for CrashRecordBuffer {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        let end = self.len.checked_add(text.len()).ok_or(fmt::Error)?;
        if end > CRASH_RECORD_CAPACITY {
            return Err(fmt::Error);
        }
        self.bytes[self.len..end].copy_from_slice(text.as_bytes());
        self.len = end;
        Ok(())
    }
}

/// Truncate to a UTF-8 character boundary at or below `max_bytes`.
pub fn truncate_utf8(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// Production bounded crash-record formatting with a detached valid fallback.
///
/// The primary record (including the full session log path) is returned only
/// when it fits the fixed 4096-byte stack buffer. On overflow the buffer is
/// cleared before retrying with an empty (detached) log claim and bounded
/// UTF-8/escape-safe step/detail/mod fields. If that cannot fit, a final
/// minimal record with the real time/code and empty strings is attempted;
/// any failure returns `None` rather than a partial record or hardcoded
/// zero time/code. The handler skips creation/writing when `None` is
/// returned, so it never `CREATE_ALWAYS` truncates or publishes an empty
/// file.
pub fn format_crash_record_bounded(
    target: &CrashReportTarget,
    report: &CrashReportRef<'_>,
    session_opened: bool,
) -> Option<CrashRecordBuffer> {
    let mut buffer = CrashRecordBuffer::new();
    if target.format(&mut buffer, report, session_opened).is_ok() {
        return Some(buffer);
    }
    buffer.clear();
    let bounded = CrashReportRef {
        time: report.time,
        code: report.code,
        step: truncate_utf8(report.step, 128),
        detail: truncate_utf8(report.detail, 256),
        mod_id: truncate_utf8(report.mod_id, 64),
    };
    if target.format(&mut buffer, &bounded, false).is_ok() {
        return Some(buffer);
    }
    buffer.clear();
    let minimal = CrashReportRef {
        time: report.time,
        code: report.code,
        step: "",
        detail: "",
        mod_id: "",
    };
    if target.format(&mut buffer, &minimal, false).is_ok() {
        return Some(buffer);
    }
    buffer.clear();
    None
}

/// UI hooks used by the host-testable full safe-start flow.
pub trait SafeStartUi {
    fn log(&mut self, text: &str);
    fn crash_prompt(&mut self, record: &CrashRecord, log_hint: &str) -> Choice;
    fn feature_disabled(
        &mut self,
        feature: &str,
        state_path: &Path,
        log_hint: &str,
    );
    fn state_write_failed(&mut self, state_path: &Path, err: &std::io::Error);
}

/// Run the complete safe-start transaction under caller-held startup ownership.
///
/// This is the production flow shared with `guard::safe_start`: strict metadata
/// classification, state validation, write-ahead pending crash identity and
/// streak publication, decision handling, atomic state update, acknowledgement
/// and pending-marker cleanup. Retrying after state/ack failure resumes the same
/// crash identity without counting it twice.
pub fn run_safe_start<S: MetadataStore + ?Sized, U: SafeStartUi + ?Sized>(
    store: &S,
    paths: &crate::LoaderPaths,
    ui: &mut U,
) -> std::io::Result<SafeStartInspection> {
    let record_path = paths.crash_record();
    let streak_path = paths.crash_streak();
    let pending_path = safe_start_pending_path(&paths.crash_dir());
    let inspection =
        inspect_safe_start_with_pending(store, &record_path, &streak_path, &pending_path);
    if !inspection.metadata_valid {
        ui.log("safe start: metadata cannot be classified; leaving it untouched");
        return Ok(inspection);
    }
    let state_path = paths.state();
    let state_text = match read_state_metadata(store, &state_path) {
        Ok(text) => text,
        Err(err) => {
            ui.log(&format!("safe start: cannot read {}: {err}", state_path.display()));
            return Err(err);
        }
    };
    if inspection.unacknowledged.is_none() {
        if let Err(err) = clear_safe_start_pending(store, &pending_path) {
            ui.log(&format!("safe start: cannot clear {}: {err}", pending_path.display()));
            return Err(err);
        }
    }
    let inspection = match prepare_checked_safe_start_with_pending(
        store,
        &record_path,
        &streak_path,
        &pending_path,
    ) {
        Ok(inspection) => inspection,
        Err(err) => {
            ui.log(&format!("safe start: cannot update {}: {err}", streak_path.display()));
            return Err(err);
        }
    };
    if !inspection.metadata_valid {
        ui.log("safe start: metadata cannot be classified; leaving it untouched");
        return Ok(inspection);
    }
    let (Some(record), Some(streak)) = (
        inspection.unacknowledged.as_ref(),
        inspection.next_streak.as_ref(),
    ) else {
        return Ok(inspection);
    };
    ui.log(&format!(
        "safe start: previous run crashed ({:#010X}) in {} (consecutive: {}{})",
        record.code,
        record.culprit(),
        streak.count,
        if inspection.resumed_pending { ", resumed" } else { "" }
    ));
    let log_hint = if record.log.is_empty() {
        String::new()
    } else {
        format!("\n\nThe log from that run is:\n{}", record.log)
    };
    let mut new_state = None;
    let mut disabled_feature = None;
    if paths.switch("no-lua").exists() {
        ui.log("safe start: no-lua is set, not asking");
    } else if let Some(feature) = auto_disable_feature(streak) {
        new_state = Some(disable_feature_in_state(state_text.as_deref(), feature));
        disabled_feature = Some(feature.to_string());
    } else {
        let choice = ui.crash_prompt(record, &log_hint);
        ui.log(&format!("safe start: choice {choice:?}"));
        new_state = apply_choice(
            choice,
            record.culprit_id(),
            state_text.as_deref(),
        );
        if choice == Choice::NoMods {
            set_session_no_mods(true);
        }
    }
    if let Some(text) = new_state {
        if let Err(err) = store.write_metadata(&state_path, &text) {
            ui.log(&format!("safe start: cannot write {}: {err}", state_path.display()));
            ui.state_write_failed(&state_path, &err);
            return Err(err);
        }
    }
    if let Some(feature) = disabled_feature {
        ui.log(&format!(
            "safe start: feature \"{feature}\" crashed twice in a row; disabled"
        ));
        ui.feature_disabled(&feature, &state_path, &log_hint);
    }
    if let Err(err) = acknowledge_safe_start(store, &record_path) {
        ui.log(&format!("safe start: cannot acknowledge {}: {err}", record_path.display()));
        return Err(err);
    }
    if let Err(err) = clear_safe_start_pending(store, &pending_path) {
        ui.log(&format!("safe start: cannot clear {}: {err}", pending_path.display()));
    }
    Ok(inspection)
}

/// Point a crash record's `log` field at its rotated session file.
///
/// `renames` contains `(old, new)` pairs from log rotation (for example the
/// current log moved to `.1`, and `.1` moved to `.2`); `removed` contains
/// sessions dropped by bounded retention, whose path must not be confused
/// with a newer session that later reuses the same name.  Returns `None`
/// when `text` is not a record, the record references no moved/dropped
/// file, or the new text would be unchanged.
pub fn retarget_record_log(
    text: &str,
    renames: &[(PathBuf, PathBuf)],
    removed: &[PathBuf],
) -> Option<String> {
    let mut record = CrashRecord::parse(text)?;
    let mut changed = false;
    for path in removed {
        let path = path.to_string_lossy();
        if same_log_path(&record.log, &path) && !record.log.is_empty() {
            record.log.clear();
            changed = true;
        }
    }
    for (old, new) in renames {
        let old = old.to_string_lossy();
        if same_log_path(&record.log, &old) && !record.log.is_empty() {
            record.log = new.to_string_lossy().into_owned();
            changed = true;
        }
    }
    changed.then(|| record.to_json())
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
        let object = value.as_object()?;
        if object
            .keys()
            .any(|key| key != "culprit" && key != "count")
        {
            return None;
        }
        let culprit = object.get("culprit")?.as_str()?.to_string();
        let count = object.get("count")?.as_u64()?;
        if culprit.is_empty() || count == 0 || count > u32::MAX as u64 {
            return None;
        }
        Some(Self {
            culprit,
            count: count as u32,
        })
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

/// Strictly validate existing `state.json` before safe-start may edit it.
///
/// Missing state is valid absence. An existing state must be a JSON object and
/// its known containers/scalars must have valid shapes; unknown fields are kept
/// by the in-place state editors.
pub fn state_metadata_valid(text: Option<&str>) -> bool {
    let Some(text) = text else {
        return true;
    };
    let Ok(value) = serde_json::from_str::<Value>(text.trim()) else {
        return false;
    };
    let Some(object) = value.as_object() else {
        return false;
    };
    for key in ["enabled", "features"] {
        if let Some(value) = object.get(key) {
            let Some(map) = value.as_object() else {
                return false;
            };
            if map.values().any(|value| !value.is_boolean()) {
                return false;
            }
        }
    }
    if let Some(order) = object.get("order") {
        let Some(items) = order.as_array() else {
            return false;
        };
        if items.iter().any(|item| !item.is_string()) {
            return false;
        }
    }
    if let Some(debug) = object.get("debug") {
        if !debug.is_boolean() {
            return false;
        }
    }
    true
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
    fn crash_record_destination_is_shared_only_for_the_startup_owner() {
        let crash = std::path::Path::new("/loader/crash");
        assert_eq!(
            crash_record_path(crash, true, 42),
            std::path::Path::new("/loader/crash/last.json")
        );
        assert_eq!(
            crash_record_path(crash, false, 42),
            std::path::Path::new("/loader/crash/nonowner-last.42.json")
        );
        assert_ne!(
            crash_record_path(crash, false, 42),
            crash_record_path(crash, false, 43)
        );
    }

    #[test]
    fn owner_failed_log_reports_detached_shared_record_while_nonowner_stays_isolated() {
        let crash = std::path::Path::new("/loader/crash");
        let log = "/loader/PandemoniumLoader.log";
        let owner = crash_record_path(crash, true, 7);
        let nonowner = crash_record_path(crash, false, 7);
        assert_eq!(owner, crash.join("last.json"));
        assert_ne!(nonowner, owner);
        assert_eq!(nonowner, crash.join("nonowner-last.7.json"));

        // Owner with failed log still reports to shared last.json, detached.
        let mut text = String::new();
        format_record(
            &mut text,
            &RecordRef {
                time: 1_700_000_300,
                code: 0xC000_0005,
                step: "owner-failed-log",
                detail: "owner diagnostic",
                mod_id: "H41Owner",
                log: crash_log_claim(false, log),
                acknowledged: false,
            },
        )
        .unwrap();
        let record = CrashRecord::parse(&text).unwrap();
        assert_eq!(record.log, "");
        assert_eq!(record.step, "owner-failed-log");
        assert!(!record.acknowledged);
    }

    #[test]
    fn new_crash_record_log_claim_follows_session_open_not_old_current() {
        let path = "C:\\Game\\PandemoniumLoader.log";

        // Rotation or shared-log opening failed: the old current log may still
        // contain an earlier session, so a new crash must not claim it.
        let mut failed = String::new();
        format_record(
            &mut failed,
            &RecordRef {
                time: 1_700_000_100,
                code: 0xC000_0005,
                step: "failed-open-step",
                detail: "new crash during failed startup",
                mod_id: "H41Mod",
                log: crash_log_claim(false, path),
                acknowledged: false,
            },
        )
        .unwrap();
        assert!(failed.contains("\"log\":\"\""));
        assert!(!failed.contains("PandemoniumLoader.log"));

        let parsed = CrashRecord::parse(&failed).unwrap();
        assert_eq!(parsed.log, "");
        assert_eq!(parsed.time, 1_700_000_100);
        assert_eq!(parsed.code, 0xC000_0005);
        assert_eq!(parsed.step, "failed-open-step");
        assert_eq!(parsed.detail, "new crash during failed startup");
        assert_eq!(parsed.mod_id, "H41Mod");
        assert_eq!(parsed.culprit(), "H41Mod");
        assert!(!parsed.acknowledged);

        // Safe-start still processes the crash and streak without a log file.
        let streak = next_streak(None, Some(parsed.culprit())).unwrap();
        assert_eq!(streak.culprit, "H41Mod");
        assert_eq!(streak.count, 1);
        let acked = acknowledge(&failed).unwrap();
        let ack_record = CrashRecord::parse(&acked).unwrap();
        assert!(ack_record.acknowledged);
        assert_eq!(ack_record.log, "");
        assert_eq!(ack_record.time, parsed.time);
        assert_eq!(ack_record.code, parsed.code);
        assert_eq!(ack_record.step, parsed.step);
        assert_eq!(ack_record.detail, parsed.detail);
        assert_eq!(ack_record.mod_id, parsed.mod_id);

        // Successful log opening retains the current-session claim.
        let mut opened = String::new();
        format_record(
            &mut opened,
            &RecordRef {
                time: 1_700_000_200,
                code: 0xC000_0005,
                step: "opened-step",
                detail: "new crash after successful open",
                mod_id: "",
                log: crash_log_claim(true, path),
                acknowledged: false,
            },
        )
        .unwrap();
        let parsed = CrashRecord::parse(&opened).unwrap();
        assert_eq!(parsed.log, path);
        assert_eq!(parsed.step, "opened-step");
        assert_eq!(parsed.culprit(), "loader");
        assert!(!parsed.acknowledged);
        let acked = acknowledge(&opened).unwrap();
        let ack_record = CrashRecord::parse(&acked).unwrap();
        assert!(ack_record.acknowledged);
        assert_eq!(ack_record.log, path);
    }

    struct MutableFaultStore {
        files: std::collections::HashMap<PathBuf, String>,
        fail_read: Option<PathBuf>,
        fail_write: Option<PathBuf>,
        fail_remove: Option<PathBuf>,
    }

    impl MutableFaultStore {
        fn new() -> Self {
            Self {
                files: std::collections::HashMap::new(),
                fail_read: None,
                fail_write: None,
                fail_remove: None,
            }
        }
    }

    impl MetadataStore for MutableFaultStore {
        fn read_metadata(&self, path: &Path) -> std::io::Result<String> {
            if self.fail_read.as_deref() == Some(path) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "injected read failure",
                ));
            }
            self.files.get(path).cloned().ok_or_else(|| {
                std::io::Error::new(std::io::ErrorKind::NotFound, "missing metadata")
            })
        }

        fn write_metadata(&self, path: &Path, text: &str) -> std::io::Result<()> {
            if self.fail_write.as_deref() == Some(path) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "injected write failure",
                ));
            }
            let mut files = self.files.clone();
            files.insert(path.to_path_buf(), text.to_string());
            unsafe {
                let this = self as *const Self as *mut Self;
                (*this).files = files;
            }
            Ok(())
        }

        fn remove_metadata(&self, path: &Path) -> std::io::Result<()> {
            if self.fail_remove.as_deref() == Some(path) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "injected remove failure",
                ));
            }
            let mut files = self.files.clone();
            if files.remove(path).is_none() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    "missing metadata",
                ));
            }
            unsafe {
                let this = self as *const Self as *mut Self;
                (*this).files = files;
            }
            Ok(())
        }
    }

    #[test]
    fn safe_start_refuses_unparseable_record_and_streak_without_mutation() {
        let record_path = PathBuf::from("/loader/crash/last.json");
        let streak_path = PathBuf::from("/loader/crash/streak.json");

        for (record, streak) in [
            (Some("{malformed-record"), Some("{malformed-streak")),
            (Some("{\"time\":1}"), None),
            (None, Some("not-json")),
        ] {
            let store = MutableFaultStore::new();
            let mut files = std::collections::HashMap::new();
            if let Some(text) = record {
                files.insert(record_path.clone(), text.to_string());
            }
            if let Some(text) = streak {
                files.insert(streak_path.clone(), text.to_string());
            }
            let store = MutableFaultStore { files, ..store };
            let before = store.files.clone();
            let inspection =
                prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
            assert!(!inspection.metadata_valid);
            assert_eq!(store.files, before);
        }

        // Valid unacknowledged record with a malformed streak is also refused.
        let store = MutableFaultStore::new();
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), sample().to_json());
        files.insert(streak_path.clone(), "not-json".to_string());
        let store = MutableFaultStore { files, ..store };
        let before = store.files.clone();
        let inspection =
            prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
        assert!(!inspection.metadata_valid);
        assert_eq!(store.files, before);
    }

    #[test]
    fn safe_start_streak_state_and_ack_failures_retain_metadata_and_retry() {
        let record_path = PathBuf::from("/loader/crash/last.json");
        let streak_path = PathBuf::from("/loader/crash/streak.json");
        let state_path = PathBuf::from("/loader/config/state.json");
        let record_text = sample().to_json();

        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record_text.clone());
        files.insert(state_path.clone(), "{\"enabled\":{\"A\":true}}".to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: Some(streak_path.clone()),
            fail_remove: None,
        };

        // Streak write failure: old record/state remain, no streak written.
        assert!(prepare_checked_safe_start(&store, &record_path, &streak_path).is_err());
        assert_eq!(store.files.get(&record_path), Some(&record_text));
        assert!(!store.files.contains_key(&streak_path));
        assert_eq!(store.files.get(&state_path).unwrap(), "{\"enabled\":{\"A\":true}}");

        // Retry succeeds; record is still unacknowledged until its ack write.
        store.fail_write = None;
        let inspection =
            prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
        assert!(inspection.metadata_valid);
        assert_eq!(inspection.next_streak.as_ref().unwrap().count, 1);
        assert!(store.files.contains_key(&streak_path));
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);

        // State write failure retains old state and leaves record unacknowledged.
        store.fail_write = Some(state_path.clone());
        assert!(store.write_metadata(&state_path, "{\"enabled\":{\"A\":false}}").is_err());
        assert_eq!(store.files.get(&state_path).unwrap(), "{\"enabled\":{\"A\":true}}");
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);

        // Retry state write succeeds, then ack write failure retains old record.
        store.fail_write = None;
        store.write_metadata(&state_path, "{\"enabled\":{\"A\":false}}").unwrap();
        assert_eq!(store.files.get(&state_path).unwrap(), "{\"enabled\":{\"A\":false}}");
        store.fail_write = Some(record_path.clone());
        assert!(acknowledge_safe_start(&store, &record_path).is_err());
        assert_eq!(store.files.get(&record_path), Some(&record_text));
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);

        // Retry ack succeeds and preserves the log claim/metadata.
        store.fail_write = None;
        acknowledge_safe_start(&store, &record_path).unwrap();
        let acked = CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap();
        assert!(acked.acknowledged);
        assert_eq!(acked.log, sample().log);
        assert_eq!(acked.time, sample().time);
        assert_eq!(acked.code, sample().code);
        assert_eq!(acked.step, sample().step);
        assert_eq!(acked.detail, sample().detail);
        assert_eq!(acked.mod_id, sample().mod_id);
    }

    #[test]
    fn safe_start_streak_removal_failure_retains_old_streak_and_retry_clears() {
        let record_path = PathBuf::from("/loader/crash/last.json");
        let streak_path = PathBuf::from("/loader/crash/streak.json");
        let mut record = sample();
        record.acknowledged = true;
        let streak = Streak { culprit: "MyMod".into(), count: 2 };
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record.to_json());
        files.insert(streak_path.clone(), streak.to_json());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: None,
            fail_remove: Some(streak_path.clone()),
        };
        assert!(prepare_checked_safe_start(&store, &record_path, &streak_path).is_err());
        assert_eq!(store.files.get(&streak_path).unwrap(), &streak.to_json());
        store.fail_remove = None;
        let inspection =
            prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
        assert!(inspection.metadata_valid);
        assert!(inspection.next_streak.is_none());
        assert!(!store.files.contains_key(&streak_path));
        assert_eq!(store.files.get(&record_path).unwrap(), &record.to_json());
    }

    #[test]
    fn production_record_target_formats_and_publishes_owner_and_nonowner() {
        let dir = std::env::temp_dir().join(format!(
            "pndm-safeboot-target-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let crash_dir = dir.join("crash");
        std::fs::create_dir_all(&crash_dir).unwrap();
        let shared = crash_dir.join("last.json");
        let owner_text = sample().to_json();
        std::fs::write(&shared, &owner_text).unwrap();
        let log = dir.join("PandemoniumLoader.log");
        let log_text = log.to_string_lossy().into_owned();

        let owner = CrashReportTarget::try_new(&crash_dir, true, 77, &log).unwrap();
        let nonowner = CrashReportTarget::try_new(&crash_dir, false, 77, &log).unwrap();
        assert_eq!(owner.record_path(), shared);
        assert_ne!(nonowner.record_path(), owner.record_path());
        assert!(owner.owns_startup());
        assert!(!nonowner.owns_startup());
        assert_eq!(owner.log_claim(false), "");
        assert_eq!(owner.log_claim(true), log_text);
        assert_eq!(nonowner.log_claim(false), "");
        // A non-owner never claims the shared session log even if a caller
        // incorrectly reports that its session log opened.
        assert_eq!(nonowner.log_claim(true), "");

        // Production format/publish seam: nonowner writes only its isolated
        // file with an empty log claim, leaving shared owner record unchanged.
        let mut nonowner_text = String::new();
        nonowner
            .format(
                &mut nonowner_text,
                &CrashReportRef {
                    time: 1_700_000_400,
                    code: 0xC000_0005,
                    step: "nonowner",
                    detail: "isolated",
                    mod_id: "Other",
                },
                true,
            )
            .unwrap();
        nonowner
            .publish_bytes_with(nonowner_text.as_bytes(), |path, bytes| {
                std::fs::write(path, bytes)
            })
            .unwrap();
        assert_eq!(std::fs::read_to_string(&shared).unwrap(), owner_text);
        let isolated = CrashRecord::parse(&nonowner_text).unwrap();
        assert_eq!(isolated.log, "");
        assert!(!isolated.acknowledged);
        assert_eq!(isolated.step, "nonowner");

        // Owner with failed log formats/publishes to shared last.json detached.
        let mut detached = String::new();
        owner
            .format(
                &mut detached,
                &CrashReportRef {
                    time: 1_700_000_500,
                    code: 0xC000_0005,
                    step: "owner-failed-log",
                    detail: "detached",
                    mod_id: "",
                },
                false,
            )
            .unwrap();
        assert_eq!(detached, {
            let mut expected = String::new();
            format_record(
                &mut expected,
                &RecordRef {
                    time: 1_700_000_500,
                    code: 0xC000_0005,
                    step: "owner-failed-log",
                    detail: "detached",
                    mod_id: "",
                    log: "",
                    acknowledged: false,
                },
            )
            .unwrap();
            expected
        });
        owner
            .publish_bytes_with(detached.as_bytes(), |path, bytes| {
                std::fs::write(path, bytes)
            })
            .unwrap();
        let parsed = CrashRecord::parse(&std::fs::read_to_string(&shared).unwrap()).unwrap();
        assert_eq!(parsed.log, "");
        assert!(!parsed.acknowledged);
        assert_eq!(parsed.step, "owner-failed-log");

        // Owner with a successful open names its current session log.
        let mut attached = String::new();
        owner
            .format(
                &mut attached,
                &CrashReportRef {
                    time: 1_700_000_600,
                    code: 0xC000_0005,
                    step: "owner-opened",
                    detail: "attached",
                    mod_id: "",
                },
                true,
            )
            .unwrap();
        owner
            .publish_bytes_with(attached.as_bytes(), |path, bytes| {
                std::fs::write(path, bytes)
            })
            .unwrap();
        let parsed = CrashRecord::parse(&std::fs::read_to_string(&shared).unwrap()).unwrap();
        assert_eq!(parsed.log, log_text);

        // An injected publish failure leaves the prior shared record intact.
        let before = std::fs::read_to_string(&shared).unwrap();
        let result = owner.publish_bytes_with(b"replacement", |_, _| {
            Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "injected publish failure",
            ))
        });
        assert!(result.is_err());
        assert_eq!(std::fs::read_to_string(&shared).unwrap(), before);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn crash_report_target_refuses_linked_record_crash_dir_and_loader_ancestors() {
        use std::os::unix::fs::symlink;

        let root = std::env::temp_dir().join(format!(
            "pndm-safeboot-linked-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        let outside = root.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        let outside_record = outside.join("outside.json");
        std::fs::write(&outside_record, "outside complete record").unwrap();

        // Linked last.json leaf.
        let one = root.join("one");
        let one_crash = one.join("loader/crash");
        std::fs::create_dir_all(&one_crash).unwrap();
        symlink(&outside_record, one_crash.join("last.json")).unwrap();
        let one_log = one.join("loader/PandemoniumLoader.log");
        assert!(CrashReportTarget::try_new(&one_crash, true, 7, &one_log).is_err());
        assert_eq!(
            std::fs::read_to_string(&outside_record).unwrap(),
            "outside complete record"
        );

        // Linked crash directory.
        let two = root.join("two");
        let two_loader = two.join("loader");
        std::fs::create_dir_all(&two_loader).unwrap();
        symlink(&outside, two_loader.join("crash")).unwrap();
        let two_log = two_loader.join("PandemoniumLoader.log");
        assert!(CrashReportTarget::try_new(&two_loader.join("crash"), true, 7, &two_log).is_err());
        assert_eq!(
            std::fs::read_to_string(&outside_record).unwrap(),
            "outside complete record"
        );

        // Linked loader directory leaf.
        let three = root.join("three");
        let real_loader = three.join("real-loader");
        std::fs::create_dir_all(real_loader.join("crash")).unwrap();
        symlink(&real_loader, three.join("loader")).unwrap();
        let three_log = three.join("loader/PandemoniumLoader.log");
        assert!(CrashReportTarget::try_new(
            &three.join("loader/crash"),
            true,
            7,
            &three_log
        )
        .is_err());

        // Linked ancestor of the loader directory.
        let four = root.join("four");
        let real_game = four.join("real");
        std::fs::create_dir_all(real_game.join("loader/crash")).unwrap();
        symlink(&real_game, four.join("link")).unwrap();
        let four_log = four.join("link/loader/PandemoniumLoader.log");
        assert!(CrashReportTarget::try_new(
            &four.join("link/loader/crash"),
            true,
            7,
            &four_log
        )
        .is_err());

        // Unlinked destination is accepted.
        let five = root.join("five");
        let five_loader = five.join("loader");
        std::fs::create_dir_all(five_loader.join("crash")).unwrap();
        let five_log = five_loader.join("PandemoniumLoader.log");
        assert!(CrashReportTarget::try_new(
            &five_loader.join("crash"),
            true,
            7,
            &five_log
        )
        .is_ok());

        let _ = std::fs::remove_dir_all(&root);
    }

    struct RecordingUi {
        choices: std::collections::VecDeque<Choice>,
        logs: Vec<String>,
        disabled_features: Vec<String>,
        state_failures: usize,
    }

    impl RecordingUi {
        fn new(choices: impl IntoIterator<Item = Choice>) -> Self {
            Self {
                choices: choices.into_iter().collect(),
                logs: Vec::new(),
                disabled_features: Vec::new(),
                state_failures: 0,
            }
        }
    }

    impl SafeStartUi for RecordingUi {
        fn log(&mut self, text: &str) {
            self.logs.push(text.to_string());
        }

        fn crash_prompt(&mut self, _record: &CrashRecord, _log_hint: &str) -> Choice {
            self.choices.pop_front().unwrap_or(Choice::Normal)
        }

        fn feature_disabled(
            &mut self,
            feature: &str,
            _state_path: &Path,
            _log_hint: &str,
        ) {
            self.disabled_features.push(feature.to_string());
        }

        fn state_write_failed(&mut self, _state_path: &Path, _err: &std::io::Error) {
            self.state_failures += 1;
        }
    }

    fn safe_start_paths(name: &str) -> (PathBuf, crate::LoaderPaths) {
        let root = std::env::temp_dir().join(format!(
            "pndm-safe-start-{}-{}-{:?}",
            std::process::id(),
            name,
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        let loader = root.join("loader");
        std::fs::create_dir_all(loader.join("crash")).unwrap();
        std::fs::create_dir_all(loader.join("config")).unwrap();
        let paths = crate::LoaderPaths::new(
            loader.clone(),
            Option::<PathBuf>::None,
            root.clone(),
        );
        (root, paths)
    }

    fn throwaway_record(acknowledged: bool) -> CrashRecord {
        CrashRecord {
            time: 1_700_000_000,
            code: 0xC000_0005,
            step: "throwaway crash".into(),
            detail: "disposable feature crash".into(),
            mod_id: "loader:throwaway".into(),
            log: String::new(),
            acknowledged,
        }
    }

    #[test]
    fn strict_record_and_streak_validation_rejects_parseable_invalid_shapes() {
        for bad_record in [
            r#"{"time":1,"code":4294967296}"#,
            r#"{"time":1,"code":-1}"#,
            r#"{"time":1,"code":2,"step":5}"#,
            r#"{"time":1,"code":2,"detail":null}"#,
            r#"{"time":1,"code":2,"mod":false}"#,
            r#"{"time":1,"code":2,"log":[]}"#,
            r#"{"time":1,"code":2,"acknowledged":"true"}"#,
            r#"{"time":1,"code":2,"acknowledged":null}"#,
            r#"{"time":1,"code":2,"acknowledged":1}"#,
            r#"{"time":"1","code":2}"#,
            r#"{"code":2}"#,
        ] {
            assert!(strict_record_value(bad_record).is_none(), "{bad_record}");
            let record_path = PathBuf::from("/loader/crash/last.json");
            let streak_path = PathBuf::from("/loader/crash/streak.json");
            let mut files = std::collections::HashMap::new();
            files.insert(record_path.clone(), bad_record.to_string());
            let store = MutableFaultStore {
                files,
                fail_read: None,
                fail_write: None,
                fail_remove: None,
            };
            let before = store.files.clone();
            let inspection = prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
            assert!(!inspection.metadata_valid);
            assert_eq!(store.files, before);
        }
        for bad_streak in [
            r#"{"culprit":"A","count":0}"#,
            r#"{"culprit":"A","count":4294967296}"#,
            r#"{"culprit":"A","count":1.5}"#,
            r#"{"culprit":"A","count":"1"}"#,
            r#"{"culprit":"","count":1}"#,
            r#"{"culprit":"A","count":1,"extra":true}"#,
            r#"{"culprit":"A"}"#,
            r#"{"count":1}"#,
        ] {
            assert!(Streak::parse(bad_streak).is_none(), "{bad_streak}");
            let record_path = PathBuf::from("/loader/crash/last.json");
            let streak_path = PathBuf::from("/loader/crash/streak.json");
            let mut files = std::collections::HashMap::new();
            files.insert(record_path.clone(), sample().to_json());
            files.insert(streak_path.clone(), bad_streak.to_string());
            let store = MutableFaultStore {
                files,
                fail_read: None,
                fail_write: None,
                fail_remove: None,
            };
            let before = store.files.clone();
            let inspection = prepare_checked_safe_start(&store, &record_path, &streak_path).unwrap();
            assert!(!inspection.metadata_valid);
            assert_eq!(store.files, before);
        }

        let current = PathBuf::from(r"C:\Game\PandemoniumLoader.log");
        for bad in [
            r#"{"time":1,"code":2,"step":false,"log":"x"}"#,
            r#"{"time":1,"code":2,"acknowledged":"yes","log":"x"}"#,
            r#"{"time":1,"code":2,"detail":null,"log":"x"}"#,
        ] {
            assert!(managed_log_claim(bad, &current).is_err());
        }

        // Acknowledgement preserves unknown fields and refuses invalid shapes.
        let mut value: Value = serde_json::from_str(&sample().to_json()).unwrap();
        value["future"] = json!({"nested": [1, 2, 3]});
        let acked = acknowledge(&value.to_string()).unwrap();
        let acked_value: Value = serde_json::from_str(&acked).unwrap();
        assert_eq!(acked_value["acknowledged"], true);
        assert_eq!(acked_value["future"], json!({"nested": [1, 2, 3]}));
        assert!(acknowledge(r#"{"time":1,"code":4294967296}"#).is_none());
    }

    #[test]
    fn state_metadata_valid_rejects_unreadable_or_parseable_invalid_shapes() {
        assert!(state_metadata_valid(None));
        assert!(state_metadata_valid(Some(
            r#"{"enabled":{"A":true},"features":{"f":false},"order":["A"],"debug":true,"future":{"x":1}}"#
        )));
        for bad in [
            "",
            "{",
            "[]",
            "null",
            r#"{"enabled":[]}"#,
            r#"{"enabled":{"A":1}}"#,
            r#"{"features":null}"#,
            r#"{"features":{"f":"yes"}}"#,
            r#"{"order":"A"}"#,
            r#"{"order":[1]}"#,
            r#"{"debug":"yes"}"#,
        ] {
            assert!(!state_metadata_valid(Some(bad)), "{bad}");
        }
    }

    #[test]
    fn full_safe_start_retry_after_state_failure_counts_throwaway_once_and_preserves_peers() {
        let (root, paths) = safe_start_paths("state-retry");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let record_text = throwaway_record(false).to_json();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true},"debug":false,"future":{"peer":1}}"#;

        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record_text);
        files.insert(state_path.clone(), state_text.to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: Some(state_path.clone()),
            fail_remove: None,
        };
        let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(store.files.get(&state_path).unwrap(), state_text);
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        let pending = parse_pending_safe_start(store.files.get(&pending_path).unwrap()).unwrap();
        assert_eq!(pending.streak.count, 1);
        assert_eq!(pending.streak.culprit, "loader:throwaway");
        let streak = Streak::parse(store.files.get(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        assert!(ui.disabled_features.is_empty());
        assert_eq!(ui.state_failures, 1);

        store.fail_write = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        let streak = Streak::parse(store.files.get(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert!(ui.disabled_features.is_empty());
        assert!(ui.choices.is_empty());
        let acked = CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap();
        assert!(acked.acknowledged);
        assert_eq!(acked.mod_id, "loader:throwaway");
        assert!(!store.files.contains_key(&pending_path));
        let state: Value = serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["features"]["throwaway"], false);
        assert_eq!(state["debug"], false);
        assert_eq!(state["future"]["peer"], 1);

        // The next clean startup clears the real present streak and keeps peers.
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert!(!store.files.contains_key(&streak_path));
        let state_after: Value =
            serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state_after, state);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn full_safe_start_retry_after_ack_failure_counts_once_and_preserves_state() {
        let (root, paths) = safe_start_paths("ack-retry");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let record_text = throwaway_record(false).to_json();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true},"future":{"peer":1}}"#;
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record_text.clone());
        files.insert(state_path.clone(), state_text.to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: Some(record_path.clone()),
            fail_remove: None,
        };
        let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(store.files.get(&record_path), Some(&record_text));
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        let state: Value = serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state["features"]["throwaway"], false);
        assert_eq!(state["features"]["title_menu"], true);
        assert!(store.files.contains_key(&pending_path));
        assert!(ui.disabled_features.is_empty());

        store.fail_write = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        assert!(ui.disabled_features.is_empty());
        assert!(ui.choices.is_empty());
        let acked = CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap();
        assert!(acked.acknowledged);
        assert!(!store.files.contains_key(&pending_path));
        let state_after: Value =
            serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state_after["features"]["throwaway"], false);
        assert_eq!(state_after["features"]["title_menu"], true);
        assert_eq!(state_after["enabled"]["PeerMod"], true);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn full_safe_start_auto_disable_retry_timing_and_new_crash_count() {
        let (root, paths) = safe_start_paths("auto-timing");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let previous = Streak { culprit: "loader:throwaway".into(), count: 1 };
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true}}"#;
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), throwaway_record(false).to_json());
        files.insert(streak_path.clone(), previous.to_json());
        files.insert(state_path.clone(), state_text.to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: Some(state_path.clone()),
            fail_remove: None,
        };
        let mut ui = RecordingUi::new([]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 2);
        assert_eq!(store.files.get(&state_path).unwrap(), state_text);
        assert!(ui.disabled_features.is_empty());
        assert!(!ui.logs.iter().any(|line| line.contains("crashed twice in a row; disabled")));
        let pending = parse_pending_safe_start(store.files.get(&pending_path).unwrap()).unwrap();
        assert_eq!(pending.streak.count, 2);
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);

        // Retry keeps count 2 (not 3) and completes the same auto-disable.
        store.fail_write = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 2);
        let acked = CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap();
        assert!(acked.acknowledged);
        assert!(!store.files.contains_key(&pending_path));
        assert_eq!(ui.disabled_features, vec!["throwaway".to_string()]);
        assert!(ui.logs.iter().any(|line| line.contains("crashed twice in a row; disabled")));
        let state: Value = serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state["features"]["throwaway"], false);
        assert_eq!(state["enabled"]["PeerMod"], true);

        // A distinct later crash counts as 3 (the retried crash was not lost).
        let later = CrashRecord {
            time: 1_700_000_100,
            step: "later crash".into(),
            ..throwaway_record(false)
        };
        store.files.insert(record_path.clone(), later.to_json());
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 3);
        assert!(CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn full_safe_start_refuses_malformed_or_unreadable_state_without_ack() {
        let (root, paths) = safe_start_paths("bad-state");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let record_text = throwaway_record(false).to_json();
        for (state_text, unreadable) in [
            ("{malformed-state".to_string(), false),
            (r#"{"enabled":[]}"#.to_string(), false),
            (r#"{"features":{"throwaway":"yes"}}"#.to_string(), false),
            ("{\"enabled\":{\"PeerMod\":true}}".to_string(), true),
        ] {
            let mut files = std::collections::HashMap::new();
            files.insert(record_path.clone(), record_text.clone());
            files.insert(state_path.clone(), state_text.clone());
            let store = MutableFaultStore {
                files,
                fail_read: unreadable.then(|| state_path.clone()),
                fail_write: None,
                fail_remove: None,
            };
            let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
            assert!(run_safe_start(&store, &paths, &mut ui).is_err());
            assert_eq!(store.files.get(&record_path), Some(&record_text));
            assert_eq!(store.files.get(&state_path), Some(&state_text));
            assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
            assert!(!store.files.contains_key(&streak_path));
            assert!(!store.files.contains_key(&pending_path));
            assert_eq!(ui.choices.len(), 2);
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    fn record_with_log_and_future(text: &str, log: &str) -> String {
        let mut value: Value = serde_json::from_str(text).unwrap();
        value["log"] = Value::String(log.to_string());
        value["future"] = Value::String("keep-me".to_string());
        value.to_string()
    }

    #[test]
    fn full_safe_start_pending_identity_survives_log_retargets_and_second_crash_counts_two() {
        let (root, paths) = safe_start_paths("retarget-retry");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let mut record = throwaway_record(false);
        record.log = "C:\\Game\\PandemoniumLoader.log".into();
        let mut record_text = record.to_json();
        let mut rv: Value = serde_json::from_str(&record_text).unwrap();
        rv["future"] = Value::String("keep-me".into());
        record_text = rv.to_string();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true},"future":{"peer":1}}"#;

        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record_text.clone());
        files.insert(state_path.clone(), state_text.to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: Some(state_path.clone()),
            fail_remove: None,
        };
        let mut ui = RecordingUi::new([
            Choice::DisableCulprit,
            Choice::DisableCulprit,
            Choice::DisableCulprit,
            Choice::DisableCulprit,
        ]);

        // Run 1: crash starts with current log, state publication fails.
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        assert!(store.files.contains_key(&pending_path));
        assert!(ui.disabled_features.is_empty());

        // Run 2: rotation current -> .1; retry must not recount or disable.
        store.files.insert(
            record_path.clone(),
            record_with_log_and_future(&record_text, "C:\\Game\\PandemoniumLoader.log.1"),
        );
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        assert!(ui.disabled_features.is_empty());
        assert!(!ui.logs.iter().any(|line| line.contains("crashed twice in a row; disabled")));

        // Run 3: rotation .1 -> .2; state succeeds but ack publication fails.
        store.files.insert(
            record_path.clone(),
            record_with_log_and_future(&record_text, "C:\\Game\\PandemoniumLoader.log.2"),
        );
        store.fail_write = Some(record_path.clone());
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        assert!(!CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        assert_eq!(store.files.get(&pending_path).map(|t| parse_pending_safe_start(t).unwrap().streak.count), Some(1));
        assert!(ui.disabled_features.is_empty());

        // Run 4: record log is now detached (empty); retry still ignores only
        // mutable log/ack fields, completes ack, and preserves unknown fields.
        store.files.insert(
            record_path.clone(),
            record_with_log_and_future(&record_text, ""),
        );
        store.fail_write = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        let streak = Streak::parse(store.files.get(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        let acked_value: Value = serde_json::from_str(store.files.get(&record_path).unwrap()).unwrap();
        assert_eq!(acked_value["acknowledged"], true);
        assert_eq!(acked_value["log"], "");
        assert_eq!(acked_value["future"], "keep-me");
        assert!(!store.files.contains_key(&pending_path));
        assert!(ui.disabled_features.is_empty());
        let state: Value = serde_json::from_str(store.files.get(&state_path).unwrap()).unwrap();
        assert_eq!(state["features"]["throwaway"], false);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["future"]["peer"], 1);
        assert!(ui.choices.is_empty());

        // A second, actually distinct crash counts 2 and auto-disables once
        // (only after its state publication succeeds).
        let second = CrashRecord {
            time: 1_700_000_200,
            step: "second actual crash".into(),
            ..throwaway_record(false)
        };
        let mut second_value: Value = serde_json::from_str(&second.to_json()).unwrap();
        second_value["future"] = Value::String("keep-me".into());
        store.files.insert(record_path.clone(), second_value.to_string());
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 2);
        assert_eq!(ui.disabled_features, vec!["throwaway".to_string()]);
        assert!(ui.logs.iter().any(|line| line.contains("crashed twice in a row; disabled")));
        assert!(CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        assert!(!store.files.contains_key(&pending_path));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn full_safe_start_stale_malformed_pending_and_failed_clear() {
        let (root, paths) = safe_start_paths("pending-errors");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let mut record = throwaway_record(false);
        record.log = "C:\\Game\\PandemoniumLoader.log".into();
        let record_text = record.to_json();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"throwaway":true}}"#;

        // Malformed pending is preserved and refuses all metadata changes.
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), record_text.clone());
        files.insert(streak_path.clone(), r#"{"culprit":"loader:throwaway","count":1}"#.to_string());
        files.insert(pending_path.clone(), "{malformed-pending".to_string());
        files.insert(state_path.clone(), state_text.to_string());
        let store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: None,
            fail_remove: None,
        };
        let before = store.files.clone();
        let mut ui = RecordingUi::new([Choice::DisableCulprit]);
        let inspection = run_safe_start(&store, &paths, &mut ui).unwrap();
        assert!(!inspection.metadata_valid);
        assert_eq!(store.files, before);
        assert_eq!(ui.choices.len(), 1);

        // Stale valid pending (record acknowledged) is cleared with the streak.
        let acked = CrashRecord {
            acknowledged: true,
            ..record.clone()
        };
        let pending_record: Value = serde_json::from_str(&record_text).unwrap();
        let stale_pending = pending_safe_start_text(
            &pending_record,
            &Streak { culprit: "loader:throwaway".into(), count: 2 },
        );
        let mut files = std::collections::HashMap::new();
        files.insert(record_path.clone(), acked.to_json());
        files.insert(streak_path.clone(), r#"{"culprit":"loader:throwaway","count":2}"#.to_string());
        files.insert(pending_path.clone(), stale_pending.clone());
        files.insert(state_path.clone(), state_text.to_string());
        let mut store = MutableFaultStore {
            files,
            fail_read: None,
            fail_write: None,
            fail_remove: Some(pending_path.clone()),
        };
        let state_before = store.files.get(&state_path).unwrap().clone();
        // Failed pending clear preserves pending/streak and logs the specific
        // pending path instead of claiming a streak write error.
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(store.files.get(&pending_path), Some(&stale_pending));
        assert!(store.files.contains_key(&streak_path));
        assert_eq!(store.files.get(&state_path), Some(&state_before));
        assert!(ui.logs.iter().any(|line| line.contains("cannot clear") && line.contains("safe-start.json")));

        // Retry clears stale pending and streak; record/state stay untouched.
        store.fail_remove = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert!(!store.files.contains_key(&pending_path));
        assert!(!store.files.contains_key(&streak_path));
        assert!(CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        assert_eq!(store.files.get(&state_path), Some(&state_before));

        // Pending clear after a successful ack logs the failure, preserves the
        // pending marker/streak for the next clean startup, and retry clears both.
        let mut store = MutableFaultStore {
            files: {
                let mut files = std::collections::HashMap::new();
                files.insert(record_path.clone(), record_text.clone());
                files.insert(state_path.clone(), state_text.to_string());
                files
            },
            fail_read: None,
            fail_write: Some(state_path.clone()),
            fail_remove: None,
        };
        let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        store.fail_write = None;
        store.fail_remove = Some(pending_path.clone());
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert_eq!(Streak::parse(store.files.get(&streak_path).unwrap()).unwrap().count, 1);
        assert!(store.files.contains_key(&pending_path));
        assert!(ui.logs.iter().any(|line| line.contains("cannot clear") && line.contains("safe-start.json")));
        assert!(CrashRecord::parse(store.files.get(&record_path).unwrap()).unwrap().acknowledged);
        store.fail_remove = None;
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert!(!store.files.contains_key(&pending_path));
        assert!(!store.files.contains_key(&streak_path));
        let _ = std::fs::remove_dir_all(&root);
    }

    struct RealFaultStore<'a> {
        lock: &'a crate::logfile::StartupLock,
        record_path: PathBuf,
        state_path: PathBuf,
        fail_state: std::cell::Cell<u32>,
        fail_record_write: std::cell::Cell<u32>,
    }

    impl MetadataStore for RealFaultStore<'_> {
        fn read_metadata(&self, path: &Path) -> std::io::Result<String> {
            self.lock.read_metadata(path)
        }

        fn write_metadata(&self, path: &Path, text: &str) -> std::io::Result<()> {
            if path == self.state_path && self.fail_state.get() > 0 {
                self.fail_state.set(self.fail_state.get() - 1);
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "injected real-filesystem state failure",
                ));
            }
            if path == self.record_path && self.fail_record_write.get() > 0 {
                self.fail_record_write.set(self.fail_record_write.get() - 1);
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "injected real-filesystem record failure",
                ));
            }
            self.lock.write_metadata(path, text)
        }

        fn remove_metadata(&self, path: &Path) -> std::io::Result<()> {
            self.lock.remove_metadata(path)
        }
    }

    #[test]
    fn real_filesystem_startup_lock_safe_start_retry_after_state_failure_preserves_peers_and_streak() {
        let (root, paths) = safe_start_paths("real-state-retry");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let lock = crate::logfile::StartupLock::acquire(&paths.log()).unwrap();
        let record_text = throwaway_record(false).to_json();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true},"future":{"peer":1}}"#;
        lock.write_metadata(&record_path, &record_text).unwrap();
        lock.write_metadata(&state_path, state_text).unwrap();
        lock.write_metadata(
            &streak_path,
            &Streak { culprit: "PeerMod".into(), count: 1 }.to_json(),
        )
        .unwrap();

        let store = RealFaultStore {
            lock: &lock,
            record_path: record_path.clone(),
            state_path: state_path.clone(),
            fail_state: std::cell::Cell::new(1),
            fail_record_write: std::cell::Cell::new(0),
        };
        let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(std::fs::read_to_string(&state_path).unwrap(), state_text);
        assert!(!CrashRecord::parse(&std::fs::read_to_string(&record_path).unwrap())
            .unwrap()
            .acknowledged);
        assert!(pending_path.is_file());
        let pending = parse_pending_safe_start(&std::fs::read_to_string(&pending_path).unwrap())
            .unwrap();
        assert_eq!(pending.streak.count, 1);
        assert_eq!(pending.streak.culprit, "loader:throwaway");
        let streak = Streak::parse(&std::fs::read_to_string(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        assert!(ui.disabled_features.is_empty());

        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        let streak = Streak::parse(&std::fs::read_to_string(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        assert!(CrashRecord::parse(&std::fs::read_to_string(&record_path).unwrap())
            .unwrap()
            .acknowledged);
        assert!(!pending_path.exists());
        let state: Value = serde_json::from_str(&std::fs::read_to_string(&state_path).unwrap())
            .unwrap();
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["features"]["throwaway"], false);
        assert_eq!(state["future"]["peer"], 1);
        assert!(ui.disabled_features.is_empty());

        // A clean no-crash boot after acknowledgement clears the streak while
        // keeping the peer state untouched.
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert!(!streak_path.exists());
        assert!(!pending_path.exists());
        let state: Value = serde_json::from_str(&std::fs::read_to_string(&state_path).unwrap())
            .unwrap();
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["features"]["throwaway"], false);
        drop(lock);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn real_filesystem_startup_lock_safe_start_retry_after_ack_failure_counts_once() {
        let (root, paths) = safe_start_paths("real-ack-retry");
        let record_path = paths.crash_record();
        let streak_path = paths.crash_streak();
        let pending_path = safe_start_pending_path(&paths.crash_dir());
        let state_path = paths.state();
        let lock = crate::logfile::StartupLock::acquire(&paths.log()).unwrap();
        let record_text = throwaway_record(false).to_json();
        let state_text = r#"{"enabled":{"PeerMod":true},"features":{"title_menu":true,"throwaway":true}}"#;
        lock.write_metadata(&record_path, &record_text).unwrap();
        lock.write_metadata(&state_path, state_text).unwrap();
        lock.write_metadata(
            &streak_path,
            &Streak { culprit: "PeerMod".into(), count: 1 }.to_json(),
        )
        .unwrap();

        let store = RealFaultStore {
            lock: &lock,
            record_path: record_path.clone(),
            state_path: state_path.clone(),
            fail_state: std::cell::Cell::new(0),
            fail_record_write: std::cell::Cell::new(1),
        };
        let mut ui = RecordingUi::new([Choice::DisableCulprit, Choice::DisableCulprit]);
        assert!(run_safe_start(&store, &paths, &mut ui).is_err());
        assert_eq!(std::fs::read_to_string(&record_path).unwrap(), record_text);
        assert!(pending_path.is_file());
        let streak = Streak::parse(&std::fs::read_to_string(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        let state: Value = serde_json::from_str(&std::fs::read_to_string(&state_path).unwrap())
            .unwrap();
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["features"]["throwaway"], false);
        assert!(ui.disabled_features.is_empty());

        // Retry resumes the same pending identity without double-counting.
        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        let streak = Streak::parse(&std::fs::read_to_string(&streak_path).unwrap()).unwrap();
        assert_eq!(streak.count, 1);
        assert_eq!(streak.culprit, "loader:throwaway");
        assert!(CrashRecord::parse(&std::fs::read_to_string(&record_path).unwrap())
            .unwrap()
            .acknowledged);
        assert!(!pending_path.exists());
        let state: Value = serde_json::from_str(&std::fs::read_to_string(&state_path).unwrap())
            .unwrap();
        assert_eq!(state["enabled"]["PeerMod"], true);
        assert_eq!(state["features"]["title_menu"], true);
        assert_eq!(state["features"]["throwaway"], false);
        assert!(ui.disabled_features.is_empty());

        assert!(run_safe_start(&store, &paths, &mut ui).is_ok());
        assert!(!streak_path.exists());
        assert!(!pending_path.exists());
        drop(lock);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn production_bounded_record_formatting_falls_back_to_detached_valid_json() {
        let crash = Path::new("/loader/crash");
        let long_path = format!("/loader/{}", "\"é\\".repeat(1500));
        assert!(long_path.len() > 4096);
        let target = CrashReportTarget::try_new(crash, true, 7, Path::new(&long_path)).unwrap();
        let long_step = "é\"\\\n".repeat(200);
        let long_detail = "é\"\\\r\n".repeat(500);
        let long_mod = "mod-\"é\\".repeat(40);
        let report = CrashReportRef {
            time: 1_700_000_700,
            code: 0xC000_0005,
            step: &long_step,
            detail: &long_detail,
            mod_id: &long_mod,
        };
        let buffer = format_crash_record_bounded(&target, &report, true).unwrap();
        let bytes = buffer.as_bytes();
        assert!(!bytes.is_empty());
        assert!(bytes.len() <= CRASH_RECORD_CAPACITY);
        let text = core::str::from_utf8(bytes).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.log, "");
        assert_eq!(parsed.time, 1_700_000_700);
        assert_eq!(parsed.code, 0xC000_0005);
        assert!(!parsed.acknowledged);
        assert!(long_step.starts_with(&parsed.step));
        assert!(long_detail.starts_with(&parsed.detail));
        assert!(long_mod.starts_with(&parsed.mod_id));
        assert!(parsed.step.len() <= 128);
        assert!(parsed.detail.len() <= 256);
        assert!(parsed.mod_id.len() <= 64);
        assert!(parsed.step.is_char_boundary(parsed.step.len()));
        assert!(text.trim_end().ends_with("\"acknowledged\":false}"));

        // Normal bounded records keep their current-session log claim and exact
        // UTF-8 fields.
        let normal_path = Path::new("/loader/PandemoniumLoader.log");
        let normal = CrashReportTarget::try_new(crash, true, 7, normal_path).unwrap();
        let report = CrashReportRef {
            time: 1_700_000_701,
            code: 0xC000_0006,
            step: "step-é",
            detail: "detail-\"\\\\é",
            mod_id: "mod-é",
        };
        let buffer = format_crash_record_bounded(&normal, &report, true).unwrap();
        let text = core::str::from_utf8(buffer.as_bytes()).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.log, "/loader/PandemoniumLoader.log");
        assert_eq!(parsed.step, "step-é");
        assert_eq!(parsed.detail, "detail-\"\\\\é");
        assert_eq!(parsed.mod_id, "mod-é");

        // Exact capacity boundary: the primary record is kept at exactly 4096
        // bytes, while one more byte forces the detached bounded fallback.
        let mut base = String::new();
        let base_report = CrashReportRef {
            time: 1_700_000_701,
            code: 0xC000_0006,
            step: "",
            detail: "",
            mod_id: "",
        };
        normal.format(&mut base, &base_report, true).unwrap();
        assert!(base.len() < CRASH_RECORD_CAPACITY);
        let exact_step = "a".repeat(CRASH_RECORD_CAPACITY - base.len());
        let exact_report = CrashReportRef {
            time: 1_700_000_701,
            code: 0xC000_0006,
            step: &exact_step,
            detail: "",
            mod_id: "",
        };
        let exact = format_crash_record_bounded(&normal, &exact_report, true).unwrap();
        assert_eq!(exact.as_bytes().len(), CRASH_RECORD_CAPACITY);
        let text = core::str::from_utf8(exact.as_bytes()).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.log, "/loader/PandemoniumLoader.log");
        assert_eq!(parsed.step, exact_step);

        let over_step = "a".repeat(CRASH_RECORD_CAPACITY - base.len() + 1);
        let over_report = CrashReportRef {
            time: 1_700_000_701,
            code: 0xC000_0006,
            step: &over_step,
            detail: "",
            mod_id: "",
        };
        let over = format_crash_record_bounded(&normal, &over_report, true).unwrap();
        assert!(over.as_bytes().len() <= CRASH_RECORD_CAPACITY);
        let text = core::str::from_utf8(over.as_bytes()).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.log, "");
        assert_eq!(parsed.time, 1_700_000_701);
        assert_eq!(parsed.code, 0xC000_0006);
        assert_eq!(parsed.step, "a".repeat(128));

        // Worst-case control bytes and escapes must still yield complete valid
        // JSON within 4096 bytes, preserving actual time/code.
        let controls = "\u{1}\u{1f}\"\\\n".repeat(80);
        let worst_report = CrashReportRef {
            time: u64::MAX,
            code: u32::MAX,
            step: &controls,
            detail: &controls,
            mod_id: &controls,
        };
        let worst = format_crash_record_bounded(&normal, &worst_report, true).unwrap();
        let bytes = worst.as_bytes();
        assert!(!bytes.is_empty() && bytes.len() <= CRASH_RECORD_CAPACITY);
        let text = core::str::from_utf8(bytes).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.time, u64::MAX);
        assert_eq!(parsed.code, u32::MAX);
        assert_eq!(parsed.log, "");
        assert!(!parsed.acknowledged);
        assert_eq!(parsed.step, truncate_utf8(&controls, 128));
        assert_eq!(parsed.detail, truncate_utf8(&controls, 256));
        assert_eq!(parsed.mod_id, truncate_utf8(&controls, 64));
        assert!(parsed.step.len() <= 128);
        assert!(parsed.detail.len() <= 256);
        assert!(parsed.mod_id.len() <= 64);
        assert!(parsed.step.is_char_boundary(parsed.step.len()));
        assert!(text
            .as_bytes()
            .iter()
            .take(text.len().saturating_sub(1))
            .all(|byte| *byte >= 0x20));

        // Multi-byte UTF-8 truncation stays on a character boundary.
        let utf8 = "aé".repeat(700);
        let utf8_report = CrashReportRef {
            time: 1_700_000_702,
            code: 0xC000_0007,
            step: &utf8,
            detail: &utf8,
            mod_id: &utf8,
        };
        let utf8_buffer = format_crash_record_bounded(&normal, &utf8_report, true).unwrap();
        let text = core::str::from_utf8(utf8_buffer.as_bytes()).unwrap();
        let (_, parsed) = strict_record_value(text).unwrap();
        assert_eq!(parsed.log, "");
        assert_eq!(parsed.step, truncate_utf8(&utf8, 128));
        assert_eq!(parsed.detail, truncate_utf8(&utf8, 256));
        assert_eq!(parsed.mod_id, truncate_utf8(&utf8, 64));
        assert!(parsed.step.is_char_boundary(parsed.step.len()));
        assert!(parsed.detail.is_char_boundary(parsed.detail.len()));
        assert!(parsed.mod_id.is_char_boundary(parsed.mod_id.len()));

        // Truncation itself never splits UTF-8 characters.
        assert_eq!(truncate_utf8("ééé", 3), "é");
        assert_eq!(truncate_utf8("ééé", 0), "");
        assert_eq!(truncate_utf8("abc", 3), "abc");
        assert_eq!(truncate_utf8("aé", 2), "a");
    }

    #[test]
    fn managed_log_claim_recognizes_windows_path_variants_and_pruned_slots() {
        let current = PathBuf::from(r"C:\Game\PandemoniumLoader.log");
        for (input, expected) in [
            ("c:/game/PANDEMONIUMLOADER.LOG", r"C:\Game\PandemoniumLoader.log"),
            ("c:/game/PANDEMONIUMLOADER.LOG.1", r"C:\Game\PandemoniumLoader.log.1"),
            ("C:/Game/PandemoniumLoader.log.2", r"C:\Game\PandemoniumLoader.log.2"),
            ("C:/Game/PandemoniumLoader.log.9", r"C:\Game\PandemoniumLoader.log.9"),
            ("C:/Game/PandemoniumLoader.log.003", r"C:\Game\PandemoniumLoader.log.003"),
        ] {
            let mut record = sample();
            record.log = input.to_string();
            let claim = managed_log_claim(&record.to_json(), &current)
                .unwrap()
                .unwrap();
            assert_eq!(claim.source, PathBuf::from(expected));
            let cleared = CrashRecord::parse(&claim.with_log(None).unwrap()).unwrap();
            let original_log = std::mem::take(&mut record.log);
            assert_eq!(cleared, record);
            assert!(!original_log.is_empty());
            let restored = CrashRecord::parse(
                &claim.with_log(Some(&claim.source)).unwrap(),
            )
            .unwrap();
            record.log = expected.to_string();
            assert_eq!(restored, record);
        }
    }

    #[test]
    fn managed_log_claim_does_not_capture_unrelated_or_unmanaged_names() {
        let current = PathBuf::from(r"C:\Game\PandemoniumLoader.log");
        for log in [
            "",
            r"C:\Other\PandemoniumLoader.log.1",
            r"C:\Game\other.log",
            r"C:\Game\PandemoniumLoader.log.bak",
            r"C:\Game\PandemoniumLoader.log.0",
            r"C:\Game\PandemoniumLoader.log.01",
            r"C:\Game\PandemoniumLoader.log.2.extra",
        ] {
            let mut record = sample();
            record.log = log.to_string();
            assert!(managed_log_claim(&record.to_json(), &current)
                .unwrap()
                .is_none());
        }
    }

    #[test]
    fn managed_log_claim_rejects_malformed_input_without_changing_public_parser() {
        let current = PathBuf::from(r"C:\Game\PandemoniumLoader.log");
        for text in [
            "",
            "{",
            "[]",
            "{}",
            r#"{"time":1,"code":2,"log":false}"#,
            r#"{"time":1,"code":2,"log":null}"#,
            r#"{"time":1,"code":4294967296,"log":"x"}"#,
        ] {
            assert!(managed_log_claim(text, &current).is_err());
        }
        assert!(managed_log_claim(r#"{"time":1,"code":2}"#, &current)
            .unwrap()
            .is_none());
    }

    #[test]
    fn record_log_follows_rotation_renames() {
        let original = PathBuf::from(r"C:\Game\PandemoniumLoader.log");
        let first = PathBuf::from(r"C:\Game\PandemoniumLoader.log.1");
        let second = PathBuf::from(r"C:\Game\PandemoniumLoader.log.2");
        let mut record = sample();
        record.log = original.to_string_lossy().into_owned();
        let json = record.to_json();

        let moved =
            retarget_record_log(&json, &[(original.clone(), first.clone())], &[]).unwrap();
        let parsed = CrashRecord::parse(&moved).unwrap();
        assert_eq!(parsed.log, first.to_string_lossy());
        assert_eq!(parsed.detail, record.detail);
        assert_eq!(parsed.mod_id, record.mod_id);
        assert!(!parsed.acknowledged);

        // A second relaunch shifts `.1` to `.2` and leaves the crash record
        // attached to the same session file.
        let moved_again =
            retarget_record_log(&moved, &[(first.clone(), second.clone())], &[]).unwrap();
        let parsed = CrashRecord::parse(&moved_again).unwrap();
        assert_eq!(parsed.log, second.to_string_lossy());

        // When bounded retention later drops `.2` and reuses that name for a
        // newer session, the record must not claim the unrelated file.
        let dropped = retarget_record_log(
            &moved_again,
            &[(first.clone(), second.clone())],
            std::slice::from_ref(&second),
        )
        .unwrap();
        let parsed = CrashRecord::parse(&dropped).unwrap();
        assert_eq!(parsed.log, "");

        // Forward slashes and case differences still identify the same file.
        let transformed = original.to_string_lossy().replace('\\', "/").to_uppercase();
        record.log = transformed;
        let json = record.to_json();
        let moved =
            retarget_record_log(&json, &[(original, first.clone())], &[]).unwrap();
        assert_eq!(CrashRecord::parse(&moved).unwrap().log, first.to_string_lossy());

        // Unrelated records, non-records and no-op renames stay unchanged.
        assert_eq!(
            retarget_record_log(
                &json,
                &[(PathBuf::from("/other.log"), first)],
                &[PathBuf::from("/stale.log")]
            ),
            None
        );
        assert_eq!(retarget_record_log("nope", &[], &[]), None);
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

    #[test]
    fn startup_mode_shift_is_one_boot_and_no_lua_wins() {
        assert_eq!(startup_mode(false, false), StartupMode::Normal);
        assert_eq!(startup_mode(true, false), StartupMode::ShiftSafeMode);
        assert_eq!(startup_mode(false, true), StartupMode::NoLuaSwitch);
        assert_eq!(startup_mode(true, true), StartupMode::NoLuaSwitch);
        assert!(StartupMode::Normal.mods_enabled());
        assert!(!StartupMode::ShiftSafeMode.mods_enabled());
        assert!(!StartupMode::NoLuaSwitch.mods_enabled());
        assert!(StartupMode::ShiftSafeMode.safe_mode_triggered());
        assert!(!StartupMode::Normal.safe_mode_triggered());
        // The shortcut is sampled once: the next launch without Shift is normal.
        let first = startup_mode(true, false);
        assert_eq!(first, StartupMode::ShiftSafeMode);
        let next = startup_mode(false, false);
        assert_eq!(next, StartupMode::Normal);
        assert!(next.mods_enabled());
    }

    #[test]
    fn session_safe_mode_flag_is_independent_of_no_mods() {
        set_session_safe_mode(false);
        set_session_no_mods(false);
        assert!(!session_safe_mode());
        set_session_safe_mode(true);
        assert!(session_safe_mode());
        assert!(!session_no_mods());
        set_session_no_mods(true);
        assert!(session_no_mods());
        set_session_safe_mode(false);
        assert!(!session_safe_mode());
        assert!(session_no_mods());
        set_session_no_mods(false);
    }
}
