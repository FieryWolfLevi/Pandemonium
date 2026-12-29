//! Minimal game-thread plumbing for M3–M5.
//!
//! Four pieces:
//!
//! * [`queue`]: a lock-free (Treiber stack) queue of boxed closures.  The
//!   `GameEngine_Tick` detour drains it at the start of every tick, which is
//!   how M3 runs `ProcessEvent` on the game thread without hooking anything
//!   else.
//! * [`timers`]: monotonic one-shot delays and repeating loops driven by that
//!   same tick drain, with bounded per-tick work and panic isolation.
//! * [`keys`]: standard scripting key names, exact modifier matching and
//!   edge-detected polling of registered keys while the game window is
//!   focused.
//! * [`detour`]: a hand-written x64 inline detour.  It copies at least 14 bytes
//!   of a fresh target prologue with `iced-x86`, relocates RIP-relative
//!   operands and relative branches, builds a trampoline and an
//!   argument-preserving stub, and patches the target with an absolute jump.
//!   If the target already starts with a jump it is chained without writing
//!   past that instruction: only the `E9` displacement or the `FF 25` pointer
//!   slot is swapped.
//!
//! The relocation and stub builders are pure byte transforms and are unit
//! tested on any host; only [`detour::install`] touches the live process (and
//! is Windows-only).

pub mod detour;
pub mod diag;
pub mod keys;
pub mod perf;
pub mod queue;
pub mod timers;

pub use detour::{
    absolute_jmp, build_stub, chain_rel32, chain_slot, leading_jump, prologue_len,
    rel32_cas_window, relocate, relocate_leading_jump, splice_rel32, LeadingJump, Relocated,
    JMP_REL32_LEN,
};
#[cfg(windows)]
pub use detour::{install, install_relay, install_relay_publishing, write_executable, Detour};
pub use diag::{clear_panic_logger, set_panic_logger, PanicLogger};
pub use keys::{
    bind_count, is_game_window_foreground, is_key_down, is_shift_down, key_code, key_name,
    modifiers_match, register_key_bind, unregister_key_bind, BindId, KeyCallback, Modifiers,
    KEY_NAMES,
};
pub use perf::{clear_logger as clear_perf_logger, set_logger as set_perf_logger, PerfLogger};
pub use queue::{
    drain, set_begin_tick_hook, set_first_tick_hook, set_tick_hook, submit, submit_boxed, JobQueue,
};
pub use timers::{
    cancel, execute_with_delay, loop_async, now_nanos, pending, pump as pump_timers, TimerId,
    TimerWheel,
};

/// Run a closure on the next game-thread tick.  Safe to call from any thread.
pub fn execute_in_game_thread<F>(job: F)
where
    F: FnOnce() + Send + 'static,
{
    submit(job);
}
