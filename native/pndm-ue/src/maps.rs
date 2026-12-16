//! `TMap` / `TSet` storage primitives (M2b).
//!
//! `FScriptMap` and `FScriptSet` share their storage header (0x50 bytes on
//! x64):
//!
//! ```text
//! +0x00 TArray Elements { Data*, Num, Max }
//! +0x10 TBitArray AllocationFlags { inline u32[4], Data*, NumBits, MaxBits }
//! +0x30 int32 FirstFreeIndex, int32 NumFreeIndices
//! +0x38 TSetHash Hash { inline i32, Data*, HashSize }
//! ```
//!
//! A map element is `{ Key, Value, HashNextId, HashIndex }`; a set element is
//! `{ Element, HashNextId, HashIndex }`.  The class-specific offsets come from
//! the calibrated `FProperty` layout, never from a hard-coded engine-version
//! table.  Everything here goes through [`Memory`], so the sparse-slot walk,
//! hashing and growth are unit tested on synthetic memory.
//!
//! The allocation bit array is read from its secondary buffer whenever that
//! pointer is non-null, otherwise from the four inline words.  That is the same
//! predicate `TBitArray::IsValidIndex` uses; it keeps reading correct across
//! the inline -> heap transition.

use pndm_scan::layout::{read_array, read_ptr, read_u16, read_u32, Memory};

use crate::properties::{Property, PropertyKind};

/// `sizeof(FScriptMap) == sizeof(FScriptSet)` on x64.
pub const MAP_SET_HEADER_SIZE: usize = 0x50;

const ELEMENTS_DATA: usize = 0x00;
const ELEMENTS_NUM: usize = 0x08;
const ELEMENTS_MAX: usize = 0x0c;
const ALLOCATION_INLINE: usize = 0x10;
const ALLOCATION_DATA: usize = 0x20;
const ALLOCATION_NUM_BITS: usize = 0x28;
const ALLOCATION_MAX_BITS: usize = 0x2c;
const FIRST_FREE_INDEX: usize = 0x30;
const NUM_FREE_INDICES: usize = 0x34;
const HASH_INLINE: usize = 0x38;
const HASH_DATA: usize = 0x40;
const HASH_SIZE: usize = 0x48;

/// `FScriptSetLayout`: where the hash links sit inside one element slot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ScriptSetLayout {
    /// `FScriptSetLayout::HashNextIdOffset` (element-relative `int32`).
    pub hash_next_id_offset: i32,
    /// `FScriptSetLayout::HashIndexOffset` (element-relative `int32`).
    pub hash_index_offset: i32,
    /// `FScriptSetLayout::Size` (slot stride).
    pub size: i32,
}

impl ScriptSetLayout {
    /// Structural sanity check; `min_payload` is the key/element size.
    pub fn validate(&self, min_payload: usize) -> Result<(), String> {
        if self.size <= 0 {
            return Err(format!("map/set slot size {} is not positive", self.size));
        }
        let size = self.size as usize;
        if size > 0x10000 {
            return Err(format!("map/set slot size {size} is unreasonably large"));
        }
        if size < min_payload {
            return Err(format!(
                "map/set slot size {size} is smaller than its {min_payload}-byte payload"
            ));
        }
        if self.hash_next_id_offset < 0 || self.hash_index_offset < 0 {
            return Err(format!(
                "map/set hash offsets ({}, {}) are negative",
                self.hash_next_id_offset, self.hash_index_offset
            ));
        }
        let next = self.hash_next_id_offset as usize;
        let index = self.hash_index_offset as usize;
        if next < min_payload || index < min_payload {
            return Err(format!(
                "map/set hash offsets ({next}, {index}) overlap the {min_payload}-byte payload"
            ));
        }
        if next.abs_diff(index) < 4 {
            return Err(format!(
                "map/set hash offsets ({next}, {index}) are less than 4 bytes apart"
            ));
        }
        if !next.is_multiple_of(4) || !index.is_multiple_of(4) {
            return Err(format!(
                "map/set hash offsets ({next}, {index}) are not 4-byte aligned"
            ));
        }
        let required = next
            .max(index)
            .checked_add(4)
            .ok_or_else(|| "map/set hash offset range overflows".to_string())?;
        if size < required {
            return Err(format!(
                "map/set slot size {size} cannot hold hash offsets ({next}, {index})"
            ));
        }
        Ok(())
    }
}

/// `FScriptMapLayout`: value offset plus the shared set layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ScriptMapLayout {
    /// `FScriptMapLayout::ValueOffset` (slot-relative).
    pub value_offset: i32,
    /// The key/value slot layout.
    pub set_layout: ScriptSetLayout,
}

impl ScriptMapLayout {
    /// Validate against the key and value property sizes.
    pub fn validate(&self, key_size: usize, value_size: usize) -> Result<(), String> {
        if self.value_offset <= 0 {
            return Err(format!(
                "map value offset {} is not positive",
                self.value_offset
            ));
        }
        let value_offset = self.value_offset as usize;
        if value_offset < key_size {
            return Err(format!(
                "map value offset {value_offset} overlaps its {key_size}-byte key"
            ));
        }
        let end = value_offset
            .checked_add(value_size)
            .ok_or_else(|| "map value range overflows".to_string())?;
        if end > self.set_layout.size.max(0) as usize {
            return Err(format!(
                "map value at {}+{} does not fit slot size {}",
                self.value_offset, value_size, self.set_layout.size
            ));
        }
        // Both payloads must end before the hash links.
        self.set_layout.validate(end)?;
        Ok(())
    }
}

/// Calibrated key/value metadata of a live `FMapProperty`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MapPropertyLayout {
    pub key: Property,
    pub value: Property,
    pub layout: ScriptMapLayout,
}

/// Calibrated element metadata of a live `FSetProperty`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SetPropertyLayout {
    pub element: Property,
    pub layout: ScriptSetLayout,
}

/// The shared `FScriptMap`/`FScriptSet` header read from live memory.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MapSetHeader {
    pub data: usize,
    pub num: u32,
    pub max: u32,
    pub allocation_inline: [u32; 4],
    pub allocation_data: usize,
    pub num_bits: u32,
    pub max_bits: u32,
    pub first_free_index: i32,
    pub num_free_indices: i32,
    pub hash_inline: u32,
    pub hash_data: usize,
    pub hash_size: u32,
}

impl MapSetHeader {
    /// Number of live entries (`Num - NumFreeIndices`).
    pub fn live_len(&self) -> u32 {
        self.num.saturating_sub(self.num_free_indices.max(0) as u32)
    }

    /// Raw allocation word for slot `index`.
    pub fn allocation_word(&self, memory: &dyn Memory, index: u32) -> Option<u32> {
        if index >= self.num_bits {
            return None;
        }
        let word = index / 32;
        if self.allocation_data != 0 {
            read_u32(memory, self.allocation_data.checked_add(word as usize * 4)?)
        } else {
            self.allocation_inline.get(word as usize).copied()
        }
    }

    /// Is sparse slot `index` allocated?
    pub fn is_allocated(&self, memory: &dyn Memory, index: u32) -> bool {
        self.allocation_word(memory, index)
            .is_some_and(|word| word & (1u32 << (index % 32)) != 0)
    }

    /// Hash bucket head, or `None` when the bucket/table is unreadable.
    pub fn hash_entry(&self, memory: &dyn Memory, bucket: u32) -> Option<i32> {
        if bucket >= self.hash_size {
            return None;
        }
        if self.hash_size <= 1 {
            Some(self.hash_inline as i32)
        } else if self.hash_data == 0 {
            None
        } else {
            read_u32(memory, self.hash_data.checked_add(bucket as usize * 4)?)
                .map(|value| value as i32)
        }
    }
}

/// Write a hash bucket head (the inline element when `HashSize == 1`).
pub fn write_hash_entry(
    memory: &dyn Memory,
    map_address: usize,
    header: &MapSetHeader,
    bucket: u32,
    value: i32,
) -> Result<(), String> {
    if bucket >= header.hash_size || header.hash_size == 0 {
        return Err(format!(
            "TMap.Add: bucket {bucket} is outside HashSize {}",
            header.hash_size
        ));
    }
    let address = if header.hash_size <= 1 {
        map_address
            .checked_add(HASH_INLINE)
            .ok_or_else(|| "map hash address overflows".to_string())?
    } else {
        if header.hash_data == 0 {
            return Err("TMap.Add: HashData is null while HashSize > 1".to_string());
        }
        header
            .hash_data
            .checked_add(bucket as usize * 4)
            .ok_or_else(|| "map hash address overflows".to_string())?
    };
    memory
        .write_into(address, &value.to_le_bytes())
        .then_some(())
        .ok_or_else(|| "cannot write the map hash bucket head".to_string())
}

/// Clear one allocation bit after removing a sparse slot.
pub fn clear_allocation_bit(
    memory: &dyn Memory,
    map_address: usize,
    header: &MapSetHeader,
    index: u32,
) -> Result<(), String> {
    if index >= header.num_bits {
        return Err(format!("allocation bit {index} is outside NumBits {}", header.num_bits));
    }
    let word_index = (index / 32) as usize;
    let byte_offset = word_index.checked_mul(4).ok_or("allocation word offset overflows")?;
    let mask = 1u32 << (index % 32);
    let address = if header.allocation_data != 0 {
        header
            .allocation_data
            .checked_add(byte_offset)
            .ok_or("allocation bit address overflows")?
    } else {
        map_address
            .checked_add(ALLOCATION_INLINE)
            .and_then(|base| base.checked_add(byte_offset))
            .ok_or("inline allocation bit address overflows")?
    };
    let current = read_u32(memory, address)
        .ok_or_else(|| format!("allocation bit word at {address:#x} is unreadable"))?;
    let value = current & !mask;
    memory
        .write_into(address, &value.to_le_bytes())
        .then_some(())
        .ok_or_else(|| format!("cannot clear allocation bit at {address:#x}"))
}

/// Read the shared header at `map_address`.
pub fn read_header(memory: &dyn Memory, map_address: usize) -> Result<MapSetHeader, String> {
    let read = |offset: usize| {
        map_address
            .checked_add(offset)
            .ok_or_else(|| "map/set address overflows".to_string())
    };
    let data = read_ptr(memory, read(ELEMENTS_DATA)?)
        .ok_or_else(|| "map/set element data is unreadable".to_string())?;
    let u32_at = |offset: usize| {
        read(offset).and_then(|address| {
            read_u32(memory, address)
                .ok_or_else(|| format!("map/set field at {offset:#x} is unreadable"))
        })
    };
    let ptr_at = |offset: usize| {
        read(offset).and_then(|address| {
            read_ptr(memory, address)
                .ok_or_else(|| format!("map/set pointer at {offset:#x} is unreadable"))
        })
    };
    let mut allocation_inline = [0u32; 4];
    for (index, word) in allocation_inline.iter_mut().enumerate() {
        *word = u32_at(ALLOCATION_INLINE + index * 4)?;
    }
    Ok(MapSetHeader {
        data,
        num: u32_at(ELEMENTS_NUM)?,
        max: u32_at(ELEMENTS_MAX)?,
        allocation_inline,
        allocation_data: ptr_at(ALLOCATION_DATA)?,
        num_bits: u32_at(ALLOCATION_NUM_BITS)?,
        max_bits: u32_at(ALLOCATION_MAX_BITS)?,
        first_free_index: u32_at(FIRST_FREE_INDEX)? as i32,
        num_free_indices: u32_at(NUM_FREE_INDICES)? as i32,
        hash_inline: u32_at(HASH_INLINE)?,
        hash_data: ptr_at(HASH_DATA)?,
        hash_size: u32_at(HASH_SIZE)?,
    })
}

/// Address of sparse slot `index`.
pub fn slot_address(header: &MapSetHeader, slot_size: usize, index: u32) -> Result<usize, String> {
    if index >= header.num {
        return Err(format!(
            "map/set slot {index} is outside Num {}",
            header.num
        ));
    }
    if slot_size == 0 {
        return Err("map/set slot size is zero".to_string());
    }
    header
        .data
        .checked_add(index as usize * slot_size)
        .ok_or_else(|| "map/set slot address overflows".to_string())
}

/// Sparse slot indices with their allocation bit set, in ascending order.
pub fn allocated_slots(memory: &dyn Memory, map_address: usize) -> Result<Vec<u32>, String> {
    let header = read_header(memory, map_address)?;
    allocated_slots_with_header(memory, &header)
}

/// Same as [`allocated_slots`] for an already-read header.
pub fn allocated_slots_with_header(
    memory: &dyn Memory,
    header: &MapSetHeader,
) -> Result<Vec<u32>, String> {
    let mut slots = Vec::with_capacity(header.live_len() as usize);
    for index in 0..header.num {
        let word = header
            .allocation_word(memory, index)
            .ok_or_else(|| format!("map/set allocation word for slot {index} is unreadable"))?;
        if word & (1u32 << (index % 32)) != 0 {
            slots.push(index);
        }
    }
    Ok(slots)
}

/// Result of appending one slot.
#[derive(Debug, Clone, Copy)]
pub struct AppendedSlot {
    pub index: u32,
    pub address: usize,
    /// Header as it was before the append (the hash table is unchanged).
    pub previous: MapSetHeader,
}

/// Append a new slot at `Num`, growing the element array and allocation bits.
///
/// `allocate` must return engine-owned memory (the loader passes `GMalloc`);
/// the old buffer is intentionally not freed.  This is the same ownership rule
/// as `array_push`: M6 only releases memory it allocated itself, and the engine
/// may still own the old storage.
///
/// `fill` writes the key/value/hash fields into the new slot in the **new**
/// buffer.  The live map header is only published after `fill` and the bit-array
/// preparation both succeed; a failure leaves the live map untouched (the new
/// engine allocations are intentionally leaked).
pub fn append_slot(
    memory: &dyn Memory,
    map_address: usize,
    slot_size: usize,
    allocate: &mut dyn FnMut(usize) -> Option<usize>,
    fill: impl FnOnce(usize) -> Result<(), String>,
) -> Result<AppendedSlot, String> {
    if slot_size == 0 {
        return Err("map/set slot size is zero".to_string());
    }
    let header = read_header(memory, map_address)?;
    let new_index = header.num;
    let new_num = header
        .num
        .checked_add(1)
        .ok_or_else(|| "map/set element count overflows".to_string())?;
    let new_bytes = (new_num as usize)
        .checked_mul(slot_size)
        .ok_or_else(|| "map/set element allocation overflows".to_string())?;
    let new_data =
        allocate(new_bytes).ok_or_else(|| "GMalloc failed for TMap/TSet growth".to_string())?;

    if header.num > 0 {
        if header.data == 0 {
            return Err("map/set data pointer is null but Num is nonzero".to_string());
        }
        let old_bytes = header.num as usize * slot_size;
        let mut bytes = vec![0u8; old_bytes];
        if !memory.read_into(header.data, &mut bytes) {
            return Err("cannot copy the existing map/set contents".to_string());
        }
        if !memory.write_into(new_data, &bytes) {
            return Err("cannot write the new map/set contents".to_string());
        }
    }
    let slot_address = new_data
        .checked_add(header.num as usize * slot_size)
        .ok_or_else(|| "map/set slot address overflows".to_string())?;
    if !memory.write_into(slot_address, &vec![0u8; slot_size]) {
        return Err("cannot zero the new map/set slot".to_string());
    }

    let write_u32 = |offset: usize, value: u32| -> Result<(), String> {
        let address = map_address
            .checked_add(offset)
            .ok_or_else(|| "map/set address overflows".to_string())?;
        memory
            .write_into(address, &value.to_le_bytes())
            .then_some(())
            .ok_or_else(|| format!("cannot write map/set field at {offset:#x}"))
    };
    let write_ptr = |offset: usize, value: usize| -> Result<(), String> {
        let address = map_address
            .checked_add(offset)
            .ok_or_else(|| "map/set address overflows".to_string())?;
        memory
            .write_into(address, &(value as u64).to_le_bytes())
            .then_some(())
            .ok_or_else(|| format!("cannot write map/set pointer at {offset:#x}"))
    };

    /// Where the new allocation bit lives; prepared without touching the live
    /// header and written only during commit.
    enum BitCommit {
        Inline {
            offset: usize,
            value: u32,
            max_bits: Option<u32>,
            num_bits: u32,
        },
        NewSecondary {
            data: usize,
            max_bits: u32,
            num_bits: u32,
        },
        ExistingSecondary {
            address: usize,
            value: u32,
            num_bits: u32,
        },
    }

    let num_bits = header.num_bits.max(new_num);
    let mut inline = header.allocation_inline;
    let mut secondary = header.allocation_data;
    let mut max_bits = header.max_bits;
    let bits = if new_index < 128 && secondary == 0 {
        let word = (new_index / 32) as usize;
        inline[word] |= 1u32 << (new_index % 32);
        // The four inline words are the full 128-bit capacity even when the
        // engine left MaxBits zero on a never-used map.
        max_bits = header.max_bits.max(128).max(new_num);
        BitCommit::Inline {
            offset: ALLOCATION_INLINE + word * 4,
            value: inline[word],
            max_bits: (max_bits != header.max_bits).then_some(max_bits),
            num_bits,
        }
    } else {
        let words_needed = ((new_index as usize) + 1).div_ceil(32);
        let bit = 1u32 << (new_index % 32);
        if secondary == 0 {
            let words = words_needed.max(4);
            let bytes = words * 4;
            let data = allocate(bytes)
                .ok_or_else(|| "GMalloc failed for the allocation bit array".to_string())?;
            let mut buffer = vec![0u8; bytes];
            for (index, word) in inline.iter().enumerate().take(words) {
                buffer[index * 4..index * 4 + 4].copy_from_slice(&word.to_le_bytes());
            }
            let word = new_index / 32;
            let offset = word as usize * 4;
            let value = u32::from_le_bytes(
                buffer[offset..offset + 4]
                    .try_into()
                    .expect("four-byte allocation word"),
            ) | bit;
            buffer[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
            if !memory.write_into(data, &buffer) {
                return Err("cannot initialise the allocation bit array".to_string());
            }
            secondary = data;
            max_bits = (words * 32) as u32;
            BitCommit::NewSecondary {
                data: secondary,
                max_bits,
                num_bits,
            }
        } else if max_bits < new_num {
            let old_words = ((header.num_bits as usize).div_ceil(32))
                .max((header.max_bits as usize).div_ceil(32))
                .max(1);
            let words = words_needed.max(old_words);
            let old_bytes = old_words * 4;
            let mut buffer = vec![0u8; words * 4];
            if !memory.read_into(secondary, &mut buffer[..old_bytes]) {
                return Err("cannot read the existing allocation bit array".to_string());
            }
            let word = new_index / 32;
            let offset = word as usize * 4;
            let value = u32::from_le_bytes(
                buffer[offset..offset + 4]
                    .try_into()
                    .expect("four-byte allocation word"),
            ) | bit;
            buffer[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
            let data = allocate(words * 4)
                .ok_or_else(|| "GMalloc failed for the allocation bit array".to_string())?;
            if !memory.write_into(data, &buffer) {
                return Err("cannot grow the allocation bit array".to_string());
            }
            secondary = data;
            max_bits = (words * 32) as u32;
            BitCommit::NewSecondary {
                data: secondary,
                max_bits,
                num_bits,
            }
        } else {
            // The existing secondary buffer has room; only the one bit is
            // prepared now and written during commit.
            let word = new_index / 32;
            let address = secondary
                .checked_add(word as usize * 4)
                .ok_or_else(|| "allocation bit word address overflows".to_string())?;
            let value = read_u32(memory, address).unwrap_or(0) | bit;
            BitCommit::ExistingSecondary {
                address,
                value,
                num_bits,
            }
        }
    };

    // Everything below happens in the new buffers; a failure here still leaves
    // the live header untouched.
    fill(slot_address)?;

    // Commit.  Allocation bits first (the new slot index is beyond the old
    // `Num`, so readers ignore it), then the data pointer, then Num/Max.
    match bits {
        BitCommit::Inline {
            offset,
            value,
            max_bits,
            num_bits,
        } => {
            write_u32(offset, value)?;
            write_u32(ALLOCATION_NUM_BITS, num_bits)?;
            if let Some(max_bits) = max_bits {
                write_u32(ALLOCATION_MAX_BITS, max_bits)?;
            }
        }
        BitCommit::NewSecondary {
            data,
            max_bits,
            num_bits,
        } => {
            write_ptr(ALLOCATION_DATA, data)?;
            write_u32(ALLOCATION_MAX_BITS, max_bits)?;
            write_u32(ALLOCATION_NUM_BITS, num_bits)?;
        }
        BitCommit::ExistingSecondary {
            address,
            value,
            num_bits,
        } => {
            if !memory.write_into(address, &value.to_le_bytes()) {
                return Err("cannot set the allocation bit".to_string());
            }
            write_u32(ALLOCATION_NUM_BITS, num_bits)?;
        }
    }

    write_ptr(ELEMENTS_DATA, new_data)?;
    write_u32(ELEMENTS_NUM, new_num)?;
    write_u32(ELEMENTS_MAX, new_num)?;

    Ok(AppendedSlot {
        index: new_index,
        address: slot_address,
        previous: header,
    })
}

/// `GetTypeHash(int64/uint64 ...)`: low 32 bits plus high 32 bits * 23.
pub fn hash_u64(value: u64) -> u32 {
    (value as u32).wrapping_add(((value >> 32) as u32).wrapping_mul(23))
}

/// UE 5.8 `HashCombineFast`: `A ^ (B + 0x9e3779b9 + (A << 6) + (A >> 2))`.
pub fn hash_combine_fast(a: u32, b: u32) -> u32 {
    a ^ b
        .wrapping_add(0x9e37_79b9)
        .wrapping_add(a << 6)
        .wrapping_add(a >> 2)
}

/// `GetTypeHash(FName)`: UE 5.8 hashes the `FNameEntryId` with `HashCombineFast(id, id)`
/// and adds the instance number (`GetTypeHash(FNameEntryId) + Number`).
pub fn hash_name(comparison_index: u32, number: u32) -> u32 {
    hash_combine_fast(comparison_index, comparison_index).wrapping_add(number)
}

/// UE5 `PointerHash`: shift off the alignment bits, then fold high * 23.
pub fn hash_pointer(pointer: usize) -> u32 {
    let value = (pointer as u64) >> 4;
    (value as u32).wrapping_add(((value >> 32) as u32).wrapping_mul(23))
}

/// Hash an existing key read directly from its map slot.
pub fn key_hash_memory(
    kind: &PropertyKind,
    element_size: usize,
    memory: &dyn Memory,
    address: usize,
) -> Result<u32, String> {
    let unsupported = || format!("TMap.Add: key type {kind} not supported");
    let read_u8 = || {
        read_array::<1>(memory, address)
            .map(|bytes| bytes[0])
            .ok_or_else(|| "key is unreadable".to_string())
    };
    let read_u16_value =
        || read_u16(memory, address).ok_or_else(|| "key is unreadable".to_string());
    Ok(match kind {
        PropertyKind::Int8 => (i32::from(read_u8()? as i8)) as u32,
        PropertyKind::Int16 => (i32::from(read_u16_value()? as i16)) as u32,
        PropertyKind::Int32 => {
            read_u32(memory, address).ok_or_else(|| "key is unreadable".to_string())?
        }
        PropertyKind::UInt16 => u32::from(read_u16_value()?),
        PropertyKind::UInt32 => {
            read_u32(memory, address).ok_or_else(|| "key is unreadable".to_string())?
        }
        PropertyKind::Byte => u32::from(read_u8()?),
        PropertyKind::Enum => match element_size {
            1 => u32::from(read_u8()?),
            2 => u32::from(read_u16_value()?),
            4 => read_u32(memory, address).ok_or_else(|| "key is unreadable".to_string())?,
            8 => read_u64_or(memory, address)? as u32,
            _ => return Err(unsupported()),
        },
        PropertyKind::Int64 | PropertyKind::UInt64 => read_u64_or(memory, address).map(hash_u64)?,
        PropertyKind::Name => {
            let index = read_u32(memory, address).ok_or_else(|| "key is unreadable".to_string())?;
            let number =
                read_u32(memory, address + 4).ok_or_else(|| "key is unreadable".to_string())?;
            hash_name(index, number)
        }
        PropertyKind::Object | PropertyKind::Class => read_ptr(memory, address)
            .ok_or_else(|| "key is unreadable".to_string())
            .map(hash_pointer)?,
        _ => return Err(unsupported()),
    })
}

fn read_u64_or(memory: &dyn Memory, address: usize) -> Result<u64, String> {
    let mut bytes = [0u8; 8];
    memory
        .read_into(address, &mut bytes)
        .then(|| u64::from_le_bytes(bytes))
        .ok_or_else(|| "key is unreadable".to_string())
}

/// Verify that every allocated slot is reachable through the map's hash table.
///
/// `hash_at` hashes the key at a slot address.  Any slot that is not found in
/// its own bucket chain means our layout or hash implementation does not match
/// the engine's, so the caller must refuse to mutate the map.
pub fn verify_hash_chain(
    memory: &dyn Memory,
    header: &MapSetHeader,
    set_layout: ScriptSetLayout,
    mut hash_at: impl FnMut(usize) -> Result<u32, String>,
) -> Result<(), String> {
    const MISMATCH: &str = "TMap.Add: hash layout mismatch, refusing to write";
    if header.hash_size == 0 {
        return Err("TMap.Add: map has no hash table yet, refusing to insert".to_string());
    }
    set_layout.validate(0)?;
    let size = set_layout.size as usize;
    let mask = header.hash_size - 1;
    for slot in allocated_slots_with_header(memory, header)? {
        let address = slot_address(header, size, slot)?;
        let bucket = hash_at(address)? & mask;
        let mut current = header.hash_entry(memory, bucket).unwrap_or(-1);
        let mut found = false;
        for _ in 0..header.num.max(1) {
            if current < 0 {
                break;
            }
            let index = current as u32;
            if index == slot {
                found = true;
                break;
            }
            if index >= header.num {
                break;
            }
            let next_address = slot_address(header, size, index)?
                .checked_add(set_layout.hash_next_id_offset as usize)
                .ok_or_else(|| MISMATCH.to_string())?;
            current = read_u32(memory, next_address)
                .map(|value| value as i32)
                .ok_or_else(|| MISMATCH.to_string())?;
        }
        if !found {
            return Err(MISMATCH.to_string());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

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

    #[test]
    fn clear_allocation_bit_clears_inline_words() {
        let memory = FakeMemory(RefCell::new(vec![0u8; 0x100]));
        memory.write_into(0x10 + ALLOCATION_INLINE, &0xffff_ffffu32.to_le_bytes());
        memory.write_into(0x10 + ALLOCATION_INLINE + 4, &0x0000_0003u32.to_le_bytes());
        let header = MapSetHeader {
            data: 0,
            num: 0,
            max: 0,
            allocation_inline: [0xffff_ffff, 3, 0, 0],
            allocation_data: 0,
            num_bits: 128,
            max_bits: 128,
            first_free_index: -1,
            num_free_indices: 0,
            hash_inline: 0,
            hash_data: 0,
            hash_size: 0,
        };
        clear_allocation_bit(&memory, 0x10, &header, 5).unwrap();
        clear_allocation_bit(&memory, 0x10, &header, 33).unwrap();
        assert_eq!(read_u32(&memory, 0x10 + ALLOCATION_INLINE), Some(0xffff_ffdf));
        assert_eq!(read_u32(&memory, 0x10 + ALLOCATION_INLINE + 4), Some(0x1));
        assert!(clear_allocation_bit(&memory, 0x10, &header, 128).is_err());
    }

    #[test]
    fn clear_allocation_bit_clears_secondary_words() {
        let memory = FakeMemory(RefCell::new(vec![0u8; 0x100]));
        memory.write_into(0x80, &0x0000_0101u32.to_le_bytes());
        let header = MapSetHeader {
            data: 0,
            num: 0,
            max: 0,
            allocation_inline: [0; 4],
            allocation_data: 0x80,
            num_bits: 64,
            max_bits: 64,
            first_free_index: -1,
            num_free_indices: 0,
            hash_inline: 0,
            hash_data: 0,
            hash_size: 0,
        };
        clear_allocation_bit(&memory, 0x10, &header, 0).unwrap();
        assert_eq!(read_u32(&memory, 0x80), Some(0x0000_0100));
        clear_allocation_bit(&memory, 0x10, &header, 8).unwrap();
        assert_eq!(read_u32(&memory, 0x80), Some(0));
    }
}
