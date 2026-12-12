//! Game-thread timers: one-shot delays and repeating loops.
//!
//! Timers may be registered from any thread.  The `GameEngine_Tick` detour
//! calls [`pump`] on every tick; it runs due callbacks on the game thread and
//! reschedules [`loop_async`] callbacks that return `true`.
//!
//! Design notes:
//!
//! * Deadlines are monotonic nanoseconds measured with [`std::time::Instant`]
//!   (which is `QueryPerformanceCounter` on Windows), so wall-clock adjustments
//!   cannot make a timer fire early or stall.
//! * The wheel is an ordered map keyed by `(deadline, TimerId)`.  Equal
//!   deadlines therefore fire in registration order, and the earliest deadline
//!   is always the first key.
//! * An idle tick performs one atomic load (the cached next deadline) and
//!   returns; no lock is taken and nothing is allocated.
//! * A busy tick runs at least one callback but stops after a fixed time
//!   budget (2 ms) and leaves the rest for the next tick, so a burst of timers
//!   cannot stretch a frame without bound.
//! * Every callback runs through `catch_unwind`.  A panic is reported through
//!   the logger installed with [`crate::set_panic_logger`] and cancels that
//!   timer; other timers keep running.

use std::any::Any;
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

/// Identifies a scheduled timer.  IDs are unique for the process lifetime.
pub type TimerId = u64;

/// Sentinel for "no timer is scheduled".
const IDLE: u64 = u64::MAX;

/// Per-tick callback budget.  At least one callback always runs.
const TICK_BUDGET: Duration = Duration::from_millis(2);

const NANOS_PER_MS: u64 = 1_000_000;

enum Callback {
    Once(Option<Box<dyn FnOnce() + Send + 'static>>),
    Repeat(Box<dyn FnMut() -> bool + Send + 'static>),
}

pub struct Timer {
    id: TimerId,
    deadline: u64,
    period: u64,
    callback: Callback,
    cancelled: Arc<AtomicBool>,
}

impl Timer {
    fn once(id: TimerId, deadline: u64, callback: Box<dyn FnOnce() + Send + 'static>) -> Self {
        Self {
            id,
            deadline,
            period: 0,
            callback: Callback::Once(Some(callback)),
            cancelled: Arc::new(AtomicBool::new(false)),
        }
    }

    fn repeat(
        id: TimerId,
        deadline: u64,
        period: u64,
        callback: Box<dyn FnMut() -> bool + Send>,
    ) -> Self {
        Self {
            id,
            deadline,
            period,
            callback: Callback::Repeat(callback),
            cancelled: Arc::new(AtomicBool::new(false)),
        }
    }

    fn is_repeat(&self) -> bool {
        matches!(self.callback, Callback::Repeat(_))
    }

    /// Run the callback, returning the loop's `continue` flag or the panic
    /// payload.
    fn invoke(&mut self) -> Result<bool, Box<dyn Any + Send>> {
        match &mut self.callback {
            Callback::Once(slot) => {
                let Some(callback) = slot.take() else {
                    return Ok(false);
                };
                match catch_unwind(AssertUnwindSafe(callback)) {
                    Ok(()) => Ok(false),
                    Err(payload) => Err(payload),
                }
            }
            Callback::Repeat(callback) => match catch_unwind(AssertUnwindSafe(callback)) {
                Ok(continue_loop) => Ok(continue_loop),
                Err(payload) => Err(payload),
            },
        }
    }
}

/// Deadline-ordered timer wheel.
///
/// The wheel itself is a pure data structure with no clock: callers pass
/// `now`, which keeps the ordering and cancellation logic unit-testable.
pub struct TimerWheel {
    queue: BTreeMap<(u64, TimerId), Timer>,
    /// The timer currently executing, if any.  `cancel` can observe it and set
    /// its flag even though the callback has already left the queue.
    running: Option<(TimerId, Arc<AtomicBool>)>,
}

impl TimerWheel {
    pub const fn new() -> Self {
        Self {
            queue: BTreeMap::new(),
            running: None,
        }
    }

    pub fn insert(&mut self, timer: Timer) {
        self.queue.insert((timer.deadline, timer.id), timer);
    }

    pub fn next_deadline(&self) -> Option<u64> {
        self.queue.keys().next().map(|key| key.0)
    }

    pub fn len(&self) -> usize {
        self.queue.len()
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }

    /// Remove the earliest timer whose deadline is `<= now`.
    pub fn pop_due(&mut self, now: u64) -> Option<Timer> {
        let key = *self.queue.keys().next()?;
        if key.0 > now {
            return None;
        }
        self.queue.remove(&key)
    }

    pub fn remove(&mut self, id: TimerId) -> Option<Timer> {
        let key = self
            .queue
            .iter()
            .find(|(_, timer)| timer.id == id)
            .map(|(key, _)| *key)?;
        self.queue.remove(&key)
    }

    /// Cancel a timer, including one whose callback is currently executing.
    pub fn cancel(&mut self, id: TimerId) -> bool {
        if let Some((running_id, flag)) = &self.running {
            if *running_id == id {
                flag.store(true, Ordering::Release);
                return true;
            }
        }
        match self.remove(id) {
            Some(timer) => {
                timer.cancelled.store(true, Ordering::Release);
                true
            }
            None => false,
        }
    }
}

impl Default for TimerWheel {
    fn default() -> Self {
        Self::new()
    }
}

// ---------------------------------------------------------------------------
// Process-wide scheduler
// ---------------------------------------------------------------------------

static WHEEL: Mutex<TimerWheel> = Mutex::new(TimerWheel::new());
static NEXT_DUE: AtomicU64 = AtomicU64::new(IDLE);
static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static EPOCH: OnceLock<Instant> = OnceLock::new();

fn lock_wheel() -> MutexGuard<'static, TimerWheel> {
    match WHEEL.lock() {
        Ok(guard) => guard,
        // A callback cannot poison this lock (callbacks run without it), but a
        // poisoned lock must not take the loader down either.
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// Monotonic nanoseconds since the first timer operation in this process.
pub fn now_nanos() -> u64 {
    let epoch = EPOCH.get_or_init(Instant::now);
    epoch.elapsed().as_nanos() as u64
}

fn millis_to_nanos(ms: u64) -> u64 {
    ms.saturating_mul(NANOS_PER_MS)
}

fn store_next_due(wheel: &TimerWheel) {
    NEXT_DUE.store(wheel.next_deadline().unwrap_or(IDLE), Ordering::Release);
}

fn fresh_id() -> TimerId {
    // 0 is reserved as "invalid" by callers that store an ID atomically.
    loop {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        if id != 0 {
            return id;
        }
    }
}

/// Run `f` on the game thread after `ms` milliseconds.  Returns a handle that
/// [`cancel`] accepts.  Safe to call from any thread.
pub fn execute_with_delay<F>(ms: u64, f: F) -> TimerId
where
    F: FnOnce() + Send + 'static,
{
    let id = fresh_id();
    let timer = Timer::once(
        id,
        now_nanos().saturating_add(millis_to_nanos(ms)),
        Box::new(f),
    );
    let mut wheel = lock_wheel();
    wheel.insert(timer);
    store_next_due(&wheel);
    id
}

/// Run `f` on the game thread every `ms` milliseconds.
///
/// The callback returns `true` to keep looping and `false` to stop.  A period
/// below 1 ms is clamped to 1 ms so a zero-period loop cannot spin.  The first
/// run happens after one period.
pub fn loop_async<F>(ms: u64, f: F) -> TimerId
where
    F: FnMut() -> bool + Send + 'static,
{
    let id = fresh_id();
    let period = millis_to_nanos(ms).max(NANOS_PER_MS);
    let timer = Timer::repeat(id, now_nanos().saturating_add(period), period, Box::new(f));
    let mut wheel = lock_wheel();
    wheel.insert(timer);
    store_next_due(&wheel);
    id
}

/// Cancel a timer.  Returns `false` if it was unknown or had already run.
pub fn cancel(id: TimerId) -> bool {
    let mut wheel = lock_wheel();
    let cancelled = wheel.cancel(id);
    store_next_due(&wheel);
    cancelled
}

/// Is any timer waiting to run?  Intended for diagnostics and tests.
pub fn pending() -> usize {
    lock_wheel().len()
}

// ---------------------------------------------------------------------------
// Tick pump
// ---------------------------------------------------------------------------

/// Minimal storage interface so the pump can be tested without globals and
/// without holding a lock while a callback runs.
trait WheelAccess {
    fn with<R>(&self, f: impl FnOnce(&mut TimerWheel) -> R) -> R;
}

struct GlobalWheel;

impl WheelAccess for GlobalWheel {
    fn with<R>(&self, f: impl FnOnce(&mut TimerWheel) -> R) -> R {
        let mut wheel = lock_wheel();
        f(&mut wheel)
    }
}

/// Run due timers against `access`.  At most `budget` is spent in callbacks
/// (always at least one runs).  `now` is captured by the caller so timers
/// registered by a callback cannot extend this tick.
fn run_due<A, L>(access: &A, now: u64, budget: Option<Duration>, mut log: L) -> usize
where
    A: WheelAccess,
    L: FnMut(&str),
{
    let started = budget.map(|_| Instant::now());
    let mut ran = 0usize;
    loop {
        let popped = access.with(|wheel| {
            let timer = wheel.pop_due(now);
            wheel.running = timer
                .as_ref()
                .map(|timer| (timer.id, timer.cancelled.clone()));
            timer
        });
        let Some(mut timer) = popped else {
            break;
        };
        if timer.cancelled.load(Ordering::Acquire) {
            access.with(|wheel| wheel.running = None);
            continue;
        }

        let repeat = timer.is_repeat();
        match timer.invoke() {
            Ok(continue_loop) => {
                let keep = repeat && continue_loop && !timer.cancelled.load(Ordering::Acquire);
                if keep {
                    timer.deadline = now.saturating_add(timer.period);
                }
                access.with(|wheel| {
                    wheel.running = None;
                    if keep {
                        wheel.insert(timer);
                    }
                });
            }
            Err(payload) => {
                timer.cancelled.store(true, Ordering::Release);
                access.with(|wheel| wheel.running = None);
                log(&format!(
                    "timer {} panicked (caught): {}",
                    timer.id,
                    crate::diag::panic_message(payload.as_ref())
                ));
            }
        }

        ran += 1;
        if let (Some(budget), Some(started)) = (budget, started) {
            // `ran >= 1` guarantees forward progress even when the budget was
            // already exhausted when this tick began.
            if ran >= 1 && started.elapsed() >= budget {
                break;
            }
        }
    }
    ran
}

/// Run due timers on the game thread.  Called by the tick drain after the job
/// queue.  This is a no-op when nothing is scheduled or the next deadline has
/// not arrived.
pub fn pump() {
    let next = NEXT_DUE.load(Ordering::Acquire);
    if next == IDLE {
        return;
    }
    let now = now_nanos();
    if now < next {
        return;
    }
    let ran = run_due(&GlobalWheel, now, Some(TICK_BUDGET), |message| {
        crate::diag::report(&format!("PandemoniumLoader {message}"));
    });
    crate::perf::record_stage(crate::perf::Stage::Timers, ran);
    store_next_due(&lock_wheel());
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::sync::atomic::AtomicUsize;

    struct LocalWheel(RefCell<TimerWheel>);

    impl LocalWheel {
        fn new() -> Self {
            Self(RefCell::new(TimerWheel::new()))
        }
    }

    impl WheelAccess for LocalWheel {
        fn with<R>(&self, f: impl FnOnce(&mut TimerWheel) -> R) -> R {
            f(&mut self.0.borrow_mut())
        }
    }

    fn once(id: TimerId, deadline: u64, ran: Arc<AtomicUsize>) -> Timer {
        Timer::once(
            id,
            deadline,
            Box::new(move || {
                ran.fetch_add(1, Ordering::SeqCst);
            }),
        )
    }

    #[test]
    fn wheel_fires_in_deadline_then_registration_order() {
        let wheel = LocalWheel::new();
        let counter = Arc::new(AtomicUsize::new(0));
        // Deliberately out of order; two timers share deadline 20.
        for (id, deadline) in [(1u64, 30u64), (2, 10), (3, 20), (4, 20)] {
            wheel.with(|wheel| wheel.insert(once(id, deadline, counter.clone())));
        }
        assert_eq!(wheel.with(|wheel| wheel.next_deadline()), Some(10));

        let mut order = Vec::new();
        for _ in 0..4 {
            let timer = wheel.with(|wheel| wheel.pop_due(100));
            order.push(timer.expect("timer is due").id);
        }
        assert_eq!(order, vec![2, 3, 4, 1]);
        assert!(wheel.with(|wheel| wheel.pop_due(100)).is_none());
        assert_eq!(wheel.with(|wheel| wheel.len()), 0);
    }

    #[test]
    fn wheel_does_not_pop_future_timers() {
        let wheel = LocalWheel::new();
        let counter = Arc::new(AtomicUsize::new(0));
        wheel.with(|wheel| wheel.insert(once(1, 50, counter)));
        assert!(wheel.with(|wheel| wheel.pop_due(49)).is_none());
        assert!(wheel.with(|wheel| wheel.pop_due(50)).is_some());
    }

    #[test]
    fn cancelled_timer_never_runs() {
        let wheel = LocalWheel::new();
        let counter = Arc::new(AtomicUsize::new(0));
        wheel.with(|wheel| wheel.insert(once(7, 10, counter.clone())));
        assert!(wheel.with(|wheel| wheel.cancel(7)));
        assert!(!wheel.with(|wheel| wheel.cancel(7)));
        let ran = run_due(&wheel, 100, None, |_| {});
        assert_eq!(ran, 0);
        assert_eq!(counter.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn loop_stops_when_callback_returns_false() {
        let wheel = LocalWheel::new();
        let runs = Arc::new(AtomicUsize::new(0));
        let captured = runs.clone();
        let timer = Timer::repeat(
            1,
            10,
            10,
            Box::new(move || {
                let count = captured.fetch_add(1, Ordering::SeqCst) + 1;
                count < 3
            }),
        );
        wheel.with(|wheel| wheel.insert(timer));

        // Each pump sees one due timer; the rescheduled timer is due one
        // period later.
        run_due(&wheel, 10, None, |_| {});
        run_due(&wheel, 20, None, |_| {});
        run_due(&wheel, 30, None, |_| {});
        assert_eq!(runs.load(Ordering::SeqCst), 3);
        assert_eq!(wheel.with(|wheel| wheel.next_deadline()), None);
        assert_eq!(run_due(&wheel, 10_000, None, |_| {}), 0);
    }

    #[test]
    fn loop_reschedules_while_it_returns_true() {
        let wheel = LocalWheel::new();
        let runs = Arc::new(AtomicUsize::new(0));
        let captured = runs.clone();
        wheel.with(|wheel| {
            wheel.insert(Timer::repeat(
                1,
                5,
                5,
                Box::new(move || {
                    captured.fetch_add(1, Ordering::SeqCst);
                    true
                }),
            ))
        });
        run_due(&wheel, 5, None, |_| {});
        assert_eq!(runs.load(Ordering::SeqCst), 1);
        assert_eq!(wheel.with(|wheel| wheel.next_deadline()), Some(10));
    }

    #[test]
    fn panicking_timer_is_caught_and_does_not_stop_others() {
        let wheel = LocalWheel::new();
        let good = Arc::new(AtomicUsize::new(0));
        wheel.with(|wheel| {
            wheel.insert(Timer::once(1, 5, Box::new(|| panic!("boom"))));
            wheel.insert(once(2, 6, good.clone()));
        });

        let mut messages = Vec::new();
        let ran = run_due(&wheel, 10, None, |message| {
            messages.push(message.to_string())
        });
        assert_eq!(ran, 2);
        assert_eq!(good.load(Ordering::SeqCst), 1);
        assert_eq!(messages.len(), 1);
        assert!(messages[0].contains("timer 1 panicked"));
        assert!(messages[0].contains("boom"));
        assert_eq!(wheel.with(|wheel| wheel.len()), 0);
    }

    #[test]
    fn panicking_loop_is_not_rescheduled() {
        let wheel = LocalWheel::new();
        let runs = Arc::new(AtomicUsize::new(0));
        let captured = runs.clone();
        wheel.with(|wheel| {
            wheel.insert(Timer::repeat(
                1,
                5,
                5,
                Box::new(move || {
                    captured.fetch_add(1, Ordering::SeqCst);
                    panic!("loop boom")
                }),
            ))
        });
        let mut messages = Vec::new();
        run_due(&wheel, 5, None, |message| {
            messages.push(message.to_string())
        });
        assert_eq!(runs.load(Ordering::SeqCst), 1);
        assert_eq!(messages.len(), 1);
        assert_eq!(wheel.with(|wheel| wheel.next_deadline()), None);
    }

    #[test]
    fn budget_runs_at_least_one_timer_and_leaves_the_rest() {
        let wheel = LocalWheel::new();
        let runs = Arc::new(AtomicUsize::new(0));
        for id in 0..8 {
            wheel.with(|wheel| wheel.insert(once(id, 0, runs.clone())));
        }
        let ran = run_due(&wheel, 0, Some(Duration::ZERO), |_| {});
        assert_eq!(ran, 1, "zero budget still makes progress");
        assert_eq!(wheel.with(|wheel| wheel.len()), 7);
    }

    #[test]
    fn cancelling_the_running_timer_sets_its_flag() {
        let mut wheel = TimerWheel::new();
        let flag = Arc::new(AtomicBool::new(false));
        wheel.running = Some((9, flag.clone()));
        assert!(wheel.cancel(9));
        assert!(flag.load(Ordering::Acquire));
    }

    #[test]
    fn global_ids_increase_and_cancel_removes() {
        let first = execute_with_delay(60_000, || {});
        let second = execute_with_delay(60_000, || {});
        assert!(second > first);
        assert!(cancel(first));
        assert!(!cancel(first));
        assert!(cancel(second));
    }

    #[test]
    fn nanos_are_monotonic() {
        let a = now_nanos();
        let b = now_nanos();
        assert!(b >= a);
    }
}
