//! Crash diagnostics and the process-wide log writer.
//!
//! There is exactly one log handle.  It is opened once with `FILE_APPEND_DATA`
//! (so every `WriteFile` appends atomically regardless of other writers) and
//! every normal line is formatted and written under a small spinlock.
//!
//! The vectored exception handler must not allocate, must not open a file and
//! must not take a lock that the crashing thread could already hold.  It
//! therefore formats the complete crash line into a fixed stack buffer and
//! appends it with a single `WriteFile`, followed by `FlushFileBuffers`.
//!
//! The crash line also names the last M3 step (updated on the game thread
//! before every action), the faulting thread id and whether that thread is the
//! game thread.
//!
//! Normal logging and the one-shot "first tick" marker use the same handle and
//! a lock, so two worker/game threads can no longer clobber a crash line.

#![cfg(windows)]

use std::ffi::c_void;
use std::fmt::{self, Write as _};
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, AtomicU8, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};

use windows_sys::Win32::Foundation::{CloseHandle, FILETIME, GENERIC_WRITE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, FlushFileBuffers, WriteFile, CREATE_ALWAYS, CREATE_NEW, FILE_APPEND_DATA,
    FILE_ATTRIBUTE_NORMAL, FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_DELETE, FILE_SHARE_READ,
    FILE_SHARE_WRITE,
};
use windows_sys::Win32::System::Diagnostics::Debug::{
    AddVectoredExceptionHandler, EXCEPTION_CONTINUE_SEARCH, EXCEPTION_POINTERS,
};
use windows_sys::Win32::System::Memory::{
    VirtualQuery, MEMORY_BASIC_INFORMATION, MEM_COMMIT, PAGE_EXECUTE_READ,
    PAGE_EXECUTE_READWRITE, PAGE_EXECUTE_WRITECOPY, PAGE_GUARD, PAGE_NOACCESS, PAGE_READONLY,
    PAGE_READWRITE, PAGE_WRITECOPY,
};
use windows_sys::Win32::System::SystemInformation::GetSystemTimeAsFileTime;
use windows_sys::Win32::System::Threading::{
    CreateThread, GetCurrentThreadId, WaitForSingleObject, INFINITE,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, MB_ICONERROR, MB_OK, MB_SETFOREGROUND, MB_TOPMOST,
};

use pndm_common::linebuf::BoundedLine;
use pndm_common::{logfile, safeboot};

/// Fixed-capacity formatter used by normal logging and the exception handler.
type Line<const N: usize> = BoundedLine<N>;

const MAX_FATAL_LOGS: u32 = 5;

/// The one process-wide append handle.  `0` means logging is unavailable.
static LOG_HANDLE: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
/// Serialises formatting/writes on the normal (non-crash) path.
static LOG_LOCK: AtomicBool = AtomicBool::new(false);

/// Buffered M6 debug/call tracing.  Debug lines are deliberately not flushed
/// per call: `<Win64>/PandemoniumLoader/debug` can emit thousands of lines per second and a
/// `FlushFileBuffers` on every one of them visibly slows the game.  The buffer
/// is written when it reaches [`DEBUG_FLUSH_BYTES`]; the last partial chunk may
/// be lost if the process exits without flushing.
const DEBUG_FLUSH_BYTES: usize = 64 * 1024;
static DEBUG_BUFFER: Mutex<Vec<u8>> = Mutex::new(Vec::new());

/// Fixed-capacity breadcrumb for the current `call_function`. The writer runs
/// on the game thread; exception readers copy atomics without locks or allocation.
const CALL_DETAIL_MAX: usize = 768;
static CALL_DETAIL: [AtomicU8; CALL_DETAIL_MAX] = [const { AtomicU8::new(0) }; CALL_DETAIL_MAX];
static CALL_DETAIL_LEN: AtomicUsize = AtomicUsize::new(0);

static FATAL_LOGGED: AtomicU32 = AtomicU32::new(0);
static HOST_BASE: AtomicUsize = AtomicUsize::new(0);
static HOST_SIZE: AtomicUsize = AtomicUsize::new(0);
static LOADER_BASE: AtomicUsize = AtomicUsize::new(0);
static LOADER_SIZE: AtomicUsize = AtomicUsize::new(0);
// `.text` ranges (absolute base + size) used by the stack scan; they fall back
// to the whole image when the section table cannot be parsed.
static HOST_TEXT_BASE: AtomicUsize = AtomicUsize::new(0);
static HOST_TEXT_SIZE: AtomicUsize = AtomicUsize::new(0);
static LOADER_TEXT_BASE: AtomicUsize = AtomicUsize::new(0);
static LOADER_TEXT_SIZE: AtomicUsize = AtomicUsize::new(0);

const STACK_SCAN_BYTES: usize = 0x800;
const STACK_SCAN_MAX_LINES: usize = 40;
const MEM_DUMP_BYTES: usize = 64;

/// Optional build-time generated `RVA -> function` map.  It is loaded once at
/// install time (allocations are fine there); the exception handler only reads
/// the leaked, immutable table.
struct SymbolEntry {
    start: u32,
    end: u32,
    name_offset: u32,
    name_len: u32,
}

struct SymbolTable {
    names: Vec<u8>,
    entries: Vec<SymbolEntry>,
}

static SYMBOLS: AtomicPtr<SymbolTable> = AtomicPtr::new(ptr::null_mut());

/// Thread id of the first thread that entered the tick detour.
static GAME_THREAD_ID: AtomicU32 = AtomicU32::new(0);

/// Set once the first detoured `GameEngine_Tick` reached the drain.
static FIRST_TICK_REACHED: AtomicBool = AtomicBool::new(false);

/// Process-lifetime startup ownership.
///
/// The loader opens a session log once per process. Keeping the lock in a
/// static (rather than in `Log` or a local guard) means a competing loader
/// cannot rotate the owner's delete-shared current log after safe-start or
/// after the worker's `run` function returns. The OS releases it at exit.
static STARTUP_OWNER: OnceLock<logfile::StartupLock> = OnceLock::new();

/// Rotate old runs and open the single append handle for this session.
///
/// Rotation never truncates the current log before its final rename succeeds;
/// completed backup moves/removals are reconciled in the crash record even if
/// a later rename fails. The startup ownership lock is acquired once and is
/// held for the entire process/crash-reporting lifetime, including after the
/// worker returns. Opening the new current log with `CREATE_ALWAYS` happens
/// under that ownership, so a competing startup cannot rotate or truncate this
/// session between rotation and open or during gameplay. If rotation or opening
/// fails, logging is disabled and the game still starts; an owner's new crash
/// record leaves its log claim empty rather than claiming the old current log.
/// Completed backup moves may already have happened in a bounded slot, but the
/// loader never truncates the old current bytes.
///
/// A non-owner process acquires nothing, does not rotate or open the current
/// log, and publishes any crash diagnostics to an isolated precomputed file
/// instead of the shared `crash/last.json`.
///
/// Called from the worker before the crash handler is installed and before any
/// other thread writes a line; no rotation happens in the exception handler.
pub fn init_log(path: &Path) -> bool {
    SESSION_LOG_OPENED.store(false, Ordering::Release);
    if STARTUP_OWNER.get().is_none() {
        match logfile::StartupLock::acquire(path) {
            Ok(lock) => {
                if STARTUP_OWNER.set(lock).is_err() {
                    return false;
                }
            }
            Err(_) => return false,
        }
    }
    let Some(owner) = STARTUP_OWNER.get() else {
        return false;
    };
    if !owner.is_for(path) {
        return false;
    }
    let mut wide: Vec<u16> = path.as_os_str().encode_wide().collect();
    wide.push(0);
    let handle = owner.rotate_then(path, || {
        // SAFETY: `wide` is a NUL-terminated UTF-16 path and lives for the call.
        let handle = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_WRITE | FILE_APPEND_DATA,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                ptr::null(),
                CREATE_ALWAYS,
                FILE_ATTRIBUTE_NORMAL,
                ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE || handle.is_null() {
            return Err(std::io::Error::last_os_error());
        }
        Ok(handle)
    });
    let Ok(handle) = handle else {
        return false;
    };
    let previous = LOG_HANDLE.swap(handle, Ordering::AcqRel);
    if !previous.is_null() && previous != INVALID_HANDLE_VALUE {
        // SAFETY: only `init_log` ever replaces the handle, and it runs before
        // the worker starts logging.
        unsafe {
            CloseHandle(previous);
        }
    }
    SESSION_LOG_OPENED.store(true, Ordering::Release);
    true
}

/// The startup ownership guard for this process, if it owns the loader
/// directory and is therefore allowed to update shared safe-start metadata.
pub fn startup_owner(path: &Path) -> Option<&'static logfile::StartupLock> {
    STARTUP_OWNER.get().filter(|owner| owner.is_for(path))
}

/// Append one complete buffer with a single `WriteFile` and flush it.
fn write_raw(bytes: &[u8]) {
    let handle = LOG_HANDLE.load(Ordering::Acquire);
    if handle.is_null() || handle == INVALID_HANDLE_VALUE || bytes.is_empty() {
        return;
    }
    let mut written = 0u32;
    // SAFETY: `handle` is a live append handle owned by this process; `bytes`
    // stays valid for the duration of the call.
    unsafe {
        let _ = WriteFile(
            handle,
            bytes.as_ptr(),
            bytes.len() as u32,
            &mut written,
            ptr::null_mut(),
        );
        let _ = FlushFileBuffers(handle);
    }
}

struct LockGuard;

impl Drop for LockGuard {
    fn drop(&mut self) {
        LOG_LOCK.store(false, Ordering::Release);
    }
}

fn lock() -> LockGuard {
    while LOG_LOCK
        .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
        .is_err()
    {
        core::hint::spin_loop();
    }
    LockGuard
}

/// Normal-path append: format under the lock, then one atomic `WriteFile`.
pub fn write_line(text: &str) {
    write_line_args(format_args!("{text}"));
}

/// Normal-path logging from formatting arguments without a heap allocation.
pub fn write_line_args(args: fmt::Arguments<'_>) {
    let mut line = Line::<4096>::new();
    let _ = line.write_fmt(args);
    let _guard = lock();
    write_raw(line.finish_line());
}

/// Buffered append for the `<Win64>/PandemoniumLoader/debug` call log.
///
/// No per-call `FlushFileBuffers`/fsync.  Once the buffer is large enough it is
/// written with the same single `WriteFile` path as normal lines.
pub fn write_debug_line(text: &str) {
    let ready = {
        let mut buffer = match DEBUG_BUFFER.lock() {
            Ok(buffer) => buffer,
            Err(poisoned) => poisoned.into_inner(),
        };
        buffer.extend_from_slice(text.as_bytes());
        buffer.push(b'\n');
        (buffer.len() >= DEBUG_FLUSH_BYTES).then(|| core::mem::take(&mut *buffer))
    };
    if let Some(bytes) = ready {
        write_raw(&bytes);
    }
}

fn append_line(text: &str) {
    write_line(text);
}

// ---------------------------------------------------------------------------
// M3 current-step tracking
// ---------------------------------------------------------------------------

/// Names shown in the crash line.  Only the entries actually used by the
/// loader are listed; adding one is a single line here plus a `STEP_*` const.
static STEP_TEXTS: &[&str] = &[
    "idle",
    "drain: popped job",
    "M3: step",
    "find_cdo: scan objects",
    "GetEngineVersion: find CDO",
    "GetEngineVersion: read CDO class",
    "GetEngineVersion: find UFunction",
    "call_function: invoke",
    "call_function: pack params",
    "ProcessEvent call",
    "call_function: read return",
    "find_title: scan objects",
    "refresh FName index limit",
    "SetText: find title class",
    "SetText: find Version property",
    "SetText: read text block",
    "SetText: find UFunction",
    "SetText call",
    "GetText: find UFunction",
    "GetText call",
    "GetText: Conv_TextToString",
    "RenderOpacity: write",
    "RenderOpacity: readback",
    "M4: step",
];

macro_rules! steps {
    ($($name:ident = $index:expr),* $(,)?) => {
        $(pub const $name: Step = Step($index);)*
    };
}

steps!(
    STEP_IDLE = 0,
    STEP_DRAIN_JOB = 1,
    STEP_M3_STEP = 2,
    STEP_FIND_CDO = 3,
    STEP_VERSION_FIND_CDO = 4,
    STEP_VERSION_READ_CLASS = 5,
    STEP_VERSION_FIND_FUNCTION = 6,
    STEP_CALL_FUNCTION = 7,
    STEP_CALL_PACK = 8,
    STEP_PROCESS_EVENT = 9,
    STEP_CALL_READ_RETURN = 10,
    STEP_FIND_TITLE = 11,
    STEP_NAME_INDEX_LIMIT = 12,
    STEP_SET_TEXT_CLASS = 13,
    STEP_SET_TEXT_PROPERTY = 14,
    STEP_SET_TEXT_BLOCK = 15,
    STEP_SET_TEXT_FUNCTION = 16,
    STEP_SET_TEXT_CALL = 17,
    STEP_GET_TEXT_FUNCTION = 18,
    STEP_GET_TEXT_CALL = 19,
    STEP_TEXT_TO_STRING = 20,
    STEP_RENDER_OPACITY = 21,
    STEP_RENDER_READBACK = 22,
    STEP_M4_STEP = 23,
);

/// A named M3 step.  `AtomicPtr<&'static str>` points at the corresponding
/// element of [`STEP_TEXTS`], so a crash reader always sees one complete,
/// immutable `&'static str`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Step(usize);

static CURRENT_STEP: AtomicPtr<&'static str> = AtomicPtr::new(ptr::null_mut());

fn is_call_step(step: Step) -> bool {
    matches!(
        step,
        STEP_CALL_PACK | STEP_PROCESS_EVENT | STEP_CALL_READ_RETURN
    )
}

/// Update the step shown by a future crash line.  Called only on the game
/// thread.
pub fn set_step(step: Step) {
    let Some(text) = STEP_TEXTS.get(step.0) else {
        return;
    };
    if !is_call_step(step) {
        clear_call_detail();
    }
    CURRENT_STEP.store(
        text as *const &'static str as *mut &'static str,
        Ordering::Release,
    );
}

/// Record the current UFunction/return-property breadcrumb for the crash line.
///
/// The caller formats this before `ProcessEvent`; this function only copies
/// bytes into a fixed static buffer, so the exception handler can read it
/// without allocating or taking a lock.
pub fn set_call_detail(text: &str) {
    let bytes = text.as_bytes();
    let mut count = bytes.len().min(CALL_DETAIL_MAX);
    while !text.is_char_boundary(count) {
        count -= 1;
    }
    CALL_DETAIL_LEN.store(0, Ordering::Release);
    for (index, byte) in bytes[..count].iter().copied().enumerate() {
        CALL_DETAIL[index].store(byte, Ordering::Relaxed);
    }
    CALL_DETAIL_LEN.store(count, Ordering::Release);
}

/// Save the current step and detail on the caller's stack for nested calls.
pub fn snapshot_call_diagnostic() -> pndm_ue::CallDiagnostic {
    let mut detail = [0; CALL_DETAIL_MAX];
    let len = copy_call_detail(&mut detail).len();
    let mut snapshot = pndm_ue::CallDiagnostic { detail, len, ..Default::default() };
    let current = CURRENT_STEP.load(Ordering::Acquire);
    snapshot.step = STEP_TEXTS.iter().position(|text| {
        std::ptr::eq(text as *const &'static str, current as *const &'static str)
    });
    snapshot
}

/// Restore a previously saved state, including the outer call's step.
pub fn restore_call_diagnostic(snapshot: pndm_ue::CallDiagnostic) {
    let detail = std::str::from_utf8(&snapshot.detail[..snapshot.len.min(CALL_DETAIL_MAX)])
        .unwrap_or("");
    set_call_detail(detail);
    let step = snapshot.step.and_then(|index| STEP_TEXTS.get(index));
    CURRENT_STEP.store(
        step.map_or(ptr::null_mut(), |text| text as *const &'static str as *mut &'static str),
        Ordering::Release,
    );
}

/// Clear the current call breadcrumb.
pub fn clear_call_detail() {
    CALL_DETAIL_LEN.store(0, Ordering::Release);
}

/// Append the stored breadcrumb to a crash line from a fixed local copy.
fn write_call_detail<const N: usize>(line: &mut Line<N>) {
    let mut bytes = [0u8; CALL_DETAIL_MAX];
    let detail = copy_call_detail(&mut bytes);
    if !detail.is_empty() {
        let _ = line.write_str(" detail=");
        let _ = line.write_str(detail);
    }
}

fn current_step() -> &'static str {
    let slot = CURRENT_STEP.load(Ordering::Acquire);
    if slot.is_null() {
        return "unset";
    }
    // SAFETY: `set_step` only ever stores pointers into `STEP_TEXTS`, whose
    // elements live for the process lifetime.
    unsafe { *slot }
}

/// Record that the calling thread is the game thread (first detoured tick).
pub fn mark_game_thread() {
    GAME_THREAD_ID.store(unsafe { GetCurrentThreadId() }, Ordering::Release);
}

/// Thread id captured by the first detoured tick, or `0` if no tick has run
/// yet.  Used by the M5 self-test to prove timer callbacks run on the game
/// thread.
pub fn game_thread_id() -> u32 {
    GAME_THREAD_ID.load(Ordering::Acquire)
}

/// True when the caller is the first thread that entered the tick detour.
///
/// Before that thread is known (`game_thread_id() == 0`) this deliberately
/// returns `false`: callbacks are then treated as off-thread.
pub fn on_game_thread() -> bool {
    let id = GAME_THREAD_ID.load(Ordering::Acquire);
    id != 0 && unsafe { GetCurrentThreadId() } == id
}

/// Load a `RVA<tab>name` symbol map (generated by `tools/build_native.sh`).
///
/// Missing or malformed files are ignored: the crash line still carries
/// module+RVA, which is enough to identify a frame with the shipped line
/// tables.  Entries are sorted once here so the handler can binary-search.
pub fn load_symbols(path: &Path) {
    let Ok(text) = std::fs::read_to_string(path) else {
        return;
    };
    let mut entries = Vec::new();
    let mut names = Vec::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((address, name)) = line.split_once(char::is_whitespace) else {
            continue;
        };
        let name = name.trim();
        if name.is_empty() {
            continue;
        }
        let Ok(address) = u32::from_str_radix(address.trim_start_matches("0x"), 16) else {
            continue;
        };
        let name_offset = names.len() as u32;
        names.extend_from_slice(name.as_bytes());
        entries.push(SymbolEntry {
            start: address,
            end: address.saturating_add(1),
            name_offset,
            name_len: name.len() as u32,
        });
    }
    if entries.is_empty() {
        return;
    }
    entries.sort_by_key(|entry| entry.start);
    for index in 0..entries.len() {
        let next = entries
            .get(index + 1)
            .map_or(entries[index].start.saturating_add(1), |next| next.start);
        entries[index].end = next;
    }
    let table = Box::into_raw(Box::new(SymbolTable { names, entries }));
    let previous = SYMBOLS.swap(table, Ordering::AcqRel);
    if !previous.is_null() {
        // SAFETY: only `load_symbols` replaces the table, and it runs before
        // the handler is installed.
        unsafe {
            drop(Box::from_raw(previous));
        }
    }
}

/// Append `ours=<function>+0x...` for a loader RIP when a symbol map is loaded.
fn write_symbolized<const N: usize>(line: &mut Line<N>, module: &str, offset: usize) {
    if module != "PandemoniumLoader.dll" {
        return;
    }
    let table = SYMBOLS.load(Ordering::Acquire);
    if table.is_null() {
        return;
    }
    // SAFETY: published tables are leaked and immutable for process lifetime.
    let table = unsafe { &*table };
    let offset = offset as u32;
    let mut low = 0usize;
    let mut high = table.entries.len();
    while low < high {
        let middle = low + (high - low) / 2;
        if table.entries[middle].start <= offset {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    let Some(entry) = low.checked_sub(1).and_then(|index| table.entries.get(index)) else {
        return;
    };
    if offset >= entry.end {
        return;
    }
    let start = entry.name_offset as usize;
    let end = start.saturating_add(entry.name_len as usize);
    let Some(name) = table.names.get(start..end) else {
        return;
    };
    // SAFETY: `load_symbols` only copies UTF-8 from `read_to_string`.
    let name = unsafe { core::str::from_utf8_unchecked(name) };
    let _ = write!(line, " ours={name}+{:#x}", offset - entry.start);
}

// ---------------------------------------------------------------------------
// Vectored exception handler
// ---------------------------------------------------------------------------

fn is_fatal(code: u32) -> bool {
    matches!(
        code,
        0xC000_0005 // STATUS_ACCESS_VIOLATION
            | 0xC000_0006 // STATUS_IN_PAGE_ERROR
            | 0xC000_001D // STATUS_ILLEGAL_INSTRUCTION
            | 0xC000_001E // STATUS_INVALID_LOCK_SEQUENCE
            | 0xC000_0026 // STATUS_INVALID_UNWIND_TARGET
            | 0xC000_008C
            ..=0xC000_008F // STATUS_ARRAY_BOUNDS_EXCEEDED / float exceptions
            | 0xC000_0094 // STATUS_INTEGER_DIVIDE_BY_ZERO
            | 0xC000_0095 // STATUS_INTEGER_OVERFLOW
            | 0xC000_0096 // STATUS_PRIVILEGED_INSTRUCTION
            | 0xC000_00FD // STATUS_STACK_OVERFLOW
            | 0xC000_0409 // STATUS_STACK_BUFFER_OVERRUN / __fastfail
            | 0xC000_0420 // STATUS_ASSERTION_FAILURE
            | 0xC000_0602 // STATUS_FAIL_FAST_EXCEPTION
    )
}

fn module_of(address: usize) -> (&'static str, usize) {
    let host = HOST_BASE.load(Ordering::Acquire);
    let host_size = HOST_SIZE.load(Ordering::Acquire);
    if host != 0 && address >= host && address - host < host_size {
        return ("exe", address - host);
    }
    let loader = LOADER_BASE.load(Ordering::Acquire);
    let loader_size = LOADER_SIZE.load(Ordering::Acquire);
    if loader != 0 && address >= loader && address - loader < loader_size {
        return ("PandemoniumLoader.dll", address - loader);
    }
    ("other", 0)
}

/// Pure classifier for the stack scan: which code range (if any) holds `value`.
/// Each range is `(module name, base, size)`.
fn classify_code_address<'a>(
    value: usize,
    ranges: &[(&'a str, usize, usize)],
) -> Option<(&'a str, usize)> {
    ranges.iter().find_map(|&(name, base, size)| {
        (base != 0 && value >= base && value - base < size).then(|| (name, value - base))
    })
}

/// Locate `.text` of the PE image at `base`: `(absolute start, size)`.
///
/// # Safety
/// `base`/`size` must describe a loaded image of this process.
unsafe fn text_section(base: usize, size: usize) -> (usize, usize) {
    let whole = (base, size);
    if base == 0 || size < 0x400 {
        return whole;
    }
    let rd16 = |o: usize| (base + o).checked_add(2).map(|_| *((base + o) as *const u16));
    let rd32 = |o: usize| *((base + o) as *const u32);
    if rd16(0) != Some(0x5A4D) {
        return whole;
    }
    let nt = rd32(0x3C) as usize;
    if nt == 0 || nt + 0x18 > size || rd32(nt) != 0x0000_4550 {
        return whole;
    }
    let sections = rd16(nt + 6).unwrap_or(0) as usize;
    let optional = rd16(nt + 20).unwrap_or(0) as usize;
    let first = nt + 24 + optional;
    for index in 0..sections.min(96) {
        let at = first + index * 40;
        if at + 40 > size {
            break;
        }
        let name = *((base + at) as *const [u8; 8]);
        if &name[..5] == b".text" && name[5] == 0 {
            let virt = rd32(at + 8) as usize;
            let start = rd32(at + 12) as usize;
            if virt != 0 && start.saturating_add(virt) <= size {
                return (base + start, virt);
            }
        }
    }
    whole
}

fn is_readable_protect(protect: u32) -> bool {
    protect & (PAGE_GUARD | PAGE_NOACCESS) == 0
        && protect
            & (PAGE_READONLY
                | PAGE_READWRITE
                | PAGE_WRITECOPY
                | PAGE_EXECUTE_READ
                | PAGE_EXECUTE_READWRITE
                | PAGE_EXECUTE_WRITECOPY)
            != 0
}

/// Number of bytes from `address` (up to `want`) that `VirtualQuery` reports as
/// committed and readable in the first region.  Never faults, never allocates.
unsafe fn readable_len(address: usize, want: usize) -> usize {
    if address < 0x10000 {
        return 0;
    }
    let mut info: MEMORY_BASIC_INFORMATION = core::mem::zeroed();
    let got = VirtualQuery(
        address as *const c_void,
        &mut info,
        core::mem::size_of::<MEMORY_BASIC_INFORMATION>(),
    );
    if got == 0 || info.State != MEM_COMMIT || !is_readable_protect(info.Protect) {
        return 0;
    }
    let end = (info.BaseAddress as usize).saturating_add(info.RegionSize);
    end.saturating_sub(address).min(want)
}

/// Poor man's backtrace plus register-pointer dumps; async-signal-safe.
unsafe fn log_stack_and_registers(rsp: usize, regs: [(&str, usize); 4]) {
    let ranges = [
        (
            "exe",
            HOST_TEXT_BASE.load(Ordering::Acquire),
            HOST_TEXT_SIZE.load(Ordering::Acquire),
        ),
        (
            "PandemoniumLoader.dll",
            LOADER_TEXT_BASE.load(Ordering::Acquire),
            LOADER_TEXT_SIZE.load(Ordering::Acquire),
        ),
    ];
    let aligned = rsp & !7;
    let scan = readable_len(aligned, STACK_SCAN_BYTES) & !7;
    let mut printed = 0usize;
    for slot in 0..scan / 8 {
        if printed >= STACK_SCAN_MAX_LINES {
            break;
        }
        let value = core::ptr::read_volatile((aligned + slot * 8) as *const usize);
        let Some((module, rva)) = classify_code_address(value, &ranges) else {
            continue;
        };
        let mut line = Line::<256>::new();
        let _ = write!(
            line,
            "[PandemoniumLoader] crash: stack[+{:#x}] = {module}+{rva:#x}",
            slot * 8
        );
        write_symbolized(&mut line, module, rva);
        write_raw(line.finish_line());
        printed += 1;
    }
    for (name, value) in regs {
        let len = readable_len(value, MEM_DUMP_BYTES);
        if len == 0 {
            continue;
        }
        let mut line = Line::<384>::new();
        let _ = write!(line, "[PandemoniumLoader] crash: {name}={value:#x} bytes:");
        for index in 0..len {
            let byte = core::ptr::read_volatile((value + index) as *const u8);
            let _ = write!(line, " {byte:02x}");
        }
        write_raw(line.finish_line());
    }
}

// ---------------------------------------------------------------------------
// Crash record and popup
// ---------------------------------------------------------------------------

/// Paths prepared at boot (heap allocation is fine there); the handler only
/// reads the leaked, immutable value.
struct ReportPaths {
    /// NUL-terminated UTF-16 path of this process's crash report: the shared
    /// `crash/last.json` for the startup owner, or an isolated non-owner file.
    record_wide: Vec<u16>,
    loader_dir: String,
    /// Boot-precomputed production destination/log-claim/format seam. The
    /// exception handler only calls its fixed-buffer `format` and one Win32
    /// publish closure; it performs no allocation or file management.
    target: safeboot::CrashReportTarget,
}

static REPORT_PATHS: AtomicPtr<ReportPaths> = AtomicPtr::new(ptr::null_mut());
/// True only after this session's current log was opened successfully.
static SESSION_LOG_OPENED: AtomicBool = AtomicBool::new(false);
/// The popup is shown at most once per process.
static POPUP_SHOWN: AtomicBool = AtomicBool::new(false);

/// Remember where this process's crash record goes and which folder the popup
/// names. Call before [`install`].
///
/// The destination is chosen and encoded once at boot: only the startup owner
/// writes shared `crash/last.json`; a non-owner writes an isolated
/// `nonowner-last.<pid>.json` so it can never truncate the active owner's
/// record during its safe-start acknowledgement.
pub fn set_report_paths(paths: &pndm_common::LoaderPaths) {
    let owns_startup = STARTUP_OWNER
        .get()
        .is_some_and(|owner| owner.is_for(&paths.log()));
    // Boot-time destination guard: an existing linked last.json, crash
    // directory or loader ancestor refuses the shared/nonowner report target
    // entirely, so the handler never opens through it. A target refused here
    // leaves REPORT_PATHS unset; the popup still works without a record.
    let Ok(target) = safeboot::CrashReportTarget::try_new(
        &paths.crash_dir(),
        owns_startup,
        std::process::id(),
        &paths.log(),
    ) else {
        return;
    };
    let mut record_wide: Vec<u16> = target.record_path().as_os_str().encode_wide().collect();
    record_wide.push(0);
    let table = Box::into_raw(Box::new(ReportPaths {
        record_wide,
        loader_dir: paths.loader_dir().to_string_lossy().into_owned(),
        target,
    }));
    // Replacing is allowed only at boot, before the handler can run; the old
    // table (if any) is intentionally leaked.
    REPORT_PATHS.store(table, Ordering::Release);
}

/// Fixed-capacity UTF-16 formatter (always NUL-terminated); no allocation.
struct WideLine<const N: usize> {
    units: [u16; N],
    len: usize,
}

impl<const N: usize> WideLine<N> {
    fn new() -> Self {
        Self {
            units: [0u16; N],
            len: 0,
        }
    }

    fn as_ptr(&self) -> *const u16 {
        self.units.as_ptr()
    }
}

impl<const N: usize> fmt::Write for WideLine<N> {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        for ch in text.chars() {
            let mut pair = [0u16; 2];
            let encoded = ch.encode_utf16(&mut pair);
            // Keep one slot for the terminating NUL.
            if self.len + encoded.len() >= N {
                break;
            }
            for unit in encoded.iter() {
                self.units[self.len] = *unit;
                self.len += 1;
            }
        }
        Ok(())
    }
}

/// Copy the call breadcrumb into `bytes`; returns the valid prefix as `&str`.
fn copy_call_detail(bytes: &mut [u8; CALL_DETAIL_MAX]) -> &str {
    let len = CALL_DETAIL_LEN.load(Ordering::Acquire).min(CALL_DETAIL_MAX);
    for (index, slot) in CALL_DETAIL.iter().take(len).enumerate() {
        bytes[index] = slot.load(Ordering::Relaxed);
    }
    // A byte-limited copy can end inside a character; keep the valid part.
    match core::str::from_utf8(&bytes[..len]) {
        Ok(text) => text,
        Err(err) => core::str::from_utf8(&bytes[..err.valid_up_to()]).unwrap_or(""),
    }
}

/// Write this process's precomputed crash record (shared owner `last.json` or
/// isolated non-owner file), then show the crash popup. No heap allocation,
/// locks, rotation or file management: the record and wide text are built in
/// fixed stack buffers and only one precomputed file is created/written.
unsafe fn write_record_and_popup(code: u32) {
    let paths = REPORT_PATHS.load(Ordering::Acquire);
    let paths = if paths.is_null() { None } else { Some(&*paths) };
    let context = safeboot::context();
    let who_id = context.as_str();

    if let Some(paths) = paths {
        let mut ft = FILETIME {
            dwLowDateTime: 0,
            dwHighDateTime: 0,
        };
        GetSystemTimeAsFileTime(&mut ft);
        let ticks = ((ft.dwHighDateTime as u64) << 32) | ft.dwLowDateTime as u64;
        let unix = (ticks / 10_000_000).saturating_sub(11_644_473_600);
        let mut detail_bytes = [0u8; CALL_DETAIL_MAX];
        let detail = copy_call_detail(&mut detail_bytes);
        let record = safeboot::format_crash_record_bounded(
            &paths.target,
            &safeboot::CrashReportRef {
                time: unix,
                code,
                step: current_step(),
                detail,
                mod_id: who_id,
            },
            SESSION_LOG_OPENED.load(Ordering::Acquire),
        );
        // No complete valid record (or an empty buffer) means no CreateFileW:
        // never CREATE_ALWAYS/truncate a destination for an empty report.
        if let Some(record) = record {
            let bytes = record.as_bytes();
            if !bytes.is_empty() {
                let _ = paths.target.publish_bytes_with(bytes, |_, bytes| {
                    // OPEN_REPARSE_POINT prevents a post-boot linked
                    // last.json from redirecting this write to its target.
                    // Under Wine a pre-existing file cannot be proven not to
                    // be a Unix file symlink, so use CREATE_NEW (a later
                    // link makes the open fail instead of overwriting it).
                    let disposition = if paths.target.create_new() {
                        CREATE_NEW
                    } else {
                        CREATE_ALWAYS
                    };
                    let handle = unsafe {
                        CreateFileW(
                            paths.record_wide.as_ptr(),
                            GENERIC_WRITE,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            ptr::null(),
                            disposition,
                            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
                            ptr::null_mut(),
                        )
                    };
                    if handle == INVALID_HANDLE_VALUE || handle.is_null() {
                        return Err(std::io::Error::last_os_error());
                    }
                    let mut written = 0u32;
                    // SAFETY: `bytes` is the complete formatted fixed buffer
                    // for this call and `handle` is the live precomputed handle.
                    unsafe {
                        let _ = WriteFile(
                            handle,
                            bytes.as_ptr(),
                            bytes.len() as u32,
                            &mut written,
                            ptr::null_mut(),
                        );
                        let _ = FlushFileBuffers(handle);
                        CloseHandle(handle);
                    }
                    Ok(())
                });
            }
        }
    }

    let mut text = WideLine::<1024>::new();
    if who_id.is_empty() {
        let _ = text.write_str("PandemoniumLoader");
    } else if let Some(feature) = who_id.strip_prefix(safeboot::FEATURE_PREFIX) {
        let _ = write!(text, "PandemoniumLoader ({feature})");
    } else {
        let _ = write!(text, "The mod \"{who_id}\"");
    }
    let _ = write!(text, " crashed the game (error {code:#010X}). The game will close now.");
    if let Some(paths) = paths {
        if paths.target.owns_startup() {
            let _ = write!(
                text,
                " The log is in the folder {}. On the next start you can choose to disable the cause.",
                paths.loader_dir
            );
        } else {
            let _ = write!(
                text,
                " The crash details were saved in a separate report in {} without changing the active startup's record.",
                paths.loader_dir
            );
        }
    }
    let mut title = WideLine::<48>::new();
    let _ = title.write_str("PandemoniumLoader - crash");
    MessageBoxW(
        ptr::null_mut(),
        text.as_ptr(),
        title.as_ptr(),
        MB_ICONERROR | MB_OK | MB_TOPMOST | MB_SETFOREGROUND,
    );
}

unsafe extern "system" fn popup_thread(parameter: *mut c_void) -> u32 {
    write_record_and_popup(parameter as usize as u32);
    0
}

/// Entry from the handler.  A stack overflow leaves the faulting thread with
/// almost no stack, so the report runs on a fresh thread in that case.
unsafe fn report_crash(code: u32) {
    if POPUP_SHOWN.swap(true, Ordering::AcqRel) {
        return;
    }
    if code == 0xC000_00FD {
        let thread = CreateThread(
            ptr::null(),
            0,
            Some(popup_thread),
            code as usize as *const c_void,
            0,
            ptr::null_mut(),
        );
        if !thread.is_null() {
            WaitForSingleObject(thread, INFINITE);
            CloseHandle(thread);
            return;
        }
    }
    write_record_and_popup(code);
}

/// Dump the engine-call ring (oldest first, newest last), one line per entry.
///
/// `call[-N]`: N counts back from the newest entry (`call[-0]`).  No heap, no
/// lock: a fixed stack snapshot and one `WriteFile` per line.
pub fn dump_call_ring() {
    let mut entries = [pndm_ue::callring::Entry::EMPTY; pndm_ue::callring::RING_SLOTS];
    let count = pndm_ue::callring::snapshot(&mut entries);
    let mut header = Line::<160>::new();
    let _ = write!(
        header,
        "[PandemoniumLoader] crash: call ring: {count} entries ({} recorded, {} dropped)",
        pndm_ue::callring::recorded(),
        pndm_ue::callring::dropped(),
    );
    write_raw(header.finish_line());
    for (index, entry) in entries[..count].iter().enumerate() {
        let mut line = Line::<320>::new();
        let _ = write!(
            line,
            "[PandemoniumLoader] crash: call[-{}] {} {} obj={:#x} func={:#x} parms={:#x} tid={} seq={}",
            count - 1 - index,
            entry.phase.as_str(),
            entry.name(),
            entry.object,
            entry.function,
            entry.parms_size,
            entry.tid,
            entry.seq,
        );
        write_raw(line.finish_line());
    }
}

unsafe extern "system" fn handler(info: *mut EXCEPTION_POINTERS) -> i32 {
    if info.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let record = (*info).ExceptionRecord;
    let context = (*info).ContextRecord;
    if record.is_null() || context.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let code = (*record).ExceptionCode as u32;
    if !is_fatal(code) {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    if FATAL_LOGGED.fetch_add(1, Ordering::AcqRel) >= MAX_FATAL_LOGS {
        return EXCEPTION_CONTINUE_SEARCH;
    }

    let context = &*context;
    let rip = context.Rip as usize;
    let (module, offset) = module_of(rip);
    let fault = if code == 0xC000_0005 && (*record).NumberParameters >= 2 {
        (*record).ExceptionInformation[1]
    } else {
        (*record).ExceptionAddress as usize
    };
    let (fault_module, fault_offset) = module_of(fault);

    let tid = GetCurrentThreadId();
    let game_thread_id = GAME_THREAD_ID.load(Ordering::Acquire);
    let game_thread = if game_thread_id == 0 {
        "unknown"
    } else if tid == game_thread_id {
        "yes"
    } else {
        "no"
    };

    let mut line = Line::<2048>::new();
    let _ = write!(
        line,
        "[PandemoniumLoader] crash: fatal exception {code:#010X} at rip={rip:#x} ({module}+{offset:#x}) fault={fault:#x} ({fault_module}+{fault_offset:#x}) tid={tid} game_thread={game_thread} step={step}",
        step = current_step(),
    );
    write_symbolized(&mut line, module, offset);
    write_call_detail(&mut line);
    let _ = write!(
        line,
        " rsp={:#x} rcx={:#x} rdx={:#x} r8={:#x} r9={:#x} rax={:#x}",
        context.Rsp, context.Rcx, context.Rdx, context.R8, context.R9, context.Rax,
    );
    // No lock, no allocation, one WriteFile: this works even if the crashing
    // thread held the logger spinlock or a heap lock. Overflow truncates at a
    // UTF-8 boundary and still leaves one terminating newline.
    write_raw(line.finish_line());
    log_stack_and_registers(
        context.Rsp as usize,
        [
            ("rcx", context.Rcx as usize),
            ("rdx", context.Rdx as usize),
            ("r8", context.R8 as usize),
            ("r9", context.R9 as usize),
        ],
    );
    dump_call_ring();
    // Record + popup after the log is complete.  The exception is not
    // swallowed: the game's own crash handling still runs afterwards.
    report_crash(code);
    EXCEPTION_CONTINUE_SEARCH
}

/// Install the vectored handler and remember the module ranges used to name
/// RIP in a crash line.  [`init_log`] must have opened the log already.
pub fn install(loader_base: usize, loader_size: usize, host_base: usize, host_size: usize) {
    set_step(STEP_IDLE);
    HOST_BASE.store(host_base, Ordering::Release);
    HOST_SIZE.store(host_size, Ordering::Release);
    LOADER_BASE.store(loader_base, Ordering::Release);
    LOADER_SIZE.store(loader_size, Ordering::Release);
    // SAFETY: both ranges are images loaded in this process.
    unsafe {
        let (base, size) = text_section(host_base, host_size);
        HOST_TEXT_BASE.store(base, Ordering::Release);
        HOST_TEXT_SIZE.store(size, Ordering::Release);
        let (base, size) = text_section(loader_base, loader_size);
        LOADER_TEXT_BASE.store(base, Ordering::Release);
        LOADER_TEXT_SIZE.store(size, Ordering::Release);
    }

    // The map sits next to the game executable (and therefore next to this
    // DLL).  It is optional: without it the crash line still has module+RVA.
    if let Ok(executable) = std::env::current_exe() {
        if let Some(directory) = executable.parent() {
            load_symbols(&directory.join("PandemoniumLoader.sym"));
        }
    }

    pndm_ue::callring::set_thread_id_fn(current_thread_id);
    pndm_ue::callring::set_error_sink(write_line);
    // SAFETY: `handler` matches PVECTORED_EXCEPTION_HANDLER.
    let installed = unsafe { AddVectoredExceptionHandler(1, Some(handler)) };
    if installed.is_null() {
        append_line("[PandemoniumLoader] crash: AddVectoredExceptionHandler failed");
    } else {
        append_line(
            "[PandemoniumLoader] crash: vectored exception handler installed (fatal codes only)",
        );
    }
}

fn current_thread_id() -> u32 {
    // SAFETY: plain Win32 query with no arguments.
    unsafe { GetCurrentThreadId() }
}

/// One-shot marker called from the first detoured tick.
pub extern "system" fn first_tick() {
    FIRST_TICK_REACHED.store(true, Ordering::Release);
    mark_game_thread();
    set_step(STEP_DRAIN_JOB);
    append_line("[PandemoniumLoader] M3: first tick reached (GameEngine_Tick stub -> drain)");
}

/// Has a detoured `GameEngine_Tick` run yet?
pub fn first_tick_reached() -> bool {
    FIRST_TICK_REACHED.load(Ordering::Acquire)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_code_addresses() {
        let ranges = [("exe", 0x1000, 0x500), ("dll", 0x9000, 0x100)];
        assert_eq!(classify_code_address(0x1000, &ranges), Some(("exe", 0)));
        assert_eq!(classify_code_address(0x14ff, &ranges), Some(("exe", 0x4ff)));
        assert_eq!(classify_code_address(0x1500, &ranges), None);
        assert_eq!(classify_code_address(0x9010, &ranges), Some(("dll", 0x10)));
        assert_eq!(classify_code_address(0xfff, &ranges), None);
        assert_eq!(classify_code_address(5, &[("none", 0, 10)]), None);
    }
}
