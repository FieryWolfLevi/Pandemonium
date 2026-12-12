//! Retry cadence for calibration steps that wait on engine startup.
//!
//! The loader calibrates reflection layouts while the game is still starting.
//! Most failures there are hard (a structural invariant did not hold) and must
//! abort immediately, but a cold start can also report that an expected
//! `FName` has not been registered yet.  That failure is transient and is
//! retried until the engine has finished publishing its name table.
//!
//! The clock, sleep and attempt function are injected so the schedule can be
//! unit tested without waiting two minutes.  Progress logging is deliberately
//! sparse: at most one line per [`RetryPolicy::log_interval`], no matter how
//! often the attempt runs.

use std::time::Duration;

/// Retry cadence for a calibration step that depends on engine startup.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryPolicy {
    /// Delay between attempts.
    pub interval: Duration,
    /// Give up once this much time has passed since the first attempt.
    pub timeout: Duration,
    /// Minimum spacing between progress lines.
    pub log_interval: Duration,
}

impl RetryPolicy {
    pub const fn new(interval: Duration, timeout: Duration, log_interval: Duration) -> Self {
        Self {
            interval,
            timeout,
            log_interval,
        }
    }
}

/// One compact progress observation, emitted at most once per
/// [`RetryPolicy::log_interval`].
#[derive(Debug)]
pub struct RetryLog<'a, E> {
    /// 1-based attempt number that just failed.
    pub attempt: u32,
    /// Time since the first attempt.
    pub elapsed: Duration,
    /// The policy's total budget.
    pub timeout: Duration,
    /// The failure that will be retried.
    pub error: &'a E,
}

/// Final failure of [`retry_until`].
#[derive(Debug)]
pub struct RetryFailure<E> {
    /// The last attempt's error.
    pub error: E,
    /// Number of attempts made (at least one).
    pub attempts: u32,
    /// Time since the first attempt.
    pub elapsed: Duration,
    /// `true` when the policy exhausted its timeout, `false` when the last
    /// error was not retryable.
    pub retryable: bool,
}

/// Run `attempt` until it succeeds, a non-retryable error appears, or the
/// policy's timeout is spent.
///
/// `now` is the elapsed time since some fixed origin, `sleep` advances that
/// clock (normally [`std::thread::sleep`]), and `retryable` classifies an
/// error.  The same `context` is handed to the attempt and log closures so a
/// caller can share state (the loader shares its log writer) without interior
/// mutability.
pub fn retry_until<T, E, X, C, S, A, R, L>(
    policy: RetryPolicy,
    context: &mut X,
    mut now: C,
    mut sleep: S,
    mut attempt: A,
    mut retryable: R,
    mut log: L,
) -> Result<T, RetryFailure<E>>
where
    C: FnMut() -> Duration,
    S: FnMut(Duration),
    A: FnMut(&mut X, u32) -> Result<T, E>,
    R: FnMut(&E) -> bool,
    L: FnMut(&mut X, &RetryLog<'_, E>),
{
    let started = now();
    let mut attempts = 0u32;
    let mut last_log: Option<Duration> = None;

    loop {
        attempts += 1;
        match attempt(context, attempts) {
            Ok(value) => return Ok(value),
            Err(error) => {
                let elapsed = now().saturating_sub(started);
                if !retryable(&error) {
                    return Err(RetryFailure {
                        error,
                        attempts,
                        elapsed,
                        retryable: false,
                    });
                }
                if elapsed >= policy.timeout {
                    return Err(RetryFailure {
                        error,
                        attempts,
                        elapsed,
                        retryable: true,
                    });
                }
                let due = match last_log {
                    None => true,
                    Some(last) => elapsed.saturating_sub(last) >= policy.log_interval,
                };
                if due {
                    let event = RetryLog {
                        attempt: attempts,
                        elapsed,
                        timeout: policy.timeout,
                        error: &error,
                    };
                    log(context, &event);
                    last_log = Some(elapsed);
                }
                sleep(policy.interval);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    fn policy() -> RetryPolicy {
        RetryPolicy::new(
            Duration::from_secs(1),
            Duration::from_secs(120),
            Duration::from_secs(10),
        )
    }

    fn missing() -> String {
        "missing expected FName(s): PrimaryActorTick".to_string()
    }

    #[test]
    fn transient_missing_names_retry_until_the_timeout() {
        let clock = Cell::new(Duration::ZERO);
        let sleeps = Cell::new(0u32);
        let logs = RefCell::new(Vec::new());

        let result = retry_until(
            policy(),
            &mut (),
            || clock.get(),
            |delay| {
                sleeps.set(sleeps.get() + 1);
                clock.set(clock.get() + delay);
            },
            |_, _attempt| Err::<(), _>(missing()),
            |error| error.starts_with("missing expected FName(s)"),
            |_, event| logs.borrow_mut().push((event.attempt, event.elapsed)),
        );

        let failure = result.expect_err("missing FNames never become available");
        assert!(failure.retryable);
        assert_eq!(failure.attempts, 121);
        assert_eq!(failure.elapsed, Duration::from_secs(120));
        // Attempts at t=0..120 s: one immediate line, then one per 10 s.
        assert_eq!(sleeps.get(), 120);
        assert_eq!(
            logs.borrow().as_slice(),
            &[
                (1, Duration::ZERO),
                (11, Duration::from_secs(10)),
                (21, Duration::from_secs(20)),
                (31, Duration::from_secs(30)),
                (41, Duration::from_secs(40)),
                (51, Duration::from_secs(50)),
                (61, Duration::from_secs(60)),
                (71, Duration::from_secs(70)),
                (81, Duration::from_secs(80)),
                (91, Duration::from_secs(90)),
                (101, Duration::from_secs(100)),
                (111, Duration::from_secs(110)),
            ]
        );
    }

    #[test]
    fn hard_failures_stop_after_one_attempt() {
        let sleeps = Cell::new(0u32);
        let logs = Cell::new(0u32);

        let result = retry_until(
            policy(),
            &mut (),
            || Duration::ZERO,
            |_| sleeps.set(sleeps.get() + 1),
            |_, _| Err::<(), _>("layout mismatch: SuperStruct invariant failed".to_string()),
            |error| error.starts_with("missing expected FName(s)"),
            |_, _| logs.set(logs.get() + 1),
        );

        let failure = result.expect_err("layout mismatch must abort");
        assert!(!failure.retryable);
        assert_eq!(failure.attempts, 1);
        assert_eq!(sleeps.get(), 0);
        assert_eq!(logs.get(), 0);
    }

    #[test]
    fn success_after_two_retries_stops_the_clock() {
        let clock = Cell::new(Duration::ZERO);
        let tries = Cell::new(0u32);
        let sleeps = Cell::new(0u32);
        let logs = Cell::new(0u32);

        let result = retry_until(
            policy(),
            &mut (),
            || clock.get(),
            |delay| {
                sleeps.set(sleeps.get() + 1);
                clock.set(clock.get() + delay);
            },
            |_, _| {
                tries.set(tries.get() + 1);
                if tries.get() < 3 {
                    Err(missing())
                } else {
                    Ok(7)
                }
            },
            |error| error.starts_with("missing expected FName(s)"),
            |_, _| logs.set(logs.get() + 1),
        );

        assert_eq!(result.expect("third attempt succeeds"), 7);
        assert_eq!(tries.get(), 3);
        assert_eq!(sleeps.get(), 2);
        assert_eq!(clock.get(), Duration::from_secs(2));
        // Only the t=0 failure is logged; the second is inside the 10 s window.
        assert_eq!(logs.get(), 1);
    }
}
