//! Object-creation subscriptions (M4).
//!
//! `NotifyOnNewObject(class_path, callback)` resolves `class_path` to a live
//! `UClass*` through M2 reflection (the loader does the path lookup) and
//! registers a callback here.  The `StaticConstructObject_Internal` detour
//! calls [`ObjectCreateRegistry::dispatch`] with the freshly constructed
//! object; a subscription matches when the object's class **is** the base class
//! or derives from it through the `UStruct::SuperStruct` chain.
//!
//! The registry uses the same immutable-snapshot publication as the hook
//! registry: one guarded atomic load plus one small lookup on the creation
//! fast path, no allocation and no lock after the first thread/domain use.
//! Dropping that guard calls `reclaim()`; while a retired table is pinned
//! (`retired_count != 0`) an exiting reader locks `pending` (and the gate if
//! free), scans reader records and can allocate `Vec`s, so only
//! `retired_count == 0` keeps reader exit lock-free and allocation-free.
//! Replaced tables are reclaimed only after readers that could still hold
//! them leave dispatch.  Delivery policy (game-thread queue versus inline)
//! belongs to the caller; [`NotifyEntry::inline`] carries the choice.

use std::collections::HashSet;
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use pndm_scan::layout::Memory;

use crate::layout::Layouts;
use crate::snapshot::{self, Snapshot};

/// Safety bound for a corrupted/cyclic `SuperStruct` chain.
const MAX_SUPER_DEPTH: usize = 256;

/// A callback invoked with the created object's address.
pub type NotifyCallback = Arc<dyn Fn(usize) + Send + Sync>;

/// Identity of a create-listener registration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct NotifyId(pub u64);

/// One create-listener registration.
#[derive(Clone)]
pub struct NotifyEntry {
    pub id: NotifyId,
    /// The resolved `UClass*` the registration was made against.
    pub base_class: usize,
    pub callback: NotifyCallback,
    /// `true`: run on the constructing thread; `false`: the caller queues it
    /// to the game-thread pump.
    pub inline: bool,
}

struct NotifyTable {
    entries: Vec<NotifyEntry>,
    /// Exact base classes with a registration.  Checking this before walking
    /// `SuperStruct` keeps unrelated object construction on the cheap path.
    classes: HashSet<usize>,
}

/// Snapshot registry of object-creation subscriptions.
pub struct ObjectCreateRegistry {
    current: AtomicPtr<NotifyTable>,
    domain: snapshot::Domain,
    next_id: AtomicU64,
    /// Serialises read-modify-publish writers.
    write_lock: Mutex<()>,
}

impl ObjectCreateRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            domain: snapshot::Domain::new(),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<Snapshot<'_, NotifyTable>> {
        snapshot::load(&self.domain, &self.current)
    }

    fn publish(&self, entries: Vec<NotifyEntry>) {
        let classes = entries.iter().map(|entry| entry.base_class).collect();
        snapshot::publish(
            &self.domain,
            &self.current,
            NotifyTable { entries, classes },
        );
    }

    pub fn register(&self, base_class: usize, inline: bool, callback: NotifyCallback) -> NotifyId {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let id;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            id = NotifyId(self.next_id.fetch_add(1, Ordering::Relaxed));
            let mut entries = self
                .table()
                .map(|table| table.entries.clone())
                .unwrap_or_default();
            entries.push(NotifyEntry {
                id,
                base_class,
                callback,
                inline,
            });
            self.publish(entries);
        }
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: NotifyId) -> bool {
        let _reclaim = snapshot::WriterReclaim::new(&self.domain);
        let mut removed = false;
        {
            let _gate = self.domain.writer_gate();
            let _guard = self
                .write_lock
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let cloned = self.table().map(|table| table.entries.clone());
            if let Some(mut entries) = cloned {
                let before = entries.len();
                entries.retain(|entry| entry.id != id);
                removed = entries.len() != before;
                if removed {
                    self.publish(entries);
                }
            }
        }
        removed
    }

    pub fn is_empty(&self) -> bool {
        self.table().is_none_or(|table| table.entries.is_empty())
    }

    pub fn len(&self) -> usize {
        self.table().map_or(0, |table| table.entries.len())
    }

    /// Could `object_class` (or one of its bases) match a registration?
    ///
    /// The exact-class set is checked first; only a miss walks `SuperStruct`,
    /// so construction of an unrelated class never touches the object array or
    /// allocates a notification reference.
    pub fn matches_class(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        object_class: usize,
    ) -> bool {
        if object_class == 0 {
            return false;
        }
        let Some(table) = self.table() else {
            return false;
        };
        if table.entries.is_empty() {
            return false;
        }
        if table.classes.contains(&object_class) {
            return true;
        }
        table
            .entries
            .iter()
            .any(|entry| class_is_a(memory, layouts, object_class, entry.base_class))
    }

    /// Deliver `object` to every matching subscription.  `run` decides whether
    /// to call inline or queue; it receives the entry and the object address.
    pub fn dispatch(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        object: usize,
        object_class: usize,
        run: &mut dyn FnMut(&NotifyEntry, usize),
    ) {
        if object == 0 {
            return;
        }
        let Some(table) = self.table() else {
            return;
        };
        if table.entries.is_empty() {
            return;
        }
        let class = if object_class != 0 {
            object_class
        } else {
            read_class(memory, layouts, object).unwrap_or(0)
        };
        if class == 0 {
            return;
        }
        // `table` stays alive across `run`: a callback may unregister itself
        // or another listener, but this snapshot is only reclaimed after
        // dispatch returns and drops the guard.
        for entry in &table.entries {
            if class_is_a(memory, layouts, class, entry.base_class) {
                pndm_hook::perf::record_notify();
                run(entry, object);
            }
        }
    }

    pub fn matches(
        &self,
        layouts: &Layouts,
        memory: &dyn Memory,
        object_class: usize,
        base_class: usize,
    ) -> bool {
        if object_class == 0 || base_class == 0 {
            return false;
        }
        let Some(table) = self.table() else {
            return false;
        };
        let class = object_class;
        table.entries.iter().any(|entry| {
            entry.base_class == base_class && class_is_a(memory, layouts, class, base_class)
        })
    }
}

impl Drop for ObjectCreateRegistry {
    fn drop(&mut self) {
        let gate = self.domain.writer_gate();
        let ptr = self.current.swap(core::ptr::null_mut(), Ordering::SeqCst);
        if !ptr.is_null() {
            snapshot::retire(&self.domain, ptr);
        }
        drop(gate);
        self.domain.reclaim();
    }
}

impl Default for ObjectCreateRegistry {
    fn default() -> Self {
        Self::new()
    }
}

fn read_class(memory: &dyn Memory, layouts: &Layouts, object: usize) -> Option<usize> {
    let addr = object.checked_add(layouts.uobject.class as usize)?;
    pndm_scan::layout::read_ptr(memory, addr).filter(|value| *value != 0)
}

/// Whether `class` is `base_class` or derives from it.
///
/// Walks `UStruct::SuperStruct` with a cycle/bounds guard.  Both pointers are
/// live `UClass*` addresses.
pub fn class_is_a(memory: &dyn Memory, layouts: &Layouts, class: usize, base_class: usize) -> bool {
    if class == 0 || base_class == 0 {
        return false;
    }
    let mut current = class;
    for _ in 0..MAX_SUPER_DEPTH {
        if current == base_class {
            return true;
        }
        let Some(addr) = current.checked_add(layouts.ustruct.super_struct as usize) else {
            return false;
        };
        let Some(parent) = pndm_scan::layout::read_ptr(memory, addr) else {
            return false;
        };
        if parent == 0 || parent == current {
            return false;
        }
        current = parent;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::sync::atomic::{AtomicBool, AtomicUsize};

    use crate::snapshot::{
        exercise_reader_exit_during_owner_scan, exercise_reclaim_race, exercise_writer_pause,
        ReclaimControl,
    };

    struct DropCounter(Arc<AtomicUsize>);

    impl Drop for DropCounter {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    struct DropAction<F: FnOnce()>(Option<F>);

    impl<F: FnOnce()> Drop for DropAction<F> {
        fn drop(&mut self) {
            if let Some(action) = self.0.take() {
                action();
            }
        }
    }

    #[test]
    fn reader_guard_keeps_the_old_table_across_unregister() {
        let registry = ObjectCreateRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &counter;
        });
        let id = registry.register(0x1000, true, callback);

        let reader = registry.table().unwrap();
        assert_eq!(reader.entries.len(), 1);
        assert!(registry.unregister(id));
        assert!(registry.is_empty());
        assert_eq!(
            drops.load(Ordering::SeqCst),
            0,
            "an active reader must prevent reclamation"
        );
        assert_eq!(reader.entries[0].id, id);
        drop(reader);
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the old table must be reclaimed after the reader exits"
        );
    }

    #[test]
    fn dropping_the_registry_releases_its_current_snapshot() {
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &counter;
        });
        {
            let registry = ObjectCreateRegistry::new();
            registry.register(0x1000, true, callback);
            assert_eq!(drops.load(Ordering::SeqCst), 0);
        }
        assert_eq!(drops.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn reader_entering_after_stale_reclaim_scan_cannot_use_a_freed_notify_table() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: NotifyCallback = Arc::new(|_object| {});
        let _first = registry.register(0x1000, true, initial);
        let counter = DropCounter(drops.clone());
        let probe_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x1001, true, probe_callback);

        let control = ReclaimControl::new();
        control.pause_reclaim();
        registry.domain.set_test_control(control.clone());

        let reclaim_registry = registry.clone();
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let (observed, after) = exercise_reclaim_race(
            control,
            move || {
                let later: NotifyCallback = Arc::new(|_object| {});
                reclaim_registry.register(0x1002, true, later);
            },
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            drops.clone(),
        );
        assert_eq!(
            observed, 0,
            "a reader active after the released reclaim scan must not see its notification table freed"
        );
        assert_eq!(
            after, 1,
            "the retired notification table must be reclaimed after its reader exits"
        );
    }

    #[test]
    fn notify_destructor_stays_outside_the_writer_lock_and_writer_release_reclaims() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let under_lock = Arc::new(AtomicBool::new(false));
        let drop_registry = registry.clone();
        let drop_drops = drops.clone();
        let drop_under_lock = under_lock.clone();
        let action = DropAction(Some(move || {
            if drop_registry.write_lock.try_lock().is_err() {
                drop_under_lock.store(true, Ordering::SeqCst);
            }
            drop_drops.fetch_add(1, Ordering::SeqCst);
        }));
        let callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &action;
        });
        let id = registry.register(0x1100, true, callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let writer_registry = registry.clone();
        let reclaim_registry = registry.clone();
        let (before, during, after) = exercise_writer_pause(
            control,
            move || {
                assert!(writer_registry.unregister(id));
            },
            move || {
                reclaim_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(before, 0);
        assert_eq!(during, 0);
        assert_eq!(after, 1);
        assert!(!under_lock.load(Ordering::SeqCst));
    }

    #[test]
    fn reader_exit_during_gate_owner_stale_scan_reclaims_notify_table() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let drops = Arc::new(AtomicUsize::new(0));
        let initial: NotifyCallback = Arc::new(|_object| {});
        let _first = registry.register(0x1200, true, initial);
        let counter = DropCounter(drops.clone());
        let probe_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &counter;
        });
        let probe_id = registry.register(0x1201, true, probe_callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        let reader_registry = registry.clone();
        let retire_registry = registry.clone();
        let owner_registry = registry.clone();
        let (after_exit, after_owner) = exercise_reader_exit_during_owner_scan(
            control,
            move || {
                let held = reader_registry.table().unwrap();
                drop(held);
            },
            move || {
                assert!(retire_registry.unregister(probe_id));
            },
            move || {
                owner_registry.domain.reclaim();
            },
            drops.clone(),
        );
        assert_eq!(after_exit, 0);
        assert_eq!(
            after_owner, 1,
            "the last reader exit must hand off reclamation to the gate owner"
        );
    }

    #[test]
    fn rejects_zero_classes() {
        // No memory is touched for the trivial cases.
        struct NoMemory;
        impl Memory for NoMemory {
            fn read_into(&self, _addr: usize, _buf: &mut [u8]) -> bool {
                false
            }
        }
        let layouts = Layouts::default();
        assert!(!class_is_a(&NoMemory, &layouts, 0, 0x1000));
        assert!(!class_is_a(&NoMemory, &layouts, 0x1000, 0));
    }

    #[test]
    fn class_set_rejects_unrelated_classes() {
        struct NoMemory;
        impl Memory for NoMemory {
            fn read_into(&self, _addr: usize, _buf: &mut [u8]) -> bool {
                false
            }
        }
        let registry = ObjectCreateRegistry::new();
        let callback: NotifyCallback = Arc::new(|_| {});
        registry.register(0x1000, true, callback);
        let layouts = Layouts::default();
        assert!(registry.matches_class(&layouts, &NoMemory, 0x1000));
        assert!(!registry.matches_class(&layouts, &NoMemory, 0x3000));
    }

    #[test]
    fn concurrent_registrations_do_not_lose_entries() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let callback: NotifyCallback = Arc::new(|_| {});
        let mut threads = Vec::new();
        for _ in 0..8 {
            let registry = registry.clone();
            let callback = callback.clone();
            threads.push(std::thread::spawn(move || {
                for _ in 0..50 {
                    registry.register(0x1000, true, callback.clone());
                }
            }));
        }
        for thread in threads {
            thread.join().unwrap();
        }
        assert_eq!(registry.len(), 400);
    }

    #[test]
    fn panicking_notify_register_reclaims_the_retired_table() {
        let registry = ObjectCreateRegistry::new();
        let first_drops = Arc::new(AtomicUsize::new(0));
        let first_counter = DropCounter(first_drops.clone());
        let first_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &first_counter;
        });
        let first_weak = Arc::downgrade(&first_callback);
        let first_id = registry.register(0x1400, true, first_callback);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);

        let second_drops = Arc::new(AtomicUsize::new(0));
        let second_counter = DropCounter(second_drops.clone());
        let second_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &second_counter;
        });
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.register(0x1401, true, second_callback)
        }));
        assert!(result.is_err());
        assert_eq!(
            first_weak.strong_count(),
            1,
            "the notification table retired by the panicking writer must be reclaimed"
        );
        assert_eq!(second_drops.load(Ordering::SeqCst), 0);
        let second_id = {
            let table = registry.table().unwrap();
            table
                .entries
                .iter()
                .find(|entry| entry.base_class == 0x1401)
                .unwrap()
                .id
        };
        assert!(registry.unregister(second_id));
        assert_eq!(second_drops.load(Ordering::SeqCst), 1);
        assert_eq!(first_weak.strong_count(), 1);
        assert!(registry.unregister(first_id));
        assert_eq!(first_drops.load(Ordering::SeqCst), 1);
        assert!(registry.is_empty());
    }

    #[test]
    fn panicking_notify_unregister_reclaims_the_retired_table() {
        let registry = ObjectCreateRegistry::new();
        let drops = Arc::new(AtomicUsize::new(0));
        let counter = DropCounter(drops.clone());
        let callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &counter;
        });
        let id = registry.register(0x1402, true, callback);

        let control = ReclaimControl::new();
        control.panic_writer_once();
        registry.domain.set_test_control(control);
        let result =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| registry.unregister(id)));
        assert!(result.is_err());
        assert_eq!(
            drops.load(Ordering::SeqCst),
            1,
            "the notification table retired by the panicking unregister must be reclaimed"
        );
        assert!(registry.is_empty());
    }

    #[test]
    fn notify_destructor_reentrant_unregister_is_drained_by_outer_reclaim() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let c_drops = Arc::new(AtomicUsize::new(0));
        let c_counter = DropCounter(c_drops.clone());
        let c_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &c_counter;
        });
        let c_id = registry.register(0x1300, true, c_callback);

        let reentrant_done = Arc::new(AtomicUsize::new(0));
        let reentrant_ok = Arc::new(AtomicBool::new(false));
        let b_registry = registry.clone();
        let b_done = reentrant_done.clone();
        let b_ok = reentrant_ok.clone();
        let action = DropAction(Some(move || {
            let removed = b_registry.unregister(c_id);
            b_ok.store(removed, Ordering::SeqCst);
            b_done.fetch_add(1, Ordering::SeqCst);
        }));
        let b_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &action;
        });
        let b_id = registry.register(0x1301, true, b_callback);

        assert!(registry.unregister(b_id));
        assert_eq!(reentrant_done.load(Ordering::SeqCst), 1);
        assert!(reentrant_ok.load(Ordering::SeqCst));
        assert_eq!(
            c_drops.load(Ordering::SeqCst),
            1,
            "the notification table retired by the destructor's reentrant unregister must be drained"
        );
        assert!(registry.is_empty());
    }

    #[test]
    fn notify_destructor_reentrant_register_retires_previous_table_without_deadlock() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let d_drops = Arc::new(AtomicUsize::new(0));
        let d_registry = registry.clone();
        let d_counter_src = d_drops.clone();
        let d_done = Arc::new(AtomicBool::new(false));
        let d_done_cb = d_done.clone();
        let action = DropAction(Some(move || {
            let counter = DropCounter(d_counter_src.clone());
            let callback: NotifyCallback = Arc::new(move |_object| {
                let _ = &counter;
            });
            let _ = d_registry.register(0x1303, true, callback);
            d_done_cb.store(true, Ordering::SeqCst);
        }));
        let b_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &action;
        });
        let b_id = registry.register(0x1302, true, b_callback);

        assert!(registry.unregister(b_id));
        assert!(d_done.load(Ordering::SeqCst));
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert_eq!(registry.len(), 1);
        let d_id = registry.table().unwrap().entries[0].id;
        assert_eq!(d_drops.load(Ordering::SeqCst), 0);
        assert!(registry.unregister(d_id));
        assert_eq!(d_drops.load(Ordering::SeqCst), 1);
        assert!(registry.is_empty());
    }

    struct NoMemory;

    impl Memory for NoMemory {
        fn read_into(&self, _addr: usize, _buf: &mut [u8]) -> bool {
            false
        }
    }

    #[test]
    fn panicking_notify_unregister_with_held_reader_reclaims_after_panic() {
        let registry = Arc::new(ObjectCreateRegistry::new());
        let old_drops = Arc::new(AtomicUsize::new(0));
        let old_counter = DropCounter(old_drops.clone());
        let old_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &old_counter;
        });
        let old_weak = Arc::downgrade(&old_callback);
        let old_id = registry.register(0x1600, true, old_callback);

        let pinned_drops = Arc::new(AtomicUsize::new(0));
        let pinned_counter = DropCounter(pinned_drops.clone());
        let pinned_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &pinned_counter;
        });
        let pinned_weak = Arc::downgrade(&pinned_callback);
        let pinned_id = registry.register(0x1601, true, pinned_callback);

        let peer_drops = Arc::new(AtomicUsize::new(0));
        let peer_calls = Arc::new(AtomicUsize::new(0));
        let peer_counter = DropCounter(peer_drops.clone());
        let peer_calls_cb = peer_calls.clone();
        let peer_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &peer_counter;
            peer_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let peer_weak = Arc::downgrade(&peer_callback);
        let peer_id = registry.register(0x1602, true, peer_callback);

        let control = ReclaimControl::new();
        registry.domain.set_test_control(control.clone());
        control.pause_reclaim();
        let pauser_registry = registry.clone();
        let pauser = std::thread::spawn(move || {
            assert!(pauser_registry.unregister(old_id));
        });
        control.wait_reclaim_paused();
        let held = registry.table().unwrap();
        assert_eq!(held.entries.len(), 2);
        assert!(held.entries.iter().all(|entry| entry.id != old_id));
        assert!(held.entries.iter().any(|entry| entry.id == pinned_id));
        assert!(held.entries.iter().any(|entry| entry.id == peer_id));
        assert_eq!(old_weak.strong_count(), 1);

        control.panic_writer_once();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            registry.unregister(pinned_id)
        }));
        assert!(result.is_err());
        let old_reclaimed_during_panic = old_drops.load(Ordering::SeqCst);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.entries.len(), 2);
        assert!(held.entries.iter().any(|entry| entry.id == pinned_id));
        assert_eq!(registry.len(), 1);

        control.release_reclaim();
        pauser.join().unwrap();
        assert_eq!(
            old_reclaimed_during_panic, 1,
            "WriterReclaim must reclaim the older retired notification table while the held reader pins the newer one"
        );
        assert_eq!(
            pinned_weak.strong_count(),
            1,
            "the reader-pinned notification table must retain its captured callback"
        );
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(old_weak.strong_count(), 0);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);

        let later_drops = Arc::new(AtomicUsize::new(0));
        let later_calls = Arc::new(AtomicUsize::new(0));
        let later_counter = DropCounter(later_drops.clone());
        let later_calls_cb = later_calls.clone();
        let later_callback: NotifyCallback = Arc::new(move |_object| {
            let _ = &later_counter;
            later_calls_cb.fetch_add(1, Ordering::SeqCst);
        });
        let later_weak = Arc::downgrade(&later_callback);
        let later_id = registry.register(0x1603, true, later_callback);

        let layouts = Layouts::default();
        let memory = NoMemory;
        let mut delivered = 0usize;
        registry.dispatch(&layouts, &memory, 1, 0x1602, &mut |entry, object| {
            delivered += 1;
            (entry.callback)(object);
        });
        assert_eq!(delivered, 1);
        assert_eq!(peer_calls.load(Ordering::SeqCst), 1);
        registry.dispatch(&layouts, &memory, 1, 0x1603, &mut |entry, object| {
            delivered += 1;
            (entry.callback)(object);
        });
        assert_eq!(delivered, 2);
        assert_eq!(later_calls.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 0);
        assert_eq!(held.entries.len(), 2);

        drop(held);
        assert_eq!(
            pinned_drops.load(Ordering::SeqCst),
            1,
            "the reader-pinned notification table must drop its callback exactly once after the reader releases"
        );
        assert_eq!(pinned_weak.strong_count(), 0);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_drops.load(Ordering::SeqCst), 0);
        assert_eq!(later_weak.strong_count(), 1);

        registry.domain.reclaim();
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        let mut delivered = 0usize;
        registry.dispatch(&layouts, &memory, 1, 0x1602, &mut |entry, object| {
            delivered += 1;
            (entry.callback)(object);
        });
        assert_eq!(delivered, 1);
        assert_eq!(peer_calls.load(Ordering::SeqCst), 2);

        assert!(registry.unregister(peer_id));
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_weak.strong_count(), 0);
        assert!(registry.unregister(later_id));
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_weak.strong_count(), 0);
        assert!(registry.is_empty());
        drop(registry);
        assert_eq!(old_drops.load(Ordering::SeqCst), 1);
        assert_eq!(pinned_drops.load(Ordering::SeqCst), 1);
        assert_eq!(peer_drops.load(Ordering::SeqCst), 1);
        assert_eq!(later_drops.load(Ordering::SeqCst), 1);
    }
}
