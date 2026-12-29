//! A lock-free FIFO queue of game-thread jobs.
//!
//! Producers may run on any thread; a single consumer (the game thread's tick
//! detour) drains the queue.  The implementation is a textbook Treiber stack
//! with reference-counted nodes: a producer allocates a [`Node`], links it to
//! the current head with a CAS, and a drain swaps the head to null and takes
//! ownership of the detached list.
//!
//! The stack is detached and then reversed by the consumer, so jobs run in the
//! order they were submitted (FIFO).  A job that submits another job (for
//! example a polling self-test that re-queues itself) puts it on the *next*
//! tick's list instead of extending the current drain indefinitely.

use std::cell::UnsafeCell;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};

/// A boxed closure that runs on the game thread.
pub type Job = Box<dyn FnOnce() + Send + 'static>;

struct Node {
    next: AtomicPtr<Node>,
    job: UnsafeCell<Option<Job>>,
}

/// Lock-free multi-producer / single-consumer job stack.
pub struct JobQueue {
    head: AtomicPtr<Node>,
}

// SAFETY: nodes are heap allocations published with release stores; only the
// drain (single consumer) takes ownership of a node, and producers never touch
// a node after linking it.
unsafe impl Send for JobQueue {}
unsafe impl Sync for JobQueue {}

impl JobQueue {
    pub const fn new() -> Self {
        Self {
            head: AtomicPtr::new(ptr::null_mut()),
        }
    }

    /// Push a job.  Safe from any thread.
    pub fn push(&self, job: Job) {
        let node = Box::into_raw(Box::new(Node {
            next: AtomicPtr::new(ptr::null_mut()),
            job: UnsafeCell::new(Some(job)),
        }));
        // SAFETY: `node` is a freshly allocated, uniquely owned pointer.
        unsafe { self.push_node(node) }
    }

    /// # Safety
    /// `node` must be a uniquely owned heap allocation that is not yet linked.
    unsafe fn push_node(&self, node: *mut Node) {
        let mut head = self.head.load(Ordering::Relaxed);
        loop {
            (*node).next.store(head, Ordering::Relaxed);
            match self
                .head
                .compare_exchange_weak(head, node, Ordering::Release, Ordering::Relaxed)
            {
                Ok(_) => return,
                Err(current) => head = current,
            }
        }
    }

    /// Detach every currently queued job and return them.
    ///
    /// Must be called from the single consumer (the game thread).
    pub fn drain(&self) -> Vec<Job> {
        let mut head = self.head.swap(ptr::null_mut(), Ordering::Acquire);
        let mut jobs = Vec::new();
        while !head.is_null() {
            // SAFETY: the swap gave this consumer exclusive ownership of the
            // detached list.
            let node = unsafe { Box::from_raw(head) };
            head = node.next.load(Ordering::Relaxed);
            let job = unsafe { (*node.job.get()).take() };
            if let Some(job) = job {
                jobs.push(job);
            }
        }
        // The Treiber stack is LIFO; reverse the detached list so the caller
        // observes submission order (FIFO).
        jobs.reverse();
        jobs
    }

    /// Run every currently queued job, catching panics so one bad job cannot
    /// stop the rest (release builds abort on panic anyway).
    pub fn run_pending(&self) {
        for job in self.drain() {
            let _ = catch_unwind(AssertUnwindSafe(job));
        }
    }

    pub fn is_empty(&self) -> bool {
        self.head.load(Ordering::Acquire).is_null()
    }
}

impl Default for JobQueue {
    fn default() -> Self {
        Self::new()
    }
}

/// The process-wide queue drained by the tick detour.
static QUEUE: JobQueue = JobQueue::new();

/// Optional one-shot observer called by the very first `drain` after it is
/// installed.  The loader uses it to log "first tick reached" without adding
/// any file I/O to the generated stub.
static FIRST_TICK_HOOK: AtomicUsize = AtomicUsize::new(0);

/// Optional observer called on every drain.  The Lua host uses it to run
/// callbacks that were deferred until the next tick (for example an engine
/// notification that arrived while a short Lua entry was still unwinding).
static TICK_HOOK: AtomicUsize = AtomicUsize::new(0);

/// Optional observer called at the very start of every drain, before queued
/// jobs, timers, key polling and the end-of-tick hook.  The Lua host uses it
/// to begin one shared work-budget epoch before any callback can run.
static BEGIN_TICK_HOOK: AtomicUsize = AtomicUsize::new(0);

/// Register a one-shot `extern "system" fn()` that runs on the first detoured
/// tick.  Pass the function's address; `0` disables it again.
pub fn set_first_tick_hook(hook: usize) {
    FIRST_TICK_HOOK.store(hook, Ordering::Release);
}

/// Register an `extern "system" fn()` that runs on every detoured tick.
pub fn set_tick_hook(hook: usize) {
    TICK_HOOK.store(hook, Ordering::Release);
}

/// Register an `extern "system" fn()` called once at the very start of every
/// tick drain, before queued jobs, timers, keys and the tick hook.  Pass `0`
/// to clear it.
pub fn set_begin_tick_hook(hook: usize) {
    BEGIN_TICK_HOOK.store(hook, Ordering::Release);
}

/// Submit a closure to run on the next game-thread tick.
pub fn submit<F>(job: F)
where
    F: FnOnce() + Send + 'static,
{
    QUEUE.push(Box::new(job));
}

/// Submit an already boxed closure.
pub fn submit_boxed(job: Job) {
    QUEUE.push(job);
}

/// Drain the process-wide queue (called from the tick detour stub).
///
/// `extern "system"` is deliberate: the generated stub reaches this function
/// through a raw machine call.
pub extern "system" fn drain() {
    // `drain` is reached through a raw machine call from generated code.  A
    // panic must never unwind into the engine, so the whole entry point is
    // isolated; individual jobs are already caught inside `run_pending`.
    crate::perf::begin_tick();
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let begin_hook = BEGIN_TICK_HOOK.load(Ordering::Acquire);
        if begin_hook != 0 {
            // SAFETY: the loader stores the address of an `extern "system" fn()`.
            let hook: extern "system" fn() = unsafe { core::mem::transmute(begin_hook) };
            let _ = catch_unwind(AssertUnwindSafe(|| hook()));
        }
        let hook = FIRST_TICK_HOOK.swap(0, Ordering::AcqRel);
        if hook != 0 {
            // SAFETY: the loader stores the address of an `extern "system" fn()`.
            let hook: extern "system" fn() = unsafe { core::mem::transmute(hook) };
            let _ = catch_unwind(AssertUnwindSafe(|| hook()));
        }
        let jobs = QUEUE.drain();
        if !jobs.is_empty() {
            crate::perf::record_stage(crate::perf::Stage::Queue, jobs.len());
        }
        for job in jobs {
            let _ = catch_unwind(AssertUnwindSafe(job));
        }
        // Timers and keybinds run after this tick's jobs.  Both fast-path to a
        // single atomic load when idle.
        crate::timers::pump();
        crate::keys::pump();
        // Callbacks deferred while Lua was active get another chance here in
        // case the outermost entry could not drain them itself.
        let tick = TICK_HOOK.load(Ordering::Acquire);
        if tick != 0 {
            // SAFETY: the loader stores the address of an `extern "system" fn()`.
            let hook: extern "system" fn() = unsafe { core::mem::transmute(tick) };
            let _ = catch_unwind(AssertUnwindSafe(|| hook()));
        }
    }));
    crate::perf::end_tick();
}

/// Test/loader helper: does the global queue currently hold work?
pub fn is_empty() -> bool {
    QUEUE.is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    #[test]
    fn runs_every_queued_job() {
        let queue = JobQueue::new();
        let counter = Arc::new(AtomicUsize::new(0));
        for _ in 0..8 {
            let counter = counter.clone();
            queue.push(Box::new(move || {
                counter.fetch_add(1, Ordering::SeqCst);
            }));
        }
        queue.run_pending();
        assert_eq!(counter.load(Ordering::SeqCst), 8);
        assert!(queue.is_empty());
    }

    #[test]
    fn a_job_can_queue_work_for_the_next_drain() {
        let queue = Arc::new(JobQueue::new());
        let seen = Arc::new(AtomicUsize::new(0));

        let first_queue = queue.clone();
        let first_seen = seen.clone();
        queue.push(Box::new(move || {
            first_seen.fetch_add(1, Ordering::SeqCst);
            let next_seen = first_seen.clone();
            first_queue.push(Box::new(move || {
                next_seen.fetch_add(10, Ordering::SeqCst);
            }));
        }));

        // The drain detaches only the first job; the job it queued is left for
        // the next tick.
        queue.run_pending();
        assert_eq!(seen.load(Ordering::SeqCst), 1);
        assert!(!queue.is_empty());

        queue.run_pending();
        assert_eq!(seen.load(Ordering::SeqCst), 11);
        assert!(queue.is_empty());
    }

    #[test]
    fn jobs_run_in_submission_order() {
        let queue = JobQueue::new();
        let order = Arc::new(Mutex::new(Vec::new()));
        for index in 0..5 {
            let order = order.clone();
            queue.push(Box::new(move || order.lock().unwrap().push(index)));
        }
        queue.run_pending();
        assert_eq!(*order.lock().unwrap(), vec![0, 1, 2, 3, 4]);
    }

    #[test]
    fn draining_empty_queue_is_a_no_op() {
        let queue = JobQueue::new();
        assert!(queue.drain().is_empty());
        assert!(queue.is_empty());
    }

    #[test]
    fn global_queue_round_trips() {
        let value = Arc::new(AtomicUsize::new(0));
        let captured = value.clone();
        submit(move || {
            captured.store(7, Ordering::SeqCst);
        });
        drain();
        assert_eq!(value.load(Ordering::SeqCst), 7);
    }
}
