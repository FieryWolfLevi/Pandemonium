//! Minimal ZIP reader used to install `loader-scripts.zip`.
//!
//! `release.json` names a directory (`dest`) and marks one asset with
//! `"unzip": true`; the installer extracts that archive into the directory
//! instead of copying the archive itself. This module implements the subset of
//! ZIP that release assets use (stored and deflated entries, no encryption, no
//! ZIP64) and validates every name before it can become a path.
//!
//! The same rules as `native/pndm-proxy/src/zip.rs` apply: zip-slip and
//! drive-relative names are rejected, and output sizes are capped so a hostile
//! archive cannot exhaust memory or disk.

use std::io::Read;
use std::path::PathBuf;

use crate::error::{Error, Result};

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
pub fn read(bytes: &[u8]) -> Result<Vec<Entry>> {
    if bytes.len() < 22 {
        return Err(Error::new("loader-scripts.zip is too short"));
    }
    let eocd = find_eocd(bytes)
        .ok_or_else(|| Error::new("loader-scripts.zip has no end-of-central-directory"))?;
    let disk = u16_at(bytes, eocd + 4).ok_or_else(truncated)?;
    let cd_disk = u16_at(bytes, eocd + 6).ok_or_else(truncated)?;
    let entries_disk = u16_at(bytes, eocd + 8).ok_or_else(truncated)?;
    let entries_total = u16_at(bytes, eocd + 10).ok_or_else(truncated)?;
    let cd_size = u32_at(bytes, eocd + 12).ok_or_else(truncated)? as usize;
    let cd_offset = u32_at(bytes, eocd + 16).ok_or_else(truncated)? as usize;

    if disk != 0 || cd_disk != 0 || entries_disk != entries_total {
        return Err(Error::new("loader-scripts.zip: multi-disk zips are not supported"));
    }
    if entries_total == 0xffff || cd_offset == 0xffff_ffff || cd_size == 0xffff_ffff {
        return Err(Error::new("loader-scripts.zip: ZIP64 is not supported"));
    }
    if cd_offset
        .checked_add(cd_size)
        .is_none_or(|end| end > bytes.len())
    {
        return Err(Error::new(
            "loader-scripts.zip: central directory is outside the file",
        ));
    }

    let mut entries = Vec::new();
    let mut pos = cd_offset;
    let mut total = 0usize;
    for _ in 0..entries_total {
        if u32_at(bytes, pos) != Some(0x0201_4b50) {
            return Err(Error::new(format!(
                "loader-scripts.zip: bad central-directory signature at {pos}"
            )));
        }
        let flags = u16_at(bytes, pos + 8).ok_or_else(truncated)?;
        let method = u16_at(bytes, pos + 10).ok_or_else(truncated)?;
        let crc = u32_at(bytes, pos + 16).ok_or_else(truncated)?;
        let compressed = u32_at(bytes, pos + 20).ok_or_else(truncated)? as usize;
        let uncompressed = u32_at(bytes, pos + 24).ok_or_else(truncated)? as usize;
        let name_len = u16_at(bytes, pos + 28).ok_or_else(truncated)? as usize;
        let extra_len = u16_at(bytes, pos + 30).ok_or_else(truncated)? as usize;
        let comment_len = u16_at(bytes, pos + 32).ok_or_else(truncated)? as usize;
        let local_offset = u32_at(bytes, pos + 42).ok_or_else(truncated)? as usize;

        if flags & 1 != 0 {
            return Err(Error::new(
                "loader-scripts.zip: encrypted entries are not supported",
            ));
        }
        if uncompressed > MAX_ENTRY_BYTES {
            return Err(Error::new(format!(
                "loader-scripts.zip entry exceeds {MAX_ENTRY_BYTES} bytes"
            )));
        }
        total = total.saturating_add(uncompressed);
        if total > MAX_TOTAL_BYTES {
            return Err(Error::new(
                "loader-scripts.zip expands beyond the size limit",
            ));
        }
        if entries.len() >= MAX_ENTRIES {
            return Err(Error::new("loader-scripts.zip has too many entries"));
        }

        let name_start = pos + 46;
        let name_bytes = bytes
            .get(name_start..name_start + name_len)
            .ok_or_else(truncated)?;
        let name = std::str::from_utf8(name_bytes)
            .map_err(|_| Error::new("loader-scripts.zip has a non-UTF-8 entry name"))?
            .to_owned();
        if safe_relative(&name).is_none() {
            return Err(Error::new(format!(
                "loader-scripts.zip has an unsafe entry path {name:?}"
            )));
        }

        let next = name_start + name_len + extra_len + comment_len;
        if next > bytes.len() {
            return Err(Error::new(
                "loader-scripts.zip: central directory entry is outside the file",
            ));
        }
        pos = next;

        if u32_at(bytes, local_offset) != Some(0x0403_4b50) {
            return Err(Error::new(format!(
                "loader-scripts.zip: bad local-header signature for {name:?}"
            )));
        }
        let local_name_len = u16_at(bytes, local_offset + 26).ok_or_else(truncated)? as usize;
        let local_extra_len = u16_at(bytes, local_offset + 28).ok_or_else(truncated)? as usize;
        let data_start = local_offset + 30 + local_name_len + local_extra_len;
        let compressed_bytes = bytes
            .get(
                data_start
                    ..data_start
                        .checked_add(compressed)
                        .ok_or_else(|| Error::new("loader-scripts.zip: size overflow"))?,
            )
            .ok_or_else(|| Error::new("loader-scripts.zip: entry data is outside the file"))?;

        let data = match method {
            0 => {
                if compressed != uncompressed {
                    return Err(Error::new(format!(
                        "loader-scripts.zip: stored entry {name:?} has inconsistent sizes"
                    )));
                }
                compressed_bytes.to_vec()
            }
            8 => inflate(compressed_bytes, uncompressed, &name)?,
            other => {
                return Err(Error::new(format!(
                    "loader-scripts.zip: unsupported compression method {other} for {name:?}"
                )));
            }
        };
        if data.len() != uncompressed {
            return Err(Error::new(format!(
                "loader-scripts.zip: {name:?} is {} bytes, expected {uncompressed}",
                data.len()
            )));
        }
        if crc32(&data) != crc {
            return Err(Error::new(format!(
                "loader-scripts.zip: {name:?} failed its CRC check"
            )));
        }
        entries.push(Entry {
            is_dir: name.ends_with('/'),
            name,
            data,
        });
    }
    Ok(entries)
}

/// Validate a relative path from a zip entry or release manifest.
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

fn truncated() -> Error {
    Error::new("loader-scripts.zip is truncated")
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

fn inflate(data: &[u8], expected: usize, name: &str) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity(expected.min(64 * 1024));
    let mut decoder = flate2::read::DeflateDecoder::new(data).take(expected as u64 + 1);
    decoder
        .read_to_end(&mut out)
        .map_err(|error| Error::new(format!("loader-scripts.zip: {name:?}: {error}")))?;
    if out.len() > expected {
        return Err(Error::new(format!(
            "loader-scripts.zip: {name:?} expands beyond its declared size"
        )));
    }
    Ok(out)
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

#[cfg(test)]
pub(crate) fn build_stored(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut local = Vec::new();
    let mut central = Vec::new();
    for (name, data) in entries {
        let offset = local.len() as u32;
        let crc = crc32(data);
        let size = data.len() as u32;
        let name = name.as_bytes();
        local.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        local.extend_from_slice(&20u16.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(&crc.to_le_bytes());
        local.extend_from_slice(&size.to_le_bytes());
        local.extend_from_slice(&size.to_le_bytes());
        local.extend_from_slice(&(name.len() as u16).to_le_bytes());
        local.extend_from_slice(&0u16.to_le_bytes());
        local.extend_from_slice(name);
        local.extend_from_slice(data);

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&(name.len() as u16).to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u32.to_le_bytes());
        central.extend_from_slice(&offset.to_le_bytes());
        central.extend_from_slice(name);
    }

    let cd_offset = local.len() as u32;
    let cd_size = central.len() as u32;
    let mut out = local;
    out.extend_from_slice(&central);
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_stored_entries() {
        let bytes = build_stored(&[("Scripts/main.lua", b"print('hi')")]);
        let entries = read(&bytes).expect("read zip");
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "Scripts/main.lua");
        assert_eq!(entries[0].data, b"print('hi')");
        assert!(!entries[0].is_dir);
    }

    #[test]
    fn rejects_path_traversal() {
        assert!(safe_relative("../evil").is_none());
        assert!(safe_relative("C:/Windows/evil").is_none());
        assert!(safe_relative("/etc/passwd").is_none());
        assert!(safe_relative("a/../../b").is_none());
        assert!(safe_relative("a/\u{7}b").is_none());
        assert_eq!(
            safe_relative("a/b.txt").unwrap(),
            PathBuf::from("a").join("b.txt")
        );
    }

    #[test]
    fn rejects_unsafe_names_in_the_archive() {
        let bytes = build_stored(&[("../outside.lua", b"x")]);
        assert!(read(&bytes).is_err());
    }
}
