//! Panic reporting for timer and keybind callbacks.
//!
//! `pndm-hook` cannot depend on the loader's log writer, so the loader installs
//! one function pointer here at startup.  Nothing in this module allocates on
//! the normal path: a report is handed to the logger as a plain UTF-8 slice.
//!
//! A panic inside a callback never escapes into engine frames: the callback
//! wrapper in [`crate::timers`] and [`crate::keys`] catches it, formats one
//! line and calls the logger.  If no logger is installed the panic is still
//! isolated; only the message is dropped.

use std::any::Any;
use std::sync::atomic::{AtomicUsize, Ordering};

/// `extern "system" fn(pointer, length)` over a UTF-8 message.
pub type PanicLogger = extern "system" fn(*const u8, usize);

static LOGGER: AtomicUsize = AtomicUsize::new(0);

/// Install the process-wide panic logger.  Pass the address of an
/// `extern "system" fn(*const u8, usize)`; `0` disables reporting again.
pub fn set_panic_logger(logger: PanicLogger) {
    LOGGER.store(logger as usize, Ordering::Release);
}

/// Remove the panic logger.
pub fn clear_panic_logger() {
    LOGGER.store(0, Ordering::Release);
}

/// Hand one complete message to the installed logger.
pub(crate) fn report(message: &str) {
    let address = LOGGER.load(Ordering::Acquire);
    if address == 0 {
        return;
    }
    // SAFETY: `set_panic_logger` only stores the address of a `PanicLogger`,
    // and the referenced function lives for the process lifetime.
    let logger: PanicLogger = unsafe { core::mem::transmute(address) };
    logger(message.as_ptr(), message.len());
}

pub(crate) fn panic_message(payload: &(dyn Any + Send)) -> &str {
    if let Some(text) = payload.downcast_ref::<&str>() {
        text
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text.as_str()
    } else {
        "non-string panic payload"
    }
}

/// Report a caught callback panic.  This is the only place that allocates, and
/// it only runs on the panic path.
pub(crate) fn report_panic(scope: &str, label: &str, payload: &(dyn Any + Send)) {
    report(&format!(
        "PandemoniumLoader {scope} {label} panicked (caught): {}",
        panic_message(payload)
    ));
}
