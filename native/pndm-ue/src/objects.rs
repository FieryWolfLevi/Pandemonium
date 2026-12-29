//! Iteration over the live `FUObjectArray` using the calibrated layout.
//!
//! `FUObjectArray` is a chunked array: a table of chunk pointers followed by
//! `FUObjectItem`s.  UE 5.8 keeps the `UObject*` at `+0x08` inside each
//! `0x18`-byte item (a 32-bit index/flags pair comes first); stock builds keep
//! it at `+0x00`.  Both are described by
//! [`GUObjectArrayLayout`](pndm_scan::layout::GUObjectArrayLayout), so nothing
//! here assumes a specific stride or object offset.
//!
//! All reads go through [`Memory`], which never faults: an unreadable slot is
//! simply skipped instead of being dereferenced.

use std::fmt;

use pndm_scan::layout::{read_ptr, read_u32, GUObjectArrayLayout, Memory, UObjectLayout};

use crate::layout::Layouts;
use crate::names::NameSource;

/// `RF_ClassDefaultObject`: the class's template instance, never a live object.
pub const RF_CLASS_DEFAULT_OBJECT: u32 = 0x0000_0010;
/// `RF_ArchetypeObject`: a template used by `StaticConstructObject`, not a live
/// instance.  (This is `0x20`, not `0x200`: `0x200` is `RF_NeedLoad`.)
pub const RF_ARCHETYPE_OBJECT: u32 = 0x0000_0020;
/// `RF_BeginDestroyed`: `BeginDestroy` has run; the object may already have
/// released its resources.
pub const RF_BEGIN_DESTROYED: u32 = 0x0000_8000;
/// `RF_FinishDestroyed`: `FinishDestroy` has run; memory may be freed soon.
pub const RF_FINISH_DESTROYED: u32 = 0x0001_0000;
/// `RF_MirroredGarbage`: the garbage collector marked the object as garbage.
pub const RF_MIRRORED_GARBAGE: u32 = 0x4000_0000;
/// `EInternalObjectFlags::RootSet` (`1 << 30`), stored inside `FUObjectItem`.
/// UE 5.8 checks this internal flag during garbage collection rather than
/// `UObject::ObjectFlags & RF_MarkAsRootSet`.
pub const EINTERNAL_ROOT_SET: u32 = 1 << 30;

/// True when `ObjectFlags` marks a class default or an archetype/template.
pub fn flags_mark_template(flags: u32) -> bool {
    flags & (RF_CLASS_DEFAULT_OBJECT | RF_ARCHETYPE_OBJECT) != 0
}

/// True when `ObjectFlags` shows the object is being destroyed or collected.
///
/// This is the `EObjectFlags` view (the internal GC flags live in
/// `FUObjectItem`, which this build's calibration does not expose).  It is a
/// conservative filter: an object that is already being torn down must never
/// have its properties rewritten.
pub fn flags_mark_garbage(flags: u32) -> bool {
    flags & (RF_BEGIN_DESTROYED | RF_FINISH_DESTROYED | RF_MIRRORED_GARBAGE) != 0
}

/// True when `class_name` names a class object rather than a normal instance.
///
/// A live widget's class name is its generated class (`WB_Title_C`, ...); an
/// archetype's outer chain instead reaches the `UClass` object itself, whose
/// class is `Class` / `WidgetBlueprintGeneratedClass` / ...
pub fn is_class_meta_class_name(class_name: &str) -> bool {
    class_name == "Class" || class_name.ends_with("GeneratedClass")
}

/// A raw live `UObject*`.
///
/// This is an address, not a reference: the caller must still treat every
/// access as fallible.  Objects can be freed by the engine at any time.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ObjPtr(usize);

impl ObjPtr {
    /// Wrap a raw address.  Zero is allowed but [`ObjPtr::is_null`] reports it.
    pub const fn from_raw(raw: usize) -> Self {
        Self(raw)
    }

    /// The raw process address.
    pub const fn raw(self) -> usize {
        self.0
    }

    pub const fn is_null(self) -> bool {
        self.0 == 0
    }
}

impl fmt::Debug for ObjPtr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ObjPtr({:#x})", self.0)
    }
}

impl fmt::Display for ObjPtr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:#x}", self.0)
    }
}

/// A weak object reference safe to carry across a deferred notification.
///
/// The raw pointer is deliberately not stored: GC can free the object and the
/// engine can reuse its slot.  On the game thread the pair is looked up again
/// in `GUObjectArray` and both the internal index and serial must still match.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ObjectRef {
    pub index: u32,
    pub serial: u32,
}

impl ObjectRef {
    /// Capture `object`'s current `(internal index, serial)`.
    pub fn of<M: Memory>(array: &ObjectArray<'_, M>, object: ObjPtr) -> Option<Self> {
        let index = array.internal_index(object)?;
        let serial = array.serial_number(index)?;
        Some(Self { index, serial })
    }
}

/// A retained slot identity. Zero-serial objects use class and name as a
/// fallback; identical reuse at the same address remains indistinguishable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StrictObjectRef {
    object: ObjPtr,
    index: u32,
    serial: u32,
    class: Option<ObjPtr>,
    name: Option<(u32, u32)>,
}

impl StrictObjectRef {
    pub fn capture<M: Memory>(array: &ObjectArray<'_, M>, object: ObjPtr) -> Option<Self> {
        let index = array.internal_index(object)?;
        let serial = array.serial_number(index)?;
        if !array.slot_live(index)?
            || array.get(index) != Some(object)
            || flags_mark_garbage(array.flags(object)?)
        {
            return None;
        }
        let (class, name) = if serial == 0 {
            (
                Some(array.class_ptr(object)?),
                Some(array.name_key(object)?),
            )
        } else {
            (None, None)
        };
        Some(Self {
            object,
            index,
            serial,
            class,
            name,
        })
    }

    pub fn resolve<M: Memory>(&self, array: &ObjectArray<'_, M>) -> Option<ObjPtr> {
        if !array.slot_live(self.index)?
            || array.get(self.index) != Some(self.object)
            || (self.serial != 0 && array.serial_number(self.index) != Some(self.serial))
            || array.internal_index(self.object) != Some(self.index)
            || flags_mark_garbage(array.flags(self.object)?)
            || (self.serial == 0
                && (array.class_ptr(self.object) != self.class
                    || array.name_key(self.object) != self.name))
        {
            return None;
        }
        Some(self.object)
    }
}

/// Pointer and serial read from one FUObjectItem. Values are only hints;
/// consumers must re-read and validate a slot before indexing its object.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SlotSnapshot {
    pub object: Option<ObjPtr>,
    pub serial: Option<u32>,
}

/// A view over `GObjects` with a detected layout.
pub struct ObjectArray<'m, M: Memory> {
    memory: &'m M,
    /// Address of the `FUObjectArray` global (`GUObjectArray`).
    global: usize,
    layout: GUObjectArrayLayout,
    uobject: UObjectLayout,
}

impl<'m, M: Memory> ObjectArray<'m, M> {
    pub fn new(memory: &'m M, global: usize, layout: GUObjectArrayLayout) -> Self {
        Self {
            memory,
            global,
            layout,
            uobject: UObjectLayout::default(),
        }
    }

    /// Override the `UObject` member offsets used by the field helpers.
    pub fn with_uobject_layout(mut self, uobject: UObjectLayout) -> Self {
        self.uobject = uobject;
        self
    }

    pub fn layout(&self) -> GUObjectArrayLayout {
        self.layout
    }

    /// The guarded memory this view reads through.
    pub fn memory(&self) -> &'m M {
        self.memory
    }

    pub fn uobject_layout(&self) -> UObjectLayout {
        self.uobject
    }

    /// Live `NumElements` (read on every call, so the engine can keep adding
    /// objects while we iterate).  Unreadable memory reports `0`.
    pub fn count(&self) -> u32 {
        let Some(addr) = self
            .global
            .checked_add(self.layout.num_elements_offset as usize)
        else {
            return 0;
        };
        read_u32(self.memory, addr).unwrap_or(0)
    }

    fn item_address(&self, index: u32) -> Option<usize> {
        if index >= self.count() {
            return None;
        }
        let chunk_size = self.layout.chunk_size;
        if chunk_size == 0 {
            return None;
        }

        let objects = self
            .global
            .checked_add(self.layout.objects_offset as usize)
            .and_then(|addr| read_ptr(self.memory, addr))?;
        if objects == 0 {
            return None;
        }

        let chunk_index = (index / chunk_size) as usize;
        let within_chunk = (index % chunk_size) as usize;
        let chunk = read_ptr(
            self.memory,
            objects.checked_add(chunk_index.checked_mul(8)?)?,
        )?;
        if chunk == 0 {
            return None;
        }

        chunk
            .checked_add(within_chunk.checked_mul(self.layout.item_size as usize)?)?
            .checked_add(self.layout.object_offset as usize)
    }

    // EInternalObjectFlags are separate from UObject::ObjectFlags. UE 5.8
    // moves the pointer behind the flags and cluster index.
    fn slot_live(&self, index: u32) -> Option<bool> {
        const GARBAGE: u32 = 1 << 21;
        const UNREACHABLE: u32 = 1 << 28;
        let pointer = self.item_address(index)?;
        let flags = match self.layout.object_offset {
            0 => pointer.checked_add(8)?,
            8 => pointer.checked_sub(4)?,
            _ => return None,
        };
        Some(read_u32(self.memory, flags)? & (GARBAGE | UNREACHABLE) == 0)
    }

    /// Set `EInternalObjectFlags::RootSet` (`1 << 30`) on `object`'s `FUObjectItem`.
    ///
    /// UE 5.8 checks this internal flag during garbage collection rather than
    /// `UObject::ObjectFlags & RF_MarkAsRootSet`.
    pub fn set_root_set(&self, object: ObjPtr) -> Result<(), String> {
        let index = self
            .internal_index(object)
            .ok_or_else(|| "cannot read object InternalIndex".to_string())?;
        if self.get(index) != Some(object) {
            return Err("FUObjectItem slot does not match object".to_string());
        }
        let pointer = self
            .item_address(index)
            .ok_or_else(|| "cannot locate FUObjectItem slot".to_string())?;
        let flags_addr = match self.layout.object_offset {
            0 => pointer.checked_add(8),
            8 => pointer.checked_sub(4),
            _ => None,
        }
        .ok_or_else(|| "unsupported FUObjectItem layout for RootSet".to_string())?;
        let flags = read_u32(self.memory, flags_addr)
            .ok_or_else(|| "cannot read FUObjectItem internal flags".to_string())?;
        if flags & EINTERNAL_ROOT_SET != 0 {
            return Ok(());
        }
        self.memory
            .write_into(flags_addr, &(flags | EINTERNAL_ROOT_SET).to_le_bytes())
            .then_some(())
            .ok_or_else(|| "cannot write FUObjectItem internal flags".to_string())
    }

    /// Read a bounded contiguous block of item pointers and serials with one
    /// guarded copy. Never crosses a chunk boundary; callers must revalidate
    /// changed entries before dereferencing any object. Unsupported layouts
    /// or unreadable blocks return zero and leave the normal safe sweep active.
    pub fn read_slot_snapshots(&self, start: u32, out: &mut [SlotSnapshot]) -> usize {
        const MAX_ITEM_SIZE: usize = 64;
        const MAX_ITEMS: usize = 128;
        let count = self.count();
        let size = self.layout.item_size as usize;
        let offset = self.layout.object_offset as usize;
        let chunk_size = self.layout.chunk_size;
        if start >= count
            || chunk_size == 0
            || size == 0
            || size > MAX_ITEM_SIZE
            || offset.checked_add(8).is_none_or(|end| end > size)
            || out.is_empty()
        {
            return 0;
        }
        let n = out
            .len()
            .min(MAX_ITEMS)
            .min((count - start) as usize)
            .min((chunk_size - (start % chunk_size)) as usize);
        let Some(table) = self
            .global
            .checked_add(self.layout.objects_offset as usize)
            .and_then(|addr| read_ptr(self.memory, addr))
        else {
            return 0;
        };
        if table == 0 {
            return 0;
        }
        let Some(chunk) = (start as usize / chunk_size as usize)
            .checked_mul(8)
            .and_then(|offset| table.checked_add(offset))
            .and_then(|addr| read_ptr(self.memory, addr))
        else {
            return 0;
        };
        if chunk == 0 {
            return 0;
        }
        let Some(address) = (start as usize % chunk_size as usize)
            .checked_mul(size)
            .and_then(|offset| chunk.checked_add(offset))
        else {
            return 0;
        };
        let mut bytes = [0u8; MAX_ITEM_SIZE * MAX_ITEMS];
        if !self.memory.read_into(address, &mut bytes[..n * size]) {
            return 0;
        }
        for (i, slot) in out[..n].iter_mut().enumerate() {
            let item = &bytes[i * size..(i + 1) * size];
            let raw = u64::from_le_bytes(
                item[offset..offset + 8]
                    .try_into()
                    .expect("checked item size"),
            ) as usize;
            let serial = if size >= 0x18 {
                Some(u32::from_le_bytes(
                    item[0x10..0x14].try_into().expect("checked serial size"),
                ))
            } else {
                None
            };
            *slot = SlotSnapshot {
                object: (raw != 0).then_some(ObjPtr(raw)),
                serial,
            };
        }
        n
    }

    /// Fetch element `index`, or `None` when it is out of range, null, or
    /// unreadable.
    pub fn get(&self, index: u32) -> Option<ObjPtr> {
        let item = self.item_address(index)?;
        let object = read_ptr(self.memory, item)?;
        (object != 0).then_some(ObjPtr(object))
    }

    /// `FUObjectItem::SerialNumber` for `index`, when the item layout has one.
    ///
    /// UE keeps the serial at item `+0x10` for both the stock (`0x18`-byte)
    /// and UE 5.8 (`Object*` at `+0x08`) layouts.  Shorter items have no serial
    /// field, so callers fall back to skipping deferred delivery.
    pub fn serial_number(&self, index: u32) -> Option<u32> {
        if self.layout.item_size < 0x18 {
            return None;
        }
        // `item_address` points at the object pointer, which is `object_offset`
        // bytes into the `FUObjectItem`; the serial always lives at item + 0x10.
        let item = self.item_address(index)?;
        let serial_offset = 0x10usize.checked_sub(self.layout.object_offset as usize)?;
        read_u32(self.memory, item.checked_add(serial_offset)?)
    }

    /// Resolve a weak `(index, serial)` reference, rejecting a slot that was
    /// reused by a different object.
    pub fn resolve(&self, reference: ObjectRef) -> Option<ObjPtr> {
        let object = self.get(reference.index)?;
        if self.internal_index(object)? != reference.index {
            return None;
        }
        // The serial is assigned lazily (0 until the first weak pointer to the
        // object exists), so a reference captured before that still resolves.
        // A stored 0 is only a wildcard for a live object: the slot has to hold
        // this very pointer (checked above) and the object must not be torn
        // down, otherwise a stale pointer with serial 0 would resolve.
        if reference.serial == 0 {
            // Wildcard: the slot already holds this very pointer.  A flag check here dropped the
            // notification for freshly constructed widgets (the Mods button never appeared).
        } else if self.serial_number(reference.index)? != reference.serial {
            return None;
        }
        Some(object)
    }

    /// Iterate `(index, object)` pairs.  The element count is snapshotted when
    /// the iterator is created; call [`ObjectArray::iter`] again to see objects
    /// created later.
    pub fn iter(&self) -> ObjectIter<'_, 'm, M> {
        let end = self.count();
        ObjectIter {
            array: self,
            next: 0,
            end,
        }
    }

    /// Read a `u32` field inside a `UObject`.
    pub fn read_u32_field(&self, object: ObjPtr, offset: u32) -> Option<u32> {
        read_u32(self.memory, object.0.checked_add(offset as usize)?)
    }

    /// `UObject::InternalIndex` (offset `0x0c` by default).
    pub fn internal_index(&self, object: ObjPtr) -> Option<u32> {
        self.read_u32_field(object, self.uobject.index)
    }

    /// `UObject::ObjectFlags` (offset `0x08` by default).
    pub fn flags(&self, object: ObjPtr) -> Option<u32> {
        self.read_u32_field(object, self.uobject.flags)
    }

    /// Raw `FName` pair `(ComparisonIndex, Number)` at `UObject::Name`.
    ///
    /// Both words are read in one guarded 8-byte block; the previous two
    /// separate 4-byte reads each validated the same page with `VirtualQuery`,
    /// which dominated full-array trips such as the name-index bound scan.
    pub fn name_key(&self, object: ObjPtr) -> Option<(u32, u32)> {
        let base = object.0.checked_add(self.uobject.name as usize)?;
        let mut bytes = [0u8; 8];
        if !self.memory.read_into(base, &mut bytes) {
            return None;
        }
        let comparison_index = u32::from_le_bytes(bytes[0..4].try_into().ok()?);
        let number = u32::from_le_bytes(bytes[4..8].try_into().ok()?);
        Some((comparison_index, number))
    }

    /// `UObject::ClassPrivate` as a non-null object pointer.
    pub fn class_ptr(&self, object: ObjPtr) -> Option<ObjPtr> {
        self.ptr_field(object, self.uobject.class)
    }

    /// `UObject::OuterPrivate` as a non-null object pointer.
    pub fn outer_ptr(&self, object: ObjPtr) -> Option<ObjPtr> {
        self.ptr_field(object, self.uobject.outer)
    }

    fn ptr_field(&self, object: ObjPtr, offset: u32) -> Option<ObjPtr> {
        let addr = object.0.checked_add(offset as usize)?;
        let value = read_ptr(self.memory, addr)?;
        (value != 0).then_some(ObjPtr(value))
    }
}

/// Render `object`'s `OuterPrivate` chain as a UE-style dotted path.
///
/// This is the cache-free counterpart of
/// [`Reflection::path_name`](crate::Reflection::path_name), usable from an
/// object-creation callback where holding a mutable name cache is awkward.
/// Names are rendered through `source`; `Number` gets the usual `_N-1` suffix.
pub fn object_path(
    memory: &dyn Memory,
    layouts: &Layouts,
    source: &dyn NameSource,
    object: usize,
) -> Option<String> {
    const MAX_DEPTH: usize = 1024;
    let mut keys = Vec::new();
    let mut current = object;
    for _ in 0..MAX_DEPTH {
        if current == 0 {
            break;
        }
        let name_addr = current.checked_add(layouts.uobject.name as usize)?;
        let index = read_u32(memory, name_addr)?;
        let number = read_u32(memory, name_addr.checked_add(4)?)?;
        keys.push((index, number));
        let outer_addr = current.checked_add(layouts.uobject.outer as usize)?;
        current = read_ptr(memory, outer_addr).unwrap_or(0);
        if current == 0 {
            break;
        }
    }
    if keys.is_empty() {
        return None;
    }
    keys.reverse();
    let mut parts = Vec::with_capacity(keys.len());
    for (index, number) in keys {
        let base = source.base_name(index)?;
        parts.push(if number == 0 {
            base
        } else {
            format!("{base}_{}", number - 1)
        });
    }
    Some(parts.join("."))
}

/// Render the name of `object`'s class (`UObject::ClassPrivate`'s own name).
pub fn object_class_name(
    memory: &dyn Memory,
    layouts: &Layouts,
    source: &dyn NameSource,
    object: usize,
) -> Option<String> {
    let class_addr = object.checked_add(layouts.uobject.class as usize)?;
    let class = read_ptr(memory, class_addr).filter(|value| *value != 0)?;
    let name_addr = class.checked_add(layouts.uobject.name as usize)?;
    let index = read_u32(memory, name_addr)?;
    let number = read_u32(memory, name_addr.checked_add(4)?)?;
    let base = source.base_name(index)?;
    Some(if number == 0 {
        base
    } else {
        format!("{base}_{}", number - 1)
    })
}

/// Snapshot iterator returned by [`ObjectArray::iter`].
pub struct ObjectIter<'a, 'm, M: Memory> {
    array: &'a ObjectArray<'m, M>,
    next: u32,
    end: u32,
}

impl<M: Memory> Iterator for ObjectIter<'_, '_, M> {
    type Item = (u32, ObjPtr);

    fn next(&mut self) -> Option<Self::Item> {
        while self.next < self.end {
            let index = self.next;
            self.next += 1;
            if let Some(object) = self.array.get(index) {
                return Some((index, object));
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use pndm_scan::layout::GUObjectArrayLayout;

    struct Fake(Vec<u8>);

    impl Memory for Fake {
        fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
            let Some(bytes) = self.0.get(addr..addr.saturating_add(buf.len())) else {
                return false;
            };
            buf.copy_from_slice(bytes);
            true
        }
    }

    fn put_u32(memory: &mut Fake, addr: usize, value: u32) {
        memory.0[addr..addr + 4].copy_from_slice(&value.to_le_bytes());
    }

    fn put_u64(memory: &mut Fake, addr: usize, value: u64) {
        memory.0[addr..addr + 8].copy_from_slice(&value.to_le_bytes());
    }

    fn layout() -> GUObjectArrayLayout {
        GUObjectArrayLayout {
            objects_offset: 0,
            num_elements_offset: 0x14,
            max_elements_offset: 0x10,
            num_chunks_offset: 0x1c,
            max_chunks_offset: 0x18,
            item_size: 0x18,
            object_offset: 0,
            chunk_size: 0x1000,
        }
    }

    #[test]
    fn slot_batch_is_chunk_bounded_and_fails_closed() {
        let global = 0x1000usize;
        let table = 0x2000usize;
        let chunk0 = 0x3000usize;
        let chunk1 = 0x4000usize;
        let mut memory = Fake(vec![0u8; 0x5000]);
        let mut spec = layout();
        spec.chunk_size = 2;
        put_u64(&mut memory, global, table as u64);
        put_u32(&mut memory, global + 0x14, 3);
        put_u64(&mut memory, table, chunk0 as u64);
        put_u64(&mut memory, table + 8, chunk1 as u64);
        put_u64(&mut memory, chunk0 + 0x18, 0x9000);
        put_u32(&mut memory, chunk0 + 0x18 + 0x10, 7);
        put_u64(&mut memory, chunk1, 0xa000);
        put_u32(&mut memory, chunk1 + 0x10, 8);
        let array = ObjectArray::new(&memory, global, spec);
        let mut slots = [SlotSnapshot::default(); 4];
        assert_eq!(array.read_slot_snapshots(1, &mut slots), 1);
        assert_eq!(
            slots[0],
            SlotSnapshot {
                object: Some(ObjPtr::from_raw(0x9000)),
                serial: Some(7)
            }
        );
        assert_eq!(array.read_slot_snapshots(2, &mut slots), 1);
        assert_eq!(
            slots[0],
            SlotSnapshot {
                object: Some(ObjPtr::from_raw(0xa000)),
                serial: Some(8)
            }
        );
        assert_eq!(array.read_slot_snapshots(3, &mut slots), 0);
        let mut bad = spec;
        bad.item_size = 4096;
        assert_eq!(
            ObjectArray::new(&memory, global, bad).read_slot_snapshots(0, &mut slots),
            0
        );
        put_u64(&mut memory, table + 8, 0x7000);
        assert_eq!(
            ObjectArray::new(&memory, global, spec).read_slot_snapshots(2, &mut slots),
            0
        );
        put_u64(&mut memory, table + 8, 0);
        assert_eq!(
            ObjectArray::new(&memory, global, spec).read_slot_snapshots(2, &mut slots),
            0
        );
        put_u64(&mut memory, global, 0);
        assert_eq!(
            ObjectArray::new(&memory, global, spec).read_slot_snapshots(0, &mut slots),
            0
        );
    }

    #[test]
    fn object_ref_revalidates_index_and_serial() {
        let global = 0x1_0000usize;
        let objects = 0x2_0000usize;
        let chunk = 0x3_0000usize;
        let object = 0x4_0000usize;
        let mut memory = Fake(vec![0u8; 0x5_0000]);
        put_u64(&mut memory, global, objects as u64);
        put_u32(&mut memory, global + 0x14, 1);
        put_u64(&mut memory, objects, chunk as u64);
        put_u64(&mut memory, chunk, object as u64);
        put_u32(&mut memory, chunk + 0x10, 7);
        put_u32(&mut memory, object + 0x0c, 0);

        let array = ObjectArray::new(&memory, global, layout());
        let reference = ObjectRef::of(&array, ObjPtr::from_raw(object)).unwrap();
        assert_eq!(
            reference,
            ObjectRef {
                index: 0,
                serial: 7
            }
        );
        assert_eq!(array.resolve(reference).map(ObjPtr::raw), Some(object));

        // A reused slot with a new serial must be rejected.
        put_u32(&mut memory, chunk + 0x10, 8);
        let array = ObjectArray::new(&memory, global, layout());
        assert_eq!(array.resolve(reference), None);
    }

    #[test]
    fn strict_object_ref_rejects_freed_reused_and_garbage_slots() {
        let global = 0x1_0000usize;
        let objects = 0x2_0000usize;
        let chunk = 0x3_0000usize;
        let object = 0x4_0000usize;
        let other = 0x4_1000usize;
        let mut memory = Fake(vec![0u8; 0x5_0000]);
        put_u64(&mut memory, global, objects as u64);
        put_u32(&mut memory, global + 0x14, 1);
        put_u64(&mut memory, objects, chunk as u64);
        put_u64(&mut memory, chunk, object as u64);
        put_u32(&mut memory, object + 0x0c, 0);
        let ptr = ObjPtr::from_raw(object);
        put_u64(&mut memory, object + 0x10, 0x5000);
        put_u32(&mut memory, object + 0x18, 123);
        let zero =
            StrictObjectRef::capture(&ObjectArray::new(&memory, global, layout()), ptr).unwrap();
        assert_eq!(
            zero.resolve(&ObjectArray::new(&memory, global, layout())),
            Some(ptr)
        );
        for flag in [1 << 21, 1 << 28] {
            put_u32(&mut memory, chunk + 8, flag);
            let array = ObjectArray::new(&memory, global, layout());
            assert_eq!(zero.resolve(&array), None);
            assert_eq!(StrictObjectRef::capture(&array, ptr), None);
        }
        put_u32(&mut memory, chunk + 8, 0);
        put_u64(&mut memory, object + 0x10, 0x6000);
        assert_eq!(
            zero.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u64(&mut memory, object + 0x10, 0x5000);
        put_u32(&mut memory, object + 0x18, 124);
        assert_eq!(
            zero.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u32(&mut memory, object + 0x18, 123);
        put_u32(&mut memory, object + 0x08, RF_BEGIN_DESTROYED);
        assert_eq!(
            zero.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u32(&mut memory, object + 0x08, 0);
        put_u32(&mut memory, chunk + 0x10, 7);
        let reference =
            StrictObjectRef::capture(&ObjectArray::new(&memory, global, layout()), ptr).unwrap();
        assert_eq!(
            reference.resolve(&ObjectArray::new(&memory, global, layout())),
            Some(ptr)
        );
        put_u64(&mut memory, chunk, 0);
        assert_eq!(
            reference.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u64(&mut memory, chunk, other as u64);
        put_u32(&mut memory, other + 0x0c, 0);
        assert_eq!(
            reference.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u64(&mut memory, chunk, object as u64);
        put_u32(&mut memory, chunk + 0x10, 8);
        assert_eq!(
            reference.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
        put_u32(&mut memory, chunk + 0x10, 7);
        put_u32(&mut memory, object + 0x0c, 1);
        assert_eq!(
            reference.resolve(&ObjectArray::new(&memory, global, layout())),
            None
        );
    }

    #[test]
    fn serial_zero_is_a_wildcard() {
        let global = 0x1_0000usize;
        let objects = 0x2_0000usize;
        let chunk = 0x3_0000usize;
        let object = 0x4_0000usize;
        let mut memory = Fake(vec![0u8; 0x5_0000]);
        put_u64(&mut memory, global, objects as u64);
        put_u32(&mut memory, global + 0x14, 1);
        put_u64(&mut memory, objects, chunk as u64);
        put_u64(&mut memory, chunk, object as u64);
        put_u32(&mut memory, chunk + 0x10, 5); // serial assigned after capture
        put_u32(&mut memory, object + 0x0c, 0);
        let reference = ObjectRef {
            index: 0,
            serial: 0,
        };

        let array = ObjectArray::new(&memory, global, layout());
        assert_eq!(array.resolve(reference).map(ObjPtr::raw), Some(object));

        // The wildcard is deliberately not flag-checked: a flag check dropped notifications for
        // freshly constructed widgets.
        put_u32(&mut memory, object + 0x08, RF_BEGIN_DESTROYED);
        let array = ObjectArray::new(&memory, global, layout());
        assert_eq!(array.resolve(reference).map(ObjPtr::raw), Some(object));
    }

    #[test]
    fn serial_number_uses_the_item_base_for_ue58_layout() {
        let global = 0x1_0000usize;
        let objects = 0x2_0000usize;
        let chunk = 0x3_0000usize;
        let object = 0x4_0000usize;
        let mut memory = Fake(vec![0u8; 0x5_0000]);
        put_u64(&mut memory, global, objects as u64);
        put_u32(&mut memory, global + 0x14, 1);
        put_u64(&mut memory, objects, chunk as u64);
        // UE 5.8: object pointer at item + 0x08, serial at item + 0x10.
        put_u64(&mut memory, chunk + 0x08, object as u64);
        put_u32(&mut memory, chunk + 0x10, 7);
        let mut layout = layout();
        layout.object_offset = 0x08;

        let array = ObjectArray::new(&memory, global, layout);
        assert_eq!(array.get(0).map(ObjPtr::raw), Some(object));
        assert_eq!(array.serial_number(0), Some(7));
        let identity = StrictObjectRef::capture(&array, ObjPtr::from_raw(object)).unwrap();
        for flag in [1 << 21, 1 << 28] {
            put_u32(&mut memory, chunk + 4, flag);
            let array = ObjectArray::new(&memory, global, layout);
            assert_eq!(identity.resolve(&array), None);
            assert_eq!(
                StrictObjectRef::capture(&array, ObjPtr::from_raw(object)),
                None
            );
        }
    }

    #[test]
    fn set_root_set_supports_ue58_and_classic_layouts() {
        struct Writable(std::cell::RefCell<Vec<u8>>);
        impl Memory for Writable {
            fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool {
                let data = self.0.borrow();
                let Some(slice) = data.get(addr..addr + buf.len()) else {
                    return false;
                };
                buf.copy_from_slice(slice);
                true
            }
            fn write_into(&self, addr: usize, buf: &[u8]) -> bool {
                let mut data = self.0.borrow_mut();
                let Some(slice) = data.get_mut(addr..addr + buf.len()) else {
                    return false;
                };
                slice.copy_from_slice(buf);
                true
            }
        }
        fn w_u32(mem: &Writable, addr: usize, value: u32) {
            mem.0.borrow_mut()[addr..addr + 4].copy_from_slice(&value.to_le_bytes());
        }
        fn w_u64(mem: &Writable, addr: usize, value: u64) {
            mem.0.borrow_mut()[addr..addr + 8].copy_from_slice(&value.to_le_bytes());
        }

        let global = 0x1_0000usize;
        let objects = 0x2_0000usize;
        let chunk = 0x3_0000usize;
        let object = 0x4_0000usize;

        // UE 5.8 layout: object_offset = 8, EInternalObjectFlags at item + 0x04.
        let memory = Writable(std::cell::RefCell::new(vec![0u8; 0x5_0000]));
        w_u64(&memory, global, objects as u64);
        w_u32(&memory, global + 0x14, 1);
        w_u64(&memory, objects, chunk as u64);
        w_u64(&memory, chunk + 0x08, object as u64);
        w_u32(&memory, chunk + 0x04, 0x0200_4000);
        w_u32(&memory, object + 0x0c, 0);
        let mut ue58 = layout();
        ue58.object_offset = 8;
        let array = ObjectArray::new(&memory, global, ue58);
        array.set_root_set(ObjPtr::from_raw(object)).unwrap();
        assert_eq!(
            read_u32(&memory, chunk + 0x04),
            Some(0x0200_4000 | EINTERNAL_ROOT_SET)
        );
        // Idempotent.
        array.set_root_set(ObjPtr::from_raw(object)).unwrap();
        assert_eq!(
            read_u32(&memory, chunk + 0x04),
            Some(0x0200_4000 | EINTERNAL_ROOT_SET)
        );

        // Classic layout: object_offset = 0, flags at item + 0x08.
        let classic_mem = Writable(std::cell::RefCell::new(vec![0u8; 0x5_0000]));
        w_u64(&classic_mem, global, objects as u64);
        w_u32(&classic_mem, global + 0x14, 1);
        w_u64(&classic_mem, objects, chunk as u64);
        w_u64(&classic_mem, chunk, object as u64);
        w_u32(&classic_mem, chunk + 0x08, 0x0000_0004);
        w_u32(&classic_mem, object + 0x0c, 0);
        let array = ObjectArray::new(&classic_mem, global, layout());
        array.set_root_set(ObjPtr::from_raw(object)).unwrap();
        assert_eq!(
            read_u32(&classic_mem, chunk + 0x08),
            Some(0x0000_0004 | EINTERNAL_ROOT_SET)
        );

        // Mismatched slot is refused.
        let bad = ObjPtr::from_raw(object + 0x100);
        assert!(array.set_root_set(bad).is_err());

        // Unsupported object_offset is refused.
        let mut weird = layout();
        weird.object_offset = 4;
        let array = ObjectArray::new(&classic_mem, global, weird);
        assert!(array.set_root_set(ObjPtr::from_raw(object)).is_err());
    }
}
