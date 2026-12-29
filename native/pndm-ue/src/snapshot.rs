//! Epoch-protected immutable snapshots for the native callback registries.
//!
//! Writers build a new table and publish it with a single atomic swap.  A
//! removed table is not freed immediately: it is retired at the current
//! domain epoch and only reclaimed once every reader in that domain that
//! could still hold it has left its critical section.  Readers take a guard
//! first, then load the current pointer; the guard keeps the table alive
//! across callbacks, re-entrant dispatch, self-unregister and deferred
//! (queued) callback clones.  Domains are independent, so a reader of one
//! registry never delays reclamation in another registry.
//!
//! The read side uses a thread-local depth counter per domain (so nested
//! dispatch is safe) and one atomic store when the outermost reader enters
//! or leaves that domain.  Reader entry and snapshot loads do no allocation
//! after the first use of a domain and take no lock.  That is not true of
//! reader exits once a retired table is pinned (`retired_count != 0`):
//! `reclaim()` then records a pending request under `pending`, and an exit
//! that takes the gate locks `pending`, `retired` and `threads`, scans all
//! reader records and allocates `Vec`s for the ready and kept tables.  An
//! exit that finds the gate busy still locks `pending` (and retries once).
//! Only while `retired_count == 0` is a reader exit an allocation-free,
//! lock-free early return.
//!
//! Reclamation runs when a reader exits, after a writer releases its lock,
//! or when a registry is dropped.  A writer's reclamation guard is declared
//! before its gate and write-lock guards, so it still runs after those locks
//! are released if the writer block unwinds.  The reader scan and retired-list drain
//! are both taken while holding the retired-list lock, and writers and
//! reclamation share a per-domain gate, so captured-value destructors
//! never run while a writer holds a registry lock.  Captured destructors
//! do run while this domain's gate is held: a destructor that blocks on
//! another thread's writer in the same domain, or cross-domain destructor
//! cycles between two domains, can deadlock (see the handoff limits).
//! Readers never wait on the writer gate: a failed gate attempt records a
//! pending request before its retry, the gate owner checks that
//! request/rescans before releasing the gate, and a requester that races
//! the release adopts the freed gate on its retry.

use std::cell::RefCell;
use std::marker::PhantomData;
use std::ops::Deref;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicPtr, AtomicU64, AtomicUsize, Ordering};
#[cfg(test)]
use std::sync::Arc;
#[cfg(test)]
use std::sync::Condvar;
use std::sync::Mutex;

/// A reader not inside a critical section.
const INACTIVE: u64 = u64::MAX;

struct ThreadRecord {
    /// Domain epoch observed by this thread, or [`INACTIVE`].
    epoch: AtomicU64,
}

struct LocalSlot {
    domain: u64,
    record: &'static ThreadRecord,
    depth: u32,
}

struct LocalState {
    /// Entries live for the process lifetime, so a `ReaderGuard` can keep a
    /// stable slot pointer across nested access to another domain.
    slots: Vec<&'static mut LocalSlot>,
}

impl LocalState {
    const fn new() -> Self {
        Self { slots: Vec::new() }
    }
}

impl Drop for LocalState {
    fn drop(&mut self) {
        // Do not call `reclaim()` here: other thread-local slots may already
        // be destroyed.  A leaked reader guard must not block a domain
        // forever, so clear the announcements; the next operation reclaims.
        for slot in &self.slots {
            slot.record.epoch.store(INACTIVE, Ordering::SeqCst);
        }
    }
}

struct Retired {
    epoch: u64,
    ptr: usize,
    /// Type-erased `Box<T>` destructor.  Called without any lock held.
    drop: unsafe fn(usize),
}

#[cfg(test)]
pub(crate) struct ReclaimControl {
    state: Mutex<ReclaimControlState>,
    wake: Condvar,
}

#[cfg(test)]
#[derive(Default)]
struct ReclaimControlState {
    pause_reclaim: bool,
    reclaim_paused: bool,
    release_reclaim: bool,
    pause_reader: bool,
    reader_paused: bool,
    release_reader: bool,
    pause_writer: bool,
    writer_paused: bool,
    release_writer: bool,
    pause_owner: bool,
    owner_paused: bool,
    release_owner: bool,
    pause_retry: bool,
    retry_paused: bool,
    release_retry: bool,
    panic_writer_once: bool,
}

#[cfg(test)]
impl ReclaimControl {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(ReclaimControlState::default()),
            wake: Condvar::new(),
        })
    }

    pub(crate) fn pause_reclaim(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.pause_reclaim = true;
        state.reclaim_paused = false;
        state.release_reclaim = false;
    }

    pub(crate) fn pause_reader(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.pause_reader = true;
        state.reader_paused = false;
        state.release_reader = false;
    }

    pub(crate) fn wait_reclaim_paused(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        while !state.reclaim_paused {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    pub(crate) fn wait_reader_paused(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        while !state.reader_paused {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    pub(crate) fn release_reclaim(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.release_reclaim = true;
        self.wake.notify_all();
    }

    pub(crate) fn release_reader(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.release_reader = true;
        self.wake.notify_all();
    }

    pub(crate) fn pause_writer(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.pause_writer = true;
        state.writer_paused = false;
        state.release_writer = false;
    }

    pub(crate) fn panic_writer_once(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.panic_writer_once = true;
    }

    pub(crate) fn wait_writer_paused(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        while !state.writer_paused {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    pub(crate) fn release_writer(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.release_writer = true;
        self.wake.notify_all();
    }

    pub(crate) fn pause_owner(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.pause_owner = true;
        state.owner_paused = false;
        state.release_owner = false;
    }

    pub(crate) fn wait_owner_paused(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        while !state.owner_paused {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    pub(crate) fn release_owner(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.release_owner = true;
        self.wake.notify_all();
    }

    pub(crate) fn pause_retry(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.pause_retry = true;
        state.retry_paused = false;
        state.release_retry = false;
    }

    pub(crate) fn wait_retry_paused(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        while !state.retry_paused {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    pub(crate) fn release_retry(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        state.release_retry = true;
        self.wake.notify_all();
    }

    fn retry_hook(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if !state.pause_retry {
            return;
        }
        state.pause_retry = false;
        state.retry_paused = true;
        self.wake.notify_all();
        while !state.release_retry {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    fn reclaim_hook(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if !state.pause_reclaim {
            return;
        }
        state.pause_reclaim = false;
        state.reclaim_paused = true;
        self.wake.notify_all();
        while !state.release_reclaim {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    fn reader_hook(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if !state.pause_reader {
            return;
        }
        state.pause_reader = false;
        state.reader_paused = true;
        self.wake.notify_all();
        while !state.release_reader {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    fn writer_hook(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if state.panic_writer_once {
            state.panic_writer_once = false;
            drop(state);
            panic!("test writer panic");
        }
        if !state.pause_writer {
            return;
        }
        state.pause_writer = false;
        state.writer_paused = true;
        self.wake.notify_all();
        while !state.release_writer {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }

    fn owner_hook(&self) {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if !state.pause_owner {
            return;
        }
        state.pause_owner = false;
        state.owner_paused = true;
        self.wake.notify_all();
        while !state.release_owner {
            state = self
                .wake
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
    }
}

#[cfg(test)]
pub(crate) fn exercise_reclaim_race(
    control: Arc<ReclaimControl>,
    reclaimer: impl FnOnce() + Send + 'static,
    reader: impl FnOnce() + Send + 'static,
    retire: impl FnOnce(),
    drops: Arc<AtomicUsize>,
) -> (usize, usize) {
    let reclaim_thread = std::thread::spawn(reclaimer);
    control.wait_reclaim_paused();
    control.pause_reader();
    let reader_thread = std::thread::spawn(reader);
    control.wait_reader_paused();
    retire();
    control.release_reclaim();
    reclaim_thread.join().unwrap();
    let observed = drops.load(Ordering::SeqCst);
    control.release_reader();
    reader_thread.join().unwrap();
    let after = drops.load(Ordering::SeqCst);
    (observed, after)
}

#[cfg(test)]
pub(crate) fn exercise_writer_pause(
    control: Arc<ReclaimControl>,
    writer: impl FnOnce() + Send + 'static,
    reclaim: impl FnOnce(),
    drops: Arc<AtomicUsize>,
) -> (usize, usize, usize) {
    control.pause_writer();
    let writer_thread = std::thread::spawn(writer);
    control.wait_writer_paused();
    let before = drops.load(Ordering::SeqCst);
    reclaim();
    let during = drops.load(Ordering::SeqCst);
    control.release_writer();
    writer_thread.join().unwrap();
    let after = drops.load(Ordering::SeqCst);
    (before, during, after)
}

#[cfg(test)]
pub(crate) fn exercise_reader_exit_during_owner_scan(
    control: Arc<ReclaimControl>,
    reader: impl FnOnce() + Send + 'static,
    retire: impl FnOnce(),
    owner: impl FnOnce() + Send + 'static,
    drops: Arc<AtomicUsize>,
) -> (usize, usize) {
    control.pause_reader();
    let reader_thread = std::thread::spawn(reader);
    control.wait_reader_paused();
    retire();
    control.pause_owner();
    let owner_thread = std::thread::spawn(owner);
    control.wait_owner_paused();
    control.release_reader();
    reader_thread.join().unwrap();
    let after_exit = drops.load(Ordering::SeqCst);
    control.release_owner();
    owner_thread.join().unwrap();
    let after_owner = drops.load(Ordering::SeqCst);
    (after_exit, after_owner)
}

#[cfg(test)]
pub(crate) fn exercise_requester_retry_adopts_released_gate(
    control: Arc<ReclaimControl>,
    reader: impl FnOnce() + Send + 'static,
    retire: impl FnOnce(),
    owner: impl FnOnce() + Send + 'static,
    requester: impl FnOnce() + Send + 'static,
    drops: Arc<AtomicUsize>,
) -> (usize, usize, usize) {
    control.pause_reader();
    let reader_thread = std::thread::spawn(reader);
    control.wait_reader_paused();
    retire();
    control.pause_owner();
    let owner_thread = std::thread::spawn(owner);
    control.wait_owner_paused();
    control.pause_retry();
    let requester_thread = std::thread::spawn(requester);
    control.wait_retry_paused();
    control.release_owner();
    owner_thread.join().unwrap();
    control.release_retry();
    requester_thread.join().unwrap();
    let while_reader_held = drops.load(Ordering::SeqCst);
    control.release_reader();
    reader_thread.join().unwrap();
    let after_reader_exit = drops.load(Ordering::SeqCst);
    (
        while_reader_held,
        after_reader_exit,
        drops.load(Ordering::SeqCst),
    )
}

static NEXT_DOMAIN_ID: AtomicU64 = AtomicU64::new(1);

/// One registry's snapshot/reclamation domain.  It is independent of every
/// other registry: unrelated readers never hold back this domain's retired
/// tables.
pub(crate) struct Domain {
    id: AtomicU64,
    epoch: AtomicU64,
    threads: Mutex<Vec<&'static ThreadRecord>>,
    retired: Mutex<Vec<Retired>>,
    retired_count: AtomicUsize,
    /// Serialises writers and reclamation/destruction.  Writers hold this
    /// before their registry lock and publishing; a reclaimer only runs while
    /// holding it, so captured destructors never run while any writer holds
    /// the registry lock.  Reentrant writer calls from a destructor are
    /// allowed on the thread that already owns the gate.
    gate: Mutex<()>,
    /// Handoff request from a reclaimer that could not take the gate.
    /// The request is stored before the retry/`try_lock`; the gate owner
    /// checks it under this mutex before releasing the gate, and a requester
    /// that races the release retries after storing it.
    pending: Mutex<bool>,
    #[cfg(test)]
    control: Mutex<Option<Arc<ReclaimControl>>>,
}

impl Domain {
    pub(crate) const fn new() -> Self {
        Self {
            id: AtomicU64::new(0),
            epoch: AtomicU64::new(0),
            threads: Mutex::new(Vec::new()),
            retired: Mutex::new(Vec::new()),
            retired_count: AtomicUsize::new(0),
            gate: Mutex::new(()),
            pending: Mutex::new(false),
            #[cfg(test)]
            control: Mutex::new(None),
        }
    }

    #[cfg(test)]
    pub(crate) fn set_test_control(&self, control: Arc<ReclaimControl>) {
        *self
            .control
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = Some(control);
    }

    #[cfg(test)]
    fn test_control(&self) -> Option<Arc<ReclaimControl>> {
        self.control
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .clone()
    }

    #[cfg(test)]
    fn pause_reclaim_hook(&self) {
        if let Some(control) = self.test_control() {
            control.reclaim_hook();
        }
    }

    #[cfg(test)]
    fn pause_reader_hook(&self) {
        if let Some(control) = self.test_control() {
            control.reader_hook();
        }
    }

    #[cfg(test)]
    fn pause_writer_hook(&self) {
        if let Some(control) = self.test_control() {
            control.writer_hook();
        }
    }

    #[cfg(test)]
    fn pause_owner_hook(&self) {
        if let Some(control) = self.test_control() {
            control.owner_hook();
        }
    }

    #[cfg(test)]
    fn pause_retry_hook(&self) {
        if let Some(control) = self.test_control() {
            control.retry_hook();
        }
    }

    fn gate_held_by_current_thread(&self) -> bool {
        let ptr = self as *const Domain as usize;
        GATE_DEPTH.with(|stack| stack.borrow().contains(&ptr))
    }

    /// Reentrant writer gate.  A registry writer must hold this before its
    /// own write lock and until after releasing that lock.
    pub(crate) fn writer_gate(&self) -> GateGuard<'_> {
        let ptr = self as *const Domain as usize;
        if self.gate_held_by_current_thread() {
            GATE_DEPTH.with(|stack| stack.borrow_mut().push(ptr));
            return GateGuard {
                domain: self,
                _locked: None,
            };
        }
        let locked = self.gate.lock().unwrap_or_else(|error| error.into_inner());
        GATE_DEPTH.with(|stack| stack.borrow_mut().push(ptr));
        GateGuard {
            domain: self,
            _locked: Some(locked),
        }
    }

    /// Non-blocking reclaimer gate.  Returns `None` when a writer, another
    /// reclaimer, or an outer reentrant frame on this thread already owns
    /// the gate; the owner or the writer will reclaim the pending table.
    fn exclusive_gate(&self) -> Option<GateGuard<'_>> {
        let ptr = self as *const Domain as usize;
        if self.gate_held_by_current_thread() {
            return None;
        }
        let locked = match self.gate.try_lock() {
            Ok(locked) => locked,
            Err(std::sync::TryLockError::WouldBlock) => return None,
            Err(std::sync::TryLockError::Poisoned(error)) => error.into_inner(),
        };
        GATE_DEPTH.with(|stack| stack.borrow_mut().push(ptr));
        Some(GateGuard {
            domain: self,
            _locked: Some(locked),
        })
    }

    fn id(&self) -> u64 {
        let current = self.id.load(Ordering::Acquire);
        if current != 0 {
            return current;
        }
        let fresh = NEXT_DOMAIN_ID.fetch_add(1, Ordering::Relaxed);
        match self
            .id
            .compare_exchange(0, fresh, Ordering::AcqRel, Ordering::Acquire)
        {
            Ok(_) => fresh,
            Err(existing) => existing,
        }
    }

    fn retire<T>(&self, ptr: *mut T) {
        unsafe fn drop_box<T>(ptr: usize) {
            // A captured value's destructor is user code.  Isolate a
            // panicking destructor so one bad callback cannot break
            // reclamation or unwind through the engine frame.  `Box`'s drop
            // glue still releases the allocation during unwinding.
            let result = catch_unwind(AssertUnwindSafe(|| {
                drop(unsafe { Box::from_raw(ptr as *mut T) });
            }));
            let _ = result;
        }

        let epoch = self.epoch.load(Ordering::SeqCst);
        self.retired_count.fetch_add(1, Ordering::SeqCst);
        let mut retired = self
            .retired
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        retired.push(Retired {
            epoch,
            ptr: ptr as usize,
            drop: drop_box::<T>,
        });
        // New readers announce the next epoch, so epochs older than this
        // are eventually reclaimable even when no further writer runs.
        self.epoch.fetch_add(1, Ordering::SeqCst);
    }

    /// Reclaim every retired table in this domain that no active reader
    /// can still hold.
    ///
    /// The reader scan is taken while the retired-list lock is held, so a
    /// reader that could still load a table being drained must have
    /// announced its epoch before the writer published that table and took
    /// the same retired lock.  The reclamation gate excludes writers and
    /// captured-value destructors from running at the same time; readers
    /// never take the gate.  Tables are only dropped after all retired-list
    /// and thread-list locks have been released.
    fn request_reclaim(&self) {
        *self
            .pending
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = true;
    }

    /// Drain retired tables while this thread owns the gate.
    fn reclaim_with_gate(&self, gate: GateGuard<'_>) {
        // This owner is about to scan the latest retired list; requests
        // recorded before this clear are covered by the scan.  Requests
        // recorded after it are checked before the gate is released.
        *self
            .pending
            .lock()
            .unwrap_or_else(|error| error.into_inner()) = false;
        loop {
            let ready = {
                let mut retired = self
                    .retired
                    .lock()
                    .unwrap_or_else(|error| error.into_inner());
                if retired.is_empty() {
                    Vec::new()
                } else {
                    // Scan readers while still holding the retired lock.
                    // Any table visible here was swapped out before its
                    // retire took this lock; a reader that can load it
                    // must announce before that swap, so this scan sees
                    // it (or the reader loads the newer table instead).
                    let min_active = {
                        let threads = self
                            .threads
                            .lock()
                            .unwrap_or_else(|error| error.into_inner());
                        threads
                            .iter()
                            .filter_map(|record| {
                                let epoch = record.epoch.load(Ordering::SeqCst);
                                (epoch != INACTIVE).then_some(epoch)
                            })
                            .min()
                    };
                    let mut ready = Vec::new();
                    let mut keep = Vec::new();
                    for entry in retired.drain(..) {
                        let safe = min_active.is_none_or(|min| min > entry.epoch);
                        if safe {
                            ready.push(entry);
                        } else {
                            keep.push(entry);
                        }
                    }
                    *retired = keep;
                    if !ready.is_empty() {
                        self.retired_count.fetch_sub(ready.len(), Ordering::SeqCst);
                    }
                    ready
                }
            };
            for entry in ready {
                // SAFETY: the allocation came from `publish`; no reader
                // that could still reach it remains active at this epoch.
                // The reclamation gate is held and no writer lock is held
                // while this destructor runs.
                unsafe { (entry.drop)(entry.ptr) };
            }
            #[cfg(test)]
            self.pause_owner_hook();
            // Final handoff check, serialized with `request_reclaim`.
            // The gate is dropped while this mutex is still held, so a
            // requester that loses the race to set pending waits until
            // the gate is free and adopts the work on its retry; a
            // requester that set pending before its failed try_lock is
            // observed here and makes this owner rescan while it still
            // holds the gate.
            let mut pending = self
                .pending
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            if *pending {
                *pending = false;
                drop(pending);
                continue;
            }
            drop(gate);
            drop(pending);
            return;
        }
    }

    /// Reclaim every retired table in this domain that no active reader
    /// can still hold.
    ///
    /// The reader scan is taken while the retired-list lock is held, so a
    /// reader that could still load a table being drained must have
    /// announced its epoch before the writer published that table and took
    /// the same retired lock.  The reclamation gate excludes writers and
    /// captured-value destructors from running at the same time; readers
    /// never take the gate.  Tables are only dropped after all retired-list
    /// and thread-list locks have been released.
    ///
    /// Reader-exit reclaimers never wait on writers.  A reclaimer that
    /// cannot take the gate records a pending request before its retry;
    /// the gate owner performs a final pending check/rescan before
    /// releasing the gate, and a requester that races the release adopts
    /// the released gate on its single retry.
    pub(crate) fn reclaim(&self) {
        if self.retired_count.load(Ordering::SeqCst) == 0 {
            return;
        }
        // Test hook before the gate: a concurrent writer must still be able
        // to publish and retire while this reclaimer is paused here.
        #[cfg(test)]
        self.pause_reclaim_hook();
        // Record the request before attempting the gate.  If the gate is
        // busy, the owner observes this request before release or this
        // retry adopts a released gate.
        self.request_reclaim();
        let gate = match self.exclusive_gate() {
            Some(gate) => gate,
            None => {
                // Test-only control: pause after the first failed gate
                // attempt, before the single retry records the request.
                #[cfg(test)]
                self.pause_retry_hook();
                // The owner could have released between our request and the
                // first try_lock; record again before a single retry.
                self.request_reclaim();
                match self.exclusive_gate() {
                    Some(gate) => gate,
                    None => return,
                }
            }
        };
        self.reclaim_with_gate(gate);
    }
}

/// Reclaims a domain after the writer's gate and write-lock guards declared
/// after this guard have dropped.  Because it is a drop guard, reclamation
/// still runs when the writer block unwinds (a panicking writer leaves no
/// retired table waiting for a later operation or `Drop`).
pub(crate) struct WriterReclaim<'a> {
    domain: &'a Domain,
}

impl<'a> WriterReclaim<'a> {
    pub(crate) fn new(domain: &'a Domain) -> Self {
        Self { domain }
    }
}

impl Drop for WriterReclaim<'_> {
    fn drop(&mut self) {
        self.domain.reclaim();
    }
}

/// Writer/reclaimer gate guard.  Writers use the reentrant form so a
/// captured destructor may call back into the registry; reclamation uses
/// the non-blocking form and never runs while a writer holds the gate.
pub(crate) struct GateGuard<'a> {
    domain: &'a Domain,
    _locked: Option<std::sync::MutexGuard<'a, ()>>,
}

impl Drop for GateGuard<'_> {
    fn drop(&mut self) {
        let ptr = self.domain as *const Domain as usize;
        GATE_DEPTH.with(|stack| {
            let mut stack = stack.borrow_mut();
            if let Some(index) = stack.iter().rposition(|&held| held == ptr) {
                stack.remove(index);
            }
        });
    }
}

thread_local! {
    static LOCAL: RefCell<LocalState> = const { RefCell::new(LocalState::new()) };
    static GATE_DEPTH: RefCell<Vec<usize>> = const { RefCell::new(Vec::new()) };
}

/// One reader's attachment to a domain epoch.
///
/// It is deliberately not `Send`: the depth lives in the thread that
/// entered the critical section.
pub(crate) struct ReaderGuard<'a> {
    domain: &'a Domain,
    /// Stable per-thread slot.  `LocalState::slots` leaks its entries, so
    /// accessing another domain during nested dispatch does not move it.
    slot: *mut LocalSlot,
    _not_send: PhantomData<*mut ()>,
}

impl<'a> ReaderGuard<'a> {
    fn enter(domain: &'a Domain) -> Self {
        let id = domain.id();
        let slot = LOCAL.with(|local| {
            let mut local = local.borrow_mut();
            let index = match local.slots.iter().position(|slot| slot.domain == id) {
                Some(index) => index,
                None => {
                    // Thread records are process-lifetime: a writer may
                    // scan this list concurrently when a reader thread
                    // exits.  There is one small record per
                    // (thread, domain) pair.
                    let record: &'static ThreadRecord = Box::leak(Box::new(ThreadRecord {
                        epoch: AtomicU64::new(INACTIVE),
                    }));
                    domain
                        .threads
                        .lock()
                        .unwrap_or_else(|error| error.into_inner())
                        .push(record);
                    let slot = Box::leak(Box::new(LocalSlot {
                        domain: id,
                        record,
                        depth: 0,
                    }));
                    local.slots.push(slot);
                    local.slots.len() - 1
                }
            };
            let slot = &mut *local.slots[index];
            if slot.depth == 0 {
                let record = slot.record;
                loop {
                    let epoch = domain.epoch.load(Ordering::SeqCst);
                    record.epoch.store(epoch, Ordering::SeqCst);
                    // Re-check after announcing.  If a writer advanced
                    // the epoch in between, its retire may already have
                    // scanned this slot as inactive; retry so we never
                    // load a table retired at `epoch`.
                    if domain.epoch.load(Ordering::SeqCst) == epoch {
                        break;
                    }
                }
            }
            slot.depth = slot.depth.checked_add(1).expect("reader depth overflow");
            slot as *mut LocalSlot
        });
        Self {
            domain,
            slot,
            _not_send: PhantomData,
        }
    }
}

impl Drop for ReaderGuard<'_> {
    fn drop(&mut self) {
        // SAFETY: `slot` belongs to this thread's `LOCAL` registry and is
        // boxed, so it stays at this address while this guard is alive.
        // `ReaderGuard` is `!Send` and nested entries only touch it on the
        // owning thread.
        let slot = unsafe { &mut *self.slot };
        slot.depth -= 1;
        if slot.depth == 0 {
            slot.record.epoch.store(INACTIVE, Ordering::SeqCst);
            self.domain.reclaim();
        }
    }
}

/// A borrowed table that keeps its snapshot alive for as long as it exists.
pub(crate) struct Snapshot<'a, T: ?Sized> {
    ptr: *const T,
    _reader: ReaderGuard<'a>,
    _marker: PhantomData<&'a T>,
}

impl<'a, T: ?Sized> Snapshot<'a, T> {
    /// Project a guarded table to one of its fields without dropping the
    /// reader guard.  Returns `None` when the projection has no value; the
    /// reader guard is then released normally.
    pub(crate) fn try_map<U: ?Sized>(
        self,
        project: impl FnOnce(&T) -> Option<&U>,
    ) -> Option<Snapshot<'a, U>> {
        let ptr = {
            // SAFETY: the reader guard protects `self.ptr` until the
            // projected snapshot is dropped.
            let value = unsafe { &*self.ptr };
            project(value)? as *const U
        };
        Some(Snapshot {
            ptr,
            _reader: self._reader,
            _marker: PhantomData,
        })
    }
}

impl<T: ?Sized> Deref for Snapshot<'_, T> {
    type Target = T;

    fn deref(&self) -> &T {
        // SAFETY: the reader guard keeps the allocated table alive.
        unsafe { &*self.ptr }
    }
}

/// Load the current snapshot.  Returns `None` for a never-published table.
pub(crate) fn load<'a, T>(
    domain: &'a Domain,
    current: &'a AtomicPtr<T>,
) -> Option<Snapshot<'a, T>> {
    // A never-populated registry needs no guard: there is no table to keep
    // alive, and missing a concurrent first publication is the same as the
    // old empty fast path (the call runs the original function).
    if current.load(Ordering::Acquire).is_null() {
        return None;
    }
    let reader = ReaderGuard::enter(domain);
    let ptr = current.load(Ordering::SeqCst);
    if ptr.is_null() {
        return None;
    }
    #[cfg(test)]
    domain.pause_reader_hook();
    Some(Snapshot {
        ptr,
        _reader: reader,
        _marker: PhantomData,
    })
}

/// Publish `next`, retiring the replaced table.  The caller holds the
/// registry's write lock and a writer [`GateGuard`].
pub(crate) fn publish<T>(domain: &Domain, current: &AtomicPtr<T>, next: T) {
    let ptr = Box::into_raw(Box::new(next));
    let previous = current.swap(ptr, Ordering::SeqCst);
    if !previous.is_null() {
        domain.retire(previous);
    }
    #[cfg(test)]
    domain.pause_writer_hook();
}

/// Retire an allocation until no reader can still be using it.  `ptr` must
/// have come from `Box::into_raw(Box::new(T))` for the same `T`.
pub(crate) fn retire<T>(domain: &Domain, ptr: *mut T) {
    domain.retire(ptr);
}
