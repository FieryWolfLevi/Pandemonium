//! M5 self-test: game-thread timers and keybinds.
//!
//! Runs after the M4 self-test on the loader worker thread.  Everything that
//! must touch the game thread is registered through `pndm-hook`; the worker
//! only waits, observes and logs.  All checks are bounded and non-fatal: a
//! failed check logs `FAILED` and the loader carries on.
//!
//! Checks:
//!
//! * a 500 ms one-shot delay (actual elapsed and that it ran on the tick
//!   thread);
//! * a 250 ms loop that stops itself after five runs by returning `false`;
//! * a 1 s timer cancelled from the worker before it fires;
//! * 100 one-shots registered from the worker thread, all of which fire once;
//! * a deliberately panicking timer, which must be caught and logged;
//! * `F9` and `Ctrl+F9` binds observed for 20 s (no presses is valid).

use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use pndm_hook::Modifiers;

use crate::Log;

const M5_SETUP_WAIT: Duration = Duration::from_secs(10);
const M5_TIMER_WINDOW: Duration = Duration::from_millis(1600);
const M5_CANCEL_DELAY: Duration = Duration::from_millis(1000);
const M5_CANCEL_AFTER: Duration = Duration::from_millis(250);
const M5_KEY_WINDOW: Duration = Duration::from_secs(20);
const M5_POLL: Duration = Duration::from_millis(100);
const M5_WORKER_TIMERS: usize = 100;
const NO_DELAY: u64 = u64::MAX;

/// Incremented by [`timer_logger`] for every caught callback panic reported by
/// `pndm-hook`.
static PANIC_SEEN: AtomicUsize = AtomicUsize::new(0);

extern "system" fn timer_logger(pointer: *const u8, length: usize) {
    if pointer.is_null() || length == 0 {
        return;
    }
    // SAFETY: `pndm-hook` always passes a valid UTF-8 slice that stays alive
    // for the duration of this call.
    if let Ok(message) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(pointer, length) })
    {
        crate::crash::write_line(message);
        PANIC_SEEN.fetch_add(1, Ordering::SeqCst);
    }
}

struct Shared {
    game_thread_id: AtomicU64,
    tick_thread_id: AtomicU64,
    delay_elapsed_ms: AtomicU64,
    delay_thread_id: AtomicU64,
    loop_runs: AtomicUsize,
    cancel_id: AtomicU64,
    cancel_returned: AtomicBool,
    cancelled_ran: AtomicBool,
    worker_timers: AtomicUsize,
    presses: AtomicUsize,
    foreground: AtomicBool,
    binds: Mutex<Vec<pndm_hook::BindId>>,
    lines: Mutex<Vec<String>>,
}

impl Shared {
    fn new() -> Self {
        Self {
            game_thread_id: AtomicU64::new(0),
            tick_thread_id: AtomicU64::new(0),
            delay_elapsed_ms: AtomicU64::new(NO_DELAY),
            delay_thread_id: AtomicU64::new(0),
            loop_runs: AtomicUsize::new(0),
            cancel_id: AtomicU64::new(0),
            cancel_returned: AtomicBool::new(false),
            cancelled_ran: AtomicBool::new(false),
            worker_timers: AtomicUsize::new(0),
            presses: AtomicUsize::new(0),
            foreground: AtomicBool::new(false),
            binds: Mutex::new(Vec::new()),
            lines: Mutex::new(Vec::new()),
        }
    }

    fn push(&self, line: impl Into<String>) {
        if let Ok(mut lines) = self.lines.lock() {
            lines.push(line.into());
        }
    }

    fn take_lines(&self) -> Vec<String> {
        match self.lines.lock() {
            Ok(mut lines) => lines.drain(..).collect(),
            Err(_) => Vec::new(),
        }
    }

    fn push_bind(&self, id: pndm_hook::BindId) {
        if let Ok(mut binds) = self.binds.lock() {
            binds.push(id);
        }
    }
}

fn current_thread_id() -> u32 {
    // SAFETY: GetCurrentThreadId has no preconditions.
    unsafe { windows_sys::Win32::System::Threading::GetCurrentThreadId() }
}

fn register_bind(shared: &Arc<Shared>, label: &'static str, modifiers: Modifiers) {
    let callback_shared = shared.clone();
    let callback: pndm_hook::KeyCallback = Arc::new(move || {
        callback_shared.presses.fetch_add(1, Ordering::SeqCst);
        callback_shared.push(format!("M5 input: {label} pressed"));
    });
    match pndm_hook::register_key_bind("F9", modifiers, callback) {
        Ok(id) => shared.push_bind(id),
        Err(error) => shared.push(format!("M5 input: cannot bind {label}: {error}")),
    }
}

/// Runs on the game thread: schedule timers and register the two keybinds.
fn setup(shared: &Arc<Shared>, tx: mpsc::Sender<()>) {
    let thread_id = current_thread_id();
    shared
        .game_thread_id
        .store(u64::from(thread_id), Ordering::SeqCst);
    shared
        .tick_thread_id
        .store(u64::from(crate::crash::game_thread_id()), Ordering::SeqCst);
    shared
        .foreground
        .store(pndm_hook::is_game_window_foreground(), Ordering::SeqCst);

    // (a) 500 ms delay.  The callback records the real elapsed time and the
    // thread it ran on; the worker compares both with the tick thread id.
    let delay_shared = shared.clone();
    let delay_start = Instant::now();
    pndm_hook::execute_with_delay(500, move || {
        let elapsed = delay_start.elapsed();
        delay_shared
            .delay_elapsed_ms
            .store(elapsed.as_millis() as u64, Ordering::SeqCst);
        delay_shared
            .delay_thread_id
            .store(u64::from(current_thread_id()), Ordering::SeqCst);
    });

    // (b) 250 ms loop, five runs, then return false to stop.
    let loop_shared = shared.clone();
    pndm_hook::loop_async(250, move || {
        let run = loop_shared.loop_runs.fetch_add(1, Ordering::SeqCst) + 1;
        loop_shared.push(format!("M5 loop iteration {run}"));
        run < 5
    });

    // (e) deliberate panic: the timer layer must catch it, log it and keep the
    // other timers alive.
    pndm_hook::execute_with_delay(300, || {
        panic!("M5 deliberate timer panic (must be caught)");
    });

    register_bind(shared, "F9", Modifiers::NONE);
    register_bind(shared, "Ctrl+F9", Modifiers::CONTROL);

    shared.push(format!(
        "M5: setup on tid {thread_id} (tick tid {}), foreground={}",
        crate::crash::game_thread_id(),
        shared.foreground.load(Ordering::SeqCst)
    ));
    let _ = tx.send(());
}

/// Run the M5 self-test.  Called from the loader worker after M4.
pub fn m5_self_test(log: &mut Log) -> Result<(), String> {
    let started = Instant::now();
    log.log("M5: start");
    pndm_hook::set_panic_logger(timer_logger);

    let shared = Arc::new(Shared::new());
    let (tx, rx) = mpsc::channel();
    let setup_shared = shared.clone();
    pndm_hook::execute_in_game_thread(move || setup(&setup_shared, tx));

    match rx.recv_timeout(M5_SETUP_WAIT) {
        Ok(()) => {}
        Err(error) => {
            let message = format!("M5: game-thread setup did not run: {error}");
            log.log(&message);
            return Err(message);
        }
    }
    for line in shared.take_lines() {
        log.log(&line);
    }

    // (d) 100 timers registered from *this* worker thread.  Deadlines are
    // staggered so they exercise ordering, not just a single batch.
    let worker_id = current_thread_id();
    for index in 0..M5_WORKER_TIMERS {
        let counter = shared.clone();
        pndm_hook::execute_with_delay(50 + (index as u64 % 100), move || {
            counter.worker_timers.fetch_add(1, Ordering::SeqCst);
        });
    }
    log.log(&format!(
        "M5 (d) registered {M5_WORKER_TIMERS} one-shot timers from worker tid {worker_id} (game tid {})",
        shared.game_thread_id.load(Ordering::SeqCst)
    ));

    // (c) a 1 s timer, cancelled from the worker 250 ms later.
    let cancel_shared = shared.clone();
    let cancel_id = pndm_hook::execute_with_delay(M5_CANCEL_DELAY.as_millis() as u64, move || {
        cancel_shared.cancelled_ran.store(true, Ordering::SeqCst);
    });
    shared.cancel_id.store(cancel_id, Ordering::SeqCst);
    std::thread::sleep(M5_CANCEL_AFTER);
    let cancel_returned = pndm_hook::cancel(cancel_id);
    shared
        .cancel_returned
        .store(cancel_returned, Ordering::SeqCst);

    // Give the delay, the five loop iterations, the 100 one-shots and the
    // cancelled timer's deadline all time to pass.
    std::thread::sleep(M5_TIMER_WINDOW);
    for line in shared.take_lines() {
        log.log(&line);
    }

    let game_thread = shared.game_thread_id.load(Ordering::SeqCst);
    let tick_thread = shared.tick_thread_id.load(Ordering::SeqCst);
    let expected_thread = if tick_thread != 0 {
        tick_thread
    } else {
        game_thread
    };
    let delay_elapsed = shared.delay_elapsed_ms.load(Ordering::SeqCst);
    let delay_thread = shared.delay_thread_id.load(Ordering::SeqCst);
    let loop_runs = shared.loop_runs.load(Ordering::SeqCst);
    let worker_timers = shared.worker_timers.load(Ordering::SeqCst);
    let cancelled_ran = shared.cancelled_ran.load(Ordering::SeqCst);
    let cancel_returned = shared.cancel_returned.load(Ordering::SeqCst);
    let panics = PANIC_SEEN.load(Ordering::SeqCst);
    let foreground = shared.foreground.load(Ordering::SeqCst);

    let on_game_thread = delay_thread != 0 && delay_thread == expected_thread;
    let delay_ok = delay_elapsed != NO_DELAY && delay_elapsed >= 500 && on_game_thread;
    log.log(&format!(
        "M5 (a) delay 500ms -> elapsed={}ms on_game_thread={} (callback tid {delay_thread}, tick tid {tick_thread}, setup tid {game_thread})",
        if delay_elapsed == NO_DELAY {
            "never".to_string()
        } else {
            delay_elapsed.to_string()
        },
        on_game_thread,
    ));
    log.log(&format!(
        "M5 (b) loop 250ms -> runs={loop_runs} (expected 5)"
    ));
    log.log(&format!(
        "M5 (c) cancel 1000ms timer id={cancel_id} -> cancel_returned={cancel_returned} ran={cancelled_ran}"
    ));
    log.log(&format!(
        "M5 (d) worker timers -> fired={worker_timers}/{M5_WORKER_TIMERS}"
    ));
    log.log(&format!(
        "M5 (e) panicking timer -> caught={} (reported panics={panics})",
        panics > 0
    ));
    log.log(&format!(
        "M5 input: game window foreground at start = {foreground}; binds={}",
        pndm_hook::bind_count()
    ));

    // Input window: 20 s of F9 / Ctrl+F9 edge detection.  The game may be
    // unfocused or the tester may simply not press anything; both are valid.
    log.log(&format!(
        "M5 input: watching F9 and Ctrl+F9 for {}s",
        M5_KEY_WINDOW.as_secs()
    ));
    let key_deadline = Instant::now() + M5_KEY_WINDOW;
    while Instant::now() < key_deadline {
        std::thread::sleep(M5_POLL);
        for line in shared.take_lines() {
            log.log(&line);
        }
    }
    for line in shared.take_lines() {
        log.log(&line);
    }
    let presses = shared.presses.load(Ordering::SeqCst);
    if presses == 0 {
        log.log("M5 input: no presses in 20s");
    } else {
        log.log(&format!("M5 input: {presses} press(es) in 20s"));
    }

    // Tidy up so later milestones do not inherit test binds.
    if let Ok(mut binds) = shared.binds.lock() {
        for id in binds.drain(..) {
            pndm_hook::unregister_key_bind(id);
        }
    }
    pndm_hook::clear_panic_logger();

    let timer_ok = delay_ok
        && loop_runs == 5
        && cancel_returned
        && !cancelled_ran
        && worker_timers == M5_WORKER_TIMERS
        && panics > 0;

    log.log(&format!(
        "M5 summary: delay={} loop={} cancel={} worker_timers={} panic_caught={} elapsed={}",
        delay_ok,
        loop_runs == 5,
        cancel_returned && !cancelled_ran,
        worker_timers == M5_WORKER_TIMERS,
        panics > 0,
        crate::millis(started.elapsed())
    ));

    if timer_ok {
        log.log(&format!(
            "M5 self-test: done ({})",
            crate::millis(started.elapsed())
        ));
        Ok(())
    } else {
        Err("one or more timer checks failed".to_string())
    }
}
