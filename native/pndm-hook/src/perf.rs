//! Always-on, cheap frame-time profiling for the game-thread tick.
//!
//! The tick detour calls [`begin_tick`] before the queue/timer/key work and
//! [`end_tick`] afterwards.  The per-tick path only reads the monotonic clock
//! (`QueryPerformanceCounter` on Windows) and updates a few thread-local
//! counters plus relaxed atomics; it never takes a lock and never allocates.
//!
//! Once a second the accumulated window is turned into one CSV line.  The file
//! is only written while `<Win64>/PandemoniumLoader/perf` exists; the marker is checked
//! once at boot and then at most every five seconds with a cheap metadata call.
//! While that marker exists, every Lua->engine operation also feeds a
//! per-operation attribution window (hash-keyed, allocation only on the first
//! occurrence per second).  When a second's `ours_total` exceeds 100 ms the
//! twelve costliest operations, plus a synthetic `tick.native` bucket for work
//! outside Lua, are logged as `PERF top: <op> n=<count> ms=<total>`.
//! Independently of the file, a tick whose *our* work exceeds 8 ms logs one
//! WARN line, rate-limited to one every ten seconds, naming the work that ran.

use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};

/// How much time inside our own tick work triggers a WARN line.
pub const WARN_THRESHOLD_NANOS: u64 = 8_000_000;
/// Minimum spacing between "slow tick" WARN lines.
pub const WARN_INTERVAL_NANOS: u64 = 10_000_000_000;
/// One CSV row per second.
pub const FLUSH_INTERVAL_NANOS: u64 = 1_000_000_000;
/// The `perf` marker is re-checked at most this often.
pub const MARKER_CHECK_NANOS: u64 = 5_000_000_000;
/// A single Lua->engine operation slower than this is worth a WARN line.
pub const SLOW_CALL_NANOS: u64 = 5_000_000;
/// Minimum spacing between two SLOW lines for the same operation.
pub const SLOW_CALL_INTERVAL_NANOS: u64 = 10_000_000_000;

/// Header written to a new `perf.csv`.
pub const CSV_HEADER: &str = "unix_ms,frames,avg_ms,p99_ms,max_ms,ours_total_ms,ours_max_ms,lua_hooks_ms,lua_timers_ms,lua_notify_ms,pe_hook_count,notify_count";

const LUA_KINDS: usize = 5;
const STAGES: usize = 4;

/// One category of Lua entry measured by the profiler.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub enum EntryKind {
    /// A Lua pre/post hook callback (including native `Func` hooks).
    Hook = 0,
    /// `ExecuteWithDelay` / `LoopAsync` callback.
    Timer = 1,
    /// `NotifyOnNewObject` callback.
    Notify = 2,
    /// A key-bind callback.
    Keybind = 3,
    /// `ExecuteInGameThread` job callback.
    Job = 4,
}

/// A non-Lua stage of the tick body, used only to name slow-tick WARNs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub enum Stage {
    Queue = 0,
    Timers = 1,
    Keys = 2,
    Deferred = 3,
}

/// `extern "system" fn(pointer, length)` over a UTF-8 warning line.
pub type PerfLogger = extern "system" fn(*const u8, usize);

/// One aggregated one-second window.
#[derive(Debug, Clone, PartialEq)]
pub struct PerfSample {
    pub unix_ms: u64,
    pub frames: u64,
    pub avg_ms: f64,
    pub p99_ms: f64,
    pub max_ms: f64,
    pub ours_total_ms: f64,
    pub ours_max_ms: f64,
    pub lua_hooks_ms: f64,
    pub lua_timers_ms: f64,
    pub lua_notify_ms: f64,
    pub pe_hook_count: u64,
    pub notify_count: u64,
    /// Per-entry counts are useful to callers/tests even though the CSV only
    /// carries the three time columns.
    pub lua_hook_count: u64,
    pub lua_timer_count: u64,
    pub lua_notify_count: u64,
    pub lua_keybind_count: u64,
    /// Total time spent in every Lua entry (hook/timer/notify/key/job).  The
    /// attribution profiler subtracts this from `ours_total_ms` to report the
    /// uncategorised tick work as its own bucket.
    pub lua_entries_ms: f64,
}

impl PerfSample {
    /// The exact `perf.csv` row for this sample (without the trailing newline).
    pub fn csv_line(&self) -> String {
        format!(
            "{},{},{:.3},{:.3},{:.3},{:.3},{:.3},{:.3},{:.3},{:.3},{},{}",
            self.unix_ms,
            self.frames,
            self.avg_ms,
            self.p99_ms,
            self.max_ms,
            self.ours_total_ms,
            self.ours_max_ms,
            self.lua_hooks_ms,
            self.lua_timers_ms,
            self.lua_notify_ms,
            self.pe_hook_count,
            self.notify_count,
        )
    }
}

/// Pure aggregation state; public so the statistics can be unit-tested without
/// starting a tick or touching the filesystem.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct StatsWindow {
    tick_ns: Vec<u64>,
    ours_ns: Vec<u64>,
    lua_ns: [u64; LUA_KINDS],
    lua_count: [u64; LUA_KINDS],
    pe_hook_count: u64,
    notify_count: u64,
}

impl StatsWindow {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record one engine tick delta and the time spent in our tick body.
    pub fn record_tick(&mut self, delta_ns: u64, ours_ns: u64) {
        self.tick_ns.push(delta_ns);
        self.ours_ns.push(ours_ns);
    }

    /// Record one Lua entry of `kind`.
    pub fn record_entry(&mut self, kind: EntryKind, nanos: u64) {
        let index = kind as usize;
        self.lua_ns[index] = self.lua_ns[index].saturating_add(nanos);
        self.lua_count[index] = self.lua_count[index].saturating_add(1);
    }

    pub fn record_pe_hook(&mut self) {
        self.pe_hook_count = self.pe_hook_count.saturating_add(1);
    }

    pub fn record_notify(&mut self) {
        self.notify_count = self.notify_count.saturating_add(1);
    }

    /// Finish the window, drain it, and produce the one-second sample.
    pub fn sample(&mut self, unix_ms: u64) -> PerfSample {
        let frames = self.tick_ns.len() as u64;
        let tick_total: u64 = self.tick_ns.iter().copied().sum();
        let ours_total: u64 = self.ours_ns.iter().copied().sum();
        let ours_max = self.ours_ns.iter().copied().max().unwrap_or(0);

        let mut sorted = self.tick_ns.clone();
        sorted.sort_unstable();
        let max = sorted.last().copied().unwrap_or(0);
        let p99 = percentile(&sorted, 99);

        let sample = PerfSample {
            unix_ms,
            frames,
            avg_ms: if frames == 0 {
                0.0
            } else {
                nanos_to_ms(tick_total) / frames as f64
            },
            p99_ms: nanos_to_ms(p99),
            max_ms: nanos_to_ms(max),
            ours_total_ms: nanos_to_ms(ours_total),
            ours_max_ms: nanos_to_ms(ours_max),
            lua_hooks_ms: nanos_to_ms(self.lua_ns[EntryKind::Hook as usize]),
            lua_timers_ms: nanos_to_ms(self.lua_ns[EntryKind::Timer as usize]),
            lua_notify_ms: nanos_to_ms(self.lua_ns[EntryKind::Notify as usize]),
            pe_hook_count: self.pe_hook_count,
            notify_count: self.notify_count,
            lua_hook_count: self.lua_count[EntryKind::Hook as usize],
            lua_timer_count: self.lua_count[EntryKind::Timer as usize],
            lua_notify_count: self.lua_count[EntryKind::Notify as usize],
            lua_keybind_count: self.lua_count[EntryKind::Keybind as usize],
            lua_entries_ms: nanos_to_ms(self.lua_ns.iter().copied().sum()),
        };

        self.tick_ns.clear();
        self.ours_ns.clear();
        self.lua_ns = [0; LUA_KINDS];
        self.lua_count = [0; LUA_KINDS];
        self.pe_hook_count = 0;
        self.notify_count = 0;
        sample
    }

    fn set_counters(&mut self, lua_ns: [u64; LUA_KINDS], lua_count: [u64; LUA_KINDS]) {
        self.lua_ns = lua_ns;
        self.lua_count = lua_count;
    }
}

fn percentile(sorted: &[u64], percent: u64) -> u64 {
    if sorted.is_empty() {
        return 0;
    }
    // Nearest-rank: ceil(percent/100 * n) - 1, clamped to the array.
    let rank = ((sorted.len() as u128 * percent as u128).div_ceil(100)).max(1) as usize;
    sorted[rank.min(sorted.len()) - 1]
}

fn nanos_to_ms(nanos: u64) -> f64 {
    nanos as f64 / 1_000_000.0
}

// ---------------------------------------------------------------------------
// Per-operation attribution
// ---------------------------------------------------------------------------

/// One aggregated Lua->engine operation in the current one-second window.
#[derive(Debug, Clone)]
struct OpEntry {
    label: String,
    count: u64,
    nanos: u64,
}

/// Thread-local operation window.  Only the game thread records operations and
/// it is also the thread that flushes them, so no lock is needed.
#[derive(Default)]
struct OpWindow {
    entries: HashMap<u64, OpEntry>,
}

impl OpWindow {
    fn record(&mut self, key: u64, op: &str, parts: &[&str], separator: char, nanos: u64) {
        if let Some(entry) = self.entries.get_mut(&key) {
            entry.count = entry.count.saturating_add(1);
            entry.nanos = entry.nanos.saturating_add(nanos);
            return;
        }
        self.entries.insert(
            key,
            OpEntry {
                label: op_label(op, parts, separator),
                count: 1,
                nanos,
            },
        );
    }

    fn take(&mut self) -> Vec<OpEntry> {
        self.entries.drain().map(|(_, entry)| entry).collect()
    }
}

thread_local! {
    static OPS: RefCell<OpWindow> = RefCell::new(OpWindow::default());
}

/// Is the attribution file (`<Win64>/PandemoniumLoader/perf`) currently present?
///
/// The marker is refreshed at boot and at most every five seconds, so this is a
/// single relaxed atomic load on the hot path.
pub fn enabled() -> bool {
    ENABLED.load(Ordering::Acquire)
}

fn op_label(op: &str, parts: &[&str], separator: char) -> String {
    let mut label =
        String::with_capacity(op.len() + 1 + parts.iter().map(|p| p.len() + 1).sum::<usize>());
    label.push_str(op);
    if !parts.is_empty() {
        label.push(' ');
        for (index, part) in parts.iter().enumerate() {
            if index != 0 {
                label.push(separator);
            }
            label.push_str(part);
        }
    }
    label
}

fn op_hash(op: &str, parts: &[&str], separator: char) -> u64 {
    const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    fn feed(hash: &mut u64, bytes: &[u8]) {
        for byte in bytes {
            *hash ^= u64::from(*byte);
            *hash = hash.wrapping_mul(PRIME);
        }
    }

    let mut hash = OFFSET;
    feed(&mut hash, op.as_bytes());
    feed(&mut hash, &[0xff, separator as u8]);
    for part in parts {
        feed(&mut hash, part.as_bytes());
        feed(&mut hash, &[0xfe]);
    }
    hash
}

/// Record one completed Lua->engine operation for the attribution window.
///
/// `op` is the category (`property.get`, `call`, `FindFirstOf`, ...) and
/// `parts` its label components.  The key is a hash of the text, so a repeated
/// operation does not allocate; the display label is built once per second.
/// When the `perf` marker is absent this is a single atomic load.
pub fn record_op(op: &str, parts: &[&str], nanos: u64) {
    record_op_sep(op, parts, '.', nanos);
}

/// [`record_op`] with an explicit separator between label components.
pub fn record_op_sep(op: &str, parts: &[&str], separator: char, nanos: u64) {
    if !enabled() {
        return;
    }
    let key = op_hash(op, parts, separator);
    OPS.with(|cell| {
        cell.borrow_mut().record(key, op, parts, separator, nanos);
    });
}

fn flush_ops(sample: &PerfSample) {
    let entries = OPS.with(|cell| cell.borrow_mut().take());
    if sample.ours_total_ms <= 100.0 {
        return;
    }
    let mut rows = entries
        .into_iter()
        .map(|entry| (entry.label, entry.count, entry.nanos))
        .collect::<Vec<_>>();

    // Everything inside our tick that is not a Lua entry (the queue/timer/key
    // drain, detours and any uninstrumented native work) gets its own bucket.
    let lua_ns = (sample.lua_entries_ms.max(0.0) * 1_000_000.0) as u64;
    let ours_ns = (sample.ours_total_ms.max(0.0) * 1_000_000.0) as u64;
    let native_ns = ours_ns.saturating_sub(lua_ns);
    if native_ns > 0 {
        rows.push(("tick.native".to_string(), 1, native_ns));
    }

    rows.sort_by_key(|a| std::cmp::Reverse(a.2));
    for (label, count, nanos) in rows.into_iter().take(12) {
        let line = format!("PERF top: {label} n={count} ms={:.3}", nanos_to_ms(nanos));
        report(&line);
    }
}

// ---------------------------------------------------------------------------
// Process-wide state
// ---------------------------------------------------------------------------

static DIRECTORY: OnceLock<PathBuf> = OnceLock::new();
static ENABLED: AtomicBool = AtomicBool::new(false);
static LOGGER: AtomicUsize = AtomicUsize::new(0);
static LAST_MARKER_CHECK: AtomicU64 = AtomicU64::new(0);
static LAST_FLUSH: AtomicU64 = AtomicU64::new(0);
static LAST_WARN: AtomicU64 = AtomicU64::new(0);

static LUA_NS: [AtomicU64; LUA_KINDS] = [const { AtomicU64::new(0) }; LUA_KINDS];
static LUA_COUNT: [AtomicU64; LUA_KINDS] = [const { AtomicU64::new(0) }; LUA_KINDS];
static PE_HOOKS: AtomicU64 = AtomicU64::new(0);
static NOTIFICATIONS: AtomicU64 = AtomicU64::new(0);
/// Last SLOW log time per `operation name`, so a hot slow lookup cannot flood
/// the log (one line per operation every ten seconds).
static SLOW_LOGGED: OnceLock<Mutex<HashMap<String, u64>>> = OnceLock::new();

struct TickState {
    last_tick_ns: Option<u64>,
    start_ns: u64,
    active: bool,
    tick_ns: Vec<u64>,
    ours_ns: Vec<u64>,
    lua_count: [u32; LUA_KINDS],
    stage_count: [u32; STAGES],
}

thread_local! {
    static TICK: RefCell<TickState> = const { RefCell::new(TickState {
        last_tick_ns: None,
        start_ns: 0,
        active: false,
        tick_ns: Vec::new(),
        ours_ns: Vec::new(),
        lua_count: [0; LUA_KINDS],
        stage_count: [0; STAGES],
    }) };
}

/// Point the profiler at `<Win64>/PandemoniumLoader`.
///
/// Called once during loader boot.  The marker is checked immediately so a
/// `perf` file that was already present is honoured from the first tick.
pub fn set_directory(directory: impl Into<PathBuf>) {
    let directory = directory.into();
    let _ = DIRECTORY.set(directory);
    LAST_MARKER_CHECK.store(0, Ordering::Relaxed);
    refresh_marker(now_nanos(), true);
}

/// Install the logger used for slow-tick WARN lines.  Pass `0` to disable it.
pub fn set_logger(logger: PerfLogger) {
    LOGGER.store(logger as usize, Ordering::Release);
}

pub fn clear_logger() {
    LOGGER.store(0, Ordering::Release);
}

/// Monotonic nanoseconds.  On Windows this is `QueryPerformanceCounter`.
pub fn now_nanos() -> u64 {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Performance::{
            QueryPerformanceCounter, QueryPerformanceFrequency,
        };
        static FREQUENCY: OnceLock<u64> = OnceLock::new();
        let frequency = *FREQUENCY.get_or_init(|| {
            let mut value = 0i64;
            // SAFETY: the pointer is valid for the duration of the call.
            let ok = unsafe { QueryPerformanceFrequency(&mut value) };
            if ok == 0 || value <= 0 {
                1
            } else {
                value as u64
            }
        });
        let mut counter = 0i64;
        // SAFETY: the pointer is valid for the duration of the call.
        unsafe {
            QueryPerformanceCounter(&mut counter);
        }
        let counter = counter.max(0) as u128;
        ((counter * 1_000_000_000u128) / frequency as u128) as u64
    }
    #[cfg(not(windows))]
    {
        use std::sync::OnceLock;
        use std::time::Instant;
        static EPOCH: OnceLock<Instant> = OnceLock::new();
        EPOCH.get_or_init(Instant::now).elapsed().as_nanos() as u64
    }
}

/// Start measuring one detoured engine tick.
pub fn begin_tick() {
    let now = now_nanos();
    TICK.with(|cell| {
        let mut state = cell.borrow_mut();
        if let Some(last) = state.last_tick_ns {
            state.tick_ns.push(now.saturating_sub(last));
        }
        state.last_tick_ns = Some(now);
        state.start_ns = now;
        state.active = true;
        state.lua_count = [0; LUA_KINDS];
        state.stage_count = [0; STAGES];
    });
}

/// Finish the tick: record our work, emit a slow-tick WARN if needed, and
/// flush the one-second window when it is due.
pub fn end_tick() {
    let now = now_nanos();
    let mut warning = None;
    let mut flush = None;

    TICK.with(|cell| {
        let mut state = cell.borrow_mut();
        if !state.active {
            return;
        }
        let ours = now.saturating_sub(state.start_ns);
        state.active = false;
        state.ours_ns.push(ours);

        if ours >= WARN_THRESHOLD_NANOS {
            let last = LAST_WARN.load(Ordering::Relaxed);
            if last == 0 || now.saturating_sub(last) >= WARN_INTERVAL_NANOS {
                LAST_WARN.store(now, Ordering::Relaxed);
                warning = Some(slow_tick_warning(ours, &state));
            }
        }

        let last_flush = LAST_FLUSH.load(Ordering::Relaxed);
        if last_flush == 0 || now.saturating_sub(last_flush) >= FLUSH_INTERVAL_NANOS {
            LAST_FLUSH.store(now, Ordering::Relaxed);
            flush = Some((
                core::mem::take(&mut state.tick_ns),
                core::mem::take(&mut state.ours_ns),
            ));
        }
    });

    if let Some((tick_ns, ours_ns)) = flush {
        refresh_marker(now, false);
        let sample = build_sample(tick_ns, ours_ns);
        write_sample(&sample);
        flush_ops(&sample);
    }
    if let Some(line) = warning {
        report(&line);
    }
}

/// Record one Lua entry (count and time) for the current second.
pub fn record_entry(kind: EntryKind, nanos: u64) {
    let index = kind as usize;
    LUA_NS[index].fetch_add(nanos, Ordering::Relaxed);
    LUA_COUNT[index].fetch_add(1, Ordering::Relaxed);
    TICK.with(|cell| {
        let mut state = cell.borrow_mut();
        if state.active {
            state.lua_count[index] = state.lua_count[index].saturating_add(1);
        }
    });
}

/// Record one `ProcessEvent` pre/post callback invocation.
pub fn record_pe_hook() {
    PE_HOOKS.fetch_add(1, Ordering::Relaxed);
}

/// Report one Lua->engine operation that took `nanos`.
///
/// Every operation over [`SLOW_CALL_NANOS`] is logged as
/// `SLOW <op> <name> <ms>`.  The same `(op, name)` pair is logged at most once
/// per [`SLOW_CALL_INTERVAL_NANOS`], so a poll running a slow lookup every
/// frame still yields a readable log.  Allocation and the mutex only happen on
/// the slow path; ordinary calls pay just the `now_nanos()` reads at the call
/// site.
pub fn record_slow_call(op: &str, name: &str, nanos: u64) {
    if nanos < SLOW_CALL_NANOS {
        return;
    }
    let now = now_nanos();
    let key = format!("{op} {name}");
    let logged = SLOW_LOGGED.get_or_init(|| Mutex::new(HashMap::new()));
    {
        let mut logged = match logged.lock() {
            Ok(logged) => logged,
            Err(poisoned) => poisoned.into_inner(),
        };
        if let Some(last) = logged.get(&key) {
            if now.saturating_sub(*last) < SLOW_CALL_INTERVAL_NANOS {
                return;
            }
        }
        logged.insert(key, now);
    }
    let line = format!("SLOW {op} {name} {}", nanos as f64 / 1_000_000.0);
    report(&line);
}

/// Record one delivered `NotifyOnNewObject` callback.
pub fn record_notify() {
    NOTIFICATIONS.fetch_add(1, Ordering::Relaxed);
}

/// Mark a non-Lua stage as having run `count` times/items in this tick.
pub fn record_stage(stage: Stage, count: usize) {
    if count == 0 {
        return;
    }
    TICK.with(|cell| {
        let mut state = cell.borrow_mut();
        if state.active {
            let slot = &mut state.stage_count[stage as usize];
            *slot = slot.saturating_add(count.min(u32::MAX as usize) as u32);
        }
    });
}

fn slow_tick_warning(ours: u64, state: &TickState) -> String {
    let mut detail = String::new();
    let mut push = |name: &str, count: u32| {
        if count == 0 {
            return;
        }
        if !detail.is_empty() {
            detail.push_str(", ");
        }
        let _ = write!(detail, "{name}={count}");
    };
    push("queue", state.stage_count[Stage::Queue as usize]);
    push("timers", state.stage_count[Stage::Timers as usize]);
    push("keys", state.stage_count[Stage::Keys as usize]);
    push("deferred", state.stage_count[Stage::Deferred as usize]);
    push("hooks", state.lua_count[EntryKind::Hook as usize]);
    push("lua_timers", state.lua_count[EntryKind::Timer as usize]);
    push("notify", state.lua_count[EntryKind::Notify as usize]);
    push("keybinds", state.lua_count[EntryKind::Keybind as usize]);
    push("jobs", state.lua_count[EntryKind::Job as usize]);
    if detail.is_empty() {
        detail.push_str("tick body");
    }
    format!(
        "PandemoniumLoader WARN: tick work {:.2} ms ({detail})",
        nanos_to_ms(ours)
    )
}

fn build_sample(tick_ns: Vec<u64>, ours_ns: Vec<u64>) -> PerfSample {
    let mut window = StatsWindow::new();
    window.tick_ns = tick_ns;
    window.ours_ns = ours_ns;
    let mut lua_ns = [0u64; LUA_KINDS];
    let mut lua_count = [0u64; LUA_KINDS];
    for index in 0..LUA_KINDS {
        lua_ns[index] = LUA_NS[index].swap(0, Ordering::Relaxed);
        lua_count[index] = LUA_COUNT[index].swap(0, Ordering::Relaxed);
    }
    window.set_counters(lua_ns, lua_count);
    window.pe_hook_count = PE_HOOKS.swap(0, Ordering::Relaxed);
    window.notify_count = NOTIFICATIONS.swap(0, Ordering::Relaxed);
    window.sample(unix_ms())
}

fn refresh_marker(now: u64, force: bool) {
    let last = LAST_MARKER_CHECK.load(Ordering::Relaxed);
    if !force && last != 0 && now.saturating_sub(last) < MARKER_CHECK_NANOS {
        return;
    }
    LAST_MARKER_CHECK.store(now, Ordering::Relaxed);
    let enabled = DIRECTORY
        .get()
        .map(|directory| directory.join("perf").is_file())
        .unwrap_or(false);
    ENABLED.store(enabled, Ordering::Release);
}

fn write_sample(sample: &PerfSample) {
    if !ENABLED.load(Ordering::Acquire) {
        return;
    }
    let Some(directory) = DIRECTORY.get() else {
        return;
    };
    let path = directory.join("perf.csv");
    let empty = fs::metadata(&path)
        .map(|metadata| metadata.len() == 0)
        .unwrap_or(true);
    // A plain append handle; no per-line FlushFileBuffers/fsync.  Losing at most
    // the last second of a diagnostic CSV is preferable to slowing the frame.
    let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) else {
        return;
    };
    if empty {
        let _ = file.write_all(CSV_HEADER.as_bytes());
        let _ = file.write_all(b"\n");
    }
    let _ = file.write_all(sample.csv_line().as_bytes());
    let _ = file.write_all(b"\n");
}

fn report(line: &str) {
    let address = LOGGER.load(Ordering::Acquire);
    if address == 0 {
        return;
    }
    // SAFETY: `set_logger` only stores the address of a `PerfLogger`, and the
    // referenced function lives for the process lifetime.
    let logger: PerfLogger = unsafe { core::mem::transmute(address) };
    logger(line.as_ptr(), line.len());
}

fn unix_ms() -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(value: f64) -> u64 {
        (value * 1_000_000.0) as u64
    }

    #[test]
    fn operation_labels_and_aggregation_are_stable() {
        assert_eq!(
            op_label("property.get", &["WB_Title_C", "Text"], '.'),
            "property.get WB_Title_C.Text"
        );
        assert_eq!(
            op_label("call", &["WB_Title_C", "GetText"], ':'),
            "call WB_Title_C:GetText"
        );
        assert_eq!(op_label("keys.pump", &[], '.'), "keys.pump");

        let mut window = OpWindow::default();
        let key = op_hash("property.get", &["C", "P"], '.');
        window.record(key, "property.get", &["C", "P"], '.', ms(1.0));
        window.record(key, "property.get", &["C", "P"], '.', ms(2.0));
        let entries = window.take();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].label, "property.get C.P");
        assert_eq!(entries[0].count, 2);
        assert_eq!(entries[0].nanos, ms(3.0));
        assert!(window.take().is_empty());
    }

    #[test]
    fn slow_call_threshold_and_rate_limit_are_cheap_and_safe() {
        // Below the threshold nothing is allocated or logged.
        record_slow_call("property.get", "WidgetTree", SLOW_CALL_NANOS - 1);
        // At/above the threshold the call is recorded once; the second call
        // within the interval is suppressed (the map is process-wide, so use a
        // unique name).
        record_slow_call("test.slow", "unique-once", SLOW_CALL_NANOS);
        record_slow_call("test.slow", "unique-once", SLOW_CALL_NANOS);
        let logged = SLOW_LOGGED
            .get()
            .expect("slow-call map")
            .lock()
            .expect("not poisoned");
        assert!(logged.contains_key("test.slow unique-once"));
    }

    #[test]
    fn aggregation_computes_average_p99_and_max() {
        let mut window = StatsWindow::new();
        for value in [2.0, 4.0, 6.0, 8.0, 10.0] {
            window.record_tick(ms(value), ms(0.5));
        }
        window.record_tick(ms(1.0), ms(1.0));
        let sample = window.sample(123);
        assert_eq!(sample.frames, 6);
        assert!((sample.avg_ms - (31.0 / 6.0)).abs() < 0.001);
        assert!((sample.p99_ms - 10.0).abs() < 0.001);
        assert!((sample.max_ms - 10.0).abs() < 0.001);
        assert!((sample.ours_total_ms - 3.5).abs() < 0.001);
        assert!((sample.ours_max_ms - 1.0).abs() < 0.001);
        assert_eq!(sample.unix_ms, 123);
    }

    #[test]
    fn p99_uses_nearest_rank() {
        let mut window = StatsWindow::new();
        for value in 1..=100 {
            window.record_tick(ms(value as f64), 0);
        }
        let sample = window.sample(0);
        assert_eq!(sample.frames, 100);
        assert!((sample.avg_ms - 50.5).abs() < 0.001);
        assert!((sample.p99_ms - 99.0).abs() < 0.001);
        assert!((sample.max_ms - 100.0).abs() < 0.001);
    }

    #[test]
    fn per_entry_totals_and_counts_are_kept_separately() {
        let mut window = StatsWindow::new();
        window.record_entry(EntryKind::Hook, ms(3.0));
        window.record_entry(EntryKind::Hook, ms(4.0));
        window.record_entry(EntryKind::Timer, ms(1.5));
        window.record_entry(EntryKind::Notify, ms(2.0));
        window.record_entry(EntryKind::Keybind, ms(0.25));
        window.record_pe_hook();
        window.record_pe_hook();
        window.record_notify();
        let sample = window.sample(7);
        assert!((sample.lua_hooks_ms - 7.0).abs() < 0.001);
        assert!((sample.lua_timers_ms - 1.5).abs() < 0.001);
        assert!((sample.lua_notify_ms - 2.0).abs() < 0.001);
        assert_eq!(sample.lua_hook_count, 2);
        assert_eq!(sample.lua_timer_count, 1);
        assert_eq!(sample.lua_notify_count, 1);
        assert_eq!(sample.lua_keybind_count, 1);
        assert_eq!(sample.pe_hook_count, 2);
        assert_eq!(sample.notify_count, 1);
    }

    #[test]
    fn sample_drains_the_window() {
        let mut window = StatsWindow::new();
        window.record_tick(ms(1.0), ms(0.1));
        window.record_entry(EntryKind::Hook, ms(0.2));
        window.record_notify();
        let first = window.sample(1);
        let second = window.sample(2);
        assert_eq!(first.frames, 1);
        assert_eq!(first.lua_hook_count, 1);
        assert_eq!(first.notify_count, 1);
        assert_eq!(second.frames, 0);
        assert_eq!(second.lua_hook_count, 0);
        assert_eq!(second.notify_count, 0);
        assert!((second.avg_ms - 0.0).abs() < f64::EPSILON);
    }

    #[test]
    fn csv_line_has_all_twelve_columns() {
        let mut window = StatsWindow::new();
        window.record_tick(ms(16.0), ms(0.5));
        let sample = window.sample(42);
        let line = sample.csv_line();
        let fields: Vec<&str> = line.split(',').collect();
        assert_eq!(fields.len(), 12);
        assert_eq!(fields[0], "42");
        assert_eq!(fields[1], "1");
        assert_eq!(CSV_HEADER.split(',').count(), fields.len());
    }
}
