//! High-level read-only view: object fields, paths and linear searches.
//!
//! [`Reflection`] combines an [`ObjectArray`] with a [`NameCache`].  Paths use
//! the simple UE convention requested for M2: walk `OuterPrivate` to the root,
//! then join every name with `.` (the outermost package name already carries
//! its `/Script/...` or `/Game/...` prefix), e.g.
//! `/Script/CoreUObject.Object`.
//!
//! Class, instance and path lookups use incremental indexes. Appended slots
//! are folded on demand, and a bounded rotating tick sweep reconciles reused
//! slots. Misses are cached only until the index changes.

use std::cell::Cell;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use pndm_scan::layout::{read_array, read_ptr, read_u16, read_u32, read_u64, Memory};

use crate::layout::Layouts;
use crate::maps::{ScriptMapLayout, ScriptSetLayout};
use crate::names::{NameCache, NameSource};
use crate::objects::{
    flags_mark_template, is_class_meta_class_name, ObjPtr, ObjectArray, SlotSnapshot,
};
use crate::properties::{
    BoolMask, Property, PropertyKind, Value, MAX_ARRAY_ELEMENTS, MAX_VALUE_DEPTH,
};

/// Safety bound for a corrupted/cyclic `OuterPrivate` chain.
const MAX_OUTER_DEPTH: usize = 1024;

/// Safety bound for a corrupted/cyclic `ChildProperties` chain.
const MAX_PROPERTIES: usize = 4096;

/// Safety bound for a corrupted/cyclic `UField` function chain.
const MAX_FUNCTIONS: usize = 4096;

/// Read-only metadata of one live `UFunction`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FunctionInfo {
    /// Address of the `UFunction` object.
    pub address: usize,
    pub name: String,
    /// `FunctionFlags`.
    pub flags: u32,
    /// `NumParms` (parameters including the return value).
    pub num_parms: u8,
    /// `ParmsSize` (packed parameter block size).
    pub parms_size: u16,
    /// `ReturnValueOffset`, or `0xffff` when the function returns nothing.
    pub return_value_offset: u16,
    /// `Func` (native thunk for `FUNC_Native` functions).
    pub func: usize,
    /// `UStruct::PropertiesSize` of the function object.
    pub properties_size: u32,
}

/// Offset where the class-specific payload of a container property starts: the end of the
/// shared `FProperty` base.  `FStructProperty::Struct` is the first member of its class, so it
/// sits exactly there.  `FArrayProperty::Inner` is NOT a reliable anchor: in UE 5.8 it follows
/// `ArrayFlags` and sits 8 bytes later (live: struct=0x70, array inner=0x78), which made the
/// `FMapProperty` scan start one pointer too late and miss `KeyProp`.
fn container_payload_anchor(layouts: &Layouts) -> usize {
    let fproperty = layouts.fproperty;
    if fproperty.struct_property_struct != 0 {
        fproperty.struct_property_struct as usize
    } else if fproperty.array_inner != 0 {
        fproperty.array_inner as usize
    } else {
        0x68
    }
}

/// Read `FScriptMapLayout` immediately after the two property pointers.
fn read_map_layout(
    memory: &dyn Memory,
    property: usize,
    pointer_offset: usize,
) -> Option<ScriptMapLayout> {
    let base = property.checked_add(pointer_offset)?.checked_add(16)?;
    let value_offset = read_u32(memory, base)? as i32;
    let hash_next_id_offset = read_u32(memory, base.checked_add(4)?)? as i32;
    let hash_index_offset = read_u32(memory, base.checked_add(8)?)? as i32;
    let size = read_u32(memory, base.checked_add(12)?)? as i32;
    Some(ScriptMapLayout {
        value_offset,
        set_layout: ScriptSetLayout {
            hash_next_id_offset,
            hash_index_offset,
            size,
        },
    })
}

/// Read `FScriptSetLayout` immediately after the element property pointer.
fn read_set_layout(
    memory: &dyn Memory,
    property: usize,
    pointer_offset: usize,
) -> Option<ScriptSetLayout> {
    let base = property.checked_add(pointer_offset)?.checked_add(8)?;
    let hash_next_id_offset = read_u32(memory, base)? as i32;
    let hash_index_offset = read_u32(memory, base.checked_add(4)?)? as i32;
    let size = read_u32(memory, base.checked_add(8)?)? as i32;
    Some(ScriptSetLayout {
        hash_next_id_offset,
        hash_index_offset,
        size,
    })
}

/// One entry of a `UEnum`: short name plus its integer value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnumEntry {
    /// Storage/authoring name (`"WallMirror"`), without any `Enum::` prefix.
    pub name: String,
    pub value: i64,
}

/// One row of a live `UDataTable`, detached for a Lua snapshot.
#[derive(Debug, Clone, PartialEq)]
pub struct DataTableRow {
    /// Row key (`FName` rendered as text).
    pub key: String,
    /// Row-struct fields in declaration order.
    pub values: Vec<(String, Value)>,
}

/// Marker class names that identify a `UEnum` object in the live object array.
const ENUM_CLASS_NAMES: [&str; 3] = ["Enum", "UserDefinedEnum", "EnumBase"];

/// A rendered local `FName`, not a transitive path.
///
/// The address selects the memo entry; the live name key validates its
/// contents.  Outer links are deliberately not cached here: every path read
/// follows the live links, including those of independently cached ancestors.
#[derive(Clone, Debug)]
struct PathMemo {
    name_key: (u32, u32),
    name: String,
}

/// One incremental-index entry.
///
/// The `(index, serial)` pair is what a positive lookup validates before it
/// trusts `object`: a slot can be freed and reused while the object array keeps
/// the same length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct IndexedObject {
    object: ObjPtr,
    index: u32,
    serial: Option<u32>,
    class: ObjPtr,
    name_key: Option<(u32, u32)>,
    class_name_key: Option<(u32, u32)>,
    outer: Option<ObjPtr>,
}

#[derive(Clone, Debug)]
struct OuterIdentity {
    object: ObjPtr,
    name_key: (u32, u32),
    outer: Option<ObjPtr>,
}

#[derive(Clone, Debug)]
struct IndexedSlot {
    entry: IndexedObject,
    path: Option<String>,
    outer_chain: Option<Vec<OuterIdentity>>,
    retry_path_after: Option<Instant>,
    object_class_name: Option<String>,
}

/// Upper bound of each negative cache; cleared wholesale when exceeded.
const MAX_NEGATIVE_ENTRIES: usize = 4096;

/// `FUObjectItem::SerialNumber` is assigned lazily (it is 0 until the first
/// weak pointer to the object is created), so a stored `0` must match whatever
/// the slot holds later. Reconciliation records an assigned serial on its next
/// visit; once recorded, later serial changes must match exactly.
fn serial_matches(stored: Option<u32>, now: Option<u32>) -> bool {
    stored == now || stored == Some(0)
}

/// Read-only reflection context over a live object array.
pub struct Reflection<'m, M: Memory, S: NameSource> {
    array: ObjectArray<'m, M>,
    names: NameCache<S>,
    path_cache: HashMap<String, IndexedObject>,
    /// Full object path -> object, built incrementally in the same pass as the
    /// class/instance indexes.  This turns `StaticFindObject(path)` into a hash
    /// probe instead of an outer-chain walk over every live object.
    path_index: HashMap<String, IndexedObject>,
    /// Only paths shared by multiple slots need a secondary ordered index.
    path_duplicates: HashMap<String, BTreeMap<u32, IndexedObject>>,
    /// Address -> validated rendered local name.  Siblings reuse rendered
    /// ancestor names, but never skip validation of the live outer chain.
    path_memo: HashMap<usize, PathMemo>,
    /// `(class pointer, property name)` -> resolved property.  Class and
    /// property metadata is immutable once loaded, so repeated property reads
    /// (the hot path for Lua `obj.Field`) never walk the whole field chain
    /// again.  Misses are not cached (a class may still be loading), except
    /// that a name known as a function of the class is never a property.
    property_cache: HashMap<usize, HashMap<String, Property>>,
    /// Class pointer -> every property of its chain by name (first, i.e. most
    /// derived, wins), built by the first lookup that misses `property_cache`.
    /// Later lookups for other names on the same class, hits and misses alike,
    /// are one hash probe instead of decoding the whole field chain again.
    /// Only built from a non-empty chain, so a class seen before it finished
    /// loading is walked again next time.
    property_index: HashMap<usize, HashMap<String, Property>>,
    /// Struct/Class pointer -> cached property list across its `SuperStruct` chain.
    struct_properties_cache: HashMap<usize, Arc<[Property]>>,
    /// `(class pointer, function name)` -> resolved function, for the same
    /// reason as [`Reflection::property_cache`].
    function_cache: HashMap<usize, HashMap<String, FunctionInfo>>,
    /// Incremental `name -> UClass` index over the object array.  Only objects
    /// whose *own class pointer's name* looks like a class meta type are added.
    class_index: HashMap<String, BTreeMap<u32, IndexedObject>>,
    /// Class pointer -> `true` when that class pointer is itself a class object
    /// (its own object name is `Class` or ends in `Class`).  Memorising both
    /// answers lets appended instances be skipped with a pointer compare.
    class_meta: HashMap<usize, bool>,
    /// Class pointer -> every object whose `ClassPrivate` is that pointer.  This
    /// is the fallback for the rare case where the class object itself is not
    /// in the live array, without a per-lookup name sweep.
    instance_by_class: HashMap<usize, BTreeMap<u32, IndexedObject>>,
    /// First class pointer seen for one class name.  Keys are that class
    /// pointer's own name, so a missing class lookup is a hash probe.
    class_pointer_by_name: HashMap<String, usize>,
    /// Number of array indices already folded into [`Reflection::class_index`].
    class_index_scanned: u32,
    /// Per-slot identities permit bounded reconciliation without retaining
    /// stale duplicates when a slot is reused.
    slots: Vec<Option<IndexedSlot>>,
    reconcile_cursor: usize,
    fast_cursor: usize,
    /// Class pointer -> its `SuperStruct` chain (excluding itself).  Used by
    /// the subclass-aware searches without touching the object array.
    super_cache: HashMap<usize, Vec<usize>>,
    /// Bumped on each changed indexed slot. Negative lookups are valid only
    /// for the generation in which they were recorded.
    index_generation: u64,
    /// Generation the two negative caches below were filled in.
    miss_generation: u64,
    /// Class names that were looked up and are not (yet) in the class index.
    class_misses: std::collections::HashSet<String>,
    /// Full object paths that were looked up and are not (yet) in the path index.
    path_misses: std::collections::HashSet<String>,
    layouts: Option<Layouts>,
    /// Calibrated `FMapProperty` payload offset, cached after the first scan.
    map_payload_offset: Cell<Option<usize>>,
    /// Calibrated `FSetProperty` payload offset, cached after the first scan.
    set_payload_offset: Cell<Option<usize>>,
}

impl<'m, M: Memory, S: NameSource> Reflection<'m, M, S> {
    pub fn new(array: ObjectArray<'m, M>, source: S) -> Self {
        Self {
            array,
            names: NameCache::new(source),
            path_cache: HashMap::new(),
            path_index: HashMap::new(),
            path_duplicates: HashMap::new(),
            path_memo: HashMap::new(),
            property_cache: HashMap::new(),
            property_index: HashMap::new(),
            struct_properties_cache: HashMap::new(),
            function_cache: HashMap::new(),
            class_index: HashMap::new(),
            class_meta: HashMap::new(),
            instance_by_class: HashMap::new(),
            class_pointer_by_name: HashMap::new(),
            class_index_scanned: 0,
            slots: Vec::new(),
            reconcile_cursor: 0,
            fast_cursor: 0,
            super_cache: HashMap::new(),
            index_generation: 0,
            miss_generation: 0,
            class_misses: std::collections::HashSet::new(),
            path_misses: std::collections::HashSet::new(),
            layouts: None,
            map_payload_offset: Cell::new(None),
            set_payload_offset: Cell::new(None),
        }
    }

    /// Attach the self-calibrated member offsets used by the property API.
    ///
    /// The class index does not depend on those offsets, so it is built (or
    /// kept) here: this is still boot-time work, outside any Lua call, and it
    /// makes the first in-game `FindFirstOf`/`FindAllOf` a hash lookup even
    /// when the class does not exist yet.
    pub fn with_layouts(mut self, layouts: Layouts) -> Self {
        self.layouts = Some(layouts);
        self.map_payload_offset.set(None);
        self.set_payload_offset.set(None);
        self.clear_lookup_caches();
        self.refresh_indexes(None);
        self
    }

    pub fn set_layouts(&mut self, layouts: Layouts) {
        self.layouts = Some(layouts);
        self.map_payload_offset.set(None);
        self.set_payload_offset.set(None);
        self.clear_lookup_caches();
        self.refresh_indexes(None);
    }

    /// Drop metadata caches whose entries were resolved with the old layouts.
    ///
    /// The class index is deliberately not cleared: class identity and names do
    /// not depend on the calibrated property/UStruct offsets.
    fn clear_lookup_caches(&mut self) {
        self.property_cache.clear();
        self.property_index.clear();
        self.struct_properties_cache.clear();
        self.function_cache.clear();
        self.super_cache.clear();
    }

    pub fn layouts(&self) -> Option<&Layouts> {
        self.layouts.as_ref()
    }

    pub fn array(&self) -> &ObjectArray<'m, M> {
        &self.array
    }

    pub fn names(&self) -> &NameCache<S> {
        &self.names
    }

    pub fn names_mut(&mut self) -> &mut NameCache<S> {
        &mut self.names
    }

    /// Live `NumElements` of the object array.
    pub fn count(&self) -> u32 {
        self.array.count()
    }

    /// Fetch element `index` (see [`ObjectArray::get`]).
    pub fn get(&self, index: u32) -> Option<ObjPtr> {
        self.array.get(index)
    }

    /// Object's own `FName` rendered as a string.
    pub fn name(&mut self, object: ObjPtr) -> Option<String> {
        let (comparison_index, number) = self.array.name_key(object)?;
        self.names.name(comparison_index, number)
    }

    /// Object's `ClassPrivate`.
    pub fn class(&self, object: ObjPtr) -> Option<ObjPtr> {
        self.array.class_ptr(object)
    }

    /// Object's `OuterPrivate`.
    pub fn outer(&self, object: ObjPtr) -> Option<ObjPtr> {
        self.array.outer_ptr(object)
    }

    /// Name of the object's class, e.g. `"WB_Title_C"`.
    pub fn class_name(&mut self, object: ObjPtr) -> Option<String> {
        let class = self.array.class_ptr(object)?;
        self.name(class)
    }

    /// `/Script/CoreUObject.Object`-style path built from the live outer chain.
    ///
    /// Only rendered local names are memoized.  A matching name key permits
    /// reuse of that component, never of an unchecked ancestor path.
    ///
    /// The traversal is bounded by MAX_OUTER_DEPTH.  As in path_matches and
    /// capture_outer_chain, a self-outer terminates the chain.
    pub fn path_name(&mut self, object: ObjPtr) -> Option<String> {
        use std::collections::hash_map::Entry;

        // Store addresses, not cloned Strings or per-node ancestor snapshots.
        // The root component can be copied directly into the result, so a
        // root-only path needs no temporary vector allocation.
        let mut descendants: Vec<usize> = Vec::new();
        let mut descendant_bytes = 0usize;
        let mut current = object;

        let mut path = loop {
            if descendants.len() >= MAX_OUTER_DEPTH {
                return None;
            }

            let name_key = self.array.name_key(current)?;
            let parent = self.array.outer_ptr(current);
            let raw = current.raw();

            let component = match self.path_memo.entry(raw) {
                Entry::Occupied(mut entry) => {
                    if entry.get().name_key != name_key {
                        let name = self.names.name(name_key.0, name_key.1)?;
                        entry.insert(PathMemo { name_key, name });
                    }
                    entry.into_mut()
                }
                Entry::Vacant(entry) => {
                    let name = self.names.name(name_key.0, name_key.1)?;
                    entry.insert(PathMemo { name_key, name })
                }
            };

            match parent {
                Some(next) if next != current => {
                    // One separator per descendant is sufficient capacity,
                    // including when a rendered component happens to be empty.
                    descendant_bytes = descendant_bytes
                        .checked_add(component.name.len())?
                        .checked_add(1)?;
                    descendants.push(raw);
                    current = next;
                }
                _ => {
                    let capacity = component.name.len().checked_add(descendant_bytes)?;
                    let mut result = String::with_capacity(capacity);
                    result.push_str(&component.name);
                    break result;
                }
            }
        };

        for raw in descendants.into_iter().rev() {
            let component = self.path_memo.get(&raw)?;
            if !path.is_empty() {
                path.push('.');
            }
            path.push_str(&component.name);
        }

        Some(path)
    }

    /// Validate a cached path against the live outer chain without building a
    /// temporary vector or joining a new full path on every warm lookup.
    fn path_matches(&mut self, object: ObjPtr, path: &str) -> bool {
        let mut current = object;
        let mut remaining = path;
        for _ in 0..MAX_OUTER_DEPTH {
            let Some(name) = self.name(current) else {
                return false;
            };
            let Some(prefix) = remaining.strip_suffix(name.as_str()) else {
                return false;
            };
            let parent = self.array.outer_ptr(current);
            if parent.is_none() || parent == Some(current) {
                return prefix.is_empty();
            }
            let Some(prefix) = prefix.strip_suffix('.') else {
                return false;
            };
            remaining = prefix;
            current = parent.expect("parent checked above");
        }
        false
    }

    /// `"<ClassName> <PathName>"`, matching `UObject::GetFullName()` shape.
    pub fn full_name(&mut self, object: ObjPtr) -> Option<String> {
        let class = self.class_name(object)?;
        let path = self.path_name(object)?;
        Some(format!("{class} {path}"))
    }

    pub fn clear_path_cache(&mut self) {
        self.path_cache.clear();
    }

    /// Positive-cache hit validation: the slot must still hold this object and
    /// its serial must still match the value captured at index time.
    fn indexed_is_live(&self, entry: IndexedObject) -> bool {
        self.array.get(entry.index) == Some(entry.object)
            && serial_matches(entry.serial, self.array.serial_number(entry.index))
            && self.array.class_ptr(entry.object) == Some(entry.class)
            && self.array.name_key(entry.object) == entry.name_key
            && self.array.name_key(entry.class) == entry.class_name_key
            && self.array.outer_ptr(entry.object) == entry.outer
    }

    /// Drop the negative caches when the indexes changed since they were filled.
    fn sync_miss_generation(&mut self) {
        if self.miss_generation != self.index_generation {
            self.class_misses.clear();
            self.path_misses.clear();
            self.miss_generation = self.index_generation;
        }
    }

    /// Exact full-path lookup through the incremental path index.
    ///
    /// Positive entries are checked against the live slot, identity fields and
    /// outer-chain path. A miss folds all newly appended slots; this costs O(new slots) on the
    /// first lookup after a burst. The tick sweep discovers reused slots.
    pub fn find_object_by_path(&mut self, path: &str) -> Option<ObjPtr> {
        if let Some(entry) = self.path_cache.get(path).copied() {
            if self.indexed_is_live(entry) && self.path_matches(entry.object, path) {
                return Some(entry.object);
            }
            self.path_cache.remove(path);
        }
        self.refresh_indexes(None);
        self.sync_miss_generation();
        if self.path_misses.contains(path) {
            return None;
        }
        if let Some(entry) = self.path_index.get(path).copied() {
            if self.indexed_is_live(entry) && self.path_matches(entry.object, path) {
                self.path_cache.insert(path.to_owned(), entry);
                return Some(entry.object);
            }
        }
        // Duplicate names are rare. Reborrow per entry to avoid allocating a
        // temporary list on the hot path and verify the whole outer chain.
        let mut next = 0;
        loop {
            let entry = self
                .path_duplicates
                .get(path)
                .and_then(|entries| entries.range(next..).next().map(|(_, entry)| *entry));
            let Some(entry) = entry else {
                break;
            };
            if self.indexed_is_live(entry) && self.path_matches(entry.object, path) {
                self.path_cache.insert(path.to_owned(), entry);
                return Some(entry.object);
            }
            let Some(index) = entry.index.checked_add(1) else {
                break;
            };
            next = index;
        }
        if self.path_misses.len() >= MAX_NEGATIVE_ENTRIES {
            self.path_misses.clear();
        }
        self.path_misses.insert(path.to_owned());
        None
    }

    /// Direct batched scan for a small set of exact full paths without
    /// populating the full path/class/instance indexes.
    ///
    /// Intended for startup anchors (`/Script/CoreUObject.Object`,
    /// `/Script/Engine.Actor`, core CDOs, etc.) that live near the front of
    /// `GUObjectArray` and are queried on short-lived `Reflection` instances
    /// where building the full index would waste seconds. Stops as soon as all
    /// requested paths have been found.
    pub fn find_objects_by_paths_direct(&mut self, paths: &[&str]) -> Vec<Option<ObjPtr>> {
        let mut results = vec![None; paths.len()];
        let mut remaining = paths.len();
        if remaining == 0 {
            return results;
        }
        let leaves: Vec<&str> = paths
            .iter()
            .map(|path| path.rsplit('.').next().unwrap_or(path))
            .collect();
        // Resolve the leaf FNames once so the scan compares raw `(ComparisonIndex, Number)`
        // pairs and never renders every live object's name through the engine.  Sources that
        // cannot intern/lookup names (tests, read-only mocks) keep the rendered comparison.
        let raw_keys: Vec<Option<(u32, u32)>> = leaves
            .iter()
            .map(|leaf| self.names.source().find_name(leaf))
            .collect();
        let any_raw = raw_keys.iter().any(Option::is_some);

        let count = self.array.count();
        let mut batch = [SlotSnapshot::default(); 128];
        let mut index = 0u32;
        while index < count && remaining > 0 {
            let read = self.array.read_slot_snapshots(index, &mut batch);
            if read > 0 {
                for slot in &batch[..read] {
                    let Some(object) = slot.object else {
                        continue;
                    };
                    let key = if any_raw {
                        self.array.name_key(object)
                    } else {
                        None
                    };
                    for (i, leaf) in leaves.iter().enumerate() {
                        if results[i].is_some() {
                            continue;
                        }
                        let matches = if let Some(raw) = raw_keys[i] {
                            key == Some(raw)
                        } else {
                            self.name(object).is_some_and(|name| name == *leaf)
                        };
                        if matches && self.path_matches(object, paths[i]) {
                            results[i] = Some(object);
                            remaining -= 1;
                            if remaining == 0 {
                                return results;
                            }
                        }
                    }
                }
                index = index.saturating_add(read as u32);
            } else {
                if let Some(object) = self.array.get(index) {
                    let key = if any_raw {
                        self.array.name_key(object)
                    } else {
                        None
                    };
                    for (i, leaf) in leaves.iter().enumerate() {
                        if results[i].is_some() {
                            continue;
                        }
                        let matches = if let Some(raw) = raw_keys[i] {
                            key == Some(raw)
                        } else {
                            self.name(object).is_some_and(|name| name == *leaf)
                        };
                        if matches && self.path_matches(object, paths[i]) {
                            results[i] = Some(object);
                            remaining -= 1;
                            if remaining == 0 {
                                return results;
                            }
                        }
                    }
                }
                index = index.saturating_add(1);
            }
        }
        results
    }

    /// Direct batched scan for one exact full path without building indexes.
    pub fn find_object_by_path_direct(&mut self, path: &str) -> Option<ObjPtr> {
        self.find_objects_by_paths_direct(&[path])
            .into_iter()
            .next()
            .flatten()
    }

    /// First object whose class is exactly the class named `class_name`.
    ///
    /// The class name resolves through the incremental class index and the
    /// answer comes from the instance index, so the per-call cost is a hash
    /// probe regardless of how many objects are live.
    pub fn find_first_of(&mut self, class_name: &str) -> Option<ObjPtr> {
        let class = match self.find_class_by_name(class_name) {
            Some(class) => class,
            None => ObjPtr::from_raw(*self.class_pointer_by_name.get(class_name)?),
        };
        self.instance_by_class
            .get(&class.raw())
            .and_then(|objects| {
                objects
                    .values()
                    .copied()
                    .find(|entry| self.indexed_is_live(*entry))
                    .map(|entry| entry.object)
            })
    }

    /// All objects whose class is exactly the class named `class_name`.
    pub fn find_all_of(&mut self, class_name: &str) -> Vec<ObjPtr> {
        let Some(class) = self.find_class_by_name(class_name) else {
            let Some(class) = self.class_pointer_by_name.get(class_name).copied() else {
                return Vec::new();
            };
            return self
                .instance_by_class
                .get(&class)
                .map(|objects| {
                    objects
                        .values()
                        .copied()
                        .filter(|entry| self.indexed_is_live(*entry))
                        .map(|entry| entry.object)
                        .collect()
                })
                .unwrap_or_default();
        };
        self.instance_by_class
            .get(&class.raw())
            .map(|objects| {
                objects
                    .values()
                    .copied()
                    .filter(|entry| self.indexed_is_live(*entry))
                    .map(|entry| entry.object)
                    .collect()
            })
            .unwrap_or_default()
    }

    /// True when `ObjectFlags` mark `object` as a class default / archetype template.
    fn is_flagged_template(&self, object: ObjPtr) -> bool {
        self.array.flags(object).is_some_and(flags_mark_template)
    }

    /// Like [`find_first_of`](Self::find_first_of) but skips class default objects and archetypes,
    /// so scripts get a live instance (`FindFirstOf` of a subsystem must not return its
    /// `Default__` template, whose properties are empty).
    ///
    /// Falls back to subclasses when no object has exactly this class (scripts
    /// ask for `BCS_Drinker_Player` and the live object is a `BP_Drinker_Player_C`).
    pub fn find_first_instance_of(&mut self, class_name: &str) -> Option<ObjPtr> {
        let class = match self.find_class_by_name(class_name) {
            Some(class) => class,
            None => ObjPtr::from_raw(*self.class_pointer_by_name.get(class_name)?),
        };
        if let Some(objects) = self.instance_by_class.get(&class.raw()) {
            if let Some(entry) = objects
                .values()
                .copied()
                .find(|entry| self.indexed_is_live(*entry) && !self.is_flagged_template(entry.object))
            {
                return Some(entry.object);
            }
        }
        self.first_instance_within(class)
    }

    /// Like [`find_all_of`](Self::find_all_of) without class default objects and archetypes.
    pub fn find_all_instances_of(&mut self, class_name: &str) -> Vec<ObjPtr> {
        let class = match self.find_class_by_name(class_name) {
            Some(class) => Some(class),
            None => self
                .class_pointer_by_name
                .get(class_name)
                .copied()
                .map(ObjPtr::from_raw),
        };
        let Some(class) = class else {
            return Vec::new();
        };
        let mut all: Vec<ObjPtr> = self
            .instance_by_class
            .get(&class.raw())
            .map(|objects| {
                objects
                    .values()
                    .copied()
                    .filter(|entry| {
                        self.indexed_is_live(*entry) && !self.is_flagged_template(entry.object)
                    })
                    .map(|entry| entry.object)
                    .collect()
            })
            .unwrap_or_default();
        if all.is_empty() {
            all = self
                .instances_within(class)
                .into_iter()
                .filter(|object| !self.is_flagged_template(*object))
                .collect();
        }
        all
    }

    fn ensure_super_chains_for_instances(&mut self) -> Vec<usize> {
        let uncached: Vec<usize> = self
            .instance_by_class
            .keys()
            .copied()
            .filter(|class| !self.super_cache.contains_key(class))
            .collect();
        for &class in &uncached {
            let _ = self.super_chain(ObjPtr::from_raw(class));
        }
        uncached
    }

    fn first_instance_within(&mut self, base: ObjPtr) -> Option<ObjPtr> {
        let base_raw = base.raw();
        for (&class, entries) in &self.instance_by_class {
            let matches = class == base_raw
                || self
                    .super_cache
                    .get(&class)
                    .is_some_and(|chain| chain.contains(&base_raw));
            if !matches {
                continue;
            }
            if let Some(entry) = entries
                .values()
                .copied()
                .find(|entry| self.indexed_is_live(*entry) && !self.is_flagged_template(entry.object))
            {
                return Some(entry.object);
            }
        }
        let uncached = self.ensure_super_chains_for_instances();
        for class in uncached {
            let matches = class == base_raw
                || self
                    .super_cache
                    .get(&class)
                    .is_some_and(|chain| chain.contains(&base_raw));
            if !matches {
                continue;
            }
            if let Some(entries) = self.instance_by_class.get(&class) {
                if let Some(entry) = entries
                    .values()
                    .copied()
                    .find(|entry| {
                        self.indexed_is_live(*entry) && !self.is_flagged_template(entry.object)
                    })
                {
                    return Some(entry.object);
                }
            }
        }
        None
    }

    /// All live instances whose class is `base` or derives from it, from the per-class instance index.
    ///
    /// Walks the (few thousand) classes that have instances instead of every object in the engine's
    /// array, so a base-class lookup costs well under a millisecond rather than ~200 ms.
    fn instances_within(&mut self, base: ObjPtr) -> Vec<ObjPtr> {
        let _ = self.ensure_super_chains_for_instances();
        let base_raw = base.raw();
        let mut found = Vec::new();
        for (&class, entries) in &self.instance_by_class {
            let matches = class == base_raw
                || self
                    .super_cache
                    .get(&class)
                    .is_some_and(|chain| chain.contains(&base_raw));
            if !matches {
                continue;
            }
            for entry in entries.values() {
                if self.indexed_is_live(*entry) {
                    found.push(entry.object);
                }
            }
        }
        found
    }

    /// First object whose class is `class_name` or derives from it.
    pub fn find_first_of_including_subclasses(&mut self, class_name: &str) -> Option<ObjPtr> {
        self.find_all_of_including_subclasses(class_name)
            .into_iter()
            .next()
    }

    /// All objects whose class is `class_name` or derives from it.
    pub fn find_all_of_including_subclasses(&mut self, class_name: &str) -> Vec<ObjPtr> {
        let Some(base) = self.find_class_by_name(class_name) else {
            return Vec::new();
        };
        self.instances_within(base)
    }

    /// Whether `class` is `base` or derives from it.
    ///
    /// The `SuperStruct` chain is resolved once per class and cached, so a
    /// subclass-aware scan performs pointer compares rather than memory reads.
    pub fn class_is_within(&mut self, class: ObjPtr, base: ObjPtr) -> bool {
        if class == base {
            return true;
        }
        self.super_chain(class).contains(&base.raw())
    }

    fn super_chain(&mut self, class: ObjPtr) -> &[usize] {
        if !self.super_cache.contains_key(&class.raw()) {
            let mut chain = Vec::new();
            let mut seen = HashSet::new();
            let layouts = self.layouts;
            let mut current = class;
            seen.insert(current.raw());
            for _ in 0..MAX_OUTER_DEPTH {
                let Some(layouts) = layouts else {
                    break;
                };
                let Some(super_object) = self
                    .read_ptr_at(current, layouts.ustruct.super_struct)
                    .filter(|value| *value != 0)
                    .map(ObjPtr::from_raw)
                else {
                    break;
                };
                if !seen.insert(super_object.raw()) {
                    break;
                }
                chain.push(super_object.raw());
                current = super_object;
            }
            self.super_cache.insert(class.raw(), chain);
        }
        self.super_cache
            .get(&class.raw())
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    /// Find a `UEnum` by short name or full object path.
    ///
    /// C++ enums live in the object array as `UEnum` instances named after the
    /// type (`"EBCS_SearchModeInteractPointID"`), with `Enum` as their class.
    /// A full path such as
    /// `"/Script/Bacchus.EBCS_SearchModeInteractPointID"` or a suffix of it is
    /// also accepted.
    ///
    /// Lookup goes through the calibrated class/instance index instead of
    /// walking every object and decoding each class name.  That matters for two
    /// reasons: the index only contains live, identity-checked objects, and a
    /// short-name probe never asks the engine to render a name for a non-enum
    /// (or stale) object.  On a title screen with hundreds of thousands of
    /// objects the old full scan both stalled the game thread and could fault
    /// inside `FName::ToString`.
    pub fn find_enum(&mut self, name: &str) -> Option<ObjPtr> {
        let wanted = name.trim();
        if wanted.is_empty() {
            return None;
        }
        // A full path needs the outer chain, a short name does not.  Keeping
        // the two cases separate avoids a path build for the common lookup.
        let wants_path = wanted.contains('.') || wanted.contains('/');
        let mut short_hit = None;
        for class_name in ENUM_CLASS_NAMES {
            for object in self.find_all_of(class_name) {
                if wants_path {
                    if let Some(path) = self.path_name(object) {
                        if path == wanted || path.ends_with(&format!(".{wanted}")) {
                            return Some(object);
                        }
                    }
                } else if self.name(object).as_deref() == Some(wanted) {
                    return Some(object);
                }
                if short_hit.is_none() && self.name(object).as_deref() == Some(wanted) {
                    short_hit = Some(object);
                }
            }
        }
        short_hit
    }

    /// Read every `(name, value)` pair of a `UEnum`.
    ///
    /// `UEnum::Names` is a `TArray<TPair<FName, int64>>` immediately after the
    /// `UField` base in UE5 (`+0x30`).  The offset is probed over a small window
    /// so a minor engine change degrades to "no entries" instead of reading
    /// unrelated memory.  A candidate must be a plausible array whose entries
    /// all resolve to unique identifier-shaped names.
    pub fn enum_entries(&mut self, enum_obj: ObjPtr) -> Vec<EnumEntry> {
        let is_enum = self
            .class_name(enum_obj)
            .is_some_and(|class| ENUM_CLASS_NAMES.contains(&class.as_str()));
        if !is_enum || self.array.class_ptr(enum_obj).is_none() {
            return Vec::new();
        }
        let anchor = self
            .layouts
            .filter(|layouts| layouts.ufield.next >= 0x10)
            .map(|layouts| layouts.ufield.next as usize + 8)
            .unwrap_or(0x30);

        // UE 5.8 replaced `TArray<TPair<FName, int64>>` with `UEnum::FNameData`:
        // tagged name/value pointers plus a value count.  Older builds (and the
        // synthetic tests) still use the TArray form.  Try the FNameData window
        // first, then the TArray window.
        let data_start = anchor.clamp(0x38, 0x60);
        let mut offset = data_start;
        while offset <= data_start.saturating_add(0x40) {
            if let Some(entries) = self.enum_entries_fname_data_at(enum_obj, offset) {
                if !entries.is_empty() {
                    return entries;
                }
            }
            offset = offset.saturating_add(8);
        }

        // TArray<TPair<FName, int64>> fallback.
        let start = anchor.min(0x30);
        let end = start.saturating_add(0x1d0);
        let mut offset = start;
        while offset <= end {
            if let Some(entries) = self.enum_entries_at(enum_obj, offset) {
                if !entries.is_empty() {
                    return entries;
                }
            }
            offset = offset.saturating_add(8);
        }
        Vec::new()
    }

    /// Read the UE 5.6+ `UEnum::FNameData` representation at one offset.
    ///
    /// ```text
    /// +0x00 UPTRINT TaggedNames  (low bit 1 = dynamically allocated)
    /// +0x08 UPTRINT TaggedValues (low bit 1 = dynamically allocated)
    /// +0x10 int32   NumValues
    /// ```
    ///
    /// Both pointers mask their low tag bit; the name array holds compact
    /// 8-byte `FName`s and the value array holds `int64`s.
    fn enum_entries_fname_data_at(
        &mut self,
        enum_obj: ObjPtr,
        offset: usize,
    ) -> Option<Vec<EnumEntry>> {
        const TAG: u64 = 1;
        const MASK: u64 = !TAG;
        const FNAME_SIZE: usize = 8;
        let (tagged_names, tagged_values, num) = {
            let memory = self.array.memory();
            let base = enum_obj.raw().checked_add(offset)?;
            let tagged_names = read_u64(memory, base)?;
            let tagged_values = read_u64(memory, base.checked_add(8)?)?;
            let num = read_u32(memory, base.checked_add(0x10)?)?;
            (tagged_names, tagged_values, num)
        };
        if tagged_names & TAG == 0 || num == 0 || num > 4096 {
            return None;
        }
        let names_ptr = (tagged_names & MASK) as usize;
        let values_ptr = (tagged_values & MASK) as usize;
        if names_ptr < 0x10000 || values_ptr < 0x10000 {
            return None;
        }
        let raw = {
            let memory = self.array.memory();
            let mut pairs = Vec::with_capacity(num as usize);
            for index in 0..num as usize {
                let name_address = names_ptr.checked_add(index.checked_mul(FNAME_SIZE)?)?;
                let value_address = values_ptr.checked_add(index.checked_mul(8)?)?;
                pairs.push((
                    read_u32(memory, name_address)?,
                    read_u32(memory, name_address.checked_add(4)?)?,
                    read_u64(memory, value_address)? as i64,
                ));
            }
            pairs
        };
        self.enum_pairs_to_entries(raw)
    }

    /// Validate raw `(name index, number, value)` pairs and resolve their names.
    fn enum_pairs_to_entries(
        &mut self,
        pairs: Vec<(u32, u32, i64)>,
    ) -> Option<Vec<EnumEntry>> {
        let source = self.names.source();
        if pairs.iter().any(|(index, number, value)| {
            *number != 0
                || value.unsigned_abs() > u64::from(u32::MAX)
                || (*index != 0 && !source.index_is_valid(*index))
        }) {
            return None;
        }
        let mut entries = Vec::with_capacity(pairs.len());
        for (index, number, value) in pairs {
            let raw = self.names.name(index, number)?;
            let name = enum_entry_name(&raw)?;
            if entries.iter().any(|entry: &EnumEntry| entry.name == name) {
                return None;
            }
            entries.push(EnumEntry { name, value });
        }
        Some(entries)
    }

    /// Try one `UEnum::Names` payload offset.
    ///
    /// `FName` indices from a wrongly guessed `TArray` are handed to the
    /// engine's `FName::ToString`, which can fault even though the Rust reads
    /// themselves are guarded.  Reject implausible raw entries *before* the
    /// name lookup; the dump reader already documents this hazard.
    fn enum_entries_at(&mut self, enum_obj: ObjPtr, offset: usize) -> Option<Vec<EnumEntry>> {
        // Collect the raw pair fields first: `self.names` is mutably borrowed
        // while the array memory below is only immutably borrowed.
        let pairs = {
            let memory = self.array.memory();
            let base = enum_obj.raw().checked_add(offset)?;
            let data = read_ptr(memory, base)?;
            let len = read_u32(memory, base.checked_add(8)?)?;
            let max = read_u32(memory, base.checked_add(12)?)?;
            if data == 0
                || data % 8 != 0
                || len == 0
                || len > 4096
                || max < len
                || max > 4096
            {
                return None;
            }
            let mut pairs = Vec::with_capacity(len as usize);
            for index in 0..len as usize {
                let element = data.checked_add(index.checked_mul(16)?)?;
                let name_index = read_u32(memory, element)?;
                let name_number = read_u32(memory, element.checked_add(4)?)?;
                let value = read_u64(memory, element.checked_add(8)?)? as i64;
                pairs.push((name_index, name_number, value));
            }
            pairs
        };
        // Validate the raw keys before any `FName` decode.  C++ enumerators use
        // `Number == 0`, a small signed value, and an index inside the name
        // pool.  `0` is the reserved `None` entry and is allowed.
        let source = self.names.source();
        if pairs.iter().any(|(index, number, value)| {
            *number != 0
                || value.unsigned_abs() > u64::from(u32::MAX)
                || (*index != 0 && !source.index_is_valid(*index))
        }) {
            return None;
        }
        let mut entries = Vec::with_capacity(pairs.len());
        for (index, number, value) in pairs {
            let raw = self.names.name(index, number)?;
            let name = enum_entry_name(&raw)?;
            if entries.iter().any(|entry: &EnumEntry| entry.name == name) {
                return None;
            }
            entries.push(EnumEntry { name, value });
        }
        Some(entries)
    }

    /// Snapshot the live rows of a `UDataTable`.
    ///
    /// `UDataTable::RowMap` is a plain `TMap<FName, uint8*>` member (not a
    /// reflected `FMapProperty`), so the generic property reader cannot expose
    /// it to Lua.  The table layout on this build is:
    ///
    /// ```text
    /// +0x28 TObjectPtr<UScriptStruct> RowStruct
    /// +0x30 TMap<FName, uint8*> RowMap      (0x50-byte FScriptMap)
    /// ```
    ///
    /// `RowMap` therefore starts one pointer after the reflected `RowStruct`
    /// property, whose offset is read from reflection instead of being hard
    /// coded.  A map slot is `{ FName Key, uint8* Row, int32 HashNextId,
    /// int32 HashIndex }` (0x18 bytes).  Each row pointer addresses a row struct
    /// laid out by `RowStruct`'s properties.
    pub fn data_table_rows(&mut self, table: ObjPtr) -> Result<Vec<DataTableRow>, String> {
        if self.layouts.is_none() {
            return Err("layout calibration missing".to_string());
        }
        let class = self
            .array
            .class_ptr(table)
            .ok_or_else(|| "DataTable has no class".to_string())?;
        // Discovery records `UDataTable::RowStruct` at 0x28; use the reflected
        // offset when available and fall back to that verified value.
        let row_struct_offset = self
            .find_property(class, "RowStruct")
            .map(|property| property.offset as usize)
            .unwrap_or(0x28);
        let row_struct = {
            let address = table
                .raw()
                .checked_add(row_struct_offset)
                .ok_or_else(|| "RowStruct address overflows".to_string())?;
            read_ptr(self.array.memory(), address)
                .filter(|value| *value != 0)
                .map(ObjPtr::from_raw)
                .ok_or_else(|| "DataTable.RowStruct is null".to_string())?
        };
        let map_start = row_struct_offset
            .checked_add(8)
            .ok_or_else(|| "RowMap address overflows".to_string())?;
        const MAP_SLOT: usize = 0x18;
        const VALUE_OFFSET: usize = 8;
        let properties = self.properties_arc(row_struct);
        if properties.is_empty() {
            let words = {
                let memory = self.array.memory();
                let mut out = String::new();
                for offset in (0x20usize..=0x50).step_by(8) {
                    if let Some(word) = table.raw().checked_add(offset).and_then(|a| read_u64(memory, a)) {
                        out.push_str(&format!(" {offset:#x}={word:#x}"));
                    }
                }
                out
            };
            return Err(format!(
                "DataTable.RowStruct has no properties (table={:?}, class={:?}, rowStruct={row_struct_offset:#x}, words:{words})",
                self.full_name(table),
                self.class_name(table)
            ));
        }
        let mut tried = Vec::new();
        for map_offset in (map_start..=map_start.saturating_add(0x60)).step_by(8) {
            let map_address = match table.raw().checked_add(map_offset) {
                Some(address) => address,
                None => continue,
            };
            let (header, slots) = {
                let memory = self.array.memory();
                let header = match crate::maps::read_header(memory, map_address) {
                    Ok(header) => header,
                    Err(err) => {
                        tried.push(format!("{map_offset:#x}:{err}"));
                        continue;
                    }
                };
                if header.num == 0
                    || header.max < header.num
                    || header.num > 4096
                    || header.max > 65_536
                {
                    tried.push(format!(
                        "{map_offset:#x}:num={},max={}",
                        header.num, header.max
                    ));
                    continue;
                }
                let slots = match crate::maps::allocated_slots_with_header(memory, &header) {
                    Ok(slots) => slots,
                    Err(err) => {
                        tried.push(format!("{map_offset:#x}:{err}"));
                        continue;
                    }
                };
                (header, slots)
            };
            let mut rows = Vec::with_capacity(slots.len());
            let mut readable = true;
            for slot in slots {
                let (key_index, key_number, row_pointer) = {
                    let memory = self.array.memory();
                    let address = match crate::maps::slot_address(&header, MAP_SLOT, slot) {
                        Ok(address) => address,
                        Err(_) => {
                            readable = false;
                            break;
                        }
                    };
                    let key_index = match read_u32(memory, address) {
                        Some(value) => value,
                        None => {
                            readable = false;
                            break;
                        }
                    };
                    let key_number = match read_u32(memory, address + 4) {
                        Some(value) => value,
                        None => {
                            readable = false;
                            break;
                        }
                    };
                    let row_pointer = match read_ptr(memory, address + VALUE_OFFSET)
                        .filter(|value| *value != 0)
                    {
                        Some(value) => value,
                        None => {
                            readable = false;
                            break;
                        }
                    };
                    (key_index, key_number, row_pointer)
                };
                let key = match self.names.name(key_index, key_number) {
                    Some(key) => key,
                    None => {
                        readable = false;
                        break;
                    }
                };
                let mut values = Vec::with_capacity(properties.len());
                for property in properties.iter() {
                    let base = match row_pointer.checked_add(property.offset as usize) {
                        Some(base) => base,
                        None => {
                            readable = false;
                            break;
                        }
                    };
                    values.push((property.name.clone(), self.read_at(base, property, 0)));
                }
                if !readable {
                    break;
                }
                rows.push(DataTableRow { key, values });
            }
            if readable && !rows.is_empty() {
                rows.sort_by(|a, b| a.key.cmp(&b.key));
                return Ok(rows);
            }
            tried.push(format!("{map_offset:#x}:no readable rows"));
        }
        Err(format!(
            "DataTable.RowMap was not found (rowStruct={row_struct_offset:#x}, tried {})",
            tried.join(", ")
        ))
    }

    /// First *class object* named exactly `class_name` (for example
    /// `PlayerCameraManager` or `WB_Title_C`).
    ///
    /// Only objects whose class name is `Class` or ends in `Class`
    /// (`BlueprintGeneratedClass`, `WidgetBlueprintGeneratedClass`, ...) are
    /// considered, so an instance that happens to share the name is never
    /// mistaken for its class.
    ///
    /// A miss folds newly appended slots synchronously, preserving standalone
    /// lookup semantics. Its cost is proportional to the appended delta; the
    /// tick sweep incrementally reconciles old slots without a world scan.
    pub fn find_class_by_name(&mut self, class_name: &str) -> Option<ObjPtr> {
        // Fold only newly appended slots; a large append burst can be costly.
        self.refresh_indexes(None);
        self.sync_miss_generation();
        if self.class_misses.contains(class_name) {
            return None;
        }
        let mut next = 0;
        loop {
            let entry = self
                .class_index
                .get(class_name)
                .and_then(|entries| entries.range(next..).next().map(|(_, entry)| *entry));
            let Some(entry) = entry else {
                break;
            };
            if self.indexed_is_live(entry)
                && self.class_index_entry_is_live(entry.object, class_name)
            {
                return Some(entry.object);
            }
            let Some(index) = entry.index.checked_add(1) else {
                break;
            };
            next = index;
        }
        if self.class_misses.len() >= MAX_NEGATIVE_ENTRIES {
            self.class_misses.clear();
        }
        self.class_misses.insert(class_name.to_owned());
        None
    }

    /// Advance append indexing and a rotating reconciliation sweep within the tick budget.
    /// A reused slot is eventually reconciled even when array length and probe
    /// serials do not change. Lookups never perform this rotating sweep.
    pub fn advance_indexes(&mut self, budget: Duration) -> bool {
        let started = Instant::now();
        // Leave time for reused slots even when new objects keep arriving.
        let complete =
            self.refresh_indexes(Some(budget.saturating_sub(Duration::from_micros(500))));
        let limit = self.array.count() as usize;
        let fast_start = Instant::now();
        let fast_budget = budget
            .saturating_sub(started.elapsed())
            .min(Duration::from_micros(250));
        let mut examined = 0usize;
        let mut batch = [SlotSnapshot::default(); 128];
        while examined < limit.min(4096) && fast_start.elapsed() < fast_budget {
            if self.fast_cursor >= limit {
                self.fast_cursor = 0;
            }
            let n = self
                .array
                .read_slot_snapshots(self.fast_cursor as u32, &mut batch);
            if n == 0 {
                // No unsafe fallback. The full identity sweep remains active.
                self.fast_cursor = (self.fast_cursor + 128).min(limit);
                examined += 128;
                continue;
            }
            for (in_batch, snapshot) in batch[..n].iter().enumerate() {
                let index = self.fast_cursor;
                let old = self
                    .slots
                    .get(index)
                    .and_then(Option::as_ref)
                    .map(|slot| slot.entry);
                let changed = match (old, snapshot.object) {
                    (Some(entry), Some(object)) => {
                        entry.object != object || entry.serial != snapshot.serial
                    }
                    (None, None) => false,
                    _ => true,
                };
                // Finish cheap unchanged hints even if the guarded block copy
                // consumed its budget. At least one changed slot is processed,
                // so a slow copy cannot pin the cursor forever.
                if changed && in_batch > 0 && fast_start.elapsed() >= fast_budget {
                    break;
                }
                if changed {
                    self.reconcile_slot(index as u32);
                }
                self.fast_cursor += 1;
                examined += 1;
            }
        }
        let slow_start = Instant::now();
        let slow_budget = budget
            .saturating_sub(started.elapsed())
            .min(Duration::from_micros(250));
        let limit = self.slots.len().max(self.array.count() as usize);
        let mut processed = 0usize;
        while processed < limit.min(256) && slow_start.elapsed() < slow_budget {
            if self.reconcile_cursor >= limit {
                self.reconcile_cursor = 0;
            }
            self.reconcile_slot(self.reconcile_cursor as u32);
            self.reconcile_cursor += 1;
            processed += 1;
        }
        complete
    }

    /// Index appended slots. Queries fold the full appended delta for
    /// compatibility; tick-driven work uses the supplied time budget.
    fn refresh_indexes(&mut self, budget: Option<Duration>) -> bool {
        let count = self.array.count();
        self.class_index_scanned = self.class_index_scanned.min(count);
        let start = self.class_index_scanned;
        let deadline = budget.map(|duration| Instant::now() + duration);
        let mut index = start;
        while index < count {
            if index != start
                && index.is_multiple_of(4)
                && deadline.is_some_and(|deadline| Instant::now() >= deadline)
            {
                break;
            }
            self.reconcile_slot(index);
            index += 1;
        }
        self.class_index_scanned = index;
        index >= count
    }

    /// Capture outer identities only when a slot is inserted or changes.
    /// Stable slots compare raw FName keys and pointers without name decoding,
    /// allocations, or an engine FName conversion on each reconciliation pass.
    fn capture_outer_chain(&self, object: ObjPtr) -> Option<Vec<OuterIdentity>> {
        let mut chain = Vec::new();
        let mut current = self.array.outer_ptr(object);
        while let Some(parent) = current {
            if parent == object && chain.is_empty() {
                break;
            }
            if chain.len() >= MAX_OUTER_DEPTH - 1 {
                return None;
            }
            let key = self.array.name_key(parent)?;
            let next = self.array.outer_ptr(parent);
            chain.push(OuterIdentity {
                object: parent,
                name_key: key,
                outer: next,
            });
            if next == Some(parent) {
                break;
            }
            current = next;
        }
        Some(chain)
    }

    fn outer_chain_matches(&self, chain: &[OuterIdentity]) -> bool {
        chain.iter().all(|entry| {
            self.array.name_key(entry.object) == Some(entry.name_key)
                && self.array.outer_ptr(entry.object) == entry.outer
        })
    }

    /// Reconcile one slot; all removals are keyed by slot, so churn does not
    /// accumulate duplicate entries or scan a class's full instance list.
    fn reconcile_slot(&mut self, index: u32) {
        let observed = self.array.get(index).and_then(|object| {
            let class = self.array.class_ptr(object)?;
            Some(IndexedObject {
                object,
                index,
                serial: self.array.serial_number(index),
                class,
                name_key: self.array.name_key(object),
                class_name_key: self.array.name_key(class),
                outer: self.array.outer_ptr(object),
            })
        });
        let previous = self.slots.get(index as usize).and_then(Option::as_ref);
        if let (Some(old), Some(entry)) = (previous, observed) {
            if old.entry.object == entry.object
                && old.entry.class == entry.class
                && old.entry.name_key == entry.name_key
                && old.entry.class_name_key == entry.class_name_key
                && old.entry.outer == entry.outer
                && old.entry.serial == entry.serial
                && ((old.path.is_some()
                    && old
                        .outer_chain
                        .as_ref()
                        .is_some_and(|chain| self.outer_chain_matches(chain)))
                    || (old.path.is_none()
                        && old
                            .retry_path_after
                            .is_some_and(|deadline| Instant::now() < deadline)))
            {
                return;
            }
        } else if previous.is_none() && observed.is_none() {
            return;
        }
        if previous.is_some() {
            // Retain the existing cleanup of memoized addresses on slot churn.
            // Path correctness does not depend on this clear: each path_name
            // call follows live links and validates local names.
            self.path_memo.clear();
        }
        let path = observed.and_then(|entry| self.path_name(entry.object));
        let outer_chain = observed.and_then(|entry| self.capture_outer_chain(entry.object));
        if index as usize >= self.slots.len() {
            self.slots.resize(index as usize + 1, None);
        }
        if let Some(old) = self.slots[index as usize].take() {
            let class_raw = old.entry.class.raw();
            if observed.is_some_and(|new| {
                new.class == old.entry.class && new.class_name_key != old.entry.class_name_key
            }) {
                self.class_meta.remove(&class_raw);
                if let Some(name) = old
                    .entry
                    .class_name_key
                    .and_then(|(i, n)| self.names.name(i, n))
                {
                    if self.class_pointer_by_name.get(&name) == Some(&class_raw) {
                        self.class_pointer_by_name.remove(&name);
                    }
                }
                self.clear_lookup_caches();
            }
            if let Some(entries) = self.instance_by_class.get_mut(&class_raw) {
                entries.remove(&index);
                if entries.is_empty() {
                    self.instance_by_class.remove(&class_raw);
                    self.class_meta.remove(&class_raw);
                    if let Some(name) = old
                        .entry
                        .class_name_key
                        .and_then(|(i, n)| self.names.name(i, n))
                    {
                        if self.class_pointer_by_name.get(&name) == Some(&class_raw) {
                            self.class_pointer_by_name.remove(&name);
                        }
                    }
                }
            }
            if let Some(path) = old.path {
                if let Some(entries) = self.path_duplicates.get_mut(&path) {
                    entries.remove(&index);
                    if let Some(entry) = entries.values().next().copied() {
                        self.path_index.insert(path.clone(), entry);
                    } else {
                        self.path_index.remove(&path);
                    }
                    if entries.len() <= 1 {
                        self.path_duplicates.remove(&path);
                    }
                } else if self
                    .path_index
                    .get(&path)
                    .is_some_and(|entry| entry.index == index)
                {
                    self.path_index.remove(&path);
                }
                self.path_cache.remove(&path);
            }
            if let Some(name) = old.object_class_name {
                if let Some(entries) = self.class_index.get_mut(&name) {
                    entries.remove(&index);
                    if entries.is_empty() {
                        self.class_index.remove(&name);
                    }
                }
                let ptr = old.entry.object.raw();
                self.class_meta.remove(&ptr);
                if self.class_pointer_by_name.get(&name) == Some(&ptr) {
                    self.class_pointer_by_name.remove(&name);
                }
                self.clear_lookup_caches();
            }
        }
        if let Some(entry) = observed {
            let class_raw = entry.class.raw();
            if !self.class_meta.contains_key(&class_raw) {
                let class_name = self.name(entry.class);
                if let Some(name) = &class_name {
                    self.class_pointer_by_name
                        .entry(name.clone())
                        .or_insert(class_raw);
                }
                self.class_meta.insert(
                    class_raw,
                    class_name.as_deref().is_some_and(is_class_object_name),
                );
            }
            let is_class = self.class_meta.get(&class_raw).copied().unwrap_or(false);
            self.instance_by_class
                .entry(class_raw)
                .or_default()
                .insert(index, entry);
            if let Some(path) = &path {
                if let Some(previous) = self.path_index.get(path).copied() {
                    let duplicates = self.path_duplicates.entry(path.clone()).or_default();
                    duplicates.insert(previous.index, previous);
                    duplicates.insert(index, entry);
                    if index < previous.index {
                        self.path_index.insert(path.clone(), entry);
                    }
                } else {
                    self.path_index.insert(path.clone(), entry);
                }
            }
            let object_class_name = if is_class {
                self.name(entry.object)
            } else {
                None
            };
            if let Some(name) = &object_class_name {
                self.class_index
                    .entry(name.clone())
                    .or_default()
                    .insert(index, entry);
                // Its identity is validated from live memory on lookup.
            }
            let retry_path_after = path
                .is_none()
                .then(|| Instant::now() + Duration::from_secs(5));
            self.slots[index as usize] = Some(IndexedSlot {
                entry,
                path,
                outer_chain,
                retry_path_after,
                object_class_name,
            });
        }
        self.index_generation = self.index_generation.wrapping_add(1);
    }

    /// Cheap revalidation of a cached class entry.  A class object can be freed
    /// and its slot reused; the class pointer/name pair then no longer matches.
    fn class_index_entry_is_live(&mut self, object: ObjPtr, class_name: &str) -> bool {
        let Some(class) = self.array.class_ptr(object) else {
            return false;
        };
        if !self
            .name(class)
            .as_deref()
            .is_some_and(is_class_object_name)
        {
            return false;
        }
        self.array
            .name_key(object)
            .and_then(|(index, number)| self.names.name(index, number))
            .as_deref()
            == Some(class_name)
    }

    // -----------------------------------------------------------------------
    // Template / archetype filtering (M4)
    // -----------------------------------------------------------------------

    /// True when `object` is a class template rather than a live instance.
    ///
    /// The object and every member of its `OuterPrivate` chain are checked:
    ///
    /// * `ObjectFlags` carries `RF_ClassDefaultObject` (`0x10`) or
    ///   `RF_ArchetypeObject` (`0x20`);
    /// * the object name is a `Default__` CDO;
    /// * the member *is* a class object, recognised by its own class name
    ///   (`Class`, `BlueprintGeneratedClass`,
    ///   `WidgetBlueprintGeneratedClass`, ...).
    ///
    /// This is what rejects the `WB_Common_SkipButton_C.WidgetTree.LabelText`
    /// template tree: its `WidgetTree` is owned by the generated UClass, not by
    /// a live widget.
    pub fn is_template_object(&mut self, object: ObjPtr) -> bool {
        if self.is_class_meta_class_name_of(object) {
            return true;
        }
        let mut current = Some(object);
        // Bounded to the same depth as path building; a corrupted chain is
        // treated as a template (reject) rather than as a live widget.
        for _ in 0..16 {
            let Some(outer) = current else {
                return false;
            };
            let flags = self.array.flags(outer).unwrap_or(0);
            if flags_mark_template(flags) {
                return true;
            }
            if self
                .name(outer)
                .is_some_and(|name| name.starts_with("Default__"))
            {
                return true;
            }
            if self.is_class_meta_class_name_of(outer) {
                return true;
            }
            current = self.outer(outer);
        }
        true
    }

    /// True when `object` is itself a class object.
    ///
    /// A class object's `ClassPrivate` is a meta class (`Class`,
    /// `BlueprintGeneratedClass`, `WidgetBlueprintGeneratedClass`, ...), so
    /// its *class name* ends in `GeneratedClass` or is exactly `Class`.  A
    /// live instance's class name is its generated class (`WB_Title_C`), which
    /// does not, even though that class's own class *is* a meta class.  That
    /// distinction is why only this one level is inspected.
    fn is_class_meta_class_name_of(&mut self, object: ObjPtr) -> bool {
        self.class_name(object)
            .is_some_and(|name| is_class_meta_class_name(&name))
    }

    // -----------------------------------------------------------------------
    // Properties (M2b)
    // -----------------------------------------------------------------------

    fn read_ptr_at(&self, object: ObjPtr, offset: u32) -> Option<usize> {
        let addr = object.raw().checked_add(offset as usize)?;
        read_ptr(self.array.memory(), addr)
    }

    fn fname_at(&mut self, addr: usize) -> Option<String> {
        let (index, number) = self.raw_fname_at(addr)?;
        self.names.name(index, number)
    }

    fn raw_fname_at(&self, addr: usize) -> Option<(u32, u32)> {
        let mem = self.array.memory();
        let index = read_u32(mem, addr)?;
        let number = read_u32(mem, addr.checked_add(4)?)?;
        Some((index, number))
    }

    /// Build a [`Property`] from an `FProperty*`.
    pub fn property_at(&mut self, address: usize) -> Option<Property> {
        let layouts = self.layouts?;
        let ffield = layouts.ffield;
        let fprop = layouts.fproperty;

        let name_key = self.raw_fname_at(address.checked_add(ffield.name as usize)?)?;
        let name = self.names.name(name_key.0, name_key.1)?;
        let class_ptr = read_ptr(
            self.array.memory(),
            address.checked_add(ffield.class_private as usize)?,
        )?;
        if class_ptr == 0 {
            return None;
        }
        let class_key =
            self.raw_fname_at(class_ptr.checked_add(layouts.ffield_class.name as usize)?)?;
        let class_name = self.names.name(class_key.0, class_key.1)?;
        let kind = PropertyKind::from_class_name(&class_name);
        let mem = self.array.memory();

        let offset = read_u32(mem, address.checked_add(fprop.offset_internal as usize)?)?;
        let element_size = read_u32(mem, address.checked_add(fprop.element_size as usize)?)? as i32;
        let array_dim = read_u32(mem, address.checked_add(fprop.array_dim as usize)?)? as i32;
        let flags = if fprop.property_flags != 0 {
            read_u64(mem, address.checked_add(fprop.property_flags as usize)?).unwrap_or(0)
        } else {
            0
        };
        let bool_mask = if kind == PropertyKind::Bool && fprop.bool_field_size != 0 {
            let byte_offset = read_u8(mem, address.checked_add(fprop.bool_byte_offset as usize)?)?;
            let byte_mask = read_u8(mem, address.checked_add(fprop.bool_byte_mask as usize)?)?;
            (byte_mask != 0).then_some(BoolMask {
                byte_offset,
                byte_mask,
            })
        } else {
            None
        };

        Some(Property {
            address,
            name,
            name_key,
            class_key,
            kind,
            offset,
            element_size,
            array_dim,
            flags,
            bool_mask,
        })
    }

    /// Properties declared directly on `struct_obj` (`ChildProperties` only).
    pub fn own_properties(&mut self, struct_obj: ObjPtr) -> Vec<Property> {
        let Some(layouts) = self.layouts else {
            return Vec::new();
        };
        let mem = self.array.memory();
        let Some(mut current) = struct_obj
            .raw()
            .checked_add(layouts.ustruct.child_properties as usize)
            .and_then(|addr| read_ptr(mem, addr))
        else {
            return Vec::new();
        };

        let mut out = Vec::new();
        let mut seen = HashSet::new();
        while current != 0 && out.len() < MAX_PROPERTIES && seen.insert(current) {
            if let Some(property) = self.property_at(current) {
                out.push(property);
            }
            current = match current
                .checked_add(layouts.ffield.next as usize)
                .and_then(|addr| read_ptr(mem, addr))
            {
                Some(next) => next,
                None => break,
            };
        }
        out
    }

    /// All properties of `struct_obj`, including its `SuperStruct` chain
    /// (derived first, base last), cached per `UStruct` pointer as a shared slice.
    pub fn properties_arc(&mut self, struct_obj: ObjPtr) -> Arc<[Property]> {
        if let Some(cached) = self.struct_properties_cache.get(&struct_obj.raw()) {
            return Arc::clone(cached);
        }
        let Some(layouts) = self.layouts else {
            return Arc::from([]);
        };
        let mut out = Vec::new();
        let mut current = Some(struct_obj);
        let mut seen = HashSet::new();
        while let Some(object) = current {
            if !seen.insert(object.raw()) {
                break;
            }
            out.extend(self.own_properties(object));
            current = self
                .read_ptr_at(object, layouts.ustruct.super_struct)
                .filter(|value| *value != 0)
                .map(ObjPtr::from_raw);
        }
        let arc: Arc<[Property]> = Arc::from(out);
        if !arc.is_empty() {
            self.struct_properties_cache
                .insert(struct_obj.raw(), Arc::clone(&arc));
        }
        arc
    }

    /// All properties of `struct_obj`, including its `SuperStruct` chain
    /// (derived first, base last).
    pub fn properties(&mut self, struct_obj: ObjPtr) -> Vec<Property> {
        self.properties_arc(struct_obj).to_vec()
    }

    /// Try one `FMapProperty` payload offset.
    fn map_layout_at(
        &mut self,
        property: &Property,
        offset: usize,
    ) -> Option<crate::maps::MapPropertyLayout> {
        // Keep the memory borrow in this block: `property_at` needs a mutable
        // borrow of the reflection that owns the same memory.
        let candidate = {
            let memory = self.array.memory();
            let key_address = property
                .address
                .checked_add(offset)
                .and_then(|address| read_ptr(memory, address));
            let value_address = property
                .address
                .checked_add(offset)
                .and_then(|address| address.checked_add(8))
                .and_then(|address| read_ptr(memory, address));
            match (key_address, value_address) {
                (Some(key_address), Some(value_address)) if key_address != value_address => {
                    read_map_layout(memory, property.address, offset)
                        .map(|layout| (key_address, value_address, layout))
                }
                _ => None,
            }
        };
        let (key_address, value_address, layout) = candidate?;
        let key = self.property_at(key_address)?;
        let value = self.property_at(value_address)?;
        if key.element_size <= 0
            || value.element_size <= 0
            || layout
                .validate(key.element_size as usize, value.element_size as usize)
                .is_err()
        {
            return None;
        }
        Some(crate::maps::MapPropertyLayout { key, value, layout })
    }

    /// Calibrate `FMapProperty::{KeyProp, ValueProp}` and `FScriptMapLayout`.
    ///
    /// The class-specific payload starts at the end of the shared `FProperty`
    /// base (see `container_payload_anchor`).  Scanning starts there; the 16
    /// bytes before it hold link pointers, often another valid `FProperty`,
    /// which used to be mistaken for `KeyProp`.  A successfully
    /// calibrated offset is cached per property class and reused, falling back
    /// to a full scan if validation fails for a later property.
    pub fn map_property_layout(
        &mut self,
        property: &Property,
    ) -> Result<crate::maps::MapPropertyLayout, String> {
        if property.kind != PropertyKind::Map {
            return Err(format!("property {:?} is not a TMap", property.name));
        }
        let layouts = self
            .layouts
            .ok_or_else(|| "layout calibration missing".to_string())?;
        let anchor = container_payload_anchor(&layouts);
        if let Some(offset) = self.map_payload_offset.get() {
            if let Some(layout) = self.map_layout_at(property, offset) {
                return Ok(layout);
            }
        }
        let end = anchor.saturating_add(0x40);
        let mut offset = anchor;
        while offset <= end {
            if let Some(layout) = self.map_layout_at(property, offset) {
                self.map_payload_offset.set(Some(offset));
                return Ok(layout);
            }
            offset = offset.saturating_add(8);
        }
        Err(format!(
            "TMap layout for property {:?} could not be calibrated ({})",
            property.name,
            self.map_diagnostic(property, anchor)
        ))
    }

    /// Raw view of the class-specific payload of a property, for failure reports:
    /// every qword from `anchor` on, with the `FProperty` (name/kind/size) a pointer-like
    /// qword resolves to.
    fn map_diagnostic(&mut self, property: &Property, anchor: usize) -> String {
        let mut out = format!(
            "addr={:#x} kind={:?} elem={} anchor={:#x}:",
            property.address, property.kind, property.element_size, anchor
        );
        let mut index = 0usize;
        while index < 16 {
            let offset = anchor - 0x18 + index * 8;
            let word = property
                .address
                .checked_add(offset)
                .and_then(|a| read_u64(self.array.memory(), a));
            match word {
                None => out.push_str(&format!(" [{offset:#x}]=unreadable")),
                Some(word) => {
                    let hit = if word > 0x10000 && word % 8 == 0 {
                        self.property_at(word as usize)
                            .map(|p| format!("->{}:{:?}/{}", p.name, p.kind, p.element_size))
                    } else {
                        None
                    };
                    match hit {
                        Some(hit) => out.push_str(&format!(" [{offset:#x}]={word:#x}{hit}")),
                        None => out.push_str(&format!(" [{offset:#x}]={word:#x}")),
                    }
                }
            }
            index += 1;
        }
        out
    }

    /// Try one `FSetProperty` payload offset.
    fn set_layout_at(
        &mut self,
        property: &Property,
        offset: usize,
    ) -> Option<crate::maps::SetPropertyLayout> {
        let candidate = {
            let memory = self.array.memory();
            let element_address = property
                .address
                .checked_add(offset)
                .and_then(|address| read_ptr(memory, address));
            element_address.and_then(|element_address| {
                read_set_layout(memory, property.address, offset)
                    .map(|layout| (element_address, layout))
            })
        };
        let (element_address, layout) = candidate?;
        let element = self.property_at(element_address)?;
        if element.element_size <= 0 || layout.validate(element.element_size as usize).is_err() {
            return None;
        }
        Some(crate::maps::SetPropertyLayout { element, layout })
    }

    /// Calibrate `FSetProperty::ElementProp` and `FScriptSetLayout`.
    ///
    /// The scan starts at the end of the shared `FProperty` base (see
    /// `container_payload_anchor`), not 16 bytes earlier where link pointers
    /// can hold a valid `FProperty` pointer.  A
    /// successful offset is cached per property class, with a full scan as the
    /// fallback when validation fails for a later property.
    pub fn set_property_layout(
        &mut self,
        property: &Property,
    ) -> Result<crate::maps::SetPropertyLayout, String> {
        if property.kind != PropertyKind::Set {
            return Err(format!("property {:?} is not a TSet", property.name));
        }
        let layouts = self
            .layouts
            .ok_or_else(|| "layout calibration missing".to_string())?;
        let anchor = container_payload_anchor(&layouts);
        if let Some(offset) = self.set_payload_offset.get() {
            if let Some(layout) = self.set_layout_at(property, offset) {
                return Ok(layout);
            }
        }
        let end = anchor.saturating_add(0x40);
        let mut offset = anchor;
        while offset <= end {
            if let Some(layout) = self.set_layout_at(property, offset) {
                self.set_payload_offset.set(Some(offset));
                return Ok(layout);
            }
            offset = offset.saturating_add(8);
        }
        Err(format!(
            "TSet layout for property {:?} could not be calibrated",
            property.name
        ))
    }

    /// Read `UFunction` metadata at `address`.
    pub fn function_at(&mut self, address: usize) -> Option<FunctionInfo> {
        let layouts = self.layouts?;
        let mem = self.array.memory();
        let ufunction = layouts.ufunction;
        let flags = read_u32(mem, address.checked_add(ufunction.function_flags as usize)?)?;
        let num_parms =
            read_array::<1>(mem, address.checked_add(ufunction.num_parms as usize)?)?[0];
        let parms_size = read_u16(mem, address.checked_add(ufunction.parms_size as usize)?)?;
        let return_value_offset = read_u16(
            mem,
            address.checked_add(ufunction.return_value_offset as usize)?,
        )?;
        let func = read_ptr(mem, address.checked_add(ufunction.func as usize)?).unwrap_or(0);
        let properties_size = read_u32(
            mem,
            address.checked_add(layouts.ustruct.properties_size as usize)?,
        )?;
        let name = self.fname_at(address.checked_add(layouts.uobject.name as usize)?)?;
        Some(FunctionInfo {
            address,
            name,
            flags,
            num_parms,
            parms_size,
            return_value_offset,
            func,
            properties_size,
        })
    }

    /// Functions declared directly on `class` (`UStruct::Children`, filtered to
    /// objects whose class is `Function`).  Bounded by [`MAX_FUNCTIONS`].
    pub fn own_functions(&mut self, class: ObjPtr) -> Vec<FunctionInfo> {
        self.own_functions_limited(class, MAX_FUNCTIONS)
    }

    /// First `limit` own functions of `class` (useful for bounded dumps).
    pub fn own_functions_limited(&mut self, class: ObjPtr, limit: usize) -> Vec<FunctionInfo> {
        let Some(layouts) = self.layouts else {
            return Vec::new();
        };
        let Some(mut current) = class
            .raw()
            .checked_add(layouts.ustruct.children as usize)
            .and_then(|addr| read_ptr(self.array.memory(), addr))
        else {
            return Vec::new();
        };

        let mut out = Vec::new();
        let mut seen = HashSet::new();
        while current != 0 && out.len() < limit && seen.insert(current) {
            if self.class_name(ObjPtr::from_raw(current)).as_deref() == Some("Function") {
                if let Some(function) = self.function_at(current) {
                    out.push(function);
                }
            }
            current = match current
                .checked_add(layouts.ufield.next as usize)
                .and_then(|addr| read_ptr(self.array.memory(), addr))
            {
                Some(next) => next,
                None => break,
            };
        }
        out
    }

    /// First property with `name` in the class/super chain.
    ///
    /// A hit is cached under `(class pointer, name)`: the field chain is walked
    /// (and every `FProperty`/`FName` decoded) only once per class and name.
    ///
    /// A name already resolved as a `UFunction` of the same class is answered
    /// as a miss without walking: Unreal does not allow a property and a
    /// function with one name in a class chain.  This is the hot path for Lua
    /// method calls (`obj:SetVisibility(...)`), which try the name as a
    /// property first; without it every call decoded the whole field chain.
    pub fn find_property(&mut self, class: ObjPtr, name: &str) -> Option<Property> {
        if let Some(properties) = self.property_cache.get(&class.raw()) {
            if let Some(property) = properties.get(name) {
                return Some(property.clone());
            }
        }
        if self
            .function_cache
            .get(&class.raw())
            .is_some_and(|functions| functions.contains_key(name))
        {
            return None;
        }
        if let Some(index) = self.property_index.get(&class.raw()) {
            let property = index.get(name)?.clone();
            self.property_cache
                .entry(class.raw())
                .or_default()
                .insert(name.to_string(), property.clone());
            return Some(property);
        }
        let all = self.properties(class);
        let property = all.iter().find(|property| property.name == name).cloned();
        if !all.is_empty() {
            let mut index = HashMap::with_capacity(all.len());
            for entry in all {
                index.entry(entry.name.clone()).or_insert(entry);
            }
            self.property_index.insert(class.raw(), index);
        }
        let property = property?;
        self.property_cache
            .entry(class.raw())
            .or_default()
            .insert(name.to_string(), property.clone());
        Some(property)
    }

    /// First `UFunction` named `name` in the class/super chain.
    ///
    /// The lookup compares the raw integer `FName` identity resolved through
    /// the engine constructor (`NameSource::find_name`) with each `UField`'s
    /// `NamePrivate`, so a property that happens to share the name is never
    /// returned.  Only objects whose class is `Function` are considered.
    pub fn find_function(&mut self, class: ObjPtr, name: &str) -> Option<FunctionInfo> {
        if let Some(functions) = self.function_cache.get(&class.raw()) {
            if let Some(function) = functions.get(name) {
                return Some(function.clone());
            }
        }
        let layouts = self.layouts?;
        let wanted = self.names.source().find_name(name)?;
        let function_class = self.names.source().find_name("Function")?;
        let mem = self.array.memory();

        let mut current = Some(class);
        let mut seen_classes = HashSet::new();
        while let Some(struct_obj) = current {
            if !seen_classes.insert(struct_obj.raw()) {
                break;
            }
            let mut node = struct_obj
                .raw()
                .checked_add(layouts.ustruct.children as usize)
                .and_then(|addr| read_ptr(mem, addr))
                .unwrap_or(0);
            let mut seen_nodes = HashSet::new();
            while node != 0 && seen_nodes.insert(node) {
                let object = ObjPtr::from_raw(node);
                let is_function = self
                    .array
                    .class_ptr(object)
                    .and_then(|class| self.array.name_key(class))
                    == Some(function_class);
                if is_function && self.array.name_key(object) == Some(wanted) {
                    let function = self.function_at(node);
                    if let Some(function) = &function {
                        self.function_cache
                            .entry(class.raw())
                            .or_default()
                            .insert(name.to_string(), function.clone());
                    }
                    return function;
                }
                node = match node
                    .checked_add(layouts.ufield.next as usize)
                    .and_then(|addr| read_ptr(mem, addr))
                {
                    Some(next) => next,
                    None => break,
                };
            }
            current = self
                .read_ptr_at(struct_obj, layouts.ustruct.super_struct)
                .filter(|value| *value != 0)
                .map(ObjPtr::from_raw);
        }
        None
    }

    /// Read a property value from `object`.
    pub fn read_value(&mut self, object: ObjPtr, property: &Property) -> Value {
        let Some(base) = object.raw().checked_add(property.offset as usize) else {
            return Value::Unsupported {
                kind: property.kind.to_string(),
            };
        };
        self.read_at(base, property, 0)
    }

    fn read_at(&mut self, base: usize, property: &Property, depth: usize) -> Value {
        if depth > MAX_VALUE_DEPTH {
            return Value::Unsupported {
                kind: "depth-limit".to_string(),
            };
        }
        let Some(layouts) = self.layouts else {
            return Value::Unsupported {
                kind: property.kind.to_string(),
            };
        };
        let mem = self.array.memory();
        let unsupported = || Value::Unsupported {
            kind: property.kind.to_string(),
        };

        match property.kind {
            PropertyKind::Bool => {
                let Some(mask) = property.bool_mask else {
                    return unsupported();
                };
                let Some(byte) = base
                    .checked_add(mask.byte_offset as usize)
                    .and_then(|addr| read_u8(mem, addr))
                else {
                    return unsupported();
                };
                Value::Bool(byte & mask.byte_mask != 0)
            }
            PropertyKind::Int8 => read_u8(mem, base)
                .map(|value| Value::Int8(value as i8))
                .unwrap_or_else(unsupported),
            PropertyKind::Int16 => read_u16(mem, base)
                .map(|value| Value::Int16(value as i16))
                .unwrap_or_else(unsupported),
            PropertyKind::Int32 => read_u32(mem, base)
                .map(|value| Value::Int32(value as i32))
                .unwrap_or_else(unsupported),
            PropertyKind::Int64 => read_u64(mem, base)
                .map(|value| Value::Int64(value as i64))
                .unwrap_or_else(unsupported),
            PropertyKind::UInt16 => read_u16(mem, base)
                .map(Value::UInt16)
                .unwrap_or_else(unsupported),
            PropertyKind::UInt32 => read_u32(mem, base)
                .map(Value::UInt32)
                .unwrap_or_else(unsupported),
            PropertyKind::UInt64 => read_u64(mem, base)
                .map(Value::UInt64)
                .unwrap_or_else(unsupported),
            PropertyKind::Float => read_u32(mem, base)
                .map(|value| Value::Float(f32::from_bits(value)))
                .unwrap_or_else(unsupported),
            PropertyKind::Double => read_u64(mem, base)
                .map(|value| Value::Double(f64::from_bits(value)))
                .unwrap_or_else(unsupported),
            PropertyKind::Byte => read_u8(mem, base)
                .map(Value::Byte)
                .unwrap_or_else(unsupported),
            PropertyKind::Enum => read_u8(mem, base)
                .map(Value::Enum)
                .unwrap_or_else(unsupported),
            PropertyKind::Name => self
                .fname_at(base)
                .map(Value::Name)
                .unwrap_or_else(unsupported),
            PropertyKind::Str => self.read_fstring(base).unwrap_or_else(unsupported),
            PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
                let Some(address) = read_ptr(mem, base) else {
                    return unsupported();
                };
                if address == 0 {
                    return Value::Object {
                        address: 0,
                        class_name: None,
                        name: None,
                    };
                }
                let object = ObjPtr::from_raw(address);
                let class_name = self
                    .array
                    .class_ptr(object)
                    .and_then(|class| self.name(class));
                let name = self.name(object);
                Value::Object {
                    address,
                    class_name,
                    name,
                }
            }
            PropertyKind::Struct => {
                let offset = layouts.fproperty.struct_property_struct;
                if offset == 0 {
                    return unsupported();
                }
                let Some(target) = property
                    .address
                    .checked_add(offset as usize)
                    .and_then(|addr| read_ptr(mem, addr))
                else {
                    return unsupported();
                };
                if target == 0 {
                    return unsupported();
                }
                let nested = self.properties(ObjPtr::from_raw(target));
                let mut fields = BTreeMap::new();
                for child in nested {
                    let Some(child_base) = base.checked_add(child.offset as usize) else {
                        continue;
                    };
                    let value = self.read_at(child_base, &child, depth + 1);
                    fields.insert(child.name, value);
                }
                Value::Struct(fields)
            }
            PropertyKind::Array => {
                let Some(data) = read_ptr(mem, base) else {
                    return unsupported();
                };
                let Some(len) = read_u32(mem, base.checked_add(8).unwrap_or(0)) else {
                    return unsupported();
                };
                if data == 0 || len == 0 {
                    return Value::Array {
                        len: 0,
                        elements: Vec::new(),
                    };
                }
                if len > 1_000_000 {
                    return unsupported();
                }
                let inner_offset = layouts.fproperty.array_inner;
                let Some(inner_address) = (inner_offset != 0)
                    .then(|| {
                        property
                            .address
                            .checked_add(inner_offset as usize)
                            .and_then(|addr| read_ptr(mem, addr))
                    })
                    .flatten()
                else {
                    return unsupported();
                };
                let Some(inner) = self.property_at(inner_address) else {
                    return unsupported();
                };
                if inner.element_size <= 0 {
                    return unsupported();
                }
                let count = (len as usize).min(MAX_ARRAY_ELEMENTS);
                let mut elements = Vec::with_capacity(count);
                for index in 0..count {
                    // Element storage is contiguous: inner offsets are relative
                    // to the element and are always zero in practice.
                    let Some(element) =
                        data.checked_add(index.saturating_mul(inner.element_size as usize))
                    else {
                        break;
                    };
                    elements.push(self.read_at(element, &inner, depth + 1));
                }
                Value::Array { len, elements }
            }
            PropertyKind::SoftObject => {
                crate::soft::read(mem, base, |index, number| self.names.name(index, number))
                    .map(Value::SoftObject)
                    .unwrap_or_else(unsupported)
            }
            PropertyKind::Text
            | PropertyKind::Map
            | PropertyKind::Set
            | PropertyKind::Delegate
            | PropertyKind::MulticastDelegate
            | PropertyKind::SparseDelegate
            | PropertyKind::Other(_) => unsupported(),
        }
    }

    fn read_fstring(&mut self, base: usize) -> Option<Value> {
        let mem = self.array.memory();
        let data = read_ptr(mem, base)?;
        let num = read_u32(mem, base.checked_add(8)?)? as i32;
        if data == 0 || num <= 0 {
            return Some(Value::Str(String::new()));
        }
        if num > 1_000_000 {
            return None;
        }
        let units = (num as usize) - 1;
        let mut bytes = vec![0u8; units.checked_mul(2)?];
        if !mem.read_into(data, &mut bytes) {
            return None;
        }
        let mut wide = Vec::with_capacity(units);
        for pair in bytes.as_chunks::<2>().0 {
            wide.push(u16::from_le_bytes([pair[0], pair[1]]));
        }
        if let Some(end) = wide.iter().position(|unit| *unit == 0) {
            wide.truncate(end);
        }
        Some(Value::Str(String::from_utf16_lossy(&wide)))
    }
}

fn read_u8(mem: &dyn Memory, addr: usize) -> Option<u8> {
    read_array::<1>(mem, addr).map(|bytes| bytes[0])
}

/// Does an object's own name identify it as a class object?
///
/// UE class objects are named after the class (`WB_Title_C`) and their own
/// class is `Class`, `BlueprintGeneratedClass`, `WidgetBlueprintGeneratedClass`,
/// ...  Every meta class name ends in `Class`, while a live instance's
/// `ClassPrivate` name is its generated class (`WB_Title_C`) and does not.
fn is_class_object_name(name: &str) -> bool {
    name.ends_with("Class")
}

/// Normalise one `UEnum::Names` key: strip an optional `Enum::` prefix and
/// reject names that cannot be a C++ enumerator.
fn enum_entry_name(raw: &str) -> Option<String> {
    let short = raw.rsplit("::").next().unwrap_or(raw);
    let mut chars = short.chars();
    let first = chars.next()?;
    if !(first.is_ascii_alphabetic() || first == '_') {
        return None;
    }
    if !chars.all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return None;
    }
    Some(short.to_string())
}
