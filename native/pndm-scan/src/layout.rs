//! Self-calibrating `FUObjectArray` layout discovery.
//!
//! `GUObjectArray` is a global of type `FUObjectArray`.  Its member offsets are
//! not guaranteed to survive an engine update (UE 5.8 moved things relative to
//! the UE5 table we assumed), so instead of hard-coding them we locate the
//! embedded `FChunkedFixedUObjectArray` in the first `0x80` bytes:
//!
//! ```text
//! struct FChunkedFixedUObjectArray {
//!     FUObjectItem** Objects;          // +0x00  (or later, if shifted)
//!     FUObjectItem*  PreAllocatedObjects; // +0x08  (present in stock UE5)
//!     int32 MaxElements;               // +0x10  (or +0x08 without the above)
//!     int32 NumElements;               // +0x14  (or +0x0c)
//!     int32 MaxChunks;                 // +0x18  (or +0x10)
//!     int32 NumChunks;                 // +0x1c  (or +0x14)
//! };
//! ```
//!
//! Builds differ in the order of each pair, so both `(Max, Num)` and
//! `(Num, Max)` are tried for the element pair and for the chunk pair.  A
//! candidate is only accepted when every field is plausible *and* the chunk
//! table points at a chunk whose item layout can be recovered.  Besides the
//! stride (`0x18`, `0x10` or `0x20`) the offset of the `Object` pointer inside
//! the item differs: stock builds keep it at `+0x00`, UE 5.8 at `+0x08` behind
//! a 32-bit index/flags pair.  16 consecutive items must be readable (null
//! allowed) and every non-null object's `InternalIndex` (at `+0xc`) must match
//! its slot, so slots 1 and 2 must carry indexes 1 and 2 whenever the array
//! holds more than two objects.  Among plausible candidates, the one satisfying
//! `MaxElements == MaxChunks * 65536` is preferred.
//!
//! All reads go through the [`Memory`] trait so the detection logic is unit
//! tested on synthetic buffers on any host, while the loader plugs in guarded
//! live-process reads.

use serde::{Deserialize, Serialize};

/// `FChunkedFixedUObjectArray::NumElementsPerChunk` (64 Ki items).
pub const CHUNK_SIZE: u32 = 64 * 1024;

/// Upper bound for a plausible `MaxElements` (and `MaxChunks`).
pub const MAX_ELEMENTS_LIMIT: u32 = 64 * 1024 * 1024;

/// The bytes of `GUObjectArray` we inspect (and log) during calibration.
pub const HEADER_LEN: usize = 0x80;

/// Highest 8-byte-aligned offset that can hold `Objects` while the remaining
/// fields still fit in [`HEADER_LEN`].
pub const MAX_OBJECTS_OFFSET: usize = 0x60;

/// Candidate `FUObjectItem` strides, in preference order (stock UE5 is `0x18`).
pub const ITEM_SIZES: [u32; 3] = [0x18, 0x10, 0x20];

/// Candidate `(item stride, Object pointer offset)` pairs, in preference order.
///
/// UE 5.8 keeps the `Object` pointer at `+0x08`; older builds keep it at
/// `+0x00`.
pub const ITEM_LAYOUTS: [(u32, u32); 6] = [
    (0x18, 0),
    (0x18, 0x08),
    (0x10, 0),
    (0x10, 0x08),
    (0x20, 0),
    (0x20, 0x08),
];

/// Guarded memory access used by the layout detector.
///
/// Implementations must never fault: an unreadable range returns `false` from
/// [`Memory::read_into`] (and `None` from the convenience helpers).
pub trait Memory {
    /// Copy `buf.len()` bytes from `addr`; `false` if any byte is unreadable.
    fn read_into(&self, addr: usize, buf: &mut [u8]) -> bool;

    /// Copy `buf` to `addr`; `false` if any byte is not writable.
    ///
    /// Read-only views (the default) refuse every write, so the reflection
    /// layer can keep using `&dyn Memory` and only the live process and the
    /// synthetic test worlds implement writes.
    fn write_into(&self, _addr: usize, _buf: &[u8]) -> bool {
        false
    }
}

/// Read a fixed-size array.
pub fn read_array<const N: usize>(mem: &dyn Memory, addr: usize) -> Option<[u8; N]> {
    let mut buf = [0u8; N];
    mem.read_into(addr, &mut buf).then_some(buf)
}

pub fn read_u16(mem: &dyn Memory, addr: usize) -> Option<u16> {
    read_array::<2>(mem, addr).map(u16::from_le_bytes)
}

pub fn read_u32(mem: &dyn Memory, addr: usize) -> Option<u32> {
    read_array::<4>(mem, addr).map(u32::from_le_bytes)
}

pub fn read_u64(mem: &dyn Memory, addr: usize) -> Option<u64> {
    read_array::<8>(mem, addr).map(u64::from_le_bytes)
}

pub fn read_ptr(mem: &dyn Memory, addr: usize) -> Option<usize> {
    read_u64(mem, addr).and_then(|v| usize::try_from(v).ok())
}

/// Detected offsets inside `FUObjectArray` plus the item stride.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct GUObjectArrayLayout {
    /// `FUObjectArray + objects_offset` holds `FUObjectItem** Objects`.
    pub objects_offset: u32,
    /// Offset of `FChunkedFixedUObjectArray::NumElements` from `FUObjectArray`.
    pub num_elements_offset: u32,
    /// Offset of `FChunkedFixedUObjectArray::MaxElements` from `FUObjectArray`.
    pub max_elements_offset: u32,
    /// Offset of `FChunkedFixedUObjectArray::NumChunks` from `FUObjectArray`.
    pub num_chunks_offset: u32,
    /// Offset of `FChunkedFixedUObjectArray::MaxChunks` from `FUObjectArray`.
    pub max_chunks_offset: u32,
    /// Size of one `FUObjectItem` (`0x18`, `0x10` or `0x20`).
    pub item_size: u32,
    /// Offset of the `Object` pointer inside one `FUObjectItem` (`0x00` or
    /// `0x08`).
    #[serde(default)]
    pub object_offset: u32,
    /// Elements per chunk (`FChunkedFixedUObjectArray::NumElementsPerChunk`).
    pub chunk_size: u32,
}

/// Offsets of the `UObject` fields the loader dumps after calibration.
///
/// These are UE5 defaults; milestone M2 calibrates them against the live
/// process.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct UObjectLayout {
    /// `UObjectBase::vtable`.
    pub vtable: u32,
    /// `UObjectBase::ObjectFlags`.
    pub flags: u32,
    /// `UObjectBase::InternalIndex`.
    pub index: u32,
    /// `UObjectBase::ClassPrivate`.
    pub class: u32,
    /// `UObjectBase::Name` (an `FName`: `ComparisonIndex` then `Number`).
    pub name: u32,
    /// `UObjectBase::OuterPrivate`.
    pub outer: u32,
}

impl Default for UObjectLayout {
    fn default() -> Self {
        Self {
            vtable: 0x00,
            flags: 0x08,
            index: 0x0c,
            class: 0x10,
            name: 0x18,
            outer: 0x20,
        }
    }
}

/// Result of a successful calibration.
#[derive(Debug, Clone, Copy)]
pub struct Detection {
    pub layout: GUObjectArrayLayout,
    pub num_elements: u32,
    pub max_elements: u32,
    pub num_chunks: u32,
    pub max_chunks: u32,
}

/// Read the first [`HEADER_LEN`] bytes at `base` (guarded).
pub fn snapshot_header(mem: &dyn Memory, base: usize) -> Option<[u8; HEADER_LEN]> {
    read_array::<HEADER_LEN>(mem, base)
}

/// Search `header` (the first [`HEADER_LEN`] bytes at `base`) for a plausible
/// `FChunkedFixedUObjectArray`.
pub fn detect_in(
    mem: &dyn Memory,
    base: usize,
    header: &[u8; HEADER_LEN],
) -> Result<Detection, String> {
    let mut last_error = String::from("no candidate");
    // Errors from every candidate whose `Objects` pointer is usable.  The last
    // candidate scanned (`+0x60`) often has no valid pointer at all, so keeping
    // only its message hides why the real candidate failed.
    let mut candidate_errors: Vec<String> = Vec::new();
    let mut weak: Option<Detection> = None;
    for objects_offset in (0..=MAX_OBJECTS_OFFSET).step_by(8) {
        let objects_valid = header_ptr(header, objects_offset)
            .is_some_and(|objects| objects != 0 && objects % 8 == 0);
        // Stock UE5 keeps `PreAllocatedObjects` between `Objects` and
        // `MaxElements`; some builds/templates omit it.
        for prealloc in [true, false] {
            // UE orders these pairs `(Max, Num)` in stock builds; at least one
            // shipped build (UE 5.8) writes `(Num, Max)` for both.
            for element_num_first in [false, true] {
                for chunk_num_first in [false, true] {
                    match candidate(
                        mem,
                        header,
                        objects_offset,
                        prealloc,
                        element_num_first,
                        chunk_num_first,
                    ) {
                        // `MaxElements == MaxChunks * 65536` uniquely pins the
                        // field order, so take such a candidate immediately.
                        Ok((detection, true)) => return Ok(detection),
                        Ok((detection, false)) => {
                            weak.get_or_insert(detection);
                        }
                        Err(err) => {
                            if objects_valid && !candidate_errors.contains(&err) {
                                candidate_errors.push(err.clone());
                            }
                            last_error = err;
                        }
                    };
                }
            }
        }
    }
    if let Some(detection) = weak {
        return Ok(detection);
    }
    let details = if candidate_errors.is_empty() {
        last_error
    } else {
        candidate_errors.join("; ")
    };
    Err(format!(
        "no plausible FUObjectArray layout in GUObjectArray at {base:#x}[0x0..0x{MAX_OBJECTS_OFFSET:02x}+0x20] ({details})"
    ))
}

/// Convenience wrapper: snapshot the header and calibrate in one call.
pub fn detect_layout(mem: &dyn Memory, base: usize) -> Result<Detection, String> {
    let header = snapshot_header(mem, base)
        .ok_or_else(|| format!("cannot read first 0x80 bytes at GUObjectArray {base:#x}"))?;
    detect_in(mem, base, &header)
}

fn candidate(
    mem: &dyn Memory,
    header: &[u8; HEADER_LEN],
    objects_offset: usize,
    prealloc: bool,
    element_num_first: bool,
    chunk_num_first: bool,
) -> Result<(Detection, bool), String> {
    let objects = header_ptr(header, objects_offset)
        .ok_or_else(|| format!("Objects pointer missing at +0x{objects_offset:x}"))?;
    if objects == 0 || objects % 8 != 0 {
        return Err(format!(
            "Objects at +0x{objects_offset:x} is not an aligned pointer ({objects:#x})"
        ));
    }
    let chunk0 = read_ptr(mem, objects)
        .ok_or_else(|| format!("chunk table at {objects:#x} is unreadable"))?;
    if chunk0 == 0 || chunk0 % 8 != 0 {
        return Err(format!(
            "chunk 0 at Objects[0] is not an aligned pointer ({chunk0:#x})"
        ));
    }
    if read_ptr(mem, chunk0).is_none() {
        return Err(format!("chunk 0 at {chunk0:#x} is unreadable"));
    }

    // The element pair starts after `Objects` and the optional
    // `PreAllocatedObjects`; the chunk pair follows it.
    let elements_base = objects_offset + if prealloc { 0x10 } else { 0x08 };
    let (max_elements_offset, num_elements_offset) = if element_num_first {
        (elements_base + 4, elements_base)
    } else {
        (elements_base, elements_base + 4)
    };
    let chunks_base = elements_base + 8;
    let (max_chunks_offset, num_chunks_offset) = if chunk_num_first {
        (chunks_base + 4, chunks_base)
    } else {
        (chunks_base, chunks_base + 4)
    };

    let max_elements = header_u32(header, max_elements_offset)
        .ok_or_else(|| format!("MaxElements missing at +0x{max_elements_offset:x}"))?;
    let num_elements = header_u32(header, num_elements_offset)
        .ok_or_else(|| format!("NumElements missing at +0x{num_elements_offset:x}"))?;
    let max_chunks = header_u32(header, max_chunks_offset)
        .ok_or_else(|| format!("MaxChunks missing at +0x{max_chunks_offset:x}"))?;
    let num_chunks = header_u32(header, num_chunks_offset)
        .ok_or_else(|| format!("NumChunks missing at +0x{num_chunks_offset:x}"))?;

    if !plausible_counts(max_elements, num_elements, max_chunks, num_chunks) {
        return Err(format!(
            "implausible counts (NumElements={num_elements}, MaxElements={max_elements}, NumChunks={num_chunks}, MaxChunks={max_chunks})"
        ));
    }

    let (item_size, object_offset) =
        detect_item_layout(mem, chunk0, num_elements).ok_or_else(|| {
            format!("no FUObjectItem layout among {ITEM_LAYOUTS:?} matches chunk 0 at {chunk0:#x}")
        })?;

    let strong = u64::from(max_elements) == u64::from(max_chunks) * u64::from(CHUNK_SIZE);

    Ok((
        Detection {
            layout: GUObjectArrayLayout {
                objects_offset: objects_offset as u32,
                num_elements_offset: num_elements_offset as u32,
                max_elements_offset: max_elements_offset as u32,
                num_chunks_offset: num_chunks_offset as u32,
                max_chunks_offset: max_chunks_offset as u32,
                item_size,
                object_offset,
                chunk_size: CHUNK_SIZE,
            },
            num_elements,
            max_elements,
            num_chunks,
            max_chunks,
        },
        strong,
    ))
}

/// The invariants the chunked array must satisfy once the engine is up.
fn plausible_counts(
    max_elements: u32,
    num_elements: u32,
    max_chunks: u32,
    num_chunks: u32,
) -> bool {
    if num_elements == 0
        || num_elements > max_elements
        || max_elements > MAX_ELEMENTS_LIMIT
        || num_chunks == 0
        || num_chunks > max_chunks
        || max_chunks > MAX_ELEMENTS_LIMIT
    {
        return false;
    }
    let expected = num_elements.div_ceil(CHUNK_SIZE);
    num_chunks.abs_diff(expected) <= 1
}

/// Recover the `FUObjectItem` stride and `Object` pointer offset from chunk 0.
///
/// Items 0..16 must have readable `Object` pointers (null allowed), every
/// non-null object's `UObject::InternalIndex` must equal its slot index, and
/// slots 1 and 2 must be non-null when the array holds more than two objects.
fn detect_item_layout(mem: &dyn Memory, chunk0: usize, num_elements: u32) -> Option<(u32, u32)> {
    // The first real objects are dense: slots 1 and 2 hold the engine's
    // earliest (never freed) objects whenever NumElements > 2.
    let dense = num_elements > 2;
    'candidates: for (item_size, object_offset) in ITEM_LAYOUTS {
        let stride = item_size as usize;
        let offset = object_offset as usize;
        let mut objects = [None; 16];
        let mut any = false;
        for (item, slot) in objects.iter_mut().enumerate() {
            let Some(addr) = chunk0
                .checked_add(item * stride)
                .and_then(|addr| addr.checked_add(offset))
            else {
                continue 'candidates;
            };
            match read_ptr(mem, addr) {
                Some(0) => {}
                Some(object) if read_u32(mem, object.wrapping_add(0x0c)) == Some(item as u32) => {
                    *slot = Some(object);
                    any = true;
                }
                _ => continue 'candidates,
            }
        }
        if !any || (dense && (objects[1].is_none() || objects[2].is_none())) {
            continue;
        }
        return Some((item_size, object_offset));
    }
    None
}

fn header_ptr(header: &[u8; HEADER_LEN], offset: usize) -> Option<usize> {
    let bytes = header.get(offset..offset + 8)?;
    let value = u64::from_le_bytes(bytes.try_into().ok()?);
    usize::try_from(value).ok()
}

fn header_u32(header: &[u8; HEADER_LEN], offset: usize) -> Option<u32> {
    let bytes = header.get(offset..offset + 4)?;
    Some(u32::from_le_bytes(bytes.try_into().ok()?))
}

/// Render a hex dump with 16 bytes per line, prefixed by the address.
pub fn format_hex_dump(base: usize, bytes: &[u8]) -> String {
    let mut out = String::new();
    for (index, chunk) in bytes.chunks(16).enumerate() {
        if index > 0 {
            out.push('\n');
        }
        out.push_str(&format!("{:#018x}:", base + index * 16));
        for byte in chunk {
            out.push_str(&format!(" {byte:02x}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const GU: usize = 0x10_0000;
    const OBJECTS: usize = 0x20_0000;
    const CHUNK: usize = 0x30_0000;
    const OBJECT_BASE: usize = 0x40_0000;

    /// Sparse process memory: a list of `(base, bytes)` regions.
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

    struct Spec {
        objects_offset: usize,
        prealloc: bool,
        item_size: usize,
        object_offset: usize,
        num_elements: u32,
        max_elements: u32,
        max_chunks: u32,
        num_chunks: u32,
    }

    fn build(spec: &Spec) -> TestMemory {
        let mut mem = TestMemory::new();
        // A little slack so a deliberately out-of-range candidate can still be
        // written by the test builder (the detector never reads past 0x80).
        mem.map(GU, HEADER_LEN + 0x40);
        mem.map(OBJECTS, 8 * spec.max_chunks.max(1) as usize);
        mem.map(CHUNK, spec.item_size * 16);
        for item in 0..4u32 {
            mem.map(OBJECT_BASE + item as usize * 0x100, 0x40);
            mem.put_u32(OBJECT_BASE + item as usize * 0x100 + 0x0c, item);
        }
        mem.put_u64(GU + spec.objects_offset, OBJECTS as u64);
        mem.put_u64(OBJECTS, CHUNK as u64);
        let (max_e_off, num_e_off) = if spec.prealloc {
            mem.put_u64(GU + spec.objects_offset + 0x08, 0);
            (spec.objects_offset + 0x10, spec.objects_offset + 0x14)
        } else {
            (spec.objects_offset + 0x08, spec.objects_offset + 0x0c)
        };
        mem.put_u32(GU + max_e_off, spec.max_elements);
        mem.put_u32(GU + num_e_off, spec.num_elements);
        mem.put_u32(GU + num_e_off + 4, spec.max_chunks);
        mem.put_u32(GU + num_e_off + 8, spec.num_chunks);

        for item in 0..4usize {
            mem.put_u64(
                CHUNK + item * spec.item_size + spec.object_offset,
                (OBJECT_BASE + item * 0x100) as u64,
            );
        }
        mem
    }

    fn stock_spec() -> Spec {
        Spec {
            objects_offset: 0x10,
            prealloc: true,
            item_size: 0x18,
            object_offset: 0,
            num_elements: 65_537,
            max_elements: 2 * CHUNK_SIZE,
            max_chunks: 2,
            num_chunks: 2,
        }
    }

    fn detect(mem: &TestMemory) -> Result<Detection, String> {
        detect_layout(mem, GU)
    }

    #[test]
    fn detects_stock_ue5_layout() {
        let mem = build(&stock_spec());
        let detection = detect(&mem).expect("stock layout must be detected");
        assert_eq!(
            detection.layout,
            GUObjectArrayLayout {
                objects_offset: 0x10,
                num_elements_offset: 0x24,
                max_elements_offset: 0x20,
                num_chunks_offset: 0x2c,
                max_chunks_offset: 0x28,
                item_size: 0x18,
                object_offset: 0,
                chunk_size: CHUNK_SIZE,
            }
        );
        assert_eq!(detection.num_elements, 65_537);
        assert_eq!(detection.max_elements, 2 * CHUNK_SIZE);
        assert_eq!(detection.num_chunks, 2);
    }

    #[test]
    fn detects_layout_without_preallocated_objects() {
        let mut spec = stock_spec();
        spec.objects_offset = 0x08;
        spec.prealloc = false;
        spec.num_elements = 1000;
        spec.max_elements = CHUNK_SIZE;
        spec.max_chunks = 1;
        spec.num_chunks = 1;
        let mem = build(&spec);
        let detection = detect(&mem).expect("layout without PreAllocatedObjects must be detected");
        assert_eq!(
            detection.layout,
            GUObjectArrayLayout {
                objects_offset: 0x08,
                num_elements_offset: 0x14,
                max_elements_offset: 0x10,
                num_chunks_offset: 0x1c,
                max_chunks_offset: 0x18,
                item_size: 0x18,
                object_offset: 0,
                chunk_size: CHUNK_SIZE,
            }
        );
    }

    #[test]
    fn detects_shifted_array() {
        let mut spec = stock_spec();
        spec.objects_offset = 0x28;
        spec.num_elements = 3;
        spec.max_elements = CHUNK_SIZE;
        spec.max_chunks = 1;
        spec.num_chunks = 1;
        let mem = build(&spec);
        let detection = detect(&mem).expect("shifted array must be detected");
        assert_eq!(detection.layout.objects_offset, 0x28);
        assert_eq!(detection.layout.num_elements_offset, 0x3c);
        assert_eq!(detection.layout.max_elements_offset, 0x38);
        assert_eq!(detection.layout.num_chunks_offset, 0x44);
        assert_eq!(detection.layout.max_chunks_offset, 0x40);
    }

    #[test]
    fn detects_real_ue58_layout_from_dump() {
        // Exact `GUObjectArray` bytes dumped from the running game (UE 5.8).
        // Objects** at +0x00, then NumElements (+0x08) BEFORE MaxElements
        // (+0x0c), and NumChunks (+0x10) BEFORE MaxChunks (+0x14); no
        // PreAllocatedObjects pointer.
        let dump: [u8; HEADER_LEN] = [
            0xc0, 0x76, 0x04, 0x3e, 0xf6, 0x7f, 0x00, 0x00, 0x00, 0xa0, 0x00, 0x00, 0x00, 0x00,
            0x21, 0x00, // +0x00
            0x01, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x10
            0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x20
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00,
            0x00, 0x00, // +0x30
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x40
            0xa0, 0x0f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x50
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x60
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, // +0x70
        ];

        const REAL_OBJECTS: usize = 0x7ff6_3e04_76c0;
        const REAL_CHUNK: usize = 0x7ff6_3e05_0000;
        const REAL_OBJECT: usize = 0x7ff6_3e06_0000;

        let mut mem = TestMemory::new();
        mem.map(GU, HEADER_LEN);
        mem.put(GU, &dump);

        // Objects** chunk table with a single chunk, plus an item array whose
        // `Object` pointer sits at +0x08 inside every 0x18-byte item (UE 5.8).
        mem.map(REAL_OBJECTS, 8);
        mem.put_u64(REAL_OBJECTS, REAL_CHUNK as u64);
        mem.map(REAL_CHUNK, 0x18 * 16);
        for item in 0..4usize {
            let object = REAL_OBJECT + item * 0x100;
            mem.map(object, 0x40);
            mem.put_u32(object + 0x0c, item as u32);
            mem.put_u64(REAL_CHUNK + item * 0x18 + 0x08, object as u64);
        }

        let detection = detect(&mem).expect("real UE 5.8 layout must be detected");
        assert_eq!(
            detection.layout,
            GUObjectArrayLayout {
                objects_offset: 0,
                num_elements_offset: 0x08,
                max_elements_offset: 0x0c,
                num_chunks_offset: 0x10,
                max_chunks_offset: 0x14,
                item_size: 0x18,
                object_offset: 0x08,
                chunk_size: CHUNK_SIZE,
            }
        );
        assert_eq!(detection.num_elements, 0xa000);
        assert_eq!(detection.max_elements, 0x21 * CHUNK_SIZE);
        assert_eq!(detection.num_chunks, 1);
        assert_eq!(detection.max_chunks, 0x21);
    }

    #[test]
    fn detects_ue58_item_object_pointer_at_plus_8() {
        // Exact bytes observed in the running game (UE 5.8): Objects** at
        // GUObjectArray+0x00, NumElements at +0x08, MaxElements at +0x0c,
        // NumChunks at +0x10, MaxChunks at +0x14; chunk 0 at 0x11350008 with
        // 0x18-byte items whose u32 index/flags pair precedes the Object
        // pointer (item+0x00 u32, item+0x04 flags, item+0x08 Object*).
        const GU_ADDR: usize = 0x7ff2_3e04_0000;
        const OBJECTS: usize = 0x7ff2_3e06_0000;
        const CHUNK0: usize = 0x1135_0008;
        const OBJECT_PTRS: [usize; 4] = [
            0x7ff2_3e06_5f00,
            0x7fff_ddff_0268,
            0x7ff2_3e06_5be0,
            0x7fff_ddff_0d48,
        ];

        let mut mem = TestMemory::new();
        mem.map(GU_ADDR, HEADER_LEN);
        mem.put_u64(GU_ADDR, OBJECTS as u64);
        mem.put_u32(GU_ADDR + 0x08, 8); // NumElements
        mem.put_u32(GU_ADDR + 0x0c, 0x0c); // MaxElements
        mem.put_u32(GU_ADDR + 0x10, 1); // NumChunks
        mem.put_u32(GU_ADDR + 0x14, 2); // MaxChunks (pins Num before Max)

        mem.map(OBJECTS, 8);
        mem.put_u64(OBJECTS, CHUNK0 as u64);

        mem.map(CHUNK0, 0x18 * 16);
        let flags = [0x4000_8000u32, 0x4200_8000, 0x4000_8000, 0x4200_8000];
        let extra = [0x3f1u32, 0x3fa, 0, 0];
        for (item, object) in OBJECT_PTRS.iter().enumerate() {
            let base = CHUNK0 + item * 0x18;
            mem.put_u32(base, 0);
            mem.put_u32(base + 0x04, flags[item]);
            mem.put_u64(base + 0x08, *object as u64);
            mem.put_u32(base + 0x10, extra[item]);
        }

        for (item, object) in OBJECT_PTRS.iter().enumerate() {
            mem.map(*object, 0x40);
            mem.put_u64(*object, 0x6fff_f0b2_a8f8); // vtable (exe module)
            mem.put_u32(*object + 0x08, 0x43); // ObjectFlags
            mem.put_u32(*object + 0x0c, item as u32); // InternalIndex
            mem.put_u64(*object + 0x10, 0x7fff_ddff_ad00); // ClassPrivate
            mem.put_u32(*object + 0x18, 0x241); // FName::ComparisonIndex
            mem.put_u32(*object + 0x1c, 0); // FName::Number
            mem.put_u64(*object + 0x20, OBJECT_PTRS[0] as u64); // OuterPrivate
        }

        let detection =
            detect_layout(&mem, GU_ADDR).expect("in-game UE 5.8 layout must be detected");
        assert_eq!(
            detection.layout,
            GUObjectArrayLayout {
                objects_offset: 0,
                num_elements_offset: 0x08,
                max_elements_offset: 0x0c,
                num_chunks_offset: 0x10,
                max_chunks_offset: 0x14,
                item_size: 0x18,
                object_offset: 0x08,
                chunk_size: CHUNK_SIZE,
            }
        );
        assert_eq!(detection.num_elements, 8);
        assert_eq!(detection.max_elements, 0x0c);
        assert_eq!(detection.num_chunks, 1);
        assert_eq!(detection.max_chunks, 2);
    }

    #[test]
    fn detects_alternate_item_sizes() {
        for item_size in [0x10u32, 0x20] {
            let mut spec = stock_spec();
            spec.item_size = item_size as usize;
            spec.num_elements = 200_000;
            spec.max_elements = 4 * CHUNK_SIZE;
            spec.max_chunks = 4;
            spec.num_chunks = 4;
            let mem = build(&spec);
            let detection = detect(&mem).unwrap_or_else(|e| panic!("stride {item_size:#x}: {e}"));
            assert_eq!(detection.layout.item_size, item_size);
        }
    }

    #[test]
    fn rejects_implausible_chunk_count() {
        let mut spec = stock_spec();
        // Both (NumChunks, MaxChunks) orderings are implausible: 50 chunks for
        // 2 expected, and swapping makes NumChunks exceed MaxChunks.
        spec.max_chunks = 100;
        spec.num_chunks = 50;
        let mem = build(&spec);
        let err = detect(&mem).expect_err("implausible chunk count must be rejected");
        assert!(err.contains("no plausible FUObjectArray layout"), "{err}");
    }

    #[test]
    fn rejects_num_elements_larger_than_max() {
        assert!(!plausible_counts(1000, 1001, 1, 1));
    }

    #[test]
    fn rejects_counts_above_limit() {
        let mut spec = stock_spec();
        // Neither ordering can pass: one keeps MaxElements above the limit,
        // the other makes NumElements exceed MaxElements.
        spec.num_elements = 1000;
        spec.max_elements = MAX_ELEMENTS_LIMIT + 1;
        spec.max_chunks = 1;
        spec.num_chunks = 1;
        let mem = build(&spec);
        assert!(detect(&mem).is_err());
    }

    #[test]
    fn rejects_array_outside_scanned_range() {
        let mut spec = stock_spec();
        spec.objects_offset = 0x70;
        let mem = build(&spec);
        assert!(detect(&mem).is_err());
    }

    #[test]
    fn rejects_wrong_internal_index() {
        let spec = stock_spec();
        let mut mem = build(&spec);
        // Corrupt item 1's UObject::InternalIndex (offset +0xc).
        mem.put_u32(OBJECT_BASE + 0x100 + 0x0c, 7);
        assert!(detect(&mem).is_err());
    }

    #[test]
    fn reports_errors_from_candidates_with_a_valid_objects_pointer() {
        let spec = stock_spec();
        let mut mem = build(&spec);
        // Corrupt item 1 so the real candidate (valid Objects pointer) fails at
        // stride detection; the unrelated +0x60 candidate has no pointer at all.
        mem.put_u32(OBJECT_BASE + 0x100 + 0x0c, 7);
        let err = detect(&mem).expect_err("corrupt item 1 must be rejected");
        assert!(err.contains("no FUObjectItem layout among"), "{err}");
        assert!(
            !err.contains("Objects at +0x60 is not an aligned pointer"),
            "the last candidate's error must not hide the real one: {err}"
        );
    }

    #[test]
    fn unreadable_header_yields_none() {
        let mem = TestMemory::new();
        assert!(snapshot_header(&mem, GU).is_none());
        assert!(detect_layout(&mem, GU).is_err());
    }

    #[test]
    fn hex_dump_has_16_bytes_per_line() {
        let bytes: Vec<u8> = (0..0x80).collect();
        let dump = format_hex_dump(0x1000, &bytes);
        let lines: Vec<&str> = dump.lines().collect();
        assert_eq!(lines.len(), 8);
        assert!(lines[0].starts_with("0x0000000000001000: 00 01 02"));
        assert!(lines[7].contains("7f"));
        // every line holds exactly 16 two-digit bytes
        for line in lines {
            assert_eq!(line.split_whitespace().count(), 17, "{line}");
        }
    }
}
