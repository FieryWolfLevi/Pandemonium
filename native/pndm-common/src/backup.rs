//! Automatic backup of the whole save folder at boot.
//!
//! `<loader>/backups/<YYYYMMDD-HHMMSS>/` holds a copy of the save folder plus a
//! `.snapshot` file listing every copied file with size and mtime.  A new
//! backup is skipped when the save folder still matches the newest snapshot;
//! only the newest [`KEEP`] backups are kept.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

/// Backups kept after rotation.
pub const KEEP: usize = 5;
/// Snapshot file name inside each backup folder.
pub const SNAPSHOT_FILE: &str = ".snapshot";
const PARTIAL_SUFFIX: &str = ".partial";

/// One source file: relative path (forward slashes), size, mtime in seconds.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Entry {
    pub path: String,
    pub size: u64,
    pub mtime: u64,
}

pub fn snapshot_to_text(entries: &[Entry]) -> String {
    let mut out = String::new();
    for entry in entries {
        out.push_str(&format!("{}\t{}\t{}\n", entry.size, entry.mtime, entry.path));
    }
    out
}

pub fn snapshot_from_text(text: &str) -> Vec<Entry> {
    let mut entries: Vec<Entry> = text
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, '\t');
            Some(Entry {
                size: parts.next()?.parse().ok()?,
                mtime: parts.next()?.parse().ok()?,
                path: parts.next()?.to_string(),
            })
        })
        .collect();
    entries.sort();
    entries
}

/// True when both listings describe the same files with the same sizes and mtimes.
pub fn unchanged(current: &[Entry], previous: &[Entry]) -> bool {
    let mut a = current.to_vec();
    let mut b = previous.to_vec();
    a.sort();
    b.sort();
    a == b
}

/// Days since 1970-01-01 -> (year, month, day), proleptic Gregorian.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}

/// `YYYYMMDD-HHMMSS` (UTC); sorts chronologically as text.
pub fn stamp(unix_secs: u64) -> String {
    let days = (unix_secs / 86_400) as i64;
    let rest = unix_secs % 86_400;
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}{month:02}{day:02}-{:02}{:02}{:02}",
        rest / 3_600,
        rest % 3_600 / 60,
        rest % 60
    )
}

/// Is `name` a finished backup folder name (`YYYYMMDD-HHMMSS` or `...-<n>`)?
pub fn is_backup_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.len() < 15 || bytes[8] != b'-' {
        return false;
    }
    let digits = |range: std::ops::Range<usize>| bytes[range].iter().all(u8::is_ascii_digit);
    if !digits(0..8) || !digits(9..15) {
        return false;
    }
    bytes.len() == 15 || (bytes[15] == b'-' && bytes.len() > 16 && digits(16..bytes.len()))
}

/// Backup folders to delete so that only the newest `keep` remain.
pub fn plan_rotation(names: &[String], keep: usize) -> Vec<String> {
    let mut backups: Vec<&String> = names.iter().filter(|name| is_backup_name(name)).collect();
    // `-2` suffixes sort after the plain stamp, which is also chronological.
    backups.sort();
    let excess = backups.len().saturating_sub(keep);
    backups.into_iter().take(excess).cloned().collect()
}

/// Publisher folder below `%USERPROFILE%\AppData\LocalLow` that holds this
/// game's save files (`GameData.sav`, `SystemData.sav`).
pub const COMPANY_DIR: &str = "AllianceArts";

/// `FOLDERID_LocalAppDataLow` (`%USERPROFILE%\AppData\LocalLow`) as reported
/// by the shell; `None` off Windows or when the shell cannot answer.
pub fn known_local_low() -> Option<String> {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Com::CoTaskMemFree;
        use windows_sys::Win32::UI::Shell::{FOLDERID_LocalAppDataLow, SHGetKnownFolderPath};
        let mut raw: *mut u16 = std::ptr::null_mut();
        // SAFETY: `raw` receives a CoTaskMem-allocated, NUL-terminated wide
        // string that is copied and freed before returning.
        unsafe {
            let hr = SHGetKnownFolderPath(&FOLDERID_LocalAppDataLow, 0, std::ptr::null_mut(), &mut raw);
            if hr < 0 || raw.is_null() {
                if !raw.is_null() {
                    CoTaskMemFree(raw as *const _);
                }
                return None;
            }
            let mut len = 0usize;
            while *raw.add(len) != 0 {
                len += 1;
            }
            let text = String::from_utf16_lossy(std::slice::from_raw_parts(raw, len));
            CoTaskMemFree(raw as *const _);
            (!text.is_empty()).then_some(text)
        }
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// Candidate save folders in the order the Lua save backup tries them.
///
/// The game keeps its saves directly in
/// `LocalLow\AllianceArts\PUKEY_GODDESS_SHOT_TRICK`; the Unreal-style
/// `Saved\SaveGames` folders stay as fallbacks.
pub fn save_dir_candidates(
    override_dir: Option<&str>,
    local_low: Option<&str>,
    local_app_data: Option<&str>,
    user_profile: Option<&str>,
    game_folder: &str,
) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    let mut add = |path: PathBuf| {
        if !path.as_os_str().is_empty() && !out.contains(&path) {
            out.push(path);
        }
    };
    if let Some(dir) = override_dir.filter(|dir| !dir.is_empty()) {
        add(PathBuf::from(dir));
    }
    if let Some(dir) = local_low.filter(|dir| !dir.is_empty()) {
        add(Path::new(dir).join(COMPANY_DIR).join(game_folder));
    }
    if let Some(dir) = user_profile.filter(|dir| !dir.is_empty()) {
        add(Path::new(dir)
            .join("AppData")
            .join("LocalLow")
            .join(COMPANY_DIR)
            .join(game_folder));
    }
    if let Some(dir) = local_app_data.filter(|dir| !dir.is_empty()) {
        add(Path::new(dir).join(game_folder).join("Saved").join("SaveGames"));
    }
    if let Some(dir) = user_profile.filter(|dir| !dir.is_empty()) {
        add(Path::new(dir)
            .join("AppData")
            .join("Local")
            .join(game_folder)
            .join("Saved")
            .join("SaveGames"));
    }
    out
}

/// First candidate that is a directory.
pub fn find_save_dir(candidates: &[PathBuf]) -> Option<PathBuf> {
    candidates.iter().find(|dir| dir.is_dir()).cloned()
}

fn walk(root: &Path, dir: &Path, out: &mut Vec<Entry>, depth: usize) -> io::Result<()> {
    for item in fs::read_dir(dir)? {
        let item = item?;
        let meta = item.metadata()?;
        let path = item.path();
        if meta.is_dir() {
            if depth < 8 {
                walk(root, &path, out, depth + 1)?;
            }
        } else if meta.is_file() {
            let relative = path
                .strip_prefix(root)
                .unwrap_or(&path)
                .to_string_lossy()
                .replace('\\', "/");
            let mtime = meta
                .modified()
                .ok()
                .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                .map_or(0, |duration| duration.as_secs());
            out.push(Entry {
                path: relative,
                size: meta.len(),
                mtime,
            });
        }
    }
    Ok(())
}

/// Every file below `root` (sorted).
pub fn scan(root: &Path) -> io::Result<Vec<Entry>> {
    let mut out = Vec::new();
    walk(root, root, &mut out, 0)?;
    out.sort();
    Ok(out)
}

/// Finished backup folder names, sorted oldest first.
pub fn list_backups(backups_root: &Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(backups_root)
        .map(|entries| {
            entries
                .filter_map(Result::ok)
                .filter(|entry| entry.path().is_dir())
                .filter_map(|entry| entry.file_name().into_string().ok())
                .filter(|name| is_backup_name(name))
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
}

/// Result of [`backup_boot`].
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Nothing to back up (no save folder or no files).
    NoSaves,
    /// The save folder matches the newest backup.
    Unchanged(String),
    /// A new backup folder with this many files.
    Created { name: String, files: usize, removed: usize },
}

/// Back up `save_dir` into `backups_root` unless nothing changed, then rotate.
pub fn backup_boot(save_dir: &Path, backups_root: &Path, now: u64) -> io::Result<Outcome> {
    let entries = scan(save_dir)?;
    if entries.is_empty() {
        return Ok(Outcome::NoSaves);
    }
    let existing = list_backups(backups_root);
    if let Some(newest) = existing.last() {
        let previous = fs::read_to_string(backups_root.join(newest).join(SNAPSHOT_FILE))
            .map(|text| snapshot_from_text(&text))
            .unwrap_or_default();
        if !previous.is_empty() && unchanged(&entries, &previous) {
            return Ok(Outcome::Unchanged(newest.clone()));
        }
    }
    fs::create_dir_all(backups_root)?;
    // Drop leftovers of an interrupted backup.
    for item in fs::read_dir(backups_root)?.filter_map(Result::ok) {
        if item.file_name().to_string_lossy().ends_with(PARTIAL_SUFFIX) {
            let _ = fs::remove_dir_all(item.path());
        }
    }
    let base = stamp(now);
    let mut name = base.clone();
    let mut n = 2;
    while backups_root.join(&name).exists() {
        name = format!("{base}-{n}");
        n += 1;
    }
    let partial = backups_root.join(format!("{name}{PARTIAL_SUFFIX}"));
    let result = (|| -> io::Result<()> {
        for entry in &entries {
            let target = partial.join(&entry.path);
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)?;
            }
            fs::copy(save_dir.join(&entry.path), &target)?;
        }
        fs::write(partial.join(SNAPSHOT_FILE), snapshot_to_text(&entries))?;
        fs::rename(&partial, backups_root.join(&name))
    })();
    if let Err(err) = result {
        let _ = fs::remove_dir_all(&partial);
        return Err(err);
    }
    let mut removed = 0;
    for old in plan_rotation(&list_backups(backups_root), KEEP) {
        if fs::remove_dir_all(backups_root.join(&old)).is_ok() {
            removed += 1;
        }
    }
    Ok(Outcome::Created {
        name,
        files: entries.len(),
        removed,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("pndm-backup-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn stamp_is_utc_and_sortable() {
        assert_eq!(stamp(0), "19700101-000000");
        assert_eq!(stamp(1_700_000_000), "20231114-221320");
        assert!(stamp(1_700_000_001) > stamp(1_700_000_000));
        assert_eq!(stamp(951_782_400), "20000229-000000");
    }

    #[test]
    fn backup_names_are_recognised() {
        assert!(is_backup_name("20231114-221320"));
        assert!(is_backup_name("20231114-221320-2"));
        assert!(!is_backup_name("20231114-221320.partial"));
        assert!(!is_backup_name("notes"));
        assert!(!is_backup_name("20231114-221320-"));
    }

    #[test]
    fn rotation_keeps_the_newest() {
        let names: Vec<String> = [
            "20240101-000001",
            "20240101-000002",
            "20240101-000003",
            "20240101-000003-2",
            "20240101-000004",
            "20240101-000005",
            "20240101-000006",
            "readme",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        assert_eq!(
            plan_rotation(&names, 5),
            vec!["20240101-000001".to_string(), "20240101-000002".to_string()]
        );
        assert!(plan_rotation(&names[..3], 5).is_empty());
    }

    #[test]
    fn snapshot_round_trips_and_compares() {
        let a = vec![
            Entry { path: "b.sav".into(), size: 2, mtime: 9 },
            Entry { path: "a/x.sav".into(), size: 1, mtime: 8 },
        ];
        let text = snapshot_to_text(&a);
        assert!(unchanged(&a, &snapshot_from_text(&text)));
        let mut b = a.clone();
        b[0].mtime = 10;
        assert!(!unchanged(&a, &b));
        b = a.clone();
        b.pop();
        assert!(!unchanged(&a, &b));
    }

    #[test]
    fn candidates_follow_the_lua_order() {
        let list = save_dir_candidates(Some("/o"), Some("/ll"), Some("/l"), Some("/u"), "G");
        assert_eq!(list[0], PathBuf::from("/o"));
        assert_eq!(list[1], Path::new("/ll/AllianceArts/G"));
        assert_eq!(list[2], Path::new("/u/AppData/LocalLow/AllianceArts/G"));
        assert_eq!(list[3], Path::new("/l/G/Saved/SaveGames"));
        assert_eq!(list[4], Path::new("/u/AppData/Local/G/Saved/SaveGames"));
        assert!(save_dir_candidates(None, None, None, None, "G").is_empty());
    }

    #[test]
    fn backup_skips_unchanged_and_rotates() {
        let root = temp("flow");
        let saves = root.join("SaveGames");
        let backups = root.join("backups");
        fs::create_dir_all(saves.join("sub")).unwrap();
        fs::write(saves.join("a.sav"), b"one").unwrap();
        fs::write(saves.join("sub/b.sav"), b"two").unwrap();

        let first = backup_boot(&saves, &backups, 1_700_000_000).unwrap();
        assert!(matches!(first, Outcome::Created { files: 2, .. }));
        assert_eq!(
            fs::read(backups.join("20231114-221320/sub/b.sav")).unwrap(),
            b"two"
        );

        // Same files, later boot: skipped.
        let again = backup_boot(&saves, &backups, 1_700_000_100).unwrap();
        assert_eq!(again, Outcome::Unchanged("20231114-221320".into()));
        assert_eq!(list_backups(&backups).len(), 1);

        // Each change makes a new backup; only KEEP survive.
        for round in 0..7u64 {
            fs::write(saves.join("a.sav"), vec![b'x'; 10 + round as usize]).unwrap();
            let out = backup_boot(&saves, &backups, 1_700_001_000 + round * 10).unwrap();
            assert!(matches!(out, Outcome::Created { .. }));
        }
        let kept = list_backups(&backups);
        assert_eq!(kept.len(), KEEP);
        assert_eq!(kept.last().unwrap(), &stamp(1_700_001_060));
        assert!(!backups.join(format!("{}.partial", kept[0])).exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn empty_or_missing_saves_are_skipped() {
        let root = temp("empty");
        let saves = root.join("SaveGames");
        fs::create_dir_all(&saves).unwrap();
        assert_eq!(
            backup_boot(&saves, &root.join("b"), 5).unwrap(),
            Outcome::NoSaves
        );
        assert!(backup_boot(&root.join("missing"), &root.join("b"), 5).is_err());
        let _ = fs::remove_dir_all(&root);
    }
}
