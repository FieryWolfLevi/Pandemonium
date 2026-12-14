//! Bounded counters for releases intentionally suppressed by the live engine.
//!
//! Counts are release attempts, not distinct allocations or current heap usage.
//! Known bytes are original requested sizes where the caller still knows them;
//! engine-owned buffers and allocator overhead are not measured.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

const MAX_BUCKETS: usize = 256;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Snapshot {
    pub attempts: u64,
    pub known_bytes: u64,
    pub unknown_size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttributedBucket {
    pub subsystem: String,
    pub mod_id: String,
    pub snapshot: Snapshot,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttributedSnapshot {
    pub total: Snapshot,
    pub buckets: Vec<AttributedBucket>,
}

#[derive(Default)]
pub struct Retained {
    attempts: AtomicU64,
    known_bytes: AtomicU64,
    unknown_size: AtomicU64,
    buckets: Mutex<BTreeMap<(String, String), Snapshot>>,
}

impl Retained {
    pub const fn new() -> Self {
        Self {
            attempts: AtomicU64::new(0),
            known_bytes: AtomicU64::new(0),
            unknown_size: AtomicU64::new(0),
            buckets: Mutex::new(BTreeMap::new()),
        }
    }

    /// Record one non-null suppressed release. Log only at powers of two,
    /// bounding diagnostic volume while still reporting growth.
    pub fn record(&self, size: Option<usize>) -> Option<Snapshot> {
        let milestone = self.record_totals(size);
        milestone.then(|| self.snapshot())
    }

    /// Record one non-null suppressed release attributed to `(subsystem, mod_id)`.
    /// Returns a full attributed snapshot at power-of-two total-attempt milestones.
    pub fn record_attributed(
        &self,
        subsystem: &str,
        mod_id: &str,
        size: Option<usize>,
    ) -> Option<AttributedSnapshot> {
        let subsystem = if subsystem.is_empty() { "unknown" } else { subsystem };
        let mod_id = if mod_id.is_empty() { "loader" } else { mod_id };
        {
            let mut buckets = self.buckets.lock().unwrap_or_else(|e| e.into_inner());
            let key = if buckets.len() < MAX_BUCKETS
                || buckets.contains_key(&(subsystem.to_string(), mod_id.to_string()))
            {
                (subsystem.to_string(), mod_id.to_string())
            } else {
                ("other".to_string(), "other".to_string())
            };
            let entry = buckets.entry(key).or_default();
            entry.attempts = entry.attempts.saturating_add(1);
            match size {
                Some(bytes) => {
                    entry.known_bytes = entry
                        .known_bytes
                        .saturating_add(u64::try_from(bytes).unwrap_or(u64::MAX));
                }
                None => {
                    entry.unknown_size = entry.unknown_size.saturating_add(1);
                }
            }
        }
        let milestone = self.record_totals(size);
        milestone.then(|| self.attributed_snapshot())
    }

    fn record_totals(&self, size: Option<usize>) -> bool {
        match size {
            Some(size) => saturating_add(&self.known_bytes, u64::try_from(size).unwrap_or(u64::MAX)),
            None => saturating_add(&self.unknown_size, 1),
        };
        let old = saturating_add(&self.attempts, 1);
        let attempts = old.saturating_add(1);
        old != u64::MAX && attempts.is_power_of_two()
    }

    /// Concurrent snapshots may include counters from another in-flight update.
    pub fn snapshot(&self) -> Snapshot {
        Snapshot {
            attempts: self.attempts.load(Ordering::Relaxed),
            known_bytes: self.known_bytes.load(Ordering::Relaxed),
            unknown_size: self.unknown_size.load(Ordering::Relaxed),
        }
    }

    /// Snapshot of global totals together with per-`(subsystem, mod_id)` buckets.
    pub fn attributed_snapshot(&self) -> AttributedSnapshot {
        let buckets = {
            let guard = self.buckets.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .iter()
                .map(|((subsystem, mod_id), snapshot)| AttributedBucket {
                    subsystem: subsystem.clone(),
                    mod_id: mod_id.clone(),
                    snapshot: *snapshot,
                })
                .collect()
        };
        AttributedSnapshot {
            total: self.snapshot(),
            buckets,
        }
    }

    /// Format a human-readable attribution line that explicitly separates
    /// measured `known_bytes` from `unknown_size` attempt counts.
    pub fn format_summary(snapshot: &AttributedSnapshot) -> String {
        let mut out = format!(
            "[PandemoniumLoader] retained memory: {} suppressed release attempts, {} known requested bytes, {} attempts with unknown size (excludes other retention and allocator overhead; not live heap usage)",
            snapshot.total.attempts, snapshot.total.known_bytes, snapshot.total.unknown_size
        );
        if !snapshot.buckets.is_empty() {
            out.push_str(" | attribution:");
            for bucket in &snapshot.buckets {
                let _ = write!(
                    out,
                    " {}/{}(attempts={}, known_bytes={}, unknown_size={})",
                    bucket.subsystem,
                    bucket.mod_id,
                    bucket.snapshot.attempts,
                    bucket.snapshot.known_bytes,
                    bucket.snapshot.unknown_size
                );
            }
        }
        out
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

    #[test]
    fn attributed_accounting_separates_subsystem_mod_and_unknown_sizes() {
        let retained = Retained::new();
        let first = retained
            .record_attributed("call", "ModA", None)
            .expect("attempt 1 logs");
        assert_eq!(first.total, Snapshot { attempts: 1, known_bytes: 0, unknown_size: 1 });
        let second = retained
            .record_attributed("write", "ModB", Some(64))
            .expect("attempt 2 logs");
        assert_eq!(second.total, Snapshot { attempts: 2, known_bytes: 64, unknown_size: 1 });
        assert!(retained.record_attributed("call", "ModA", Some(16)).is_none());
        let fourth = retained
            .record_attributed("write", "", None)
            .expect("attempt 4 logs");
        assert_eq!(fourth.total, Snapshot { attempts: 4, known_bytes: 80, unknown_size: 2 });
        assert_eq!(
            fourth.buckets,
            vec![
                AttributedBucket {
                    subsystem: "call".into(),
                    mod_id: "ModA".into(),
                    snapshot: Snapshot { attempts: 2, known_bytes: 16, unknown_size: 1 },
                },
                AttributedBucket {
                    subsystem: "write".into(),
                    mod_id: "ModB".into(),
                    snapshot: Snapshot { attempts: 1, known_bytes: 64, unknown_size: 0 },
                },
                AttributedBucket {
                    subsystem: "write".into(),
                    mod_id: "loader".into(),
                    snapshot: Snapshot { attempts: 1, known_bytes: 0, unknown_size: 1 },
                },
            ]
        );
        let summary = Retained::format_summary(&fourth);
        assert!(summary.contains("4 suppressed release attempts, 80 known requested bytes, 2 attempts with unknown size"));
        assert!(summary.contains("call/ModA(attempts=2, known_bytes=16, unknown_size=1)"));
        assert!(summary.contains("write/ModB(attempts=1, known_bytes=64, unknown_size=0)"));
        assert!(summary.contains("write/loader(attempts=1, known_bytes=0, unknown_size=1)"));
    }
}
