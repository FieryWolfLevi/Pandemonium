//! Host tests for the actual early/late Shift sampling flow (no OS Shift HW).
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[path = "../src/boot_sampling.rs"]
mod boot_sampling;

use pndm_common::{early, safeboot, LoaderPaths};

static SESSION_LOCK: Mutex<()> = Mutex::new(());

fn reset_session() {
    safeboot::set_session_no_mods(false);
    safeboot::set_session_safe_mode(false);
}

struct Fixture {
    root: PathBuf,
    paths: LoaderPaths,
}

impl Fixture {
    fn new(tag: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "pndm_boot_sampling_{tag}_{}_{}",
            std::process::id(),
            nanos
        ));
        let project = root.join("PUKEY_GODDESS_SHOT_TRICK");
        let loader_dir = project.join("Binaries/Win64/PandemoniumLoader");
        let paths = LoaderPaths::new(&loader_dir, Some(&project), &root);
        paths.create_dirs().unwrap();
        let dir = paths.mods_dir().join("EarlyMod");
        fs::create_dir_all(dir.join("paks")).unwrap();
        fs::write(
            dir.join("mod.json"),
            r#"{"format":1,"id":"EarlyMod","name":"Early","version":"1.0.0","loadStage":"early"}"#,
        )
        .unwrap();
        fs::write(dir.join("paks/TestPak_P.pak"), b"pak").unwrap();
        fs::write(dir.join("paks/TestPak_P.ucas"), b"ucas").unwrap();
        fs::write(dir.join("paks/TestPak_P.utoc"), b"utoc").unwrap();
        Self { root, paths }
    }

    fn staged_paks(&self) -> Vec<String> {
        let pak_dir = self.paths.pak_dir().unwrap();
        let Ok(entries) = fs::read_dir(pak_dir) else { return Vec::new() };
        let mut names = entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|name| name.starts_with("PNDM_EarlyMod_"))
            .collect::<Vec<_>>();
        names.sort();
        names
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn touch(path: &Path, bytes: &[u8]) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::write(path, bytes).unwrap();
}

#[test]
fn early_and_late_shift_sampling_use_session_state_and_disposable_paths() {
    let _lock = SESSION_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    reset_session();
    {
        let fx = Fixture::new("normal");
        assert!(!safeboot::session_no_mods());
        let early = boot_sampling::early_sample(&fx.paths, false);
        assert!(!early.shift_safe);
        assert_eq!(early.early_scan.paks_copied, 3);
        assert!(!safeboot::session_no_mods());
        assert!(!safeboot::session_safe_mode());
        let late = boot_sampling::late_sample(&fx.paths, early.shift_safe, false);
        assert!(!late.triggered);
        assert!(!late.shift_safe);
        assert!(!safeboot::session_no_mods());
        assert_eq!(fx.staged_paks().len(), 6);
    }
    reset_session();
    {
        let fx = Fixture::new("early");
        let staged_before = fx.staged_paks();
        let early = boot_sampling::early_sample(&fx.paths, true);
        assert!(early.shift_safe);
        assert_eq!(early.early_scan.paks_copied, 0);
        assert_eq!(early.early_scan.paks_removed, 0);
        assert!(safeboot::session_no_mods());
        assert!(safeboot::session_safe_mode());
        assert_eq!(fx.staged_paks(), staged_before, "early skip leaves staged paks untouched");
        let late = boot_sampling::late_sample(&fx.paths, early.shift_safe, true);
        assert!(!late.triggered);
        assert!(late.shift_safe);
    }
    reset_session();
    {
        let fx = Fixture::new("late");
        let early = boot_sampling::early_sample(&fx.paths, false);
        assert!(!early.shift_safe);
        let staged_before = fx.staged_paks();
        assert_eq!(staged_before.len(), 6, "early sample staged the paks");
        let late = boot_sampling::late_sample(&fx.paths, early.shift_safe, true);
        assert!(late.triggered);
        assert!(late.shift_safe);
        assert!(safeboot::session_no_mods());
        assert!(safeboot::session_safe_mode());
        assert_eq!(fx.staged_paks(), staged_before, "late sample cannot undo staged paks");
    }
    reset_session();
    {
        let fx = Fixture::new("nolua");
        touch(&fx.paths.switch("no-lua"), b"");
        let early = boot_sampling::early_sample(&fx.paths, true);
        assert!(!early.shift_safe, "no-lua switch takes precedence over Shift");
        assert_eq!(early.early_scan.paks_copied, 0);
        assert!(!safeboot::session_no_mods());
        let late = boot_sampling::late_sample(&fx.paths, early.shift_safe, true);
        assert!(!late.triggered);
        assert!(!late.shift_safe);
        assert!(!safeboot::session_no_mods());
        assert!(!safeboot::session_safe_mode());
    }
    reset_session();
    {
        // A normal next boot after early Shift samples fresh and stages normally.
        let fx = Fixture::new("next");
        let first = boot_sampling::early_sample(&fx.paths, true);
        assert!(first.shift_safe);
        assert_eq!(first.early_scan.paks_copied, 0);
        reset_session();
        let next = boot_sampling::early_sample(&fx.paths, false);
        assert!(!next.shift_safe);
        assert_eq!(next.early_scan.paks_copied, 3);
        assert!(!safeboot::session_no_mods());
    }
    reset_session();
}

#[test]
fn early_prepare_honors_preset_session_no_mods_and_leaves_staged_paks() {
    let _lock = SESSION_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    reset_session();
    let fx = Fixture::new("session");
    let pak_dir = fx.paths.pak_dir().unwrap();
    let existing_pak = pak_dir.join("PNDM_EarlyMod_TestPak_P.pak");
    touch(&existing_pak, b"already staged");
    safeboot::set_session_no_mods(true);
    let result = early::prepare(&fx.paths);
    assert!(result.early_mods.is_empty());
    assert_eq!(result.paks_copied, 0);
    assert_eq!(result.paks_removed, 0);
    assert_eq!(result.paks_failed, 0);
    assert_eq!(fs::read(&existing_pak).unwrap(), b"already staged");
    assert_eq!(fx.staged_paks().len(), 1, "skip does not stage or remove paks");
    reset_session();
}
