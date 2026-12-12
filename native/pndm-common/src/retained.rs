//! Bounded counters for releases intentionally suppressed by the live engine.
//!
//! Counts are release attempts, not distinct allocations or current heap usage.
//! Known bytes are original requested sizes where the caller still knows them;
//! engine-owned buffers and allocator overhead are not measured.

use std::sync::atomic::{AtomicU64, Ordering};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Snapshot {
    pub attempts: u64,
    pub known_bytes: u64,
    pub unknown_size: u64,
}

#[derive(Default)]
pub struct Retained {
    attempts: AtomicU64,
    known_bytes: AtomicU64,
    unknown_size: AtomicU64,
}

impl Retained {
    pub const fn new() -> Self {
        Self {
            attempts: AtomicU64::new(0),
            known_bytes: AtomicU64::new(0),
            unknown_size: AtomicU64::new(0),
        }
    }

    /// Record one non-null suppressed release. Log only at powers of two,
    /// bounding diagnostic volume while still reporting growth.
    pub fn record(&self, size: Option<usize>) -> Option<Snapshot> {
        match size {
            Some(size) => saturating_add(&self.known_bytes, u64::try_from(size).unwrap_or(u64::MAX)),
            None => saturating_add(&self.unknown_size, 1),
        };
        let old = saturating_add(&self.attempts, 1);
        let attempts = old.saturating_add(1);
        if old != u64::MAX && attempts.is_power_of_two() {
            Some(self.snapshot())
        } else {
            None
        }
    }

    /// Concurrent snapshots may include counters from another in-flight update.
    pub fn snapshot(&self) -> Snapshot {
        Snapshot {
            attempts: self.attempts.load(Ordering::Relaxed),
            known_bytes: self.known_bytes.load(Ordering::Relaxed),
            unknown_size: self.unknown_size.load(Ordering::Relaxed),
        }
    }
}

fn saturating_add(value: &AtomicU64, amount: u64) -> u64 {
    let mut old = value.load(Ordering::Relaxed);
    loop {
        match value.compare_exchange_weak(
            old, old.saturating_add(amount), Ordering::Relaxed, Ordering::Relaxed,
        ) {
            Ok(previous) => return previous,
            Err(current) => old = current,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_and_unknown_sizes_are_counted_and_logs_are_bounded() {
        let retained = Retained::new();
        assert_eq!(retained.record(Some(12)), Some(Snapshot { attempts: 1, known_bytes: 12, unknown_size: 0 }));
        assert_eq!(retained.record(None), Some(Snapshot { attempts: 2, known_bytes: 12, unknown_size: 1 }));
        assert_eq!(retained.record(Some(4)), None);
        assert_eq!(retained.record(None), Some(Snapshot { attempts: 4, known_bytes: 16, unknown_size: 2 }));
    }

    #[test]
    fn counters_saturate_without_repeated_logging() {
        let retained = Retained::new();
        retained.attempts.store(u64::MAX - 1, Ordering::Relaxed);
        retained.known_bytes.store(u64::MAX - 1, Ordering::Relaxed);
        retained.unknown_size.store(u64::MAX, Ordering::Relaxed);
        assert_eq!(retained.record(Some(10)), None);
        assert_eq!(retained.record(None), None);
        assert_eq!(retained.snapshot(), Snapshot { attempts: u64::MAX, known_bytes: u64::MAX, unknown_size: u64::MAX });
    }
}
