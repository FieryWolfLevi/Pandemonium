//! Verified download staging into `<Win64>/PandemoniumLoader/update/pending/`.
//!
//! The shim never performs network work.  By the time it sees `pending.json`
//! every file has already been downloaded to a private temp directory, checked
//! against the manifest SHA-256, flushed to disk and atomically renamed into
//! place.  The shim re-hashes the published files before installing them.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::error::{Error, Result};
use crate::paths::Paths;
use crate::release::{Release, ReleaseFile};
use crate::settings::Channel;

/// `pending/pending.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingManifest {
    pub version: String,
    pub channel: Channel,
    pub created_at: u64,
    /// Every file was verified before this manifest was written.
    pub files: Vec<PendingFile>,
}

/// One staged file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingFile {
    /// File name below `pending/files/`.
    pub staged: String,
    /// Original asset name (for diagnostics).
    pub name: String,
    /// Game-root-relative destination directory, ending in `/`.
    pub dest: String,
    pub sha256: String,
    pub size: u64,
    #[serde(default)]
    pub unzip: bool,
}

/// Download every file with `fetch`, verify it and atomically publish
/// `pending/`.
///
/// `fetch` returns the raw asset bytes.  It is called one asset at a time so a
/// large DLL is never held alongside every other file.
pub fn stage<F>(paths: &Paths, release: &Release, mut fetch: F) -> Result<PendingManifest>
where
    F: FnMut(&ReleaseFile) -> Result<Vec<u8>>,
{
    release.validate()?;
    let loader_dir = paths.loader_dir();
    fs::create_dir_all(loader_dir)?;

    let temp = unique_temp_dir(loader_dir);
    let files_dir = temp.join("files");
    if let Err(error) = fs::create_dir_all(&files_dir) {
        let _ = fs::remove_dir_all(&temp);
        return Err(error.into());
    }

    let mut pending_files = Vec::with_capacity(release.files.len());
    for (index, file) in release.files.iter().enumerate() {
        let bytes = match fetch(file) {
            Ok(bytes) => bytes,
            Err(error) => {
                let _ = fs::remove_dir_all(&temp);
                return Err(error);
            }
        };
        if file.size > 0 && bytes.len() as u64 != file.size {
            let _ = fs::remove_dir_all(&temp);
            return Err(Error::new(format!(
                "{}: expected {} bytes, got {}",
                file.name,
                file.size,
                bytes.len()
            )));
        }
        let digest = sha256_hex(&bytes);
        if !digest.eq_ignore_ascii_case(&file.sha256) {
            let _ = fs::remove_dir_all(&temp);
            return Err(Error::new(format!(
                "{}: sha256 mismatch (expected {}, got {})",
                file.name, file.sha256, digest
            )));
        }

        let staged = staged_name(index, &file.name);
        if let Err(error) = write_synced(&files_dir.join(&staged), &bytes) {
            let _ = fs::remove_dir_all(&temp);
            return Err(error.into());
        }
        pending_files.push(PendingFile {
            staged,
            name: file.name.clone(),
            dest: file.dest.clone(),
            sha256: digest,
            size: bytes.len() as u64,
            unzip: file.unzip,
        });
    }

    let manifest = PendingManifest {
        version: release.version.clone(),
        channel: if release.channel.eq_ignore_ascii_case("beta") || release.is_prerelease() {
            Channel::Beta
        } else {
            Channel::Stable
        },
        created_at: now_unix(),
        files: pending_files,
    };
    let manifest_bytes = serde_json::to_vec_pretty(&manifest)
        .map_err(|error| Error::new(format!("serializing pending.json: {error}")))?;
    if let Err(error) = write_synced(&temp.join("pending.json"), &manifest_bytes) {
        let _ = fs::remove_dir_all(&temp);
        return Err(error.into());
    }

    // Make the staged data durable before the atomic publish rename, so a
    // power loss cannot leave a complete-looking `pending/` with unwritten
    // files.
    sync_directory(&files_dir)?;
    sync_directory(&temp)?;

    // Publish. The old pending directory is only removed after the new one is
    // complete, so a failed download leaves the previous staging untouched.
    let pending = paths.pending_dir();
    if let Some(parent) = pending.parent() {
        fs::create_dir_all(parent)?;
    }
    let _ = fs::remove_dir_all(&pending);
    if let Err(error) = fs::rename(&temp, &pending) {
        // Windows sometimes briefly keeps a handle; retry once.
        let _ = fs::remove_dir_all(&pending);
        if let Err(second) = fs::rename(&temp, &pending) {
            let _ = fs::remove_dir_all(&temp);
            return Err(Error::new(format!(
                "publishing {}: {error}; retry: {second}",
                pending.display()
            )));
        }
    }
    Ok(manifest)
}

fn write_synced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = fs::File::create(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

/// Flush a directory entry itself (the file name, not just its contents).
fn sync_directory(path: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        fs::File::open(path)?.sync_all()
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // Convert a plain path into a directory handle that FlushFileBuffers
        // accepts.
        const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
            .open(path)?;
        match file.sync_all() {
            Ok(()) => Ok(()),
            // Some filesystems do not support flushing a directory handle.
            Err(error) if error.raw_os_error() == Some(1) => Ok(()),
            Err(error) => Err(error),
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
        Ok(())
    }
}

fn unique_temp_dir(loader_dir: &Path) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    loader_dir.join(format!(".pending-{}-{nanos}", std::process::id()))
}

fn staged_name(index: usize, name: &str) -> String {
    let mut clean = String::with_capacity(name.len());
    for ch in name.chars().take(80) {
        if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_') {
            clean.push(ch);
        } else {
            clean.push('_');
        }
    }
    if clean.is_empty() {
        clean.push_str("asset");
    }
    format!("{index:02}-{clean}")
}

/// Hex SHA-256 of a byte slice.
pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::release::{GameCompat, ReleaseFile, GAME_APPID};

    fn temp_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "pndm-update-stage-{}-{tag}-{}",
            std::process::id(),
            now_unix()
        ));
        fs::create_dir_all(&root).unwrap();
        root
    }

    fn manifest(files: Vec<ReleaseFile>) -> Release {
        Release {
            version: "1.2.0".into(),
            channel: "stable".into(),
            api: "2.0.0".into(),
            game: Some(GameCompat {
                appid: Some(GAME_APPID),
                min_build: None,
            }),
            files,
            notes: "notes".into(),
        }
    }

    fn test_paths(root: &Path) -> Paths {
        Paths::new(
            root,
            root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader"),
        )
    }

    fn file(name: &str, bytes: &[u8]) -> ReleaseFile {
        ReleaseFile {
            name: name.into(),
            url: format!("https://github.com/x/y/{name}"),
            sha256: sha256_hex(bytes),
            size: bytes.len() as u64,
            dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/".into(),
            unzip: false,
        }
    }

    #[test]
    fn stages_verified_files_and_manifest() {
        let root = temp_root("ok");
        let paths = test_paths(&root);
        let dll = b"MZ fake loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", dll)]);

        let staged = stage(&paths, &release, |_| Ok(dll.to_vec())).expect("stage");
        assert_eq!(staged.version, "1.2.0");
        assert_eq!(staged.files.len(), 1);
        assert_eq!(staged.files[0].sha256, sha256_hex(dll));
        assert!(paths.pending_manifest().is_file());
        assert_eq!(
            fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
            dll
        );

        let on_disk: PendingManifest =
            serde_json::from_slice(&fs::read(paths.pending_manifest()).unwrap()).unwrap();
        assert_eq!(on_disk, staged);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rejects_bad_hash_without_touching_existing_pending() {
        let root = temp_root("hash");
        let paths = test_paths(&root);
        fs::create_dir_all(paths.pending_dir()).unwrap();
        fs::write(paths.pending_manifest(), b"old").unwrap();

        let good = b"good";
        let mut bad = file("PandemoniumLoader.dll", good);
        bad.sha256 = "0".repeat(64);
        let release = manifest(vec![bad]);
        let error = stage(&paths, &release, |_| Ok(good.to_vec())).unwrap_err();
        assert!(error.to_string().contains("sha256"));
        assert_eq!(fs::read(paths.pending_manifest()).unwrap(), b"old");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rejects_size_mismatch() {
        let root = temp_root("size");
        let paths = test_paths(&root);
        let bytes = b"abc";
        let mut item = file("PandemoniumLoader.dll", bytes);
        item.size = 99;
        let error = stage(&paths, &manifest(vec![item]), |_| Ok(bytes.to_vec())).unwrap_err();
        assert!(error.to_string().contains("expected 99 bytes"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rejects_unsafe_destination_before_download() {
        let root = temp_root("unsafe");
        let paths = test_paths(&root);
        let bytes = b"x";
        let mut item = file("x.dll", bytes);
        item.dest = "../../Windows/".into();
        let error = stage(&paths, &manifest(vec![item]), |_| {
            panic!("must not download an unsafe manifest")
        })
        .unwrap_err();
        assert!(error.to_string().contains("unsafe destination"));
        assert!(!paths.pending_dir().exists());
        fs::remove_dir_all(root).unwrap();
    }
}
