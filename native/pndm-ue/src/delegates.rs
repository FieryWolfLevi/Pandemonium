//! `FScriptDelegate` / `FMulticastScriptDelegate` invocation-list access.
//!
//! A script delegate is a pair of `FWeakObjectPtr Object` and `FName
//! FunctionName`:
//!
//! ```text
//! FScriptDelegate
//! +0x00  FWeakObjectPtr { int32 ObjectIndex, int32 ObjectSerialNumber }
//! +0x08  FName         { ComparisonIndex, Number }  (12 bytes if case-preserving)
//! ```
//!
//! A multicast delegate stores those entries in a plain `TArray`:
//!
//! ```text
//! FMulticastScriptDelegate
//! +0x00  FScriptDelegate* Data
//! +0x08  int32 Num
//! +0x0c  int32 Max
//! ```
//!
//! Everything here is pure logic over [`Memory`] and [`EngineOps`], so the
//! append/remove/clear paths are unit tested against synthetic process memory
//! on any host.  The live loader supplies the real weak-pointer identity and
//! the engine allocator.
//!
//! Removing an entry only compacts the existing engine-owned buffer; it never
//! frees it.  Appending reuses spare capacity (`Num < Max`) when possible and
//! otherwise allocates through `GMalloc` and deliberately leaks the old buffer
//! (the same ownership rule as the TArray writer in the Lua host).

use pndm_scan::layout::{read_ptr, read_u32, Memory};

use crate::layout::{FNameLayout, FNameValue};
use crate::EngineOps;

/// `FWeakObjectPtr` is `{ int32 ObjectIndex, int32 ObjectSerialNumber }`.
pub const WEAK_OBJECT_SIZE: usize = 8;

/// `TArray<FScriptDelegate>` header size (`Data`, `Num`, `Max`).
pub const TARRAY_HEADER_SIZE: usize = 16;

/// Upper bound for one invocation list (cycle/corruption guard).
pub const MAX_INVOCATIONS: usize = 4096;

/// `FScriptDelegate` with the compact (two-field) `FName` in this build.
pub const SINGLE_DELEGATE_SIZE: usize = WEAK_OBJECT_SIZE + 8;

/// `FMulticastScriptDelegate` is a `TArray` (16 bytes).
pub const MULTICAST_DELEGATE_SIZE: usize = TARRAY_HEADER_SIZE;

/// `RF_MarkAsRootSet`: passed to `StaticConstructObject` for helper objects so
/// they survive garbage collection even though no game object references them.
pub const RF_MARK_AS_ROOT_SET: u32 = 0x0000_0080;

/// `RF_Transient`: helper objects must never be saved or serialized.
pub const RF_TRANSIENT: u32 = 0x0000_0040;

/// Candidate offsets of `FDelegateProperty::SignatureFunction`.
///
/// The calibrated `FProperty` payload starts at `+0x68` in this build (the
/// same position as `FStructProperty::Struct` / `FArrayProperty::Inner`), so
/// that offset is tried first.  The live backend validates every candidate by
/// resolving it as a `Function`/`DelegateFunction` object before accepting it.
pub const SIGNATURE_SCAN_OFFSETS: &[usize] = &[0x68, 0x60, 0x70, 0x78, 0x80, 0x88, 0x90, 0x98];

/// Raw identity of one `FScriptDelegate` entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Invocation {
    pub object_index: u32,
    pub object_serial: u32,
    pub function: FNameValue,
}

impl Invocation {
    pub const fn new(object_index: u32, object_serial: u32, function: FNameValue) -> Self {
        Self {
            object_index,
            object_serial,
            function,
        }
    }

    pub const fn same_object(self, index: u32, serial: u32) -> bool {
        self.object_index == index && self.object_serial == serial
    }
}

/// In-memory shape of one `FScriptDelegate`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EntryLayout {
    pub name_offset: usize,
    pub name_size: usize,
    pub size: usize,
}

impl EntryLayout {
    pub fn new(names: FNameLayout) -> Self {
        let name_size = match names {
            FNameLayout::TwoFields => 8,
            FNameLayout::ThreeFields => 12,
        };
        Self {
            name_offset: WEAK_OBJECT_SIZE,
            name_size,
            size: WEAK_OBJECT_SIZE + name_size,
        }
    }
}

impl Default for EntryLayout {
    fn default() -> Self {
        Self::new(FNameLayout::TwoFields)
    }
}

/// Raw words that store `name` in the engine's `FName` shape.
pub fn fname_words(layout: FNameLayout, name: FNameValue) -> [u32; 3] {
    match layout {
        FNameLayout::TwoFields => [name.comparison_index, name.number, 0],
        FNameLayout::ThreeFields => [0, name.comparison_index, name.number],
    }
}

fn write_words(memory: &dyn Memory, address: usize, words: [u32; 3], size: usize) -> bool {
    let mut bytes = [0u8; 12];
    for (index, word) in words.iter().enumerate() {
        bytes[index * 4..index * 4 + 4].copy_from_slice(&word.to_le_bytes());
    }
    memory.write_into(address, &bytes[..size])
}

fn read_words(memory: &dyn Memory, address: usize, size: usize) -> Option<[u32; 3]> {
    let mut bytes = [0u8; 12];
    if !memory.read_into(address, &mut bytes[..size]) {
        return None;
    }
    Some([
        u32::from_le_bytes(bytes[0..4].try_into().ok()?),
        u32::from_le_bytes(bytes[4..8].try_into().ok()?),
        u32::from_le_bytes(bytes[8..12].try_into().ok()?),
    ])
}

pub fn read_invocation(
    memory: &dyn Memory,
    address: usize,
    names: FNameLayout,
) -> Option<Invocation> {
    let layout = EntryLayout::new(names);
    let object_index = read_u32(memory, address)?;
    let object_serial = read_u32(memory, address.checked_add(4)?)?;
    let words = read_words(
        memory,
        address.checked_add(layout.name_offset)?,
        layout.name_size,
    )?;
    let (comparison_index, number) = names.key(words);
    Some(Invocation {
        object_index,
        object_serial,
        function: FNameValue::new(comparison_index, number),
    })
}

pub fn write_invocation(
    memory: &dyn Memory,
    address: usize,
    names: FNameLayout,
    invocation: Invocation,
) -> bool {
    let layout = EntryLayout::new(names);
    let mut weak = [0u8; WEAK_OBJECT_SIZE];
    weak[..4].copy_from_slice(&invocation.object_index.to_le_bytes());
    weak[4..].copy_from_slice(&invocation.object_serial.to_le_bytes());
    if !memory.write_into(address, &weak) {
        return false;
    }
    write_words(
        memory,
        address + layout.name_offset,
        fname_words(names, invocation.function),
        layout.name_size,
    )
}

/// `FScriptDelegate` list header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvocationList {
    pub data: usize,
    pub len: u32,
    pub max: u32,
}

pub fn read_list(memory: &dyn Memory, address: usize) -> Option<InvocationList> {
    Some(InvocationList {
        data: read_ptr(memory, address)?,
        len: read_u32(memory, address.checked_add(8)?)?,
        max: read_u32(memory, address.checked_add(12)?)?,
    })
}

fn write_header(memory: &dyn Memory, address: usize, data: usize, len: u32, max: u32) -> bool {
    let mut header = [0u8; TARRAY_HEADER_SIZE];
    let data = data as u64;
    header[..8].copy_from_slice(&data.to_le_bytes());
    header[8..12].copy_from_slice(&len.to_le_bytes());
    header[12..].copy_from_slice(&max.to_le_bytes());
    memory.write_into(address, &header)
}

/// Read every invocation of a multicast delegate.
pub fn read_invocations(
    memory: &dyn Memory,
    address: usize,
    names: FNameLayout,
) -> Result<Vec<Invocation>, String> {
    let list =
        read_list(memory, address).ok_or_else(|| "delegate list is unreadable".to_string())?;
    let layout = EntryLayout::new(names);
    if list.len as usize > MAX_INVOCATIONS {
        return Err(format!("delegate list has implausible length {}", list.len));
    }
    let mut entries = Vec::with_capacity(list.len as usize);
    if list.data == 0 {
        if list.len != 0 {
            return Err("delegate list has entries but no storage".to_string());
        }
        return Ok(entries);
    }
    for index in 0..list.len as usize {
        let entry = list
            .data
            .checked_add(index.saturating_mul(layout.size))
            .and_then(|entry| read_invocation(memory, entry, names))
            .ok_or_else(|| format!("delegate entry #{index} is unreadable"))?;
        entries.push(entry);
    }
    Ok(entries)
}

/// Append one entry.  Reuses spare TArray capacity when available.
pub fn append_invocation(
    memory: &dyn Memory,
    ops: &dyn EngineOps,
    address: usize,
    names: FNameLayout,
    invocation: Invocation,
) -> Result<(), String> {
    let list =
        read_list(memory, address).ok_or_else(|| "delegate list is unreadable".to_string())?;
    let layout = EntryLayout::new(names);
    let len = list.len as usize;
    if len > MAX_INVOCATIONS {
        return Err(format!("delegate list has implausible length {}", list.len));
    }
    if list.data != 0 && (len as u32) < list.max {
        let entry = list
            .data
            .checked_add(len.saturating_mul(layout.size))
            .ok_or_else(|| "delegate entry address overflows".to_string())?;
        if !write_invocation(memory, entry, names, invocation) {
            return Err("cannot write the new delegate entry".to_string());
        }
        return write_header(memory, address, list.data, (len + 1) as u32, list.max)
            .then_some(())
            .ok_or_else(|| "cannot update the delegate list header".to_string());
    }

    let new_len = len
        .checked_add(1)
        .ok_or_else(|| "delegate list is too long".to_string())?;
    let bytes = new_len
        .checked_mul(layout.size)
        .ok_or_else(|| "delegate list allocation overflows".to_string())?;
    let data = crate::write::alloc_zeroed(ops, memory, bytes)
        .ok_or_else(|| "GMalloc failed for the delegate list".to_string())?;
    if len > 0 {
        let mut old = vec![0u8; len * layout.size];
        if !memory.read_into(list.data, &mut old) {
            return Err("cannot copy the existing delegate entries".to_string());
        }
        if !memory.write_into(data, &old) {
            return Err("cannot write the copied delegate entries".to_string());
        }
    }
    let entry = data
        .checked_add(len.saturating_mul(layout.size))
        .ok_or_else(|| "delegate entry address overflows".to_string())?;
    if !write_invocation(memory, entry, names, invocation) {
        return Err("cannot write the new delegate entry".to_string());
    }
    // The previous buffer was engine-owned and is intentionally leaked; see
    // the module notes and the matching TArray writer in the Lua host.
    write_header(memory, address, data, new_len as u32, new_len as u32)
        .then_some(())
        .ok_or_else(|| "cannot update the delegate list header".to_string())
}

/// Remove every entry for which `should_remove` returns `true`.
///
/// The surviving entries keep their order.  Returns the removed entries so the
/// caller can unregister exactly the matching callbacks.
pub fn remove_invocations(
    memory: &dyn Memory,
    address: usize,
    names: FNameLayout,
    mut should_remove: impl FnMut(&Invocation) -> bool,
) -> Result<Vec<Invocation>, String> {
    let list =
        read_list(memory, address).ok_or_else(|| "delegate list is unreadable".to_string())?;
    let layout = EntryLayout::new(names);
    if list.len as usize > MAX_INVOCATIONS {
        return Err(format!("delegate list has implausible length {}", list.len));
    }
    if list.data == 0 || list.len == 0 {
        return Ok(Vec::new());
    }
    let total = list.len as usize * layout.size;
    let mut bytes = vec![0u8; total];
    if !memory.read_into(list.data, &mut bytes) {
        return Err("cannot read the delegate list".to_string());
    }

    let mut kept = 0usize;
    let mut removed = Vec::new();
    for index in 0..list.len as usize {
        let start = index * layout.size;
        let slot = EntryView::new(&bytes[start..start + layout.size], names);
        let Some(invocation) = slot.invocation() else {
            return Err(format!("delegate entry #{index} is unreadable"));
        };
        if should_remove(&invocation) {
            removed.push(invocation);
        } else {
            if kept != index {
                bytes.copy_within(start..start + layout.size, kept * layout.size);
            }
            kept += 1;
        }
    }
    if removed.is_empty() {
        return Ok(removed);
    }
    if kept > 0 && !memory.write_into(list.data, &bytes[..kept * layout.size]) {
        return Err("cannot write the compacted delegate list".to_string());
    }
    write_header(
        memory,
        address,
        list.data,
        kept as u32,
        list.max.max(kept as u32),
    )
    .then_some(removed)
    .ok_or_else(|| "cannot update the delegate list header".to_string())
}

/// Tiny borrowed view used by [`remove_invocations`].
struct EntryView<'a> {
    bytes: &'a [u8],
    names: FNameLayout,
    layout: EntryLayout,
}

impl<'a> EntryView<'a> {
    fn new(bytes: &'a [u8], names: FNameLayout) -> Self {
        Self {
            bytes,
            names,
            layout: EntryLayout::new(names),
        }
    }

    fn invocation(&self) -> Option<Invocation> {
        let object_index = u32::from_le_bytes(self.bytes.get(0..4)?.try_into().ok()?);
        let object_serial = u32::from_le_bytes(self.bytes.get(4..8)?.try_into().ok()?);
        let mut words = [0u32; 3];
        let end = self.layout.name_offset + self.layout.name_size;
        let raw = self.bytes.get(self.layout.name_offset..end)?;
        for (index, chunk) in raw.as_chunks::<4>().0.iter().enumerate() {
            words[index] = u32::from_le_bytes(*chunk);
        }
        let (comparison_index, number) = self.names.key(words);
        Some(Invocation {
            object_index,
            object_serial,
            function: FNameValue::new(comparison_index, number),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CallStep;

    struct FakeMemory(std::cell::RefCell<Vec<u8>>);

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

    struct FakeOps {
        heap: std::cell::Cell<usize>,
    }

    impl FakeOps {
        fn new(start: usize) -> Self {
            Self {
                heap: std::cell::Cell::new(start),
            }
        }
    }

    impl EngineOps for FakeOps {
        fn find_name(&self, _name: &str) -> Option<(u32, u32)> {
            None
        }
        fn fname_to_string(&self, _index: u32, _number: u32) -> Option<String> {
            None
        }
        fn malloc(&self, size: usize) -> Option<usize> {
            let address = self.heap.get();
            self.heap.set((address + (size + 15)) & !15);
            Some(address)
        }
        fn free(&self, _ptr: usize) {}
        fn process_event(&self, _object: usize, _function: usize, _parms: *mut u8) {}
        fn string_to_text(
            &self,
            _layouts: &crate::Layouts,
            _memory: &dyn Memory,
            _text: &str,
        ) -> Option<Vec<u8>> {
            None
        }
        fn text_to_string(
            &self,
            _layouts: &crate::Layouts,
            _memory: &dyn Memory,
            _text: &[u8],
        ) -> Option<String> {
            None
        }
        fn call_step(&self, _step: CallStep) {}
    }

    const LIST: usize = 0x100;

    fn world(names: FNameLayout) -> (FakeMemory, FakeOps, EntryLayout) {
        let memory = FakeMemory(std::cell::RefCell::new(vec![0u8; 0x2000]));
        let layout = EntryLayout::new(names);
        // Start with spare capacity so the first append is in place.
        let data = 0x400usize;
        {
            let mut bytes = memory.0.borrow_mut();
            bytes[LIST..LIST + 8].copy_from_slice(&(data as u64).to_le_bytes());
            bytes[LIST + 8..LIST + 12].copy_from_slice(&0u32.to_le_bytes());
            bytes[LIST + 12..LIST + 16].copy_from_slice(&8u32.to_le_bytes());
        }
        (memory, FakeOps::new(0x1000), layout)
    }

    fn entry(index: u32, serial: u32, name: u32) -> Invocation {
        Invocation::new(index, serial, FNameValue::new(name, 0))
    }

    #[test]
    fn append_reuses_capacity_and_preserves_order() {
        let (memory, ops, layout) = world(FNameLayout::TwoFields);
        append_invocation(
            &memory,
            &ops,
            LIST,
            FNameLayout::TwoFields,
            entry(1, 7, 100),
        )
        .unwrap();
        append_invocation(
            &memory,
            &ops,
            LIST,
            FNameLayout::TwoFields,
            entry(2, 8, 200),
        )
        .unwrap();
        let list = read_list(&memory, LIST).unwrap();
        assert_eq!((list.len, list.max), (2, 8));
        let entries = read_invocations(&memory, LIST, FNameLayout::TwoFields).unwrap();
        assert_eq!(entries[0], entry(1, 7, 100));
        assert_eq!(entries[1], entry(2, 8, 200));
        assert_eq!(entries[0].function, FNameValue::new(100, 0));
        assert_eq!(layout.size, 16);
    }

    #[test]
    fn append_grows_through_engine_allocator_when_capacity_is_full() {
        let (memory, ops, _) = world(FNameLayout::TwoFields);
        memory.0.borrow_mut()[LIST + 12..LIST + 16].copy_from_slice(&0u32.to_le_bytes());
        append_invocation(
            &memory,
            &ops,
            LIST,
            FNameLayout::TwoFields,
            entry(1, 7, 100),
        )
        .unwrap();
        append_invocation(
            &memory,
            &ops,
            LIST,
            FNameLayout::TwoFields,
            entry(2, 8, 200),
        )
        .unwrap();
        let list = read_list(&memory, LIST).unwrap();
        assert_eq!((list.len, list.max), (2, 2));
        assert_eq!(list.data, 0x1010);
        let entries = read_invocations(&memory, LIST, FNameLayout::TwoFields).unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[1], entry(2, 8, 200));
    }

    #[test]
    fn remove_compacts_only_matching_entries() {
        let (memory, ops, _) = world(FNameLayout::TwoFields);
        for invocation in [entry(1, 7, 100), entry(2, 8, 200), entry(1, 9, 100)] {
            append_invocation(&memory, &ops, LIST, FNameLayout::TwoFields, invocation).unwrap();
        }
        let removed = remove_invocations(&memory, LIST, FNameLayout::TwoFields, |entry| {
            entry.same_object(1, 7)
        })
        .unwrap();
        assert_eq!(removed, vec![entry(1, 7, 100)]);
        let entries = read_invocations(&memory, LIST, FNameLayout::TwoFields).unwrap();
        assert_eq!(entries, vec![entry(2, 8, 200), entry(1, 9, 100)]);
        let list = read_list(&memory, LIST).unwrap();
        assert_eq!(list.len, 2);
    }

    #[test]
    fn three_field_fname_round_trips() {
        let (memory, ops, layout) = world(FNameLayout::ThreeFields);
        assert_eq!(layout.size, 20);
        append_invocation(
            &memory,
            &ops,
            LIST,
            FNameLayout::ThreeFields,
            entry(3, 4, 0x55),
        )
        .unwrap();
        let entries = read_invocations(&memory, LIST, FNameLayout::ThreeFields).unwrap();
        assert_eq!(entries, vec![entry(3, 4, 0x55)]);
        let removed = remove_invocations(&memory, LIST, FNameLayout::ThreeFields, |entry| {
            entry.same_object(3, 4)
        })
        .unwrap();
        assert_eq!(removed.len(), 1);
        assert!(read_invocations(&memory, LIST, FNameLayout::ThreeFields)
            .unwrap()
            .is_empty());
    }
}
