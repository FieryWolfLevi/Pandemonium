//! The install and uninstall operations. Both are also used by the GUI worker
//! thread and report progress through a plain callback.

use std::path::{Path, PathBuf};

use crate::discovery::{self, GameInstall};
use crate::error::{Context, Error, Result};
use crate::manifest::{
    self, MANIFEST_REL, MANIFEST_SCHEMA, Manifest, ManifestFile, RegistryRecord,
};
use crate::precheck;
use crate::registry;
use crate::release::{LoadedRelease, sha256_hex, verify_sha256};
use crate::zip;

pub const OVERRIDE_NAME: &str = "version";
pub const OVERRIDE_VALUE: &str = "native,builtin";

#[derive(Debug, Clone)]
pub struct InstallReport {
    pub version: String,
    pub files: usize,
    pub carried_over: usize,
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub override_changed: bool,
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub override_backup: Option<PathBuf>,
}

#[derive(Debug, Clone)]
pub struct UninstallReport {
    pub version: String,
    pub removed: usize,
    pub already_missing: usize,
    /// True only when the prefix file was found and the recorded override was
    /// handled. False means the user may still need to clean it up by hand.
    pub override_removed: bool,
    pub override_changed: bool,
    /// The registry line left behind when `user.reg` could not be found.
    pub override_leftover: Option<String>,
    /// Files whose bytes no longer match the install manifest (for example a
    /// user-replaced proxy DLL); these are preserved untouched on uninstall.
    pub preserved: Vec<String>,
}

type Progress<'a> = &'a mut dyn FnMut(&str, f32);

/// One payload file that will be written, after zips have been expanded.
struct PlannedFile {
    rel: PathBuf,
    bytes: Vec<u8>,
    sha256: String,
    label: String,
}

fn push_planned(
    planned: &mut Vec<PlannedFile>,
    seen: &mut std::collections::HashSet<String>,
    rel: PathBuf,
    bytes: Vec<u8>,
    sha256: String,
    label: String,
) -> Result<()> {
    if rel == Path::new(MANIFEST_REL) {
        return Err(Error::new(format!(
            "release.json tries to overwrite {MANIFEST_REL}"
        )));
    }
    let key = rel.to_string_lossy().replace('\\', "/").to_ascii_lowercase();
    if !seen.insert(key) {
        return Err(Error::new(format!(
            "release.json installs the target \"{}\" twice",
            rel.display()
        )));
    }
    planned.push(PlannedFile {
        rel,
        bytes,
        sha256,
        label,
    });
    Ok(())
}

pub fn install(
    release: &LoadedRelease,
    game: &GameInstall,
    progress: Progress<'_>,
) -> Result<InstallReport> {
    progress("Checking the game", 0.01);
    let pre = precheck::check(game)?;
    install_core(release, game, pre.user_reg.as_deref(), progress)
}

pub(crate) fn install_core(
    loaded: &LoadedRelease,
    game: &GameInstall,
    user_reg: Option<&Path>,
    progress: Progress<'_>,
) -> Result<InstallReport> {
    let release = &loaded.release;
    release.validate()?;

    let previous = Manifest::load_for_install(&game.root)?;
    let count = release.files.len() as f32;

    // Phase 1: download (or read, for --from-dir).
    let mut downloaded: Vec<(&crate::release::ReleaseFile, Vec<u8>)> = Vec::new();
    for (index, file) in release.files.iter().enumerate() {
        let stage = format!("Downloading {}", file.name);
        let base = 0.03 + 0.49 * (index as f32 / count);
        let span = 0.49 / count;
        let mut cb = |p: f32| progress(&stage, base + span * p.clamp(0.0, 1.0));
        let bytes = loaded.file_bytes(file, &mut cb)?;
        if file.size != 0 && file.size != bytes.len() as u64 {
            return Err(Error::new(format!(
                "{} is {} bytes, release.json says {}",
                file.name,
                bytes.len(),
                file.size
            )));
        }
        downloaded.push((file, bytes));
    }

    // Phase 2: verify everything before touching the install.
    progress("Verifying SHA-256", 0.53);
    for (index, (file, bytes)) in downloaded.iter().enumerate() {
        progress(
            &format!("Verifying {}", file.name),
            0.53 + 0.17 * (index as f32 / count),
        );
        verify_sha256(bytes, &file.sha256)?;
    }

    // Phase 3: expand archives and plan every final file. A zip is not
    // installed as itself: every extracted entry becomes a manifest entry so
    // uninstall removes it again.
    let mut planned: Vec<PlannedFile> = Vec::new();
    let mut planned_seen = std::collections::HashSet::new();
    for (file, bytes) in downloaded {
        if file.unzip {
            let entries = zip::read(&bytes)
                .context(|| format!("Could not unpack {}", file.name))?;
            let dir = file.target_rel()?;
            let mut extracted = 0;
            for entry in entries {
                if entry.is_dir {
                    continue;
                }
                let Some(relative) = zip::safe_relative(&entry.name) else {
                    return Err(Error::new(format!(
                        "{} has an unsafe entry path {:?}",
                        file.name, entry.name
                    )));
                };
                let rel = dir.join(relative);
                let sha256 = sha256_hex(&entry.data);
                let label = rel.to_string_lossy().replace('\\', "/");
                push_planned(
                    &mut planned,
                    &mut planned_seen,
                    rel,
                    entry.data,
                    sha256,
                    label,
                )?;
                extracted += 1;
            }
            if extracted == 0 {
                return Err(Error::new(format!(
                    "{} contains no files to install",
                    file.name
                )));
            }
        } else {
            let rel = file.target_rel()?;
            push_planned(
                &mut planned,
                &mut planned_seen,
                rel,
                bytes,
                file.sha256.to_ascii_lowercase(),
                file.name.clone(),
            )?;
        }
    }

    // Preserve unrelated/foreign files: never silently overwrite a target
    // that exists, differs from this release and is not our previously
    // installed file (matching the prior manifest SHA-256).
    check_foreign_conflicts(&game.root, previous.as_ref(), &planned)?;

    // Write a provisional manifest before touching any payload file. If the
    // process dies or a write fails, the manifest still lists the files this
    // install owns; the error path below also restores the previous manifest
    // and rolls back anything already written.
    let mut files = Vec::with_capacity(planned.len());
    for item in &planned {
        files.push(ManifestFile {
            path: item.rel.to_string_lossy().replace('\\', "/"),
            sha256: item.sha256.clone(),
            size: item.bytes.len() as u64,
        });
    }
    let provisional = Manifest {
        schema: MANIFEST_SCHEMA,
        installer_version: env!("PNDM_RELEASE_VERSION").to_owned(),
        loader_version: release.version.clone(),
        installed_at: now_unix(),
        game_build_id: game.build_id.clone(),
        files: files.clone(),
        registry: previous
            .as_ref()
            .and_then(|manifest| manifest.registry.clone()),
    };
    provisional.save(&game.root)?;

    let rollback_dir = rollback_dir(&game.root);
    let mut written: Vec<(PathBuf, Option<PathBuf>)> = Vec::with_capacity(planned.len());
    let mut registry_undo: Option<(PathBuf, Option<String>)> = None;
    let mut carried_over = 0;
    let mut registry_record = None;
    let mut override_changed = false;
    let mut override_backup = None;
    let mut final_manifest: Option<Manifest> = None;
    let install_count = planned.len().max(1) as f32;

    let result = (|| -> Result<()> {
        for (index, item) in planned.iter().enumerate() {
            let stage = format!("Installing {}", item.label);
            progress(&stage, 0.70 + 0.21 * (index as f32 / install_count));
            let dest = game.root.join(&item.rel);
            if !dest.starts_with(&game.root) {
                return Err(Error::new(format!(
                    "release.json target \"{}\" escapes the game folder",
                    item.rel.display()
                )));
            }

            let backup = if dest.is_file() {
                let rel = dest
                    .strip_prefix(&game.root)
                    .unwrap_or_else(|_| Path::new("file"));
                let backup = rollback_dir.join(rel);
                if let Some(parent) = backup.parent() {
                    std::fs::create_dir_all(parent)
                        .context(|| format!("Could not create {}", parent.display()))?;
                }
                std::fs::copy(&dest, &backup).context(|| {
                    format!("Could not back up {} before replacing it", dest.display())
                })?;
                Some(backup)
            } else {
                None
            };

            write_verified(&dest, &item.bytes, &item.sha256)?;
            written.push((dest, backup));
        }

        // Keep old loader files that this release no longer ships, so a later
        // uninstall still removes everything we ever put there.
        if let Some(previous) = &previous {
            for old in &previous.files {
                if files.iter().any(|f| f.path.eq_ignore_ascii_case(&old.path)) {
                    continue;
                }
                let Ok(path) = manifest::safe_join(&game.root, &old.path) else {
                    continue;
                };
                if path.is_file() {
                    files.push(old.clone());
                    carried_over += 1;
                }
            }
        }

        // Phase 4: Proton DLL override.
        if let Some(user_reg) = user_reg {
            progress("Setting the Proton DLL override", 0.92);
            let change = registry::ensure_override(user_reg, OVERRIDE_NAME, OVERRIDE_VALUE)?;
            override_changed = change.changed;
            override_backup = change.backup.clone();
            if change.changed {
                registry_undo = Some((user_reg.to_path_buf(), change.previous.clone()));
            }
            // Keep the value that existed before the *first* Pandemonium
            // install. A reinstall or update must not turn our own value into
            // "previous", or uninstall would leave the override behind.
            let prior = previous
                .as_ref()
                .and_then(|manifest| manifest.registry.as_ref())
                .map(|record| record.previous.clone());
            let file = match game.steamapps.as_ref().and_then(|apps| user_reg.strip_prefix(apps).ok())
            {
                Some(rel) => rel.to_string_lossy().replace('\\', "/"),
                None => user_reg.to_string_lossy().into_owned(),
            };
            registry_record = Some(RegistryRecord {
                file,
                section: registry::DLL_OVERRIDES_SECTION.to_owned(),
                name: OVERRIDE_NAME.to_owned(),
                value: OVERRIDE_VALUE.to_owned(),
                previous: prior.unwrap_or(change.previous),
            });
        }

        // Phase 5: final manifest (written last, after every payload file
        // succeeds).
        progress("Saving the install manifest", 0.97);
        let manifest = Manifest {
            schema: MANIFEST_SCHEMA,
            installer_version: env!("PNDM_RELEASE_VERSION").to_owned(),
            loader_version: release.version.clone(),
            installed_at: now_unix(),
            game_build_id: game.build_id.clone(),
            files,
            registry: registry_record,
        };
        manifest.save(&game.root)?;
        final_manifest = Some(manifest);
        Ok(())
    })();

    if let Err(err) = result {
        if let Some((path, previous_value)) = &registry_undo {
            let _ = registry::remove_override(path, OVERRIDE_NAME, previous_value.as_deref());
        }
        rollback_install(&game.root, &written, previous.as_ref(), &rollback_dir);
        return Err(err);
    }
    if rollback_dir.exists() {
        let _ = std::fs::remove_dir_all(&rollback_dir);
    }

    let manifest = final_manifest.expect("a successful install saves a manifest");
    progress("Done", 1.0);

    Ok(InstallReport {
        version: release.version.clone(),
        files: manifest.files.len(),
        carried_over,
        override_changed,
        override_backup,
    })
}

fn check_foreign_conflicts(
    game_root: &Path,
    previous: Option<&Manifest>,
    planned: &[PlannedFile],
) -> Result<()> {
    for item in planned {
        let dest = game_root.join(&item.rel);
        if !dest.is_file() {
            continue;
        }
        let current = std::fs::read(&dest)
            .context(|| format!("Could not read {}", dest.display()))?;
        if current == item.bytes {
            continue;
        }
        let current_sha = sha256_hex(&current);
        let rel = item.rel.to_string_lossy().replace('\\', "/");
        let owned = previous.is_some_and(|manifest| {
            manifest
                .files
                .iter()
                .find(|file| file.path.eq_ignore_ascii_case(&rel))
                .is_some_and(|file| file.sha256.eq_ignore_ascii_case(&current_sha))
        });
        if !owned {
            return Err(Error::new(format!(
                "Foreign file conflict at {rel}: an existing file that Pandemonium did not install \
                 (or that was modified after install) would be overwritten. Move it or back it up \
                 outside the game folder, then run install again; nothing was overwritten."
            )));
        }
    }
    Ok(())
}

fn rollback_dir(game_root: &Path) -> PathBuf {
    let base = discovery::loader_dir(game_root);
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    base.join(format!(".install-rollback-{stamp}-{}", std::process::id()))
}

fn rollback_install(
    game_root: &Path,
    written: &[(PathBuf, Option<PathBuf>)],
    previous: Option<&Manifest>,
    rollback_dir: &Path,
) {
    for (dest, backup) in written.iter().rev() {
        if let Some(backup) = backup {
            if let Some(parent) = dest.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            if let Err(err) = std::fs::copy(backup, dest) {
                eprintln!(
                    "warning: could not restore {} from {}: {err}",
                    dest.display(),
                    backup.display()
                );
            }
        } else {
            let _ = std::fs::remove_file(dest);
        }
    }

    let _ = std::fs::remove_dir_all(rollback_dir);

    let manifest_path = Manifest::path(game_root);
    match previous {
        Some(previous) => {
            let _ = previous.save(game_root);
        }
        None => {
            let _ = std::fs::remove_file(&manifest_path);
            if let Some(dir) = manifest_path.parent() {
                let _ = std::fs::remove_dir(dir);
            }
        }
    }
}

pub fn uninstall(
    game: &GameInstall,
    keep_config: bool,
    progress: Progress<'_>,
) -> Result<UninstallReport> {
    let manifest = Manifest::load(&game.root)?.ok_or_else(|| {
        Error::new("Pandemonium is not installed in this game folder (no install manifest).")
    })?;

    let count = manifest.files.len().max(1) as f32;
    let mut removed = 0;
    let mut already_missing = 0;
    let mut preserved: Vec<String> = Vec::new();
    for (index, file) in manifest.files.iter().enumerate() {
        let stage = format!("Removing {}", file.path);
        progress(&stage, 0.02 + 0.72 * (index as f32 / count));
        let path = manifest::safe_join(&game.root, &file.path)?;
        if path.is_file() {
            let current = std::fs::read(&path)
                .context(|| format!("Could not read {}", path.display()))?;
            if !sha256_hex(&current).eq_ignore_ascii_case(&file.sha256) {
                preserved.push(file.path.clone());
                continue;
            }
        }
        match std::fs::remove_file(&path) {
            Ok(()) => {
                removed += 1;
                prune_empty_parents(&game.root, &path);
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => already_missing += 1,
            Err(err) => {
                return Err(Error::new(format!(
                    "Could not remove {}: {err}",
                    path.display()
                )));
            }
        }
    }

    let mut override_removed = false;
    let mut override_changed = false;
    let mut override_leftover = None;
    if let Some(record) = &manifest.registry {
        if let Some(path) = registry_path(game, record) {
            progress("Restoring the Proton DLL override", 0.86);
            let change =
                registry::remove_override(&path, &record.name, record.previous.as_deref())?;
            override_changed = change.changed;
            override_removed = true;
        } else {
            // The prefix was deleted or Steam created a fresh one. Keep the
            // report honest and tell the user exactly what to remove.
            override_leftover = Some(format!(
                "\"{}\"=\"{}\"",
                record.name, record.value
            ));
        }
    }

    progress(
        if keep_config {
            "Removing the loader folder (keeping config/)"
        } else {
            "Removing the loader folder"
        },
        0.95,
    );
    remove_runtime_dir(&game.root, &discovery::loader_dir(&game.root), keep_config, &preserved)?;
    // Mods/ and every user file in it are deliberately left alone.
    progress("Done", 1.0);

    Ok(UninstallReport {
        version: manifest.loader_version,
        removed,
        already_missing,
        override_removed,
        override_changed,
        override_leftover,
        preserved,
    })
}

/// Remove `<Win64>/PandemoniumLoader` entirely.  With `keep_config`, the
/// `config/` folder (state.json and any user settings) survives.  Files whose
/// bytes no longer match the install manifest (listed in `preserved`) are kept
/// along with their parent folders instead of being deleted with the folder.
fn remove_runtime_dir(
    game_root: &Path,
    loader_dir: &Path,
    keep_config: bool,
    preserved: &[String],
) -> Result<()> {
    if !loader_dir.exists() {
        return Ok(());
    }
    let kept: std::collections::HashSet<PathBuf> = preserved
        .iter()
        .filter_map(|rel| manifest::safe_join(game_root, rel).ok())
        .filter(|path| path.starts_with(loader_dir))
        .collect();
    if !keep_config && kept.is_empty() {
        return std::fs::remove_dir_all(loader_dir)
            .context(|| format!("Could not remove {}", loader_dir.display()));
    }
    remove_dir_contents(loader_dir, loader_dir, keep_config, &kept)?;
    Ok(())
}

fn remove_dir_contents(
    root: &Path,
    dir: &Path,
    keep_config: bool,
    kept: &std::collections::HashSet<PathBuf>,
) -> Result<()> {
    for entry in std::fs::read_dir(dir)
        .context(|| format!("Could not read {}", dir.display()))?
    {
        let entry = entry.context(|| format!("Could not read {}", dir.display()))?;
        let path = entry.path();
        if dir == root
            && entry.file_name().eq_ignore_ascii_case("config")
            && path.is_dir()
        {
            if keep_config {
                continue;
            }
        }
        if path.is_dir() {
            let has_kept = kept.iter().any(|item| item.starts_with(&path));
            if has_kept {
                remove_dir_contents(root, &path, keep_config, kept)?;
                if path != root {
                    let _ = std::fs::remove_dir(&path);
                }
            } else {
                std::fs::remove_dir_all(&path)
                    .context(|| format!("Could not remove {}", path.display()))?;
            }
        } else {
            if kept.contains(&path) {
                continue;
            }
            std::fs::remove_file(&path)
                .context(|| format!("Could not remove {}", path.display()))?;
        }
    }
    Ok(())
}

/// Remove directories that became empty, but never `Mods/` itself or anything
/// outside the game root. Only empty dirs are touched, so user files are safe.
fn prune_empty_parents(game_root: &Path, file: &Path) {
    let mut current = file.parent();
    while let Some(dir) = current {
        if dir == game_root || !dir.starts_with(game_root) {
            break;
        }
        if dir
            .file_name()
            .is_some_and(|name| name.eq_ignore_ascii_case("Mods"))
        {
            break;
        }
        if std::fs::remove_dir(dir).is_err() {
            break;
        }
        current = dir.parent();
    }
}

fn registry_path(game: &GameInstall, record: &RegistryRecord) -> Option<PathBuf> {    let stored = Path::new(&record.file);
    if stored.is_absolute() {
        return stored.is_file().then(|| stored.to_path_buf());
    }
    if let Some(apps) = &game.steamapps {
        let candidate = apps.join(stored);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    for root in crate::discovery::steam_roots() {
        let candidate = root.join("steamapps").join(stored);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

pub fn write_verified(dest: &Path, bytes: &[u8], expected_sha256: &str) -> Result<()> {
    verify_sha256(bytes, expected_sha256)?;
    manifest::atomic_write(dest, bytes)
}

pub fn now_unix() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::discovery::{APP_ID, GAME_EXE, GAME_NAME, PROJECT_DIR};
    use crate::release::{Release, ReleaseFile, sha256_hex};
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "pndm-install-{label}-{}-{stamp}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn fake_game(temp: &TempDir) -> GameInstall {
        let root = temp.0.join("steamapps/common").join(GAME_NAME);
        let bin = root.join(PROJECT_DIR).join("Binaries/Win64");
        fs::create_dir_all(&bin).unwrap();
        fs::write(bin.join(GAME_EXE), b"exe").unwrap();
        fs::create_dir_all(root.join("Mods/MyMod")).unwrap();
        fs::write(root.join("Mods/MyMod/mod.json"), b"user mod").unwrap();
        GameInstall {
            root,
            steamapps: Some(temp.0.join("steamapps")),
            steam_root: Some(temp.0.clone()),
            build_id: Some("123456".into()),
            app_name: Some(GAME_NAME.into()),
        }
    }

    fn fake_release(dir: &Path) {
        let version = b"fake version.dll";
        let loader = b"fake loader dll";
        let lua = b"print('hi')";
        fs::write(dir.join("version.dll"), version).unwrap();
        fs::write(dir.join("PandemoniumLoader.dll"), loader).unwrap();
        let scripts = crate::zip::build_stored(&[("Scripts/main.lua", lua)]);
        fs::write(dir.join("loader-scripts.zip"), &scripts).unwrap();
        let json = format!(
            r#"{{
              "version": "1.2.3",
              "files": [
                {{"name":"version.dll","url":"version.dll","sha256":"{}","dest":"{PROJECT_DIR}/Binaries/Win64/"}},
                {{"name":"PandemoniumLoader.dll","url":"PandemoniumLoader.dll","sha256":"{}","dest":"{PROJECT_DIR}/Binaries/Win64/"}},
                {{"name":"loader-scripts.zip","url":"loader-scripts.zip","sha256":"{}","dest":"{PROJECT_DIR}/Binaries/Win64/PandemoniumLoader/","unzip":true}}
              ],
              "game": {{"min_buildid": 1}}
            }}"#,
            sha256_hex(version),
            sha256_hex(loader),
            sha256_hex(&scripts)
        );
        fs::write(dir.join("release.json"), json).unwrap();
    }

    #[test]
    fn install_uninstall_round_trip_keeps_user_mods() {
        let temp = TempDir::new("roundtrip");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();

        let mut steps = Vec::new();
        let report = install_core(&loaded, &game, None, &mut |stage, value| {
            steps.push((stage.to_owned(), value));
        })
        .unwrap();
        assert_eq!(report.version, "1.2.3");
        assert_eq!(report.files, 3);
        assert!(game.root.join(PROJECT_DIR).join("Binaries/Win64/version.dll").is_file());
        assert!(game.root.join(PROJECT_DIR).join("Binaries/Win64/PandemoniumLoader/Scripts/main.lua").is_file());
        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert_eq!(manifest.loader_version, "1.2.3");
        assert_eq!(manifest.files.len(), 3);
        assert!(steps.last().unwrap().1 >= 0.999);
        assert!(steps.windows(2).all(|w| w[1].1 + 0.0001 >= w[0].1), "progress must not go backwards");

        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert_eq!(report.removed, 3);
        assert!(Manifest::load(&game.root).unwrap().is_none());
        assert!(!game.root.join(PROJECT_DIR).join("Binaries/Win64/version.dll").exists());
        assert!(!game.root.join(PROJECT_DIR).join("Binaries/Win64/PandemoniumLoader").exists());
        assert!(game.root.join("Mods/MyMod/mod.json").is_file());
        // The fake exe is user/Steam data and must survive.
        assert!(game.root.join(PROJECT_DIR).join("Binaries/Win64").join(GAME_EXE).is_file());
    }

    #[test]
    fn uninstall_removes_the_whole_runtime_folder() {
        let temp = TempDir::new("exact");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();

        let loader = discovery::loader_dir(&game.root);
        let unlisted = loader.join("Scripts/user_note.txt");
        let state = loader.join("config/state.json");
        fs::write(&unlisted, b"remove me").unwrap();
        fs::create_dir_all(state.parent().unwrap()).unwrap();
        fs::write(&state, b"{}").unwrap();
        uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert!(!loader.exists(), "the loader folder is removed entirely");
        assert!(game.root.join("Mods/MyMod/mod.json").is_file());
    }

    #[test]
    fn uninstall_can_keep_config() {
        let temp = TempDir::new("keep-config");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();

        let loader = discovery::loader_dir(&game.root);
        let state = loader.join("config/state.json");
        fs::create_dir_all(state.parent().unwrap()).unwrap();
        fs::write(&state, b"{\"keep\":true}").unwrap();
        uninstall(&game, true, &mut |_, _| {}).unwrap();
        assert_eq!(fs::read(&state).unwrap(), b"{\"keep\":true}");
        assert!(!loader.join("Scripts").exists());
        assert!(!loader.join("install.json").exists());
        assert!(!loader.join("PandemoniumLoader.dll").exists());
        assert!(game.root.join("Mods/MyMod/mod.json").is_file());
    }

    #[test]
    fn rejects_sha256_mismatch_without_writing() {
        let temp = TempDir::new("mismatch");
        let dest = temp.0.join("version.dll");
        let err = write_verified(&dest, b"payload", &"0".repeat(64)).unwrap_err();
        assert!(err.to_string().contains("SHA-256 mismatch"));
        assert!(!dest.exists());
    }

    #[test]
    fn uninstall_without_manifest_is_an_error() {
        let temp = TempDir::new("empty");
        let game = fake_game(&temp);
        assert!(uninstall(&game, false, &mut |_, _| {}).is_err());
    }

    #[test]
    fn failed_write_rolls_back_files_and_manifest() {
        let temp = TempDir::new("rollback");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();

        // Make the directory needed by the scripts impossible to create.
        fs::write(
            game.root
                .join(PROJECT_DIR)
                .join("Binaries/Win64/PandemoniumLoader"),
            b"blocker",
        )
        .unwrap();

        let err = install_core(&loaded, &game, None, &mut |_, _| {}).unwrap_err();
        assert!(err.to_string().contains("Could not create"), "{err}");
        assert!(!game
            .root
            .join(PROJECT_DIR)
            .join("Binaries/Win64/version.dll")
            .exists());
        assert!(!game
            .root
            .join(PROJECT_DIR)
            .join("Binaries/Win64/PandemoniumLoader.dll")
            .exists());
        assert!(Manifest::load(&game.root).unwrap().is_none());
        assert!(!Manifest::path(&game.root).exists());
        assert!(game.root.join("Mods/MyMod/mod.json").is_file());
    }

    #[test]
    fn uninstall_reports_a_missing_prefix_override() {
        let temp = TempDir::new("missing-reg");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();

        let pfx = temp
            .0
            .join("steamapps/compatdata")
            .join(APP_ID)
            .join("pfx");
        fs::create_dir_all(&pfx).unwrap();
        let user_reg = pfx.join("user.reg");
        fs::write(
            &user_reg,
            "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\DllOverrides] 1\n",
        )
        .unwrap();

        install_core(&loaded, &game, Some(&user_reg), &mut |_, _| {}).unwrap();
        fs::remove_file(&user_reg).unwrap();

        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert!(!report.override_removed);
        assert_eq!(
            report.override_leftover.as_deref(),
            Some("\"version\"=\"native,builtin\"")
        );
    }

    #[test]
    fn install_manifest_carries_old_files_forward() {
        let temp = TempDir::new("carry");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();

        // Simulate an update that drops the scripts zip from the release.
        let mut updated = loaded.clone();
        updated.release.version = "1.3.0".into();
        updated.release.files.retain(|f| f.name != "loader-scripts.zip");
        let report = install_core(&updated, &game, None, &mut |_, _| {}).unwrap();
        assert_eq!(report.carried_over, 1);
        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert!(manifest.files.iter().any(|f| f.path.ends_with("main.lua")));
        // A later uninstall still removes the carried-over file.
        uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert!(!game.root.join(PROJECT_DIR).join("Binaries/Win64/PandemoniumLoader/Scripts/main.lua").exists());
    }

    #[test]
    fn reinstall_keeps_the_override_previous_value_and_uninstall_removes_it() {
        let temp = TempDir::new("override");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();

        let pfx = temp
            .0
            .join("steamapps/compatdata")
            .join(APP_ID)
            .join("pfx");
        fs::create_dir_all(&pfx).unwrap();
        let user_reg = pfx.join("user.reg");
        let original = "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\DllOverrides] 1\n\"winmm\"=\"native,builtin\"\n";
        fs::write(&user_reg, original).unwrap();

        install_core(&loaded, &game, Some(&user_reg), &mut |_, _| {}).unwrap();
        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert_eq!(manifest.registry.as_ref().unwrap().previous, None);

        // Second install (idempotent) must not record our own value as "previous".
        install_core(&loaded, &game, Some(&user_reg), &mut |_, _| {}).unwrap();
        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert_eq!(manifest.registry.as_ref().unwrap().previous, None);
        assert!(fs::read_to_string(&user_reg)
            .unwrap()
            .contains("\"version\"=\"native,builtin\""));

        uninstall(&game, false, &mut |_, _| {}).unwrap();
        let text = fs::read_to_string(&user_reg).unwrap();
        assert!(!text.contains("\"version\""));
        assert!(text.contains("\"winmm\"=\"native,builtin\""));
    }

    #[test]
    fn installs_fixture_generated_by_make_release_json_and_uninstalls() {
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/release-dist");
        assert!(
            fixture.join("release.json").is_file(),
            "missing fixture at {}; regenerate with \
             tools/make_release_json.py --fixture-dir installer/tests/fixtures/release-dist",
            fixture.display()
        );

        let temp = TempDir::new("fixture");
        let game = fake_game(&temp);
        let loaded = crate::release::load_from_dir(&fixture).unwrap();
        assert_eq!(loaded.release.version, "1.2.3");
        assert_eq!(loaded.release.files.len(), 3);
        assert!(loaded.release.files.iter().all(|file| file.dest.ends_with('/')));
        assert_eq!(
            loaded
                .release
                .files
                .iter()
                .find(|file| file.unzip)
                .expect("fixture has a zip")
                .dest,
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/"
        );

        let report = install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();
        assert_eq!(report.version, "1.2.3");
        assert_eq!(report.files, 4, "two DLLs plus two extracted scripts");

        let bin = game.root.join(PROJECT_DIR).join("Binaries/Win64");
        assert_eq!(
            fs::read(bin.join("version.dll")).unwrap(),
            fs::read(fixture.join("version.dll")).unwrap()
        );
        assert_eq!(
            fs::read(bin.join("PandemoniumLoader.dll")).unwrap(),
            fs::read(fixture.join("PandemoniumLoader.dll")).unwrap()
        );
        assert_eq!(
            fs::read_to_string(bin.join("PandemoniumLoader/Scripts/main.lua")).unwrap(),
            "return { version = \"1.1.0\" }\n"
        );
        assert_eq!(
            fs::read_to_string(bin.join("PandemoniumLoader/Scripts/core/version.lua")).unwrap(),
            "return \"1.1.0\"\n"
        );

        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert_eq!(manifest.files.len(), 4);
        for file in &manifest.files {
            let path = manifest::safe_join(&game.root, &file.path).unwrap();
            assert_eq!(
                crate::release::sha256_hex(&fs::read(&path).unwrap()),
                file.sha256,
                "manifest hash for {}",
                file.path
            );
        }

        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert_eq!(report.removed, 4);
        assert!(Manifest::load(&game.root).unwrap().is_none());
        assert!(!bin.join("version.dll").exists());
        assert!(!bin.join("PandemoniumLoader.dll").exists());
        assert!(!bin.join("PandemoniumLoader").exists());
        assert!(bin.join(GAME_EXE).is_file());
        assert!(game.root.join("Mods/MyMod/mod.json").is_file());
    }

    #[test]
    fn foreign_proxy_conflict_refuses_without_overwriting() {
        let temp = TempDir::new("foreign");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        let bin = game.root.join(PROJECT_DIR).join("Binaries/Win64");
        let foreign = b"foreign third-party proxy bytes";
        fs::write(bin.join("version.dll"), foreign).unwrap();
        let err = install_core(&loaded, &game, None, &mut |_, _| {}).unwrap_err();
        let text = err.to_string();
        assert!(text.contains("Foreign file conflict"), "{text}");
        assert!(text.contains("version.dll"), "{text}");
        assert_eq!(fs::read(bin.join("version.dll")).unwrap(), foreign);
        assert!(!bin.join("PandemoniumLoader.dll").exists());
        assert!(Manifest::load(&game.root).unwrap().is_none());
    }

    #[test]
    fn update_refuses_replaced_proxy_and_uninstall_preserves_modified_foreign_bytes() {
        let temp = TempDir::new("replaced");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();
        let bin = game.root.join(PROJECT_DIR).join("Binaries/Win64");
        let user_proxy = b"user replaced proxy after install";
        fs::write(bin.join("version.dll"), user_proxy).unwrap();

        // Update must not overwrite the user's replaced proxy.
        let mut updated = loaded.clone();
        updated.release.version = "1.3.0".into();
        let err = install_core(&updated, &game, None, &mut |_, _| {}).unwrap_err();
        assert!(err.to_string().contains("Foreign file conflict"), "{err}");
        assert_eq!(fs::read(bin.join("version.dll")).unwrap(), user_proxy);
        assert_eq!(Manifest::load(&game.root).unwrap().unwrap().loader_version, "1.2.3");

        // Uninstall preserves the modified/foreign file and removes the rest.
        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert_eq!(report.preserved, vec![format!("{PROJECT_DIR}/Binaries/Win64/version.dll")]);
        assert_eq!(fs::read(bin.join("version.dll")).unwrap(), user_proxy);
        assert!(!bin.join("PandemoniumLoader.dll").exists());
        assert!(!discovery::loader_dir(&game.root).exists());
    }

    #[test]
    fn uninstall_preserves_unrelated_native_files_and_round_trips_update() {
        let temp = TempDir::new("unrelated");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();
        let native = game.root.join("Mods/NativeFov");
        fs::create_dir_all(&native).unwrap();
        fs::write(native.join("version.dll"), b"original native fixture").unwrap();
        fs::write(native.join("Fov.ini"), b"effect=1").unwrap();
        let third_party = game.root.join(PROJECT_DIR).join("Binaries/Win64/third_party.dll");
        fs::write(&third_party, b"third party bytes").unwrap();
        let loader = discovery::loader_dir(&game.root);
        fs::create_dir_all(loader.join("config")).unwrap();
        fs::write(loader.join("config/state.json"), b"{\"nativeEnabled\":{\"NativeFov\":true}}").unwrap();

        // Updating to a new loader release keeps Mods/, native files, config and unrelated Win64 files.
        let mut updated = loaded.clone();
        updated.release.version = "1.3.0".into();
        let report = install_core(&updated, &game, None, &mut |_, _| {}).unwrap();
        assert_eq!(report.version, "1.3.0");
        assert_eq!(fs::read(native.join("version.dll")).unwrap(), b"original native fixture");
        assert_eq!(fs::read(native.join("Fov.ini")).unwrap(), b"effect=1");
        assert_eq!(fs::read(&third_party).unwrap(), b"third party bytes");
        assert!(fs::read_to_string(loader.join("config/state.json")).unwrap().contains("NativeFov"));

        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert!(report.preserved.is_empty());
        assert_eq!(fs::read(native.join("version.dll")).unwrap(), b"original native fixture");
        assert_eq!(fs::read(native.join("Fov.ini")).unwrap(), b"effect=1");
        assert_eq!(fs::read(&third_party).unwrap(), b"third party bytes");
    }

    #[test]
    fn failed_update_rolls_back_previous_owned_proxy_bytes() {
        let temp = TempDir::new("update-rollback");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();
        let bin = game.root.join(PROJECT_DIR).join("Binaries/Win64");
        let old_proxy = fs::read(bin.join("version.dll")).unwrap();
        // Make the zip extraction target impossible to replace.
        let main_lua = bin.join("PandemoniumLoader/Scripts/main.lua");
        fs::remove_file(&main_lua).unwrap();
        fs::create_dir_all(&main_lua).unwrap();
        let mut updated = loaded.clone();
        updated.release.version = "1.3.0".into();
        let err = install_core(&updated, &game, None, &mut |_, _| {}).unwrap_err();
        assert!(!err.to_string().is_empty());
        assert_eq!(fs::read(bin.join("version.dll")).unwrap(), old_proxy);
        let manifest = Manifest::load(&game.root).unwrap().unwrap();
        assert_eq!(manifest.loader_version, "1.2.3");
    }

    #[test]
    fn uninstall_preserves_modified_loader_file_and_reports_it() {
        let temp = TempDir::new("modified-loader");
        let game = fake_game(&temp);
        let dist = temp.0.join("dist");
        fs::create_dir_all(&dist).unwrap();
        fake_release(&dist);
        let loaded = crate::release::load_from_dir(&dist).unwrap();
        install_core(&loaded, &game, None, &mut |_, _| {}).unwrap();
        let bin = game.root.join(PROJECT_DIR).join("Binaries/Win64");
        let main_lua = bin.join("PandemoniumLoader/Scripts/main.lua");
        fs::write(&main_lua, b"-- user modified loader script\n").unwrap();
        let report = uninstall(&game, false, &mut |_, _| {}).unwrap();
        assert_eq!(report.preserved, vec![format!("{PROJECT_DIR}/Binaries/Win64/PandemoniumLoader/Scripts/main.lua")]);
        assert_eq!(fs::read(&main_lua).unwrap(), b"-- user modified loader script\n");
        assert!(!bin.join("PandemoniumLoader/Scripts/core/version.lua").exists());
        assert!(!bin.join("PandemoniumLoader/install.json").exists());
        assert!(!bin.join("version.dll").exists());
        assert!(!bin.join("PandemoniumLoader.dll").exists());
    }

    #[test]
    fn release_struct_is_well_formed() {
        // Keeps the helper honest if the schema grows.
        let release = Release {
            version: "1.0".into(),
            files: vec![ReleaseFile {
                name: "version.dll".into(),
                url: "version.dll".into(),
                sha256: sha256_hex(b"x"),
                dest: format!("{PROJECT_DIR}/Binaries/Win64/"),
                unzip: false,
                size: 1,
            }],
            api: None,
            game: None,
            notes: None,
        };
        assert_eq!(release.files[0].name, "version.dll");
        assert_eq!(APP_ID, "4150720");
    }
}
