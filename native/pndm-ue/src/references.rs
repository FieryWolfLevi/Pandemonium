//! Live object-reference discovery and rewriting (M6b).
//!
//! [`Reflection::find_referencers`] and [`Reflection::replace_references`]
//! walk every live object in `GUObjectArray` and inspect its reflected
//! properties for `ObjectProperty`, `ClassProperty` and `WeakObjectProperty`
//! values that point at one particular object.
//!
//! The walk recurses through:
//!
//! * nested `StructProperty` fields,
//! * `TArray` elements (including static `ArrayDim` properties),
//! * `TMap` **values** (keys are left alone; `TSet` elements are never
//!   touched, because changing a set element would corrupt its hash).
//!
//! It never edits the `old`/`new` objects themselves and, unless
//! [`ReferenceOptions::include_defaults`] is set, skips class defaults and
//! archetypes.  Objects marked as garbage/destroyed (`RF_BeginDestroyed`,
//! `RF_FinishDestroyed`, `RF_MirroredGarbage`) are skipped as well.
//!
//! Every write goes through [`write_property_value_with_layout`], the same
//! helper the Lua property writer uses.  The walk is bounded by a result
//! `max` and by fixed per-container limits, and it runs on the game thread
//! only (the caller owns that rule; this module never touches anything but
//! [`Memory`]).
//!
//! [`import_texture`] wraps `KismetRenderingLibrary.ImportFileAsTexture2D`
//! (through the existing `ProcessEvent` marshaller) and roots the resulting
//! `UTexture2D` with `RF_MarkAsRootSet`.

use pndm_scan::layout::{read_ptr, read_u32, Memory};

use crate::call::{call_function, EngineOps};
use crate::maps::{allocated_slots_with_header, read_header, slot_address};
use crate::names::NameSource;
use crate::objects::{flags_mark_garbage, ObjPtr};
use crate::properties::{Property, PropertyKind, Value};
use crate::reflect::Reflection;
use crate::write::write_property_value_with_layout;

/// Maximum nesting of structs/arrays/maps inside one property value.
pub const MAX_REFERENCE_DEPTH: usize = 32;

/// Default cap on matches when a caller passes `max = 0`.
pub const DEFAULT_MAX_REFERENCERS: usize = 10_000;

/// Hard cap for `ReferenceOptions::max` (a malicious/buggy caller cannot ask
/// for an unbounded rollback list).
pub const MAX_REFERENCERS: usize = 1_000_000;

/// Safety cap for one array/map walk.
pub const MAX_CONTAINER_ELEMENTS: usize = 1_000_000;

/// Options for [`Reflection::replace_references`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ReferenceOptions {
    /// Class names to scan (empty means every class).  The object's class and
    /// its super classes are matched.
    pub class_filter: Vec<String>,
    /// Find and report matches without writing anything.
    pub dry_run: bool,
    /// Maximum number of matches; `0` means [`DEFAULT_MAX_REFERENCERS`].
    pub max: usize,
    /// Also scan class default objects and archetypes.
    pub include_defaults: bool,
    /// Keep a rollback list in [`ReplaceReport::changes`].
    pub record: bool,
}

impl ReferenceOptions {
    /// Effective match limit.
    pub fn limit(&self) -> usize {
        if self.max == 0 {
            DEFAULT_MAX_REFERENCERS
        } else {
            self.max.min(MAX_REFERENCERS)
        }
    }
}

/// One object property that points at the searched object.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReferenceMatch {
    /// Address of the object that owns the property.
    pub object: usize,
    /// Dotted path inside that object, for example `"Icon"`,
    /// `"Skin.Icon"` or `"Icons[2]"`.  Map values use `"Map[#slot]"`.
    pub property: String,
}

/// One rewrite that can be undone with
/// [`Reflection::restore_references`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReferenceChange {
    /// Address of the object that owns the property.
    pub object: usize,
    /// Dotted path inside that object (the same shape as
    /// [`ReferenceMatch::property`]).
    pub property: String,
    /// Pointer value before the rewrite.
    pub old: usize,
    /// Pointer value after the rewrite.
    pub new: usize,
}

/// Result of [`Reflection::replace_references`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ReplaceReport {
    /// Number of properties that matched (and were rewritten unless
    /// `dry_run` was set).
    pub count: usize,
    /// Rollback list; only populated when `record` was requested.
    pub changes: Vec<ReferenceChange>,
    /// `true` when `max` stopped the walk before every object was visited.
    pub truncated: bool,
}

/// Internal outcome of one walk.
struct WalkOutcome {
    matches: Vec<ReferenceMatch>,
    changes: Vec<ReferenceChange>,
    truncated: bool,
    error: Option<String>,
}

/// One indexed accessor in a property path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PathIndex {
    /// Dynamic array element or static `ArrayDim` element.
    Array(u32),
    /// `TMap` value addressed by its sparse slot index.
    MapSlot(u32),
}

/// One dotted component of a property path.
#[derive(Debug, Clone, PartialEq, Eq)]
struct PathSegment {
    name: String,
    indexes: Vec<PathIndex>,
}

/// Parse `"Data.Icons[2].Tex"` / `"Map[#3]"` into its segments.
fn parse_reference_path(path: &str) -> Option<Vec<PathSegment>> {
    let bytes = path.as_bytes();
    let mut position = 0usize;
    let mut segments = Vec::new();
    while position < bytes.len() {
        let name_start = position;
        while position < bytes.len() && bytes[position] != b'.' && bytes[position] != b'[' {
            position += 1;
        }
        if name_start == position {
            return None;
        }
        let name = path.get(name_start..position)?.to_string();

        let mut indexes = Vec::new();
        while position < bytes.len() && bytes[position] == b'[' {
            position += 1;
            let map_slot = bytes.get(position) == Some(&b'#');
            if map_slot {
                position += 1;
            }
            let number_start = position;
            while position < bytes.len() && bytes[position].is_ascii_digit() {
                position += 1;
            }
            if number_start == position || bytes.get(position) != Some(&b']') {
                return None;
            }
            let value = path.get(number_start..position)?.parse::<u32>().ok()?;
            position += 1;
            indexes.push(if map_slot {
                PathIndex::MapSlot(value)
            } else {
                PathIndex::Array(value)
            });
        }
        segments.push(PathSegment { name, indexes });
        if position < bytes.len() {
            if bytes[position] != b'.' {
                return None;
            }
            position += 1;
            if position == bytes.len() {
                return None;
            }
        }
    }
    (!segments.is_empty()).then_some(segments)
}

/// One bounded reference walk.
struct Walker<'a, 'm, M: Memory, S: NameSource> {
    reflection: &'a mut Reflection<'m, M, S>,
    ops: Option<&'a dyn EngineOps>,
    target: usize,
    replacement: Option<usize>,
    options: ReferenceOptions,
    matches: Vec<ReferenceMatch>,
    changes: Vec<ReferenceChange>,
    remaining: usize,
    truncated: bool,
    error: Option<String>,
}

impl<'a, 'm, M: Memory, S: NameSource> Walker<'a, 'm, M, S> {
    fn should_stop(&self) -> bool {
        self.remaining == 0 || self.error.is_some()
    }

    fn into_outcome(self) -> WalkOutcome {
        WalkOutcome {
            matches: self.matches,
            changes: self.changes,
            truncated: self.truncated,
            error: self.error,
        }
    }

    fn walk_object(&mut self, object: ObjPtr) {
        if self.should_stop() {
            return;
        }
        let raw = object.raw();
        if raw == 0 || raw == self.target || self.replacement == Some(raw) {
            return;
        }
        let Some(flags) = self.reflection.array().flags(object) else {
            return;
        };
        if flags_mark_garbage(flags) {
            return;
        }
        if !self.options.include_defaults && self.reflection.is_template_object(object) {
            return;
        }
        if !self.class_matches(object) {
            return;
        }
        let Some(class) = self.reflection.class(object) else {
            return;
        };
        let properties = self.reflection.properties(class);
        self.walk_properties(raw, raw, &properties, "", 0);
    }

    fn class_matches(&mut self, object: ObjPtr) -> bool {
        if self.options.class_filter.is_empty() {
            return true;
        }
        let mut current = self.reflection.class(object);
        for _ in 0..64 {
            let Some(class) = current else {
                return false;
            };
            if let Some(name) = self.reflection.name(class) {
                if self
                    .options
                    .class_filter
                    .iter()
                    .any(|filter| filter.eq_ignore_ascii_case(&name))
                {
                    return true;
                }
            }
            // Walk `UStruct::SuperStruct`, not `ClassPrivate`: the latter is the
            // meta class (`BlueprintGeneratedClass`, `Class`, ...) and would
            // never find a base game class.
            current = self.reflection.super_struct(class);
        }
        false
    }

    fn walk_properties(
        &mut self,
        owner: usize,
        base: usize,
        properties: &[Property],
        prefix: &str,
        depth: usize,
    ) {
        for property in properties {
            if self.should_stop() {
                return;
            }
            let dims = property.array_dim.max(1) as usize;
            let stride = property.element_size.max(0) as usize;
            for index in 0..dims {
                if self.should_stop() {
                    return;
                }
                let Some(offset) =
                    (property.offset as usize).checked_add(index.saturating_mul(stride))
                else {
                    continue;
                };
                let Some(address) = base.checked_add(offset) else {
                    continue;
                };
                let path = if dims == 1 {
                    format!("{prefix}{}", property.name)
                } else {
                    format!("{prefix}{}[{index}]", property.name)
                };
                self.walk_value(owner, address, property, &path, depth);
            }
        }
    }

    fn walk_value(
        &mut self,
        owner: usize,
        base: usize,
        property: &Property,
        path: &str,
        depth: usize,
    ) {
        if self.should_stop() || depth > MAX_REFERENCE_DEPTH {
            return;
        }
        match property.kind {
            PropertyKind::Object | PropertyKind::Class | PropertyKind::WeakObject => {
                let Some(value) = self.reflection.read_reference_at(base, property) else {
                    return;
                };
                if value == self.target {
                    self.hit(owner, path, base, property);
                }
            }
            PropertyKind::Struct => {
                let Some(struct_type) = self.struct_type(property) else {
                    return;
                };
                let children = self.reflection.properties(ObjPtr::from_raw(struct_type));
                let prefix = format!("{path}.");
                self.walk_properties(owner, base, &children, &prefix, depth + 1);
            }
            PropertyKind::Array => {
                let Some(inner) = self.array_inner(property) else {
                    return;
                };
                let size = inner.element_size.max(0) as usize;
                if size == 0 {
                    return;
                }
                let memory = self.reflection.array().memory();
                let Some(data) = read_ptr(memory, base) else {
                    return;
                };
                let Some(len) = read_u32(memory, base.saturating_add(8)) else {
                    return;
                };
                let count = (len as usize).min(MAX_CONTAINER_ELEMENTS);
                for index in 0..count {
                    if self.should_stop() {
                        return;
                    }
                    let Some(element) = data.checked_add(index.saturating_mul(size)) else {
                        return;
                    };
                    let element_path = format!("{path}[{index}]");
                    self.walk_value(owner, element, &inner, &element_path, depth + 1);
                }
            }
            PropertyKind::Map => {
                let Ok(layout) = self.reflection.map_property_layout(property) else {
                    return;
                };
                let slot_size = layout.layout.set_layout.size.max(0) as usize;
                if slot_size == 0 {
                    return;
                }
                let memory = self.reflection.array().memory();
                let Ok(header) = read_header(memory, base) else {
                    return;
                };
                // `allocated_slots_with_header` reserves `live_len`; refuse a
                // corrupted/absurd count before allocating anything.
                if header.num as usize > MAX_CONTAINER_ELEMENTS {
                    return;
                }
                let Ok(slots) = allocated_slots_with_header(memory, &header) else {
                    return;
                };
                for slot in slots.into_iter().take(MAX_CONTAINER_ELEMENTS) {
                    if self.should_stop() {
                        return;
                    }
                    let Ok(address) = slot_address(&header, slot_size, slot) else {
                        continue;
                    };
                    let Some(value_address) =
                        address.checked_add(layout.layout.value_offset.max(0) as usize)
                    else {
                        continue;
                    };
                    let value_path = format!("{path}[#{slot}]");
                    self.walk_value(owner, value_address, &layout.value, &value_path, depth + 1);
                }
            }
            _ => {}
        }
    }

    fn hit(&mut self, owner: usize, path: &str, address: usize, property: &Property) {
        if self.remaining == 0 {
            self.truncated = true;
            return;
        }
        if let Some(new) = self.replacement {
            if !self.options.dry_run {
                if let Err(error) = self.write_reference(address, property, new) {
                    self.error = Some(format!("{path}: {error}"));
                    return;
                }
            }
            if self.options.record {
                self.changes.push(ReferenceChange {
                    object: owner,
                    property: path.to_string(),
                    old: self.target,
                    new,
                });
            }
        }
        self.matches.push(ReferenceMatch {
            object: owner,
            property: path.to_string(),
        });
        self.remaining -= 1;
        if self.remaining == 0 {
            self.truncated = true;
        }
    }

    fn write_reference(
        &self,
        address: usize,
        property: &Property,
        new: usize,
    ) -> Result<(), String> {
        let ops = self
            .ops
            .ok_or_else(|| "no engine operations are available for this write".to_string())?;
        self.reflection
            .write_reference_at(address, property, ObjPtr::from_raw(new), ops)
    }

    fn struct_type(&self, property: &Property) -> Option<usize> {
        let layouts = self.reflection.layouts()?;
        let offset = layouts.fproperty.struct_property_struct as usize;
        if offset == 0 {
            return None;
        }
        let address = property.address.checked_add(offset)?;
        read_ptr(self.reflection.array().memory(), address).filter(|value| *value != 0)
    }

    fn array_inner(&mut self, property: &Property) -> Option<Property> {
        let layouts = self.reflection.layouts()?;
        let offset = layouts.fproperty.array_inner as usize;
        if offset == 0 {
            return None;
        }
        let inner = property
            .address
            .checked_add(offset)
            .and_then(|address| read_ptr(self.reflection.array().memory(), address))
            .filter(|value| *value != 0)?;
        self.reflection.property_at(inner)
    }
}

impl<'m, M: Memory, S: NameSource> Reflection<'m, M, S> {
    /// Every live object property that points at `target`, up to `max`
    /// entries (`0` means [`DEFAULT_MAX_REFERENCERS`]).
    pub fn find_referencers(&mut self, target: ObjPtr, max: usize) -> Vec<ReferenceMatch> {
        let options = ReferenceOptions {
            max,
            ..ReferenceOptions::default()
        };
        self.walk_references(target, None, &options, None).matches
    }

    /// Rewrite every live object property that points at `old` so it points at
    /// `new`.
    ///
    /// `old` and `new` themselves are never modified.  With
    /// [`ReferenceOptions::record`] the returned rollback list can be handed to
    /// [`Reflection::restore_references`].
    pub fn replace_references(
        &mut self,
        old: ObjPtr,
        new: ObjPtr,
        options: &ReferenceOptions,
        ops: &dyn EngineOps,
    ) -> Result<ReplaceReport, String> {
        if old.is_null() || new.is_null() {
            return Err("ReplaceReferences needs two non-null objects".to_string());
        }
        let outcome = self.walk_references(old, Some(new), options, Some(ops));
        if let Some(error) = outcome.error {
            return Err(error);
        }
        Ok(ReplaceReport {
            count: outcome.matches.len(),
            changes: outcome.changes,
            truncated: outcome.truncated,
        })
    }

    /// Undo a rollback list produced by [`Reflection::replace_references`].
    ///
    /// Entries whose object or property no longer exists are skipped; the
    /// return value is the number of properties actually restored.
    pub fn restore_references(
        &mut self,
        changes: &[ReferenceChange],
        ops: &dyn EngineOps,
    ) -> usize {
        if self.layouts().is_none() {
            return 0;
        }
        let mut restored = 0usize;
        for change in changes {
            if change.object == 0 || change.old == 0 {
                continue;
            }
            // Never restore a pointer to an object that has since been freed.
            let old = ObjPtr::from_raw(change.old);
            let Some(index) = self.array().internal_index(old) else {
                continue;
            };
            if self.array().get(index) != Some(old) {
                continue;
            }
            let Some((address, property)) =
                self.reference_slot(ObjPtr::from_raw(change.object), change.property.as_str())
            else {
                continue;
            };
            let mut property = property;
            property.array_dim = 1;
            if self
                .write_reference_at(address, &property, ObjPtr::from_raw(change.old), ops)
                .is_ok()
            {
                restored += 1;
            }
        }
        restored
    }

    /// Read an object/class/weak-object property at `address`.
    ///
    /// A weak property stores an `FWeakObjectPtr` (`ObjectIndex`,
    /// `ObjectSerialNumber`), not a raw pointer; it is resolved through the
    /// object array so a slot reused by another object is rejected.
    fn read_reference_at(&self, address: usize, property: &Property) -> Option<usize> {
        let memory = self.array().memory();
        if property.kind != PropertyKind::WeakObject {
            return read_ptr(memory, address);
        }
        let index = read_u32(memory, address)?;
        if index == u32::MAX {
            return None;
        }
        let serial = read_u32(memory, address.checked_add(4)?)?;
        let object = self.array().get(index)?;
        match self.array().serial_number(index) {
            Some(current) if current != serial => None,
            _ => Some(object.raw()),
        }
    }

    /// Write an object/class/weak-object property at `address`.
    fn write_reference_at(
        &self,
        address: usize,
        property: &Property,
        value: ObjPtr,
        ops: &dyn EngineOps,
    ) -> Result<(), String> {
        let layouts = self
            .layouts()
            .ok_or_else(|| "layout calibration is missing".to_string())?;
        if property.kind == PropertyKind::WeakObject {
            let index = self
                .array()
                .internal_index(value)
                .ok_or_else(|| format!("{value} is not in the object array"))?;
            let serial = self.array().serial_number(index).unwrap_or(0);
            let memory = self.array().memory();
            if !memory.write_into(address, &index.to_le_bytes()) {
                return Err(format!(
                    "cannot write the weak object index at {address:#x}"
                ));
            }
            return memory
                .write_into(
                    address.checked_add(4).ok_or("weak address overflows")?,
                    &serial.to_le_bytes(),
                )
                .then_some(())
                .ok_or_else(|| format!("cannot write the weak object serial at {address:#x}"));
        }
        let mut property = property.clone();
        // A static `ArrayDim` property is written one element at a time.
        property.array_dim = 1;
        let value = Value::Object {
            address: value.raw(),
            class_name: None,
            name: None,
        };
        write_property_value_with_layout(
            self.array().memory(),
            ops,
            layouts,
            address,
            &property,
            &value,
        )
    }

    /// `UStruct::SuperStruct` of a class/struct object.
    fn super_struct(&self, object: ObjPtr) -> Option<ObjPtr> {
        let layouts = self.layouts()?;
        let offset = layouts.ustruct.super_struct as usize;
        if offset == 0 {
            return None;
        }
        let address = object.raw().checked_add(offset)?;
        read_ptr(self.array().memory(), address)
            .filter(|value| *value != 0)
            .map(ObjPtr::from_raw)
    }

    /// Resolve one path produced by the walker to its property storage.
    ///
    /// Path grammar: dotted property names with `[n]` for dynamic/static array
    /// elements and `[#n]` for `TMap` values.
    pub fn reference_slot(&mut self, object: ObjPtr, path: &str) -> Option<(usize, Property)> {
        if !self.is_live_object(object) {
            return None;
        }
        let class = self.class(object)?;
        let segments = parse_reference_path(path)?;
        let mut address = object.raw();
        let mut current: Option<Property> = None;
        for segment in segments.iter() {
            let mut property = match current.as_ref() {
                None => self.find_property(class, &segment.name)?,
                Some(parent) => {
                    if parent.kind != PropertyKind::Struct {
                        return None;
                    }
                    let struct_type = self.struct_type_of(parent)?;
                    let children = self.properties(ObjPtr::from_raw(struct_type));
                    children
                        .into_iter()
                        .find(|child| child.name == segment.name)?
                }
            };
            address = address.checked_add(property.offset as usize)?;
            // A static `ArrayDim` array of `TArray` has one static index
            // followed by the dynamic element index (`Prop[0][2]`).
            let mut static_array_pending =
                property.kind == PropertyKind::Array && property.array_dim > 1;
            for index in &segment.indexes {
                match *index {
                    PathIndex::Array(index) => {
                        if property.kind == PropertyKind::Array && static_array_pending {
                            static_array_pending = false;
                            let dim = property.array_dim.max(0) as usize;
                            if (index as usize) >= dim {
                                return None;
                            }
                            let stride = property.element_size.max(0) as usize;
                            address = address.checked_add((index as usize).checked_mul(stride)?)?;
                        } else if property.kind == PropertyKind::Array {
                            let inner = self.array_inner_of(&property)?;
                            let size = inner.element_size.max(0) as usize;
                            if size == 0 {
                                return None;
                            }
                            let memory = self.array().memory();
                            let data = read_ptr(memory, address)?;
                            let len = read_u32(memory, address.checked_add(8)?)?;
                            if index >= len {
                                return None;
                            }
                            address = data.checked_add((index as usize).checked_mul(size)?)?;
                            property = inner;
                        } else {
                            let dim = property.array_dim.max(0) as u32;
                            if index >= dim {
                                return None;
                            }
                            let stride = property.element_size.max(0) as usize;
                            address = address.checked_add((index as usize).checked_mul(stride)?)?;
                        }
                    }
                    PathIndex::MapSlot(index) => {
                        if property.kind != PropertyKind::Map {
                            return None;
                        }
                        let layout = self.map_property_layout(&property).ok()?;
                        let memory = self.array().memory();
                        let header = read_header(memory, address).ok()?;
                        if !header.is_allocated(memory, index) {
                            return None;
                        }
                        let slot = slot_address(
                            &header,
                            layout.layout.set_layout.size.max(0) as usize,
                            index,
                        )
                        .ok()?;
                        address = slot.checked_add(layout.layout.value_offset.max(0) as usize)?;
                        property = layout.value;
                    }
                }
            }
            current = Some(property);
        }
        current.map(|property| (address, property))
    }

    /// Mark `object` as rooted in both `UObject::ObjectFlags`
    /// (`RF_MarkAsRootSet`) and its `FUObjectItem` internal GC flags
    /// (`EInternalObjectFlags::RootSet`).
    ///
    /// Used for engine-owned objects that have no other owner (for example an
    /// imported `UTexture2D`), so the garbage collector keeps them alive across
    /// level transitions.
    pub fn add_to_root(&self, object: ObjPtr) -> Result<(), String> {
        use crate::delegates::RF_MARK_AS_ROOT_SET;
        let layouts = self
            .layouts()
            .ok_or_else(|| "layout calibration is missing".to_string())?;
        let address = object
            .raw()
            .checked_add(layouts.uobject.flags as usize)
            .ok_or_else(|| "object flags address overflows".to_string())?;
        let array = self.array();
        let memory = array.memory();
        let flags = read_u32(memory, address)
            .ok_or_else(|| "cannot read the object's ObjectFlags".to_string())?;
        if flags & RF_MARK_AS_ROOT_SET == 0 {
            memory
                .write_into(address, &(flags | RF_MARK_AS_ROOT_SET).to_le_bytes())
                .then_some(())
                .ok_or_else(|| "cannot write the object's ObjectFlags".to_string())?;
        }
        array.set_root_set(object)
    }

    fn is_live_object(&self, object: ObjPtr) -> bool {
        if object.is_null() {
            return false;
        }
        let array = self.array();
        let Some(index) = array.internal_index(object) else {
            return false;
        };
        array.get(index) == Some(object) && array.class_ptr(object).is_some()
    }

    fn struct_type_of(&self, property: &Property) -> Option<usize> {
        let layouts = self.layouts()?;
        let offset = layouts.fproperty.struct_property_struct as usize;
        if offset == 0 {
            return None;
        }
        let address = property.address.checked_add(offset)?;
        read_ptr(self.array().memory(), address).filter(|value| *value != 0)
    }

    fn array_inner_of(&mut self, property: &Property) -> Option<Property> {
        let offset = self.layouts()?.fproperty.array_inner as usize;
        if offset == 0 {
            return None;
        }
        let inner = property
            .address
            .checked_add(offset)
            .and_then(|address| read_ptr(self.array().memory(), address))
            .filter(|value| *value != 0)?;
        self.property_at(inner)
    }

    fn walk_references(
        &mut self,
        target: ObjPtr,
        replacement: Option<ObjPtr>,
        options: &ReferenceOptions,
        ops: Option<&dyn EngineOps>,
    ) -> WalkOutcome {
        let mut walker = Walker {
            reflection: self,
            ops,
            target: target.raw(),
            replacement: replacement.map(|object| object.raw()),
            options: options.clone(),
            matches: Vec::new(),
            changes: Vec::new(),
            remaining: options.limit(),
            truncated: false,
            error: None,
        };
        let count = walker.reflection.count();
        for index in 0..count {
            if walker.should_stop() {
                break;
            }
            let Some(object) = walker.reflection.get(index) else {
                continue;
            };
            walker.walk_object(object);
        }
        walker.into_outcome()
    }
}

/// Import `filename` (an absolute PNG/JPG/BMP/TGA path) as a `UTexture2D`.
///
/// Calls `KismetRenderingLibrary.ImportFileAsTexture2D(WorldContext, Filename)`
/// through its CDO and marks the result as rooted (`RF_MarkAsRootSet`) so the
/// garbage collector cannot collect a texture that only Lua keeps alive.
///
/// `WorldContext` is the first live `PlayerController`, `GameInstance` or
/// `World` (subclasses included); the engine only uses it to resolve the world
/// for the import.  This runs `ProcessEvent` and must be called on the game
/// thread.
pub fn import_texture<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    ops: &dyn EngineOps,
    filename: &str,
) -> Result<ObjPtr, String> {
    const CDO: &str = "/Script/Engine.Default__KismetRenderingLibrary";
    const FUNCTION: &str = "ImportFileAsTexture2D";
    if filename.is_empty() {
        return Err("ImportTexture: no file name".to_string());
    }
    let cdo = reflection
        .find_object_by_path(CDO)
        .ok_or_else(|| format!("ImportTexture: {CDO} was not found"))?;
    let class = reflection
        .class(cdo)
        .ok_or_else(|| "ImportTexture: the KismetRenderingLibrary CDO has no class".to_string())?;
    let function = reflection
        .find_function(class, FUNCTION)
        .ok_or_else(|| format!("ImportTexture: KismetRenderingLibrary.{FUNCTION} was not found"))?;
    let world = world_context(reflection).ok_or_else(|| {
        "ImportTexture: no PlayerController, GameInstance or World is loaded".to_string()
    })?;
    let layouts = reflection
        .layouts()
        .copied()
        .ok_or_else(|| "ImportTexture: layout calibration is missing".to_string())?;

    let texture = {
        let memory = reflection.array().memory();
        let values = call_function(
            &layouts,
            memory,
            ops,
            cdo.raw(),
            function.address,
            &[
                Value::Object {
                    address: world.raw(),
                    class_name: None,
                    name: None,
                },
                Value::Str(filename.to_string()),
            ],
        )
        .map_err(|error| format!("ImportTexture: {FUNCTION} failed: {error}"))?;
        match values.return_value {
            Some(Value::Object { address, .. }) if address != 0 => address,
            _ => {
                return Err(format!(
                    "ImportTexture: {FUNCTION} returned no texture for {filename}"
                ))
            }
        }
    };

    let texture = ObjPtr::from_raw(texture);
    if reflection.class(texture).is_none() {
        return Err(format!(
            "ImportTexture: {FUNCTION} returned {texture}, which is not a live object"
        ));
    }
    reflection.add_to_root(texture)?;
    Ok(texture)
}

/// Vtable slot index of `UObject::PostLoad` (`+0x98`) in UE 5.8 Shipping.
const POST_LOAD_VTABLE_SLOT: usize = 19;

/// Resolve `ULocalizeTextData::RegisterLocalizeTexts` from the object's
/// `PostLoad` vtable thunk (`+0x98`).
///
/// Matches the exact Shipping thunk:
/// `push rbx; sub rsp, 0x20; mov rbx, rcx; call rel32;`
/// `mov rcx, rbx; add rsp, 0x20; pop rbx; jmp rel32`
/// (with optional `0x40` REX prefix on `push rbx`).
pub fn resolve_localize_register_fn(
    memory: &dyn Memory,
    object: ObjPtr,
) -> Result<usize, String> {
    let vtable = read_ptr(memory, object.raw())
        .filter(|&p| p != 0)
        .ok_or_else(|| "RefreshLocalizeTextData: cannot read object vtable".to_string())?;
    let slot_addr = vtable
        .checked_add(POST_LOAD_VTABLE_SLOT * 8)
        .ok_or_else(|| "RefreshLocalizeTextData: vtable slot overflow".to_string())?;
    let post_load = read_ptr(memory, slot_addr)
        .filter(|&p| p != 0)
        .ok_or_else(|| "RefreshLocalizeTextData: cannot read PostLoad slot".to_string())?;
    let mut code = [0u8; 32];
    if !memory.read_into(post_load, &mut code) {
        return Err("RefreshLocalizeTextData: cannot read PostLoad thunk".to_string());
    }
    let off = usize::from(code[0] == 0x40);
    let need = off + 26;
    if need > code.len() {
        return Err("RefreshLocalizeTextData: PostLoad thunk too short".to_string());
    }
    let b = &code[off..];
    let ok = b[0] == 0x53 // push rbx
        && b[1..5] == [0x48, 0x83, 0xec, 0x20] // sub rsp, 0x20
        && b[5..8] == [0x48, 0x8b, 0xd9] // mov rbx, rcx
        && b[8] == 0xe8 // call rel32 (Super::PostLoad)
        && b[13..16] == [0x48, 0x8b, 0xcb] // mov rcx, rbx
        && b[16..20] == [0x48, 0x83, 0xc4, 0x20] // add rsp, 0x20
        && b[20] == 0x5b // pop rbx
        && b[21] == 0xe9; // jmp rel32 (RegisterLocalizeTexts)
    if !ok {
        return Err("RefreshLocalizeTextData: unexpected PostLoad thunk bytes".to_string());
    }
    let rel = i32::from_le_bytes([b[22], b[23], b[24], b[25]]);
    let jmp_addr = post_load
        .checked_add(off + 21)
        .ok_or_else(|| "RefreshLocalizeTextData: thunk address overflow".to_string())?;
    let target = jmp_addr
        .checked_add(5)
        .map(|next| next.wrapping_add(rel as isize as usize))
        .filter(|&t| t != 0)
        .ok_or_else(|| "RefreshLocalizeTextData: invalid jump target".to_string())?;
    let mut probe = [0u8; 16];
    if !memory.read_into(target, &mut probe) {
        return Err("RefreshLocalizeTextData: target function is not readable".to_string());
    }
    Ok(target)
}

fn is_localize_text_data<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    object: ObjPtr,
) -> bool {
    let mut class = reflection.class(object);
    for _ in 0..32 {
        let Some(current) = class else {
            break;
        };
        if reflection.name(current).as_deref() == Some("LocalizeTextData") {
            return true;
        }
        class = reflection.super_struct(current);
    }
    false
}

/// Re-register a live `LocalizeTextData` asset into `FStringTableRegistry` and
/// `FTextLocalizationManager` (`PolyglotTextSource` + live display table +
/// `DirtyTextRevision()`). Game thread only.
pub fn refresh_localize_text_data<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
    ops: &dyn EngineOps,
    object: ObjPtr,
) -> Result<(), String> {
    if !reflection.is_live_object(object) {
        return Err("RefreshLocalizeTextData: object is not live".to_string());
    }
    if !is_localize_text_data(reflection, object) {
        let name = reflection
            .class_name(object)
            .unwrap_or_else(|| "?".to_string());
        return Err(format!(
            "RefreshLocalizeTextData: expected LocalizeTextData, got {name}"
        ));
    }
    let target = resolve_localize_register_fn(reflection.array().memory(), object)?;
    if !ops.is_readable(target, 16) {
        return Err("RefreshLocalizeTextData: target address is not readable".to_string());
    }
    let _diag = ops.enter_call("RefreshLocalizeTextData");
    ops.call_thiscall_void(target, object.raw())?;
    // Pin modified LocalizeTextData assets so UE GC does not unload and reload
    // them from disk across level transitions (e.g., Title -> Battle), which
    // would re-run vanilla PostLoad and overwrite custom translations.
    reflection.add_to_root(object)?;
    Ok(())
}

/// First live world-context object: a `PlayerController`, `GameInstance` or
/// `World` instance, including subclasses.  Template/CDO objects are skipped.
fn world_context<M: Memory, S: NameSource>(
    reflection: &mut Reflection<'_, M, S>,
) -> Option<ObjPtr> {
    const CONTEXT_CLASSES: [&str; 3] = ["PlayerController", "GameInstance", "World"];
    for name in CONTEXT_CLASSES {
        for object in reflection.find_all_of(name) {
            if !reflection.is_template_object(object) {
                return Some(object);
            }
        }
    }
    let count = reflection.count();
    for index in 0..count {
        let Some(object) = reflection.get(index) else {
            continue;
        };
        let flags = reflection.array().flags(object).unwrap_or(0);
        if flags_mark_garbage(flags) {
            continue;
        }
        let mut class = reflection.class(object);
        for _ in 0..64 {
            let Some(current) = class else {
                break;
            };
            if reflection
                .name(current)
                .as_deref()
                .is_some_and(|name| CONTEXT_CLASSES.contains(&name))
            {
                if !reflection.is_template_object(object) {
                    return Some(object);
                }
                break;
            }
            class = reflection.super_struct(current);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    use pndm_scan::layout::GUObjectArrayLayout;

    use crate::delegates::RF_MARK_AS_ROOT_SET;
    use crate::layout::{FPropertyLayout, Layouts};
    use crate::names::NameSource;
    use crate::objects::RF_CLASS_DEFAULT_OBJECT;
    use crate::properties::PropertyKind;
    use crate::CallStep;

    const GLOBAL: usize = 0x1000;
    const OBJECTS: usize = 0x2000;
    const CHUNK: usize = 0x3000;
    const HEAP_BASE: usize = 0x8_0000;

    struct FakeMemory(RefCell<Vec<u8>>);

    impl Memory for FakeMemory {
        fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
            let bytes = self.0.borrow();
            let Some(bytes) = bytes.get(addr..addr.saturating_add(buf.len())) else {
                return false;
            };
            buf.copy_from_slice(bytes);
            true
        }

        fn write_into(&self, addr: usize, buf: &[u8]) -> bool {
            let mut bytes = self.0.borrow_mut();
            let Some(bytes) = bytes.get_mut(addr..addr.saturating_add(buf.len())) else {
                return false;
            };
            bytes.copy_from_slice(buf);
            true
        }
    }

    struct FakeOps;

    impl EngineOps for FakeOps {
        fn find_name(&self, _name: &str) -> Option<(u32, u32)> {
            None
        }
        fn fname_to_string(&self, _index: u32, _number: u32) -> Option<String> {
            None
        }
        fn malloc(&self, _size: usize) -> Option<usize> {
            None
        }
        fn free(&self, _ptr: usize) {}
        fn process_event(&self, _object: usize, _function: usize, _parms: *mut u8) {}
        fn string_to_text(
            &self,
            _layouts: &Layouts,
            _memory: &dyn Memory,
            _text: &str,
        ) -> Option<Vec<u8>> {
            None
        }
        fn text_to_string(
            &self,
            _layouts: &Layouts,
            _memory: &dyn Memory,
            _text: &[u8],
        ) -> Option<String> {
            None
        }
        fn call_step(&self, _step: CallStep) {}
    }

    struct FakeNames(Vec<String>);

    impl NameSource for FakeNames {
        fn base_name(&self, comparison_index: u32) -> Option<String> {
            self.0.get(comparison_index as usize).cloned()
        }
    }

    struct World {
        memory: FakeMemory,
        names: Vec<String>,
        heap: usize,
        object_count: u32,
        field_classes: Vec<(String, usize)>,
    }

    impl World {
        fn new() -> Self {
            let mut world = Self {
                memory: FakeMemory(RefCell::new(vec![0u8; 0x20_0000])),
                names: vec![String::new(), "None".to_string()],
                heap: HEAP_BASE,
                object_count: 0,
                field_classes: Vec::new(),
            };
            world.put_u64(GLOBAL, OBJECTS as u64);
            world.put_u64(OBJECTS, CHUNK as u64);
            world
        }

        fn allocate(&mut self, size: usize) -> usize {
            let address = self.heap;
            self.heap += (size + 15) & !15;
            assert!(self.heap < 0x20_0000, "fake world is full");
            address
        }

        fn put_u32(&mut self, address: usize, value: u32) {
            let bytes = value.to_le_bytes();
            self.memory.0.borrow_mut()[address..address + 4].copy_from_slice(&bytes);
        }

        fn put_i32(&mut self, address: usize, value: i32) {
            self.put_u32(address, value as u32);
        }

        fn put_u64(&mut self, address: usize, value: u64) {
            let bytes = value.to_le_bytes();
            self.memory.0.borrow_mut()[address..address + 8].copy_from_slice(&bytes);
        }

        fn put_ptr(&mut self, address: usize, value: usize) {
            self.put_u64(address, value as u64);
        }

        fn name(&mut self, name: &str) -> u32 {
            if let Some(index) = self.names.iter().position(|entry| entry == name) {
                return index as u32;
            }
            self.names.push(name.to_string());
            (self.names.len() - 1) as u32
        }

        fn fname(&mut self, address: usize, name: &str) {
            let index = self.name(name);
            self.put_u32(address, index);
            self.put_u32(address + 4, 0);
        }

        fn field_class(&mut self, class_name: &str) -> usize {
            if let Some((_, address)) = self
                .field_classes
                .iter()
                .find(|(name, _)| name == class_name)
            {
                return *address;
            }
            let address = self.allocate(0x20);
            self.fname(address + 0x08, class_name);
            self.field_classes.push((class_name.to_string(), address));
            address
        }

        fn object(&mut self, name: &str, class: usize, outer: usize, flags: u32) -> usize {
            let address = self.allocate(0x100);
            let index = self.object_count;
            self.object_count += 1;
            self.put_u32(address + 0x08, flags);
            self.put_u32(address + 0x0c, index);
            self.put_ptr(address + 0x10, class);
            self.fname(address + 0x18, name);
            self.put_ptr(address + 0x20, outer);
            let item = CHUNK + index as usize * 0x18;
            self.put_ptr(item + 0x08, address);
            self.put_u32(item + 0x10, 1);
            self.put_u32(GLOBAL + 0x14, index + 1);
            address
        }

        /// A class object with its own meta-class so it looks like a live
        /// `UClass`.
        fn class(&mut self, name: &str) -> usize {
            let meta = self.object("Class", 0, 0, 0);

            self.object(name, meta, 0, 0)
        }

        /// Link properties in declaration order through `FField::Next`.
        fn property_chain(&mut self, owner: usize, properties: &[usize]) {
            for pair in properties.windows(2) {
                self.put_ptr(pair[0] + 0x18, pair[1]);
            }
            self.put_ptr(owner + 0x50, properties[0]);
        }

        fn property(
            &mut self,
            kind: &str,
            name: &str,
            offset: u32,
            element_size: i32,
            array_dim: i32,
        ) -> usize {
            let address = self.allocate(0x90);
            let class = self.field_class(kind);
            self.put_ptr(address + 0x08, class);
            self.put_ptr(address + 0x18, 0);
            self.fname(address + 0x20, name);
            self.put_i32(address + 0x30, array_dim);
            self.put_i32(address + 0x34, element_size);
            self.put_u32(address + 0x44, offset);
            address
        }

        fn struct_object(&mut self, name: &str, properties: &[usize]) -> usize {
            let class = self.class(name);
            self.property_chain(class, properties);
            class
        }

        fn layouts() -> Layouts {
            Layouts {
                fproperty: FPropertyLayout {
                    array_dim: 0x30,
                    element_size: 0x34,
                    property_flags: 0,
                    offset_internal: 0x44,
                    link_next: 0x18,
                    bool_field_size: 0,
                    bool_byte_offset: 0,
                    bool_byte_mask: 0,
                    bool_field_mask: 0,
                    struct_property_struct: 0x68,
                    array_inner: 0x68,
                },
                ..Layouts::default()
            }
        }

        fn gu_layout() -> GUObjectArrayLayout {
            GUObjectArrayLayout {
                objects_offset: 0,
                num_elements_offset: 0x14,
                max_elements_offset: 0x10,
                num_chunks_offset: 0x1c,
                max_chunks_offset: 0x18,
                item_size: 0x18,
                object_offset: 0x08,
                chunk_size: 0x1000,
            }
        }

        fn reflect(&self) -> Reflection<'_, FakeMemory, FakeNames> {
            Reflection::new(
                crate::objects::ObjectArray::new(&self.memory, GLOBAL, Self::gu_layout()),
                FakeNames(self.names.clone()),
            )
            .with_layouts(Self::layouts())
        }

        fn read_ptr_at(&self, address: usize) -> usize {
            let bytes = self.memory.0.borrow();
            u64::from_le_bytes(bytes[address..address + 8].try_into().unwrap()) as usize
        }

        fn read_u32_at(&self, address: usize) -> u32 {
            let bytes = self.memory.0.borrow();
            u32::from_le_bytes(bytes[address..address + 4].try_into().unwrap())
        }
    }

    /// Live referencer + target + a direct object property `Icon`.
    fn direct_world() -> (World, usize, usize, usize) {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let class = world.class("DrinkDataAsset");
        let icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(class, &[icon]);
        let referencer = world.object("DA_Hellmouth", class, 0, 0);
        world.put_ptr(referencer + 0x40, target);
        (world, referencer, target, replacement)
    }

    #[test]
    fn replaces_a_direct_object_property_and_records_it() {
        let (world, referencer, target, replacement) = direct_world();
        let mut reflection = world.reflect();
        let options = ReferenceOptions {
            record: true,
            ..ReferenceOptions::default()
        };
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &options,
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(report.changes.len(), 1);
        assert_eq!(report.changes[0].property, "Icon");
        assert_eq!(report.changes[0].object, referencer);
        assert_eq!(world.read_ptr_at(referencer + 0x40), replacement);
    }

    #[test]
    fn rewrites_nested_struct_fields() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let field = world.property("ObjectProperty", "Icon", 0x08, 8, 1);
        let skin = world.struct_object("SkinStruct", &[field]);
        let class = world.class("DrinkDataAsset");
        let value = world.property("StructProperty", "Skin", 0x40, 0x20, 1);
        world.put_ptr(value + 0x68, skin);
        world.property_chain(class, &[value]);
        let referencer = world.object("DA_Hellmouth", class, 0, 0);
        world.put_ptr(referencer + 0x40 + 0x08, target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions::default(),
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(referencer + 0x40 + 0x08), replacement);

        let matches = reflection.find_referencers(ObjPtr::from_raw(replacement), 10);
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].property, "Skin.Icon");
    }

    #[test]
    fn rewrites_array_elements() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let other = world.object("OtherIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let inner = world.property("ObjectProperty", "Inner", 0, 8, 1);
        let class = world.class("DrinkDataAsset");
        let array = world.property("ArrayProperty", "Icons", 0x40, 0x10, 1);
        world.put_ptr(array + 0x68, inner);
        world.property_chain(class, &[array]);
        let referencer = world.object("DA_Hellmouth", class, 0, 0);
        let data = world.allocate(0x40);
        world.put_ptr(data, target);
        world.put_ptr(data + 8, other);
        world.put_ptr(referencer + 0x40, data);
        world.put_u32(referencer + 0x40 + 8, 2);
        world.put_u32(referencer + 0x40 + 12, 4);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions::default(),
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(data), replacement);
        assert_eq!(world.read_ptr_at(data + 8), other);
    }

    #[test]
    fn rewrites_map_values_but_not_set_elements() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let key = world.property("NameProperty", "Key", 0, 8, 1);
        let value = world.property("ObjectProperty", "Value", 8, 8, 1);
        let class = world.class("DrinkDataAsset");
        let map = world.property("MapProperty", "Slots", 0x40, 0x50, 1);
        world.put_ptr(map + 0x68, key);
        world.put_ptr(map + 0x70, value);
        world.put_i32(map + 0x78, 8); // value offset
        world.put_i32(map + 0x7c, 16); // HashNextId
        world.put_i32(map + 0x80, 20); // HashIndex
        world.put_i32(map + 0x84, 24); // slot size
        let set = world.property("SetProperty", "Set", 0x90, 0x50, 1);
        world.put_ptr(set + 0x68, value);
        world.put_i32(set + 0x70, 8);
        world.put_i32(set + 0x74, 12);
        world.put_i32(set + 0x78, 16);
        world.property_chain(class, &[map, set]);

        // The slot buffers must be allocated before the referencer object so the
        // fake object's 0x100-byte body cannot overlap them.
        let slot = world.allocate(24);
        world.put_ptr(slot + 8, target);
        let set_slot = world.allocate(24);
        world.put_ptr(set_slot, target);

        let referencer = world.object("DA_Hellmouth", class, 0, 0);
        let storage = referencer + 0x40;
        world.put_ptr(storage, slot);
        world.put_u32(storage + 8, 1);
        world.put_u32(storage + 12, 1);
        world.put_u32(storage + 0x10, 1); // allocation bit for slot 0
        world.put_u32(storage + 0x28, 1);
        world.put_u32(storage + 0x2c, 128);

        let set_storage = referencer + 0x90;
        world.put_ptr(set_storage, set_slot);
        world.put_u32(set_storage + 8, 1);
        world.put_u32(set_storage + 12, 1);
        world.put_u32(set_storage + 0x10, 1);
        world.put_u32(set_storage + 0x28, 1);
        world.put_u32(set_storage + 0x2c, 128);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions {
                    record: true,
                    ..ReferenceOptions::default()
                },
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(report.changes[0].property, "Slots[#0]");
        assert_eq!(world.read_ptr_at(slot + 8), replacement);
        assert_eq!(world.read_ptr_at(set_slot), target);
    }

    /// `FindFirstOf` for scripts must return a live instance, never the `Default__` template
    /// (a subsystem's CDO has empty containers, so every cache write went into the void).
    #[test]
    fn instance_lookup_skips_class_default_objects() {
        let mut world = World::new();
        let class = world.class("PlayerProgressSubsystem");
        // The CDO is created first, so it is the first object of its class.
        let cdo = world.object("Default__PlayerProgressSubsystem", class, 0, RF_CLASS_DEFAULT_OBJECT);
        let live = world.object("PlayerProgressSubsystem_0", class, 0, 0);

        let mut reflection = world.reflect();
        assert_eq!(
            reflection.find_first_of("PlayerProgressSubsystem"),
            Some(ObjPtr::from_raw(cdo)),
            "the raw lookup still sees the template"
        );
        assert_eq!(
            reflection.find_first_instance_of("PlayerProgressSubsystem"),
            Some(ObjPtr::from_raw(live))
        );
        assert_eq!(
            reflection.find_all_instances_of("PlayerProgressSubsystem"),
            vec![ObjPtr::from_raw(live)]
        );
        assert_eq!(reflection.find_first_instance_of("NoSuchClass"), None);
    }

    #[test]
    fn skips_class_default_objects() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let class = world.class("DrinkDataAsset");
        let icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(class, &[icon]);
        let cdo = world.object("Default__DrinkDataAsset", class, 0, RF_CLASS_DEFAULT_OBJECT);
        world.put_ptr(cdo + 0x40, target);
        let live = world.object("DA_Hellmouth", class, 0, 0);
        world.put_ptr(live + 0x40, target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions::default(),
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(live + 0x40), replacement);
        assert_eq!(world.read_ptr_at(cdo + 0x40), target);

        let scenery = ReferenceOptions {
            include_defaults: true,
            ..ReferenceOptions::default()
        };
        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &scenery,
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(cdo + 0x40), replacement);
    }

    #[test]
    fn dry_run_and_max_are_respected() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let class = world.class("DrinkDataAsset");
        let icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        let other = world.property("ObjectProperty", "OtherIcon", 0x48, 8, 1);
        world.property_chain(class, &[icon, other]);
        let first = world.object("DA_First", class, 0, 0);
        let second = world.object("DA_Second", class, 0, 0);
        world.put_ptr(first + 0x40, target);
        world.put_ptr(second + 0x48, target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions {
                    dry_run: true,
                    max: 1,
                    ..ReferenceOptions::default()
                },
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert!(report.truncated);
        assert_eq!(world.read_ptr_at(first + 0x40), target);
        assert_eq!(world.read_ptr_at(second + 0x48), target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions {
                    record: true,
                    ..ReferenceOptions::default()
                },
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 2);
        let mut reflection = world.reflect();
        assert_eq!(reflection.restore_references(&report.changes, &FakeOps), 2);
        assert_eq!(world.read_ptr_at(first + 0x40), target);
        assert_eq!(world.read_ptr_at(second + 0x48), target);
    }

    #[test]
    fn class_filter_limits_the_scan() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let drink_class = world.class("DrinkDataAsset");
        let other_class = world.class("OtherAsset");
        let icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(drink_class, &[icon]);
        let other_icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(other_class, &[other_icon]);
        let drink = world.object("DA_Hellmouth", drink_class, 0, 0);
        let other = world.object("DA_Other", other_class, 0, 0);
        world.put_ptr(drink + 0x40, target);
        world.put_ptr(other + 0x40, target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions {
                    class_filter: vec!["DrinkDataAsset".to_string()],
                    ..ReferenceOptions::default()
                },
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(drink + 0x40), replacement);
        assert_eq!(world.read_ptr_at(other + 0x40), target);
    }

    #[test]
    fn class_filter_walks_the_super_struct_chain() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let base = world.class("DrinkDataAsset");
        let derived = world.class("BCS_DrinkDataAsset");
        world.put_ptr(derived + 0x40, base);
        let icon = world.property("ObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(derived, &[icon]);
        let drink = world.object("DA_Hellmouth", derived, 0, 0);
        world.put_ptr(drink + 0x40, target);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions {
                    class_filter: vec!["DrinkDataAsset".to_string()],
                    ..ReferenceOptions::default()
                },
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_ptr_at(drink + 0x40), replacement);
    }

    #[test]
    fn rewrites_weak_object_properties_by_index_and_serial() {
        let mut world = World::new();
        let target = world.object("OldIcon", 0, 0, 0);
        let replacement = world.object("NewIcon", 0, 0, 0);
        let class = world.class("DrinkDataAsset");
        let icon = world.property("WeakObjectProperty", "Icon", 0x40, 8, 1);
        world.property_chain(class, &[icon]);
        let referencer = world.object("DA_Hellmouth", class, 0, 0);
        // `target` is object index 0 (serial 1), `replacement` index 1.
        world.put_u32(referencer + 0x40, 0);
        world.put_u32(referencer + 0x44, 1);

        let mut reflection = world.reflect();
        let report = reflection
            .replace_references(
                ObjPtr::from_raw(target),
                ObjPtr::from_raw(replacement),
                &ReferenceOptions::default(),
                &FakeOps,
            )
            .unwrap();
        assert_eq!(report.count, 1);
        assert_eq!(world.read_u32_at(referencer + 0x40), 1);
        assert_eq!(world.read_u32_at(referencer + 0x44), 1);
    }

    #[test]
    fn import_texture_fails_soft_without_the_engine_library() {
        let (world, _, _, _) = direct_world();
        let mut reflection = world.reflect();
        let error = import_texture(&mut reflection, &FakeOps, "C:/art/icon.png").unwrap_err();
        assert!(error.contains("KismetRenderingLibrary"), "{error}");
    }

    #[test]
    fn add_to_root_sets_the_root_flag() {
        use crate::objects::EINTERNAL_ROOT_SET;
        let (world, referencer, _, _) = direct_world();
        let reflection = world.reflect();
        reflection
            .add_to_root(ObjPtr::from_raw(referencer))
            .unwrap();
        assert_eq!(
            world.read_u32_at(referencer + 0x08) & RF_MARK_AS_ROOT_SET,
            RF_MARK_AS_ROOT_SET
        );
        let index = reflection.array().internal_index(ObjPtr::from_raw(referencer)).unwrap();
        let item_flags = CHUNK + index as usize * 0x18 + 0x04;
        assert_eq!(
            world.read_u32_at(item_flags) & EINTERNAL_ROOT_SET,
            EINTERNAL_ROOT_SET
        );
        // Idempotent.
        reflection
            .add_to_root(ObjPtr::from_raw(referencer))
            .unwrap();
        assert_eq!(world.read_u32_at(referencer + 0x08), RF_MARK_AS_ROOT_SET);
        assert_eq!(world.read_u32_at(item_flags), EINTERNAL_ROOT_SET);
    }

    #[test]
    fn resolve_localize_register_fn_decodes_postload_thunk() {
        let mut world = World::new();
        let class = world.class("LocalizeTextData");
        let asset = world.object("DA_LocalizeTextData_UI", class, 0, 0);
        let vtable = world.allocate(0x100);
        let thunk = world.allocate(0x40);
        let target = world.allocate(0x40);
        world.put_ptr(asset, vtable);
        world.put_ptr(vtable + POST_LOAD_VTABLE_SLOT * 8, thunk);

        // Exact UE 5.8 Shipping thunk bytes with REX prefix `0x40`.
        let rel = (target as isize - (thunk as isize + 27)) as i32;
        let mut code = vec![
            0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0xe8, 0x82, 0x65, 0x95, 0xfd,
            0x48, 0x8b, 0xcb, 0x48, 0x83, 0xc4, 0x20, 0x5b, 0xe9,
        ];
        code.extend_from_slice(&rel.to_le_bytes());
        code.resize(32, 0xcc);
        world.memory.0.borrow_mut()[thunk..thunk + 32].copy_from_slice(&code);

        assert_eq!(
            resolve_localize_register_fn(&world.memory, ObjPtr::from_raw(asset)).unwrap(),
            target
        );

        // Without optional `0x40` REX prefix.
        let rel_no_rex = (target as isize - (thunk as isize + 26)) as i32;
        let mut code_no_rex = vec![
            0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0xe8, 0x82, 0x65, 0x95, 0xfd, 0x48,
            0x8b, 0xcb, 0x48, 0x83, 0xc4, 0x20, 0x5b, 0xe9,
        ];
        code_no_rex.extend_from_slice(&rel_no_rex.to_le_bytes());
        code_no_rex.resize(32, 0xcc);
        world.memory.0.borrow_mut()[thunk..thunk + 32].copy_from_slice(&code_no_rex);
        assert_eq!(
            resolve_localize_register_fn(&world.memory, ObjPtr::from_raw(asset)).unwrap(),
            target
        );

        // Non-matching thunk bytes are rejected.
        world.memory.0.borrow_mut()[thunk..thunk + 32].fill(0x90);
        assert!(resolve_localize_register_fn(&world.memory, ObjPtr::from_raw(asset)).is_err());

        // Non-LocalizeTextData object is rejected.
        let other_class = world.class("OtherAsset");
        let other = world.object("NotLocalize", other_class, 0, 0);
        let mut reflection = world.reflect();
        let err = refresh_localize_text_data(&mut reflection, &FakeOps, ObjPtr::from_raw(other))
            .unwrap_err();
        assert!(err.contains("LocalizeTextData"), "{err}");
    }

    #[test]
    fn refresh_localize_text_data_roots_asset_and_invokes_register_fn() {
        use crate::objects::EINTERNAL_ROOT_SET;
        struct RecordingOps(RefCell<Vec<(usize, usize)>>);
        impl EngineOps for RecordingOps {
            fn find_name(&self, _name: &str) -> Option<(u32, u32)> {
                None
            }
            fn fname_to_string(&self, _index: u32, _number: u32) -> Option<String> {
                None
            }
            fn malloc(&self, _size: usize) -> Option<usize> {
                None
            }
            fn free(&self, _ptr: usize) {}
            fn process_event(&self, _object: usize, _function: usize, _parms: *mut u8) {}
            fn call_thiscall_void(&self, target: usize, this: usize) -> Result<(), String> {
                self.0.borrow_mut().push((target, this));
                Ok(())
            }
            fn string_to_text(
                &self,
                _layouts: &Layouts,
                _memory: &dyn Memory,
                _text: &str,
            ) -> Option<Vec<u8>> {
                None
            }
            fn text_to_string(
                &self,
                _layouts: &Layouts,
                _memory: &dyn Memory,
                _text: &[u8],
            ) -> Option<String> {
                None
            }
            fn call_step(&self, _step: CallStep) {}
        }

        let mut world = World::new();
        let class = world.class("LocalizeTextData");
        let asset = world.object("DA_LocalizeTextData_Battle", class, 0, 0);
        let vtable = world.allocate(0x100);
        let thunk = world.allocate(0x40);
        let target = world.allocate(0x40);
        world.put_ptr(asset, vtable);
        world.put_ptr(vtable + POST_LOAD_VTABLE_SLOT * 8, thunk);

        let rel = (target as isize - (thunk as isize + 27)) as i32;
        let mut code = vec![
            0x40, 0x53, 0x48, 0x83, 0xec, 0x20, 0x48, 0x8b, 0xd9, 0xe8, 0x82, 0x65, 0x95, 0xfd,
            0x48, 0x8b, 0xcb, 0x48, 0x83, 0xc4, 0x20, 0x5b, 0xe9,
        ];
        code.extend_from_slice(&rel.to_le_bytes());
        code.resize(32, 0xcc);
        world.memory.0.borrow_mut()[thunk..thunk + 32].copy_from_slice(&code);

        let ops = RecordingOps(RefCell::new(Vec::new()));
        let mut reflection = world.reflect();
        refresh_localize_text_data(&mut reflection, &ops, ObjPtr::from_raw(asset)).unwrap();

        assert_eq!(*ops.0.borrow(), vec![(target, asset)]);
        assert_eq!(
            world.read_u32_at(asset + 0x08) & RF_MARK_AS_ROOT_SET,
            RF_MARK_AS_ROOT_SET
        );
        let index = reflection
            .array()
            .internal_index(ObjPtr::from_raw(asset))
            .unwrap();
        let item_flags = CHUNK + index as usize * 0x18 + 0x04;
        assert_eq!(
            world.read_u32_at(item_flags) & EINTERNAL_ROOT_SET,
            EINTERNAL_ROOT_SET
        );
    }

    #[test]
    fn path_parser_round_trips() {
        let segments = parse_reference_path("Skin.Icons[2].Tex").unwrap();
        assert_eq!(segments.len(), 3);
        assert_eq!(segments[0].name, "Skin");
        assert_eq!(segments[1].name, "Icons");
        assert_eq!(segments[1].indexes, vec![PathIndex::Array(2)]);
        assert_eq!(segments[2].name, "Tex");
        assert!(parse_reference_path("Map[#3]").is_some());
        assert!(parse_reference_path("").is_none());
        assert!(parse_reference_path("Bad[1").is_none());
    }

    #[test]
    fn world_context_skips_cdo_and_returns_live_world() {
        let mut world = World::new();
        let world_class = world.class("World");
        // Lower-index template/CDO (RF_CLASS_DEFAULT_OBJECT = 0x10).
        let cdo = world.object("Default__World", world_class, 0, 0);
        world.put_u32(cdo + 0x08, 0x10);
        // Higher-index live World instance.
        let live_world = world.object("LV_Main", world_class, 0, 0);
        let mut reflection = world.reflect();
        assert_eq!(world_context(&mut reflection), Some(ObjPtr::from_raw(live_world)));
    }

    #[test]
    fn property_kind_smoke() {
        // Keep the test module honest about the kinds it depends on.
        assert_eq!(
            PropertyKind::from_class_name("ObjectProperty"),
            PropertyKind::Object
        );
    }
}
