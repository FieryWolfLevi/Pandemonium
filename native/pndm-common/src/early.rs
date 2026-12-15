//! Earliest safe worker initialization outside `DllMain`.
//!
//! Runs on the loader worker thread before executable hashing, signature
//! scanning, or `UGameEngine::Tick`: discovers opt-in `loadStage = "early"`
//! mods and mirrors enabled cooked pak triples (`Content/Paks/~mods/`) so UE5
//! can mount them during early engine startup.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use crate::LoaderPaths;

const PAK_PREFIX: &str = "PNDM_";
const LEGACY_PREFIX: &str = "PGST_";
const SIG_EXT: &str = ".pndmsig";
const EXTS: [&str; 3] = ["ucas", "utoc", "pak"];
const SIG_CHUNK: usize = 64 * 1024;

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct EarlyScan {
    pub early_mods: Vec<String>,
    pub paks_copied: usize,
    pub paks_removed: usize,
}

fn is_valid_id(id: &str) -> bool {
    !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn sanitize(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// FNV-1a signature matching `core.paks.signature` in Lua.
pub fn pak_signature(path: &Path) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let mut h: u64 = 1_469_598_103_934_665_603;
    let mut feed = |buf: &[u8]| {
        for &b in buf {
            h = (h ^ u64::from(b)).wrapping_mul(1_099_511_628_211);
        }
    };
    let mut buf = vec![0u8; SIG_CHUNK];
    let n = file.read(&mut buf).ok()?;
    feed(&buf[..n]);
    if size > SIG_CHUNK as u64 {
        let tail_start = (SIG_CHUNK as u64).max(size - SIG_CHUNK as u64);
        if file.seek(SeekFrom::Start(tail_start)).is_ok() {
            let n2 = file.read(&mut buf).ok()?;
            feed(&buf[..n2]);
        }
    }
    Some(format!("{size}:{h:016x}"))
}

fn read_enabled_map(state_path: &Path) -> HashMap<String, bool> {
    let mut out = HashMap::new();
    let Ok(text) = fs::read_to_string(state_path) else {
        return out;
    };
    let Ok(json) = serde_json::from_str::<serde_json::Value>(&text) else {
        return out;
    };
    if let Some(obj) = json.get("enabled").and_then(|v| v.as_object()) {
        for (k, v) in obj {
            if let Some(b) = v.as_bool() {
                out.insert(k.clone(), b);
            }
        }
    }
    out
}

struct PakEntry {
    dst: String,
    src: PathBuf,
    size: u64,
    sig: String,
}

fn collect_mod_paks(mod_dir: &Path, id: &str) -> Vec<PakEntry> {
    let paks_dir = mod_dir.join("paks");
    let Ok(entries) = fs::read_dir(&paks_dir) else {
        return Vec::new();
    };
    let mut groups: BTreeMap<String, HashMap<&'static str, PathBuf>> = BTreeMap::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !entry.file_type().is_ok_and(|t| t.is_file()) {
            continue;
        }
        let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
            continue;
        };
        let ext_lower = ext.to_ascii_lowercase();
        let key = match ext_lower.as_str() {
            "ucas" => "ucas",
            "utoc" => "utoc",
            "pak" => "pak",
            _ => continue,
        };
        let Some(base) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        groups.entry(base.to_string()).or_default().insert(key, path);
    }

    let mut out = Vec::new();
    let mut used_groups = HashSet::new();
    for (base, map) in groups {
        if EXTS.iter().any(|e| !map.contains_key(e)) {
            continue;
        }
        let stripped = base.strip_suffix("_P").unwrap_or(&base);
        let stem = sanitize(stripped);
        let mut group = format!("{PAK_PREFIX}{id}_{stem}_P");
        if used_groups.contains(&group) {
            let mut n = 2usize;
            while used_groups.contains(&format!("{PAK_PREFIX}{id}_{stem}_{n}_P")) {
                n += 1;
            }
            group = format!("{PAK_PREFIX}{id}_{stem}_{n}_P");
        }
        used_groups.insert(group.clone());
        for ext in EXTS {
            let src = &map[ext];
            let size = src.metadata().map(|m| m.len()).unwrap_or(0);
            let sig = pak_signature(src).unwrap_or_default();
            out.push(PakEntry {
                dst: format!("{group}.{ext}"),
                src: src.clone(),
                size,
                sig,
            });
        }
    }
    out
}

fn sync_paks(pak_dir: &Path, desired: &[PakEntry]) -> (usize, usize) {
    if fs::create_dir_all(pak_dir).is_err() {
        return (0, 0);
    }
    let mut copied = 0usize;
    let mut removed = 0usize;
    let mut want_files: BTreeSet<String> = BTreeSet::new();

    for entry in desired {
        want_files.insert(entry.dst.clone());
        want_files.insert(format!("{}{}", entry.dst, SIG_EXT));
        let dst_path = pak_dir.join(&entry.dst);
        let sig_path = pak_dir.join(format!("{}{}", entry.dst, SIG_EXT));
        let up_to_date = dst_path
            .metadata()
            .is_ok_and(|m| m.is_file() && m.len() == entry.size)
            && fs::read_to_string(&sig_path).is_ok_and(|s| s == entry.sig);
        if !up_to_date {
            let tmp_path = pak_dir.join(format!("{}.tmp", entry.dst));
            if fs::copy(&entry.src, &tmp_path).is_ok() && fs::rename(&tmp_path, &dst_path).is_ok() {
                let _ = fs::write(&sig_path, &entry.sig);
                copied += 1;
            } else {
                let _ = fs::remove_file(&tmp_path);
            }
        }
    }

    if let Ok(entries) = fs::read_dir(pak_dir) {
        for entry in entries.flatten() {
            if !entry.file_type().is_ok_and(|t| t.is_file()) {
                continue;
            }
            let Some(name) = entry.file_name().to_str().map(str::to_string) else {
                continue;
            };
            let is_managed = name.starts_with(PAK_PREFIX) || name.starts_with(LEGACY_PREFIX);
            if is_managed
                && !want_files.contains(&name)
                && fs::remove_file(entry.path()).is_ok()
            {
                removed += 1;
            }
        }
    }

    (copied, removed)
}

/// Inspect `Mods/` + `config/state.json` and sync cooked paks on the worker
/// thread before UE mounts `Content/Paks/`.
pub fn prepare(paths: &LoaderPaths) -> EarlyScan {
    if paths.switch("no-lua").exists() || crate::safeboot::session_no_mods() {
        return EarlyScan::default();
    }

    let enabled_map = read_enabled_map(&paths.state());
    let mut mod_ids = Vec::new();
    if let Ok(entries) = fs::read_dir(paths.mods_dir()) {
        for entry in entries.flatten() {
            if !entry.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            let Some(id) = entry.file_name().to_str().map(str::to_string) else {
                continue;
            };
            if id.starts_with('_') || id.starts_with('.') || !is_valid_id(&id) {
                continue;
            }
            mod_ids.push(id);
        }
    }
    mod_ids.sort();

    let mut early_mods = Vec::new();
    let mut desired_paks = Vec::new();
    for id in mod_ids {
        let mod_dir = paths.mods_dir().join(&id);
        let Ok(text) = fs::read_to_string(mod_dir.join("mod.json")) else {
            continue;
        };
        let Ok(manifest) = serde_json::from_str::<serde_json::Value>(&text) else {
            continue;
        };
        if manifest.get("format").and_then(|v| v.as_i64()) != Some(1) {
            continue;
        }
        if manifest.get("id").and_then(|v| v.as_str()) != Some(id.as_str()) {
            continue;
        }
        let enabled = enabled_map.get(&id).copied().unwrap_or(true);
        if !enabled {
            continue;
        }
        if manifest.get("loadStage").and_then(|v| v.as_str()) == Some("early") {
            early_mods.push(id.clone());
        }
        if manifest.get("paks").and_then(|v| v.as_bool()) != Some(false) {
            desired_paks.extend(collect_mod_paks(&mod_dir, &id));
        }
    }

    let (paks_copied, paks_removed) = match paths.pak_dir() {
        Some(pak_dir) => sync_paks(pak_dir, &desired_paks),
        None => (0, 0),
    };

    EarlyScan {
        early_mods,
        paks_copied,
        paks_removed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_root(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("pndm_early_{tag}_{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn detects_early_mods_and_syncs_cooked_paks() {
        let root = temp_root("sync");
        let project = root.join("PUKEY_GODDESS_SHOT_TRICK");
        let loader_dir = project.join("Binaries/Win64/PandemoniumLoader");
        let paths = LoaderPaths::new(&loader_dir, Some(&project), &root);
        paths.create_dirs().unwrap();

        let early_dir = paths.mods_dir().join("EarlyMod");
        fs::create_dir_all(early_dir.join("paks")).unwrap();
        fs::write(
            early_dir.join("mod.json"),
            r#"{"format":1,"id":"EarlyMod","name":"Early","version":"1.0.0","loadStage":"early"}"#,
        )
        .unwrap();
        fs::write(early_dir.join("paks/TestPak_P.pak"), b"pak").unwrap();
        fs::write(early_dir.join("paks/TestPak_P.ucas"), b"ucas").unwrap();
        fs::write(early_dir.join("paks/TestPak_P.utoc"), b"utoc").unwrap();

        let ready_dir = paths.mods_dir().join("ReadyMod");
        fs::create_dir_all(&ready_dir).unwrap();
        fs::write(
            ready_dir.join("mod.json"),
            r#"{"format":1,"id":"ReadyMod","name":"Ready","version":"1.0.0"}"#,
        )
        .unwrap();

        let res = prepare(&paths);
        assert_eq!(res.early_mods, vec!["EarlyMod".to_string()]);
        assert_eq!(res.paks_copied, 3);
        assert_eq!(res.paks_removed, 0);

        let pak_dir = paths.pak_dir().unwrap();
        assert!(pak_dir.join("PNDM_EarlyMod_TestPak_P.pak").is_file());
        assert!(pak_dir.join("PNDM_EarlyMod_TestPak_P.pak.pndmsig").is_file());

        // Second run is a no-op because signatures match.
        let res2 = prepare(&paths);
        assert_eq!(res2.paks_copied, 0);
        assert_eq!(res2.paks_removed, 0);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn skips_when_no_lua_switch_is_present() {
        let root = temp_root("nolua");
        let project = root.join("PUKEY_GODDESS_SHOT_TRICK");
        let loader_dir = project.join("Binaries/Win64/PandemoniumLoader");
        let paths = LoaderPaths::new(&loader_dir, Some(&project), &root);
        paths.create_dirs().unwrap();
        fs::write(paths.switch("no-lua"), b"").unwrap();

        let early_dir = paths.mods_dir().join("EarlyMod");
        fs::create_dir_all(&early_dir).unwrap();
        fs::write(
            early_dir.join("mod.json"),
            r#"{"format":1,"id":"EarlyMod","name":"Early","version":"1.0.0","loadStage":"early"}"#,
        )
        .unwrap();

        let res = prepare(&paths);
        assert!(res.early_mods.is_empty());
        assert_eq!(res.paks_copied, 0);

        let _ = fs::remove_dir_all(&root);
    }
}
