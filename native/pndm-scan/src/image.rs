//! RVA-addressable image abstraction.
//!
//! Resolvers only ever see [`Image`].  [`FileImage`] is backed by the on-disk
//! `.exe`; [`MemoryImage`] is backed by a loaded module laid out the way the
//! Windows loader maps it.  Adding the memory-backed implementation required
//! no resolver changes.

use crate::pe::{PeError, PeFile, Section};
use std::fs;
use std::io;
use std::path::Path;

pub trait Image {
    fn base_va(&self) -> u64;
    fn sections(&self) -> &[Section];
    /// Raw bytes backing the image.  For a file image these are file bytes;
    /// for a future memory image these would be the mapped image bytes.
    fn bytes(&self) -> &[u8];

    /// Translate an RVA to an offset into [`Image::bytes`].
    ///
    /// Returns `None` for the zero-filled tail of a section (BSS).
    fn rva_to_file_offset(&self, rva: u32) -> Option<usize> {
        for sec in self.sections() {
            if sec.contains_rva(rva) {
                let delta = rva - sec.rva;
                if delta < sec.raw_size {
                    return Some(sec.raw_offset as usize + delta as usize);
                }
                return None;
            }
        }
        None
    }

    fn read(&self, rva: u32, len: usize) -> Option<&[u8]> {
        let off = self.rva_to_file_offset(rva)?;
        let end = off.checked_add(len)?;
        self.bytes().get(off..end)
    }

    fn read_u8(&self, rva: u32) -> Option<u8> {
        self.read(rva, 1).map(|b| b[0])
    }

    fn read_u16(&self, rva: u32) -> Option<u16> {
        self.read(rva, 2).map(|b| u16::from_le_bytes([b[0], b[1]]))
    }

    fn read_u32(&self, rva: u32) -> Option<u32> {
        self.read(rva, 4)
            .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn read_i32(&self, rva: u32) -> Option<i32> {
        self.read_u32(rva).map(|v| v as i32)
    }

    fn read_u64(&self, rva: u32) -> Option<u64> {
        self.read(rva, 8)
            .map(|b| u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]))
    }

    fn contains_rva(&self, rva: u32) -> bool {
        self.sections().iter().any(|s| s.contains_rva(rva))
    }

    fn section_for_rva(&self, rva: u32) -> Option<&Section> {
        self.sections().iter().find(|s| s.contains_rva(rva))
    }

    fn section_named(&self, name: &str) -> Option<&Section> {
        self.sections().iter().find(|s| s.name == name)
    }

    fn text_section(&self) -> Option<&Section> {
        self.section_named(".text")
            .or_else(|| self.sections().iter().find(|s| s.is_executable()))
    }

    fn data_section(&self) -> Option<&Section> {
        self.section_named(".data")
    }

    fn pdata_section(&self) -> Option<&Section> {
        self.section_named(".pdata")
    }

    /// Bytes-backed view of a section.
    fn section_bytes(&self, section: &Section) -> Option<&[u8]> {
        self.read(section.rva, section.raw_size_in_file() as usize)
    }

    fn rva_to_va(&self, rva: u32) -> u64 {
        self.base_va().wrapping_add(rva as u64)
    }

    fn va_to_rva(&self, va: u64) -> Option<u32> {
        let rva = va.checked_sub(self.base_va())?;
        u32::try_from(rva).ok()
    }
}

#[derive(Debug)]
pub struct FileImage {
    data: Vec<u8>,
    pe: PeFile,
}

impl FileImage {
    pub fn open(path: impl AsRef<Path>) -> io::Result<Self> {
        let data = fs::read(path)?;
        Self::from_bytes(data).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    pub fn from_bytes(data: Vec<u8>) -> Result<Self, PeError> {
        let pe = PeFile::parse(&data)?;
        Ok(Self { data, pe })
    }

    pub fn pe(&self) -> &PeFile {
        &self.pe
    }
}

impl Image for FileImage {
    fn base_va(&self) -> u64 {
        self.pe.image_base
    }

    fn sections(&self) -> &[Section] {
        &self.pe.sections
    }

    fn bytes(&self) -> &[u8] {
        &self.data
    }
}

// ---------------------------------------------------------------------------
// Memory image
// ---------------------------------------------------------------------------

/// An image laid out the way the Windows loader maps a PE file: headers at
/// offset 0 and every section at its RVA.
///
/// Resolvers are completely unaware of the backing storage, so the same
/// signatures run unchanged on a memory image.  The implementation itself is
/// platform-independent: it only needs a byte slice of `SizeOfImage` bytes.
/// [`MemoryImage::from_loaded_module`] (Windows only) fills such a slice from
/// a live module.
#[derive(Debug)]
pub struct MemoryImage {
    data: Vec<u8>,
    pe: PeFile,
    base_va: u64,
}

impl MemoryImage {
    /// Wrap a mapped image.
    ///
    /// `data` must contain the PE headers at offset 0 and each section at its
    /// RVA, with at least `SizeOfImage` bytes.  Sections are rewritten to be
    /// RVA-addressable: `raw_offset` becomes the RVA and `raw_size` the
    /// in-memory size, which is what the default [`Image`] helpers expect.
    pub fn from_bytes(base_va: u64, mut data: Vec<u8>) -> Result<Self, PeError> {
        let mut pe = PeFile::parse(&data)?;
        let image_size = pe.size_of_image as usize;
        if image_size == 0 {
            return Err(PeError("memory image has SizeOfImage = 0".into()));
        }
        if data.len() < image_size {
            return Err(PeError(format!(
                "memory image is truncated: {} bytes < SizeOfImage {image_size:#x}",
                data.len()
            )));
        }
        data.truncate(image_size);
        for section in &mut pe.sections {
            // In memory the section occupies `max(VirtualSize, SizeOfRawData)`
            // bytes (the loader rounds these up); the whole span is readable.
            let size = section.virtual_size.max(section.raw_size);
            section.virtual_size = size;
            section.raw_offset = section.rva;
            section.raw_size = size;
        }
        Ok(Self { data, pe, base_va })
    }

    pub fn pe(&self) -> &PeFile {
        &self.pe
    }

    /// Snapshot a loaded module from the current process (Windows only).
    #[cfg(windows)]
    pub fn from_loaded_module(base: *const u8) -> Result<Self, String> {
        Self::from_process_module(base as usize)
    }

    /// Snapshot a loaded module at `base` (Windows only).
    #[cfg(windows)]
    pub fn from_process_module(base: usize) -> Result<Self, String> {
        let (pe, header_len) = read_module_headers(base)?;
        let image_size = pe.size_of_image as usize;
        if image_size == 0 {
            return Err("loaded module has SizeOfImage = 0".into());
        }
        let mut data = vec![0u8; image_size];

        // Headers (at least up to the section table, and never past the image).
        let header_copy = header_len.max(pe.size_of_headers as usize).min(image_size);
        if !crate::winmem::copy_into(&mut data[..header_copy], base) {
            return Err(format!("cannot read PE headers at {base:#x}"));
        }

        // Section contents.
        for section in &pe.sections {
            let size = section.virtual_size.max(section.raw_size) as usize;
            if size == 0 {
                continue;
            }
            let rva = section.rva as usize;
            let Some(end) = rva.checked_add(size) else {
                return Err(format!("section {} range overflows", section.name));
            };
            if end > image_size {
                return Err(format!(
                    "section {} extends past SizeOfImage ({end:#x} > {image_size:#x})",
                    section.name
                ));
            }
            let Some(dst) = data.get_mut(rva..end) else {
                return Err(format!("section {} is outside the image", section.name));
            };
            let Some(src) = base.checked_add(rva) else {
                return Err("section address overflow".into());
            };
            if !crate::winmem::copy_into(dst, src) {
                return Err(format!(
                    "cannot read section {} at {src:#x} ({size:#x} bytes)",
                    section.name
                ));
            }
        }

        // Use the *actual* load address, not the preferred one from the
        // headers: data pointers in a live module have been relocated, and
        // `Image::va_to_rva` (used when validating `GNatives[0]`) must undo
        // those relocations.
        Self::from_bytes(base as u64, data).map_err(|e| e.to_string())
    }
}

impl Image for MemoryImage {
    fn base_va(&self) -> u64 {
        self.base_va
    }

    fn sections(&self) -> &[Section] {
        &self.pe.sections
    }

    fn bytes(&self) -> &[u8] {
        &self.data
    }
}

/// Read and parse just the PE headers of a loaded module (Windows only).
///
/// Only a few hundred bytes are copied; use this when section metadata is
/// needed (e.g. to check that a cached RVA lies in an executable section)
/// without snapshotting the whole image.
#[cfg(windows)]
pub fn read_module_pe(base: usize) -> Result<PeFile, String> {
    read_module_headers(base).map(|(pe, _)| pe)
}

/// Read the DOS/PE/optional headers and the section table from `base`.
/// Returns the parsed headers and the number of header bytes consumed.
#[cfg(windows)]
fn read_module_headers(base: usize) -> Result<(PeFile, usize), String> {
    if base == 0 {
        return Err("module base is null".into());
    }
    let dos = crate::winmem::read_array::<0x40>(base)
        .ok_or_else(|| format!("cannot read DOS header at {base:#x}"))?;
    if &dos[0..2] != b"MZ" {
        return Err(format!("module at {base:#x} has no MZ header"));
    }
    let pe_off = u32::from_le_bytes([dos[0x3c], dos[0x3d], dos[0x3e], dos[0x3f]]) as usize;

    let coff_addr = pe_off
        .checked_add(4)
        .and_then(|v| base.checked_add(v))
        .ok_or_else(|| "PE header offset overflows".to_string())?;
    let coff = crate::winmem::read_array::<20>(coff_addr)
        .ok_or_else(|| format!("cannot read COFF header at {coff_addr:#x}"))?;
    let num_sections = u16::from_le_bytes([coff[2], coff[3]]) as usize;
    let opt_size = u16::from_le_bytes([coff[16], coff[17]]) as usize;

    let header_len = pe_off
        .checked_add(24)
        .and_then(|v| v.checked_add(opt_size))
        .and_then(|v| v.checked_add(num_sections.checked_mul(40)?))
        .ok_or_else(|| "PE header size overflows".to_string())?;
    // Real PE headers are far smaller than 16 MiB; refuse absurd values before
    // allocating on a live-module read.
    if num_sections == 0 || header_len > 16 * 1024 * 1024 {
        return Err(format!(
            "implausible PE header: {num_sections} sections, {header_len:#x} bytes"
        ));
    }
    let mut header = vec![0u8; header_len];
    if !crate::winmem::copy_into(&mut header, base) {
        return Err(format!(
            "cannot read {header_len:#x} header bytes at {base:#x}"
        ));
    }
    let pe = PeFile::parse(&header).map_err(|e| e.to_string())?;
    Ok((pe, header_len))
}
