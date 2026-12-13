//! Micro-benchmark style guards for the two reflection lookups on the Lua hot
//! path: `FindFirstOf` and cached property lookup.
//!
//! A synthetic object array with 200k objects is built once.  The first class
//! search is allowed to scan the array (it resolves and caches the `UClass`),
//! but the second one must only compare `ClassPrivate` pointers.  A property
//! hit is cached under `(class pointer, name)`, so repeated Lua `obj.Field`
//! reads do not walk the whole `FProperty` chain again.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_ue::{Layouts, NameSource, ObjPtr, ObjectArray, Reflection};

const GU: usize = 0x1_0000;
const CHUNK_TABLE: usize = 0x3_0000;
const ITEM_BASE: usize = 0x10_0000;
const OBJ_BASE: usize = 0x100_0000;
const CLASS_BASE: usize = 0x800_0000;
const STRIDE: usize = 0x40;
const CHUNK_SIZE: u32 = 64 * 1024;
const COUNT: u32 = 200_000;

const NONE: u32 = 0;
const CLASS: u32 = 1;
const BENCH_ACTOR: u32 = 2;
const ROOT_WIDGET: u32 = 3;
const OBJECT_PROPERTY: u32 = 4;

const CLASS_OBJECT: usize = CLASS_BASE;
const TARGET_CLASS: usize = CLASS_BASE + 0x100;
const PROPERTY: usize = CLASS_BASE + 0x300;
const FIELD_CLASS: usize = CLASS_BASE + 0x500;

const LAYOUT: GUObjectArrayLayout = GUObjectArrayLayout {
    objects_offset: 0,
    num_elements_offset: 0x08,
    max_elements_offset: 0x0c,
    num_chunks_offset: 0x10,
    max_chunks_offset: 0x14,
    item_size: 0x18,
    object_offset: 0x08,
    chunk_size: CHUNK_SIZE,
};

/// Object address for array index `index`.  Index 0/1 are the two class
/// objects; the 200k instances start at index 2.
fn object_addr(index: u32) -> usize {
    match index {
        0 => CLASS_OBJECT,
        1 => TARGET_CLASS,
        _ => OBJ_BASE + (index as usize - 2) * STRIDE,
    }
}

struct Flat {
    regions: Vec<(usize, Vec<u8>)>,
}

impl Flat {
    fn new() -> Self {
        Self {
            regions: Vec::new(),
        }
    }

    fn map(&mut self, base: usize, len: usize) {
        self.regions.push((base, vec![0u8; len]));
    }

    fn put(&mut self, addr: usize, bytes: &[u8]) {
        for (base, data) in &mut self.regions {
            if addr >= *base && addr + bytes.len() <= *base + data.len() {
                let start = addr - *base;
                data[start..start + bytes.len()].copy_from_slice(bytes);
                return;
            }
        }
        panic!("write at {addr:#x} is outside every mapped region");
    }

    fn put_u32(&mut self, addr: usize, value: u32) {
        self.put(addr, &value.to_le_bytes());
    }

    fn put_u64(&mut self, addr: usize, value: u64) {
        self.put(addr, &value.to_le_bytes());
    }

    fn put_object(&mut self, addr: usize, name: u32, class: usize) {
        self.put_u64(addr, 0x6fff_f0b2_a8f8); // vtable
        self.put_u32(addr + 0x08, 0x4000_8000); // ObjectFlags
        self.put_u32(addr + 0x0c, 0); // InternalIndex (not used by the lookups)
        self.put_u64(addr + 0x10, class as u64); // ClassPrivate
        self.put_u32(addr + 0x18, name); // FName::ComparisonIndex
        self.put_u32(addr + 0x1c, 0); // FName::Number
        self.put_u64(addr + 0x20, 0); // OuterPrivate
    }
}

impl Memory for Flat {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        let Some(end) = addr.checked_add(buf.len()) else {
            return false;
        };
        for (base, data) in &self.regions {
            let region_end = base + data.len();
            if addr >= *base && end <= region_end {
                buf.copy_from_slice(&data[addr - base..end - base]);
                return true;
            }
        }
        false
    }
}

struct Names(HashMap<u32, String>);

impl NameSource for Names {
    fn base_name(&self, comparison_index: u32) -> Option<String> {
        self.0.get(&comparison_index).cloned()
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        if name == "None" || name.is_empty() {
            return Some((NONE, 0));
        }
        self.0
            .iter()
            .find(|(_, value)| value.as_str() == name)
            .map(|(index, _)| (*index, 0))
    }
}

fn benchmark_scene() -> (Flat, Names) {
    benchmark_scene_sized(COUNT)
}

fn benchmark_scene_sized(count: u32) -> (Flat, Names) {
    let total = count + 2;
    let mut mem = Flat::new();
    mem.map(GU, 0x20);
    mem.map(CHUNK_TABLE, 8 * 8);
    mem.map(ITEM_BASE, total as usize * 0x18);
    mem.map(OBJ_BASE, total as usize * STRIDE);
    mem.map(CLASS_BASE, 0x800);

    // Object array header: 200k instances plus the two class objects.
    // `Objects` points directly at the chunk-pointer table.
    mem.put_u64(GU, CHUNK_TABLE as u64);
    mem.put_u32(GU + 0x08, total);
    mem.put_u32(GU + 0x0c, total);
    mem.put_u32(GU + 0x10, 3);
    mem.put_u32(GU + 0x14, 4);

    for chunk in 0..4u32 {
        let item = ITEM_BASE + chunk as usize * CHUNK_SIZE as usize * 0x18;
        mem.put_u64(CHUNK_TABLE + chunk as usize * 8, item as u64);
    }
    for index in 0..total {
        let item = ITEM_BASE + index as usize * 0x18;
        mem.put_u32(item, index);
        mem.put_u64(item + 0x08, object_addr(index) as u64);
    }

    // Names: None, Class, BenchActor, RootWidget, ObjectProperty.
    let names = HashMap::from([
        (NONE, "None".to_string()),
        (CLASS, "Class".to_string()),
        (BENCH_ACTOR, "BenchActor".to_string()),
        (ROOT_WIDGET, "RootWidget".to_string()),
        (OBJECT_PROPERTY, "ObjectProperty".to_string()),
    ]);

    mem.put_object(CLASS_OBJECT, CLASS, CLASS_OBJECT);
    mem.put_object(TARGET_CLASS, BENCH_ACTOR, CLASS_OBJECT);
    for index in 2..total {
        mem.put_object(object_addr(index), BENCH_ACTOR, TARGET_CLASS);
    }

    // TARGET_CLASS.ChildProperties -> PROPERTY.  The default UE5 offsets are
    // used (`UStruct::ChildProperties` +0x50, `FField::Next` +0x18,
    // `FField::NamePrivate` +0x20, `FProperty::Offset_Internal` +0x44).
    mem.put_u64(TARGET_CLASS + 0x50, PROPERTY as u64);
    mem.put_u64(TARGET_CLASS + 0x40, 0); // SuperStruct
    mem.put_u64(PROPERTY + 0x08, FIELD_CLASS as u64);
    mem.put_u64(PROPERTY + 0x18, 0); // FField::Next
    mem.put_u32(PROPERTY + 0x20, ROOT_WIDGET);
    mem.put_u32(PROPERTY + 0x24, 0);
    mem.put_u32(PROPERTY + 0x30, 1); // ArrayDim
    mem.put_u32(PROPERTY + 0x34, 8); // ElementSize
    mem.put_u32(PROPERTY + 0x44, 0x30); // Offset_Internal
    mem.put_u64(FIELD_CLASS + 0x08, OBJECT_PROPERTY as u64); // FName {index, number=0}

    (mem, Names(names))
}

#[test]
fn missing_class_and_instance_lookups_are_constant_time() {
    let (memory, names) = benchmark_scene();
    let array = ObjectArray::new(&memory, GU, LAYOUT);
    let mut reflection = Reflection::new(array, names).with_layouts(Layouts::default());

    // `with_layouts` built the index at boot, so even the very first lookup of
    // a missing class is a hash probe rather than a full object-array sweep.
    let started = Instant::now();
    assert_eq!(reflection.find_class_by_name("NeverSeen"), None);
    let first_missing_elapsed = started.elapsed();
    assert!(
        first_missing_elapsed < Duration::from_millis(50),
        "first missing class lookup took {first_missing_elapsed:?}"
    );

    // Build the incremental index once (this is the only full sweep).
    assert_eq!(
        reflection.find_class_by_name("BenchActor"),
        Some(ObjPtr::from_raw(TARGET_CLASS))
    );

    let started = Instant::now();
    for _ in 0..1_000 {
        assert_eq!(reflection.find_class_by_name("DoesNotExist"), None);
        assert_eq!(reflection.find_first_of("DoesNotExist"), None);
        assert!(reflection.find_all_of("DoesNotExist").is_empty());
    }
    let missing_elapsed = started.elapsed();
    assert!(
        missing_elapsed < Duration::from_millis(500),
        "1000 missing class/instance lookups took {missing_elapsed:?}; \
         the incremental index must not rescan the array"
    );

    let started = Instant::now();
    let first = reflection.find_first_of("BenchActor");
    let present_elapsed = started.elapsed();
    assert_eq!(first, Some(ObjPtr::from_raw(object_addr(2))));
    assert!(
        present_elapsed < Duration::from_millis(500),
        "present FindFirstOf took {present_elapsed:?}"
    );
}

#[test]
fn find_first_of_and_cached_property_lookup_stay_bounded() {
    let (memory, names) = benchmark_scene();
    let array = ObjectArray::new(&memory, GU, LAYOUT);
    let mut reflection = Reflection::new(array, names).with_layouts(Layouts::default());

    let class = reflection.find_class_by_name("BenchActor");
    assert_eq!(class, Some(ObjPtr::from_raw(TARGET_CLASS)));

    // The first search resolves the `UClass` by scanning once.
    let started = Instant::now();
    let first = reflection.find_first_of("BenchActor");
    let first_elapsed = started.elapsed();
    assert_eq!(first, Some(ObjPtr::from_raw(object_addr(2))));

    // Afterwards the class is cached and the scan only compares ClassPrivate.
    let started = Instant::now();
    let second = reflection.find_first_of("BenchActor");
    let second_elapsed = started.elapsed();
    assert_eq!(second, first);

    let started = Instant::now();
    let property = reflection
        .find_property(ObjPtr::from_raw(TARGET_CLASS), "RootWidget")
        .expect("property must be found");
    let property_elapsed = started.elapsed();
    assert_eq!(property.offset, 0x30);

    let started = Instant::now();
    for _ in 0..1_000 {
        assert!(reflection
            .find_property(ObjPtr::from_raw(TARGET_CLASS), "RootWidget")
            .is_some());
    }
    let cached_elapsed = started.elapsed();

    // Generous limits: the point is to catch an O(objects) or
    // O(properties-per-call) regression, not to benchmark a specific machine.
    assert!(
        first_elapsed < Duration::from_secs(5),
        "first FindFirstOf took {first_elapsed:?}"
    );
    assert!(
        second_elapsed < Duration::from_millis(500),
        "cached FindFirstOf took {second_elapsed:?}"
    );
    assert!(
        property_elapsed < Duration::from_millis(250),
        "first property lookup took {property_elapsed:?}"
    );
    assert!(
        cached_elapsed < Duration::from_millis(500),
        "1000 cached property lookups took {cached_elapsed:?}"
    );
}

/// Memory wrapper that lets a test change the object array after the
/// reflection indexes were built (the engine assigns serials lazily).
struct Live(std::cell::RefCell<Flat>);

impl Memory for Live {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        self.0.borrow().read_into(addr, buf)
    }
}

#[test]
fn lazily_assigned_serials_do_not_invalidate_indexed_objects() {
    let (memory, names) = benchmark_scene();
    let live = Live(std::cell::RefCell::new(memory));
    let array = ObjectArray::new(&live, GU, LAYOUT);
    let mut reflection = Reflection::new(array, names).with_layouts(Layouts::default());
    let before = reflection.find_all_of("BenchActor").len();
    assert_eq!(before, COUNT as usize);

    // The engine hands out FUObjectItem::SerialNumber on the first weak
    // pointer: assign one to every probe slot and to a few instances.
    let total = COUNT + 2;
    for index in [0, 2, 3, total / 2, total - 1] {
        live.0
            .borrow_mut()
            .put_u32(ITEM_BASE + index as usize * 0x18 + 0x10, 41 + index);
    }

    let started = Instant::now();
    let after = reflection.find_all_of("BenchActor");
    assert_eq!(
        after.len(),
        COUNT as usize,
        "lazy serials dropped live objects"
    );
    assert_eq!(
        reflection.find_first_of("BenchActor"),
        Some(ObjPtr::from_raw(object_addr(2)))
    );
    // A rebuild of the 200k-object index would take far longer than a lookup.
    assert!(started.elapsed() < Duration::from_secs(2));

    // Negative caches: repeated misses stay cheap and a later class appears.
    for _ in 0..100 {
        assert_eq!(reflection.find_class_by_name("NotYetLoaded"), None);
        assert_eq!(reflection.find_object_by_path("/Game/Nope.Nope_C"), None);
    }
}

#[test]
fn reused_non_probe_slots_eventually_reconcile_class_instance_and_path() {
    let (memory, mut names) = benchmark_scene_sized(100);
    const NEW_NAME: u32 = 55;
    const INSTANCE_NAME: u32 = 56;
    const NEW_CLASS: usize = CLASS_BASE + 0x600;
    const NEW_INSTANCE: usize = CLASS_BASE + 0x700;
    names.0.insert(NEW_NAME, "FreshActor".to_string());
    names.0.insert(INSTANCE_NAME, "FreshInstance".to_string());
    let live = Live(std::cell::RefCell::new(memory));
    let array = ObjectArray::new(&live, GU, LAYOUT);
    let mut reflection = Reflection::new(array, names).with_layouts(Layouts::default());
    assert_eq!(reflection.find_class_by_name("FreshActor"), None);
    assert_eq!(reflection.find_object_by_path("FreshActor"), None);
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(NEW_CLASS, NEW_NAME, CLASS_OBJECT);
        mem.put_object(NEW_INSTANCE, INSTANCE_NAME, NEW_CLASS);
        mem.put_u64(NEW_CLASS + 0x40, TARGET_CLASS as u64);
        mem.put_u64(ITEM_BASE + 42 * 0x18 + 0x08, NEW_CLASS as u64);
        mem.put_u64(ITEM_BASE + 43 * 0x18 + 0x08, NEW_INSTANCE as u64);
    }
    for _ in 0..1000 {
        reflection.advance_indexes(Duration::from_millis(5));
        if reflection.find_class_by_name("FreshActor").is_some() {
            break;
        }
    }
    assert_eq!(
        reflection.find_class_by_name("FreshActor"),
        Some(ObjPtr::from_raw(NEW_CLASS))
    );
    assert_eq!(
        reflection.find_first_of("FreshActor"),
        Some(ObjPtr::from_raw(NEW_INSTANCE))
    );
    assert_eq!(
        reflection.find_object_by_path("FreshActor"),
        Some(ObjPtr::from_raw(NEW_CLASS))
    );
    assert_eq!(
        reflection.find_object_by_path("FreshInstance"),
        Some(ObjPtr::from_raw(NEW_INSTANCE))
    );
    assert!(reflection
        .find_all_of_including_subclasses("BenchActor")
        .contains(&ObjPtr::from_raw(NEW_INSTANCE)));
    // Same address/serial, but a different name and class: reject the old
    // cached path immediately, then discover the new path after reconciliation.
    live.0
        .borrow_mut()
        .put_object(NEW_INSTANCE, ROOT_WIDGET, TARGET_CLASS);
    assert_eq!(reflection.find_object_by_path("FreshInstance"), None);
    for _ in 0..100 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(NEW_INSTANCE))
    );
    assert!(reflection.find_all_of("FreshActor").is_empty());
}

#[test]
fn appended_objects_are_found_without_a_tick_pump() {
    let (mut memory, mut names) = benchmark_scene_sized(180);
    memory.put_u32(GU + 0x08, 102);
    names.0.insert(60, "AppendedClass".to_string());
    names.0.insert(61, "AppendedInstance".to_string());
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(reflection.find_class_by_name("AppendedClass"), None);
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(CLASS_BASE + 0x600, 60, CLASS_OBJECT);
        mem.put_object(CLASS_BASE + 0x700, 61, CLASS_BASE + 0x600);
        mem.put_u64(ITEM_BASE + 150 * 0x18 + 0x08, (CLASS_BASE + 0x600) as u64);
        mem.put_u64(ITEM_BASE + 151 * 0x18 + 0x08, (CLASS_BASE + 0x700) as u64);
        mem.put_u32(GU + 0x08, 152);
    }
    assert_eq!(
        reflection.find_class_by_name("AppendedClass"),
        Some(ObjPtr::from_raw(CLASS_BASE + 0x600))
    );
    assert_eq!(
        reflection.find_first_of("AppendedClass"),
        Some(ObjPtr::from_raw(CLASS_BASE + 0x700))
    );
    assert_eq!(
        reflection.find_object_by_path("AppendedInstance"),
        Some(ObjPtr::from_raw(CLASS_BASE + 0x700))
    );
}

#[test]
fn outer_rename_invalidates_cached_path_and_reconciles_descendant() {
    let (mut memory, names) = benchmark_scene_sized(100);
    let parent = object_addr(40);
    let child = object_addr(41);
    memory.put_object(parent, ROOT_WIDGET, TARGET_CLASS);
    memory.put_object(child, OBJECT_PROPERTY, TARGET_CLASS);
    memory.put_u64(child + 0x20, parent as u64);
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(
        reflection.find_object_by_path("RootWidget.ObjectProperty"),
        Some(ObjPtr::from_raw(child))
    );
    live.0.borrow_mut().put_u32(parent + 0x18, BENCH_ACTOR);
    assert_eq!(
        reflection.find_object_by_path("RootWidget.ObjectProperty"),
        None
    );
    for _ in 0..20 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(
        reflection.find_object_by_path("BenchActor.ObjectProperty"),
        Some(ObjPtr::from_raw(child))
    );
}

#[test]
fn repeated_slot_churn_does_not_duplicate_instances() {
    let (mut memory, names) = benchmark_scene_sized(100);
    let target = object_addr(42);
    memory.put_object(target, ROOT_WIDGET, TARGET_CLASS);
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    for turn in 0..40 {
        let name = if turn % 2 == 0 {
            OBJECT_PROPERTY
        } else {
            ROOT_WIDGET
        };
        live.0.borrow_mut().put_u32(target + 0x18, name);
        for _ in 0..10 {
            reflection.advance_indexes(Duration::from_millis(5));
        }
        let objects = reflection.find_all_of("BenchActor");
        assert_eq!(objects.len(), 100);
        assert_eq!(
            objects
                .iter()
                .filter(|o| **o == ObjPtr::from_raw(target))
                .count(),
            1
        );
    }
}

struct Measured<'a> {
    inner: &'a Flat,
    reads: std::cell::Cell<usize>,
}
impl Memory for Measured<'_> {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        self.reads.set(self.reads.get() + 1);
        self.inner.read_into(addr, buf)
    }
}

#[test]
fn warm_queries_and_reconciliation_do_not_scan_the_world() {
    let (memory, names) = benchmark_scene();
    let measured = Measured {
        inner: &memory,
        reads: std::cell::Cell::new(0),
    };
    let mut reflection = Reflection::new(ObjectArray::new(&measured, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    reflection.find_class_by_name("Missing");
    measured.reads.set(0);
    for _ in 0..100 {
        assert!(reflection.find_class_by_name("Missing").is_none());
    }
    assert!(
        measured.reads.get() < 5_000,
        "warm misses scanned too many slots"
    );
    measured.reads.set(0);
    let started = Instant::now();
    reflection.advance_indexes(Duration::from_millis(20));
    let elapsed = started.elapsed();
    eprintln!(
        "200k-slot steady-state tick: {elapsed:?}; memory reads: {}",
        measured.reads.get()
    );
    assert!(
        measured.reads.get() < 50_000,
        "one reconciliation tick scanned too many slots"
    );
}

#[test]
fn changed_class_identity_invalidates_reflected_metadata() {
    let (memory, mut names) = benchmark_scene_sized(100);
    names.0.insert(60, "RenamedActor".to_string());
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(
        reflection
            .find_property(ObjPtr::from_raw(TARGET_CLASS), "RootWidget")
            .unwrap()
            .offset,
        0x30
    );
    {
        let mut mem = live.0.borrow_mut();
        mem.put_u32(TARGET_CLASS + 0x18, 60);
        mem.put_u32(PROPERTY + 0x44, 0x38);
    }
    for _ in 0..20 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert!(reflection.find_class_by_name("BenchActor").is_none());
    assert_eq!(
        reflection.find_class_by_name("RenamedActor"),
        Some(ObjPtr::from_raw(TARGET_CLASS))
    );
    assert_eq!(
        reflection
            .find_property(ObjPtr::from_raw(TARGET_CLASS), "RootWidget")
            .unwrap()
            .offset,
        0x38
    );
}

struct CountingNames {
    inner: Names,
    misses: std::cell::Cell<usize>,
}
impl NameSource for CountingNames {
    fn base_name(&self, index: u32) -> Option<String> {
        let result = self.inner.base_name(index);
        if result.is_none() {
            self.misses.set(self.misses.get() + 1);
        }
        result
    }
}

#[test]
fn unresolved_paths_do_not_retry_engine_names_every_tick() {
    let (mut memory, names) = benchmark_scene_sized(100);
    memory.put_u32(object_addr(42) + 0x18, 900_000);
    let counted = CountingNames {
        inner: names,
        misses: std::cell::Cell::new(0),
    };
    let mut reflection = Reflection::new(ObjectArray::new(&memory, GU, LAYOUT), counted)
        .with_layouts(Layouts::default());
    let initial = reflection.names().source().misses.get();
    assert!(initial > 0);
    for _ in 0..50 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(reflection.names().source().misses.get(), initial);
}

#[test]
fn duplicate_paths_fall_back_to_another_live_slot() {
    let (mut memory, names) = benchmark_scene_sized(100);
    let first = object_addr(40);
    let second = object_addr(41);
    memory.put_object(first, ROOT_WIDGET, TARGET_CLASS);
    memory.put_object(second, ROOT_WIDGET, TARGET_CLASS);
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(first))
    );
    live.0.borrow_mut().put_u32(first + 0x18, OBJECT_PROPERTY);
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(second))
    );
    for _ in 0..20 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(second))
    );
}

#[test]
fn lazy_serial_is_captured_then_later_reuse_is_detected() {
    let (mut memory, names) = benchmark_scene_sized(100);
    let target = object_addr(42);
    memory.put_object(target, ROOT_WIDGET, TARGET_CLASS);
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(target))
    );
    live.0
        .borrow_mut()
        .put_u32(ITEM_BASE + 42 * 0x18 + 0x10, 101);
    for _ in 0..20 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(target))
    );
    live.0
        .borrow_mut()
        .put_u32(ITEM_BASE + 42 * 0x18 + 0x10, 102);
    assert_eq!(reflection.find_object_by_path("RootWidget"), None);
    for _ in 0..20 {
        reflection.advance_indexes(Duration::from_millis(5));
    }
    assert_eq!(
        reflection.find_object_by_path("RootWidget"),
        Some(ObjPtr::from_raw(target))
    );
}

struct MeasuredLive<'a> {
    inner: &'a Live,
    reads: std::cell::Cell<usize>,
}
impl Memory for MeasuredLive<'_> {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        self.reads.set(self.reads.get() + 1);
        self.inner.read_into(addr, buf)
    }
}

#[test]
fn appended_delta_is_indexed_without_rescanning_existing_slots() {
    let (mut memory, mut names) = benchmark_scene_sized(20_100);
    memory.put_u32(GU + 0x08, 20_002);
    names.0.insert(60, "FreshAppendedActor".to_string());
    let live = Live(std::cell::RefCell::new(memory));
    let measured = MeasuredLive {
        inner: &live,
        reads: std::cell::Cell::new(0),
    };
    let mut reflection = Reflection::new(ObjectArray::new(&measured, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert!(reflection
        .find_class_by_name("FreshAppendedActor")
        .is_none());
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(CLASS_BASE + 0x600, 60, CLASS_OBJECT);
        mem.put_u64(
            ITEM_BASE + 20_051 * 0x18 + 0x08,
            (CLASS_BASE + 0x600) as u64,
        );
        mem.put_u32(GU + 0x08, 20_052);
    }
    measured.reads.set(0);
    assert_eq!(
        reflection.find_class_by_name("FreshAppendedActor"),
        Some(ObjPtr::from_raw(CLASS_BASE + 0x600))
    );
    assert!(
        measured.reads.get() < 10_000,
        "query rescanned old slots: {} reads",
        measured.reads.get()
    );
}

#[test]
fn high_reused_slot_becomes_visible_within_a_bounded_tick_window() {
    let (memory, mut names) = benchmark_scene_sized(100_000);
    names.0.insert(60, "FreshActor".to_string());
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    assert_eq!(reflection.find_class_by_name("FreshActor"), None);
    assert_eq!(reflection.find_object_by_path("RootWidget"), None);
    let class = CLASS_BASE + 0x600;
    let replacement = CLASS_BASE + 0x700;
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(class, 60, CLASS_OBJECT);
        mem.put_u64(class + 0x40, TARGET_CLASS as u64);
        mem.put_object(replacement, ROOT_WIDGET, class);
        mem.put_u64(ITEM_BASE + 94_999 * 0x18 + 0x08, class as u64);
        mem.put_u64(ITEM_BASE + 95_000 * 0x18 + 0x08, replacement as u64);
    }
    let mut found = false;
    for _ in 0..100 {
        reflection.advance_indexes(Duration::from_micros(1_500));
        if reflection.find_class_by_name("FreshActor") == Some(ObjPtr::from_raw(class))
            && reflection.find_object_by_path("RootWidget") == Some(ObjPtr::from_raw(replacement))
        {
            found = true;
            break;
        }
    }
    assert!(
        found,
        "a high reused slot was not reconciled within 100 ticks"
    );
    assert_eq!(
        reflection.find_first_of("FreshActor"),
        Some(ObjPtr::from_raw(replacement))
    );
    assert!(reflection
        .find_all_of_including_subclasses("BenchActor")
        .contains(&ObjPtr::from_raw(replacement)));
}

#[test]
fn fast_scan_discovers_reuse_in_previously_empty_tail() {
    let (mut memory, names) = benchmark_scene_sized(100_000);
    for index in 90_000..100_002u32 {
        memory.put_u64(ITEM_BASE + index as usize * 0x18 + 0x08, 0);
    }
    let live = Live(std::cell::RefCell::new(memory));
    let mut reflection = Reflection::new(ObjectArray::new(&live, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    let replacement = CLASS_BASE + 0x700;
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(replacement, ROOT_WIDGET, TARGET_CLASS);
        mem.put_u64(ITEM_BASE + 99_000 * 0x18 + 0x08, replacement as u64);
    }
    for _ in 0..100 {
        reflection.advance_indexes(Duration::from_micros(1_500));
        if reflection.find_object_by_path("RootWidget") == Some(ObjPtr::from_raw(replacement)) {
            return;
        }
    }
    panic!("fast scan failed to reach reused empty tail");
}

struct SlowBatch<'a>(&'a Live);
impl Memory for SlowBatch<'_> {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        if buf.len() > 128 {
            std::thread::sleep(Duration::from_millis(1));
        }
        self.0.read_into(addr, buf)
    }
}

#[test]
fn slow_guarded_copy_still_advances_fast_cursor() {
    let (memory, names) = benchmark_scene_sized(300);
    let live = Live(std::cell::RefCell::new(memory));
    let slow = SlowBatch(&live);
    let mut reflection = Reflection::new(ObjectArray::new(&slow, GU, LAYOUT), names)
        .with_layouts(Layouts::default());
    let replacement = CLASS_BASE + 0x700;
    {
        let mut mem = live.0.borrow_mut();
        mem.put_object(replacement, ROOT_WIDGET, TARGET_CLASS);
        mem.put_u64(ITEM_BASE + 250 * 0x18 + 0x08, replacement as u64);
    }
    for _ in 0..5 {
        reflection.advance_indexes(Duration::from_micros(1_500));
        if reflection.find_object_by_path("RootWidget") == Some(ObjPtr::from_raw(replacement)) {
            return;
        }
    }
    panic!("slow guarded copy pinned fast cursor");
}
