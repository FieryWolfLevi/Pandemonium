//! `PandemoniumLoader.dll` - milestone M1: automatic offsets with caching.
//!
//! Loaded by the `version.dll` proxy.  `DllMain` only disables thread
//! notifications and spawns a worker thread; everything below runs on that
//! worker, never under the loader lock.
//!
//! The worker:
//!
//! 1. locates the host executable, derives `GAME_ROOT` and the loader folder
//!    (`Binaries/Win64/PandemoniumLoader`, resolved from this DLL's module
//!    path), creates its directories and writes `cache/fsindex.txt` so the Lua
//!    loader never has to spawn `cmd.exe` for listings or `mkdir`;
//! 2. hashes the executable on disk (`sha256`) and looks for
//!    `cache/offsets.json` written by an earlier run;
//! 3. on a matching key validates the cached RVAs against the live module
//!    (guarded `VirtualQuery` reads only) and reuses them when they hold;
//! 4. otherwise scans the executable file on disk with `pndm-scan` and
//!    rewrites the cache.  Scanning the file (not process memory) keeps RVAs
//!    identical while ignoring inline hooks other tools may install;
//! 5. self-calibrates the `FUObjectArray` layout from the live object array
//!    (see [`pndm_scan::layout`]) on both cache hits and fresh scans, and
//!    records it in `offsets.json`;
//! 6. writes the outcome (cache hit/rescan, every symbol RVA, the detected
//!    layout and a one-off hex dump of `GUObjectArray`, validation results,
//!    timings, total time) to `PandemoniumLoader.log` in the loader folder;
//!    the previous two sessions are kept as `PandemoniumLoader.log.1` and
//!    `PandemoniumLoader.log.2`.
//!
//! `panic = "unwind"` is set for the release profile so the timer and key
//! callback boundaries can isolate a mod panic with `catch_unwind`; this code
//! itself still avoids panics: every fallible step logs and returns, leaving
//! the game untouched.

#![cfg(windows)]
#![allow(non_snake_case)]

mod boot_sampling;
mod crash;
mod guard;
pub mod index;
mod live;
mod m4;
mod m5;
mod m6;
mod native_plugins;

use std::ffi::c_void;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use pndm_hook::detour;
use pndm_scan::layout::{self, Detection};
use pndm_scan::pe::Section;
use pndm_scan::{read_module_pe, winmem, FileImage, GUObjectArrayLayout, Offsets, SYMBOLS};
use pndm_ue::{
    calibrate_layouts_with, call_function, flags_mark_template, function_param_info,
    is_class_meta_class_name, retry_until, CalibrationError, CalibrationProgress,
    CalibrationTargets, EngineNameSource, EngineOps, ExpectedNames, FNameLayout, FNameValue,
    FunctionInfo, Layouts, NameCache, ObjPtr, ObjectArray, Reflection, RetryPolicy, SlotSnapshot,
    TextBridge, Value, FNAME_ADD, FNAME_FIND,
};

use live::LiveEngine;
use pndm_common::LoaderPaths;

pub use m4::{hook, hook_native_path, notify_on_new_object_path, unhook, unhook_native};
pub use pndm_ue::{NativeHookId, NotifyId};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use windows_sys::core::BOOL;
use windows_sys::Win32::Foundation::{HMODULE, SYSTEMTIME};
use windows_sys::Win32::System::LibraryLoader::{DisableThreadLibraryCalls, GetModuleHandleW};
use windows_sys::Win32::System::SystemInformation::GetLocalTime;
use windows_sys::Win32::System::SystemServices::DLL_PROCESS_ATTACH;
use windows_sys::Win32::System::Threading::{CreateThread, GetCurrentProcessId};

/// How long to wait for the engine to publish its object array / allocator.
const ENGINE_WAIT: Duration = Duration::from_secs(30);
/// How long to poll for a plausible `FUObjectArray` layout (engine init).
const LAYOUT_WAIT: Duration = Duration::from_secs(20);
const ENGINE_POLL: Duration = Duration::from_millis(250);

/// M2 self-test: wait for this many live objects (or [`M2_WAIT`]) before
/// naming everything and running the sample lookups.
const M2_OBJECT_THRESHOLD: u32 = 20_000;
const M2_WAIT: Duration = Duration::from_secs(40);

/// M2b: whole self-test budget, per-calibration-stage budget, and the bounds
/// used by the bounded property/function dumps.
const M2B_BUDGET: Duration = Duration::from_secs(120);
const M2B_STAGE_BUDGET: Duration = Duration::from_secs(5);
const M2B_MAX_PROPERTIES: usize = 512;
const M2B_MAX_FUNCTIONS: usize = 20;

/// M2b: expected reflection `FName`s can lag behind the first engine tick.
/// Retry only the "missing expected FName(s)" failure, once a second for up
/// to two minutes, and log at most one progress line per ten seconds.
const FNAME_RETRY_INTERVAL: Duration = Duration::from_secs(1);
const FNAME_RETRY_WINDOW: Duration = Duration::from_secs(120);
const FNAME_RETRY_LOG: Duration = Duration::from_secs(10);
/// How long to wait for the first detoured `GameEngine_Tick` before letting
/// the FName retry loop handle a still-initialising engine.
const ENGINE_TICK_WAIT: Duration = Duration::from_secs(30);
const ENGINE_TICK_POLL: Duration = Duration::from_millis(10);

/// M3: how long to wait for the title widget, the overall self-test budget and
/// the channel poll interval while the worker waits for the game thread.
const M3_TITLE_WAIT: Duration = Duration::from_secs(120);
/// After this long without `WB_Title_C`, fall back to any live `UTextBlock`.
const M3_TITLE_FALLBACK_WAIT: Duration = Duration::from_secs(20);
const M3_BUDGET: Duration = Duration::from_secs(150);
const M3_POLL: Duration = Duration::from_millis(250);
/// Text written into the title screen's `Version` label.
const M3_TITLE_TEXT: &str = "Pandemonium native runtime";
/// Fallback target: `/Script/UMG.TextBlock` instances.
const M3_TEXT_BLOCK_CLASS: &str = "TextBlock";
const M3_TEXT_BLOCK_PATH: &str = "/Script/UMG.TextBlock";

/// Result of the M2b calibration, reused by M3 so the layouts are calibrated
/// exactly once.
#[derive(Debug, Clone, Copy)]
struct CalibratedContext {
    layouts: Layouts,
    fname_layout: FNameLayout,
    name_index_limit: u32,
}

/// Symbols that must point into an executable section.
const FUNCTION_SYMBOLS: &[&str] = &[
    "FName_ToString",
    "FName_ctor_wchar",
    "StaticConstructObject_Internal",
    "FUObjectHashTables_Get",
    "GameEngine_Tick",
    "ProcessEvent",
    "ProcessInternal",
    "ProcessLocalScriptFunction",
];

// ---------------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------------

/// Run log at `<loader>/PandemoniumLoader.log`, with the previous two
/// sessions kept as `.log.1` and `.log.2` (rotation runs before the new log
/// is opened).  A missing/unwritable log, failed rotation or failed open never
/// stops the loader (and never panics); rotation never truncates the current
/// log before its final rename succeeds, though completed backup moves remain in
/// place after a later failure.
///
/// The file is opened exactly once through `crash::init_log`: the process
/// keeps startup ownership for its entire crash-reporting lifetime (including
/// after this worker/run returns), while the same ownership serializes the
/// safe-start `last.json`/`streak.json` update and acknowledgement. A single
/// `FILE_APPEND_DATA` handle is shared with the crash handler. Every line is
/// formatted under a spinlock and appended with one `WriteFile`, so two
/// threads can no longer clobber each other's lines.
struct Log {
    enabled: bool,
    layout_dumped: bool,
    object_dumps_done: bool,
}

impl Log {
    fn open(path: &Path) -> Self {
        Self {
            enabled: crash::init_log(path),
            layout_dumped: false,
            object_dumps_done: false,
        }
    }

    fn line(&mut self, text: &str) {
        if !self.enabled {
            return;
        }
        crash::write_line(text);
    }

    /// `[PandemoniumLoader] <text>`
    fn log(&mut self, text: &str) {
        self.line(&format!("[PandemoniumLoader] {text}"));
    }

    /// Log one 16-bytes-per-line dump of `GUObjectArray`, at most once per run.
    fn hex_dump_once(&mut self, base: usize, bytes: &[u8]) {
        if self.layout_dumped {
            return;
        }
        self.layout_dumped = true;
        self.log(&format!(
            "layout: GUObjectArray dump at {base:#x} (0x{:x} bytes):",
            bytes.len()
        ));
        for line in layout::format_hex_dump(base, bytes).lines() {
            self.line(&format!("[PandemoniumLoader]   {line}"));
        }
    }

    /// Dump the object-array memory that explains a detection result, at most
    /// once per run (whether the first attempt succeeds or times out).
    ///
    /// `objects_offset` is the winning layout's offset on success; on failure
    /// it is `None` and the first plausible header pointer is used instead.
    fn object_dumps_once(
        &mut self,
        header: &[u8; layout::HEADER_LEN],
        objects_offset: Option<usize>,
    ) {
        if self.object_dumps_done {
            return;
        }
        self.object_dumps_done = true;

        let objects = objects_offset
            .and_then(|offset| header_pointer(header, offset))
            .or_else(|| diagnostic_objects_pointer(header));
        let Some(objects) = objects else {
            self.log("diagnostics: no aligned Objects pointer in GUObjectArray header");
            return;
        };

        self.log(&format!("diagnostics: Objects table at {objects:#x}"));
        dump_guarded(
            self,
            "Objects[0..4]",
            objects,
            4 * core::mem::size_of::<usize>(),
        );

        let Some(chunk0) = winmem::read_ptr(objects) else {
            self.log(&format!(
                "diagnostics: Objects[0] at {objects:#x} is unreadable"
            ));
            return;
        };
        dump_guarded(self, "chunk 0", chunk0, 0x60);

        for (stride, object_offset) in layout::ITEM_LAYOUTS {
            let Some(item1) = chunk0
                .checked_add(stride as usize)
                .and_then(|addr| addr.checked_add(object_offset as usize))
            else {
                continue;
            };
            let Some(object) = winmem::read_ptr(item1) else {
                self.log(&format!(
                    "diagnostics: item 1 (stride {stride:#x}, object +{object_offset:#x}) at {item1:#x} is unreadable"
                ));
                continue;
            };
            if object == 0 {
                self.log(&format!(
                    "diagnostics: item 1 (stride {stride:#x}, object +{object_offset:#x}) is null"
                ));
                continue;
            }
            dump_guarded(
                self,
                &format!("item 1 object (stride {stride:#x}, +{object_offset:#x})"),
                object,
                0x40,
            );
        }
    }
}

fn header_pointer(header: &[u8; layout::HEADER_LEN], offset: usize) -> Option<usize> {
    let bytes = header.get(offset..offset + 8)?;
    let value = u64::from_le_bytes(bytes.try_into().ok()?);
    usize::try_from(value).ok()
}

/// First aligned `Objects` pointer in the header whose chunk table is readable;
/// falls back to the first aligned pointer if none is fully readable.
fn diagnostic_objects_pointer(header: &[u8; layout::HEADER_LEN]) -> Option<usize> {
    let mut fallback = None;
    for offset in (0..=layout::MAX_OBJECTS_OFFSET).step_by(8) {
        let Some(objects) = header_pointer(header, offset) else {
            continue;
        };
        if !is_aligned_pointer(objects) {
            continue;
        }
        fallback.get_or_insert(objects);
        let Some(chunk0) = winmem::read_ptr(objects) else {
            continue;
        };
        if is_aligned_pointer(chunk0) && winmem::read_ptr(chunk0).is_some() {
            return Some(objects);
        }
    }
    fallback
}

/// Guarded 16-bytes-per-line dump; logs an unreadable marker instead of data.
fn dump_guarded(log: &mut Log, label: &str, addr: usize, len: usize) {
    let mut bytes = vec![0u8; len];
    if !winmem::copy_into(&mut bytes, addr) {
        log.log(&format!("diagnostics: {label} at {addr:#x} is unreadable"));
        return;
    }
    log.log(&format!(
        "diagnostics: {label} at {addr:#x} (0x{len:x} bytes):"
    ));
    for line in layout::format_hex_dump(addr, &bytes).lines() {
        log.line(&format!("[PandemoniumLoader]   {line}"));
    }
}

fn millis(duration: Duration) -> String {
    format!("{:.1}ms", duration.as_secs_f64() * 1000.0)
}

fn short_hash(hash: &str) -> &str {
    hash.get(..12).unwrap_or(hash)
}

// ---------------------------------------------------------------------------
// Module / path helpers
// ---------------------------------------------------------------------------

fn local_timestamp() -> String {
    let mut now = SYSTEMTIME::default();
    unsafe { GetLocalTime(&mut now) };
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond
    )
}

/// `<root>/<Project>/Binaries/Win64/<exe>` -> `<root>`.
fn game_root(exe_path: &Path) -> Option<PathBuf> {
    let win64 = exe_path.parent()?; // .../Binaries/Win64
    let binaries = win64.parent()?; // .../Binaries
    let project = binaries.parent()?; // .../<Project>
    let root = project.parent()?; // .../<root>
    Some(root.to_path_buf())
}

/// Stream the executable through SHA-256 (it is ~150 MB; do not hold it).
fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Cache
// ---------------------------------------------------------------------------

/// `offsets.json` = `pndm-scan` [`Offsets`] flattened, plus `loader_version`.
#[derive(Debug, Serialize, Deserialize)]
struct CacheFile {
    #[serde(flatten)]
    offsets: Offsets,
    loader_version: String,
}

fn read_cache(path: &Path) -> Result<CacheFile, String> {
    let text = fs::read_to_string(path).map_err(|e| e.to_string())?;
    serde_json::from_str(&text).map_err(|e| e.to_string())
}

fn write_cache(path: &Path, offsets: &Offsets, log: &mut Log) {
    let cache = CacheFile {
        offsets: offsets.clone(),
        loader_version: pndm_common::loader_version().to_string(),
    };
    let mut text = match serde_json::to_string_pretty(&cache) {
        Ok(text) => text,
        Err(err) => {
            log.log(&format!("cache: cannot serialize offsets: {err}"));
            return;
        }
    };
    text.push('\n');

    // Write through a temporary file so a crash mid-write cannot leave a
    // half-written cache behind.
    let tmp = path.with_extension("json.tmp");
    let result = fs::write(&tmp, text.as_bytes()).and_then(|_| fs::rename(&tmp, path));
    match result {
        Ok(()) => log.log(&format!("cache: wrote {}", path.display())),
        Err(err) => {
            let _ = fs::remove_file(&tmp);
            log.log(&format!("cache: cannot write {}: {err}", path.display()));
        }
    }
}

// ---------------------------------------------------------------------------
// Validation of cached RVAs
// ---------------------------------------------------------------------------

fn rva_of(offsets: &Offsets, name: &str) -> Result<u32, String> {
    offsets
        .rva(name)
        .ok_or_else(|| format!("cache has no {name} RVA"))
}

fn module_addr(base: usize, rva: u32) -> Result<usize, String> {
    base.checked_add(rva as usize)
        .ok_or_else(|| format!("RVA {rva:#x} overflows the address space"))
}

/// Is `va` inside one of the module's executable sections?
fn in_executable_section(sections: &[Section], base: usize, va: usize) -> bool {
    let Some(rva) = va
        .checked_sub(base)
        .and_then(|offset| u32::try_from(offset).ok())
    else {
        return false;
    };
    sections
        .iter()
        .any(|section| section.is_executable() && section.contains_rva(rva))
}

fn is_aligned_pointer(value: usize) -> bool {
    value != 0 && value % core::mem::align_of::<usize>() == 0
}

/// Quick sanity check of offsets against the live module.
///
/// Every read goes through [`pndm_scan::winmem`], which checks committed,
/// readable pages with `VirtualQuery` first.  The `FUObjectArray` layout is
/// re-calibrated from memory (not assumed) and returned on success.
///
/// Runs on cache hits **and** fresh scans: the engine may still be initialising
/// when the loader starts, so calibration polls for up to [`LAYOUT_WAIT`].
fn validate_module(
    base: usize,
    size_of_image: usize,
    sections: &[Section],
    offsets: &Offsets,
    log: &mut Log,
) -> Result<Detection, String> {
    if sections.iter().all(|section| !section.is_executable()) {
        return Err("module has no executable section".into());
    }

    // --- GUObjectArray / FUObjectArray -------------------------------------
    let gu = module_addr(base, rva_of(offsets, "GUObjectArray")?)?;
    let detection = poll_layout(gu, log)?;
    let layout = detection.layout;

    log.log(&format!(
        "layout: objects_offset={:#x} num_elements_offset={:#x} max_elements_offset={:#x} num_chunks_offset={:#x} max_chunks_offset={:#x} item_size={:#x} object_offset={:#x} chunk_size={}",
        layout.objects_offset,
        layout.num_elements_offset,
        layout.max_elements_offset,
        layout.num_chunks_offset,
        layout.max_chunks_offset,
        layout.item_size,
        layout.object_offset,
        layout.chunk_size
    ));
    log.log(&format!(
        "validation GUObjectArray: ok (NumElements={}, MaxElements={}, NumChunks={}, MaxChunks={}, item_size={:#x}, object_offset={:#x})",
        detection.num_elements,
        detection.max_elements,
        detection.num_chunks,
        detection.max_chunks,
        layout.item_size,
        layout.object_offset
    ));
    log_objects(log, gu, &detection);

    // --- script VM / native entry points -----------------------------------
    let gnatives = module_addr(base, rva_of(offsets, "GNatives")?)?;
    let handler0 = winmem::read_ptr(gnatives)
        .ok_or_else(|| format!("cannot read GNatives[0] at {gnatives:#x}"))?;
    if !in_executable_section(sections, base, handler0) {
        return Err(format!(
            "GNatives[0] = {handler0:#x} is not inside an executable section"
        ));
    }
    log.log(&format!("validation GNatives[0]: ok ({handler0:#x})"));

    for name in FUNCTION_SYMBOLS {
        let rva = rva_of(offsets, name)?;
        let addr = module_addr(base, rva)?;
        if !in_executable_section(sections, base, addr) {
            return Err(format!(
                "{name} RVA {rva:#x} is not inside an executable section"
            ));
        }
        if winmem::read_u8(addr).is_none() {
            return Err(format!("{name} at {addr:#x} is unreadable"));
        }
    }
    log.log(&format!(
        "validation functions: ok ({} symbols in executable sections)",
        FUNCTION_SYMBOLS.len()
    ));

    // --- GMalloc -----------------------------------------------------------
    let gmalloc = module_addr(base, rva_of(offsets, "GMalloc")?)?;
    let deadline = Instant::now() + ENGINE_WAIT;
    let allocator = loop {
        let Some(value) = winmem::read_ptr(gmalloc) else {
            return Err(format!("cannot read GMalloc at {gmalloc:#x}"));
        };
        if value != 0 {
            break value;
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "GMalloc is still null after {}s",
                ENGINE_WAIT.as_secs()
            ));
        }
        thread::sleep(ENGINE_POLL);
    };
    if !is_aligned_pointer(allocator) {
        return Err(format!(
            "GMalloc is not an aligned pointer ({allocator:#x})"
        ));
    }
    let vtable = winmem::read_ptr(allocator)
        .ok_or_else(|| format!("cannot read GMalloc vtable at {allocator:#x}"))?;
    if vtable == 0 || vtable < base || vtable - base >= size_of_image {
        return Err(format!(
            "GMalloc vtable {vtable:#x} does not point into the module"
        ));
    }
    if !winmem::is_readable(vtable, core::mem::size_of::<usize>()) {
        return Err(format!("GMalloc vtable at {vtable:#x} is unreadable"));
    }
    log.log(&format!(
        "validation GMalloc: ok (allocator={allocator:#x}, vtable={vtable:#x})"
    ));

    Ok(detection)
}

/// Poll for a plausible, self-calibrated `FUObjectArray` layout.
///
/// Every attempt snapshots the first [`layout::HEADER_LEN`] bytes of
/// `GUObjectArray` with guarded reads and runs [`layout::detect_in`].  The
/// successful snapshot (or the last one before the timeout) is hex-dumped once.
fn poll_layout(gu: usize, log: &mut Log) -> Result<Detection, String> {
    let memory = winmem::ProcessMemory;
    let deadline = Instant::now() + LAYOUT_WAIT;
    // Assigned on every path that does not return, before it is read.
    let mut last_error: String;
    let mut last_header: Option<[u8; layout::HEADER_LEN]> = None;

    loop {
        let header = layout::snapshot_header(&memory, gu);
        match header {
            Some(header) => {
                last_header = Some(header);
                match layout::detect_in(&memory, gu, &header) {
                    Ok(detection) => {
                        log.hex_dump_once(gu, &header);
                        log.object_dumps_once(
                            &header,
                            Some(detection.layout.objects_offset as usize),
                        );
                        return Ok(detection);
                    }
                    Err(err) => last_error = err,
                }
            }
            None => {
                last_error = format!("cannot read first 0x80 bytes at GUObjectArray {gu:#x}");
            }
        }

        if Instant::now() >= deadline {
            if let Some(header) = last_header.as_ref() {
                log.hex_dump_once(gu, header);
                log.object_dumps_once(header, None);
            }
            return Err(format!(
                "no plausible FUObjectArray layout after {}s ({last_error})",
                LAYOUT_WAIT.as_secs()
            ));
        }
        thread::sleep(ENGINE_POLL);
    }
}

// ---------------------------------------------------------------------------
// Object inspection (diagnostic)
// ---------------------------------------------------------------------------

/// Guarded `FUObjectItem::Object` lookup for element `index`.
fn object_at(objects: usize, item_size: u32, object_offset: u32, index: u32) -> Option<usize> {
    let chunk_index = (index / layout::CHUNK_SIZE) as usize;
    let chunk = winmem::read_ptr(objects.checked_add(chunk_index.checked_mul(8)?)?)?;
    if chunk == 0 {
        return None;
    }
    let within = (index % layout::CHUNK_SIZE) as usize;
    let item = chunk.checked_add(within.checked_mul(item_size as usize)?)?;
    let object = winmem::read_ptr(item.checked_add(object_offset as usize)?)?;
    (object != 0).then_some(object)
}

fn hex(value: Option<u64>) -> String {
    value.map_or_else(|| "?".to_string(), |value| format!("{value:#x}"))
}

fn integer(value: Option<i32>) -> String {
    value.map_or_else(|| "?".to_string(), |value| value.to_string())
}

/// Upper bound for `FName::ComparisonIndex` passed to `FName::ToString`.
///
/// Requirement: `max_live_object_name_index * 4 + 65536`.  A corrupt field or
/// stale object can therefore never hand an arbitrary integer to the engine.
fn name_index_limit(array: &ObjectArray<'_, winmem::ProcessMemory>) -> u32 {
    let mut max = 0u32;
    let count = array.count();
    let mut batch = [SlotSnapshot::default(); 128];
    let mut index = 0u32;
    while index < count {
        let read = array.read_slot_snapshots(index, &mut batch);
        if read > 0 {
            for slot in &batch[..read] {
                if let Some(object) = slot.object {
                    if let Some((comparison_index, _)) = array.name_key(object) {
                        max = max.max(comparison_index);
                    }
                }
            }
            index = index.saturating_add(read as u32);
        } else {
            if let Some(object) = array.get(index) {
                if let Some((comparison_index, _)) = array.name_key(object) {
                    max = max.max(comparison_index);
                }
            }
            index = index.saturating_add(1);
        }
    }
    max.saturating_mul(4).saturating_add(65_536)
}

/// Raw `NamePrivate` words of `object`: `+0x18`, `+0x1C`, `+0x20`.
fn name_words(array: &ObjectArray<'_, winmem::ProcessMemory>, object: ObjPtr) -> Option<[u32; 3]> {
    let offset = array.uobject_layout().name;
    let read = |delta: u32| array.read_u32_field(object, offset.checked_add(delta)?);
    Some([read(0)?, read(4)?, read(8)?])
}

/// Pick the `FName` layout whose constructor output matches `NamePrivate`.
///
/// * 8-byte `{ComparisonIndex, Number}`: words `[0]`/`[1]` match `NamePrivate`.
/// * 12-byte `{DisplayIndex, ComparisonIndex, Number}`: words `[1]`/`[2]`
///   match `NamePrivate` (the live object still stores comparison index first).
fn detect_fname_layout(probe: [u32; 3], live: &[u32; 3]) -> Option<FNameLayout> {
    let two = probe[0] == live[0] && probe[1] == live[1];
    let three = probe[1] == live[0] && probe[2] == live[1];
    match (two, three) {
        (true, _) => Some(FNameLayout::TwoFields),
        (false, true) => Some(FNameLayout::ThreeFields),
        _ => None,
    }
}

/// Log `InternalIndex`, `ObjectFlags`, `ClassPrivate`, `Name` and `OuterPrivate`
/// for objects 1..5 right after calibration.
///
/// Every field is read through [`winmem`]; an unavailable field logs `?`.  The
/// `UObject` offsets are the [`layout::UObjectLayout`] defaults and get
/// calibrated in M2.
fn log_objects(log: &mut Log, gu: usize, detection: &Detection) {
    let layout = detection.layout;
    let uobject = layout::UObjectLayout::default();
    log.log(&format!(
        "UObject: offsets vtable={:#x} flags={:#x} index={:#x} class={:#x} name={:#x} outer={:#x}",
        uobject.vtable, uobject.flags, uobject.index, uobject.class, uobject.name, uobject.outer
    ));

    let Some(objects) = gu
        .checked_add(layout.objects_offset as usize)
        .and_then(winmem::read_ptr)
    else {
        log.log("objects: cannot read the Objects pointer");
        return;
    };

    for index in 1..=5u32 {
        if index >= detection.num_elements {
            break;
        }
        let Some(object) = object_at(objects, layout.item_size, layout.object_offset, index) else {
            log.log(&format!("object[{index}]: null or unreadable"));
            continue;
        };
        let field = |offset: u32| object.checked_add(offset as usize);
        let flags = field(uobject.flags)
            .and_then(winmem::read_u32)
            .map(u64::from);
        let internal_index = field(uobject.index).and_then(winmem::read_i32);
        let class = field(uobject.class).and_then(winmem::read_ptr);
        let name = field(uobject.name)
            .and_then(winmem::read_u32)
            .map(u64::from);
        let number = uobject
            .name
            .checked_add(4)
            .and_then(field)
            .and_then(winmem::read_u32)
            .map(u64::from);
        let outer = field(uobject.outer).and_then(winmem::read_ptr);
        log.log(&format!(
            "object[{index}] at {object:#x}: InternalIndex={} ObjectFlags={} ClassPrivate={} FName={{ComparisonIndex={}, Number={}}} OuterPrivate={}",
            integer(internal_index),
            hex(flags),
            hex(class.map(|value| value as u64)),
            hex(name),
            hex(number),
            hex(outer.map(|value| value as u64))
        ));
    }
}

// ---------------------------------------------------------------------------
// M2 read-only reflection self-test
// ---------------------------------------------------------------------------

/// Read-only M2a check, run on our worker thread after validation.
///
/// It waits for the engine to publish more than [`M2_OBJECT_THRESHOLD`] objects
/// (up to [`M2_WAIT`]), then:
///
/// * logs the object count and objects 0..10 with their class and path;
/// * names every live object, logging the elapsed time and distinct class
///   count;
/// * looks up the four sample paths and counts `WB_Title_C` instances.
///
/// It only reads game memory, except for `FName::ToString`'s own `FString`
/// allocation which is freed again immediately.  Any failure returns `Err` and
/// the caller logs it and stops the self-test; the game keeps running.
fn m2_self_test(
    module_base: usize,
    offsets: &Offsets,
    layout: GUObjectArrayLayout,
    log: &mut Log,
) -> Result<(), String> {
    use std::collections::HashSet;

    log.log("M2 self-test: start");
    let gu_rva = offsets
        .rva("GUObjectArray")
        .ok_or_else(|| "cache has no GUObjectArray RVA".to_string())?;
    let gu = module_base
        .checked_add(gu_rva as usize)
        .ok_or_else(|| "GUObjectArray address overflows".to_string())?;
    let source = EngineNameSource::new(module_base, offsets)?;

    let memory = winmem::ProcessMemory;
    let array = ObjectArray::new(&memory, gu, layout);
    let mut reflection = Reflection::new(array, source);

    let started = Instant::now();
    let deadline = started + M2_WAIT;
    loop {
        let count = reflection.count();
        if count > M2_OBJECT_THRESHOLD {
            log.log(&format!(
                "M2 self-test: object count = {count} (waited {})",
                millis(started.elapsed())
            ));
            break;
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "only {count} objects after {}s (threshold {M2_OBJECT_THRESHOLD})",
                M2_WAIT.as_secs()
            ));
        }
        thread::sleep(ENGINE_POLL);
    }

    // Derive the ToString bound from the now-populated object array.
    let limit = name_index_limit(reflection.array());
    reflection
        .names_mut()
        .source_mut()
        .set_name_index_limit(limit);
    log.log(&format!("M2 self-test: FName index limit {limit}"));

    let count = reflection.count();
    for index in 0..10u32 {
        if index >= count {
            break;
        }
        let Some(object) = reflection.get(index) else {
            log.log(&format!("M2 object[{index}]: null"));
            continue;
        };
        let name = reflection
            .name(object)
            .ok_or_else(|| format!("object[{index}] at {object}: name failed"))?;
        let class = reflection
            .class_name(object)
            .ok_or_else(|| format!("object[{index}] at {object}: class name failed"))?;
        let path = reflection
            .path_name(object)
            .ok_or_else(|| format!("object[{index}] at {object}: path failed"))?;
        log.log(&format!(
            "M2 object[{index}] {object}: name={name} class={class} path={path}"
        ));
    }

    let naming_started = Instant::now();
    let mut named = 0u64;
    let mut distinct_classes = HashSet::new();
    for index in 0..count {
        let Some(object) = reflection.get(index) else {
            continue;
        };
        reflection
            .name(object)
            .ok_or_else(|| format!("name failed for object[{index}] at {object}"))?;
        let class = reflection
            .class_name(object)
            .ok_or_else(|| format!("class name failed for object[{index}] at {object}"))?;
        distinct_classes.insert(class);
        named += 1;
    }
    log.log(&format!(
        "M2 self-test: named {named} objects in {} ({} distinct class names)",
        millis(naming_started.elapsed()),
        distinct_classes.len()
    ));

    const PATHS: [&str; 4] = [
        "/Script/CoreUObject.Object",
        "/Script/Engine.Actor",
        "/Script/Engine.GameEngine",
        "/Game/Bacchus/Art/UI/Title/WB_Title.WB_Title_C",
    ];
    for path in PATHS {
        match reflection.find_object_by_path(path) {
            Some(object) => {
                let full = reflection
                    .full_name(object)
                    .unwrap_or_else(|| format!("{object}"));
                log.log(&format!("M2 lookup {path}: {object} ({full})"));
            }
            None => log.log(&format!("M2 lookup {path}: not found")),
        }
    }

    let widgets = reflection.find_all_of("WB_Title_C");
    let sample = widgets
        .iter()
        .take(5)
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(", ");
    log.log(&format!(
        "M2 find_all_of(\"WB_Title_C\"): {} objects{}",
        widgets.len(),
        if sample.is_empty() {
            String::new()
        } else {
            format!(" [{sample}]")
        }
    ));

    log.log(&format!(
        "M2 self-test: done ({})",
        millis(started.elapsed())
    ));
    Ok(())
}

/// Log every field of a freshly calibrated layout set.
fn log_layouts(log: &mut Log, layouts: &Layouts) {
    log.log(&format!(
        "layout: UObject vtable={:#x} flags={:#x} index={:#x} class={:#x} name={:#x} outer={:#x}",
        layouts.uobject.vtable,
        layouts.uobject.flags,
        layouts.uobject.index,
        layouts.uobject.class,
        layouts.uobject.name,
        layouts.uobject.outer
    ));
    log.log(&format!("layout: UField next={:#x}", layouts.ufield.next));
    log.log(&format!(
        "layout: UStruct super_struct={:#x} children={:#x} child_properties={:#x} properties_size={:#x} property_link={:#x}",
        layouts.ustruct.super_struct,
        layouts.ustruct.children,
        layouts.ustruct.child_properties,
        layouts.ustruct.properties_size,
        layouts.ustruct.property_link
    ));
    log.log(&format!(
        "layout: FField class_private={:#x} owner={:#x} next={:#x} name={:#x} flags={:#x}",
        layouts.ffield.class_private,
        layouts.ffield.owner,
        layouts.ffield.next,
        layouts.ffield.name,
        layouts.ffield.flags
    ));
    log.log(&format!(
        "layout: FFieldClass name={:#x}",
        layouts.ffield_class.name
    ));
    log.log(&format!(
        "layout: FProperty array_dim={:#x} element_size={:#x} offset_internal={:#x} flags={:#x} link_next={:#x}",
        layouts.fproperty.array_dim,
        layouts.fproperty.element_size,
        layouts.fproperty.offset_internal,
        layouts.fproperty.property_flags,
        layouts.fproperty.link_next
    ));
    log.log(&format!(
        "layout: FBoolProperty field_size={:#x} byte_offset={:#x} byte_mask={:#x} field_mask={:#x}; FStructProperty struct={:#x}; FArrayProperty inner={:#x}",
        layouts.fproperty.bool_field_size,
        layouts.fproperty.bool_byte_offset,
        layouts.fproperty.bool_byte_mask,
        layouts.fproperty.bool_field_mask,
        layouts.fproperty.struct_property_struct,
        layouts.fproperty.array_inner
    ));
    log.log(&format!(
        "layout: UFunction function_flags={:#x} num_parms={:#x} parms_size={:#x} return_value_offset={:#x} func={:#x}",
        layouts.ufunction.function_flags,
        layouts.ufunction.num_parms,
        layouts.ufunction.parms_size,
        layouts.ufunction.return_value_offset,
        layouts.ufunction.func
    ));
}

/// Dump the own (non-inherited) properties of `class`: name, property class,
/// offset, element size and array dimension.  Bounded by
/// [`M2B_MAX_PROPERTIES`].
fn dump_class_properties<S: pndm_ue::NameSource>(
    reflection: &mut Reflection<'_, winmem::ProcessMemory, S>,
    class: pndm_ue::ObjPtr,
    label: &str,
    log: &mut Log,
) -> Result<usize, String> {
    let properties = reflection.own_properties(class);
    let class_name = reflection.name(class).unwrap_or_else(|| "?".to_string());
    log.log(&format!(
        "{label}: class={class_name} at {class}, {} own properties",
        properties.len()
    ));
    let shown = properties.len().min(M2B_MAX_PROPERTIES);
    for property in properties.iter().take(shown) {
        log.log(&format!(
            "M2b {label} property name={} class={} offset={:#x} element_size={} array_dim={}",
            property.name,
            property.kind,
            property.offset,
            property.element_size,
            property.array_dim
        ));
    }
    if shown < properties.len() {
        log.log(&format!(
            "M2b {label}: {} further properties omitted",
            properties.len() - shown
        ));
    }
    Ok(properties.len())
}

/// List the first [`M2B_MAX_FUNCTIONS`] own functions of `class` with their
/// `UFunction` header values.
fn log_class_functions<S: pndm_ue::NameSource>(
    reflection: &mut Reflection<'_, winmem::ProcessMemory, S>,
    class: pndm_ue::ObjPtr,
    label: &str,
    log: &mut Log,
) -> usize {
    let functions = reflection.own_functions_limited(class, M2B_MAX_FUNCTIONS);
    log.log(&format!(
        "M2b {label}: first {} own functions",
        functions.len()
    ));
    for function in &functions {
        log.log(&format!(
            "M2b {label} function name={} flags={:#x} NumParms={} ParmsSize={} ReturnValueOffset={:#x} Func={:#x} PropertiesSize={}",
            function.name,
            function.flags,
            function.num_parms,
            function.parms_size,
            function.return_value_offset,
            function.func,
            function.properties_size
        ));
    }
    functions.len()
}

/// Logs calibration stage progress so a stuck M2b test pinpoints the stage.
struct CalibrationLog<'a> {
    log: &'a mut Log,
    names: &'a mut NameCache<EngineNameSource>,
}

impl CalibrationProgress for CalibrationLog<'_> {
    fn stage_started(&mut self, stage: &str) {
        self.log.log(&format!("M2b stage start: {stage}"));
    }

    fn stage_finished(
        &mut self,
        stage: &str,
        outcome: Result<(), &CalibrationError>,
        elapsed: Duration,
    ) {
        match outcome {
            Ok(()) => self
                .log
                .log(&format!("M2b stage {stage}: ok ({})", millis(elapsed))),
            Err(error) => self.log.log(&format!(
                "M2b stage {stage}: failed ({}: {}) in {}",
                error.stage,
                error.message,
                millis(elapsed)
            )),
        }
    }

    fn stage_progress(&mut self, stage: &str, iterations: usize) {
        self.log.log(&format!(
            "M2b stage progress: {stage} iteration {iterations}"
        ));
    }

    fn note(&mut self, stage: &str, message: &str) {
        self.log.log(&format!("M2b {stage}: {message}"));
    }

    fn resolve_name(&mut self, name: FNameValue) -> Option<String> {
        self.names.name(name.comparison_index, name.number)
    }

    fn diagnostic(&mut self, label: &str, addr: usize, bytes: &[u8]) {
        self.log.log(&format!(
            "diagnostics: {label} at {addr:#x} (0x{:x} bytes):",
            bytes.len()
        ));
        for line in layout::format_hex_dump(addr, bytes).lines() {
            self.log.line(&format!("[PandemoniumLoader]   {line}"));
        }
    }

    fn diagnostic_unreadable(&mut self, label: &str, addr: usize, len: usize) {
        self.log.log(&format!(
            "diagnostics: {label} at {addr:#x} (0x{len:x} bytes) is unreadable"
        ));
    }
}

/// Fail the M2b test when its overall budget is spent.
fn check_m2b_budget(
    log: &mut Log,
    started: Instant,
    deadline: Instant,
    phase: &str,
) -> Result<(), String> {
    if Instant::now() < deadline {
        return Ok(());
    }
    log.log(&format!(
        "M2b: overall budget of {}s exceeded before {phase} ({})",
        M2B_BUDGET.as_secs(),
        millis(started.elapsed())
    ));
    Err(format!(
        "overall {}-second budget exceeded before {phase}",
        M2B_BUDGET.as_secs()
    ))
}

/// M2b: calibrate member layouts on live objects, then (bounded and logged)
/// dump `PlayerCameraManager` and, if present, `WB_Title_C` class properties,
/// and list the first [`M2B_MAX_FUNCTIONS`] own functions of `Actor`.
///
/// Read-only.  The anchor classes come from the M2a path lookup, which only
/// renders live object names (bounded by the live name-index limit).
/// Calibration resolves expected names through the engine's `FName`
/// constructor (`FNAME_Find`) and compares raw indices.  It only renders names
/// for the sampled-function diagnostic table, and those indices themselves
/// come from validated `FName` reads; `ToString` output is freed immediately
/// by [`EngineNameSource`] and only attempted below the live name-index bound.
/// Every chain walk is capped (see `pndm_ue::layout`), every calibration stage
/// has a [`M2B_STAGE_BUDGET`], and the whole test stops after [`M2B_BUDGET`].
fn m2b_self_test(
    module_base: usize,
    image_size: usize,
    offsets: &Offsets,
    layout: GUObjectArrayLayout,
    log: &mut Log,
    verbose: bool,
) -> Result<CalibratedContext, String> {
    let started = Instant::now();
    // The FName retry loop below has its own budget; the overall calibration
    // budget starts afterwards so a slow engine start cannot eat the work
    // budget.
    let deadline;
    log.log(if verbose {
        "M2b self-test: start"
    } else {
        "M2b: calibrating reflection layouts"
    });
    let gu_rva = offsets
        .rva("GUObjectArray")
        .ok_or_else(|| "cache has no GUObjectArray RVA".to_string())?;
    let gu = module_base
        .checked_add(gu_rva as usize)
        .ok_or_else(|| "GUObjectArray address overflows".to_string())?;
    let mut source = EngineNameSource::new(module_base, offsets)?;

    let memory = winmem::ProcessMemory;
    let array = ObjectArray::new(&memory, gu, layout);
    let limit = name_index_limit(&array);
    source.set_name_index_limit(limit);
    log.log(&format!("M2b: FName index limit {limit}"));

    // Locate the calibration anchors with the M2a path lookup.  It is proven
    // in game and only calls `FName::ToString` on live object names.
    let mut reflection = Reflection::new(array, source);
    log.log("M2b: locating calibration anchors via direct path lookup");
    let anchors_started = Instant::now();
    let anchors = reflection.find_objects_by_paths_direct(&[
        "/Script/CoreUObject.Object",
        "/Script/Engine.Actor",
        "/Script/Engine.Pawn",
    ]);
    let object = anchors[0]
        .ok_or_else(|| "cannot find /Script/CoreUObject.Object".to_string())?;
    let actor = anchors[1]
        .ok_or_else(|| "cannot find /Script/Engine.Actor".to_string())?;
    let pawn = anchors[2]
        .ok_or_else(|| "cannot find /Script/Engine.Pawn".to_string())?;
    log.log(&format!(
        "M2b: anchors Object={object} Actor={actor} Pawn={pawn} ({})",
        millis(anchors_started.elapsed())
    ));

    // Debug the constructor before trusting it: log the raw words it writes
    // next to the live `NamePrivate` of the Object and Actor UClasses.
    let live_object = name_words(reflection.array(), object)
        .ok_or_else(|| "cannot read the Object UClass's NamePrivate".to_string())?;
    let live_actor = name_words(reflection.array(), actor)
        .ok_or_else(|| "cannot read the Actor UClass's NamePrivate".to_string())?;
    log.log(&format!(
        "M2b: NamePrivate Object={{{:#x},{:#x},{:#x}}} Actor={{{:#x},{:#x},{:#x}}}",
        live_object[0], live_object[1], live_object[2], live_actor[0], live_actor[1], live_actor[2]
    ));

    const PROBES: [&str; 5] = ["None", "Object", "Actor", "CoreUObject", "PrimaryActorTick"];
    for name in PROBES {
        let words = reflection.names().source().probe(name, FNAME_FIND);
        let two = FNameLayout::TwoFields.key(words);
        let three = FNameLayout::ThreeFields.key(words);
        log.log(&format!(
            "M2b: FName ctor(\"{name}\", FIND) raw={{{:#x},{:#x},{:#x}}} 8B={{index={:#x},number={}}} 12B={{index={:#x},number={}}}",
            words[0], words[1], words[2], two.0, two.1, three.0, three.1
        ));
    }

    let mut probe_object = reflection.names().source().probe("Object", FNAME_FIND);
    let mut probe_actor = reflection.names().source().probe("Actor", FNAME_FIND);
    let mut detected = detect_fname_layout(probe_object, &live_object)
        .filter(|candidate| detect_fname_layout(probe_actor, &live_actor) == Some(*candidate));
    if detected.is_none() {
        // They already exist in the pool, so FNAME_Add cannot grow it.
        log.log("M2b: ctor(FIND) mismatch; retrying Object/Actor with FNAME_Add");
        probe_object = reflection.names().source().probe("Object", FNAME_ADD);
        probe_actor = reflection.names().source().probe("Actor", FNAME_ADD);
        log.log(&format!(
            "M2b: FName ctor(obj/add) raw={{{:#x},{:#x},{:#x}}} ctor(actor/add) raw={{{:#x},{:#x},{:#x}}}",
            probe_object[0],
            probe_object[1],
            probe_object[2],
            probe_actor[0],
            probe_actor[1],
            probe_actor[2]
        ));
        detected = detect_fname_layout(probe_object, &live_object)
            .filter(|candidate| detect_fname_layout(probe_actor, &live_actor) == Some(*candidate));
    }
    let fname_layout = detected.unwrap_or_else(|| {
        log.log("M2b: FName layout inconclusive; keeping 8-byte {ComparisonIndex, Number}");
        FNameLayout::TwoFields
    });
    reflection
        .names_mut()
        .source_mut()
        .set_fname_layout(fname_layout);
    log.log(&format!("M2b: FName layout = {}", fname_layout.label()));

    // Verify `None` and the Actor anchor through the chosen layout.
    let none = reflection.names().source().find_raw("None");
    if none.comparison_index != 0 {
        return Err(format!(
            "FName ctor(\"None\") = (index {}, number {}) not (0, 0)",
            none.comparison_index, none.number
        ));
    }
    let actor_name = reflection.names().source().find_raw("Actor");
    if (actor_name.comparison_index, actor_name.number) != (live_actor[0], live_actor[1]) {
        log.log(&format!(
            "M2b: WARNING ctor(\"Actor\") = ({:#x}, {}) but live NamePrivate = ({:#x}, {})",
            actor_name.comparison_index, actor_name.number, live_actor[0], live_actor[1]
        ));
    } else {
        log.log(&format!(
            "M2b: FName ctor verified (None -> 0, Actor -> {:#x})",
            actor_name.comparison_index
        ));
    }

    let source = reflection.names().source();
    let expected = match retry_until(
        RetryPolicy::new(FNAME_RETRY_INTERVAL, FNAME_RETRY_WINDOW, FNAME_RETRY_LOG),
        &mut *log,
        || started.elapsed(),
        thread::sleep,
        |_log, _attempt| {
            ExpectedNames::from_find(|name| {
                let value = source.find_raw(name);
                value
                    .is_valid()
                    .then_some((value.comparison_index, value.number))
            })
        },
        |error| error.starts_with("missing expected FName(s)"),
        |log, event| {
            log.log(&format!(
                "M2b: waiting for engine FNames (attempt {}, {:.0}s / {}s): {}",
                event.attempt,
                event.elapsed.as_secs_f64(),
                event.timeout.as_secs(),
                event.error
            ));
        },
    ) {
        Ok(expected) => expected,
        Err(failure) => {
            if failure.retryable {
                log.log(&format!(
                    "M2b: engine FNames still missing after {}s ({} attempts); giving up",
                    failure.elapsed.as_secs(),
                    failure.attempts
                ));
            }
            return Err(format!(
                "cannot resolve calibration FNames: {}",
                failure.error
            ));
        }
    };

    let calibration_started = Instant::now();
    deadline = calibration_started + M2B_BUDGET;

    check_m2b_budget(log, calibration_started, deadline, "calibration")?;

    let targets = CalibrationTargets {
        object_class: object.raw(),
        actor_class: actor.raw(),
        pawn_class: pawn.raw(),
        code_start: module_base,
        code_end: module_base
            .checked_add(image_size)
            .ok_or_else(|| "module image end overflows".to_string())?,
        uobject: pndm_scan::layout::UObjectLayout::default(),
        name_index_limit: limit,
    };

    // Never let a stage run past the overall budget either.
    let stage_budget = M2B_STAGE_BUDGET
        .min(deadline.saturating_duration_since(Instant::now()))
        .max(Duration::from_millis(1));
    let calibrated = {
        let mut progress = CalibrationLog {
            log: &mut *log,
            names: reflection.names_mut(),
        };
        calibrate_layouts_with(&memory, &targets, &expected, stage_budget, &mut progress)
    };
    let layouts = match calibrated {
        Ok(layouts) => layouts,
        Err(error) => {
            log.log(&format!("M2b calibration: FAILED: {error}"));
            dump_guarded(log, "calibration Actor UClass", actor.raw(), 0x100);
            if let Some(first) = winmem::read_ptr(actor.raw() + 0x50) {
                dump_guarded(log, "calibration first FField", first, 0x100);
            } else {
                log.log("calibration: no FField pointer at Actor+0x50");
            }
            if let Some(first) = winmem::read_ptr(actor.raw() + 0x48) {
                dump_guarded(log, "calibration first UFunction", first, 0x100);
            } else {
                log.log("calibration: no UFunction pointer at Actor+0x48");
            }
            return Err(format!(
                "layout calibration failed after {}: {error}",
                millis(started.elapsed())
            ));
        }
    };
    log_layouts(log, &layouts);
    reflection.set_layouts(layouts);
    // Calibration is finished; only now may ToString be used.  Recompute the
    // bound from the live array so newly created objects are covered too.
    let limit_started = Instant::now();
    let limit_objects = reflection.array().count();
    let tostring_limit = name_index_limit(reflection.array());
    reflection
        .names_mut()
        .source_mut()
        .set_name_index_limit(tostring_limit);
    log.log(&format!(
        "M2b: ToString FName index limit {tostring_limit} ({} objects, {})",
        limit_objects,
        millis(limit_started.elapsed())
    ));

    if verbose {
        check_m2b_budget(
            log,
            calibration_started,
            deadline,
            "PlayerCameraManager properties",
        )?;
        log.log("M2b stage start: PlayerCameraManager properties");
        let stage_started = Instant::now();
        match reflection.find_class_by_name("PlayerCameraManager") {
            Some(class) => {
                log.log(&format!("M2b: found PlayerCameraManager class at {class}"));
                dump_class_properties(&mut reflection, class, "PlayerCameraManager", log)?;
            }
            None => {
                log.log("M2b: PlayerCameraManager class not found by name");
                match reflection.find_class_by_name("BCS_GameplayCamerasPlayerCameraManager") {
                    Some(class) => {
                        log.log(&format!(
                            "M2b: found BCS_GameplayCamerasPlayerCameraManager class at {class}"
                        ));
                        dump_class_properties(
                            &mut reflection,
                            class,
                            "BCS_GameplayCamerasPlayerCameraManager",
                            log,
                        )?;
                    }
                    None => log
                        .log("M2b: BCS_GameplayCamerasPlayerCameraManager class not found by name"),
                }
            }
        }
        log.log(&format!(
            "M2b stage PlayerCameraManager properties: ok ({})",
            millis(stage_started.elapsed())
        ));

        check_m2b_budget(log, calibration_started, deadline, "WB_Title_C properties")?;
        log.log("M2b stage start: WB_Title_C properties");
        let stage_started = Instant::now();
        match reflection.find_class_by_name("WB_Title_C") {
            Some(class) => {
                log.log(&format!("M2b: found WB_Title_C class at {class}"));
                dump_class_properties(&mut reflection, class, "WB_Title_C", log)?;
            }
            None => log.log("M2b: WB_Title_C class not found by name"),
        }
        log.log(&format!(
            "M2b stage WB_Title_C properties: ok ({})",
            millis(stage_started.elapsed())
        ));

        check_m2b_budget(log, calibration_started, deadline, "Actor functions")?;
        log.log("M2b stage start: Actor functions");
        let stage_started = Instant::now();
        log_class_functions(&mut reflection, actor, "Actor", log);
        log.log(&format!(
            "M2b stage Actor functions: ok ({})",
            millis(stage_started.elapsed())
        ));
    }

    check_m2b_budget(log, calibration_started, deadline, "finish")?;
    if verbose {
        log.log(&format!(
            "M2b self-test: done ({})",
            millis(started.elapsed())
        ));
    } else {
        log.log(&format!(
            "M2b: layout calibration done ({})",
            millis(started.elapsed())
        ));
    }
    Ok(CalibratedContext {
        layouts,
        fname_layout,
        name_index_limit: tostring_limit,
    })
}

// ---------------------------------------------------------------------------
// M3: calls on the game thread
// ---------------------------------------------------------------------------

static M3_MEMORY: winmem::ProcessMemory = winmem::ProcessMemory;

/// Messages from the game-thread job back to the worker thread, which owns the
/// log file.
enum M3Message {
    Line(String),
    Done(Result<(), String>),
}

/// Everything the game-thread job needs, kept alive across ticks.
struct M3State {
    reflection: Reflection<'static, winmem::ProcessMemory, EngineNameSource>,
    engine: LiveEngine,
    layouts: Layouts,
    deadline: Instant,
    fallback_at: Instant,
    waiting_logged: bool,
    fallback_logged: bool,
    text_wait_logged: bool,
    engine_version_done: bool,
    title: Option<usize>,
}

impl M3State {
    fn say(tx: &Sender<M3Message>, line: impl Into<String>) -> bool {
        tx.send(M3Message::Line(line.into())).is_ok()
    }

    fn finish(tx: &Sender<M3Message>, result: Result<(), String>) -> bool {
        let _ = tx.send(M3Message::Done(result));
        true
    }

    fn step(&mut self, tx: &Sender<M3Message>) -> bool {
        crash::set_step(crash::STEP_M3_STEP);
        // Fold a slice of any objects loaded since the previous tick into the
        // lookup indexes.  This keeps the first title lookup a hash probe.
        self.reflection
            .advance_indexes(std::time::Duration::from_micros(1_500));
        if Instant::now() >= self.deadline {
            let _ = tx.send(M3Message::Done(Err(format!(
                "timed out after {}s waiting for WB_Title_C or a live UTextBlock",
                M3_TITLE_WAIT.as_secs()
            ))));
            return true;
        }

        if !self.engine_version_done {
            self.engine_version_done = true;
            if !self.log_engine_version(tx) {
                return true;
            }
        }

        if self.title.is_none() {
            crash::set_step(crash::STEP_FIND_TITLE);
            match self.find_title() {
                Some(object) => {
                    if !Self::say(tx, format!("M3: found WB_Title_C instance at {object}")) {
                        return true;
                    }
                    self.title = Some(object.raw());
                    self.waiting_logged = false;
                    // New objects may have interned names since the worker
                    // computed the limit; refresh it before rendering any of
                    // the title objects' names.
                    crash::set_step(crash::STEP_NAME_INDEX_LIMIT);
                    let limit = name_index_limit(self.reflection.array());
                    self.reflection
                        .names_mut()
                        .source_mut()
                        .set_name_index_limit(limit);
                    self.engine.set_name_index_limit(limit);
                    if !Self::say(tx, format!("M3: FName index limit {limit}")) {
                        return true;
                    }
                }
                None => {
                    if Instant::now() >= self.fallback_at {
                        if !self.fallback_logged {
                            self.fallback_logged = true;
                            if !Self::say(
                                tx,
                                format!(
                                    "M3: no WB_Title_C after {}s; falling back to a live {} instance",
                                    M3_TITLE_FALLBACK_WAIT.as_secs(),
                                    M3_TEXT_BLOCK_PATH
                                ),
                            ) {
                                return true;
                            }
                        }
                        crash::set_step(crash::STEP_FIND_TITLE);
                        if let Some(block) = self.find_live_text_block() {
                            let described = self
                                .reflection
                                .full_name(block)
                                .unwrap_or_else(|| format!("{block}"));
                            if !Self::say(
                                tx,
                                format!("M3: fallback using UTextBlock {block} ({described})"),
                            ) {
                                return true;
                            }
                            self.fallback_text_roundtrip(tx, block);
                            return Self::finish(tx, Ok(()));
                        }
                        if !self.text_wait_logged {
                            self.text_wait_logged = true;
                            if !Self::say(
                                tx,
                                format!("M3: waiting for a live {} instance", M3_TEXT_BLOCK_PATH),
                            ) {
                                return true;
                            }
                        }
                        return false;
                    }
                    if !self.waiting_logged {
                        self.waiting_logged = true;
                        if !Self::say(
                            tx,
                            "M3: waiting for WB_Title_C (title screen appears after a key press)",
                        ) {
                            return true;
                        }
                    }
                    return false;
                }
            }
        }

        self.title_actions(tx);
        Self::finish(tx, Ok(()))
    }

    fn find_title(&mut self) -> Option<ObjPtr> {
        crash::set_step(crash::STEP_FIND_TITLE);
        for object in self.reflection.find_all_of("WB_Title_C") {
            let Some(name) = self.reflection.name(object) else {
                continue;
            };
            if !name.starts_with("Default__") {
                return Some(object);
            }
        }
        None
    }

    /// Pick a live `UTextBlock` whose outer chain reaches a widget.
    ///
    /// The object itself must not be a class default or an archetype; its
    /// outer chain must contain a live widget-ish object (`WidgetTree`,
    /// `UserWidget`, a generated `*_C` widget, ...).
    fn find_live_text_block(&mut self) -> Option<ObjPtr> {
        crash::set_step(crash::STEP_FIND_TITLE);
        for object in self.reflection.find_all_of(M3_TEXT_BLOCK_CLASS) {
            if !self.is_live_non_cdo(object) {
                continue;
            }
            // Reject the whole class-template tree: the title/notice screens
            // also contain TextBlocks owned by a WidgetBlueprintGeneratedClass
            // (for example `...WB_Common_SkipButton_C.WidgetTree.LabelText`).
            if self.reflection.is_template_object(object) {
                continue;
            }
            if self.outer_leads_to_widget(object) {
                return Some(object);
            }
        }
        None
    }

    fn is_live_non_cdo(&mut self, object: ObjPtr) -> bool {
        let Some(name) = self.reflection.name(object) else {
            return false;
        };
        if name.starts_with("Default__") {
            return false;
        }
        let flags = self.reflection.array().flags(object).unwrap_or(0);
        !flags_mark_template(flags)
    }

    fn outer_leads_to_widget(&mut self, object: ObjPtr) -> bool {
        // Safety bound for a corrupted/cyclic Outer chain.
        let mut current = self.reflection.outer(object);
        for _ in 0..16 {
            let Some(outer) = current else {
                return false;
            };
            let Some(class_name) = self.reflection.class_name(outer) else {
                return false;
            };
            // An outer-chain member that is itself a class (`Class`,
            // `WidgetBlueprintGeneratedClass`, ...) means this object belongs
            // to a class template/archetype tree, not to a live widget.
            // Skip the whole tree: its TextBlocks are not bound to a real
            // widget's WidgetTree (writing them is a no-op at best and can
            // touch archetype-owned FText).
            if is_class_meta_class_name(&class_name) {
                return false;
            }
            if class_name.contains("Widget") || class_name.ends_with("_C") {
                let live_name = self
                    .reflection
                    .name(outer)
                    .unwrap_or_else(|| "?".to_string());
                let flags = self.reflection.array().flags(outer).unwrap_or(0);
                if !live_name.starts_with("Default__") && !flags_mark_template(flags) {
                    return true;
                }
            }
            current = self.reflection.outer(outer);
        }
        false
    }

    /// Read a fallback text block's contents, replace them, read them back and
    /// restore the original value.
    fn fallback_text_roundtrip(&mut self, tx: &Sender<M3Message>, block: ObjPtr) {
        crash::set_step(crash::STEP_GET_TEXT_FUNCTION);
        let Some(class) = self.reflection.class(block) else {
            Self::say(tx, "M3 fallback: text block class is unreadable");
            return;
        };
        let class_name = self
            .reflection
            .class_name(block)
            .unwrap_or_else(|| "?".to_string());
        let Some(get_text) = self.reflection.find_function(class, "GetText") else {
            Self::say(tx, "M3 fallback GetText: UFunction not found");
            return;
        };
        let _ = Self::say(
            tx,
            format!("M3 fallback: object={block} class={class_name}"),
        );
        self.log_function(tx, "fallback GetText(original)", &get_text);
        let memory = self.reflection.array().memory();
        let original = match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block.raw(),
            get_text.address,
            &[],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "fallback GetText(original)", &values.parms);
                match values.return_value {
                    Some(Value::TextRaw(bytes)) => {
                        crash::set_step(crash::STEP_TEXT_TO_STRING);
                        let rendered = self
                            .engine
                            .text_to_string(&self.layouts, memory, &bytes)
                            .unwrap_or_else(|| format!("<raw {bytes:02x?}>"));
                        let _ = Self::say(tx, format!("M3 fallback original text -> {rendered:?}"));
                        bytes
                    }
                    other => {
                        Self::say(tx, format!("M3 fallback GetText(original) -> {other:?}"));
                        return;
                    }
                }
            }
            Err(error) => {
                Self::say(tx, format!("M3 fallback GetText(original) failed: {error}"));
                return;
            }
        };

        crash::set_step(crash::STEP_SET_TEXT_FUNCTION);
        let Some(set_text) = self.reflection.find_function(class, "SetText") else {
            Self::say(tx, "M3 fallback SetText: UFunction not found");
            return;
        };
        self.log_function(tx, "fallback SetText", &set_text);
        crash::set_step(crash::STEP_SET_TEXT_CALL);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block.raw(),
            set_text.address,
            &[Value::Text(M3_TITLE_TEXT.to_string())],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "fallback SetText", &values.parms);
                let _ = Self::say(
                    tx,
                    format!("M3 fallback SetText({M3_TITLE_TEXT:?}) -> {values:?}"),
                );
            }
            Err(error) => {
                Self::say(tx, format!("M3 fallback SetText failed: {error}"));
                return;
            }
        }

        crash::set_step(crash::STEP_GET_TEXT_CALL);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block.raw(),
            get_text.address,
            &[],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "fallback GetText(verify)", &values.parms);
                match values.return_value {
                    Some(Value::TextRaw(bytes)) => {
                        crash::set_step(crash::STEP_TEXT_TO_STRING);
                        let rendered = self
                            .engine
                            .text_to_string(&self.layouts, memory, &bytes)
                            .unwrap_or_else(|| format!("<raw {bytes:02x?}>"));
                        let _ = Self::say(tx, format!("M3 fallback GetText(new) -> {rendered:?}"));
                    }
                    other => {
                        Self::say(tx, format!("M3 fallback GetText(new) -> {other:?}"));
                    }
                }
            }
            Err(error) => {
                Self::say(tx, format!("M3 fallback GetText(new) failed: {error}"));
            }
        }

        crash::set_step(crash::STEP_SET_TEXT_CALL);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block.raw(),
            set_text.address,
            &[Value::TextRaw(original)],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "fallback restore", &values.parms);
                let _ = Self::say(tx, format!("M3 fallback restore original -> {values:?}"));
            }
            Err(error) => {
                Self::say(tx, format!("M3 fallback restore failed: {error}"));
            }
        }
    }

    fn log_engine_version(&mut self, tx: &Sender<M3Message>) -> bool {
        crash::set_step(crash::STEP_VERSION_FIND_CDO);
        let Some(cdo) = self.find_cdo("KismetSystemLibrary") else {
            return Self::say(tx, "M3 GetEngineVersion: KismetSystemLibrary CDO not found");
        };
        crash::set_step(crash::STEP_VERSION_READ_CLASS);
        let Some(class) = self.reflection.class(cdo) else {
            return Self::say(tx, "M3 GetEngineVersion: CDO class is unreadable");
        };
        crash::set_step(crash::STEP_VERSION_FIND_FUNCTION);
        let Some(function) = self.reflection.find_function(class, "GetEngineVersion") else {
            return Self::say(tx, "M3 GetEngineVersion: UFunction not found");
        };
        self.log_function(tx, "GetEngineVersion", &function);
        let memory = self.reflection.array().memory();
        crash::set_step(crash::STEP_CALL_FUNCTION);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            cdo.raw(),
            function.address,
            &[],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "GetEngineVersion", &values.parms);
                Self::say(
                    tx,
                    format!("M3 GetEngineVersion -> {:?}", values.return_value),
                )
            }
            Err(error) => Self::say(tx, format!("M3 GetEngineVersion failed: {error}")),
        }
    }

    /// Log the engine metadata and the exact `CPF_Parm` walk used for `label`.
    ///
    /// This is diagnostics, not control flow: a mismatch between the header
    /// (`NumParms`, `ParmsSize`, `ReturnValueOffset`) and the property chain is
    /// what made the earlier M3 failures hard to see from the call error alone.
    fn log_function(&mut self, tx: &Sender<M3Message>, label: &str, function: &FunctionInfo) {
        let object = ObjPtr::from_raw(function.address);
        let owner = self
            .reflection
            .outer(object)
            .and_then(|owner| self.reflection.name(owner))
            .unwrap_or_else(|| "?".to_string());
        let class_name = self
            .reflection
            .class_name(object)
            .unwrap_or_else(|| "?".to_string());
        let _ = Self::say(
            tx,
            format!(
                "M3 {label}: function={:#x} name={:?} class={class_name} owner={owner} FunctionFlags={:#x} NumParms={} ParmsSize={:#x} ReturnValueOffset={:#x}",
                function.address,
                function.name,
                function.flags,
                function.num_parms,
                function.parms_size,
                function.return_value_offset,
            ),
        );
        match function_param_info(
            &self.layouts,
            self.reflection.array().memory(),
            &self.engine,
            function.address,
        ) {
            Ok(params) => {
                let _ = Self::say(
                    tx,
                    format!("M3 {label}: {} CPF_Parm property/properties", params.len()),
                );
                for param in params {
                    let _ = Self::say(
                        tx,
                        format!(
                            "M3 {label}:   name={:?} class={} offset={:#x} element_size={:#x} array_dim={} size={:#x} flags={:#x}",
                            param.name,
                            param.class_name,
                            param.offset,
                            param.element_size,
                            param.array_dim,
                            param.size,
                            param.flags,
                        ),
                    );
                }
            }
            Err(error) => {
                let _ = Self::say(tx, format!("M3 {label}: parameter walk failed: {error}"));
            }
        }
    }

    /// Log the raw parameter block the engine left after `ProcessEvent`.
    fn log_parms(tx: &Sender<M3Message>, label: &str, parms: &[u8]) {
        let mut rendered = String::new();
        for (index, chunk) in parms.chunks(16).enumerate() {
            if index > 0 {
                rendered.push_str(" | ");
            }
            for byte in chunk {
                rendered.push_str(&format!("{byte:02x} "));
            }
        }
        let _ = Self::say(
            tx,
            format!(
                "M3 {label}: raw parms ({} bytes): {}",
                parms.len(),
                rendered.trim_end()
            ),
        );
    }

    fn find_cdo(&mut self, class_name: &str) -> Option<ObjPtr> {
        // Scanning by class name is much cheaper than `find_object_by_path`
        // (which builds a full outer-chain path for every live object).  The
        // objects whose class is `class_name` are exactly its CDO plus any
        // instances; only the CDO is named `Default__...`.
        crash::set_step(crash::STEP_FIND_CDO);
        let candidates = self.reflection.find_all_of(class_name);
        for object in candidates {
            let Some(name) = self.reflection.name(object) else {
                continue;
            };
            if name.starts_with("Default__") {
                return Some(object);
            }
        }
        let path = format!("/Script/Engine.Default__{class_name}");
        self.reflection.find_object_by_path(&path)
    }

    fn title_actions(&mut self, tx: &Sender<M3Message>) {
        let Some(title) = self.title.map(ObjPtr::from_raw) else {
            return;
        };
        self.set_title_text(tx, title);
        self.set_render_opacity(tx, title);
    }

    fn set_title_text(&mut self, tx: &Sender<M3Message>, title: ObjPtr) {
        crash::set_step(crash::STEP_SET_TEXT_CLASS);
        let Some(class) = self.reflection.class(title) else {
            Self::say(tx, "M3 Version: title class is unreadable");
            return;
        };
        crash::set_step(crash::STEP_SET_TEXT_PROPERTY);
        let Some(version) = self.reflection.find_property(class, "Version") else {
            Self::say(tx, "M3 Version: property not found");
            return;
        };
        let block = match self.reflection.read_value(title, &version) {
            Value::Object { address, .. } if address != 0 => address,
            other => {
                Self::say(tx, format!("M3 Version: not a UTextBlock ({other:?})"));
                return;
            }
        };
        let block_object = ObjPtr::from_raw(block);
        crash::set_step(crash::STEP_SET_TEXT_BLOCK);
        let block_class_name = self
            .reflection
            .class_name(block_object)
            .unwrap_or_else(|| "?".to_string());
        let Some(block_class) = self.reflection.class(block_object) else {
            Self::say(tx, "M3 Version: text block class is unreadable");
            return;
        };
        // Start at the object's actual class (`UTextBlock`) and let
        // `find_function` walk `SuperStruct` from there.
        let _ = Self::say(
            tx,
            format!("M3 SetText: object={block:#x} class={block_class_name}"),
        );
        crash::set_step(crash::STEP_SET_TEXT_FUNCTION);
        let Some(set_text) = self.reflection.find_function(block_class, "SetText") else {
            Self::say(tx, "M3 SetText: UFunction not found");
            return;
        };
        self.log_function(tx, "SetText", &set_text);
        let memory = self.reflection.array().memory();
        crash::set_step(crash::STEP_SET_TEXT_CALL);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block,
            set_text.address,
            &[Value::Text(M3_TITLE_TEXT.to_string())],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "SetText", &values.parms);
                Self::say(tx, format!("M3 SetText({M3_TITLE_TEXT:?}) -> {values:?}"));
            }
            Err(error) => {
                Self::say(tx, format!("M3 SetText failed: {error}"));
                return;
            }
        }

        crash::set_step(crash::STEP_GET_TEXT_FUNCTION);
        let Some(get_text) = self.reflection.find_function(block_class, "GetText") else {
            Self::say(tx, "M3 GetText: UFunction not found");
            return;
        };
        self.log_function(tx, "GetText", &get_text);
        crash::set_step(crash::STEP_GET_TEXT_CALL);
        match call_function(
            &self.layouts,
            memory,
            &self.engine,
            block,
            get_text.address,
            &[],
        ) {
            Ok(values) => {
                Self::log_parms(tx, "GetText", &values.parms);
                match values.return_value {
                    Some(Value::TextRaw(bytes)) => {
                        crash::set_step(crash::STEP_TEXT_TO_STRING);
                        let rendered = self
                            .engine
                            .text_to_string(&self.layouts, memory, &bytes)
                            .unwrap_or_else(|| format!("<raw {bytes:02x?}>"));
                        Self::say(tx, format!("M3 GetText -> {rendered:?}"));
                    }
                    other => {
                        Self::say(tx, format!("M3 GetText -> {other:?}"));
                    }
                }
            }
            Err(error) => {
                Self::say(tx, format!("M3 GetText failed: {error}"));
            }
        }
    }

    fn set_render_opacity(&mut self, tx: &Sender<M3Message>, title: ObjPtr) {
        crash::set_step(crash::STEP_RENDER_OPACITY);
        match self
            .reflection
            .set_property(title, "RenderOpacity", &Value::Float(1.0), &self.engine)
        {
            Ok(()) => {
                let Some(class) = self.reflection.class(title) else {
                    Self::say(tx, "M3 RenderOpacity: title class disappeared");
                    return;
                };
                match self.reflection.find_property(class, "RenderOpacity") {
                    Some(property) => {
                        crash::set_step(crash::STEP_RENDER_READBACK);
                        let value = self.reflection.read_value(title, &property);
                        Self::say(tx, format!("M3 RenderOpacity write/readback: {value}"));
                    }
                    None => {
                        Self::say(tx, "M3 RenderOpacity: property not found after write");
                    }
                }
            }
            Err(error) => {
                Self::say(tx, format!("M3 RenderOpacity write failed: {error}"));
            }
        }
    }
}

/// Queue one tick's worth of M3 work, re-queueing while the title screen has
/// not appeared yet.
fn schedule_m3(state: Arc<Mutex<M3State>>, tx: Sender<M3Message>) {
    pndm_hook::submit(move || {
        crash::mark_game_thread();
        crash::set_step(crash::STEP_DRAIN_JOB);
        let done = match state.lock() {
            Ok(mut state) => state.step(&tx),
            Err(_) => {
                let _ = tx.send(M3Message::Done(Err(
                    "M3 state mutex was poisoned".to_string()
                )));
                true
            }
        };
        if !done {
            schedule_m3(state, tx);
        }
    });
}

/// Build the `KismetTextLibrary` CDO bridge (`Conv_StringToText` /
/// `Conv_TextToString`), optionally using an already-located CDO to avoid
/// rescanning `GUObjectArray`.
fn text_bridge_with_cdo(
    reflection: &mut Reflection<'_, winmem::ProcessMemory, EngineNameSource>,
    prelocated: Option<ObjPtr>,
    log: &mut Log,
) -> Option<TextBridge> {
    let cdo = match prelocated {
        Some(object) => object,
        None => reflection
            .find_object_by_path_direct("/Script/Engine.Default__KismetTextLibrary")
            .or_else(|| {
                let candidates = reflection.find_all_of("KismetTextLibrary");
                for object in candidates {
                    if reflection
                        .name(object)
                        .is_some_and(|name| name.starts_with("Default__"))
                    {
                        return Some(object);
                    }
                }
                None
            })?,
    };
    let class = reflection.class(cdo)?;
    let from_string = reflection.find_function(class, "Conv_StringToText")?;
    let to_string = reflection.find_function(class, "Conv_TextToString")?;
    log.log(&format!(
        "M3: text bridge CDO={cdo}, Conv_StringToText={:#x}, Conv_TextToString={:#x}",
        from_string.address, to_string.address
    ));
    Some(TextBridge::new(
        cdo.raw(),
        from_string.address,
        to_string.address,
    ))
}

/// Build the `KismetTextLibrary` CDO bridge (`Conv_StringToText` /
/// `Conv_TextToString`).
fn text_bridge(
    reflection: &mut Reflection<'_, winmem::ProcessMemory, EngineNameSource>,
    log: &mut Log,
) -> Option<TextBridge> {
    text_bridge_with_cdo(reflection, None, log)
}

/// Install the always-on `UGameEngine::Tick` detour used by the game-thread
/// queue, timers, keybinds and Lua dispatch.
///
/// Installed before reflection calibration: the detour only needs the cached
/// RVA, and waiting for its first tick is the cheapest "engine is up" signal.
/// Calls are idempotent so a later self-test can re-assert the installation
/// without chaining a second detour onto our own stub.
fn install_tick_detour(
    module_base: usize,
    image_size: usize,
    offsets: &Offsets,
    log: &mut Log,
) -> Result<(), String> {
    static INSTALLED: AtomicBool = AtomicBool::new(false);
    if INSTALLED.load(Ordering::Acquire) {
        return Ok(());
    }
    let tick_rva = offsets
        .rva("GameEngine_Tick")
        .ok_or_else(|| "cache has no GameEngine_Tick RVA".to_string())?;
    let tick = module_base
        .checked_add(tick_rva as usize)
        .ok_or_else(|| "GameEngine_Tick address overflows".to_string())?;
    log.log(&format!(
        "M3: GameEngine_Tick RVA {tick_rva:#x} -> module+{tick_rva:#x} = {tick:#x}"
    ));
    log.log("M3: installing GameEngine_Tick detour (chaining onto another tool's hook if present)");
    // The one-shot marker is written through the crash-safe append path, so it
    // proves the very first detoured tick even if the tick then dies.
    pndm_hook::set_first_tick_hook(crash::first_tick as *const () as usize);
    let install_started = Instant::now();
    let detour = detour::install(
        tick,
        pndm_hook::drain as *const () as usize,
        (module_base, module_base.saturating_add(image_size)),
        &mut |line| log.log(line),
    )
    .map_err(|error| {
        log.log(&format!(
            "M3: cannot install GameEngine_Tick detour: {error}"
        ));
        format!("detour install failed: {error}")
    })?;
    log.log(&format!(
        "M3: GameEngine_Tick detour installed in {} at {:#x} (trampoline {:#x}, stub {:#x})",
        millis(install_started.elapsed()),
        detour.target(),
        detour.trampoline(),
        detour.stub()
    ));
    // `Detour` has no `Drop`: the patch intentionally stays installed, so a
    // late tick can never execute a half-restored prologue.
    drop(detour);
    INSTALLED.store(true, Ordering::Release);
    Ok(())
}

/// Wait (bounded) for the first detoured `GameEngine_Tick`.
///
/// Calibration is retried independently if a required reflection `FName` is
/// still missing after this point, so a slow or absent tick only costs the
/// wait, never correctness.
fn wait_for_engine_tick(log: &mut Log) {
    let started = Instant::now();
    while !crash::first_tick_reached() {
        if started.elapsed() >= ENGINE_TICK_WAIT {
            log.log(&format!(
                "M3: no GameEngine_Tick within {}s; calibrating with FName retries",
                ENGINE_TICK_WAIT.as_secs()
            ));
            return;
        }
        thread::sleep(ENGINE_TICK_POLL);
    }
    log.log(&format!(
        "M3: engine tick observed; starting reflection calibration ({})",
        millis(started.elapsed())
    ));
}

/// M3 self-test: install the tick detour, then run engine calls from it.
///
/// The worker thread only builds the reflection context and waits for log
/// lines.  Every `ProcessEvent` happens inside the job scheduled on the next
/// `UGameEngine::Tick`.
fn m3_self_test(
    module_base: usize,
    image_size: usize,
    offsets: &Offsets,
    layout: GUObjectArrayLayout,
    context: CalibratedContext,
    log: &mut Log,
) -> Result<(), String> {
    let started = Instant::now();
    log.log("M3: start");
    log.log(&format!(
        "M3: module base={module_base:#x} SizeOfImage={image_size:#x}"
    ));

    let gu_rva = offsets
        .rva("GUObjectArray")
        .ok_or_else(|| "cache has no GUObjectArray RVA".to_string())?;
    let gu = module_base
        .checked_add(gu_rva as usize)
        .ok_or_else(|| "GUObjectArray address overflows".to_string())?;
    let memory = &M3_MEMORY;
    let array = ObjectArray::new(memory, gu, layout);
    let limit = name_index_limit(&array);

    let mut source = EngineNameSource::new(module_base, offsets)?;
    source.set_fname_layout(context.fname_layout);
    source.set_name_index_limit(limit);
    let engine_names = source.clone();
    let mut reflection = Reflection::new(array, source).with_layouts(context.layouts);
    log.log(&format!("M3: FName index limit {limit}"));

    let mut engine = LiveEngine::new(module_base, image_size, offsets, engine_names)?;
    engine.set_name_layout(context.fname_layout);
    engine.set_name_index_limit(limit);
    engine.set_layouts(context.layouts);
    let ufunction_class = reflection
        .find_object_by_path("/Script/CoreUObject.Function")
        .map(|class| class.raw())
        .unwrap_or(0);
    engine.set_object_check(gu, layout, ufunction_class);
    match text_bridge(&mut reflection, log) {
        Some(bridge) => engine.set_text_bridge(bridge),
        None => log.log("M3: KismetTextLibrary bridge unavailable; FText steps will fail"),
    }

    install_tick_detour(module_base, image_size, offsets, log)?;

    let state = Arc::new(Mutex::new(M3State {
        reflection,
        engine,
        layouts: context.layouts,
        deadline: started + M3_TITLE_WAIT,
        fallback_at: started + M3_TITLE_FALLBACK_WAIT,
        waiting_logged: false,
        fallback_logged: false,
        text_wait_logged: false,
        engine_version_done: false,
        title: None,
    }));
    let (tx, rx): (Sender<M3Message>, Receiver<M3Message>) = mpsc::channel();
    schedule_m3(state, tx);
    log.log(&format!(
        "M3: game-thread job queued; waiting for the next tick (budget {}s)",
        M3_BUDGET.as_secs()
    ));

    let deadline = started + M3_BUDGET;
    let mut result = Err("M3 self-test did not finish".to_string());
    loop {
        match rx.recv_timeout(M3_POLL) {
            Ok(M3Message::Line(line)) => log.log(&line),
            Ok(M3Message::Done(done)) => {
                result = done;
                break;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if Instant::now() >= deadline {
                    log.log(&format!(
                        "M3 self-test: no game-thread progress for {}s",
                        M3_BUDGET.as_secs()
                    ));
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                log.log("M3 self-test: job channel disconnected");
                break;
            }
        }
    }

    match &result {
        Ok(()) => log.log(&format!(
            "M3 self-test: done ({})",
            millis(started.elapsed())
        )),
        Err(error) => log.log(&format!("M3 self-test: FAILED: {error}")),
    }
    result
}

// ---------------------------------------------------------------------------
// Worker
// ---------------------------------------------------------------------------

fn log_symbols(log: &mut Log, offsets: &Offsets) {
    for symbol in SYMBOLS {
        match offsets.rva(symbol.name) {
            Some(rva) => log.log(&format!("offset {}: {rva:#010x}", symbol.name)),
            None => {
                let reason = offsets
                    .failures
                    .get(symbol.name)
                    .map(String::as_str)
                    .unwrap_or("unknown error");
                log.log(&format!("offset {}: FAILED ({reason})", symbol.name));
            }
        }
    }
}

/// Scan the executable file on disk for every symbol.  The cache is written by
/// the caller once validation (including layout calibration) has run.
///
/// Scanning the file (rather than a snapshot of process memory) is deliberate:
/// the code bytes are identical and RVAs are unchanged, but the file is immune
/// to inline hooks installed by other tools.
fn scan_module(host_path: &Path, file_hash: &str, log: &mut Log) -> Option<Offsets> {
    log.log("offsets: rescan from executable file");
    let image_started = Instant::now();
    let image = match FileImage::open(host_path) {
        Ok(image) => image,
        Err(err) => {
            log.log(&format!("scan: cannot open {}: {err}", host_path.display()));
            return None;
        }
    };
    log.log(&format!(
        "scan: file image ready in {} (SizeOfImage {:#x})",
        millis(image_started.elapsed()),
        image.pe().size_of_image
    ));

    let scan_started = Instant::now();
    let (mut offsets, timings) = pndm_scan::resolve_all_timed(&image);
    let scan_elapsed = scan_started.elapsed();

    for (name, elapsed) in &timings {
        log.log(&format!("scan timing {name}: {}", millis(*elapsed)));
    }
    log.log(&format!(
        "scan: resolved {}/{} symbols in {}",
        offsets.rva.len(),
        SYMBOLS.len(),
        millis(scan_elapsed)
    ));

    if !offsets.is_complete() {
        for (name, reason) in &offsets.failures {
            log.log(&format!("scan failure {name}: {reason}"));
        }
        log.log("scan: incomplete, not writing cache and stopping");
        return None;
    }

    // `resolve_all` hashes the image bytes; the cache key must be the file on
    // disk.
    offsets.exe_sha256 = file_hash.to_string();
    Some(offsets)
}

extern "system" fn perf_logger(pointer: *const u8, length: usize) {
    if pointer.is_null() || length == 0 {
        return;
    }
    // SAFETY: `pndm-hook` passes a valid UTF-8 slice that stays alive for the
    // duration of this call.
    if let Ok(message) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(pointer, length) })
    {
        crash::write_line(message);
    }
}

fn run(own_path: &Path, host_path: &Path, own_base: usize) {
    let Some(root) = game_root(host_path) else {
        return;
    };
    let project_dir = host_path
        .parent()
        .and_then(|win64| win64.parent())
        .and_then(|binaries| binaries.parent());
    let paths = LoaderPaths::from_module(own_path, &root, project_dir);
    if paths.create_dirs().is_err() {
        return;
    }

    // Safe Mode shortcut: holding Shift during loader startup disables Lua mods
    // for this boot only. No switch/config/state file is written, so a normal
    // next launch is unaffected; ordinary log rotation and boot markers may
    // still be written. This early sample runs before pak staging, the
    // background Lua preload thread and guard::safe_start (bundled Lua modules
    // may still be read synchronously later if no preload exists). A second sample runs later after engine/user32
    // initialization; it can disable Lua mods but cannot undo cooked paks that
    // were already staged by the early pak sync. The existing no-lua switch file
    // still takes precedence.
    // Earliest safe worker initialization outside DllMain: mirror enabled
    // cooked paks before UE mounts Content/Paks/ and before fsindex is built.
    let early_started = Instant::now();
    let early_sample = boot_sampling::early_sample(&paths, pndm_hook::is_shift_down());
    let mut shift_safe = early_sample.shift_safe;
    let early_scan = early_sample.early_scan;
    let early_elapsed = early_started.elapsed();

    // Do this first, before hashing/scanning/calibration and before Lua can
    // ask for a directory listing.  It also creates Mods/ and the pak folder
    // so the Lua loader never needs a console for mkdir.
    let index_started = Instant::now();
    let index_result = index::write_fs_index(&paths);
    let index_elapsed = index_started.elapsed();
    let index_path = paths.fsindex();

    // The single log location: `Log::open` rotates old sessions before opening.
    let log_path = paths.log();
    let mut log = Log::open(&log_path);
    if shift_safe {
        log.log("Safe Mode triggered: Shift held during loader startup; Lua mods disabled for this boot");
    }
    // The frame-time profiler writes only while this marker exists.  Checking
    // it here honours a marker created before boot; the tick path re-checks
    // with a cheap metadata call at most every five seconds.
    pndm_hook::perf::set_directory(paths.loader_dir().to_path_buf());
    pndm_hook::perf::set_logger(perf_logger);
    let started = Instant::now();
    let pid = unsafe { GetCurrentProcessId() };
    log.log("M1 startup");
    log.log(&format!(
        "early: worker init in {} (early_mods={}, paks_copied={}, paks_removed={}, paks_failed={})",
        millis(early_elapsed),
        early_scan.early_mods.len(),
        early_scan.paks_copied,
        early_scan.paks_removed,
        early_scan.paks_failed
    ));
    log.log(&format!("time: {} (local)", local_timestamp()));
    if paths.switch("debug").exists() {
        log.log(
            "WARN: loader/debug is present; M6 call logging is buffered but still slows the game (remove it for normal play)",
        );
    }
    log.log(&format!("pid: {pid}"));
    log.log(&format!("host: {}", host_path.display()));
    log.log(&format!("dll: {}", own_path.display()));
    log.log(&format!("loader version: {}", pndm_common::loader_version()));
    log.log(&format!("game root: {}", root.display()));
    log.log(&format!("loader dir: {}", paths.loader_dir().display()));
    match index_result {
        Ok(count) => log.log(&format!(
            "fsindex: wrote {count} entries to {} ({})",
            index_path.display(),
            millis(index_elapsed)
        )),
        Err(err) => log.log(&format!(
            "fsindex: cannot write {}: {err}",
            index_path.display()
        )),
    }
    let cache_path = paths.offsets();
    log.log(&format!("cache: {}", cache_path.display()));
    log.log(&format!("log: {}", log_path.display()));

    // Start the background update check (6h ETag cache, never blocks boot,
    // writes update/update-status.json for the Mods panel footer).
    let _update_thread = pndm_update::start(
        &pndm_update::Paths::from_loader_dir(paths.loader_dir()),
        pndm_common::loader_version(),
        None,
    );

    // Preload the loader's shared Lua modules on a background thread while
    // exe hashing, validation, and Unreal Engine boot run in parallel.
    let preloaded_sources = if !paths.switch("no-lua").exists()
        && !pndm_common::safeboot::session_no_mods()
    {
        let scripts_dir = paths.scripts_dir();
        thread::Builder::new()
            .name("pndm-lua-preload".into())
            .spawn(move || {
                let t0 = Instant::now();
                let sources = pndm_lua::startup::Sources::read(&scripts_dir);
                (sources, t0.elapsed())
            })
            .ok()
    } else {
        None
    };

    let host_base = unsafe { GetModuleHandleW(std::ptr::null()) };
    if host_base.is_null() {
        log.log("GetModuleHandleW(NULL) returned null");
        return;
    }

    let headers_started = Instant::now();
    let pe = match read_module_pe(host_base as usize) {
        Ok(pe) => pe,
        Err(err) => {
            log.log(&format!("cannot read host module headers: {err}"));
            return;
        }
    };
    let image_size = pe.size_of_image as usize;
    log.log(&format!(
        "module: base={:#x}, SizeOfImage={:#x} ({})",
        host_base as usize,
        image_size,
        millis(headers_started.elapsed())
    ));

    // Install the crash logger before scanning, calibrating or hooking.  It
    // only reports fatal CPU exceptions; C++/SEH first-chance codes used by
    // the engine are ignored.
    let loader_size = read_module_pe(own_base)
        .map(|pe| pe.size_of_image as usize)
        .unwrap_or(0);
    crash::set_report_paths(&paths);
    crash::install(own_base, loader_size, host_base as usize, image_size);
    log.log(&format!(
        "crash: handler installed (loader {own_base:#x}+{loader_size:#x}, exe {:#x}+{image_size:#x})",
        host_base as usize
    ));

    let no_m3 = paths.switch("no-m3");
    log.log(&format!(
        "M3: kill switch loader/no-m3: {}",
        if no_m3.exists() {
            "present (M3 will be skipped)"
        } else {
            "absent"
        }
    ));

    let hash_started = Instant::now();
    let file_hash = match sha256_file(host_path) {
        Ok(hash) => hash,
        Err(err) => {
            log.log(&format!("cannot hash {}: {err}", host_path.display()));
            return;
        }
    };
    log.log(&format!(
        "exe sha256: {file_hash} ({})",
        millis(hash_started.elapsed())
    ));

    let mut offsets: Option<Offsets> = None;
    // Only a successful validation yields a trustworthy layout; the M2
    // self-test must not run against a rescan that failed validation.
    let mut validated_layout: Option<GUObjectArrayLayout> = None;
    match read_cache(&cache_path) {
        Ok(cache) => {
            let key_match = cache.offsets.exe_sha256 == file_hash;
            log.log(&format!(
                "cache: key {} (cached {}..., current {}...), loader_version={}",
                if key_match { "match" } else { "mismatch" },
                short_hash(&cache.offsets.exe_sha256),
                short_hash(&file_hash),
                cache.loader_version
            ));
            if !key_match {
                log.log("cache: executable changed");
            } else if !cache.offsets.is_complete() {
                log.log("cache: entry is incomplete");
            } else {
                let validation_started = Instant::now();
                match validate_module(
                    host_base as usize,
                    image_size,
                    &pe.sections,
                    &cache.offsets,
                    &mut log,
                ) {
                    Ok(detection) => {
                        log.log(&format!(
                            "validation: ok ({} objects, {})",
                            detection.num_elements,
                            millis(validation_started.elapsed())
                        ));
                        log.log("offsets: cache hit");
                        let mut cached = cache.offsets;
                        if cached.layout != Some(detection.layout) {
                            cached.layout = Some(detection.layout);
                            write_cache(&cache_path, &cached, &mut log);
                        }
                        validated_layout = Some(detection.layout);
                        offsets = Some(cached);
                    }
                    Err(err) => {
                        log.log(&format!(
                            "validation: FAILED after {}: {err}",
                            millis(validation_started.elapsed())
                        ));
                    }
                }
            }
        }
        Err(err) => log.log(&format!("cache: not usable ({err})")),
    }

    if offsets.is_none() {
        if let Some(mut scanned) = scan_module(host_path, &file_hash, &mut log) {
            // Validation (including layout calibration) runs on fresh scans
            // exactly like on cache hits; only then is the cache written.
            let validation_started = Instant::now();
            match validate_module(
                host_base as usize,
                image_size,
                &pe.sections,
                &scanned,
                &mut log,
            ) {
                Ok(detection) => {
                    log.log(&format!(
                        "validation after rescan: ok ({} objects, {})",
                        detection.num_elements,
                        millis(validation_started.elapsed())
                    ));
                    scanned.layout = Some(detection.layout);
                    validated_layout = Some(detection.layout);
                }
                Err(err) => {
                    log.log(&format!(
                        "validation after rescan: FAILED after {}: {err}",
                        millis(validation_started.elapsed())
                    ));
                }
            }
            write_cache(&cache_path, &scanned, &mut log);
            offsets = Some(scanned);
        }
    }

    let Some(offsets) = offsets else {
        log.log("offsets: unavailable; stopping (game keeps running normally)");
        log.log(&format!("total: {}", millis(started.elapsed())));
        return;
    };

    log_symbols(&mut log, &offsets);
    let engine = if offsets.engine.is_empty() {
        "?"
    } else {
        offsets.engine.as_str()
    };
    log.log(&format!("engine: {engine}"));

    let selftest = paths.switch("selftest").exists();
    log.log(&format!(
        "self-tests: {} (create loader/selftest to enable)",
        if selftest { "enabled" } else { "disabled" }
    ));
    let Some(layout) = validated_layout else {
        log.log("M2b: skipped (validation did not succeed)");
        log.log("M6: skipped (validation did not succeed)");
        log.log(&format!("total: {}", millis(started.elapsed())));
        return;
    };
    if no_m3.exists() {
        log.log("M3: skipped (kill switch loader/no-m3 exists)");
        log.log("M4/M5/M6: skipped (kill switch loader/no-m3 exists)");
        log.log(&format!("total: {}", millis(started.elapsed())));
        return;
    }

    // The detour only needs the cached RVA, not the calibrated layouts, so it
    // goes in first.  Waiting for its first tick also proves the engine has
    // started publishing reflection state before M2b reads it.
    if let Err(err) = install_tick_detour(host_base as usize, image_size, &offsets, &mut log) {
        log.log(&format!(
            "M2b/M4/M5/M6: skipped (tick detour unavailable: {err})"
        ));
        log.log(&format!("total: {}", millis(started.elapsed())));
        return;
    }
    wait_for_engine_tick(&mut log);

    let context = match m2b_self_test(
        host_base as usize,
        image_size,
        &offsets,
        layout,
        &mut log,
        selftest,
    ) {
        Ok(context) => context,
        Err(err) => {
            log.log(&format!("M2b calibration: FAILED: {err}"));
            log.log("M4/M5/M6: skipped; tick detour stays installed (layout calibration failed)");
            log.log(&format!("total: {}", millis(started.elapsed())));
            return;
        }
    };

    log.log(&format!("M4: context ready ({})", millis(started.elapsed())));
    let runtime = if selftest {
        if let Err(err) = m2_self_test(host_base as usize, &offsets, layout, &mut log) {
            log.log(&format!("M2 self-test: FAILED: {err}"));
        }
        match m3_self_test(
            host_base as usize,
            image_size,
            &offsets,
            layout,
            context,
            &mut log,
        ) {
            Ok(()) => {
                if let Err(err) = m4::m4_self_test(
                    host_base as usize,
                    image_size,
                    &offsets,
                    layout,
                    context,
                    &mut log,
                ) {
                    log.log(&format!("M4 self-test: FAILED: {err}"));
                }
                if let Err(err) = m5::m5_self_test(&mut log) {
                    log.log(&format!("M5 self-test: FAILED: {err}"));
                }
            }
            Err(err) => {
                log.log(&format!("M3 self-test: FAILED: {err}"));
                log.log("M4/M5: skipped (M3 did not finish)");
            }
        }
        m4::runtime_handle(host_base as usize, &offsets, layout, context)
    } else {
        m4::install_runtime(
            host_base as usize,
            image_size,
            &offsets,
            layout,
            context,
            &mut log,
        )
    };

    match runtime {
        Ok(runtime) => {
            let win64 = host_path.parent().unwrap_or_else(|| Path::new("."));
            // Sample Shift again after engine/user32 initialization.  Windows
            // returns the real keyboard state at both points; this also catches a
            // key that was already held while the process was starting.
            let late_sample = boot_sampling::late_sample(&paths, shift_safe, pndm_hook::is_shift_down());
            shift_safe = late_sample.shift_safe;
            if late_sample.triggered {
                log.log("Safe Mode triggered: Shift held during loader startup; Lua mods disabled for this boot");
            }
            let _ = shift_safe;
            // Before any mod loads: update/acknowledge safe-start metadata
            // under the process-lifetime startup ownership, then back up the
            // saves in the background. The `no-lua` switch still wins.
            guard::safe_start(&paths, crash::startup_owner(&log_path));
            // Explicit per-mod native entries are checked and mapped after
            // safe-start has decided whether this is a no-mods session, and
            // before any Lua/early stage can run.  Safe boot bypasses them
            // before LoadLibrary; nothing is ever unloaded or hot-swapped.
            let native_bypass = if paths.switch("no-lua").exists() {
                Some("no-lua safe boot switch")
            } else if pndm_common::safeboot::session_no_mods() {
                Some("safe-start: start without mods this session")
            } else {
                None
            };
            native_plugins::start(&paths, Some(&file_hash), native_bypass, &mut log);
            if !paths.switch("no-lua").exists() && !pndm_common::safeboot::session_no_mods() {
                guard::spawn_save_backup(&paths);
            }
            m6::run(runtime, &paths, win64, preloaded_sources, &mut log);
        }
        Err(err) => log.log(&format!("M6: runtime unavailable: {err}")),
    }

    log.log(&format!("total: {}", millis(started.elapsed())));
}

unsafe extern "system" fn worker_main(parameter: *mut c_void) -> u32 {
    if parameter.is_null() {
        return 0;
    }
    // This is an `extern "system"` thread entry point; a panic must not
    // unwind through the Windows thread trampoline.
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let own_path = pndm_common::module_path(parameter as HMODULE);
        let host_path = pndm_common::module_path(std::ptr::null_mut());
        if let (Some(own_path), Some(host_path)) = (own_path, host_path) {
            run(&own_path, &host_path, parameter as usize);
        }
    }));
    0
}

#[no_mangle]
pub extern "system" fn DllMain(instance: HMODULE, reason: u32, _reserved: *mut c_void) -> BOOL {
    if reason == DLL_PROCESS_ATTACH {
        // Loader lock: only cheap, non-blocking setup here.
        unsafe {
            DisableThreadLibraryCalls(instance);
            let _ = CreateThread(
                std::ptr::null(),
                0,
                Some(worker_main),
                instance,
                0,
                std::ptr::null_mut(),
            );
        }
    }
    1
}
