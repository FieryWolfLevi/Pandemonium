//! Ground-truth integration test.
//!
//! Runs only when the exact game executable is available.  Set
//! `PNDM_GAME_EXE` to override the path; otherwise standard Steam library
//! locations are tried.

use pndm_scan::resolve::SYMBOLS;
use pndm_scan::{resolve_all, resolve_all_timed, FileImage, Image, MemoryImage};
use std::path::PathBuf;
use std::time::Instant;

const FIXTURE: &str = include_str!("fixtures/pgst_27229662.json");
const DEFAULT_GAME_EXE: &str =
    "steamapps/common/PUKEY_GODDESS_SHOT_TRICK/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe";

fn candidate_paths() -> Vec<PathBuf> {
    // An explicit override wins; do not silently fall back to a different
    // build when the user pointed us at a specific executable.
    if let Some(path) = std::env::var_os("PNDM_GAME_EXE") {
        return vec![PathBuf::from(path)];
    }
    let mut out = Vec::new();
    for var in ["HOME", "USERPROFILE"] {
        let Some(home) = std::env::var_os(var) else {
            continue;
        };
        let home = PathBuf::from(home);
        for root in [
            ".steam/steam",
            ".local/share/Steam",
            ".steam/root",
            "Library/Application Support/Steam",
        ] {
            out.push(home.join(root).join(DEFAULT_GAME_EXE));
        }
    }
    out.push(PathBuf::from(DEFAULT_GAME_EXE));
    out
}

fn parse_rva(value: &serde_json::Value) -> u32 {
    match value {
        serde_json::Value::String(s) => {
            let s = s.trim();
            if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
                u32::from_str_radix(hex, 16).unwrap_or_else(|e| panic!("bad RVA {s:?}: {e}"))
            } else {
                s.parse().unwrap_or_else(|e| panic!("bad RVA {s:?}: {e}"))
            }
        }
        serde_json::Value::Number(n) => n
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .unwrap_or_else(|| panic!("bad RVA number {n}")),
        other => panic!("bad RVA value {other:?}"),
    }
}

#[test]
fn resolves_fixture_ground_truth() {
    let Some(path) = candidate_paths().into_iter().find(|p| p.is_file()) else {
        eprintln!("skipped: game executable not found (set PNDM_GAME_EXE to enable)");
        return;
    };

    let fixture: serde_json::Value = serde_json::from_str(FIXTURE).expect("fixture JSON");
    let expected_sha = fixture["exe_sha256"].as_str().expect("fixture sha256");
    let expected_engine = fixture["engine"].as_str().expect("fixture engine");
    let expected_rvas = fixture["rva"].as_object().expect("fixture rva map");

    let image = FileImage::open(&path).expect("open game executable");
    let started = Instant::now();
    let (offsets, timings) = resolve_all_timed(&image);
    let elapsed = started.elapsed();

    assert_eq!(
        offsets.exe_sha256,
        expected_sha,
        "{} is not the fixture build; refusing to compare RVAs",
        path.display()
    );

    assert_eq!(offsets.engine, expected_engine, "engine version mismatch");

    let mut mismatches = Vec::new();
    for symbol in SYMBOLS {
        let expected = parse_rva(
            expected_rvas
                .get(symbol.name)
                .unwrap_or_else(|| panic!("fixture has no {}", symbol.name)),
        );
        match offsets.rva.get(symbol.name) {
            Some(&actual) if actual == expected => {}
            Some(&actual) => mismatches.push(format!(
                "{}: got {actual:#x}, expected {expected:#x}",
                symbol.name
            )),
            None => mismatches.push(format!(
                "{}: failed: {}",
                symbol.name,
                offsets
                    .failures
                    .get(symbol.name)
                    .map(String::as_str)
                    .unwrap_or("unknown")
            )),
        }
    }
    assert!(
        mismatches.is_empty(),
        "resolver mismatches:\n{}",
        mismatches.join("\n")
    );

    for (name, duration) in timings {
        eprintln!("{name}: {:.2}ms", duration.as_secs_f64() * 1000.0);
    }
    eprintln!("total scan time: {:.2}ms", elapsed.as_secs_f64() * 1000.0);
}

/// Build the loader's in-memory layout (`headers` at 0, sections at their
/// RVAs, `SizeOfImage` bytes total) from the on-disk file and check that every
/// resolver returns exactly the same answer on both.
#[test]
fn memory_image_matches_file_image() {
    let Some(path) = candidate_paths().into_iter().find(|p| p.is_file()) else {
        eprintln!("skipped: game executable not found (set PNDM_GAME_EXE to enable)");
        return;
    };

    let file = FileImage::open(&path).expect("open game executable");
    let pe = file.pe();
    let image_size = pe.size_of_image as usize;
    assert!(image_size > 0, "fixture exe has no SizeOfImage");

    // Lay out the image exactly like the Windows loader would.
    let mut mapped = vec![0u8; image_size];
    let header_len = (pe.size_of_headers as usize)
        .max(0x400)
        .min(image_size)
        .min(file.bytes().len());
    mapped[..header_len].copy_from_slice(&file.bytes()[..header_len]);
    for section in &pe.sections {
        let raw_size = section.raw_size as usize;
        if raw_size == 0 {
            continue;
        }
        let src_start = section.raw_offset as usize;
        let src = file
            .bytes()
            .get(src_start..src_start + raw_size)
            .unwrap_or_else(|| panic!("section {} raw bytes out of range", section.name));
        let dst_start = section.rva as usize;
        let dst = mapped
            .get_mut(dst_start..dst_start + raw_size)
            .unwrap_or_else(|| panic!("section {} does not fit in SizeOfImage", section.name));
        dst.copy_from_slice(src);
    }

    let file_offsets = resolve_all(&file);
    assert!(
        file_offsets.is_complete(),
        "file image scan did not resolve every symbol"
    );

    let memory = MemoryImage::from_bytes(pe.image_base, mapped.clone()).expect("memory image");
    let memory_offsets = resolve_all(&memory);

    assert_eq!(memory_offsets.engine, file_offsets.engine, "engine version");
    assert_eq!(
        memory_offsets.rva, file_offsets.rva,
        "resolved RVAs differ between file and memory image"
    );
    assert_eq!(
        memory_offsets.failures, file_offsets.failures,
        "resolver failures differ between file and memory image"
    );

    // Windows ASLR loads the module somewhere other than the preferred base,
    // so pointers stored in the image (GNatives) are relocated.  `MemoryImage`
    // must use the actual base for `va_to_rva`; simulate that here.
    let preferred = pe.image_base;
    let delta = 0x1_0000_0000u64;
    let actual = preferred + delta;
    let gnatives = *file_offsets.rva.get("GNatives").expect("GNatives RVA") as usize;
    let mut relocated = mapped;
    for index in 0..256usize {
        let offset = gnatives + index * 8;
        let bytes: [u8; 8] = relocated[offset..offset + 8].try_into().unwrap();
        let value = u64::from_le_bytes(bytes);
        if value >= preferred && value - preferred < image_size as u64 {
            relocated[offset..offset + 8].copy_from_slice(&(value + delta).to_le_bytes());
        }
    }
    let relocated_memory = MemoryImage::from_bytes(actual, relocated).expect("relocated image");
    assert_eq!(
        resolve_all(&relocated_memory).rva,
        file_offsets.rva,
        "resolvers must work on a relocated (ASLR) memory image"
    );
}
