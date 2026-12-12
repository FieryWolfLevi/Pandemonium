//! The install manifest at `<Win64>/PandemoniumLoader/install.json`.
//!
//! The manifest is the single source of truth for uninstall: only files listed
//! here are removed, and only the recorded DLL override is reverted.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::{Context, Error, Result};
use crate::release::safe_rel_path;

pub const MANIFEST_REL: &str =
    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/install.json";
pub const MANIFEST_SCHEMA: u32 = 1;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Manifest {
    #[serde(default = "default_schema")]
    pub schema: u32,
    #[serde(default)]
    pub installer_version: String,
    #[serde(default)]
    pub loader_version: String,
    #[serde(default)]
    pub installed_at: u64,
    #[serde(default)]
    pub game_build_id: Option<String>,
    #[serde(default)]
    pub files: Vec<ManifestFile>,
    #[serde(default)]
    pub registry: Option<RegistryRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ManifestFile {
    /// Relative to the game root, with forward slashes.
    pub path: String,
    pub sha256: String,
    #[serde(default)]
    pub size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegistryRecord {
    /// Usually `compatdata/4150720/pfx/user.reg`, relative to `steamapps`.
    pub file: String,
    pub section: String,
    pub name: String,
    pub value: String,
    #[serde(default)]
    pub previous: Option<String>,
}

fn default_schema() -> u32 {
    MANIFEST_SCHEMA
}

impl Manifest {
    pub fn path(game_root: &Path) -> PathBuf {
        crate::discovery::loader_manifest(game_root)
    }

    pub fn load(game_root: &Path) -> Result<Option<Manifest>> {
        Self::load_inner(game_root, false)
    }

    /// Like [`Manifest::load`], but quarantines a corrupt manifest instead of
    /// silently ignoring it. Used by install so a broken file can never be
    /// mistaken for "no previous install" while still leaving the old data
    /// recoverable next to it.
    pub fn load_for_install(game_root: &Path) -> Result<Option<Manifest>> {
        Self::load_inner(game_root, true)
    }

    fn load_inner(game_root: &Path, quarantine_corrupt: bool) -> Result<Option<Manifest>> {
        let path = Self::path(game_root);
        if !path.is_file() {
            return Ok(None);
        }
        let bytes =
            std::fs::read(&path).context(|| format!("Could not read {}", path.display()))?;
        let manifest: Manifest = match serde_json::from_slice(&bytes) {
            Ok(manifest) => manifest,
            Err(err) if quarantine_corrupt => {
                let corrupt = corrupt_path(&path);
                std::fs::rename(&path, &corrupt).context(|| {
                    format!(
                        "{} is not valid JSON ({}); could not move it to {}",
                        path.display(),
                        err,
                        corrupt.display()
                    )
                })?;
                eprintln!(
                    "warning: {} was corrupt ({}); moved it to {}",
                    path.display(),
                    err,
                    corrupt.display()
                );
                return Ok(None);
            }
            Err(err) => {
                return Err(Error::new(format!(
                    "{} is not valid JSON: {err}",
                    path.display()
                )));
            }
        };
        if manifest.schema > MANIFEST_SCHEMA {
            return Err(Error::new(format!(
                "{} was written by a newer installer (schema {}). Please update the installer.",
                path.display(),
                manifest.schema
            )));
        }
        Ok(Some(manifest))
    }

    pub fn save(&self, game_root: &Path) -> Result<()> {
        let path = Self::path(game_root);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .context(|| format!("Could not create {}", parent.display()))?;
        }
        let mut json = serde_json::to_vec_pretty(self)
            .context(|| "Could not serialise the install manifest".to_owned())?;
        json.push(b'\n');
        atomic_write(&path, &json)
    }
}

fn corrupt_path(manifest: &Path) -> PathBuf {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    for attempt in 0..1000 {
        let name = if attempt == 0 {
            format!("install.json.corrupt-{stamp}")
        } else {
            format!("install.json.corrupt-{stamp}-{attempt}")
        };
        let candidate = manifest.with_file_name(name);
        if !candidate.exists() {
            return candidate;
        }
    }
    manifest.with_file_name(format!(
        "install.json.corrupt-{stamp}-{}",
        std::process::id()
    ))
}

pub fn safe_join(game_root: &Path, relative: &str) -> Result<PathBuf> {
    let rel = safe_rel_path(relative)?;
    let joined = game_root.join(rel);
    if !joined.starts_with(game_root) {
        return Err(Error::new(format!(
            "Refusing to touch a path outside the game folder: {relative}"
        )));
    }
    Ok(joined)
}

pub fn atomic_write(dest: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;

    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)
            .context(|| format!("Could not create {}", parent.display()))?;
    }
    let file_name = dest
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "file".to_owned());
    let tmp = dest.with_file_name(format!(".{file_name}.pandemonium-tmp"));
    if tmp.exists() {
        let _ = std::fs::remove_file(&tmp);
    }

    let mut file = std::fs::File::create(&tmp)
        .context(|| format!("Could not create {}", tmp.display()))?;
    file.write_all(bytes)
        .context(|| format!("Could not write {}", tmp.display()))?;
    file.sync_all()
        .context(|| format!("Could not flush {}", tmp.display()))?;
    drop(file);

    if let Err(err) = replace_file(&tmp, dest) {
        let _ = std::fs::remove_file(&tmp);
        return Err(Error::new(format!(
            "Could not move the downloaded file into {}: {err}",
            dest.display()
        )));
    }
    Ok(())
}

#[cfg(unix)]
fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    // POSIX rename replaces the destination atomically.
    std::fs::rename(from, to)
}

#[cfg(windows)]
fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
    };

    fn wide(path: &Path) -> Vec<u16> {
        path.as_os_str().encode_wide().chain(Some(0)).collect()
    }

    let from = wide(from);
    let to = wide(to);
    let result = unsafe {
        MoveFileExW(
            from.as_ptr(),
            to.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if result == 0 {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(not(any(unix, windows)))]
fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    if to.exists() {
        std::fs::remove_file(to)?;
    }
    std::fs::rename(from, to)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(label: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "pndm-manifest-{label}-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn round_trips() {
        let root = temp_dir("roundtrip");
        let manifest = Manifest {
            schema: MANIFEST_SCHEMA,
            installer_version: "0.1.0".into(),
            loader_version: "0.2.0".into(),
            installed_at: 123,
            game_build_id: Some("42".into()),
            files: vec![ManifestFile {
                path: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll".into(),
                sha256: "a".repeat(64),
                size: 3,
            }],
            registry: Some(RegistryRecord {
                file: "compatdata/4150720/pfx/user.reg".into(),
                section: "Software\\\\Wine\\\\DllOverrides".into(),
                name: "version".into(),
                value: "native,builtin".into(),
                previous: None,
            }),
        };
        manifest.save(&root).unwrap();
        let loaded = Manifest::load(&root).unwrap().unwrap();
        assert_eq!(loaded.loader_version, "0.2.0");
        assert_eq!(loaded.files.len(), 1);
        assert_eq!(loaded.registry.unwrap().name, "version");
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn safe_join_blocks_traversal() {
        let root = temp_dir("safejoin");
        assert!(safe_join(&root, "Mods/x").is_ok());
        assert!(safe_join(&root, "../../etc/passwd").is_err());
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn atomic_write_replaces_without_leaving_a_temp_file() {
        let root = temp_dir("atomic");
        let path = root.join("file.bin");
        atomic_write(&path, b"first").unwrap();
        atomic_write(&path, b"second").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"second");
        assert!(!root.join(".file.bin.pandemonium-tmp").exists());
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn install_load_quarantines_a_corrupt_manifest() {
        let root = temp_dir("corrupt");
        let path = Manifest::path(&root);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"{ not json").unwrap();
        assert!(Manifest::load_for_install(&root).unwrap().is_none());
        assert!(!path.exists());
        let quarantined = std::fs::read_dir(path.parent().unwrap())
            .unwrap()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .find(|name| name.starts_with("install.json.corrupt-"))
            .expect("corrupt manifest should be kept");
        assert!(quarantined.starts_with("install.json.corrupt-"));
        std::fs::remove_dir_all(root).ok();
    }
}
