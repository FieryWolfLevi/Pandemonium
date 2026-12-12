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
//! registry: one atomic load plus one small lookup on the creation fast path,
//! no allocation and no lock.  Delivery policy (game-thread queue versus
//! inline) belongs to the caller; [`NotifyEntry::inline`] carries the choice.

use std::collections::HashSet;
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use pndm_scan::layout::Memory;

use crate::layout::Layouts;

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
    next_id: AtomicU64,
    /// Serialises read-modify-publish writers.
    write_lock: Mutex<()>,
}

impl ObjectCreateRegistry {
    pub const fn new() -> Self {
        Self {
            current: AtomicPtr::new(core::ptr::null_mut()),
            next_id: AtomicU64::new(1),
            write_lock: Mutex::new(()),
        }
    }

    fn table(&self) -> Option<&'static NotifyTable> {
        let ptr = self.current.load(Ordering::Acquire);
        if ptr.is_null() {
            return None;
        }
        // SAFETY: published tables are never freed (bounded registration leak).
        Some(unsafe { &*ptr })
    }

    fn entries(&self) -> &'static [NotifyEntry] {
        self.table()
            .map(|table| table.entries.as_slice())
            .unwrap_or(&[])
    }

    fn publish(&self, entries: Vec<NotifyEntry>) {
        let classes = entries.iter().map(|entry| entry.base_class).collect();
        let ptr = Box::into_raw(Box::new(NotifyTable { entries, classes }));
        self.current.store(ptr, Ordering::Release);
    }

    pub fn register(&self, base_class: usize, inline: bool, callback: NotifyCallback) -> NotifyId {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let id = NotifyId(self.next_id.fetch_add(1, Ordering::Relaxed));
        let mut entries = self.entries().to_vec();
        entries.push(NotifyEntry {
            id,
            base_class,
            callback,
            inline,
        });
        self.publish(entries);
        id
    }

    /// Remove one registration.  Returns whether it existed.
    pub fn unregister(&self, id: NotifyId) -> bool {
        let _guard = self
            .write_lock
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let mut entries = self.entries().to_vec();
        let before = entries.len();
        entries.retain(|entry| entry.id != id);
        let removed = entries.len() != before;
        if removed {
            self.publish(entries);
        }
        removed
    }

    pub fn is_empty(&self) -> bool {
        self.entries().is_empty()
    }

    pub fn len(&self) -> usize {
        self.entries().len()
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
        if object == 0 || self.is_empty() {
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
        for entry in self.entries() {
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
        let class = object_class;
        self.entries().iter().any(|entry| {
            entry.base_class == base_class && class_is_a(memory, layouts, class, base_class)
        })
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
}
