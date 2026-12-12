//! Watchdog for long-running Lua entries.
//!
//! A Lua entry can legitimately run for a while (a mod doing a large scan), so
//! this is deliberately only a diagnostic: after two seconds one line names the
//! entry, the thread and the engine operation it is currently waiting on.
//!
//! The monitor lives on its own thread and never calls into Lua.  It only reads
//! a small map protected by a plain `Mutex`; the Lua thread updates that map on
//! entry/exit and around engine calls, and never holds it while Lua or engine
//! code runs.  Logging happens after the map guard is dropped, so a slow log
//! sink cannot stall another entry (or the watchdog itself).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, Once};
use std::thread::{self, ThreadId};
use std::time::{Duration, Instant};

use crate::services::Logger;

/// Log once when a single Lua entry has been active for this long.
const STALL_AFTER: Duration = Duration::from_secs(2);
/// Monitor resolution.  The watchdog is a diagnostic, not a timer.
const POLL: Duration = Duration::from_millis(100);

struct Active {
    started: Instant,
    thread: ThreadId,
    label: String,
    waiting: Option<String>,
    logged: bool,
    logger: Arc<dyn Logger>,
}

static ACTIVE: Mutex<Option<HashMap<ThreadId, Active>>> = Mutex::new(None);
static STARTED: Once = Once::new();

fn with_active<R>(f: impl FnOnce(&mut HashMap<ThreadId, Active>) -> R) -> R {
    let mut slot = match ACTIVE.lock() {
        Ok(slot) => slot,
        Err(poisoned) => poisoned.into_inner(),
    };
    let map = slot.get_or_insert_with(HashMap::new);
    f(map)
}

/// The current Lua thread's active entry, if any.
fn update_current(f: impl FnOnce(&mut Active)) {
    let id = thread::current().id();
    with_active(|map| {
        if let Some(active) = map.get_mut(&id) {
            f(active);
        }
    });
}

fn stall_line(active: &Active) -> String {
    format!(
        "[PandemoniumLoader] M6 Lua watchdog: {} on {:?} has run for >{}s{}",
        active.label,
        active.thread,
        STALL_AFTER.as_secs(),
        active
            .waiting
            .as_deref()
            .map(|waiting| format!(" (waiting on {waiting})"))
            .unwrap_or_default()
    )
}

fn ensure_monitor() {
    STARTED.call_once(|| {
        let _ = thread::Builder::new()
            .name("pndm-lua-watchdog".to_string())
            .spawn(|| loop {
                thread::sleep(POLL);
                let lines: Vec<(Arc<dyn Logger>, String)> = with_active(|map| {
                    map.values_mut()
                        .filter(|active| !active.logged && active.started.elapsed() >= STALL_AFTER)
                        .map(|active| {
                            active.logged = true;
                            (active.logger.clone(), stall_line(active))
                        })
                        .collect()
                });
                for (logger, line) in lines {
                    logger.log(&line);
                }
            });
    });
}

/// Begin an outermost Lua entry on this thread.
pub fn enter(label: &str, logger: Arc<dyn Logger>) {
    let id = thread::current().id();
    with_active(|map| {
        map.insert(
            id,
            Active {
                started: Instant::now(),
                thread: id,
                label: label.to_string(),
                waiting: None,
                logged: false,
                logger,
            },
        );
    });
    ensure_monitor();
}

/// End the outermost Lua entry on this thread, logging one final line when the
/// monitor did not get a chance to observe the stall.
pub fn leave() {
    let id = thread::current().id();
    let stalled = with_active(|map| map.remove(&id)).and_then(|active| {
        (!active.logged && active.started.elapsed() >= STALL_AFTER)
            .then(|| (active.logger.clone(), stall_line(&active)))
    });
    if let Some((logger, line)) = stalled {
        logger.log(&line);
    }
}

/// Record what the current Lua entry is waiting on (engine call, construction,
/// ...).  Only the Lua thread updates this.
pub fn set_waiting(reason: &str) {
    update_current(|active| active.waiting = Some(reason.to_string()));
}

/// Clear the current wait reason after the engine call returns.
pub fn clear_waiting() {
    update_current(|active| active.waiting = None);
}
