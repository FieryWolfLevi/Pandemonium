//! Earliest safe worker initialization outside `DllMain`.
//!
//! Runs on the loader worker thread before executable hashing, signature
//! scanning, or `UGameEngine::Tick`: discovers opt-in `loadStage = "early"`
//! mods and mirrors enabled cooked pak triples (`Content/Paks/~mods/`) so UE5
//! can mount them during early engine startup.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use crate::LoaderPaths;

const PAK_PREFIX: &str = "PNDM_";
const LEGACY_PREFIX: &str = "PGST_";
const SIG_EXT: &str = ".pndmsig";
const EXTS: [&str; 3] = ["ucas", "utoc", "pak"];
const HASH_OFFSET: u64 = 1_469_598_103_934_665_603;
const HASH_PRIME: u64 = 1_099_511_628_211;
const READ_CHUNK: usize = 1024 * 1024;

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct EarlyScan {
    pub early_mods: Vec<String>,
    pub paks_copied: usize,
    pub paks_removed: usize,
    pub paks_failed: usize,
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

/// Full-content digest matching `core.paks.signature` in Lua. Every complete
/// 8-byte little-endian word is mixed, then the remaining tail bytes, FNV-style.
struct ContentDigest {
    h: u64,
    size: u64,
    pending: [u8; 8],
    plen: usize,
}

impl ContentDigest {
    fn new() -> Self {
        Self {
            h: HASH_OFFSET,
            size: 0,
            pending: [0u8; 8],
            plen: 0,
        }
    }

    fn feed(&mut self, mut buf: &[u8]) {
        self.size += buf.len() as u64;
        if self.plen > 0 {
            let take = (8 - self.plen).min(buf.len());
            self.pending[self.plen..self.plen + take].copy_from_slice(&buf[..take]);
            self.plen += take;
            buf = &buf[take..];
            if self.plen == 8 {
                let word = u64::from_le_bytes(self.pending);
                self.h = (self.h ^ word).wrapping_mul(HASH_PRIME);
                self.plen = 0;
            }
        }
        while buf.len() >= 8 {
            let mut word = [0u8; 8];
            word.copy_from_slice(&buf[..8]);
            self.h = (self.h ^ u64::from_le_bytes(word)).wrapping_mul(HASH_PRIME);
            buf = &buf[8..];
        }
        if !buf.is_empty() {
            self.pending[..buf.len()].copy_from_slice(buf);
            self.plen = buf.len();
        }
    }

    fn finish(mut self) -> String {
        for &b in &self.pending[..self.plen] {
            self.h = (self.h ^ u64::from(b)).wrapping_mul(HASH_PRIME);
        }
        format!("v2:{}:{:016x}", self.size, self.h)
    }
}

fn pak_digest(path: &Path) -> Option<(u64, String)> {
    let mut file = File::open(path).ok()?;
    let mut digest = ContentDigest::new();
    let mut buf = vec![0u8; READ_CHUNK];
    loop {
        match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => digest.feed(&buf[..n]),
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    let size = digest.size;
    Some((size, digest.finish()))
}

/// Full-content digest (`v2:<size>:<hash>`) shared with `core.paks.signature`.
pub fn pak_signature(path: &Path) -> Option<String> {
    pak_digest(path).map(|(_, sig)| sig)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut tmp = path.as_os_str().to_os_string();
    tmp.push(".tmp");
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    fs::write(&tmp, bytes)?;
    match fs::rename(&tmp, path) {
        Ok(()) => Ok(()),
        Err(err) => {
            let _ = fs::remove_file(&tmp);
            Err(err)
        }
    }
}

fn copy_verified(
    src: &Path,
    dst: &Path,
    expected_size: u64,
    expected_sig: &str,
) -> std::io::Result<bool> {
    let mut input = File::open(src)?;
    let mut output = File::create(dst)?;
    let mut digest = ContentDigest::new();
    let mut buf = vec![0u8; READ_CHUNK];
    loop {
        match input.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                output.write_all(&buf[..n])?;
                digest.feed(&buf[..n]);
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    output.flush()?;
    let size = digest.size;
    let sig = digest.finish();
    Ok(size == expected_size && sig == expected_sig)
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
    sig: Option<String>,
    group: String,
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
            let (size, sig) = match pak_digest(src) {
                Some((size, sig)) => (size, Some(sig)),
                None => (src.metadata().map(|m| m.len()).unwrap_or(0), None),
            };
            out.push(PakEntry {
                dst: format!("{group}.{ext}"),
                src: src.clone(),
                size,
                sig,
                group: group.clone(),
            });
        }
    }
    out
}

fn entry_current(pak_dir: &Path, entry: &PakEntry) -> bool {
    let Some(sig) = entry.sig.as_deref() else {
        return false;
    };
    let dst_path = pak_dir.join(&entry.dst);
    let size_ok = dst_path
        .metadata()
        .is_ok_and(|m| m.is_file() && m.len() == entry.size);
    if !size_ok {
        return false;
    }
    if !fs::read_to_string(pak_dir.join(format!("{}{}", entry.dst, SIG_EXT)))
        .is_ok_and(|stored| stored == sig)
    {
        return false;
    }
    // Verify the staged bytes, not only the destination size and source sidecar:
    // a same-size damaged copy (or an interrupted A->B copy whose source was
    // reverted to A) must be repaired even when the sidecar still matches.
    // An unreadable destination yields None and is never treated as current.
    pak_signature(&dst_path).as_deref() == Some(sig)
}

fn sync_paks(pak_dir: &Path, desired: &[PakEntry]) -> (usize, usize, usize) {
    if fs::create_dir_all(pak_dir).is_err() {
        return (0, 0, 1);
    }
    let mut copied = 0usize;
    let mut removed = 0usize;
    let mut failed = 0usize;
    let mut want_files: BTreeSet<String> = BTreeSet::new();

    for entry in desired {
        want_files.insert(entry.dst.clone());
        want_files.insert(format!("{}{}", entry.dst, SIG_EXT));
    }

    // Remove stale loader-owned files first (old and disabled mods, interrupted copies).
    if let Ok(entries) = fs::read_dir(pak_dir) {
        for entry in entries.flatten() {
            if !entry.file_type().is_ok_and(|t| t.is_file()) {
                continue;
            }
            let Some(name) = entry.file_name().to_str().map(str::to_string) else {
                continue;
            };
            let is_managed = name.starts_with(PAK_PREFIX) || name.starts_with(LEGACY_PREFIX);
            if is_managed && !want_files.contains(&name) && fs::remove_file(entry.path()).is_ok() {
                removed += 1;
            }
        }
    }

    // Stage group by group. Sidecars are written only after every copied member of
    // the group matched its planned full-content digest. Any failure removes the
    // whole group instead of leaving a partial/mixed triple marked current.
    let mut seen_groups: HashSet<&str> = HashSet::new();
    for entry in desired {
        if !seen_groups.insert(entry.group.as_str()) {
            continue;
        }
        let group_entries: Vec<&PakEntry> = desired
            .iter()
            .filter(|candidate| candidate.group == entry.group)
            .collect();
        let needed: Vec<&PakEntry> = group_entries
            .iter()
            .copied()
            .filter(|candidate| !entry_current(pak_dir, candidate))
            .collect();
        if needed.is_empty() {
            continue;
        }
        let mut group_ok = true;
        let mut staged: Vec<&PakEntry> = Vec::new();
        if needed.iter().any(|candidate| candidate.sig.is_none()) {
            group_ok = false;
        }
        if group_ok {
            for candidate in &needed {
                let Some(expected_sig) = candidate.sig.as_deref() else {
                    group_ok = false;
                    break;
                };
                let dst_path = pak_dir.join(&candidate.dst);
                let tmp_path = pak_dir.join(format!("{}.tmp", candidate.dst));
                let _ = fs::remove_file(&tmp_path);
                match copy_verified(&candidate.src, &tmp_path, candidate.size, expected_sig) {
                    Ok(true) => {
                        if fs::rename(&tmp_path, &dst_path).is_ok()
                            && pak_signature(&dst_path).as_deref() == Some(expected_sig)
                        {
                            staged.push(candidate);
                        } else {
                            let _ = fs::remove_file(&tmp_path);
                            group_ok = false;
                            break;
                        }
                    }
                    Ok(false) | Err(_) => {
                        let _ = fs::remove_file(&tmp_path);
                        group_ok = false;
                        break;
                    }
                }
            }
        }
        if group_ok {
            for candidate in &staged {
                let Some(sig) = candidate.sig.as_deref() else {
                    group_ok = false;
                    break;
                };
                let sig_path = pak_dir.join(format!("{}{}", candidate.dst, SIG_EXT));
                if write_atomic(&sig_path, sig.as_bytes()).is_err() {
                    group_ok = false;
                    break;
                }
            }
        }
        if group_ok {
            copied += staged.len();
        } else {
            failed += 1;
            for candidate in &group_entries {
                let _ = fs::remove_file(pak_dir.join(&candidate.dst));
                let _ = fs::remove_file(pak_dir.join(format!("{}{}", candidate.dst, SIG_EXT)));
                let _ = fs::remove_file(pak_dir.join(format!("{}.tmp", candidate.dst)));
                let _ = fs::remove_file(pak_dir.join(format!("{}{}.tmp", candidate.dst, SIG_EXT)));
            }
        }
    }

    (copied, removed, failed)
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

    let (paks_copied, paks_removed, paks_failed) = match paths.pak_dir() {
        Some(pak_dir) => sync_paks(pak_dir, &desired_paks),
        None => (0, 0, 0),
    };

    EarlyScan {
        early_mods,
        paks_copied,
        paks_removed,
        paks_failed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Seek, SeekFrom, Write};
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

    const BIG: usize = 256 * 1024;
    const MID: u64 = 128 * 1024;

    fn setup(tag: &str) -> (PathBuf, LoaderPaths) {
        let root = temp_root(tag);
        let project = root.join("PUKEY_GODDESS_SHOT_TRICK");
        let loader_dir = project.join("Binaries/Win64/PandemoniumLoader");
        let paths = LoaderPaths::new(&loader_dir, Some(&project), &root);
        paths.create_dirs().unwrap();
        (root, paths)
    }

    fn write_mod(paths: &LoaderPaths, id: &str, big: bool) {
        let dir = paths.mods_dir().join(id);
        fs::create_dir_all(dir.join("paks")).unwrap();
        fs::write(
            dir.join("mod.json"),
            format!(r#"{{"format":1,"id":"{id}","name":"{id}","version":"1.0.0"}}"#),
        )
        .unwrap();
        if big {
            for (ext, tag) in [("pak", b'p'), ("utoc", b't'), ("ucas", b'c')] {
                fs::write(dir.join(format!("paks/A.{ext}")), vec![tag; BIG]).unwrap();
            }
        } else {
            for ext in ["pak", "utoc", "ucas"] {
                fs::write(dir.join(format!("paks/S.{ext}")), format!("small-{ext}")).unwrap();
            }
        }
    }

    fn edit_middle(path: &Path, new_byte: u8) {
        let meta = fs::metadata(path).unwrap();
        let modified = meta.modified().unwrap();
        let accessed = meta.accessed().unwrap();
        let len = meta.len();
        let mut file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(path)
            .unwrap();
        file.seek(SeekFrom::Start(MID)).unwrap();
        let mut old = [0u8; 1];
        file.read_exact(&mut old).unwrap();
        assert_ne!(old[0], new_byte);
        file.seek(SeekFrom::Start(MID)).unwrap();
        file.write_all(&[new_byte]).unwrap();
        let times = fs::FileTimes::new()
            .set_accessed(accessed)
            .set_modified(modified);
        file.set_times(times).unwrap();
        drop(file);
        let after = fs::metadata(path).unwrap();
        assert_eq!(after.len(), len);
        assert_eq!(after.modified().unwrap(), modified, "mtime preserved");
    }

    #[test]
    fn signature_is_full_content_digest_and_matches_lua_vectors() {
        let root = temp_root("vectors");
        let cases: [(&str, Vec<u8>, &str); 7] = [
            ("empty", b"".to_vec(), "v2:0:14650fb0739d0383"),
            ("hello", b"hello".to_vec(), "v2:5:005a0d15131ec7a1"),
            ("eight", b"abcdefgh".to_vec(), "v2:8:b67bb717c5405306"),
            ("nine", b"abcdefghi".to_vec(), "v2:9:548b8c642c4dc59d"),
            ("c63", vec![b'A'; 63], "v2:63:09757c91f1983b21"),
            ("c64", vec![b'A'; 64], "v2:64:d340842094f4dceb"),
            ("c65", vec![b'A'; 65], "v2:65:eb7d2d5d1c12f4de"),
        ];
        for (name, data, expected) in cases {
            let path = root.join(name);
            fs::write(&path, data).unwrap();
            assert_eq!(pak_signature(&path).as_deref(), Some(expected), "{name}");
        }
        let path = root.join("big");
        fs::write(&path, vec![b'A'; BIG]).unwrap();
        assert_eq!(
            pak_signature(&path).as_deref(),
            Some("v2:262144:038e7872a3958383")
        );
        assert_eq!(
            pak_signature(&path),
            pak_signature(&path),
            "repeated calls are stable"
        );
        edit_middle(&path, b'B');
        assert_eq!(
            pak_signature(&path).as_deref(),
            Some("v2:262144:88bb84b51e2f8380")
        );
        assert!(pak_signature(&root.join("missing")).is_none());
        assert!(pak_signature(&root).is_none(), "directory read failure");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn sync_detects_middle_edit_in_each_triple_member_and_preserves_others() {
        for member in ["pak", "utoc", "ucas"] {
            let (root, paths) = setup(&format!("mid_{member}"));
            write_mod(&paths, "M", true);
            write_mod(&paths, "Other", false);
            let pak_dir = paths.pak_dir().unwrap();
            fs::create_dir_all(pak_dir).unwrap();
            fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();

            let res = prepare(&paths);
            assert_eq!(res.paks_copied, 6, "{member} first sync");
            assert_eq!(res.paks_removed, 0);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap()
                );
            }

            // Unchanged second run: no copies, destination untouched, sidecars match.
            let dst = pak_dir.join("PNDM_M_A_P.pak");
            let dst_mtime = fs::metadata(&dst).unwrap().modified().unwrap();
            let res2 = prepare(&paths);
            assert_eq!(res2.paks_copied, 0, "{member} unchanged skip");
            assert_eq!(res2.paks_removed, 0);
            assert_eq!(fs::metadata(&dst).unwrap().modified().unwrap(), dst_mtime);

            let src = paths.mods_dir().join(format!("M/paks/A.{member}"));
            let before_sig = pak_signature(&src);
            edit_middle(&src, b'Z');
            let after_sig = pak_signature(&src);
            assert_ne!(before_sig, after_sig, "{member} signature changes");

            let res3 = prepare(&paths);
            assert_eq!(res3.paks_copied, 1, "{member} middle edit recopied");
            assert_eq!(res3.paks_removed, 0);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                    "{member} destination bytes"
                );
                assert_eq!(
                    fs::read_to_string(
                        pak_dir.join(format!("PNDM_M_A_P.{ext}.pndmsig"))
                    )
                    .unwrap(),
                    pak_signature(&paths.mods_dir().join(format!("M/paks/A.{ext}")))
                        .unwrap()
                );
            }
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_Other_S_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("Other/paks/S.{ext}"))).unwrap(),
                    "unrelated mod preserved"
                );
            }
            assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");

            let res4 = prepare(&paths);
            assert_eq!(res4.paks_copied, 0, "{member} third unchanged launch");
            assert_eq!(res4.paks_removed, 0);
            let _ = fs::remove_dir_all(&root);
        }
    }

    #[test]
    fn missing_and_legacy_sidecars_are_recopied_never_current() {
        let (root, paths) = setup("legacy");
        write_mod(&paths, "M", true);
        let pak_dir = paths.pak_dir().unwrap();
        let src = paths.mods_dir().join("M/paks/A.pak");
        let dst = pak_dir.join("PNDM_M_A_P.pak");
        let sig_path = pak_dir.join("PNDM_M_A_P.pak.pndmsig");

        assert_eq!(prepare(&paths).paks_copied, 3);
        fs::remove_file(&sig_path).unwrap();
        let res = prepare(&paths);
        assert_eq!(res.paks_copied, 1, "missing sidecar recopied");
        assert_eq!(
            fs::read_to_string(&sig_path).unwrap(),
            pak_signature(&src).unwrap()
        );

        // Empty and old sampled sidecars are not current.
        fs::write(&sig_path, "").unwrap();
        assert_eq!(prepare(&paths).paks_copied, 1, "empty sidecar");
        let data = fs::read(&src).unwrap();
        let mut h: u64 = 1_469_598_103_934_665_603;
        let mut feed = |buf: &[u8]| {
            for &b in buf {
                h = (h ^ u64::from(b)).wrapping_mul(1_099_511_628_211);
            }
        };
        feed(&data[..64 * 1024]);
        feed(&data[data.len() - 64 * 1024..]);
        fs::write(&sig_path, format!("{}:{h:016x}", data.len())).unwrap();
        let res = prepare(&paths);
        assert_eq!(res.paks_copied, 1, "legacy sampled sidecar recopied");
        assert_eq!(
            fs::read_to_string(&sig_path).unwrap(),
            pak_signature(&src).unwrap()
        );
        assert_eq!(prepare(&paths).paks_copied, 0);
        assert_eq!(fs::read(&dst).unwrap(), data);
        let _ = fs::remove_dir_all(&root);
    }

    fn entry(dst: &str, src: PathBuf, size: u64, sig: Option<String>) -> PakEntry {
        PakEntry {
            dst: dst.to_string(),
            src,
            size,
            sig,
            group: dst
                .rsplit_once('.')
                .map_or(dst, |(base, _)| base)
                .to_string(),
        }
    }

    #[test]
    fn failures_never_mark_current_and_clean_the_group() {
        let (root, paths) = setup("failures");
        let pak_dir = paths.pak_dir().unwrap();
        fs::create_dir_all(pak_dir).unwrap();
        let src_dir = root.join("sources");
        fs::create_dir_all(&src_dir).unwrap();
        for (ext, tag) in [("pak", b'p'), ("utoc", b't'), ("ucas", b'c')] {
            fs::write(src_dir.join(format!("A.{ext}")), vec![tag; BIG]).unwrap();
        }
        for (ext, tag) in [("pak", b'q'), ("utoc", b'u'), ("ucas", b'v')] {
            fs::write(src_dir.join(format!("B.{ext}")), vec![tag; BIG]).unwrap();
        }
        let group_dsts = ["PNDM_G_P.pak", "PNDM_G_P.utoc", "PNDM_G_P.ucas"];
        let other_dsts = ["PNDM_O_P.pak", "PNDM_O_P.utoc", "PNDM_O_P.ucas"];
        let make_desired = || -> Vec<PakEntry> {
            let mut out: Vec<PakEntry> = ["pak", "utoc", "ucas"]
                .into_iter()
                .zip(group_dsts)
                .map(|(ext, dst)| {
                    let src = src_dir.join(format!("A.{ext}"));
                    entry(dst, src.clone(), BIG as u64, pak_signature(&src))
                })
                .collect();
            out.extend(["pak", "utoc", "ucas"].into_iter().zip(other_dsts).map(
                |(ext, dst)| {
                    let src = src_dir.join(format!("B.{ext}"));
                    entry(dst, src.clone(), BIG as u64, pak_signature(&src))
                },
            ));
            out
        };
        fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();
        let assert_other = |pak_dir: &Path| {
            for dst in other_dsts {
                assert_eq!(
                    fs::read(pak_dir.join(dst)).unwrap(),
                    fs::read(src_dir.join(format!("B.{}", dst.rsplit_once('.').unwrap().1)))
                        .unwrap(),
                    "unrelated mod preserved"
                );
                assert!(pak_dir.join(format!("{dst}.pndmsig")).is_file());
            }
            assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        };
        // Keep an old current triple first (plus an unrelated staged mod).
        let old = make_desired();
        assert_eq!(sync_paks(pak_dir, &old), (6, 0, 0));
        assert!(pak_dir.join("PNDM_G_P.pak.pndmsig").is_file());
        assert_other(pak_dir);
        let assert_clean = |pak_dir: &Path| {
            for dst in group_dsts {
                assert!(!pak_dir.join(dst).exists(), "{dst} removed");
                assert!(
                    !pak_dir.join(format!("{dst}.pndmsig")).is_file(),
                    "{} sidecar is not a current file",
                    dst
                );
            }
        };
        // A member without a readable signature is never copied or current.
        edit_middle(&src_dir.join("A.pak"), b'Z');
        let mut bad = make_desired();
        bad[1].sig = None;
        assert_eq!(sync_paks(pak_dir, &bad), (0, 0, 1));
        assert_clean(pak_dir);
        assert_other(pak_dir);

        // Copy failure (source vanished after planning) never reports copied or current.
        assert_eq!(sync_paks(pak_dir, &make_desired()), (3, 0, 0));
        edit_middle(&src_dir.join("A.pak"), b'Y');
        let planned = make_desired();
        fs::remove_file(src_dir.join("A.pak")).unwrap();
        assert_eq!(sync_paks(pak_dir, &planned), (0, 0, 1));
        assert_clean(pak_dir);
        assert_other(pak_dir);

        // Restore and stage again, then block the sidecar path and .old with non-empty dirs.
        fs::write(src_dir.join("A.pak"), vec![b'p'; BIG]).unwrap();
        assert_eq!(sync_paks(pak_dir, &make_desired()), (3, 0, 0));
        let blocked = "PNDM_G_P.pak.pndmsig";
        fs::remove_file(pak_dir.join(blocked)).unwrap();
        fs::create_dir_all(pak_dir.join(blocked).join("block")).unwrap();
        fs::create_dir_all(pak_dir.join(format!("{blocked}.old")).join("block")).unwrap();
        edit_middle(&src_dir.join("A.pak"), b'X');
        let planned = make_desired();
        assert_eq!(sync_paks(pak_dir, &planned), (0, 0, 1));
        assert_clean(pak_dir);
        assert_other(pak_dir);
        let _ = fs::remove_dir_all(pak_dir.join(blocked));
        let _ = fs::remove_dir_all(pak_dir.join(format!("{blocked}.old")));

        // Interrupted copy leftovers and a truncated destination are cleaned and recopied.
        fs::write(src_dir.join("A.pak"), vec![b'p'; BIG]).unwrap();
        assert_eq!(sync_paks(pak_dir, &make_desired()), (3, 0, 0));
        fs::write(pak_dir.join("PNDM_G_P.pak.tmp"), b"partial").unwrap();
        fs::write(pak_dir.join("PNDM_G_P.pak.pndmsig.tmp"), b"partial").unwrap();
        fs::write(pak_dir.join("PNDM_G_P.pak.old"), b"old").unwrap();
        fs::write(pak_dir.join("PNDM_G_P.pak"), vec![b'p'; 100]).unwrap();
        edit_middle(&src_dir.join("A.pak"), b'Q');
        let (copied, _, failed) = sync_paks(pak_dir, &make_desired());
        assert_eq!((copied, failed), (1, 0));
        assert!(!pak_dir.join("PNDM_G_P.pak.tmp").exists());
        assert!(!pak_dir.join("PNDM_G_P.pak.pndmsig.tmp").exists());
        assert!(!pak_dir.join("PNDM_G_P.pak.old").exists());
        assert_eq!(
            fs::read(pak_dir.join("PNDM_G_P.pak")).unwrap(),
            fs::read(src_dir.join("A.pak")).unwrap()
        );
        assert_eq!(sync_paks(pak_dir, &make_desired()), (0, 0, 0));
        assert_other(pak_dir);

        // Disabling removes ours and legacy files/sidecars but preserves unrelated files.
        fs::write(pak_dir.join("PNDM_Gone_P.pak"), b"stale").unwrap();
        fs::write(pak_dir.join("PNDM_Gone_P.pak.pndmsig"), b"stale").unwrap();
        fs::write(pak_dir.join("PGST_Old_P.pak"), b"legacy").unwrap();
        let (copied, removed, failed) = sync_paks(pak_dir, &[]);
        assert_eq!(copied, 0);
        assert_eq!(failed, 0);
        assert_eq!(removed, 15);
        assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        assert!(!pak_dir.join("PNDM_Gone_P.pak").exists());
        assert!(!pak_dir.join("PNDM_Gone_P.pak.pndmsig").exists());
        assert!(!pak_dir.join("PGST_Old_P.pak").exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn same_size_destination_corruption_with_intact_sidecar_is_repaired() {
        for member in ["pak", "utoc", "ucas"] {
            let (root, paths) = setup(&format!("dstcorrupt_{member}"));
            write_mod(&paths, "M", true);
            write_mod(&paths, "Other", false);
            let pak_dir = paths.pak_dir().unwrap();
            fs::create_dir_all(pak_dir).unwrap();
            fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();
            let first = prepare(&paths);
            assert_eq!(first.paks_copied, 6);
            assert_eq!(first.paks_failed, 0);
            let dst = pak_dir.join(format!("PNDM_M_A_P.{member}"));
            edit_middle(&dst, b'X');
            let src = paths.mods_dir().join(format!("M/paks/A.{member}"));
            let sig_path = pak_dir.join(format!("PNDM_M_A_P.{member}.pndmsig"));
            let stored = fs::read_to_string(&sig_path).unwrap();
            assert_eq!(stored, pak_signature(&src).unwrap());
            assert_eq!(fs::metadata(&dst).unwrap().len(), BIG as u64);
            assert!(
                !entry_current(
                    pak_dir,
                    &entry(
                        &format!("PNDM_M_A_P.{member}"),
                        src.clone(),
                        BIG as u64,
                        Some(stored.clone()),
                    ),
                ),
                "{member}: damaged copy with intact sidecar is not current"
            );
            let repaired = prepare(&paths);
            assert_eq!(repaired.paks_copied, 1, "{member} repaired");
            assert_eq!(repaired.paks_failed, 0);
            assert_eq!(repaired.paks_removed, 0);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                    "{member}: {ext} bytes"
                );
                let source = paths.mods_dir().join(format!("M/paks/A.{ext}"));
                assert_eq!(
                    fs::read_to_string(pak_dir.join(format!("PNDM_M_A_P.{ext}.pndmsig")))
                        .unwrap(),
                    pak_signature(&source).unwrap()
                );
            }
            assert_eq!(fs::read_to_string(&sig_path).unwrap(), stored);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_Other_S_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("Other/paks/S.{ext}"))).unwrap(),
                    "unrelated mod preserved"
                );
            }
            assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
            assert_eq!(prepare(&paths).paks_copied, 0);
            let _ = fs::remove_dir_all(&root);
        }
    }

    #[test]
    fn same_size_corruption_of_all_three_members_is_repaired() {
        let (root, paths) = setup("dstcorrupt_all");
        write_mod(&paths, "M", true);
        write_mod(&paths, "Other", false);
        let pak_dir = paths.pak_dir().unwrap();
        fs::create_dir_all(pak_dir).unwrap();
        fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();
        assert_eq!(prepare(&paths).paks_copied, 6);
        for ext in ["pak", "utoc", "ucas"] {
            edit_middle(&pak_dir.join(format!("PNDM_M_A_P.{ext}")), b'X');
        }
        let res = prepare(&paths);
        assert_eq!(res.paks_copied, 3, "all three members repaired");
        assert_eq!(res.paks_failed, 0);
        assert_eq!(res.paks_removed, 0);
        for ext in ["pak", "utoc", "ucas"] {
            assert_eq!(
                fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                "{ext} bytes repaired"
            );
            let source = paths.mods_dir().join(format!("M/paks/A.{ext}"));
            assert_eq!(
                fs::read_to_string(pak_dir.join(format!("PNDM_M_A_P.{ext}.pndmsig"))).unwrap(),
                pak_signature(&source).unwrap()
            );
            assert_eq!(
                fs::read(pak_dir.join(format!("PNDM_Other_S_P.{ext}"))).unwrap(),
                fs::read(paths.mods_dir().join(format!("Other/paks/S.{ext}"))).unwrap(),
                "unrelated mod preserved"
            );
        }
        assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        assert_eq!(prepare(&paths).paks_copied, 0);
        // Two damaged members are both repaired while the intact third is untouched.
        for ext in ["pak", "utoc"] {
            edit_middle(&pak_dir.join(format!("PNDM_M_A_P.{ext}")), b'X');
        }
        let intact = pak_dir.join("PNDM_M_A_P.ucas");
        let intact_mtime = fs::metadata(&intact).unwrap().modified().unwrap();
        let res2 = prepare(&paths);
        assert_eq!(res2.paks_copied, 2, "two damaged members repaired");
        assert_eq!(res2.paks_failed, 0);
        assert_eq!(fs::metadata(&intact).unwrap().modified().unwrap(), intact_mtime);
        for ext in ["pak", "utoc", "ucas"] {
            assert_eq!(
                fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                "{ext} bytes repaired after two-member damage"
            );
        }
        assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        assert_eq!(prepare(&paths).paks_copied, 0);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn interrupted_a_to_b_copy_with_source_reverted_to_a_is_repaired() {
        for member in ["pak", "utoc", "ucas"] {
            let (root, paths) = setup(&format!("ab_{member}"));
            write_mod(&paths, "M", true);
            write_mod(&paths, "Other", false);
            let pak_dir = paths.pak_dir().unwrap();
            fs::create_dir_all(pak_dir).unwrap();
            fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();
            assert_eq!(prepare(&paths).paks_copied, 6);
            let src = paths.mods_dir().join(format!("M/paks/A.{member}"));
            let dst = pak_dir.join(format!("PNDM_M_A_P.{member}"));
            let sig_path = pak_dir.join(format!("PNDM_M_A_P.{member}.pndmsig"));
            let saved_sig = fs::read_to_string(&sig_path).unwrap();
            let original = fs::read(&src).unwrap();
            // Source changes to B; a copy starts and writes B bytes into the
            // destination, then is interrupted before updating the sidecar.
            fs::write(&src, vec![b'B'; BIG]).unwrap();
            fs::write(&dst, vec![b'B'; BIG]).unwrap();
            // The source is reverted to A. Only size and the old sidecar match.
            fs::write(&src, &original).unwrap();
            assert_eq!(fs::read_to_string(&sig_path).unwrap(), saved_sig);
            assert_eq!(pak_signature(&src).as_deref(), Some(saved_sig.as_str()));
            assert_eq!(fs::metadata(&dst).unwrap().len(), BIG as u64);
            let res = prepare(&paths);
            assert_eq!(
                res.paks_copied, 1,
                "{member}: reverted interrupted copy repaired"
            );
            assert_eq!(res.paks_failed, 0);
            assert_eq!(res.paks_removed, 0);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                    "{member}: {ext} bytes after repair"
                );
            }
            assert_eq!(fs::read_to_string(&sig_path).unwrap(), saved_sig);
            for ext in ["pak", "utoc", "ucas"] {
                assert_eq!(
                    fs::read(pak_dir.join(format!("PNDM_Other_S_P.{ext}"))).unwrap(),
                    fs::read(paths.mods_dir().join(format!("Other/paks/S.{ext}"))).unwrap(),
                    "unrelated mod preserved"
                );
            }
            assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
            assert_eq!(prepare(&paths).paks_copied, 0);
            // Half-written interrupted copy (first half B, second half A) is also detected.
            let mut half = original.clone();
            half[..BIG / 2].fill(b'B');
            fs::write(&dst, &half).unwrap();
            let res2 = prepare(&paths);
            assert_eq!(
                res2.paks_copied, 1,
                "{member}: partial interrupted copy repaired"
            );
            assert_eq!(res2.paks_failed, 0);
            assert_eq!(fs::read(&dst).unwrap(), original);
            assert_eq!(prepare(&paths).paks_copied, 0);
            let _ = fs::remove_dir_all(&root);
        }
    }

    #[test]
    fn unreadable_destination_fails_closed_and_is_repaired() {
        let (root, paths) = setup("unreadable");
        write_mod(&paths, "M", true);
        write_mod(&paths, "Other", false);
        let pak_dir = paths.pak_dir().unwrap();
        fs::create_dir_all(pak_dir).unwrap();
        fs::write(pak_dir.join("keep_me_P.pak"), b"foreign").unwrap();
        assert_eq!(prepare(&paths).paks_copied, 6);
        let dst = pak_dir.join("PNDM_M_A_P.pak");
        let tmp = pak_dir.join("PNDM_M_A_P.pak.tmp");
        // Block both the destination and temp path so repair cannot succeed.
        fs::remove_file(&dst).unwrap();
        fs::create_dir_all(dst.join("block")).unwrap();
        fs::create_dir_all(tmp.join("block")).unwrap();
        let res = prepare(&paths);
        assert_eq!(res.paks_copied, 0, "blocked copy is not reported copied");
        assert!(res.paks_failed >= 1, "blocked copy is reported failed");
        for ext in ["pak", "utoc", "ucas"] {
            assert!(
                !pak_dir.join(format!("PNDM_M_A_P.{ext}")).is_file(),
                "{ext} group not current"
            );
            assert!(
                !pak_dir.join(format!("PNDM_M_A_P.{ext}.pndmsig")).is_file(),
                "{ext} sidecar removed"
            );
            assert_eq!(
                fs::read(pak_dir.join(format!("PNDM_Other_S_P.{ext}"))).unwrap(),
                fs::read(paths.mods_dir().join(format!("Other/paks/S.{ext}"))).unwrap(),
                "unrelated mod preserved"
            );
        }
        assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        fs::remove_dir_all(&dst).unwrap();
        fs::remove_dir_all(&tmp).unwrap();
        let restored = prepare(&paths);
        assert_eq!(restored.paks_copied, 3, "blocked group staged after unblocking");
        assert_eq!(restored.paks_failed, 0);
        for ext in ["pak", "utoc", "ucas"] {
            assert_eq!(
                fs::read(pak_dir.join(format!("PNDM_M_A_P.{ext}"))).unwrap(),
                fs::read(paths.mods_dir().join(format!("M/paks/A.{ext}"))).unwrap(),
                "{ext} bytes restored"
            );
        }

        // An unreadable same-size destination file must not be current and is repaired.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dst = pak_dir.join("PNDM_M_A_P.pak");
            let src = paths.mods_dir().join("M/paks/A.pak");
            fs::set_permissions(&dst, fs::Permissions::from_mode(0o000)).unwrap();
            if pak_signature(&dst).is_none() {
                let current = entry_current(
                    pak_dir,
                    &entry(
                        "PNDM_M_A_P.pak",
                        src.clone(),
                        BIG as u64,
                        pak_signature(&src),
                    ),
                );
                assert!(!current, "unreadable destination is not current");
                let repaired = prepare(&paths);
                assert_eq!(repaired.paks_copied, 1, "unreadable destination repaired");
                assert_eq!(repaired.paks_failed, 0);
                assert_eq!(fs::read(&dst).unwrap(), fs::read(&src).unwrap());
            } else {
                fs::set_permissions(&dst, fs::Permissions::from_mode(0o644)).unwrap();
            }
        }
        assert_eq!(fs::read(pak_dir.join("keep_me_P.pak")).unwrap(), b"foreign");
        let _ = fs::remove_dir_all(&root);
    }
}
