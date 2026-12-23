//! Minimal pure-Rust reader for UE5 `.pak` v11/v12 archives.
//!
//! Only uncompressed, unencrypted entries (such as the game's `.mp4` videos)
//! are extracted. The archive itself is opened read-only and never modified.

use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

use crate::error::{Context, Error, Result};

const PAK_MAGIC: u32 = 0x5A6F_12E1;
const FOOTER_SIZE_V11_V12: u64 = 204;
const LOCAL_ENTRY_HEADER_SIZE: usize = 53;
const COPY_BUF_SIZE: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PakEntry {
    pub path: String,
    pub offset: u64,
    pub size: u64,
    pub uncompressed_size: u64,
    pub compression_method: u32,
    pub encrypted: bool,
}

pub struct PakFile {
    file: File,
    mount_point: String,
    entries: Vec<PakEntry>,
}

impl PakFile {
    pub fn open(path: &Path) -> Result<Self> {
        let mut file = File::open(path).context(|| format!("open pak {}", path.display()))?;
        let file_len = file
            .metadata()
            .context(|| format!("stat pak {}", path.display()))?
            .len();

        if file_len < FOOTER_SIZE_V11_V12 + 1 {
            return Err(Error::new(format!(
                "pak {} is too small ({file_len} bytes)",
                path.display()
            )));
        }

        // Parse the 204-byte v11/v12 footer body from EOF, plus the preceding
        // 1-byte `bEncryptedIndex` flag right before the magic.
        file.seek(SeekFrom::Start(file_len - FOOTER_SIZE_V11_V12 - 1))
            .context(|| "seek pak footer".to_owned())?;
        let mut encrypted_index_byte = [0u8; 1];
        file.read_exact(&mut encrypted_index_byte)
            .context(|| "read pak encrypted_index flag".to_owned())?;
        let mut footer = [0u8; FOOTER_SIZE_V11_V12 as usize];
        file.read_exact(&mut footer)
            .context(|| "read pak footer".to_owned())?;

        let magic = read_u32_le(&footer, 0)?;
        if magic != PAK_MAGIC {
            return Err(Error::new(format!(
                "invalid pak magic 0x{magic:08x} in {} (expected 0x{PAK_MAGIC:08x})",
                path.display()
            )));
        }
        let version = read_u32_le(&footer, 4)?;
        if version != 11 && version != 12 {
            return Err(Error::new(format!(
                "unsupported pak version {version} in {} (supported: 11, 12)",
                path.display()
            )));
        }
        let index_offset = read_u64_le(&footer, 8)?;
        let index_size = read_u64_le(&footer, 16)?;
        let encrypted_index = encrypted_index_byte[0] != 0;
        if encrypted_index {
            return Err(Error::new(format!(
                "pak {} has an encrypted index (not supported)",
                path.display()
            )));
        }
        if index_offset
            .checked_add(index_size)
            .is_none_or(|end| end > file_len)
        {
            return Err(Error::new(format!(
                "pak {} index range ({index_offset}+{index_size}) exceeds file size {file_len}",
                path.display()
            )));
        }

        // Parse primary index.
        file.seek(SeekFrom::Start(index_offset))
            .context(|| "seek pak primary index".to_owned())?;
        let mut idx_buf = vec![0u8; index_size as usize];
        file.read_exact(&mut idx_buf)
            .context(|| "read pak primary index".to_owned())?;

        let mut cur = Cursor::new(&idx_buf);
        let mount_point = cur.read_fstring().context(|| "read pak mount point".to_owned())?;
        let _num_entries = cur.read_u32().context(|| "read pak entry count".to_owned())?;
        let _path_hash_seed = cur.read_u64().context(|| "read pak path hash seed".to_owned())?;

        let has_path_hash = cur.read_i32().context(|| "read has_path_hash".to_owned())?;
        if has_path_hash != 0 {
            // offset (u64) + size (u64) + hash ([u8; 20])
            cur.skip(36).context(|| "skip path hash index ref".to_owned())?;
        }

        let has_full_dir = cur.read_i32().context(|| "read has_full_dir".to_owned())?;
        if has_full_dir == 0 {
            return Err(Error::new(format!(
                "pak {} is missing FullDirectoryIndex",
                path.display()
            )));
        }
        let full_dir_offset = cur.read_u64().context(|| "read full_dir_offset".to_owned())?;
        let full_dir_size = cur.read_u64().context(|| "read full_dir_size".to_owned())?;
        cur.skip(20).context(|| "skip full_dir hash".to_owned())?;
        if full_dir_offset
            .checked_add(full_dir_size)
            .is_none_or(|end| end > file_len)
        {
            return Err(Error::new(format!(
                "pak {} FullDirectoryIndex range ({full_dir_offset}+{full_dir_size}) exceeds file size {file_len}",
                path.display()
            )));
        }

        let encoded_entries_size = cur
            .read_u32()
            .context(|| "read encoded_entries_size".to_owned())? as usize;
        let encoded_entries = cur
            .read_bytes(encoded_entries_size)
            .context(|| "read encoded_entries".to_owned())?;

        // Parse FullDirectoryIndex.
        file.seek(SeekFrom::Start(full_dir_offset))
            .context(|| "seek pak FullDirectoryIndex".to_owned())?;
        let mut dir_buf = vec![0u8; full_dir_size as usize];
        file.read_exact(&mut dir_buf)
            .context(|| "read pak FullDirectoryIndex".to_owned())?;

        let mut dcur = Cursor::new(&dir_buf);
        let dir_count = dcur.read_u32().context(|| "read dir_count".to_owned())?;
        let mut entries = Vec::new();
        for _ in 0..dir_count {
            let dir_name = dcur.read_fstring().context(|| "read dir_name".to_owned())?;
            let file_count = dcur.read_u32().context(|| "read file_count".to_owned())?;
            for _ in 0..file_count {
                let file_name = dcur.read_fstring().context(|| "read file_name".to_owned())?;
                let encoded_offset = dcur.read_i32().context(|| "read encoded_offset".to_owned())?;
                if encoded_offset < 0 || (encoded_offset as usize) >= encoded_entries.len() {
                    return Err(Error::new(format!(
                        "invalid encoded entry offset {encoded_offset} for {dir_name}{file_name}"
                    )));
                }
                let decoded = decode_encoded_entry(encoded_entries, encoded_offset as usize)
                    .context(|| format!("decode entry {dir_name}{file_name}"))?;
                let rel_path = normalize_pak_path(&dir_name, &file_name);
                entries.push(PakEntry {
                    path: rel_path,
                    offset: decoded.offset,
                    size: decoded.size,
                    uncompressed_size: decoded.uncompressed_size,
                    compression_method: decoded.compression_method,
                    encrypted: decoded.encrypted,
                });
            }
        }

        Ok(Self {
            file,
            mount_point,
            entries,
        })
    }

    #[allow(dead_code)]
    pub fn mount_point(&self) -> &str {
        &self.mount_point
    }

    #[allow(dead_code)]
    pub fn entries(&self) -> &[PakEntry] {
        &self.entries
    }

    /// Finds an entry whose filename extension matches `ext` (case-insensitive)
    /// and whose filename stem matches `stem` (case-insensitive).
    pub fn find_by_stem_ci(&self, ext: &str, stem: &str) -> Option<&PakEntry> {
        let wanted_ext = ext.trim_start_matches('.').to_ascii_lowercase();
        self.entries.iter().find(|entry| {
            let file_name = entry
                .path
                .rsplit('/')
                .next()
                .unwrap_or(entry.path.as_str());
            let Some((entry_stem, entry_ext)) = file_name.rsplit_once('.') else {
                return false;
            };
            entry_ext.eq_ignore_ascii_case(&wanted_ext) && entry_stem.eq_ignore_ascii_case(stem)
        })
    }

    /// Streams an uncompressed, unencrypted entry straight to `dst`.
    pub fn extract_uncompressed(&mut self, entry: &PakEntry, dst: &Path) -> Result<()> {
        if entry.compression_method != 0 {
            return Err(Error::new(format!(
                "pak entry {} is compressed (method {})",
                entry.path, entry.compression_method
            )));
        }
        if entry.encrypted {
            return Err(Error::new(format!("pak entry {} is encrypted", entry.path)));
        }

        self.file
            .seek(SeekFrom::Start(entry.offset))
            .context(|| format!("seek pak entry {}", entry.path))?;
        let mut hdr = [0u8; LOCAL_ENTRY_HEADER_SIZE];
        self.file
            .read_exact(&mut hdr)
            .context(|| format!("read local FPakEntry header for {}", entry.path))?;

        let hdr_size = read_u64_le(&hdr, 8)?;
        let hdr_uncomp = read_u64_le(&hdr, 16)?;
        let hdr_comp = read_u32_le(&hdr, 24)?;
        if hdr_comp != 0 || hdr_size != entry.size || hdr_uncomp != entry.uncompressed_size {
            return Err(Error::new(format!(
                "local FPakEntry mismatch for {} (hdr size={hdr_size} uncomp={hdr_uncomp} comp={hdr_comp}; idx size={} uncomp={})",
                entry.path, entry.size, entry.uncompressed_size
            )));
        }

        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)
                .context(|| format!("create directory {}", parent.display()))?;
        }
        let out_file =
            File::create(dst).context(|| format!("create extracted file {}", dst.display()))?;
        let mut writer = BufWriter::new(out_file);
        let mut reader = BufReader::new((&mut self.file).take(entry.size));
        let mut buf = vec![0u8; COPY_BUF_SIZE];
        let mut copied: u64 = 0;
        loop {
            let n = reader
                .read(&mut buf)
                .context(|| format!("read payload for {}", entry.path))?;
            if n == 0 {
                break;
            }
            writer
                .write_all(&buf[..n])
                .context(|| format!("write extracted file {}", dst.display()))?;
            copied += n as u64;
        }
        writer
            .flush()
            .context(|| format!("flush extracted file {}", dst.display()))?;

        if copied != entry.size {
            return Err(Error::new(format!(
                "short read for {} ({copied} of {} bytes)",
                entry.path, entry.size
            )));
        }
        Ok(())
    }
}

struct DecodedEntry {
    offset: u64,
    size: u64,
    uncompressed_size: u64,
    compression_method: u32,
    encrypted: bool,
}

fn decode_encoded_entry(encoded: &[u8], start: usize) -> Result<DecodedEntry> {
    let mut cur = Cursor::new(encoded);
    cur.pos = start;
    let bits = cur.read_u32().context(|| "read encoded flags".to_owned())?;
    let comp_method_idx = (bits >> 23) & 0x3f;
    let _comp_block_count = (bits >> 6) & 0xffff;
    let encrypted = ((bits >> 22) & 1) != 0;
    let is_off32 = ((bits >> 31) & 1) != 0;
    let is_uncomp32 = ((bits >> 30) & 1) != 0;
    let is_size32 = ((bits >> 29) & 1) != 0;

    let offset = if is_off32 {
        u64::from(cur.read_u32().context(|| "read u32 offset".to_owned())?)
    } else {
        cur.read_u64().context(|| "read u64 offset".to_owned())?
    };
    let uncompressed_size = if is_uncomp32 {
        u64::from(
            cur.read_u32()
                .context(|| "read u32 uncompressed_size".to_owned())?,
        )
    } else {
        cur.read_u64()
            .context(|| "read u64 uncompressed_size".to_owned())?
    };
    let size = if comp_method_idx != 0 {
        if is_size32 {
            u64::from(
                cur.read_u32()
                    .context(|| "read u32 compressed_size".to_owned())?,
            )
        } else {
            cur.read_u64()
                .context(|| "read u64 compressed_size".to_owned())?
        }
    } else {
        uncompressed_size
    };

    Ok(DecodedEntry {
        offset,
        size,
        uncompressed_size,
        compression_method: comp_method_idx,
        encrypted,
    })
}

fn normalize_pak_path(dir_name: &str, file_name: &str) -> String {
    let joined = format!("{}{}", dir_name.replace('\\', "/"), file_name.replace('\\', "/"));
    let mut s = joined.as_str();
    while let Some(rest) = s.strip_prefix("./").or_else(|| s.strip_prefix('/')) {
        s = rest;
    }
    s.to_owned()
}

fn read_u32_le(bytes: &[u8], offset: usize) -> Result<u32> {
    let slice = bytes
        .get(offset..offset + 4)
        .ok_or_else(|| Error::new("unexpected EOF reading u32"))?;
    Ok(u32::from_le_bytes(slice.try_into().expect("4 bytes")))
}

fn read_u64_le(bytes: &[u8], offset: usize) -> Result<u64> {
    let slice = bytes
        .get(offset..offset + 8)
        .ok_or_else(|| Error::new("unexpected EOF reading u64"))?;
    Ok(u64::from_le_bytes(slice.try_into().expect("8 bytes")))
}

struct Cursor<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn read_bytes(&mut self, len: usize) -> Result<&'a [u8]> {
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| Error::new("cursor overflow"))?;
        let slice = self
            .data
            .get(self.pos..end)
            .ok_or_else(|| Error::new("unexpected EOF in pak index"))?;
        self.pos = end;
        Ok(slice)
    }

    fn skip(&mut self, len: usize) -> Result<()> {
        let _ = self.read_bytes(len)?;
        Ok(())
    }

    fn read_u32(&mut self) -> Result<u32> {
        let b = self.read_bytes(4)?;
        Ok(u32::from_le_bytes(b.try_into().expect("4 bytes")))
    }

    fn read_i32(&mut self) -> Result<i32> {
        let b = self.read_bytes(4)?;
        Ok(i32::from_le_bytes(b.try_into().expect("4 bytes")))
    }

    fn read_u64(&mut self) -> Result<u64> {
        let b = self.read_bytes(8)?;
        Ok(u64::from_le_bytes(b.try_into().expect("8 bytes")))
    }

    fn read_fstring(&mut self) -> Result<String> {
        let len = self.read_i32()?;
        if len == 0 {
            return Ok(String::new());
        }
        if len > 0 {
            let raw = self.read_bytes(len as usize)?;
            let trimmed = raw.strip_suffix(&[0]).unwrap_or(raw);
            return String::from_utf8(trimmed.to_vec())
                .map_err(|err| Error::new(format!("invalid UTF-8 FString: {err}")));
        }
        let u16_count = len
            .checked_neg()
            .ok_or_else(|| Error::new("FString length overflow"))? as usize;
        let byte_len = u16_count
            .checked_mul(2)
            .ok_or_else(|| Error::new("FString UTF-16 length overflow"))?;
        let raw = self.read_bytes(byte_len)?;
        let mut units = Vec::with_capacity(u16_count);
        for chunk in raw.as_chunks::<2>().0 {
            units.push(u16::from_le_bytes(*chunk));
        }
        if units.last() == Some(&0) {
            units.pop();
        }
        String::from_utf16(&units)
            .map_err(|err| Error::new(format!("invalid UTF-16 FString: {err}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_pak_path(name: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("time")
            .as_nanos();
        std::env::temp_dir().join(format!("pndm_pak_test_{name}_{nanos}.pak"))
    }

    fn push_fstring(out: &mut Vec<u8>, s: &str) {
        if s.is_empty() {
            out.extend_from_slice(&0i32.to_le_bytes());
            return;
        }
        let len = (s.len() + 1) as i32;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(s.as_bytes());
        out.push(0);
    }

    fn push_local_entry(out: &mut Vec<u8>, payload: &[u8]) -> u64 {
        let offset = out.len() as u64;
        out.extend_from_slice(&0u64.to_le_bytes()); // offset = 0
        out.extend_from_slice(&(payload.len() as u64).to_le_bytes()); // size
        out.extend_from_slice(&(payload.len() as u64).to_le_bytes()); // uncomp_size
        out.extend_from_slice(&0u32.to_le_bytes()); // comp_method = 0
        out.extend_from_slice(&[0u8; 20]); // sha1
        out.push(0); // flags
        out.extend_from_slice(&0u32.to_le_bytes()); // comp_block_size
        out.extend_from_slice(payload);
        offset
    }

    fn write_encoded_uncompressed(out: &mut Vec<u8>, offset: u64, size: u64) -> i32 {
        let pos = out.len() as i32;
        let bits = (1u32 << 31) | (1u32 << 30); // off32 + uncomp32, comp_idx = 0
        out.extend_from_slice(&bits.to_le_bytes());
        out.extend_from_slice(&(offset as u32).to_le_bytes());
        out.extend_from_slice(&(size as u32).to_le_bytes());
        pos
    }

    fn build_synthetic_pak(files: &[(&str, &str, &[u8])]) -> Vec<u8> {
        let mut pak = Vec::new();
        let mut encoded = Vec::new();
        let mut dir_entries = Vec::new();

        for (dir, file, data) in files {
            let off = push_local_entry(&mut pak, data);
            let enc_off = write_encoded_uncompressed(&mut encoded, off, data.len() as u64);
            dir_entries.push((*dir, *file, enc_off));
        }

        let full_dir_offset = pak.len() as u64;
        let mut full_dir = Vec::new();
        full_dir.extend_from_slice(&(dir_entries.len() as u32).to_le_bytes());
        for (dir, file, enc_off) in &dir_entries {
            push_fstring(&mut full_dir, dir);
            full_dir.extend_from_slice(&1u32.to_le_bytes());
            push_fstring(&mut full_dir, file);
            full_dir.extend_from_slice(&enc_off.to_le_bytes());
        }
        pak.extend_from_slice(&full_dir);

        let index_offset = pak.len() as u64;
        let mut index = Vec::new();
        push_fstring(&mut index, "../../../");
        index.extend_from_slice(&(dir_entries.len() as u32).to_le_bytes());
        index.extend_from_slice(&0u64.to_le_bytes()); // path_hash_seed
        index.extend_from_slice(&0i32.to_le_bytes()); // has_path_hash = 0
        index.extend_from_slice(&1i32.to_le_bytes()); // has_full_dir = 1
        index.extend_from_slice(&full_dir_offset.to_le_bytes());
        index.extend_from_slice(&(full_dir.len() as u64).to_le_bytes());
        index.extend_from_slice(&[0u8; 20]); // full_dir_hash
        index.extend_from_slice(&(encoded.len() as u32).to_le_bytes());
        index.extend_from_slice(&encoded);
        pak.extend_from_slice(&index);

        pak.push(0); // bEncryptedIndex = false
        let mut footer = [0u8; FOOTER_SIZE_V11_V12 as usize];
        footer[0..4].copy_from_slice(&PAK_MAGIC.to_le_bytes());
        footer[4..8].copy_from_slice(&12u32.to_le_bytes());
        footer[8..16].copy_from_slice(&index_offset.to_le_bytes());
        footer[16..24].copy_from_slice(&(index.len() as u64).to_le_bytes());
        pak.extend_from_slice(&footer);
        pak
    }

    #[test]
    fn opens_and_extracts_uncompressed_v12_entries() {
        let mp4_bytes = b"\x00\x00\x00\x18ftypmp42synthetic-video-payload";
        let txt_bytes = b"hello pak";
        let pak_bytes = build_synthetic_pak(&[
            ("Content/Bacchus/Movie/Fam/", "T_TEST_A.mp4", mp4_bytes),
            ("Content/Other/", "foo.txt", txt_bytes),
        ]);

        let pak_path = temp_pak_path("v12");
        fs::write(&pak_path, pak_bytes).expect("write pak");

        let mut pak = PakFile::open(&pak_path).expect("open pak");
        assert_eq!(pak.mount_point(), "../../../");
        assert_eq!(pak.entries().len(), 2);

        let entry = pak
            .find_by_stem_ci("mp4", "t_test_a")
            .expect("find mp4")
            .clone();
        assert_eq!(entry.path, "Content/Bacchus/Movie/Fam/T_TEST_A.mp4");
        assert_eq!(entry.size, mp4_bytes.len() as u64);

        let out_path = pak_path.with_extension("mp4");
        pak.extract_uncompressed(&entry, &out_path)
            .expect("extract mp4");
        assert_eq!(fs::read(&out_path).expect("read out"), mp4_bytes);

        let _ = fs::remove_file(&pak_path);
        let _ = fs::remove_file(&out_path);
    }

    #[test]
    fn rejects_invalid_magic() {
        let pak_path = temp_pak_path("bad_magic");
        fs::write(&pak_path, vec![0u8; (FOOTER_SIZE_V11_V12 + 1) as usize])
            .expect("write bad pak");
        let err = match PakFile::open(&pak_path) {
            Ok(_) => panic!("expected invalid magic error"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("invalid pak magic"));
        let _ = fs::remove_file(&pak_path);
    }
}
