//! Symbol resolution for the PUKEY GODDESS SHOT TRICK executable.
//!
//! Resolvers only see the [`Image`] trait, so the same code runs against the
//! on-disk PE file ([`FileImage`]) and against a loaded module in memory
//! (`MemoryImage`).  Windows-only helpers (`MemoryImage::from_loaded_module`,
//! `read_module_pe`, `winmem`) snapshot/read a live module; everything else
//! is platform-independent and never launches the game.  All game knowledge
//! lives in signatures, UE structure semantics and `.pdata`; no observed RVA is
//! hard-coded.
//!
//! ```no_run
//! use pndm_scan::{image::FileImage, resolve_all};
//!
//! let image = FileImage::open("game.exe")?;
//! let offsets = resolve_all(&image);
//! for (name, rva) in &offsets.rva {
//!     println!("{name} = {rva:#x}");
//! }
//! # Ok::<(), std::io::Error>(())
//! ```

pub mod code;
pub mod image;
pub mod layout;
pub mod pattern;
pub mod pe;
pub mod resolve;
#[cfg(windows)]
pub mod winmem;

#[cfg(windows)]
pub use image::read_module_pe;
pub use image::{FileImage, Image, MemoryImage};
pub use layout::GUObjectArrayLayout;
pub use resolve::{resolve_engine_version, Symbol, SYMBOLS};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

/// Result of one full scan, ready to be written to `offsets.json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Offsets {
    pub exe_sha256: String,
    pub engine: String,
    pub rva: BTreeMap<String, u32>,
    /// symbol name -> human-readable failure reason
    #[serde(default)]
    pub failures: BTreeMap<String, String>,
    /// Calibrated `FUObjectArray` layout, filled in by the loader at startup
    /// (see [`layout`]).  Absent for a cache written by the offline scanner.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layout: Option<GUObjectArrayLayout>,
}

impl Offsets {
    pub fn is_complete(&self) -> bool {
        !self.engine.is_empty() && self.failures.is_empty() && self.rva.len() == SYMBOLS.len()
    }

    pub fn rva(&self, symbol: &str) -> Option<u32> {
        self.rva.get(symbol).copied()
    }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// Resolve every symbol, recording per-symbol wall-clock time.
pub fn resolve_all_timed(image: &dyn Image) -> (Offsets, Vec<(&'static str, Duration)>) {
    let mut offsets = Offsets {
        exe_sha256: sha256_hex(image.bytes()),
        ..Offsets::default()
    };
    let mut timings = Vec::with_capacity(SYMBOLS.len() + 1);

    let started = Instant::now();
    match resolve_engine_version(image) {
        Ok(engine) => offsets.engine = engine,
        Err(err) => {
            offsets.failures.insert("EngineVersion".into(), err);
        }
    }
    timings.push(("EngineVersion", started.elapsed()));

    for symbol in SYMBOLS {
        let started = Instant::now();
        match (symbol.resolve)(image) {
            Ok(rva) => {
                offsets.rva.insert(symbol.name.into(), rva);
            }
            Err(err) => {
                offsets.failures.insert(symbol.name.into(), err);
            }
        }
        timings.push((symbol.name, started.elapsed()));
    }

    (offsets, timings)
}

/// Resolve every symbol without timing information.
pub fn resolve_all(image: &dyn Image) -> Offsets {
    resolve_all_timed(image).0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_known_vector() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn offsets_roundtrip_json() {
        let mut offsets = Offsets {
            exe_sha256: "deadbeef".into(),
            engine: "5.8".into(),
            ..Offsets::default()
        };
        offsets.rva.insert("GUObjectArray".into(), 0x1234);
        let json = serde_json::to_string(&offsets).unwrap();
        let parsed: Offsets = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed, offsets);
    }
}
