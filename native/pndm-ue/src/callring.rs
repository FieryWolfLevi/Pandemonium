//! Lock-free, allocation-free ring of the last engine calls we made.
//!
//! Every engine call issued by our call path records a `begin` entry just
//! before it runs and an `end` entry right after it returns.  A crash handler
//! can dump the ring without taking a lock or touching the heap, so the report
//! shows which `Class:Function` on which object was in flight (a `begin`
//! without a matching `end` is the call that never returned).
//!
//! Layout: a fixed static array of [`RING_SLOTS`] slots, each with a fixed
//! name buffer of [`NAME_MAX`] bytes (longer names are truncated at a character
//! boundary).  Writers claim a unique sequence number with one `fetch_add`;
//! each slot is a tiny seqlock (sequence cleared, payload written, sequence
//! published), so readers never observe a half-written entry.

use core::sync::atomic::{fence, AtomicU32, AtomicU64, AtomicUsize, Ordering};

/// Number of calls remembered.
pub const RING_SLOTS: usize = 64;
/// Bytes kept of the `Class:Function` name.
pub const NAME_MAX: usize = 96;
const NAME_WORDS: usize = NAME_MAX / 8;

/// Which side of a call an entry describes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Begin,
    End,
}

impl Phase {
    pub fn as_str(self) -> &'static str {
        match self {
            Phase::Begin => "begin",
            Phase::End => "end",
        }
    }

    fn code(self) -> u32 {
        match self {
            Phase::Begin => 1,
            Phase::End => 2,
        }
    }

    fn from_code(code: u32) -> Option<Self> {
        match code {
            1 => Some(Phase::Begin),
            2 => Some(Phase::End),
            _ => None,
        }
    }
}

struct Slot {
    /// `BUSY` while a writer owns the slot, otherwise the entry's sequence.
    seq: AtomicU64,
    phase: AtomicU32,
    tid: AtomicU32,
    parms: AtomicU32,
    name_len: AtomicU32,
    object: AtomicUsize,
    function: AtomicUsize,
    name: [AtomicU64; NAME_WORDS],
}

impl Slot {
    const fn new() -> Self {
        Self {
            seq: AtomicU64::new(0),
            phase: AtomicU32::new(0),
            tid: AtomicU32::new(0),
            parms: AtomicU32::new(0),
            name_len: AtomicU32::new(0),
            object: AtomicUsize::new(0),
            function: AtomicUsize::new(0),
            name: [const { AtomicU64::new(0) }; NAME_WORDS],
        }
    }
}

/// `Slot::seq` marker while a writer owns the slot.
const BUSY: u64 = u64::MAX;
static COUNTER: AtomicU64 = AtomicU64::new(0);
static DROPPED: AtomicU64 = AtomicU64::new(0);
static SLOTS: [Slot; RING_SLOTS] = [const { Slot::new() }; RING_SLOTS];
/// Optional `fn() -> u32` returning the OS thread id (set by the loader).
static THREAD_ID_FN: AtomicUsize = AtomicUsize::new(0);
static NEXT_THREAD_ID: AtomicU32 = AtomicU32::new(1);

thread_local! {
    static FALLBACK_TID: core::cell::Cell<u32> = const { core::cell::Cell::new(0) };
}

/// Install the OS thread-id provider (the loader passes `GetCurrentThreadId`).
pub fn set_thread_id_fn(provider: fn() -> u32) {
    THREAD_ID_FN.store(provider as usize, Ordering::Release);
}

fn current_thread_id() -> u32 {
    let provider = THREAD_ID_FN.load(Ordering::Acquire);
    if provider != 0 {
        // SAFETY: the value was stored from a `fn() -> u32` by `set_thread_id_fn`.
        let provider: fn() -> u32 = unsafe { core::mem::transmute(provider) };
        return provider();
    }
    FALLBACK_TID.with(|cell| {
        if cell.get() == 0 {
            cell.set(NEXT_THREAD_ID.fetch_add(1, Ordering::Relaxed));
        }
        cell.get()
    })
}

/// One decoded ring entry.
#[derive(Clone, Copy)]
pub struct Entry {
    pub seq: u64,
    pub phase: Phase,
    pub tid: u32,
    pub parms_size: u32,
    pub object: usize,
    pub function: usize,
    name: [u8; NAME_MAX],
    name_len: usize,
}

impl Entry {
    pub const EMPTY: Entry = Entry {
        seq: 0,
        phase: Phase::Begin,
        tid: 0,
        parms_size: 0,
        object: 0,
        function: 0,
        name: [0; NAME_MAX],
        name_len: 0,
    };

    /// The recorded `Class:Function` text (truncated to [`NAME_MAX`] bytes).
    pub fn name(&self) -> &str {
        let bytes = &self.name[..self.name_len.min(NAME_MAX)];
        match core::str::from_utf8(bytes) {
            Ok(text) => text,
            Err(err) => core::str::from_utf8(&bytes[..err.valid_up_to()]).unwrap_or(""),
        }
    }
}

/// Longest prefix of `text` that fits `max` bytes on a character boundary.
fn truncated(text: &str, max: usize) -> &[u8] {
    if text.len() <= max {
        return text.as_bytes();
    }
    let mut end = max;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text.as_bytes()[..end]
}

/// Record one call event.  Lock-free and allocation-free.
pub fn record(phase: Phase, name: &str, object: usize, function: usize, parms_size: usize) {
    let seq = COUNTER.fetch_add(1, Ordering::AcqRel) + 1;
    let slot = &SLOTS[((seq - 1) % RING_SLOTS as u64) as usize];
    // Claim the slot exclusively.  A writer that is still inside the slot (it
    // was descheduled for a whole ring lap) keeps it; this event is dropped
    // rather than interleaved, and readers skip a busy slot.
    if slot.seq.swap(BUSY, Ordering::AcqRel) == BUSY {
        DROPPED.fetch_add(1, Ordering::Relaxed);
        return;
    }
    let bytes = truncated(name, NAME_MAX);
    for (index, word) in slot.name.iter().enumerate() {
        let mut packed = [0u8; 8];
        let start = index * 8;
        if start < bytes.len() {
            let end = (start + 8).min(bytes.len());
            packed[..end - start].copy_from_slice(&bytes[start..end]);
        }
        word.store(u64::from_le_bytes(packed), Ordering::Relaxed);
    }
    slot.name_len.store(bytes.len() as u32, Ordering::Relaxed);
    slot.phase.store(phase.code(), Ordering::Relaxed);
    slot.tid.store(current_thread_id(), Ordering::Relaxed);
    slot.parms.store(parms_size.min(u32::MAX as usize) as u32, Ordering::Relaxed);
    slot.object.store(object, Ordering::Relaxed);
    slot.function.store(function, Ordering::Relaxed);
    slot.seq.store(seq, Ordering::Release);
}

/// Events dropped because their slot was still owned by a stalled writer.
pub fn dropped() -> u64 {
    DROPPED.load(Ordering::Relaxed)
}

/// Number of events recorded since process start.
pub fn recorded() -> u64 {
    COUNTER.load(Ordering::Acquire)
}

/// Copy the most recent entries, oldest first (newest last), into `out`.
///
/// Returns how many entries were written.  Entries that are being rewritten
/// concurrently are skipped.  No allocation, no locks.
pub fn snapshot(out: &mut [Entry]) -> usize {
    let end = COUNTER.load(Ordering::Acquire);
    let want = out.len().min(RING_SLOTS) as u64;
    let first = end.saturating_sub(want) + 1;
    let mut written = 0usize;
    let mut seq = first;
    while seq <= end && written < out.len() {
        if let Some(entry) = read_slot(seq) {
            out[written] = entry;
            written += 1;
        }
        seq += 1;
    }
    written
}

fn read_slot(seq: u64) -> Option<Entry> {
    let slot = &SLOTS[((seq - 1) % RING_SLOTS as u64) as usize];
    if slot.seq.load(Ordering::Acquire) != seq {
        return None;
    }
    let mut entry = Entry::EMPTY;
    entry.seq = seq;
    entry.phase = Phase::from_code(slot.phase.load(Ordering::Relaxed))?;
    entry.tid = slot.tid.load(Ordering::Relaxed);
    entry.parms_size = slot.parms.load(Ordering::Relaxed);
    entry.object = slot.object.load(Ordering::Relaxed);
    entry.function = slot.function.load(Ordering::Relaxed);
    entry.name_len = (slot.name_len.load(Ordering::Relaxed) as usize).min(NAME_MAX);
    for (index, word) in slot.name.iter().enumerate() {
        let bytes = word.load(Ordering::Relaxed).to_le_bytes();
        entry.name[index * 8..index * 8 + 8].copy_from_slice(&bytes);
    }
    fence(Ordering::Acquire);
    if slot.seq.load(Ordering::Relaxed) != seq {
        return None;
    }
    Some(entry)
}

/// Optional sink for loader-level `ERROR` lines raised by pndm-ue itself
/// (for example a corrupted engine function pointer).  The loader installs one.
static ERROR_SINK: AtomicUsize = AtomicUsize::new(0);

/// Install the error-line sink (`crash::write_line` in the loader).
pub fn set_error_sink(sink: fn(&str)) {
    ERROR_SINK.store(sink as usize, Ordering::Release);
}

/// Send `line` to the installed sink, if any.
pub fn report_error(line: &str) {
    let sink = ERROR_SINK.load(Ordering::Acquire);
    if sink != 0 {
        // SAFETY: stored from a `fn(&str)` by `set_error_sink`.
        let sink: fn(&str) = unsafe { core::mem::transmute(sink) };
        sink(line);
    }
}

/// Serialises tests that share the process-wide ring.
#[cfg(test)]
pub(crate) static TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(test)]
mod tests {
    use super::*;

    fn lock() -> std::sync::MutexGuard<'static, ()> {
        TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn all() -> Vec<Entry> {
        let mut out = vec![Entry::EMPTY; RING_SLOTS];
        let n = snapshot(&mut out);
        out.truncate(n);
        out
    }

    #[test]
    fn records_begin_and_end_newest_last() {
        let _guard = lock();
        record(Phase::Begin, "KismetTextLibrary:Conv_StringToText", 0x1000, 0x2000, 0x20);
        record(Phase::End, "KismetTextLibrary:Conv_StringToText", 0x1000, 0x2000, 0x20);
        let entries = all();
        let last = entries[entries.len() - 1];
        let before = entries[entries.len() - 2];
        assert_eq!(before.phase, Phase::Begin);
        assert_eq!(last.phase, Phase::End);
        assert!(last.seq > before.seq);
        assert_eq!(last.name(), "KismetTextLibrary:Conv_StringToText");
        assert_eq!((last.object, last.function, last.parms_size), (0x1000, 0x2000, 0x20));
    }

    #[test]
    fn wraps_and_keeps_only_the_last_64() {
        let _guard = lock();
        let start = recorded();
        for index in 0..200usize {
            record(Phase::Begin, "A:B", index, index + 1, 0);
        }
        let entries = all();
        assert_eq!(entries.len(), RING_SLOTS);
        assert_eq!(entries[RING_SLOTS - 1].object, 199);
        assert_eq!(entries[0].object, 200 - RING_SLOTS);
        assert!(entries.windows(2).all(|pair| pair[0].seq + 1 == pair[1].seq));
        assert_eq!(recorded(), start + 200);
    }

    #[test]
    fn truncates_long_names_on_a_char_boundary() {
        let _guard = lock();
        let long = "é".repeat(200);
        record(Phase::End, &long, 1, 2, 3);
        let entries = all();
        let name = entries[entries.len() - 1].name();
        assert!(name.len() <= NAME_MAX);
        assert!(!name.is_empty());
        assert!(name.chars().all(|c| c == 'é'));
        let ascii = "x".repeat(300);
        record(Phase::End, &ascii, 1, 2, 3);
        let entries = all();
        assert_eq!(entries[entries.len() - 1].name().len(), NAME_MAX);
    }

    #[test]
    fn concurrent_producers_never_tear_an_entry() {
        let _guard = lock();
        let handles: Vec<_> = (0..4usize)
            .map(|thread| {
                std::thread::spawn(move || {
                    for index in 0..2000usize {
                        // object == function - 1 and the name encodes the thread.
                        let name = format!("T{thread}:Fn");
                        record(Phase::Begin, &name, index, index + 1, thread);
                    }
                })
            })
            .collect();
        let reader = std::thread::spawn(|| {
            for _ in 0..200 {
                for entry in all() {
                    assert_eq!(entry.function, entry.object + 1, "torn entry");
                    let expect = format!("T{}:Fn", entry.parms_size);
                    assert_eq!(entry.name(), expect, "torn name");
                }
            }
        });
        for handle in handles {
            handle.join().unwrap();
        }
        reader.join().unwrap();
        assert!(!all().is_empty());
    }
}
