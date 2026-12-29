//! Host tests for the read-only reflection layer.
//!
//! The synthetic memory mirrors the in-game UE 5.8 layout found at M1:
//! `FUObjectItem` stride `0x18`, `Object*` at `+0x08`, and the `UObject`
//! defaults (flags `0x08`, index `0x0c`, class `0x10`, name `0x18`,
//! outer `0x20`).

use std::cell::RefCell;
use std::collections::HashMap;

use pndm_scan::layout::{GUObjectArrayLayout, Memory};
use pndm_ue::{NameCache, NameSource, ObjPtr, ObjectArray, Reflection};

const GU: usize = 0x1_0000;
const OBJECTS: usize = 0x2_0000;
const CHUNK: usize = 0x3_0000;
const OBJECT_BASE: usize = 0x4_0000;
const OBJECT_STRIDE: usize = 0x100;
const NULL_OUTER: u32 = u32::MAX;
const CHUNK_SIZE: u32 = 64 * 1024;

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

struct TestMemory {
    regions: Vec<(usize, Vec<u8>)>,
}

impl TestMemory {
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
            let end = *base + data.len();
            if addr >= *base && addr + bytes.len() <= end {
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

    fn put_object(&mut self, index: u32, name: (u32, u32), class: u32, outer: u32) {
        let object = object_addr(index);
        self.map(object, 0x40);
        self.put_u64(object, 0x6fff_f0b2_a8f8); // vtable
        self.put_u32(object + 0x08, 0x4000_8000); // flags
        self.put_u32(object + 0x0c, index); // InternalIndex
        self.put_u64(object + 0x10, object_addr(class) as u64); // ClassPrivate
        self.put_u32(object + 0x18, name.0); // FName::ComparisonIndex
        self.put_u32(object + 0x1c, name.1); // FName::Number
        let outer_ptr = if outer == NULL_OUTER {
            0
        } else {
            object_addr(outer)
        };
        self.put_u64(object + 0x20, outer_ptr as u64); // OuterPrivate
    }
}

impl Memory for TestMemory {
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

fn object_addr(index: u32) -> usize {
    OBJECT_BASE + index as usize * OBJECT_STRIDE
}

/// 7 objects: a package, `Object`, two paths and a `WB_Title_C` class.
fn fixture() -> TestMemory {
    let mut mem = TestMemory::new();
    mem.map(GU, 0x20);
    mem.map(OBJECTS, 8);
    mem.map(CHUNK, 0x18 * 8);

    mem.put_u64(GU, OBJECTS as u64);
    mem.put_u32(GU + 0x08, 7); // NumElements
    mem.put_u32(GU + 0x0c, 8); // MaxElements
    mem.put_u32(GU + 0x10, 1); // NumChunks
    mem.put_u32(GU + 0x14, 2); // MaxChunks
    mem.put_u64(OBJECTS, CHUNK as u64);

    // Real UE 5.8 item: index/flags at +0, Object* at +8.  The trailing
    // sentinel catches a reader that uses +0 instead of the calibrated offset.
    for index in 0..7u32 {
        let item = CHUNK + index as usize * 0x18;
        mem.put_u32(item, index);
        mem.put_u32(item + 0x04, 0x4000_8000);
        mem.put_u64(item + 0x08, object_addr(index) as u64);
        mem.put_u32(item + 0x10, 0x1234_5678);
    }

    // 0 None, 1 Object, 2 package, 3 MyObj, 4 Other (class 5), 5 WB_Title_C,
    // 6 WB_Title.
    mem.put_object(0, (0, 0), 1, NULL_OUTER);
    mem.put_object(1, (1, 0), 1, 2);
    mem.put_object(2, (2, 0), 1, NULL_OUTER);
    mem.put_object(3, (3, 0), 1, 2);
    mem.put_object(4, (4, 0), 5, 2);
    mem.put_object(5, (5, 0), 1, 2);
    mem.put_object(6, (6, 0), 1, 2);
    mem
}

fn names() -> HashMap<u32, String> {
    HashMap::from([
        (0, "None".to_string()),
        (1, "Object".to_string()),
        (2, "/Script/CoreUObject".to_string()),
        (3, "MyObj".to_string()),
        (4, "Other".to_string()),
        (5, "WB_Title_C".to_string()),
        (6, "WB_Title".to_string()),
    ])
}

struct MockNames {
    names: HashMap<u32, String>,
    calls: RefCell<HashMap<u32, usize>>,
}

impl MockNames {
    fn new(names: HashMap<u32, String>) -> Self {
        Self {
            names,
            calls: RefCell::new(HashMap::new()),
        }
    }

    fn calls(&self, comparison_index: u32) -> usize {
        self.calls
            .borrow()
            .get(&comparison_index)
            .copied()
            .unwrap_or(0)
    }
}

impl NameSource for MockNames {
    fn base_name(&self, comparison_index: u32) -> Option<String> {
        *self.calls.borrow_mut().entry(comparison_index).or_insert(0) += 1;
        self.names.get(&comparison_index).cloned()
    }
}

#[test]
fn iterates_chunked_array_with_object_offset() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);

    assert_eq!(array.count(), 7);
    for index in 0..7u32 {
        assert_eq!(
            array.get(index),
            Some(ObjPtr::from_raw(object_addr(index))),
            "index {index}"
        );
    }
    assert_eq!(array.get(7), None);
    assert_eq!(array.get(u32::MAX), None);

    let iterated: Vec<u32> = array.iter().map(|(index, _)| index).collect();
    assert_eq!(iterated, (0..7).collect::<Vec<_>>());

    // The array really uses the +0x08 Object pointer (item +0 holds an index).
    assert_eq!(
        array.class_ptr(ObjPtr::from_raw(object_addr(3))),
        Some(ObjPtr::from_raw(object_addr(1)))
    );
    assert_eq!(
        array.name_key(ObjPtr::from_raw(object_addr(3))),
        Some((3, 0))
    );
}

#[test]
fn builds_paths_and_full_names() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut reflection = Reflection::new(array, MockNames::new(names()));

    let object = ObjPtr::from_raw(object_addr(3));
    assert_eq!(
        reflection.path_name(object).as_deref(),
        Some("/Script/CoreUObject.MyObj")
    );
    assert_eq!(reflection.name(object).as_deref(), Some("MyObj"));
    assert_eq!(reflection.class_name(object).as_deref(), Some("Object"));
    assert_eq!(
        reflection.full_name(object).as_deref(),
        Some("Object /Script/CoreUObject.MyObj")
    );

    // Package object itself and the CoreUObject.Object example.
    assert_eq!(
        reflection
            .path_name(ObjPtr::from_raw(object_addr(2)))
            .as_deref(),
        Some("/Script/CoreUObject")
    );
    assert_eq!(
        reflection
            .path_name(ObjPtr::from_raw(object_addr(1)))
            .as_deref(),
        Some("/Script/CoreUObject.Object")
    );
    assert_eq!(
        reflection
            .full_name(ObjPtr::from_raw(object_addr(4)))
            .as_deref(),
        Some("WB_Title_C /Script/CoreUObject.Other")
    );
}

/// Object 1 is a UClass named `WB_Title_C`, object 2 is an instance of it.
fn class_fixture() -> TestMemory {
    let mut mem = TestMemory::new();
    mem.map(GU, 0x20);
    mem.map(OBJECTS, 8);
    mem.map(CHUNK, 0x18 * 8);

    mem.put_u64(GU, OBJECTS as u64);
    mem.put_u32(GU + 0x08, 4);
    mem.put_u32(GU + 0x0c, 4);
    mem.put_u32(GU + 0x10, 1);
    mem.put_u32(GU + 0x14, 2);
    mem.put_u64(OBJECTS, CHUNK as u64);
    for index in 0..4u32 {
        let item = CHUNK + index as usize * 0x18;
        mem.put_u32(item, index);
        mem.put_u32(item + 0x04, 0x4000_8000);
        mem.put_u64(item + 0x08, object_addr(index) as u64);
    }

    mem.put_object(0, (0, 0), 0, NULL_OUTER); // the "Class" UClass
    mem.put_object(1, (1, 0), 0, NULL_OUTER); // UClass named WB_Title_C
    mem.put_object(2, (2, 0), 1, NULL_OUTER); // WB_Title_C instance
    mem.put_object(3, (3, 0), 0, NULL_OUTER);
    mem
}

struct SharedMemory(RefCell<TestMemory>);

impl SharedMemory {
    fn new(memory: TestMemory) -> Self {
        Self(RefCell::new(memory))
    }

    fn put_u32(&self, addr: usize, value: u32) {
        self.0.borrow_mut().put_u32(addr, value);
    }

    fn put_u64(&self, addr: usize, value: u64) {
        self.0.borrow_mut().put_u64(addr, value);
    }

    fn put_object(&self, index: u32, name: (u32, u32), class: u32) {
        self.0
            .borrow_mut()
            .put_object(index, name, class, NULL_OUTER);
    }
}

impl Memory for SharedMemory {
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
        self.0.borrow().read_into(addr, buf)
    }
}

#[test]
fn class_index_grows_incrementally_and_rebuilds_after_a_shrink() {
    let mem = SharedMemory::new(class_fixture());
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut names = HashMap::from([
        (0, "Class".to_string()),
        (1, "WB_Title_C".to_string()),
        (2, "Title".to_string()),
        (3, "Other".to_string()),
        (4, "NewClass".to_string()),
    ]);
    names.insert(5, "NotAClass".to_string());
    let mut reflection = Reflection::new(array, MockNames::new(names));

    assert_eq!(
        reflection.find_class_by_name("WB_Title_C"),
        Some(ObjPtr::from_raw(object_addr(1)))
    );
    assert_eq!(reflection.find_class_by_name("Missing"), None);

    // Append an index without rescanning: only the new entry is classified.
    let item = CHUNK + 4 * 0x18;
    mem.put_u32(item, 4);
    mem.put_u32(item + 0x04, 0x4000_8000);
    mem.put_u64(item + 0x08, object_addr(4) as u64);
    mem.put_u32(item + 0x10, 0x1234_5678);
    mem.put_object(4, (4, 0), 0);
    mem.put_u32(GU + 0x08, 5);

    assert_eq!(
        reflection.find_class_by_name("NewClass"),
        Some(ObjPtr::from_raw(object_addr(4)))
    );

    // A shrunk array invalidates slots that are no longer live.
    mem.put_u32(GU + 0x08, 1);
    assert_eq!(reflection.find_class_by_name("NewClass"), None);
    assert_eq!(reflection.find_class_by_name("WB_Title_C"), None);
    assert_eq!(
        reflection.find_class_by_name("Class"),
        Some(ObjPtr::from_raw(object_addr(0)))
    );
}

#[test]
fn finds_class_objects_by_own_name() {
    let mem = class_fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let names = HashMap::from([
        (0, "Class".to_string()),
        (1, "WB_Title_C".to_string()),
        (2, "Title".to_string()),
        (3, "Other".to_string()),
    ]);
    let mut reflection = Reflection::new(array, MockNames::new(names));

    assert_eq!(
        reflection.find_class_by_name("WB_Title_C"),
        Some(ObjPtr::from_raw(object_addr(1)))
    );
    assert_eq!(
        reflection.find_class_by_name("Class"),
        Some(ObjPtr::from_raw(object_addr(0)))
    );
    // The instance shares the class's name prefix but its class name does not
    // end in "Class", so it must not be returned.
    assert_eq!(reflection.find_class_by_name("Title"), None);
    assert_eq!(
        reflection.find_class_by_name("Other"),
        Some(ObjPtr::from_raw(object_addr(3)))
    );
}

#[test]
fn caches_names_by_comparison_index_and_number() {
    let mut cache = NameCache::new(MockNames::new(HashMap::from([(7, "Foo".to_string())])));

    assert_eq!(cache.name(7, 3).as_deref(), Some("Foo_2"));
    assert_eq!(cache.name(7, 1).as_deref(), Some("Foo_0"));
    assert_eq!(cache.name(7, 0).as_deref(), Some("Foo"));
    // Same numbers again: hits, no extra engine calls.
    assert_eq!(cache.name(7, 3).as_deref(), Some("Foo_2"));
    assert_eq!(cache.name(7, 0).as_deref(), Some("Foo"));

    assert_eq!(cache.source().calls(7), 1);
    assert_eq!(cache.len(), 3);

    // Unknown comparison index resolves to None.
    assert_eq!(cache.name(99, 0), None);
}

#[test]
fn searches_by_path_and_class_name() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut reflection = Reflection::new(array, MockNames::new(names()));

    let found = reflection.find_object_by_path("/Script/CoreUObject.MyObj");
    assert_eq!(found, Some(ObjPtr::from_raw(object_addr(3))));
    // Second lookup comes from the hit cache.
    assert_eq!(
        reflection.find_object_by_path("/Script/CoreUObject.MyObj"),
        found
    );
    assert_eq!(
        reflection.find_object_by_path("/Script/CoreUObject.Missing"),
        None
    );

    let object = reflection.find_first_of("Object");
    assert_eq!(object, Some(ObjPtr::from_raw(object_addr(0))));
    assert_eq!(
        reflection.find_all_of("Object").len(),
        6,
        "every object except 4 has class Object"
    );
    assert_eq!(
        reflection.find_all_of("WB_Title_C"),
        vec![ObjPtr::from_raw(object_addr(4))]
    );
    assert_eq!(
        reflection.find_first_of("WB_Title_C"),
        Some(ObjPtr::from_raw(object_addr(4)))
    );
    assert!(reflection.find_all_of("DoesNotExist").is_empty());
}

#[test]
fn direct_path_lookup_stops_early_and_matches_indexed_lookup() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut reflection = Reflection::new(array, MockNames::new(names()));

    let found = reflection.find_objects_by_paths_direct(&[
        "/Script/CoreUObject.Object",
        "/Script/CoreUObject.MyObj",
    ]);
    assert_eq!(
        found,
        vec![
            Some(ObjPtr::from_raw(object_addr(1))),
            Some(ObjPtr::from_raw(object_addr(3))),
        ]
    );
    // Slot 4 ("Other") sits after slot 3 and should not have been decoded.
    assert_eq!(
        reflection.names().source().calls(4),
        0,
        "direct lookup must stop as soon as every requested path is found"
    );

    assert_eq!(
        reflection.find_object_by_path_direct("/Script/CoreUObject.Other"),
        Some(ObjPtr::from_raw(object_addr(4)))
    );
    assert_eq!(
        reflection.find_object_by_path_direct("/Script/CoreUObject.Missing"),
        None
    );
}

struct RawMockNames {
    names: HashMap<u32, String>,
    by_name: HashMap<String, (u32, u32)>,
    calls: RefCell<HashMap<u32, usize>>,
}

impl RawMockNames {
    fn new(names: HashMap<u32, String>) -> Self {
        let by_name = names
            .iter()
            .map(|(index, name)| (name.clone(), (*index, 0)))
            .collect();
        Self {
            names,
            by_name,
            calls: RefCell::new(HashMap::new()),
        }
    }

    fn calls(&self, comparison_index: u32) -> usize {
        self.calls
            .borrow()
            .get(&comparison_index)
            .copied()
            .unwrap_or(0)
    }
}

impl NameSource for RawMockNames {
    fn base_name(&self, comparison_index: u32) -> Option<String> {
        *self.calls.borrow_mut().entry(comparison_index).or_insert(0) += 1;
        self.names.get(&comparison_index).cloned()
    }

    fn find_name(&self, name: &str) -> Option<(u32, u32)> {
        if name.is_empty() || name.eq_ignore_ascii_case("None") {
            return Some((0, 0));
        }
        self.by_name.get(name).copied()
    }
}

#[test]
fn direct_path_lookup_uses_raw_name_keys_without_rendering_unmatched_objects() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut reflection = Reflection::new(array, RawMockNames::new(names()));

    let found = reflection.find_objects_by_paths_direct(&[
        "/Script/CoreUObject.Object",
        "/Script/CoreUObject.MyObj",
    ]);
    assert_eq!(
        found,
        vec![
            Some(ObjPtr::from_raw(object_addr(1))),
            Some(ObjPtr::from_raw(object_addr(3))),
        ]
    );
    assert_eq!(
        reflection.names().source().calls(4),
        0,
        "unmatched objects must be compared by raw FName key, not rendered"
    );
    // A raw-key candidate with the wrong path fails without rendering unrelated objects.
    assert_eq!(
        reflection.find_object_by_path_direct("/Script/Other.MyObj"),
        None
    );
    assert_eq!(
        reflection.names().source().calls(4),
        0,
        "a wrong-path candidate must not render unrelated objects"
    );
    assert_eq!(
        reflection.names().source().calls(6),
        0,
        "a wrong-path candidate must not render unrelated objects"
    );
    // An unknown leaf name falls back to rendering; the result is still a miss.
    assert_eq!(
        reflection.find_object_by_path_direct("/Script/CoreUObject.Missing"),
        None
    );
}

#[test]
fn path_memo_reuses_a_shared_outer_path_for_siblings() {
    let mem = fixture();
    let array = ObjectArray::new(&mem, GU, LAYOUT);
    let mut reflection = Reflection::new(array, MockNames::new(names()));

    let first = reflection.path_name(ObjPtr::from_raw(object_addr(3))).unwrap();
    let second = reflection.path_name(ObjPtr::from_raw(object_addr(4))).unwrap();
    assert_eq!(first, "/Script/CoreUObject.MyObj");
    assert_eq!(second, "/Script/CoreUObject.Other");
    assert_eq!(
        reflection.names().source().calls(2),
        1,
        "the shared outer package path must be resolved once for both siblings"
    );
}
