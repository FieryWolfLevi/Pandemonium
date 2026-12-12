//! Minimal, dependency-free PE/COFF parsing.
//!
//! Only what the scanner needs: the image base, section table and the
//! `.pdata` runtime-function table.  The parser deliberately stores RVAs
//! rather than file offsets; everything above this module works with RVAs.

use std::fmt;

#[derive(Debug, Clone)]
pub struct PeError(pub String);

impl fmt::Display for PeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for PeError {}

fn rd_u16(data: &[u8], off: usize) -> Result<u16, PeError> {
    data.get(off..off + 2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
        .ok_or_else(|| PeError(format!("truncated PE file at offset {off:#x}")))
}

fn rd_u32(data: &[u8], off: usize) -> Result<u32, PeError> {
    data.get(off..off + 4)
        .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
        .ok_or_else(|| PeError(format!("truncated PE file at offset {off:#x}")))
}

fn rd_u64(data: &[u8], off: usize) -> Result<u64, PeError> {
    data.get(off..off + 8)
        .map(|b| u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]))
        .ok_or_else(|| PeError(format!("truncated PE file at offset {off:#x}")))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Section {
    pub name: String,
    /// Relative virtual address.
    pub rva: u32,
    /// Size in memory (may include zero-filled tail).
    pub virtual_size: u32,
    /// File offset of the raw data.
    pub raw_offset: u32,
    /// Number of bytes backed by the file.
    pub raw_size: u32,
    pub characteristics: u32,
}

impl Section {
    pub const IMAGE_SCN_MEM_EXECUTE: u32 = 0x2000_0000;
    pub const IMAGE_SCN_MEM_WRITE: u32 = 0x8000_0000;

    pub fn is_executable(&self) -> bool {
        self.characteristics & Self::IMAGE_SCN_MEM_EXECUTE != 0
    }

    pub fn is_writable(&self) -> bool {
        self.characteristics & Self::IMAGE_SCN_MEM_WRITE != 0
    }

    pub fn contains_rva(&self, rva: u32) -> bool {
        rva >= self.rva && (rva - self.rva) < self.virtual_size
    }

    /// Bytes-backed part of the section that `Image::read` can safely return.
    pub fn raw_size_in_file(&self) -> u32 {
        self.virtual_size.min(self.raw_size)
    }
}

/// Parsed PE headers.  `sections` is kept in file order.
#[derive(Debug, Clone)]
pub struct PeFile {
    pub image_base: u64,
    pub sections: Vec<Section>,
    pub is_64bit: bool,
    /// `SizeOfImage` from the optional header: the size of the mapped image,
    /// including headers and section alignment padding.
    pub size_of_image: u32,
    /// `SizeOfHeaders` from the optional header.
    pub size_of_headers: u32,
}

impl PeFile {
    pub fn parse(data: &[u8]) -> Result<Self, PeError> {
        if data.len() < 0x40 || &data[0..2] != b"MZ" {
            return Err(PeError("not a PE image (missing MZ header)".into()));
        }
        let pe_off = rd_u32(data, 0x3c)? as usize;
        if data.get(pe_off..pe_off + 4) != Some(b"PE\0\0") {
            return Err(PeError(format!(
                "not a PE image (missing PE signature at {pe_off:#x})"
            )));
        }
        let coff = pe_off + 4;
        let num_sections = rd_u16(data, coff + 2)? as usize;
        let opt_size = rd_u16(data, coff + 16)? as usize;
        let opt = coff + 20;
        let magic = rd_u16(data, opt)?;
        let (is_64bit, image_base) = match magic {
            0x20b => (true, rd_u64(data, opt + 24)?),
            0x10b => (false, rd_u32(data, opt + 28)? as u64),
            other => {
                return Err(PeError(format!(
                    "unsupported optional-header magic {other:#x}"
                )))
            }
        };
        // `SizeOfImage` / `SizeOfHeaders` sit at the same offsets in the
        // PE32 and PE32+ optional headers (after ImageBase, alignment and
        // version fields).
        let size_of_image = rd_u32(data, opt + 56)?;
        let size_of_headers = rd_u32(data, opt + 60)?;

        let sec_table = opt
            .checked_add(opt_size)
            .ok_or_else(|| PeError("optional header size overflow".into()))?;
        let mut sections = Vec::with_capacity(num_sections);
        for i in 0..num_sections {
            let off = sec_table + i * 40;
            let raw = data
                .get(off..off + 40)
                .ok_or_else(|| PeError("truncated section table".into()))?;
            let name_end = raw[0..8].iter().position(|&b| b == 0).unwrap_or(8);
            let name = String::from_utf8_lossy(&raw[0..name_end]).into_owned();
            let virtual_size = u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]);
            let rva = u32::from_le_bytes([raw[12], raw[13], raw[14], raw[15]]);
            let raw_size = u32::from_le_bytes([raw[16], raw[17], raw[18], raw[19]]);
            let raw_offset = u32::from_le_bytes([raw[20], raw[21], raw[22], raw[23]]);
            let characteristics = u32::from_le_bytes([raw[36], raw[37], raw[38], raw[39]]);
            sections.push(Section {
                name,
                rva,
                virtual_size,
                raw_offset,
                raw_size,
                characteristics,
            });
        }

        Ok(PeFile {
            image_base,
            sections,
            is_64bit,
            size_of_image,
            size_of_headers,
        })
    }
}

/// One `RUNTIME_FUNCTION` entry from `.pdata` (12 bytes on x64).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RuntimeFunction {
    pub begin: u32,
    pub end: u32,
    pub unwind: u32,
}

impl RuntimeFunction {
    pub fn len(&self) -> u32 {
        self.end.saturating_sub(self.begin)
    }

    pub fn is_empty(&self) -> bool {
        self.end <= self.begin
    }
}

/// Sorted `.pdata` function table with binary-search lookup.
#[derive(Debug, Clone, Default)]
pub struct FunctionTable {
    functions: Vec<RuntimeFunction>,
    starts: Vec<u32>,
}

impl FunctionTable {
    pub fn from_entries(mut functions: Vec<RuntimeFunction>) -> Self {
        functions.sort_by_key(|f| f.begin);
        functions.dedup_by_key(|f| f.begin);
        let starts = functions.iter().map(|f| f.begin).collect();
        Self { functions, starts }
    }

    pub fn functions(&self) -> &[RuntimeFunction] {
        &self.functions
    }

    pub fn containing(&self, rva: u32) -> Option<&RuntimeFunction> {
        let idx = self.starts.partition_point(|&start| start <= rva);
        if idx == 0 {
            return None;
        }
        let f = &self.functions[idx - 1];
        (rva < f.end).then_some(f)
    }

    pub fn containing_start(&self, rva: u32) -> Option<u32> {
        self.containing(rva).map(|f| f.begin)
    }

    pub fn is_start(&self, rva: u32) -> bool {
        self.starts.binary_search(&rva).is_ok()
    }

    pub fn len(&self) -> usize {
        self.functions.len()
    }

    pub fn is_empty(&self) -> bool {
        self.functions.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build a tiny but structurally valid PE32+ image with two sections.
    fn tiny_pe() -> Vec<u8> {
        let mut data = vec![0u8; 0x400];
        data[0..2].copy_from_slice(b"MZ");
        data[0x3c..0x40].copy_from_slice(&0x40u32.to_le_bytes());
        data[0x40..0x44].copy_from_slice(b"PE\0\0");
        let coff = 0x44;
        data[coff + 2..coff + 4].copy_from_slice(&2u16.to_le_bytes()); // sections
        data[coff + 16..coff + 18].copy_from_slice(&0xf0u16.to_le_bytes()); // opt size
        let opt = coff + 20;
        data[opt..opt + 2].copy_from_slice(&0x20bu16.to_le_bytes());
        data[opt + 24..opt + 32].copy_from_slice(&0x1_4000_0000u64.to_le_bytes());
        let sec = opt + 0xf0;
        // .text at RVA 0x1000, file offset 0x200
        let s0 = sec;
        data[s0..s0 + 5].copy_from_slice(b".text");
        data[s0 + 8..s0 + 12].copy_from_slice(&0x100u32.to_le_bytes());
        data[s0 + 12..s0 + 16].copy_from_slice(&0x1000u32.to_le_bytes());
        data[s0 + 16..s0 + 20].copy_from_slice(&0x100u32.to_le_bytes());
        data[s0 + 20..s0 + 24].copy_from_slice(&0x200u32.to_le_bytes());
        data[s0 + 36..s0 + 40].copy_from_slice(&0x6000_0020u32.to_le_bytes());
        // .pdata at RVA 0x2000, file offset 0x300
        let s1 = sec + 40;
        data[s1..s1 + 6].copy_from_slice(b".pdata");
        data[s1 + 8..s1 + 12].copy_from_slice(&0x24u32.to_le_bytes());
        data[s1 + 12..s1 + 16].copy_from_slice(&0x2000u32.to_le_bytes());
        data[s1 + 16..s1 + 20].copy_from_slice(&0x24u32.to_le_bytes());
        data[s1 + 20..s1 + 24].copy_from_slice(&0x300u32.to_le_bytes());
        data[s1 + 36..s1 + 40].copy_from_slice(&0x4000_0040u32.to_le_bytes());
        data
    }

    #[test]
    fn parses_headers_and_sections() {
        let pe = PeFile::parse(&tiny_pe()).unwrap();
        assert_eq!(pe.image_base, 0x1_4000_0000);
        assert!(pe.is_64bit);
        assert_eq!(pe.sections.len(), 2);
        assert_eq!(pe.sections[0].name, ".text");
        assert!(pe.sections[0].is_executable());
        assert_eq!(pe.sections[1].name, ".pdata");
        assert!(pe.sections[0].contains_rva(0x10ff));
        assert!(!pe.sections[0].contains_rva(0x1100));
    }

    #[test]
    fn rejects_non_pe() {
        let err = PeFile::parse(b"not a pe").unwrap_err();
        assert!(err.to_string().contains("MZ"));
    }

    fn sample_functions() -> FunctionTable {
        FunctionTable::from_entries(vec![
            RuntimeFunction {
                begin: 0x2000,
                end: 0x2040,
                unwind: 0x9000,
            },
            RuntimeFunction {
                begin: 0x1000,
                end: 0x1010,
                unwind: 0x9004,
            },
            RuntimeFunction {
                begin: 0x3000,
                end: 0x3050,
                unwind: 0x9008,
            },
            // Duplicate starts are ignored, keeping the first sorted entry.
            RuntimeFunction {
                begin: 0x1000,
                end: 0x1010,
                unwind: 0x9004,
            },
        ])
    }

    #[test]
    fn function_table_sorts_and_dedups() {
        let table = sample_functions();
        assert_eq!(table.len(), 3);
        let starts: Vec<u32> = table.functions().iter().map(|f| f.begin).collect();
        assert_eq!(starts, vec![0x1000, 0x2000, 0x3000]);
    }

    #[test]
    fn function_table_lookup() {
        let table = sample_functions();
        // Inside a function (including the last byte) keeps its start.
        assert_eq!(table.containing_start(0x1000), Some(0x1000));
        assert_eq!(table.containing_start(0x100f), Some(0x1000));
        // `containing` requires rva < end, so the exact end is outside.
        assert!(table.containing(0x1010).is_none());
        assert_eq!(table.containing_start(0x1010), None);
        assert_eq!(table.containing_start(0x2040), None);
        assert_eq!(table.containing_start(0x0fff), None);
        assert!(table.is_start(0x2000));
        assert!(!table.is_start(0x2001));
    }
}
