//! Minimal ZIP reader + DEFLATE decoder for the `version.dll` shim.
//!
//! The shim must unpack `loader-scripts.zip` before `PandemoniumLoader.dll`
//! can use the new Lua scripts, but it deliberately has no dependencies.  This
//! module therefore implements the subset of ZIP/DEFLATE that release assets
//! use: stored and deflated entries, no encryption, no ZIP64, no data
//! descriptors beyond what the central directory describes.
//!
//! All paths are validated before extraction (zip-slip and drive-relative
//! names are rejected) and output sizes are capped to stop zip bombs.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// Largest single uncompressed entry we accept.
const MAX_ENTRY_BYTES: usize = 32 * 1024 * 1024;
/// Largest total uncompressed archive we accept.
const MAX_TOTAL_BYTES: usize = 128 * 1024 * 1024;
const MAX_ENTRIES: usize = 4096;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub name: String,
    pub data: Vec<u8>,
    pub is_dir: bool,
}

/// Read and decompress every entry from an in-memory zip.
pub fn read(bytes: &[u8]) -> Result<Vec<Entry>, String> {
    if bytes.len() < 22 {
        return Err("zip too short".into());
    }
    let eocd = find_eocd(bytes).ok_or("zip end-of-central-directory not found")?;
    let disk = u16_at(bytes, eocd + 4).ok_or("truncated EOCD")?;
    let cd_disk = u16_at(bytes, eocd + 6).ok_or("truncated EOCD")?;
    let entries_disk = u16_at(bytes, eocd + 8).ok_or("truncated EOCD")?;
    let entries_total = u16_at(bytes, eocd + 10).ok_or("truncated EOCD")?;
    let cd_size = u32_at(bytes, eocd + 12).ok_or("truncated EOCD")? as usize;
    let cd_offset = u32_at(bytes, eocd + 16).ok_or("truncated EOCD")? as usize;

    if disk != 0 || cd_disk != 0 || entries_disk != entries_total {
        return Err("multi-disk zips are not supported".into());
    }
    if entries_total == 0xffff || cd_offset == 0xffff_ffff || cd_size == 0xffff_ffff {
        return Err("ZIP64 is not supported".into());
    }
    if cd_offset
        .checked_add(cd_size)
        .is_none_or(|end| end > bytes.len())
    {
        return Err("central directory outside the file".into());
    }

    let mut entries = Vec::new();
    let mut pos = cd_offset;
    let mut total = 0usize;
    for _ in 0..entries_total {
        if u32_at(bytes, pos) != Some(0x0201_4b50) {
            return Err(format!("bad central-directory signature at {pos}"));
        }
        let flags = u16_at(bytes, pos + 8).ok_or("truncated central entry")?;
        let method = u16_at(bytes, pos + 10).ok_or("truncated central entry")?;
        let crc = u32_at(bytes, pos + 16).ok_or("truncated central entry")?;
        let compressed = u32_at(bytes, pos + 20).ok_or("truncated central entry")? as usize;
        let uncompressed = u32_at(bytes, pos + 24).ok_or("truncated central entry")? as usize;
        let name_len = u16_at(bytes, pos + 28).ok_or("truncated central entry")? as usize;
        let extra_len = u16_at(bytes, pos + 30).ok_or("truncated central entry")? as usize;
        let comment_len = u16_at(bytes, pos + 32).ok_or("truncated central entry")? as usize;
        let local_offset = u32_at(bytes, pos + 42).ok_or("truncated central entry")? as usize;

        if flags & 1 != 0 {
            return Err("encrypted zip entries are not supported".into());
        }
        if uncompressed > MAX_ENTRY_BYTES {
            return Err(format!("zip entry larger than {MAX_ENTRY_BYTES} bytes"));
        }
        total = total.saturating_add(uncompressed);
        if total > MAX_TOTAL_BYTES {
            return Err("zip expands beyond the size limit".into());
        }
        if entries.len() >= MAX_ENTRIES {
            return Err("too many zip entries".into());
        }

        let name_start = pos + 46;
        let name_bytes = bytes
            .get(name_start..name_start + name_len)
            .ok_or("truncated zip name")?;
        let name = String::from_utf8_lossy(name_bytes).into_owned();
        if safe_relative(&name).is_none() {
            return Err(format!("unsafe zip entry path {name:?}"));
        }

        let next = name_start + name_len + extra_len + comment_len;
        if next > bytes.len() {
            return Err("central directory entry outside the file".into());
        }
        pos = next;

        if u32_at(bytes, local_offset) != Some(0x0403_4b50) {
            return Err(format!("bad local-header signature for {name:?}"));
        }
        let local_name_len =
            u16_at(bytes, local_offset + 26).ok_or("truncated local header")? as usize;
        let local_extra_len =
            u16_at(bytes, local_offset + 28).ok_or("truncated local header")? as usize;
        let data_start = local_offset + 30 + local_name_len + local_extra_len;
        let compressed_bytes = bytes
            .get(
                data_start
                    ..data_start
                        .checked_add(compressed)
                        .ok_or("zip size overflow")?,
            )
            .ok_or("zip data outside the file")?;

        let data = match method {
            0 => {
                if compressed != uncompressed {
                    return Err(format!("stored entry {name:?} has inconsistent sizes"));
                }
                compressed_bytes.to_vec()
            }
            8 => inflate(compressed_bytes, uncompressed)?,
            other => return Err(format!("unsupported zip compression method {other}")),
        };
        if data.len() != uncompressed {
            return Err(format!(
                "{name:?}: expected {uncompressed} bytes, got {}",
                data.len()
            ));
        }
        if crc32(&data) != crc {
            return Err(format!("{name:?}: CRC mismatch"));
        }
        entries.push(Entry {
            is_dir: name.ends_with('/'),
            name,
            data,
        });
    }
    Ok(entries)
}

/// Extract decompressed entries below `dest`, rejecting traversal paths.
pub fn extract_to(entries: &[Entry], dest: &Path) -> io::Result<()> {
    fs::create_dir_all(dest)?;
    for entry in entries {
        let Some(relative) = safe_relative(&entry.name) else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsafe zip entry path {:?}", entry.name),
            ));
        };
        let target = dest.join(relative);
        if entry.is_dir {
            fs::create_dir_all(&target)?;
            continue;
        }
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&target, &entry.data)?;
    }
    Ok(())
}

/// Validate a relative path from a zip or manifest.
pub fn safe_relative(value: &str) -> Option<PathBuf> {
    if value.is_empty() || value.starts_with('/') || value.starts_with('\\') {
        return None;
    }
    let mut out = PathBuf::new();
    for part in value.split(['/', '\\']) {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." || part.contains(':') || part.chars().any(|ch| ch.is_control()) {
            return None;
        }
        out.push(part);
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

fn find_eocd(bytes: &[u8]) -> Option<usize> {
    let start = bytes.len().saturating_sub(22 + 0xffff);
    (start..=bytes.len() - 22)
        .rev()
        .find(|&pos| u32_at(bytes, pos) == Some(0x0605_4b50))
}

fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    let slice = bytes.get(offset..offset + 2)?;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    let slice = bytes.get(offset..offset + 4)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xffff_ffffu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xedb8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

// ---------------------------------------------------------------------------
// DEFLATE (RFC 1951)
// ---------------------------------------------------------------------------

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
    bit: u32,
}

impl<'a> Bits<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            pos: 0,
            bit: 0,
        }
    }

    fn bit(&mut self) -> Result<u32, String> {
        let byte = *self.data.get(self.pos).ok_or("deflate: unexpected end")?;
        let value = (byte >> self.bit) & 1;
        self.bit += 1;
        if self.bit == 8 {
            self.bit = 0;
            self.pos += 1;
        }
        Ok(value as u32)
    }

    fn bits(&mut self, count: u32) -> Result<u32, String> {
        let mut value = 0u32;
        for index in 0..count {
            value |= self.bit()? << index;
        }
        Ok(value)
    }

    fn align(&mut self) {
        if self.bit != 0 {
            self.bit = 0;
            self.pos += 1;
        }
    }

    fn read_u16(&mut self) -> Result<u16, String> {
        self.align();
        let slice = self
            .data
            .get(self.pos..self.pos + 2)
            .ok_or("deflate: truncated stored block")?;
        self.pos += 2;
        Ok(u16::from_le_bytes([slice[0], slice[1]]))
    }

    fn take(&mut self, count: usize) -> Result<&'a [u8], String> {
        self.align();
        let slice = self
            .data
            .get(
                self.pos
                    ..self
                        .pos
                        .checked_add(count)
                        .ok_or("deflate: size overflow")?,
            )
            .ok_or("deflate: truncated stored block")?;
        self.pos += count;
        Ok(slice)
    }
}

struct Huffman {
    count: [u16; 16],
    symbols: Vec<u16>,
}

impl Huffman {
    fn new(lengths: &[u8]) -> Result<Self, String> {
        let mut count = [0u16; 16];
        for &length in lengths {
            if length > 15 {
                return Err("deflate: code length above 15".into());
            }
            count[length as usize] += 1;
        }
        count[0] = 0;
        let total: usize = count.iter().map(|&value| value as usize).sum();
        let mut offsets = [0u16; 16];
        for index in 1..16 {
            offsets[index] = offsets[index - 1] + count[index - 1];
        }
        let mut symbols = vec![0u16; total];
        for (symbol, &length) in lengths.iter().enumerate() {
            if length != 0 {
                symbols[offsets[length as usize] as usize] = symbol as u16;
                offsets[length as usize] += 1;
            }
        }
        Ok(Self { count, symbols })
    }

    fn decode(&self, bits: &mut Bits<'_>) -> Result<u16, String> {
        let mut code = 0u32;
        let mut first = 0u32;
        let mut index = 0u32;
        for length in 1..=15 {
            code |= bits.bit()?;
            let count = self.count[length] as u32;
            if code < first + count {
                return self
                    .symbols
                    .get((index + (code - first)) as usize)
                    .copied()
                    .ok_or_else(|| "deflate: bad Huffman symbol".into());
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        Err("deflate: invalid Huffman code".into())
    }
}

const LENGTH_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131,
    163, 195, 227, 258,
];
const LENGTH_EXTRA: [u8; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13,
    13,
];
const CODE_LENGTH_ORDER: [usize; 19] = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
];

fn inflate(data: &[u8], expected: usize) -> Result<Vec<u8>, String> {
    let limit = expected.min(MAX_ENTRY_BYTES);
    let mut bits = Bits::new(data);
    let mut out = Vec::with_capacity(limit.min(64 * 1024));
    loop {
        let final_block = bits.bit()? == 1;
        match bits.bits(2)? {
            0 => stored(&mut bits, &mut out, limit)?,
            1 => {
                let mut lit_lengths = [0u8; 288];
                for (index, length) in lit_lengths.iter_mut().enumerate() {
                    *length = match index {
                        0..=143 => 8,
                        144..=255 => 9,
                        256..=279 => 7,
                        _ => 8,
                    };
                }
                let dist_lengths = [5u8; 32];
                let lit = Huffman::new(&lit_lengths)?;
                let dist = Huffman::new(&dist_lengths)?;
                codes(&mut bits, &mut out, &lit, &dist, limit)?;
            }
            2 => {
                let (lit, dist) = dynamic_tables(&mut bits)?;
                codes(&mut bits, &mut out, &lit, &dist, limit)?;
            }
            _ => return Err("deflate: reserved block type".into()),
        }
        if final_block {
            break;
        }
    }
    Ok(out)
}

fn stored(bits: &mut Bits<'_>, out: &mut Vec<u8>, limit: usize) -> Result<(), String> {
    let len = bits.read_u16()? as usize;
    let nlen = bits.read_u16()? as usize;
    if len != (!nlen & 0xffff) {
        return Err("deflate: stored block length mismatch".into());
    }
    if out.len().saturating_add(len) > limit {
        return Err("deflate: output exceeds expected size".into());
    }
    out.extend_from_slice(bits.take(len)?);
    Ok(())
}

fn dynamic_tables(bits: &mut Bits<'_>) -> Result<(Huffman, Huffman), String> {
    let lit_count = bits.bits(5)? as usize + 257;
    let dist_count = bits.bits(5)? as usize + 1;
    let code_count = bits.bits(4)? as usize + 4;
    if lit_count > 286 || dist_count > 30 {
        return Err("deflate: bad dynamic table sizes".into());
    }

    let mut code_lengths = [0u8; 19];
    for &index in CODE_LENGTH_ORDER.iter().take(code_count) {
        code_lengths[index] = bits.bits(3)? as u8;
    }
    let code_huffman = Huffman::new(&code_lengths)?;

    let total = lit_count + dist_count;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let symbol = code_huffman.decode(bits)?;
        match symbol {
            0..=15 => lengths.push(symbol as u8),
            16 => {
                let previous = *lengths
                    .last()
                    .ok_or("deflate: repeat with no previous length")?;
                let repeat = bits.bits(2)? as usize + 3;
                for _ in 0..repeat {
                    lengths.push(previous);
                }
            }
            17 => {
                let repeat = bits.bits(3)? as usize + 3;
                lengths.extend(std::iter::repeat_n(0, repeat));
            }
            18 => {
                let repeat = bits.bits(7)? as usize + 11;
                lengths.extend(std::iter::repeat_n(0, repeat));
            }
            _ => return Err("deflate: invalid code-length symbol".into()),
        }
        if lengths.len() > total {
            return Err("deflate: code-length repeat overflow".into());
        }
    }
    let (lit_lengths, dist_lengths) = lengths.split_at(lit_count);
    if lit_lengths.get(256).copied().unwrap_or(0) == 0 {
        return Err("deflate: missing end-of-block code".into());
    }
    Ok((Huffman::new(lit_lengths)?, Huffman::new(dist_lengths)?))
}

fn codes(
    bits: &mut Bits<'_>,
    out: &mut Vec<u8>,
    lit: &Huffman,
    dist: &Huffman,
    limit: usize,
) -> Result<(), String> {
    loop {
        let symbol = lit.decode(bits)?;
        match symbol {
            0..=255 => {
                if out.len() >= limit {
                    return Err("deflate: output exceeds expected size".into());
                }
                out.push(symbol as u8);
            }
            256 => return Ok(()),
            257..=285 => {
                let index = (symbol - 257) as usize;
                let length =
                    LENGTH_BASE[index] as usize + bits.bits(LENGTH_EXTRA[index] as u32)? as usize;
                let dist_symbol = dist.decode(bits)? as usize;
                if dist_symbol >= DIST_BASE.len() {
                    return Err("deflate: invalid distance symbol".into());
                }
                let distance = DIST_BASE[dist_symbol] as usize
                    + bits.bits(DIST_EXTRA[dist_symbol] as u32)? as usize;
                if distance == 0 || distance > out.len() {
                    return Err("deflate: distance beyond output".into());
                }
                if out.len().saturating_add(length) > limit {
                    return Err("deflate: output exceeds expected size".into());
                }
                let start = out.len() - distance;
                for offset in 0..length {
                    let byte = out[start + offset];
                    out.push(byte);
                }
            }
            _ => return Err("deflate: invalid length symbol".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Zip with two deflated entries, generated once and kept as a fixture so
    /// the test does not depend on an external zip tool.
    const FIXTURE: &str = concat!(
        "504b0304140000000800787e8b5d926e9fe01f0000001d00000010000000636f72652f766572",
        "73696f6e2e6c75612b4a2d292dca53a856284b2d2acecccf53b0555032d433d2335652a",
        "8e50200504b0304140000000800787e8b5dbaeaf1851f0000001d0000000e0000006d6f64",
        "732f70616e656c2e6c75612b28cacc2bd150ca48cdc9c9572848cc4b49cdcdcfcb2ccd8dc9",
        "53d2e40200504b01021403140000000800787e8b5d926e9fe01f0000001d00000010000000",
        "0000000000000000800100000000636f72652f76657273696f6e2e6c7561504b01021403",
        "140000000800787e8b5dbaeaf1851f0000001d0000000e000000000000000000000080014d",
        "0000006d6f64732f70616e656c2e6c7561504b050600000000020002007a000000980000",
        "000000"
    );

    fn fixture_bytes() -> Vec<u8> {
        fn nibble(ch: u8) -> u8 {
            match ch {
                b'0'..=b'9' => ch - b'0',
                b'a'..=b'f' => ch - b'a' + 10,
                _ => panic!("bad hex"),
            }
        }
        let hex = FIXTURE.as_bytes();
        hex.chunks(2)
            .map(|pair| (nibble(pair[0]) << 4) | nibble(pair[1]))
            .collect()
    }

    #[test]
    fn reads_deflated_zip() {
        let entries = read(&fixture_bytes()).expect("read zip");
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].name, "core/version.lua");
        assert_eq!(
            String::from_utf8(entries[0].data.clone()).unwrap(),
            "return { version = \"1.2.3\" }\n"
        );
        assert_eq!(entries[1].name, "mods/panel.lua");
        assert!(String::from_utf8(entries[1].data.clone())
            .unwrap()
            .contains("hello pandemonium"));
    }

    #[test]
    fn rejects_path_traversal() {
        assert!(safe_relative("../evil").is_none());
        assert!(safe_relative("C:/Windows/evil").is_none());
        assert!(safe_relative("/etc/passwd").is_none());
        assert!(safe_relative("a/../../b").is_none());
        assert_eq!(
            safe_relative("a/b.txt").unwrap(),
            PathBuf::from("a").join("b.txt")
        );
    }

    #[test]
    fn extracts_into_a_directory() {
        let dir = std::env::temp_dir().join(format!(
            "pndm-zip-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let entries = read(&fixture_bytes()).unwrap();
        extract_to(&entries, &dir).unwrap();
        assert!(dir.join("core").join("version.lua").is_file());
        assert!(dir.join("mods").join("panel.lua").is_file());
        fs::remove_dir_all(dir).unwrap();
    }
}
