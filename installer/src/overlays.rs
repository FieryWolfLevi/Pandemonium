//! Pre-load video overlay compositor (`pndm overlays build` / `status`).
//!
//! Reads only the needed uncompressed `.mp4` base clips directly from the
//! game's UE5 `.pak` (never modifying or unpacking the archive) and composites
//! enabled mods' `#00FF00` overlay `.mp4` files on top via host `ffmpeg`.
//! Outputs are stored in a content-addressed local cache at
//! `<loader_dir>/cache/overlays/` alongside `index.json` so the Lua loader can
//! redirect `FileMediaSource` directly to native single-plane playback.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::discovery;
use crate::error::{Context, Error, Result};
use crate::pak::{PakEntry, PakFile};

const GAME_PAK_REL: &str = "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/PUKEY_GODDESS_SHOT_TRICK-Windows.pak";
const CACHE_SUBDIR: &str = "cache/overlays";
const MANIFEST_NAME: &str = "index.json";
const MAX_PARALLEL_JOBS: usize = 4;
const MANIFEST_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OverlayLayer {
    pub mod_id: String,
    pub rel_path: String,
    pub abs_path: PathBuf,
    pub z_order: i32,
    pub load_order_idx: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ManifestSource {
    #[serde(rename = "mod")]
    pub mod_id: String,
    pub rel: String,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ManifestVideo {
    pub file: String,
    pub sha256: String,
    pub sources: Vec<ManifestSource>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OverlayManifest {
    pub version: u32,
    pub videos: BTreeMap<String, ManifestVideo>,
}

#[derive(Debug, Default)]
pub struct BuildSummary {
    pub matched: usize,
    pub built: usize,
    pub cached: usize,
    pub pruned: usize,
    pub warnings: Vec<String>,
    pub cache_dir: PathBuf,
}

#[derive(Debug, Default)]
pub struct StatusSummary {
    pub matched: usize,
    pub cached: usize,
    pub pending: usize,
    pub warnings: Vec<String>,
    pub cache_dir: PathBuf,
}

#[derive(Debug, Default)]
struct ModState {
    enabled: HashMap<String, bool>,
    order: HashMap<String, usize>,
}

fn load_mod_state(state_path: &Path) -> ModState {
    let mut out = ModState::default();
    let Ok(text) = fs::read_to_string(state_path) else {
        return out;
    };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) else {
        return out;
    };
    if let Some(enabled_obj) = val.get("enabled").and_then(|v| v.as_object()) {
        for (id, flag) in enabled_obj {
            if let Some(b) = flag.as_bool() {
                out.enabled.insert(id.clone(), b);
            }
        }
    }
    if let Some(mods_obj) = val.get("mods").and_then(|v| v.as_object()) {
        for (id, entry) in mods_obj {
            if let Some(b) = entry.get("enabled").and_then(|v| v.as_bool()) {
                out.enabled.insert(id.clone(), b);
            }
        }
    }
    if let Some(order_arr) = val.get("order").and_then(|v| v.as_array()) {
        for (idx, item) in order_arr.iter().enumerate() {
            if let Some(id) = item.as_str() {
                out.order.entry(id.to_owned()).or_insert(idx);
            }
        }
    }
    out
}

fn is_mod_enabled(state: &ModState, mod_id: &str) -> bool {
    // Mirrors core/state.lua: new mods default to enabled unless explicitly false.
    state.enabled.get(mod_id).copied().unwrap_or(true)
}

fn read_mod_id(mod_dir: &Path) -> String {
    let manifest_path = mod_dir.join("mod.json");
    if let Ok(text) = fs::read_to_string(&manifest_path)
        && let Ok(val) = serde_json::from_str::<serde_json::Value>(&text)
        && let Some(id) = val.get("id").and_then(|v| v.as_str())
        && !id.is_empty()
    {
        return id.to_owned();
    }
    mod_dir
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn collect_mp4s_recursive(root: &Path, current: &Path, out: &mut Vec<(String, PathBuf)>) {
    let Ok(entries) = fs::read_dir(current) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|x| x.path())).collect();
    paths.sort();
    for path in paths {
        if path.is_dir() {
            collect_mp4s_recursive(root, &path, out);
        } else if path.is_file()
            && path
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("mp4"))
        {
            let rel = path
                .strip_prefix(root)
                .unwrap_or(&path)
                .to_string_lossy()
                .replace('\\', "/");
            out.push((rel, path));
        }
    }
}

/// Scans `<game_dir>/Mods/` for enabled mods' `overlays/**/*.mp4` files,
/// grouped by uppercase filename stem and sorted in deterministic draw order.
pub fn scan_enabled_overlay_videos(game_dir: &Path) -> BTreeMap<String, Vec<OverlayLayer>> {
    let loader_dir = discovery::loader_dir(game_dir);
    let state_path = loader_dir.join("config/state.json");
    let state = load_mod_state(&state_path);
    let mods_dir = game_dir.join("Mods");
    let mut grouped: BTreeMap<String, Vec<OverlayLayer>> = BTreeMap::new();

    let Ok(entries) = fs::read_dir(&mods_dir) else {
        return grouped;
    };
    let mut mod_dirs: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|x| x.path()))
        .filter(|p| p.is_dir())
        .collect();
    mod_dirs.sort();

    for mod_dir in mod_dirs {
        let mod_id = read_mod_id(&mod_dir);
        if mod_id.is_empty() || !is_mod_enabled(&state, &mod_id) {
            continue;
        }
        let overlays_dir = mod_dir.join("overlays");
        if !overlays_dir.is_dir() {
            continue;
        }
        let load_order_idx = state.order.get(&mod_id).copied().unwrap_or(usize::MAX);
        let mut found = Vec::new();
        collect_mp4s_recursive(&mod_dir, &overlays_dir, &mut found);
        for (rel_path, abs_path) in found {
            let Some(stem) = abs_path
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let key = stem.to_ascii_uppercase();
            grouped.entry(key).or_default().push(OverlayLayer {
                mod_id: mod_id.clone(),
                rel_path,
                abs_path,
                z_order: 0,
                load_order_idx,
            });
        }
    }

    for layers in grouped.values_mut() {
        layers.sort_by(|a, b| {
            (a.z_order, a.load_order_idx, a.mod_id.as_str(), a.rel_path.as_str()).cmp(&(
                b.z_order,
                b.load_order_idx,
                b.mod_id.as_str(),
                b.rel_path.as_str(),
            ))
        });
    }

    grouped
}

fn sha256_file(path: &Path) -> Result<String> {
    let mut file = File::open(path).context(|| format!("hash file {}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .context(|| format!("read file for hash {}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_lower(&hasher.finalize()))
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(out, "{b:02x}");
    }
    out
}

pub fn compute_cache_key(pak_entry: &PakEntry, sources: &[ManifestSource]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"v1\0");
    hasher.update(pak_entry.offset.to_string().as_bytes());
    hasher.update(b"\0");
    hasher.update(pak_entry.size.to_string().as_bytes());
    hasher.update(b"\0");
    for src in sources {
        hasher.update(src.mod_id.as_bytes());
        hasher.update(b"\0");
        hasher.update(src.rel.as_bytes());
        hasher.update(b"\0");
        hasher.update(src.sha256.as_bytes());
        hasher.update(b"\0");
    }
    hex_lower(&hasher.finalize())
}

fn find_ffmpeg(loader_dir: &Path) -> Result<PathBuf> {
    let exe_name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
    let bundled = loader_dir.join("tools").join(exe_name);
    if bundled.is_file() && check_ffmpeg(&bundled) {
        return Ok(bundled);
    }
    let path_bin = PathBuf::from("ffmpeg");
    if check_ffmpeg(&path_bin) {
        return Ok(path_bin);
    }
    Err(Error::new(format!(
        "ffmpeg not found. Install ffmpeg on PATH or place {exe_name} at {}",
        bundled.display()
    )))
}

fn check_ffmpeg(bin: &Path) -> bool {
    Command::new(bin)
        .arg("-version")
        .output()
        .is_ok_and(|out| out.status.success())
}

fn build_filter_complex(layer_count: usize) -> String {
    let mut parts = Vec::with_capacity(layer_count * 2);
    for idx in 1..=layer_count {
        parts.push(format!("[{idx}:v]chromakey=0x00FF00:0.16:0.08[k{idx}]"));
        let base = if idx == 1 {
            "0:v".to_owned()
        } else {
            format!("v{}", idx - 1)
        };
        parts.push(format!("[{base}][k{idx}]overlay=0:0:shortest=1[v{idx}]"));
    }
    parts.join(";")
}

fn run_ffmpeg_composite(
    ffmpeg: &Path,
    base_mp4: &Path,
    layers: &[OverlayLayer],
    out_mp4: &Path,
) -> Result<()> {
    let mut cmd = Command::new(ffmpeg);
    cmd.args(["-y", "-hide_banner", "-loglevel", "error", "-i"])
        .arg(base_mp4);
    for layer in layers {
        cmd.arg("-i").arg(&layer.abs_path);
    }
    let filter = build_filter_complex(layers.len());
    let final_label = format!("[v{}]", layers.len());
    cmd.args(["-filter_complex", &filter, "-map", &final_label, "-map", "0:a?"])
        .args([
            "-c:v",
            "libx264",
            "-profile:v",
            "main",
            "-preset",
            "fast",
            "-g",
            "12",
            "-keyint_min",
            "12",
            "-bf",
            "0",
            "-pix_fmt",
            "yuv420p",
            "-crf",
            "18",
            "-c:a",
            "copy",
            "-movflags",
            "+faststart",
        ])
        .arg(out_mp4);

    let output = cmd
        .output()
        .context(|| format!("run ffmpeg {}", ffmpeg.display()))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(Error::new(format!(
            "ffmpeg failed ({}) for {}: {}",
            output.status,
            out_mp4.display(),
            stderr.trim()
        )));
    }
    Ok(())
}

fn prune_stale_cache_files(cache_dir: &Path, keep_files: &BTreeSet<String>) -> usize {
    let Ok(entries) = fs::read_dir(cache_dir) else {
        return 0;
    };
    let mut pruned = 0;
    for entry in entries.filter_map(|e| e.ok()) {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.to_ascii_lowercase().ends_with(".mp4") {
            continue;
        }
        if !keep_files.contains(name) && fs::remove_file(&path).is_ok() {
            pruned += 1;
        }
    }
    pruned
}

struct PlannedClip {
    stem: String,
    pak_entry: PakEntry,
    layers: Vec<OverlayLayer>,
    sources: Vec<ManifestSource>,
    composite_key: String,
    out_file_name: String,
    out_path: PathBuf,
    needs_build: bool,
}

fn plan_overlays(
    game_dir: &Path,
    force: bool,
) -> Result<(PathBuf, PakFile, Vec<PlannedClip>, Vec<String>)> {
    let pak_path = game_dir.join(GAME_PAK_REL);
    let pak = PakFile::open(&pak_path)?;
    let loader_dir = discovery::loader_dir(game_dir);
    let cache_dir = loader_dir.join(CACHE_SUBDIR);
    let grouped = scan_enabled_overlay_videos(game_dir);

    let mut planned = Vec::new();
    let mut warnings = Vec::new();

    for (stem, layers) in grouped {
        let Some(entry) = pak.find_by_stem_ci("mp4", &stem).cloned() else {
            warnings.push(format!("no matching .mp4 in game pak for overlay stem {stem}"));
            continue;
        };
        if entry.compression_method != 0 || entry.encrypted {
            warnings.push(format!(
                "skipping {stem}: pak entry {} is compressed or encrypted",
                entry.path
            ));
            continue;
        }
        let mut sources = Vec::with_capacity(layers.len());
        for layer in &layers {
            let hash = sha256_file(&layer.abs_path)?;
            sources.push(ManifestSource {
                mod_id: layer.mod_id.clone(),
                rel: layer.rel_path.clone(),
                sha256: hash,
            });
        }
        let composite_key = compute_cache_key(&entry, &sources);
        let key12 = &composite_key[..12];
        let out_file_name = format!("{stem}_{key12}.mp4");
        let out_path = cache_dir.join(&out_file_name);
        let needs_build = force || !out_path.is_file();

        planned.push(PlannedClip {
            stem,
            pak_entry: entry,
            layers,
            sources,
            composite_key,
            out_file_name,
            out_path,
            needs_build,
        });
    }

    Ok((cache_dir, pak, planned, warnings))
}

pub fn status_overlays(game_dir: &Path) -> Result<StatusSummary> {
    let (cache_dir, _pak, planned, warnings) = plan_overlays(game_dir, false)?;
    let cached = planned.iter().filter(|p| !p.needs_build).count();
    let pending = planned.len() - cached;
    Ok(StatusSummary {
        matched: planned.len(),
        cached,
        pending,
        warnings,
        cache_dir,
    })
}

pub fn build_overlays(game_dir: &Path, force: bool) -> Result<BuildSummary> {
    let loader_dir = discovery::loader_dir(game_dir);
    let (cache_dir, mut pak, planned, warnings) = plan_overlays(game_dir, force)?;
    fs::create_dir_all(&cache_dir)
        .context(|| format!("create overlay cache dir {}", cache_dir.display()))?;

    let to_build: Vec<&PlannedClip> = planned.iter().filter(|p| p.needs_build).collect();
    let cached = planned.len() - to_build.len();

    let mut built = 0usize;
    if !to_build.is_empty() {
        let ffmpeg = find_ffmpeg(&loader_dir)?;
        let tmp_dir = cache_dir.join(".tmp");
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir)
            .context(|| format!("create temp overlay dir {}", tmp_dir.display()))?;

        // Extract required base clips sequentially from the single open pak handle.
        let mut jobs: Vec<(&PlannedClip, PathBuf, PathBuf)> = Vec::with_capacity(to_build.len());
        for clip in &to_build {
            let base_tmp = tmp_dir.join(format!("{}_base.mp4", clip.stem));
            let out_tmp = tmp_dir.join(format!("{}_out.mp4", clip.stem));
            pak.extract_uncompressed(&clip.pak_entry, &base_tmp)?;
            jobs.push((*clip, base_tmp, out_tmp));
        }
        drop(pak);

        // Composite up to MAX_PARALLEL_JOBS clips concurrently.
        let next_idx = Mutex::new(0usize);
        let first_err: Mutex<Option<Error>> = Mutex::new(None);
        let worker_count = MAX_PARALLEL_JOBS.min(jobs.len());

        std::thread::scope(|scope| {
            for _ in 0..worker_count {
                scope.spawn(|| {
                    loop {
                        if first_err.lock().unwrap_or_else(|e| e.into_inner()).is_some() {
                            break;
                        }
                        let idx = {
                            let mut guard = next_idx.lock().unwrap_or_else(|e| e.into_inner());
                            let current = *guard;
                            if current >= jobs.len() {
                                break;
                            }
                            *guard += 1;
                            current
                        };
                        let (clip, base_tmp, out_tmp) = &jobs[idx];
                        let res = run_ffmpeg_composite(&ffmpeg, base_tmp, &clip.layers, out_tmp)
                            .and_then(|()| {
                                fs::rename(out_tmp, &clip.out_path).context(|| {
                                    format!(
                                        "commit composited video {} -> {}",
                                        out_tmp.display(),
                                        clip.out_path.display()
                                    )
                                })
                            });
                        let _ = fs::remove_file(base_tmp);
                        if let Err(err) = res {
                            let _ = fs::remove_file(out_tmp);
                            let mut err_guard =
                                first_err.lock().unwrap_or_else(|e| e.into_inner());
                            if err_guard.is_none() {
                                *err_guard = Some(err);
                            }
                            break;
                        }
                    }
                });
            }
        });

        let _ = fs::remove_dir_all(&tmp_dir);
        if let Some(err) = first_err.into_inner().unwrap_or_else(|e| e.into_inner()) {
            return Err(err);
        }
        built = jobs.len();
    }

    let mut videos = BTreeMap::new();
    let mut keep_files = BTreeSet::new();
    for clip in planned {
        keep_files.insert(clip.out_file_name.clone());
        videos.insert(
            clip.stem,
            ManifestVideo {
                file: clip.out_file_name,
                sha256: clip.composite_key,
                sources: clip.sources,
            },
        );
    }

    let manifest = OverlayManifest {
        version: MANIFEST_VERSION,
        videos,
    };
    let manifest_path = cache_dir.join(MANIFEST_NAME);
    let manifest_tmp = cache_dir.join(format!("{MANIFEST_NAME}.tmp"));
    let json = serde_json::to_string_pretty(&manifest).context(|| "serialize overlay index.json".to_owned())?;
    fs::write(&manifest_tmp, json)
        .context(|| format!("write temp manifest {}", manifest_tmp.display()))?;
    fs::rename(&manifest_tmp, &manifest_path)
        .context(|| format!("commit manifest {}", manifest_path.display()))?;

    let pruned = prune_stale_cache_files(&cache_dir, &keep_files);

    Ok(BuildSummary {
        matched: keep_files.len(),
        built,
        cached,
        pruned,
        warnings,
        cache_dir,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("time")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("pndm_overlays_test_{name}_{nanos}"));
        fs::create_dir_all(&dir).expect("mkdir");
        dir
    }

    #[test]
    fn scans_enabled_mods_in_deterministic_order() {
        let game = temp_dir("scan");
        let loader_cfg = discovery::loader_dir(&game).join("config");
        fs::create_dir_all(&loader_cfg).expect("mkdir cfg");
        fs::write(
            loader_cfg.join("state.json"),
            r#"{
                "enabled": { "ModB": true, "ModA": true, "ModOff": false },
                "order": ["ModB", "ModA"]
            }"#,
        )
        .expect("write state");

        for (id, rel) in [
            ("ModA", "overlays/Content/Bacchus/Movie/Fam/t_fam_test.mp4"),
            ("ModB", "overlays/Content/Bacchus/Movie/Fam/T_FAM_TEST.mp4"),
            ("ModOff", "overlays/Content/Bacchus/Movie/Fam/T_FAM_TEST.mp4"),
        ] {
            let p = game.join("Mods").join(id).join(rel);
            fs::create_dir_all(p.parent().unwrap()).expect("mkdir mod");
            fs::write(&p, b"fake").expect("write mp4");
            fs::write(
                game.join("Mods").join(id).join("mod.json"),
                format!(r#"{{"id":"{id}"}}"#),
            )
            .expect("write mod.json");
        }

        let grouped = scan_enabled_overlay_videos(&game);
        let layers = grouped.get("T_FAM_TEST").expect("stem present");
        assert_eq!(layers.len(), 2);
        assert_eq!(layers[0].mod_id, "ModB");
        assert_eq!(layers[1].mod_id, "ModA");

        let _ = fs::remove_dir_all(&game);
    }

    #[test]
    fn cache_key_is_deterministic_and_sensitive_to_changes() {
        let entry = PakEntry {
            path: "Content/Bacchus/Movie/Fam/T_A.mp4".to_owned(),
            offset: 1234,
            size: 5678,
            uncompressed_size: 5678,
            compression_method: 0,
            encrypted: false,
        };
        let s1 = vec![ManifestSource {
            mod_id: "PirateSpeak".to_owned(),
            rel: "overlays/T_A.mp4".to_owned(),
            sha256: "aaa".to_owned(),
        }];
        let s2 = vec![ManifestSource {
            mod_id: "PirateSpeak".to_owned(),
            rel: "overlays/T_A.mp4".to_owned(),
            sha256: "bbb".to_owned(),
        }];

        assert_eq!(compute_cache_key(&entry, &s1), compute_cache_key(&entry, &s1));
        assert_ne!(compute_cache_key(&entry, &s1), compute_cache_key(&entry, &s2));
    }

    #[test]
    fn prunes_only_unreferenced_mp4s() {
        let cache = temp_dir("prune");
        fs::write(cache.join("KEEP_111111111111.mp4"), b"1").expect("write keep");
        fs::write(cache.join("OLD_222222222222.mp4"), b"2").expect("write old");
        fs::write(cache.join("index.json"), b"{}").expect("write index");

        let mut keep = BTreeSet::new();
        keep.insert("KEEP_111111111111.mp4".to_owned());

        let pruned = prune_stale_cache_files(&cache, &keep);
        assert_eq!(pruned, 1);
        assert!(cache.join("KEEP_111111111111.mp4").exists());
        assert!(!cache.join("OLD_222222222222.mp4").exists());
        assert!(cache.join("index.json").exists());

        let _ = fs::remove_dir_all(&cache);
    }

    #[test]
    fn builds_chained_chromakey_filter_graph() {
        assert_eq!(
            build_filter_complex(1),
            "[1:v]chromakey=0x00FF00:0.16:0.08[k1];[0:v][k1]overlay=0:0:shortest=1[v1]"
        );
        assert_eq!(
            build_filter_complex(2),
            "[1:v]chromakey=0x00FF00:0.16:0.08[k1];[0:v][k1]overlay=0:0:shortest=1[v1];[2:v]chromakey=0x00FF00:0.16:0.08[k2];[v1][k2]overlay=0:0:shortest=1[v2]"
        );
    }
}
