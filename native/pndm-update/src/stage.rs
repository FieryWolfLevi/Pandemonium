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
use crate::release::{
    is_allowed_destination, is_safe_component, is_safe_relative_dir, is_sha256,
    parse_version, Release, ReleaseFile,
};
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
pub fn stage<F>(paths: &Paths, release: &Release, fetch: F) -> Result<PendingManifest>
where
    F: FnMut(&ReleaseFile) -> Result<Vec<u8>>,
{
    stage_with_writer(paths, release, fetch, write_synced)
}

fn stage_with_writer<F, W>(
    paths: &Paths,
    release: &Release,
    mut fetch: F,
    write: W,
) -> Result<PendingManifest>
where
    F: FnMut(&ReleaseFile) -> Result<Vec<u8>>,
    W: Fn(&Path, &Path, &[u8]) -> Result<()>,
{
    release.validate()?;
    let loader_dir = paths.loader_dir();
    fs::create_dir_all(loader_dir)
        .map_err(|error| stage_io("create loader directory", ".", &error))?;

    let pending = paths.pending_dir();
    let update_dir = pending.parent().unwrap_or(loader_dir);
    fs::create_dir_all(update_dir)
        .map_err(|error| stage_io("create update directory", "update", &error))?;
    cleanup_stale_staging_dirs(paths, loader_dir, update_dir);

    // The temporary directory is created with `create_dir` so an existing
    // file or directory with the same name is never adopted/deleted.  An RAII
    // guard removes it on every return and unwind path until it is published.
    let mut temp = OwnedTempDir::create(update_dir, ".pending")
        .map_err(|error| stage_io("create staging directory", "update", &error))?;
    let files_dir = temp.path().join("files");
    fs::create_dir_all(&files_dir).map_err(|error| {
        stage_io(
            "create staging files directory",
            &relative_path(loader_dir, &files_dir),
            &error,
        )
    })?;

    // A previous process may have exited between the two publish renames.
    // Only reuse bytes for a freshly authenticated release. Never promote a
    // directory discovered on disk, or trust its destinations or manifest.
    let interrupted = update_dir.join(BACKUP);
    let recover = !pending.try_exists().unwrap_or(true)
        && plain_directory(&interrupted)
        && plain_directory(&interrupted.join("files"));
    let mut pending_files = Vec::with_capacity(release.files.len());
    for (index, file) in release.files.iter().enumerate() {
        let staged = staged_name(index, &file.name);
        let cached = interrupted.join("files").join(&staged);
        let bytes = if recover
            && file.size > 0
            && fs::symlink_metadata(&cached).is_ok_and(|m| plain_file(&m) && m.len() == file.size)
        {
            fs::read(&cached)
                .ok()
                .filter(|data| sha256_hex(data).eq_ignore_ascii_case(&file.sha256))
        } else {
            None
        };
        let bytes = match bytes {
            Some(data) => data,
            None => fetch(file)?,
        };
        if file.size > 0 && bytes.len() as u64 != file.size {
            return Err(Error::new(format!(
                "{}: expected {} bytes, got {}",
                file.name,
                file.size,
                bytes.len()
            )));
        }
        let digest = sha256_hex(&bytes);
        if !digest.eq_ignore_ascii_case(&file.sha256) {
            return Err(Error::new(format!(
                "{}: sha256 mismatch (expected {}, got {})",
                file.name, file.sha256, digest
            )));
        }

        write(loader_dir, &files_dir.join(&staged), &bytes)?;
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
    write(
        loader_dir,
        &temp.path().join("pending.json"),
        &manifest_bytes,
    )?;
    // The ownership marker is only needed while a staging tree is incomplete
    // or unpublished. Remove it before the durable sync/publish so published
    // pending trees keep exactly `pending.json` and `files/`.
    remove_owner_marker(loader_dir, temp.path())?;

    // Make the staged data durable before the atomic publish rename, so a
    // power loss cannot leave a complete-looking `pending/` with unwritten
    // files. On Windows regular files are flushed above and the publish
    // rename uses MOVEFILE_WRITE_THROUGH; Windows has no portable directory
    // FlushFileBuffers operation (see `sync_directory`).
    sync_directory(loader_dir, &files_dir)?;
    sync_directory(loader_dir, temp.path())?;

    let recovered = recover.then_some(interrupted.as_path());
    publish_staged(
        paths,
        loader_dir,
        &mut temp,
        rename_durable,
        sync_directory,
        remove_path,
        recovered,
    )?;
    Ok(manifest)
}

/// Stage one file: keep creation, writes and the regular-file flush distinct
/// so a failure can name the exact operation, relative path and OS error.
fn write_synced(loader_dir: &Path, path: &Path, bytes: &[u8]) -> Result<()> {
    write_file(loader_dir, path, |f| f.write_all(bytes), |f| f.sync_all())
}

fn write_file(
    loader_dir: &Path,
    path: &Path,
    write: impl FnOnce(&mut fs::File) -> io::Result<()>,
    flush: impl FnOnce(&fs::File) -> io::Result<()>,
) -> Result<()> {
    let relative = relative_path(loader_dir, path);
    let mut file = fs::File::create(path)
        .map_err(|error| stage_io("create staging file", &relative, &error))?;
    write(&mut file).map_err(|error| stage_io("write staging file", &relative, &error))?;
    flush(&file).map_err(|error| stage_io("flush staging file", &relative, &error))?;
    Ok(())
}

/// Flush a directory entry itself (the file name, not just its contents).
///
/// Unix exposes directory fsync through `sync_all`. Windows does not:
/// `FlushFileBuffers` requires a regular file/volume handle and fails with
/// `ERROR_ACCESS_DENIED` (os error 5) for a directory handle even when opened
/// with `FILE_FLAG_BACKUP_SEMANTICS`. On Windows we request best-effort
/// write-through via `MOVEFILE_WRITE_THROUGH` on the publish rename in
/// `rename_durable`; regular staged files are still flushed with `sync_all`.
fn sync_directory(loader_dir: &Path, path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        let relative = relative_path(loader_dir, path);
        let directory = fs::File::open(path)
            .map_err(|error| stage_io("open directory for sync", &relative, &error))?;
        directory
            .sync_all()
            .map_err(|error| stage_io("flush directory", &relative, &error))?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let _ = (loader_dir, path);
        Ok(())
    }
}

/// Publish `temp` as `pending`, preserving an existing candidate until the new
/// one is in place. The rename function is injectable so tests can exercise
/// each failure point of the two-step swap on every platform.
fn publish_staged(
    paths: &Paths,
    loader_dir: &Path,
    temp: &mut OwnedTempDir,
    rename: impl Fn(&Path, &Path) -> io::Result<()>,
    sync: impl Fn(&Path, &Path) -> Result<()>,
    remove: impl Fn(&Path) -> io::Result<()>,
    recovered: Option<&Path>,
) -> Result<()> {
    let pending = paths.pending_dir();
    let pending_rel = relative_path(loader_dir, &pending);
    let parent = pending.parent().unwrap_or(loader_dir);
    // Defensive for direct publish callers/tests that construct a temp tree
    // without going through stage(): never publish the ownership marker.
    remove_owner_marker(loader_dir, temp.path())?;
    fs::create_dir_all(parent).map_err(|error| {
        stage_io(
            "create update directory",
            &relative_path(loader_dir, parent),
            &error,
        )
    })?;

    let mut backup: Option<PathBuf> = None;
    match fs::symlink_metadata(&pending) {
        Ok(metadata) if plain_directory_metadata(&metadata) => {
            let previous = parent.join(BACKUP);
            match fs::symlink_metadata(&previous) {
                Ok(_) => {
                    return Err(Error::new("update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"));
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(stage_io("inspect backup", BACKUP, &error));
                }
            }
            rename(&pending, &previous)
                .map_err(|error| stage_io("rename previous staged update", &pending_rel, &error))?;
            if let Err(error) = sync(loader_dir, parent) {
                return Err(restore(
                    error.to_string(),
                    &previous,
                    &pending,
                    &rename,
                    || sync(loader_dir, parent),
                ));
            }
            backup = Some(previous);
        }
        Ok(_) => return Err(Error::new("update/pending is not a directory")),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(stage_io(
                "inspect previous staged update",
                &pending_rel,
                &error,
            ));
        }
    }

    if let Err(error) = rename(temp.path(), &pending) {
        let detail = stage_io("publish staged update", &pending_rel, &error).to_string();
        if let Some(previous) = backup.as_ref() {
            return Err(restore(detail, previous, &pending, &rename, || {
                sync(loader_dir, parent)
            }));
        }
        return Err(Error::new(detail));
    }

    // On Unix the parent directory entry must be synced after the rename. If
    // that fails, put the previous candidate back rather than reporting the
    // new candidate as successfully published. On Windows this is a no-op
    // because the rename itself used MOVEFILE_WRITE_THROUGH.
    if let Err(error) = sync(loader_dir, parent) {
        let return_path = temp.path().to_path_buf();
        if let Err(revert) = rename(&pending, &return_path) {
            // The shim will see the fully verified candidate. Do not report
            // failure and encourage another install over a published update.
            temp.disarm();
            crate::log(
                paths,
                "warn",
                &format!(
                    "{}; update remains staged; reverting new staged update failed: {}",
                    error,
                    stage_io("revert staged update", &pending_rel, &revert)
                ),
            );
            return Ok(());
        }
        if let Some(previous) = backup.as_ref() {
            return Err(restore(
                error.to_string(),
                previous,
                &pending,
                &rename,
                || sync(loader_dir, parent),
            ));
        }
        sync(loader_dir, parent)?;
        return Err(error);
    }

    temp.disarm();
    let mut consumed = Vec::new();
    if let Some(previous) = backup {
        consumed.push((previous, "remove previous staged update backup"));
    }
    if let Some(recovered) = recovered {
        consumed.push((
            recovered.to_path_buf(),
            "remove consumed staged update backup",
        ));
    }
    for (path, operation) in consumed {
        let relative = relative_path(loader_dir, &path);
        // Only remove a backup that is positively proven to be a complete
        // updater-owned staged update. Unknown, partial or mixed trees are
        // preserved for manual recovery instead of being deleted.
        if !owned_staged_backup(&path) {
            crate::log(
                paths,
                "warn",
                &format!(
                    "preserved unverified staged update backup {relative}; inspect or quarantine it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
            );
            continue;
        }
        if let Err(error) = remove(&path) {
            crate::log(
                paths,
                "warn",
                &stage_io(operation, &relative, &error).to_string(),
            );
        }
    }
    Ok(())
}

const BACKUP: &str = ".pending-old";
const OWNER_MARKER: &str = ".pending-owner";
const OWNER_MARKER_TEXT: &str = "pandemonium-updater-staging-v1\n";

fn is_reparse_point(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
    }
    #[cfg(not(windows))]
    {
        let _ = metadata;
        false
    }
}

fn plain_file(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_file() && !is_reparse_point(metadata)
}

fn plain_directory_metadata(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_dir() && !is_reparse_point(metadata)
}

fn plain_directory(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| plain_directory_metadata(&metadata))
}

/// Remove the allocator's ownership marker before a staging tree is synced
/// and published. A missing marker is fine (legacy trees and direct publish
/// tests); any unexpected entry type is refused rather than followed.
fn remove_owner_marker(loader_dir: &Path, dir: &Path) -> Result<()> {
    let marker = dir.join(OWNER_MARKER);
    match fs::symlink_metadata(&marker) {
        Ok(metadata) if plain_file(&metadata) => {
            fs::remove_file(&marker).map_err(|error| {
                stage_io(
                    "remove staging ownership marker",
                    &relative_path(loader_dir, &marker),
                    &error,
                )
            })
        }
        Ok(_) => Err(Error::new(format!(
            "staging ownership marker {} is not a regular file",
            relative_path(loader_dir, &marker)
        ))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(stage_io(
            "inspect staging ownership marker",
            &relative_path(loader_dir, &marker),
            &error,
        )),
    }
}

/// Positive ownership evidence for a `.pending-old` backup: it must be exactly
/// an updater-written staged tree with a valid manifest, expected staged file
/// names, safe allowlisted destinations and regular files whose sizes and
/// SHA-256 digests match the manifest. Unknown, partial or mixed trees fail
/// this check and must be preserved.
fn owned_staged_backup(path: &Path) -> bool {
    let manifest_path = path.join("pending.json");
    if !plain_directory(path) || !plain_directory(&path.join("files")) {
        return false;
    }
    if !fs::symlink_metadata(&manifest_path).is_ok_and(|metadata| plain_file(&metadata)) {
        return false;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return false;
    };
    let mut top_level = Vec::new();
    for entry in entries {
        let Ok(entry) = entry else {
            return false;
        };
        let Ok(name) = entry.file_name().into_string() else {
            return false;
        };
        top_level.push(name);
    }
    top_level.sort();
    if top_level != ["files".to_string(), "pending.json".to_string()] {
        return false;
    }
    verified_staged_contents(path)
}

/// Validate the manifest and every staged file of a complete staged tree.
/// The caller must already have checked the top-level entries and directory
/// types with `symlink_metadata`.
fn verified_staged_contents(path: &Path) -> bool {
    let manifest_path = path.join("pending.json");
    let Ok(bytes) = fs::read(&manifest_path) else {
        return false;
    };
    let Ok(manifest) = serde_json::from_slice::<PendingManifest>(&bytes) else {
        return false;
    };
    if manifest.files.is_empty() || parse_version(&manifest.version).is_err() {
        return false;
    }
    let files_dir = path.join("files");
    let Ok(entries) = fs::read_dir(&files_dir) else {
        return false;
    };
    let mut on_disk = Vec::new();
    for entry in entries {
        let Ok(entry) = entry else {
            return false;
        };
        let Ok(name) = entry.file_name().into_string() else {
            return false;
        };
        on_disk.push(name);
    }
    if on_disk.len() != manifest.files.len() {
        return false;
    }
    let mut expected = std::collections::BTreeMap::new();
    for (index, entry) in manifest.files.iter().enumerate() {
        if entry.staged != staged_name(index, &entry.name)
            || !is_safe_component(&entry.name)
            || !is_safe_relative_dir(&entry.dest)
            || !is_allowed_destination(&entry.dest, &entry.name, entry.unzip)
            || !is_sha256(&entry.sha256)
        {
            return false;
        }
        if expected.insert(entry.staged.as_str(), entry).is_some() {
            return false;
        }
    }
    if on_disk.iter().any(|name| !expected.contains_key(name.as_str())) {
        return false;
    }
    for (staged, entry) in expected {
        let file_path = files_dir.join(staged);
        let Ok(metadata) = fs::symlink_metadata(&file_path) else {
            return false;
        };
        if !plain_file(&metadata) || metadata.len() != entry.size {
            return false;
        }
        let Ok(data) = fs::read(&file_path) else {
            return false;
        };
        if data.len() as u64 != entry.size
            || !sha256_hex(&data).eq_ignore_ascii_case(&entry.sha256)
        {
            return false;
        }
    }
    true
}

fn is_staged_file_name(name: &str) -> bool {
    let Some((prefix, suffix)) = name.split_once('-') else {
        return false;
    };
    if prefix.len() < 2 || !prefix.bytes().all(|byte| byte.is_ascii_digit()) {
        return false;
    }
    let Ok(index) = prefix.parse::<usize>() else {
        return false;
    };
    if format!("{index:02}") != prefix {
        return false;
    }
    !suffix.is_empty()
        && suffix.len() <= 80
        && suffix
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_'))
}

/// A partial allocator-owned staging tree has no complete manifest yet, so
/// only its marker and the shape of `files/` prove that it is still staging
/// data. Anything unexpected (extra entries, directories, links or non-staged
/// names) keeps the tree for manual recovery instead.
fn partial_staged_files_valid(files_dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(files_dir) else {
        return false;
    };
    for entry in entries {
        let Ok(entry) = entry else {
            return false;
        };
        let Ok(name) = entry.file_name().into_string() else {
            return false;
        };
        if !is_staged_file_name(&name) {
            return false;
        }
        let Ok(metadata) = fs::symlink_metadata(entry.path()) else {
            return false;
        };
        if !plain_file(&metadata) {
            return false;
        }
    }
    true
}

/// Positive ownership evidence for a crash-leftover staging temp tree.
///
/// A complete tree (valid manifest plus exact verified files) proves ownership
/// even for legacy H20 trees written before the marker existed. A partial tree
/// is removed only when the allocator-created ownership marker is valid and
/// `files/`, if present, contains only regular staged file names. Invalid
/// markers and any unowned top-level or `files/` extras preserve the tree.
fn owned_staging_temp(path: &Path) -> bool {
    if !plain_directory(path) {
        return false;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return false;
    };
    for entry in entries {
        let Ok(entry) = entry else {
            return false;
        };
        let Ok(name) = entry.file_name().into_string() else {
            return false;
        };
        if name != OWNER_MARKER && name != "files" && name != "pending.json" {
            return false;
        }
    }
    let marker_path = path.join(OWNER_MARKER);
    let marker_present = match fs::symlink_metadata(&marker_path) {
        Ok(metadata) if plain_file(&metadata) => match fs::read(&marker_path) {
            Ok(bytes) if bytes == OWNER_MARKER_TEXT.as_bytes() => true,
            _ => return false,
        },
        Ok(_) => return false,
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(_) => return false,
    };
    let files_path = path.join("files");
    let has_files = match fs::symlink_metadata(&files_path) {
        Ok(metadata) if plain_directory_metadata(&metadata) => true,
        Ok(_) => return false,
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(_) => return false,
    };
    let manifest_path = path.join("pending.json");
    let has_manifest = match fs::symlink_metadata(&manifest_path) {
        Ok(metadata) if plain_file(&metadata) => true,
        Ok(_) => return false,
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(_) => return false,
    };
    if has_manifest {
        if has_files && verified_staged_contents(path) {
            return true;
        }
        return marker_present && has_files && partial_staged_files_valid(&files_path);
    }
    if !marker_present {
        return false;
    }
    !has_files || partial_staged_files_valid(&files_path)
}

fn canonical_decimal(part: &str) -> bool {
    !part.is_empty()
        && part.bytes().all(|byte| byte.is_ascii_digit())
        && (part == "0" || !part.starts_with('0'))
}

/// Parse `.pending-<pid>-<nanos>-<n>` in the exact canonical decimal shape
/// allocated by `OwnedTempDir`: nonzero PID, canonical decimal nanoseconds
/// and attempt `0..128` with no leading zero padding. Out-of-range, padded,
/// malformed or unrelated names return `None` and are never deleted.
fn temp_dir_pid(name: &str) -> Option<u32> {
    let rest = name.strip_prefix(".pending-")?;
    let mut parts = rest.split('-');
    let pid = parts.next()?;
    let nanos = parts.next()?;
    let attempt = parts.next()?;
    if parts.next().is_some()
        || !canonical_decimal(pid)
        || !canonical_decimal(nanos)
        || !canonical_decimal(attempt)
    {
        return None;
    }
    let pid = pid.parse::<u32>().ok()?;
    if pid == 0 {
        return None;
    }
    nanos.parse::<u128>().ok()?;
    let attempt = attempt.parse::<u32>().ok()?;
    if attempt >= 128 {
        return None;
    }
    Some(pid)
}

/// Lenient numeric shape used only to decide whether a preserved dead-process
/// `.pending-...` leftover deserves manual-recovery guidance in the log.
fn loose_temp_pid(name: &str) -> Option<u32> {
    let rest = name.strip_prefix(".pending-")?;
    let mut parts = rest.split('-');
    let pid = parts.next()?;
    let nanos = parts.next()?;
    let attempt = parts.next()?;
    if parts.next().is_some()
        || [pid, nanos, attempt]
            .iter()
            .any(|part| part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()))
    {
        return None;
    }
    nanos.parse::<u128>().ok()?;
    attempt.parse::<u128>().ok()?;
    let pid = pid.parse::<u32>().ok()?;
    if pid == 0 {
        return None;
    }
    Some(pid)
}

/// `Some(true)` if the process is alive, `Some(false)` if it is definitely
/// gone, and `None` when liveness cannot be determined safely. Cleanup only
/// removes temp trees for `Some(false)`.
#[cfg(target_os = "linux")]
fn process_is_alive(pid: u32) -> Option<bool> {
    if pid == 0 {
        return Some(false);
    }
    if !Path::new("/proc").is_dir() {
        return None;
    }
    Path::new(&format!("/proc/{pid}")).try_exists().ok()
}

#[cfg(all(unix, not(target_os = "linux")))]
fn process_is_alive(_pid: u32) -> Option<bool> {
    None
}

#[cfg(windows)]
fn process_is_alive(pid: u32) -> Option<bool> {
    use windows_sys::Win32::Foundation::{
        CloseHandle, GetLastError, ERROR_ACCESS_DENIED, ERROR_INVALID_PARAMETER,
    };
    use windows_sys::Win32::System::Threading::{
        OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };
    if pid == 0 {
        return Some(false);
    }
    // SAFETY: OpenProcess takes no pointers; a returned handle is closed below.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        // SAFETY: GetLastError only reads the calling thread's last error.
        let error = unsafe { GetLastError() };
        return match error {
            ERROR_INVALID_PARAMETER => Some(false),
            ERROR_ACCESS_DENIED => Some(true),
            _ => None,
        };
    }
    // SAFETY: handle is a live handle returned by OpenProcess.
    unsafe { CloseHandle(handle) };
    Some(true)
}

#[cfg(not(any(unix, windows)))]
fn process_is_alive(_pid: u32) -> Option<bool> {
    None
}

/// Clean crash-leftover `.pending-<pid>-<nanos>-<n>` temp trees. Only
/// canonical allocator names whose process is definitely gone and whose tree
/// has positive ownership evidence are removed; live/unknown-process trees,
/// out-of-range or padded names, plain files, links/reparse points and
/// ambiguous legacy contents are preserved.
fn cleanup_stale_staging_dirs(paths: &Paths, loader_dir: &Path, update_dir: &Path) {
    let Ok(entries) = fs::read_dir(update_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        let canonical_pid = temp_dir_pid(name);
        let Some(pid) = canonical_pid.or_else(|| loose_temp_pid(name)) else {
            continue;
        };
        if process_is_alive(pid) != Some(false) {
            continue;
        }
        let path = entry.path();
        let relative = relative_path(loader_dir, &path);
        if canonical_pid.is_none() || !plain_directory(&path) || !owned_staging_temp(&path) {
            crate::log(
                paths,
                "warn",
                &format!(
                    "preserved unverified stale staging directory {relative}; inspect or quarantine it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
            );
            continue;
        }
        if let Err(error) = fs::remove_dir_all(&path) {
            crate::log(
                paths,
                "warn",
                &stage_io("remove stale staging directory", &relative, &error).to_string(),
            );
        }
    }
}

fn restore(
    mut detail: String,
    previous: &Path,
    pending: &Path,
    rename: impl Fn(&Path, &Path) -> io::Result<()>,
    sync: impl FnOnce() -> Result<()>,
) -> Error {
    match rename(previous, pending) {
        Ok(()) => {
            detail.push_str("; previous staged update restored");
            if let Err(error) = sync() {
                detail.push_str(&format!("; restore sync failed: {error}"));
            }
        }
        Err(error) => detail.push_str(&format!(
            "; restoring previous staged update failed: {}; backup retained at update/{BACKUP}",
            stage_io("restore previous staged update", "update/pending", &error)
        )),
    }
    Error::new(detail)
}

/// Rename a staged directory. On Windows `std::fs::rename` does not request
/// write-through durability, so call `MoveFileExW(MOVEFILE_WRITE_THROUGH)`.
#[cfg(windows)]
fn rename_durable(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_WRITE_THROUGH};

    let from_wide: Vec<u16> = from
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let to_wide: Vec<u16> = to
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    // SAFETY: both pointers are NUL-terminated UTF-16 buffers that outlive the
    // call; MoveFileExW does not retain them.
    let result =
        unsafe { MoveFileExW(from_wide.as_ptr(), to_wide.as_ptr(), MOVEFILE_WRITE_THROUGH) };
    if result == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(not(windows))]
fn rename_durable(from: &Path, to: &Path) -> io::Result<()> {
    fs::rename(from, to)
}

fn remove_path(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// Path relative to the loader directory for diagnostics; never include the
/// absolute user/game path.
fn relative_path(loader_dir: &Path, path: &Path) -> String {
    let relative = path.strip_prefix(loader_dir).unwrap_or(path);
    let text = relative.to_string_lossy().replace('\\', "/");
    if text.is_empty() {
        ".".to_string()
    } else {
        text
    }
}

fn stage_io(operation: &str, relative: &str, error: &io::Error) -> Error {
    Error::new(format!("{operation} {relative}: {error}"))
}

struct OwnedTempDir {
    path: PathBuf,
    remove_on_drop: bool,
}

impl OwnedTempDir {
    fn create(parent: &Path, prefix: &str) -> io::Result<Self> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let pid = std::process::id();
        for attempt in 0..128u32 {
            let name = format!("{prefix}-{pid}-{nanos}-{attempt}");
            let candidate = parent.join(&name);
            match fs::create_dir(&candidate) {
                Ok(()) => {
                    // The allocator-owned marker lets a later launch safely
                    // identify and clean partial dead trees that never reached
                    // a complete manifest. It is removed before publishing.
                    let marker = candidate.join(OWNER_MARKER);
                    let marker_result: io::Result<()> = (|| {
                        let mut file = fs::OpenOptions::new()
                            .write(true)
                            .create_new(true)
                            .open(&marker)?;
                        file.write_all(OWNER_MARKER_TEXT.as_bytes())?;
                        file.sync_all()
                    })();
                    if let Err(error) = marker_result {
                        let _ = fs::remove_dir_all(&candidate);
                        return Err(error);
                    }
                    return Ok(Self {
                        path: candidate,
                        remove_on_drop: true,
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "cannot allocate a unique staging directory",
        ))
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn disarm(&mut self) {
        self.remove_on_drop = false;
    }
}

impl Drop for OwnedTempDir {
    fn drop(&mut self) {
        if self.remove_on_drop {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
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
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|duration| duration.as_nanos())
                .unwrap_or(0)
        ));
        fs::create_dir_all(&root).unwrap();
        root
    }

    fn update_entries(paths: &Paths) -> Vec<String> {
        let pending = paths.pending_dir();
        let Some(update) = pending.parent() else {
            return Vec::new();
        };
        let Ok(entries) = fs::read_dir(update) else {
            return Vec::new();
        };
        let mut names: Vec<String> = entries
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().to_string())
            .filter(|name| name.starts_with(".pending"))
            .collect();
        names.sort();
        names
    }

    fn seed_previous(paths: &Paths) {
        let payload = b"old-payload";
        let release = manifest(vec![file("PandemoniumLoader.dll", payload)]);
        stage(paths, &release, |_| Ok(payload.to_vec())).unwrap();
    }

    fn seed_owned_backup(paths: &Paths, payload: &[u8]) -> PathBuf {
        let update = paths.loader_dir().join("update");
        let old = update.join(BACKUP);
        let release = manifest(vec![file("PandemoniumLoader.dll", payload)]);
        stage(paths, &release, |_| Ok(payload.to_vec())).unwrap();
        fs::rename(paths.pending_dir(), &old).unwrap();
        old
    }

    fn assert_previous(paths: &Paths) {
        assert!(owned_staged_backup(&paths.pending_dir()));
        assert_eq!(
            fs::read(paths.pending_files().join("00-PandemoniumLoader.dll")).unwrap(),
            b"old-payload"
        );
    }

    fn assert_preserved_backup_warning(root: &Path, paths: &Paths) {
        let log = fs::read_to_string(paths.log()).unwrap();
        assert!(
            log.contains("preserved unverified staged update backup update/.pending-old"),
            "{log}"
        );
        assert!(
            log.contains("docs/MODDING.md#manual-loader-update"),
            "{log}"
        );
        assert!(
            !log.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {log}"
        );
    }

    fn dead_pid() -> Option<u32> {
        (u32::MAX.saturating_sub(64)..=u32::MAX)
            .rev()
            .find(|&pid| process_is_alive(pid) == Some(false))
    }

    fn seed_stale_tree(update: &Path, name: &str, manifest: Option<&[u8]>) -> PathBuf {
        let tree = update.join(name);
        fs::create_dir_all(tree.join("files")).unwrap();
        fs::write(tree.join("files/marker"), b"keep-marker").unwrap();
        if let Some(manifest) = manifest {
            fs::write(tree.join("pending.json"), manifest).unwrap();
        }
        tree
    }

    fn seed_marker_tree(update: &Path, name: &str) -> PathBuf {
        let tree = update.join(name);
        fs::create_dir_all(&tree).unwrap();
        fs::write(tree.join(OWNER_MARKER), OWNER_MARKER_TEXT).unwrap();
        tree
    }

    fn assert_preserved_stale_warning(root: &Path, paths: &Paths, relative: &str) {
        let log = fs::read_to_string(paths.log()).unwrap();
        assert!(
            log.contains("preserved unverified stale staging directory"),
            "{log}"
        );
        assert!(log.contains(relative), "{log}");
        assert!(
            log.contains("docs/MODDING.md#manual-loader-update"),
            "{log}"
        );
        assert!(
            !log.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {log}"
        );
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
    fn empty_manifest_is_rejected_before_creating_staging_state() {
        let root = temp_root("empty");
        let paths = test_paths(&root);
        let error = stage(&paths, &manifest(Vec::new()), |_| {
            panic!("must not download an empty manifest")
        })
        .unwrap_err();
        assert!(error.to_string().contains("lists no files"), "{error}");
        assert!(!paths.loader_dir().exists());
        assert!(!paths.pending_dir().exists());
        fs::remove_dir_all(root).unwrap();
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
    #[test]
    fn stages_three_files_in_order_with_verified_hashes() {
        let root = temp_root("three");
        let paths = test_paths(&root);
        let dll = b"loader bytes";
        let shim = b"shim bytes";
        let scripts = b"zip bytes";
        let mut script_file = file("loader-scripts.zip", scripts);
        script_file.dest = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/".into();
        script_file.unzip = true;
        let release = manifest(vec![
            file("PandemoniumLoader.dll", dll),
            file("version.dll", shim),
            script_file,
        ]);
        let staged = stage(&paths, &release, |item| {
            Ok(match item.name.as_str() {
                "PandemoniumLoader.dll" => dll.to_vec(),
                "version.dll" => shim.to_vec(),
                "loader-scripts.zip" => scripts.to_vec(),
                _ => unreachable!(),
            })
        })
        .expect("stage three files");
        assert_eq!(staged.files.len(), 3);
        let expected = [
            ("00-PandemoniumLoader.dll", dll.as_slice()),
            ("01-version.dll", shim.as_slice()),
            ("02-loader-scripts.zip", scripts.as_slice()),
        ];
        for (entry, (name, bytes)) in staged.files.iter().zip(expected) {
            assert_eq!(entry.staged, name);
            assert_eq!(entry.sha256, sha256_hex(bytes));
            assert_eq!(entry.size as usize, bytes.len());
            assert_eq!(
                fs::read(paths.pending_files().join(&entry.staged)).unwrap(),
                bytes
            );
        }
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_download_preserves_previous_candidate_and_cleans_temp() {
        let root = temp_root("interrupted");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let first = b"first bytes";
        let second = b"second bytes";
        let release = manifest(vec![
            file("PandemoniumLoader.dll", first),
            file("version.dll", second),
        ]);
        let error = stage(&paths, &release, |item| {
            if item.name == "PandemoniumLoader.dll" {
                Ok(first.to_vec())
            } else {
                Err(Error::new("download interrupted: connection reset"))
            }
        })
        .unwrap_err();
        assert!(error.to_string().contains("download interrupted"));
        assert_previous(&paths);
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );

        // Clearing the fault makes the interrupted staging retryable.
        let staged = stage(&paths, &release, |item| {
            Ok(if item.name == "PandemoniumLoader.dll" {
                first.to_vec()
            } else {
                second.to_vec()
            })
        })
        .expect("retry after interrupted download");
        assert_eq!(staged.version, "1.2.0");
        assert!(!paths.pending_files().join("old.bin").exists());
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn panic_mid_stage_preserves_previous_candidate_and_cleans_temp() {
        let root = temp_root("panic");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let release = manifest(vec![
            file("PandemoniumLoader.dll", b"first"),
            file("version.dll", b"second"),
        ]);
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            stage(&paths, &release, |item| {
                if item.name == "PandemoniumLoader.dll" {
                    Ok(b"first".to_vec())
                } else {
                    panic!("simulated interrupted staging");
                }
            })
        }));
        assert!(outcome.is_err());
        assert_previous(&paths);
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );

        let staged = stage(&paths, &release, |item| {
            Ok(if item.name == "PandemoniumLoader.dll" {
                b"first".to_vec()
            } else {
                b"second".to_vec()
            })
        })
        .expect("retry after panic");
        assert_eq!(staged.files.len(), 2);
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn publish_failure_before_swap_preserves_previous_and_reports_relative_error() {
        let root = temp_root("publish-early");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let update = paths.pending_dir().parent().unwrap().to_path_buf();
        fs::create_dir_all(&update).unwrap();
        let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
        fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
        let calls = std::cell::Cell::new(0u32);
        let error = publish_staged(
            &paths,
            paths.loader_dir(),
            &mut temp,
            |from, to| {
                let call = calls.get() + 1;
                calls.set(call);
                if call == 1 {
                    Err(io::Error::from_raw_os_error(5))
                } else {
                    rename_durable(from, to)
                }
            },
            sync_directory,
            remove_path,
            None,
        )
        .unwrap_err();
        let text = error.to_string();
        assert!(
            text.contains("rename previous staged update update/pending"),
            "{text}"
        );
        assert!(text.contains("os error 5"), "{text}");
        assert!(
            !text.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {text}"
        );
        assert_previous(&paths);
        assert!(
            update_entries(&paths)
                .iter()
                .all(|name| !name.starts_with(".pending-old")),
            "unexpected backup: {:?}",
            update_entries(&paths)
        );
        drop(temp);
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        assert_previous(&paths);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn publish_failure_after_backup_restores_previous_candidate() {
        let root = temp_root("publish-restore");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let update = paths.pending_dir().parent().unwrap().to_path_buf();
        fs::create_dir_all(&update).unwrap();
        let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
        fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
        let calls = std::cell::Cell::new(0u32);
        let error = publish_staged(
            &paths,
            paths.loader_dir(),
            &mut temp,
            |from, to| {
                let call = calls.get() + 1;
                calls.set(call);
                match call {
                    2 => Err(io::Error::from_raw_os_error(5)),
                    _ => rename_durable(from, to),
                }
            },
            sync_directory,
            remove_path,
            None,
        )
        .unwrap_err();
        let text = error.to_string();
        assert!(
            text.contains("publish staged update update/pending"),
            "{text}"
        );
        assert!(text.contains("previous staged update restored"), "{text}");
        assert!(text.contains("os error 5"), "{text}");
        assert_previous(&paths);
        assert_eq!(
            fs::read(temp.path().join("pending.json")).unwrap(),
            b"new-pending"
        );
        assert!(
            update_entries(&paths)
                .iter()
                .all(|name| !name.starts_with(".pending-old")),
            "unexpected backup: {:?}",
            update_entries(&paths)
        );
        drop(temp);
        assert!(update_entries(&paths).is_empty());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn publish_restore_failure_keeps_previous_backup_for_recovery() {
        let root = temp_root("publish-broken-restore");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let update = paths.pending_dir().parent().unwrap().to_path_buf();
        fs::create_dir_all(&update).unwrap();
        let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
        fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
        let calls = std::cell::Cell::new(0u32);
        let error = publish_staged(
            &paths,
            paths.loader_dir(),
            &mut temp,
            |from, to| {
                let call = calls.get() + 1;
                calls.set(call);
                match call {
                    2 | 3 => Err(io::Error::from_raw_os_error(5)),
                    _ => rename_durable(from, to),
                }
            },
            sync_directory,
            remove_path,
            None,
        )
        .unwrap_err();
        let text = error.to_string();
        assert!(
            text.contains("publish staged update update/pending"),
            "{text}"
        );
        assert!(
            text.contains("restoring previous staged update failed"),
            "{text}"
        );
        assert!(
            text.contains("restore previous staged update update/pending"),
            "{text}"
        );
        assert!(
            !paths.pending_dir().exists(),
            "failed publish must not expose partial pending/"
        );
        let backups: Vec<PathBuf> = fs::read_dir(&update)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.path())
            .filter(|path| {
                path.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with(".pending-old")
            })
            .collect();
        assert_eq!(
            backups.len(),
            1,
            "previous candidate backup must be preserved"
        );
        assert!(owned_staged_backup(&backups[0]));
        assert_eq!(
            fs::read(backups[0].join("files/00-PandemoniumLoader.dll")).unwrap(),
            b"old-payload"
        );
        drop(temp);
        assert!(
            backups[0].is_dir(),
            "dropping temp must not delete the previous-candidate backup"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_rotation_reuses_only_verified_bytes_and_never_promotes_a_backup() {
        let root = temp_root("interrupted-rotation");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        let old = update.join(BACKUP);
        let dll = b"verified loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", dll)]);
        let staged = stage(&paths, &release, |_| Ok(dll.to_vec())).unwrap();
        fs::rename(paths.pending_dir(), &old).unwrap();
        let unrelated = update.join(".pending-other");
        fs::write(&unrelated, b"keep").unwrap();
        let payload = old.join("files").join(&staged.files[0].staged);
        fs::write(&payload, vec![0; dll.len()]).unwrap();
        let error = stage(&paths, &release, |_| Err(Error::new("offline"))).unwrap_err();
        assert!(error.to_string().contains("offline"));
        assert!(!paths.pending_dir().exists());
        assert!(old.is_dir(), "failed recovery must preserve .pending-old");
        fs::write(payload, dll).unwrap();
        let recovered = stage(&paths, &release, |_| panic!("unexpected fetch")).unwrap();
        assert_eq!(recovered.files, staged.files);
        assert_eq!(
            fs::read(paths.pending_manifest()).unwrap(),
            serde_json::to_vec_pretty(&recovered).unwrap()
        );
        assert!(!old.exists(), "consumed .pending-old must be removed");
        assert_eq!(fs::read(&unrelated).unwrap(), b"keep");

        // After the recovery publish consumed .pending-old, staging a newer
        // release while the recovered pending/ exists rotates it aside normally.
        let newer_bytes = b"newer loader";
        let mut newer = manifest(vec![file("PandemoniumLoader.dll", newer_bytes)]);
        newer.version = "1.3.0".into();
        let newer_staged = stage(&paths, &newer, |item| {
            assert_eq!(item.name, "PandemoniumLoader.dll");
            Ok(newer_bytes.to_vec())
        })
        .expect("stage newer release over recovered pending");
        assert_eq!(newer_staged.version, "1.3.0");
        assert_eq!(
            fs::read(paths.pending_manifest()).unwrap(),
            serde_json::to_vec_pretty(&newer_staged).unwrap()
        );
        assert_eq!(
            fs::read(paths.pending_files().join(&newer_staged.files[0].staged)).unwrap(),
            newer_bytes
        );
        assert!(!old.exists(), "rotated backup must be cleaned after publish");
        assert_eq!(fs::read(&unrelated).unwrap(), b"keep");
        assert_eq!(
            update_entries(&paths),
            vec![".pending-other".to_string()],
            "unexpected staging leftovers: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn recovered_publish_consumes_owned_backup_and_mixed_files_reuse_cache_and_fetch() {
        let root = temp_root("recovered-mixed");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        let old = update.join(BACKUP);
        let dll = b"shared loader bytes";
        let old_shim = b"older shim bytes";
        let old_scripts = b"older scripts zip";
        let shim = b"mixed shim bytes";
        let scripts = b"mixed scripts zip";
        let mut script_file = file("loader-scripts.zip", scripts);
        script_file.dest = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/".into();
        script_file.unzip = true;
        let mut old_script_file = script_file.clone();
        old_script_file.sha256 = sha256_hex(old_scripts);
        old_script_file.size = old_scripts.len() as u64;
        let old_release = manifest(vec![
            file("PandemoniumLoader.dll", dll),
            file("version.dll", old_shim),
            old_script_file,
        ]);
        stage(&paths, &old_release, |item| {
            Ok(match item.name.as_str() {
                "PandemoniumLoader.dll" => dll.to_vec(),
                "version.dll" => old_shim.to_vec(),
                "loader-scripts.zip" => old_scripts.to_vec(),
                _ => unreachable!(),
            })
        })
        .unwrap();
        fs::rename(paths.pending_dir(), &old).unwrap();
        // The older staged tree is complete and internally verified.  Its DLL
        // matches the new release (reused) while the shim and scripts differ
        // (fetched); the old tree is still positively owned after the publish.
        let release = manifest(vec![
            file("PandemoniumLoader.dll", dll),
            file("version.dll", shim),
            script_file,
        ]);

        let mut fetched = Vec::new();
        let recovered = stage(&paths, &release, |item| {
            fetched.push(item.name.clone());
            Ok(match item.name.as_str() {
                "PandemoniumLoader.dll" => panic!("verified cached DLL must be reused"),
                "version.dll" => shim.to_vec(),
                "loader-scripts.zip" => scripts.to_vec(),
                _ => unreachable!(),
            })
        })
        .expect("recover mixed three-file release");
        assert_eq!(fetched, vec!["version.dll", "loader-scripts.zip"]);
        assert_eq!(recovered.files.len(), 3);
        assert_eq!(
            fs::read(paths.pending_manifest()).unwrap(),
            serde_json::to_vec_pretty(&recovered).unwrap()
        );
        for entry in &recovered.files {
            let expected = match entry.name.as_str() {
                "PandemoniumLoader.dll" => dll.as_slice(),
                "version.dll" => shim.as_slice(),
                "loader-scripts.zip" => scripts.as_slice(),
                _ => unreachable!(),
            };
            assert_eq!(
                fs::read(paths.pending_files().join(&entry.staged)).unwrap(),
                expected
            );
        }
        assert!(!old.exists(), "consumed owned backup must be removed");
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftovers: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_rotation_fetch_failure_mid_loop_preserves_backup_and_cleans_temp() {
        let root = temp_root("recovered-mid-failure");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        let old = update.join(BACKUP);
        let dll = b"cached loader bytes";
        let shim = b"fetched shim bytes";
        let scripts = b"fetched scripts zip";
        let mut script_file = file("loader-scripts.zip", scripts);
        script_file.dest = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/".into();
        script_file.unzip = true;
        let release = manifest(vec![
            file("PandemoniumLoader.dll", dll),
            file("version.dll", shim),
            script_file,
        ]);
        let original = stage(&paths, &release, |item| {
            Ok(match item.name.as_str() {
                "PandemoniumLoader.dll" => dll.to_vec(),
                "version.dll" => shim.to_vec(),
                "loader-scripts.zip" => scripts.to_vec(),
                _ => unreachable!(),
            })
        })
        .unwrap();
        fs::rename(paths.pending_dir(), &old).unwrap();
        fs::remove_file(old.join("files").join(&original.files[1].staged)).unwrap();
        fs::remove_file(old.join("files").join(&original.files[2].staged)).unwrap();
        let backup_manifest = fs::read(old.join("pending.json")).unwrap();

        let error = stage(&paths, &release, |item| match item.name.as_str() {
            "PandemoniumLoader.dll" => panic!("verified cached DLL must be reused"),
            "version.dll" => Ok(shim.to_vec()),
            "loader-scripts.zip" => Err(Error::new("download interrupted mid-loop")),
            _ => unreachable!(),
        })
        .unwrap_err();
        assert!(error.to_string().contains("mid-loop"), "{error}");
        assert!(!paths.pending_dir().exists());
        assert!(old.is_dir(), "failed recovery must keep .pending-old");
        assert_eq!(fs::read(old.join("pending.json")).unwrap(), backup_manifest);
        assert_eq!(
            fs::read(old.join("files").join(&original.files[0].staged)).unwrap(),
            dll
        );
        assert_eq!(
            update_entries(&paths),
            vec![BACKUP.to_string()],
            "failed recovery must clean its temp tree: {:?}",
            update_entries(&paths)
        );

        // Clearing the fault retries from the preserved backup and consumes it
        // only after the publish succeeds.
        let recovered = stage(&paths, &release, |item| {
            Ok(match item.name.as_str() {
                "PandemoniumLoader.dll" => panic!("verified cached DLL must be reused"),
                "version.dll" => shim.to_vec(),
                "loader-scripts.zip" => scripts.to_vec(),
                _ => unreachable!(),
            })
        })
        .expect("retry after fetch failure");
        assert_eq!(recovered.files, original.files);
        assert!(
            old.is_dir(),
            "partial backup must be preserved rather than cleaned"
        );
        assert_eq!(
            update_entries(&paths),
            vec![BACKUP.to_string()],
            "partial backup must stay: {:?}",
            update_entries(&paths)
        );
        let log = fs::read_to_string(paths.log()).unwrap();
        assert!(
            log.contains("preserved unverified staged update backup update/.pending-old"),
            "{log}"
        );
        assert!(log.contains("manual recovery"), "{log}");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_rotation_treats_size_and_digest_mismatch_as_cache_miss() {
        let root = temp_root("recovered-mismatch");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        let old = update.join(BACKUP);
        let dll = b"mismatch loader";
        let shim = b"mismatch shim";
        let release = manifest(vec![
            file("PandemoniumLoader.dll", dll),
            file("version.dll", shim),
        ]);
        let original = stage(&paths, &release, |item| {
            Ok(if item.name == "PandemoniumLoader.dll" {
                dll.to_vec()
            } else {
                shim.to_vec()
            })
        })
        .unwrap();
        fs::rename(paths.pending_dir(), &old).unwrap();
        // Wrong size in the cached DLL; same-size wrong digest in the shim.
        fs::write(old.join("files").join(&original.files[0].staged), b"too short").unwrap();
        fs::write(
            old.join("files").join(&original.files[1].staged),
            vec![b'x'; shim.len()],
        )
        .unwrap();

        let mut fetched = Vec::new();
        let recovered = stage(&paths, &release, |item| {
            fetched.push(item.name.clone());
            Ok(if item.name == "PandemoniumLoader.dll" {
                dll.to_vec()
            } else {
                shim.to_vec()
            })
        })
        .expect("cache mismatches must be fetched");
        assert_eq!(fetched, vec!["PandemoniumLoader.dll", "version.dll"]);
        assert_eq!(recovered.files, original.files);
        assert!(
            old.is_dir(),
            "corrupted backup must be preserved rather than cleaned"
        );
        assert_eq!(
            fs::read(old.join("files").join(&original.files[0].staged)).unwrap(),
            b"too short"
        );
        assert_eq!(
            update_entries(&paths),
            vec![BACKUP.to_string()],
            "corrupted backup must stay: {:?}",
            update_entries(&paths)
        );
        let log = fs::read_to_string(paths.log()).unwrap();
        assert!(
            log.contains("preserved unverified staged update backup update/.pending-old"),
            "{log}"
        );
        assert!(log.contains("manual recovery"), "{log}");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn existing_backup_with_live_pending_is_preserved_and_blocks_stage() {
        let root = temp_root("backup-conflict");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        let backup = update.join(BACKUP);
        seed_previous(&paths);
        fs::create_dir_all(&backup).unwrap();
        fs::write(backup.join("marker"), b"keep-backup").unwrap();
        let release = manifest(vec![file("PandemoniumLoader.dll", b"new loader")]);
        let error = stage(&paths, &release, |_| Ok(b"new loader".to_vec())).unwrap_err();
        let text = error.to_string();
        assert!(
            text.contains("update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"),
            "{text}"
        );
        assert_previous(&paths);
        assert_eq!(fs::read(backup.join("marker")).unwrap(), b"keep-backup");
        assert_eq!(
            update_entries(&paths),
            vec![BACKUP.to_string()],
            "conflicting backup must be kept and temp cleaned: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn ambiguous_backup_without_pending_is_not_consumed() {
        let root = temp_root("ambiguously-old");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        fs::create_dir_all(&update).unwrap();
        let old = update.join(BACKUP);
        // A non-directory .pending-old is not an interrupted-rotation tree.
        fs::write(&old, b"keep-unrelated").unwrap();
        let bytes = b"fresh loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
        let staged = stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
        assert_eq!(staged.files.len(), 1);
        assert_eq!(fs::read(&old).unwrap(), b"keep-unrelated");
        assert_eq!(
            update_entries(&paths),
            vec![BACKUP.to_string()],
            "ambiguous backup must stay untouched: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn recovery_publish_failures_preserve_consumed_backup() {
        // Publish rename fails before the recovered candidate is visible, then
        // a retry publishes it and consumes the owned backup.
        {
            let root = temp_root("recovery-rename-fail");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = seed_owned_backup(&paths, b"recovered-backup");
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
            let error = publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                |_, _| Err(io::Error::from_raw_os_error(5)),
                sync_directory,
                remove_path,
                Some(&old),
            )
            .unwrap_err();
            let text = error.to_string();
            assert!(text.contains("publish staged update update/pending"), "{text}");
            assert!(text.contains("os error 5"), "{text}");
            assert!(owned_staged_backup(&old));
            assert!(!paths.pending_dir().exists());
            publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                rename_durable,
                sync_directory,
                remove_path,
                Some(&old),
            )
            .expect("retry recovery publish");
            assert_eq!(fs::read(paths.pending_manifest()).unwrap(), b"new-pending");
            assert!(!old.exists(), "consumed backup must be removed on retry");
            assert!(
                update_entries(&paths).is_empty(),
                "unexpected leftovers: {:?}",
                update_entries(&paths)
            );
            fs::remove_dir_all(root).unwrap();
        }

        // Directory sync fails after the rename; the candidate is reverted
        // and the consumed backup stays for the next recovery attempt.
        {
            let root = temp_root("recovery-sync-fail");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = seed_owned_backup(&paths, b"recovered-backup");
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
            let calls = std::cell::Cell::new(0u32);
            let error = publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                rename_durable,
                |_, _| {
                    calls.set(calls.get() + 1);
                    if calls.get() == 1 {
                        return Err(Error::new("injected recovery sync failure"));
                    }
                    Ok(())
                },
                remove_path,
                Some(&old),
            )
            .unwrap_err();
            assert!(
                error.to_string().contains("injected recovery sync failure"),
                "{error}"
            );
            assert!(!paths.pending_dir().exists());
            assert!(owned_staged_backup(&old));
            assert_eq!(fs::read(temp.path().join("pending.json")).unwrap(), b"new-pending");
            drop(temp);
            assert!(owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            fs::remove_dir_all(root).unwrap();
        }

        // Sync fails and the revert rename also fails: the shim sees the
        // published candidate, but durability is unconfirmed so the backup
        // is retained conservatively.
        {
            let root = temp_root("recovery-revert-fail");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = seed_owned_backup(&paths, b"recovered-backup");
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
            let temp_path = temp.path().to_path_buf();
            let calls = std::cell::Cell::new(0u32);
            publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                |from, to| {
                    if to == temp_path {
                        return Err(io::Error::from_raw_os_error(5));
                    }
                    rename_durable(from, to)
                },
                |_, _| {
                    calls.set(calls.get() + 1);
                    if calls.get() == 1 {
                        return Err(Error::new("injected recovery sync failure"));
                    }
                    Ok(())
                },
                remove_path,
                Some(&old),
            )
            .unwrap();
            assert_eq!(fs::read(paths.pending_manifest()).unwrap(), b"new-pending");
            assert!(owned_staged_backup(&old));
            fs::remove_dir_all(root).unwrap();
        }

        // Removal failure after a durable recovery publish is warn-only.
        {
            let root = temp_root("recovery-remove-warn");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = seed_owned_backup(&paths, b"recovered-backup");
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::write(temp.path().join("pending.json"), b"new-pending").unwrap();
            publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                rename_durable,
                sync_directory,
                |_| Err(io::Error::from_raw_os_error(5)),
                Some(&old),
            )
            .unwrap();
            assert_eq!(fs::read(paths.pending_manifest()).unwrap(), b"new-pending");
            assert!(owned_staged_backup(&old));
            let log = fs::read_to_string(paths.log()).unwrap();
            assert!(
                log.contains("warn: remove consumed staged update backup update/.pending-old"),
                "{log}"
            );
            assert!(log.contains("os error 5"), "{log}");
            assert!(
                !log.contains(&root.to_string_lossy().to_string()),
                "leaked absolute path: {log}"
            );
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn unknown_or_mixed_recovered_trees_are_preserved_with_guidance() {
        // Unknown sentinel-only tree, pending absent: stage fresh downloads,
        // preserve the sentinel tree and warn with manual recovery guidance.
        {
            let root = temp_root("unknown-backup-sentinel");
            let paths = test_paths(&root);
            let old = paths.loader_dir().join("update").join(BACKUP);
            let sentinel = old.join("files").join("unrelated-sentinel.bin");
            fs::create_dir_all(sentinel.parent().unwrap()).unwrap();
            fs::write(&sentinel, b"keep unrelated sentinel").unwrap();
            let bytes = b"fresh loader";
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let mut fetched = Vec::new();
            let staged = stage(&paths, &release, |item| {
                fetched.push(item.name.clone());
                Ok(bytes.to_vec())
            })
            .expect("stage fresh downloads over unknown tree");
            assert_eq!(fetched, vec!["PandemoniumLoader.dll"]);
            assert_eq!(staged.files.len(), 1);
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(fs::read(&sentinel).unwrap(), b"keep unrelated sentinel");
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            let log = fs::read_to_string(paths.log()).unwrap();
            assert!(
                log.contains("preserved unverified staged update backup update/.pending-old"),
                "{log}"
            );
            assert!(log.contains("manual recovery"), "{log}");
            assert!(
                !log.contains(&root.to_string_lossy().to_string()),
                "leaked absolute path: {log}"
            );
            // Later staging refuses to overwrite the preserved unknown backup.
            let error = stage(&paths, &release, |_| Ok(bytes.to_vec()))
                .expect_err("unknown backup must block later staging");
            assert!(
                error.to_string().contains(
                    "update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
                "{error}"
            );
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(fs::read(&sentinel).unwrap(), b"keep unrelated sentinel");
            fs::remove_dir_all(root).unwrap();
        }

        // Mixed known verified file plus unknown sentinel without a manifest:
        // reuse the verified bytes, keep the sentinel and preserve the tree.
        {
            let root = temp_root("mixed-backup-sentinel");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = update.join(BACKUP);
            let files_dir = old.join("files");
            fs::create_dir_all(&files_dir).unwrap();
            let bytes = b"mixed known loader";
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let cached = files_dir.join(&staged.files[0].staged);
            fs::rename(paths.pending_files().join(&staged.files[0].staged), &cached).unwrap();
            fs::remove_dir_all(paths.pending_dir()).unwrap();
            let sentinel = files_dir.join("unrelated-sentinel.bin");
            fs::write(&sentinel, b"keep mixed sentinel").unwrap();
            let recovered = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("mixed known and unknown cache");
            assert_eq!(recovered.files, staged.files);
            assert_eq!(fs::read(&cached).unwrap(), bytes);
            assert_eq!(fs::read(&sentinel).unwrap(), b"keep mixed sentinel");
            assert_eq!(fs::read(paths.pending_manifest()).unwrap(), serde_json::to_vec_pretty(&recovered).unwrap());
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            let log = fs::read_to_string(paths.log()).unwrap();
            assert!(
                log.contains("preserved unverified staged update backup update/.pending-old"),
                "{log}"
            );
            assert!(log.contains("manual recovery"), "{log}");
            fs::remove_dir_all(root).unwrap();
        }

        // Complete valid manifest tree with an extra unknown sentinel file is
        // mixed and also preserved even though its verified files are reused.
        {
            let root = temp_root("mixed-manifest-extra");
            let paths = test_paths(&root);
            let bytes = b"owned-looking loader";
            let old = seed_owned_backup(&paths, bytes);
            let sentinel = old.join("files").join("extra-sentinel.bin");
            fs::write(&sentinel, b"keep extra sentinel").unwrap();
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("extra sentinel must not break reusable bytes");
            assert_eq!(staged.files.len(), 1);
            assert_eq!(fs::read(&sentinel).unwrap(), b"keep extra sentinel");
            assert!(!owned_staged_backup(&old));
            assert_eq!(fs::read(old.join("files").join(&staged.files[0].staged)).unwrap(), bytes);
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            let log = fs::read_to_string(paths.log()).unwrap();
            assert!(
                log.contains("preserved unverified staged update backup update/.pending-old"),
                "{log}"
            );
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn rotated_unknown_and_mixed_pending_are_preserved_with_guidance() {
        // Unknown pending tree is rotated aside by a fresh publish, then kept
        // with its sentinel files and warned about instead of being deleted.
        {
            let root = temp_root("rotated-unknown");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = update.join(BACKUP);
            let sentinel = paths.pending_files().join("unknown-sentinel.bin");
            fs::create_dir_all(sentinel.parent().unwrap()).unwrap();
            fs::write(&sentinel, b"keep unknown pending sentinel").unwrap();
            fs::write(paths.pending_manifest(), b"not a manifest").unwrap();
            let bytes = b"fresh rotated loader";
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let mut fetched = Vec::new();
            let staged = stage(&paths, &release, |item| {
                fetched.push(item.name.clone());
                Ok(bytes.to_vec())
            })
            .expect("fresh publish over unknown pending");
            assert_eq!(fetched, vec!["PandemoniumLoader.dll"]);
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(
                fs::read(old.join("files").join("unknown-sentinel.bin")).unwrap(),
                b"keep unknown pending sentinel"
            );
            assert_eq!(fs::read(old.join("pending.json")).unwrap(), b"not a manifest");
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            // The preserved rotation conflicts with later staging and points
            // at the documented manual recovery anchor.
            let error = stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap_err();
            assert!(
                error.to_string().contains(
                    "update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
                "{error}"
            );
            assert_eq!(
                fs::read(old.join("files").join("unknown-sentinel.bin")).unwrap(),
                b"keep unknown pending sentinel"
            );
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            fs::remove_dir_all(root).unwrap();
        }

        // Mixed pending tree (valid staged files plus an extra sentinel) is
        // rotated aside by a fresh publish and preserved with guidance.
        {
            let root = temp_root("rotated-mixed");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            let old = update.join(BACKUP);
            let old_bytes = b"older rotated loader";
            let old_release = manifest(vec![file("PandemoniumLoader.dll", old_bytes)]);
            stage(&paths, &old_release, |_| Ok(old_bytes.to_vec())).unwrap();
            let sentinel = paths.pending_files().join("unknown-sentinel.bin");
            fs::write(&sentinel, b"keep mixed pending sentinel").unwrap();
            let new_bytes = b"fresh mixed loader";
            let new_release = manifest(vec![file("PandemoniumLoader.dll", new_bytes)]);
            let mut fetched = Vec::new();
            let staged = stage(&paths, &new_release, |item| {
                fetched.push(item.name.clone());
                Ok(new_bytes.to_vec())
            })
            .expect("fresh publish over mixed pending");
            assert_eq!(fetched, vec!["PandemoniumLoader.dll"]);
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                new_bytes
            );
            assert_eq!(
                fs::read(old.join("files").join("00-PandemoniumLoader.dll")).unwrap(),
                old_bytes
            );
            assert_eq!(
                fs::read(old.join("files").join("unknown-sentinel.bin")).unwrap(),
                b"keep mixed pending sentinel"
            );
            assert!(!owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn extra_top_level_and_invalid_manifests_are_preserved_with_guidance() {
        // Extra top-level sentinel alongside an otherwise valid staged tree.
        {
            let root = temp_root("extra-top-level-sentinel");
            let paths = test_paths(&root);
            let bytes = b"owned extra-top loader";
            let old = seed_owned_backup(&paths, bytes);
            let sentinel = old.join("top-level-sentinel.txt");
            fs::write(&sentinel, b"keep top-level sentinel").unwrap();
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("verified bytes with extra top-level sentinel");
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(fs::read(&sentinel).unwrap(), b"keep top-level sentinel");
            assert!(!owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            fs::remove_dir_all(root).unwrap();
        }

        // Malformed JSON manifest.
        {
            let root = temp_root("malformed-json-manifest");
            let paths = test_paths(&root);
            let bytes = b"malformed json loader";
            let old = seed_owned_backup(&paths, bytes);
            fs::write(old.join("pending.json"), b"{not json").unwrap();
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("verified bytes with malformed JSON manifest");
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(fs::read(old.join("pending.json")).unwrap(), b"{not json");
            assert!(!owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            fs::remove_dir_all(root).unwrap();
        }

        // Malformed manifest version.
        {
            let root = temp_root("malformed-version-manifest");
            let paths = test_paths(&root);
            let bytes = b"malformed version loader";
            let old = seed_owned_backup(&paths, bytes);
            let mut pending: PendingManifest =
                serde_json::from_slice(&fs::read(old.join("pending.json")).unwrap()).unwrap();
            pending.version = "not-a-version".into();
            fs::write(old.join("pending.json"), serde_json::to_vec_pretty(&pending).unwrap()).unwrap();
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("verified bytes with malformed manifest version");
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            let kept: PendingManifest =
                serde_json::from_slice(&fs::read(old.join("pending.json")).unwrap()).unwrap();
            assert_eq!(kept.version, "not-a-version");
            assert!(!owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn unsafe_destination_manifests_are_preserved_with_guidance() {
        for (tag, destination) in [
            ("traversal-dest", "../outside/"),
            ("disallowed-dest", "Mods/"),
        ] {
            let root = temp_root(tag);
            let paths = test_paths(&root);
            let bytes = b"unsafe destination loader";
            let old = seed_owned_backup(&paths, bytes);
            let mut pending: PendingManifest =
                serde_json::from_slice(&fs::read(old.join("pending.json")).unwrap()).unwrap();
            pending.files[0].dest = destination.into();
            fs::write(old.join("pending.json"), serde_json::to_vec_pretty(&pending).unwrap()).unwrap();
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| panic!("verified bytes must be reused"))
                .expect("verified bytes with unsafe manifest destination");
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            let kept: PendingManifest =
                serde_json::from_slice(&fs::read(old.join("pending.json")).unwrap()).unwrap();
            assert_eq!(kept.files[0].dest, destination);
            assert!(!owned_staged_backup(&old));
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            assert_preserved_backup_warning(&root, &paths);
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[cfg(unix)]
    #[test]
    fn dangling_backup_symlink_is_preserved_and_blocks_rotation() {
        use std::os::unix::fs::symlink;
        // Existing dangling `.pending-old` conflicts during rotation; staging
        // fails closed and does not rename over or follow the symlink.
        {
            let root = temp_root("dangling-backup-rotation");
            let paths = test_paths(&root);
            seed_previous(&paths);
            let update = paths.loader_dir().join("update");
            let backup = update.join(BACKUP);
            let target = root.join("missing-backup-target");
            symlink(&target, &backup).unwrap();
            assert!(fs::symlink_metadata(&backup).is_ok());
            assert!(fs::metadata(&backup).is_err());
            let bytes = b"fresh loader over dangling link";
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let error = stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap_err();
            let text = error.to_string();
            assert!(
                text.contains(
                    "update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
                "{text}"
            );
            assert_previous(&paths);
            assert_eq!(fs::read_link(&backup).unwrap(), target);
            assert!(!target.exists());
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            fs::remove_dir_all(root).unwrap();
        }

        // A dangling `.pending-old` is also preserved after a fresh recovery
        // publish, and later staging conflicts with anchored guidance.
        {
            let root = temp_root("dangling-backup-recovery");
            let paths = test_paths(&root);
            let update = paths.loader_dir().join("update");
            fs::create_dir_all(&update).unwrap();
            let backup = update.join(BACKUP);
            let target = root.join("missing-backup-target");
            symlink(&target, &backup).unwrap();
            let bytes = b"fresh recovery over dangling link";
            let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
            let staged = stage(&paths, &release, |_| Ok(bytes.to_vec()))
                .expect("fresh publish beside dangling backup link");
            assert_eq!(
                fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
                bytes
            );
            assert_eq!(fs::read_link(&backup).unwrap(), target);
            assert!(!target.exists());
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            let error = stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap_err();
            assert!(
                error.to_string().contains(
                    "update/.pending-old already exists; preserve it and follow the manual recovery steps in docs/MODDING.md#manual-loader-update"
                ),
                "{error}"
            );
            assert_eq!(fs::read_link(&backup).unwrap(), target);
            assert_eq!(update_entries(&paths), vec![BACKUP.to_string()]);
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn stale_staging_temp_cleanup_is_conservative() {
        let root = temp_root("stale-temp-cleanup");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        fs::create_dir_all(&update).unwrap();
        let Some(dead_pid) = dead_pid() else {
            fs::remove_dir_all(root).unwrap();
            return;
        };
        let live_pid = std::process::id();
        // The old ambiguous fixture is retained as a preservation case.
        let legacy_tree = seed_stale_tree(
            &update,
            &format!(".pending-{dead_pid}-111-0"),
            Some(b"stale"),
        );
        let interrupted_tree = seed_stale_tree(
            &update,
            &format!(".pending-{dead_pid}-222-0"),
            None,
        );
        let mixed_tree = seed_stale_tree(
            &update,
            &format!(".pending-{dead_pid}-333-0"),
            Some(b"not a complete manifest"),
        );
        fs::write(
            mixed_tree.join("files/unrelated-sentinel.bin"),
            b"keep mixed sentinel",
        )
        .unwrap();
        let live_tree = seed_stale_tree(
            &update,
            &format!(".pending-{live_pid}-444-0"),
            Some(b"live manifest"),
        );
        let matching_file = update.join(format!(".pending-{dead_pid}-555-0"));
        fs::write(&matching_file, b"keep-file").unwrap();
        let malformed_tree = seed_stale_tree(
            &update,
            &format!(".pending-{dead_pid}-bad-0"),
            None,
        );
        let unrelated = seed_stale_tree(&update, ".pending-other", None);
        let ambiguous_old = update.join(BACKUP);
        fs::write(&ambiguous_old, b"keep-ambiguous-old").unwrap();

        let out_of_range = [
            (format!(".pending-{dead_pid}-666-128"), b"attempt 128".as_slice()),
            (format!(".pending-0{dead_pid}-667-0"), b"padded pid".as_slice()),
            (format!(".pending-{dead_pid}-0668-0"), b"padded nanos".as_slice()),
            (format!(".pending-{dead_pid}-669-00"), b"padded attempt".as_slice()),
        ];
        let mut out_of_range_trees = Vec::new();
        for (name, payload) in out_of_range {
            let tree = seed_stale_tree(&update, &name, Some(b"not complete"));
            fs::write(tree.join("files/payload"), payload).unwrap();
            out_of_range_trees.push((name, tree, payload));
        }

        let bytes = b"fresh loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);
        // Even a fully verified staging tree is preserved when its name is not
        // emitted by the current allocator.
        stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
        let complete_out_of_range = update.join(format!(".pending-{dead_pid}-700-128"));
        fs::rename(paths.pending_dir(), &complete_out_of_range).unwrap();

        let error = stage(&paths, &release, |_| {
            Err(Error::new("injected fetch failure after cleanup"))
        })
        .unwrap_err();
        assert!(
            error
                .to_string()
                .contains("injected fetch failure after cleanup"),
            "{error}"
        );
        for (name, tree, payload) in &out_of_range_trees {
            assert_eq!(
                fs::read(tree.join("files/marker")).unwrap(),
                b"keep-marker",
                "{name} marker must be preserved"
            );
            assert_eq!(
                fs::read(tree.join("files/payload")).unwrap(),
                *payload,
                "{name} payload must be preserved"
            );
            assert_eq!(
                fs::read(tree.join("pending.json")).unwrap(),
                b"not complete",
                "{name} manifest must be preserved"
            );
            assert!(
                !paths.pending_dir().join(name).exists(),
                "must not publish stale tree"
            );
            assert_preserved_stale_warning(&root, &paths, &format!("update/{name}"));
        }
        for (name, tree, manifest) in [
            (
                format!(".pending-{dead_pid}-111-0"),
                &legacy_tree,
                b"stale".as_slice(),
            ),
            (
                format!(".pending-{dead_pid}-222-0"),
                &interrupted_tree,
                b"".as_slice(),
            ),
            (
                format!(".pending-{dead_pid}-333-0"),
                &mixed_tree,
                b"not a complete manifest".as_slice(),
            ),
        ] {
            assert_eq!(
                fs::read(tree.join("files/marker")).unwrap(),
                b"keep-marker",
                "{name} marker must be preserved even when fetch fails"
            );
            if manifest.is_empty() {
                assert!(!tree.join("pending.json").exists(), "{name} has no manifest");
            } else {
                assert_eq!(
                    fs::read(tree.join("pending.json")).unwrap(),
                    manifest,
                    "{name} manifest must be preserved"
                );
            }
            assert_preserved_stale_warning(&root, &paths, &format!("update/{name}"));
        }
        assert_eq!(
            fs::read(mixed_tree.join("files/unrelated-sentinel.bin")).unwrap(),
            b"keep mixed sentinel"
        );
        assert_eq!(
            fs::read(
                complete_out_of_range
                    .join("files/00-PandemoniumLoader.dll")
            )
            .unwrap(),
            bytes,
            "out-of-range complete tree must preserve its staged bytes"
        );
        assert!(
            complete_out_of_range.join("pending.json").is_file(),
            "out-of-range complete tree must preserve its manifest"
        );
        assert_preserved_stale_warning(
            &root,
            &paths,
            &format!("update/.pending-{dead_pid}-700-128"),
        );
        assert_eq!(
            fs::read(live_tree.join("files/marker")).unwrap(),
            b"keep-marker",
            "live process temp tree must stay"
        );
        assert!(matching_file.is_file(), "matching regular file must stay");
        assert_eq!(
            fs::read(malformed_tree.join("files/marker")).unwrap(),
            b"keep-marker",
            "malformed temp name must stay"
        );
        assert_eq!(
            fs::read(unrelated.join("files/marker")).unwrap(),
            b"keep-marker",
            "unrelated temp name must stay"
        );
        assert_eq!(
            fs::read(&ambiguous_old).unwrap(),
            b"keep-ambiguous-old",
            "ambiguous .pending-old must stay"
        );
        assert!(
            update_entries(&paths)
                .iter()
                .all(|name| !name.starts_with(".pending-0") || name == &format!(".pending-0{dead_pid}-667-0")),
            "unexpected staged temp: {:?}",
            update_entries(&paths)
        );

        // A later successful fetch still preserves all ambiguous fixtures.
        let staged = stage(&paths, &release, |_| Ok(bytes.to_vec()))
            .expect("stage after preserving ambiguous stale trees");
        assert_eq!(staged.files.len(), 1);
        assert_eq!(
            fs::read(paths.pending_files().join("00-PandemoniumLoader.dll")).unwrap(),
            bytes
        );
        assert_eq!(
            fs::read(legacy_tree.join("files/marker")).unwrap(),
            b"keep-marker"
        );
        assert_eq!(
            fs::read(interrupted_tree.join("files/marker")).unwrap(),
            b"keep-marker"
        );
        assert_eq!(
            fs::read(mixed_tree.join("files/unrelated-sentinel.bin")).unwrap(),
            b"keep mixed sentinel"
        );
        assert_eq!(
            fs::read(
                complete_out_of_range
                    .join("files/00-PandemoniumLoader.dll")
            )
            .unwrap(),
            bytes
        );
        assert_eq!(fs::read(&ambiguous_old).unwrap(), b"keep-ambiguous-old");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stale_staging_temp_cleanup_removes_only_verified_dead_trees() {
        let root = temp_root("stale-temp-owned");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        fs::create_dir_all(&update).unwrap();
        let Some(dead_pid) = dead_pid() else {
            fs::remove_dir_all(root).unwrap();
            return;
        };
        let bytes = b"verified staged loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);

        let complete = {
            stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let tree = update.join(format!(".pending-{dead_pid}-111-0"));
            fs::rename(paths.pending_dir(), &tree).unwrap();
            tree
        };
        let complete_second = {
            stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let tree = update.join(format!(".pending-{dead_pid}-222-1"));
            fs::rename(paths.pending_dir(), &tree).unwrap();
            tree
        };
        let partial = {
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::create_dir_all(temp.path().join("files")).unwrap();
            fs::write(
                temp.path().join("files/00-PandemoniumLoader.dll"),
                b"partial loader bytes",
            )
            .unwrap();
            let path = temp.path().to_path_buf();
            temp.disarm();
            drop(temp);
            let target = update.join(format!(".pending-{dead_pid}-333-0"));
            fs::rename(path, &target).unwrap();
            target
        };
        let live = {
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::create_dir_all(temp.path().join("files")).unwrap();
            fs::write(temp.path().join("files/00-PandemoniumLoader.dll"), bytes).unwrap();
            let path = temp.path().to_path_buf();
            temp.disarm();
            drop(temp);
            path
        };

        #[cfg(unix)]
        let symlink_tree = update.join(format!(".pending-{dead_pid}-444-0"));
        #[cfg(unix)]
        let link_target = {
            use std::os::unix::fs::symlink;
            let target = root.join("stale-link-target");
            fs::create_dir_all(target.join("files")).unwrap();
            fs::write(target.join("files/keep.bin"), b"keep link target").unwrap();
            symlink(&target, &symlink_tree).unwrap();
            target
        };

        let staged = stage(&paths, &release, |_| Ok(bytes.to_vec()))
            .expect("stage after stale cleanup");
        assert_eq!(staged.files.len(), 1);
        assert_eq!(
            fs::read(paths.pending_files().join("00-PandemoniumLoader.dll")).unwrap(),
            bytes
        );
        assert!(!complete.exists(), "complete dead temp tree must be cleaned");
        assert!(
            !complete_second.exists(),
            "all complete dead temp trees must be cleaned"
        );
        assert!(!partial.exists(), "owned partial dead temp tree must be cleaned");
        assert!(live.join("files/00-PandemoniumLoader.dll").is_file(), "live tree stays");
        #[cfg(unix)]
        {
            assert!(
                fs::symlink_metadata(&symlink_tree)
                    .is_ok_and(|metadata| metadata.file_type().is_symlink()),
                "dead temp symlink must be preserved, not followed"
            );
            assert_eq!(
                fs::read(link_target.join("files/keep.bin")).unwrap(),
                b"keep link target"
            );
        }
        assert!(
            update_entries(&paths)
                .iter()
                .all(|name| !name.starts_with(".pending-old")),
            "unexpected backup: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stale_staging_temp_cleanup_preserves_unowned_marker_and_extra_trees() {
        let root = temp_root("stale-temp-marker-extras");
        let paths = test_paths(&root);
        let update = paths.loader_dir().join("update");
        fs::create_dir_all(&update).unwrap();
        let Some(dead_pid) = dead_pid() else {
            fs::remove_dir_all(root).unwrap();
            return;
        };
        let bytes = b"fresh owned loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", bytes)]);

        let mut preserved: Vec<(String, PathBuf)> = Vec::new();
        let top_extra = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-800-0"),
        );
        fs::create_dir_all(top_extra.join("files")).unwrap();
        fs::write(top_extra.join("files/00-PandemoniumLoader.dll"), b"keep top").unwrap();
        fs::write(top_extra.join("top-level-sentinel.txt"), b"keep extra top").unwrap();
        preserved.push((format!("update/.pending-{dead_pid}-800-0"), top_extra.clone()));
        let files_extra = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-801-0"),
        );
        fs::create_dir_all(files_extra.join("files")).unwrap();
        fs::write(files_extra.join("files/00-PandemoniumLoader.dll"), b"keep files").unwrap();
        fs::write(files_extra.join("files/unrelated-sentinel.bin"), b"keep extra file").unwrap();
        preserved.push((format!("update/.pending-{dead_pid}-801-0"), files_extra.clone()));
        let nested_dir = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-802-0"),
        );
        fs::create_dir_all(nested_dir.join("files/00-nested")).unwrap();
        fs::write(nested_dir.join("files/00-nested/keep.bin"), b"keep nested").unwrap();
        preserved.push((format!("update/.pending-{dead_pid}-802-0"), nested_dir.clone()));
        let invalid_marker = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-803-0"),
        );
        fs::write(invalid_marker.join(OWNER_MARKER), b"not allocator marker").unwrap();
        fs::create_dir_all(invalid_marker.join("files")).unwrap();
        fs::write(invalid_marker.join("files/00-PandemoniumLoader.dll"), b"keep invalid marker").unwrap();
        preserved.push((format!("update/.pending-{dead_pid}-803-0"), invalid_marker.clone()));
        let invalid_marker_complete = {
            stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let tree = update.join(format!(".pending-{dead_pid}-804-0"));
            fs::rename(paths.pending_dir(), &tree).unwrap();
            fs::write(tree.join(OWNER_MARKER), b"wrong marker").unwrap();
            tree
        };
        preserved.push((format!("update/.pending-{dead_pid}-804-0"), invalid_marker_complete.clone()));
        let complete_top_extra = {
            stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let tree = update.join(format!(".pending-{dead_pid}-805-0"));
            fs::rename(paths.pending_dir(), &tree).unwrap();
            fs::write(tree.join(OWNER_MARKER), OWNER_MARKER_TEXT).unwrap();
            fs::write(tree.join("top-level-sentinel.bin"), b"keep complete top extra").unwrap();
            tree
        };
        preserved.push((format!("update/.pending-{dead_pid}-805-0"), complete_top_extra.clone()));
        let marker_directory = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-806-0"),
        );
        fs::remove_file(marker_directory.join(OWNER_MARKER)).unwrap();
        fs::create_dir(marker_directory.join(OWNER_MARKER)).unwrap();
        fs::create_dir_all(marker_directory.join("files")).unwrap();
        fs::write(marker_directory.join("files/00-PandemoniumLoader.dll"), b"keep marker dir").unwrap();
        preserved.push((format!("update/.pending-{dead_pid}-806-0"), marker_directory.clone()));

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let manifest_target = root.join("pending-manifest-target");
            fs::write(&manifest_target, b"{\"version\":\"1.2.0\"}").unwrap();
            let link_manifest = seed_marker_tree(
                &update,
                &format!(".pending-{dead_pid}-807-0"),
            );
            fs::create_dir_all(link_manifest.join("files")).unwrap();
            fs::write(link_manifest.join("files/00-PandemoniumLoader.dll"), b"keep link manifest").unwrap();
            symlink(&manifest_target, link_manifest.join("pending.json")).unwrap();
            preserved.push((format!("update/.pending-{dead_pid}-807-0"), link_manifest));

            let payload_target = root.join("staged-payload-target");
            fs::write(&payload_target, b"keep payload target").unwrap();
            let link_payload = seed_marker_tree(
                &update,
                &format!(".pending-{dead_pid}-808-0"),
            );
            fs::create_dir_all(link_payload.join("files")).unwrap();
            symlink(&payload_target, link_payload.join("files/00-PandemoniumLoader.dll")).unwrap();
            preserved.push((format!("update/.pending-{dead_pid}-808-0"), link_payload));
        }

        // Partial owned trees with reliable allocator evidence are cleaned:
        // marker-only, empty files, valid files with an interrupted manifest,
        // and a complete verified tree that still carries the marker.
        let marker_only = {
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            let path = temp.path().to_path_buf();
            temp.disarm();
            drop(temp);
            let target = update.join(format!(".pending-{dead_pid}-810-0"));
            fs::rename(path, &target).unwrap();
            target
        };
        let marker_empty_files = {
            let mut temp = OwnedTempDir::create(&update, ".pending").unwrap();
            fs::create_dir_all(temp.path().join("files")).unwrap();
            let path = temp.path().to_path_buf();
            temp.disarm();
            drop(temp);
            let target = update.join(format!(".pending-{dead_pid}-811-0"));
            fs::rename(path, &target).unwrap();
            target
        };
        let interrupted_manifest = seed_marker_tree(
            &update,
            &format!(".pending-{dead_pid}-812-0"),
        );
        fs::create_dir_all(interrupted_manifest.join("files")).unwrap();
        fs::write(
            interrupted_manifest.join("files/00-PandemoniumLoader.dll"),
            b"partial loader bytes",
        )
        .unwrap();
        fs::write(interrupted_manifest.join("pending.json"), b"{partial").unwrap();
        let complete_with_marker = {
            stage(&paths, &release, |_| Ok(bytes.to_vec())).unwrap();
            let tree = update.join(format!(".pending-{dead_pid}-813-0"));
            fs::rename(paths.pending_dir(), &tree).unwrap();
            fs::write(tree.join(OWNER_MARKER), OWNER_MARKER_TEXT).unwrap();
            tree
        };

        let error = stage(&paths, &release, |_| {
            Err(Error::new("injected fetch failure after marker cleanup"))
        })
        .unwrap_err();
        assert!(
            error
                .to_string()
                .contains("injected fetch failure after marker cleanup"),
            "{error}"
        );
        for (relative, tree) in &preserved {
            assert!(tree.is_dir(), "{relative} must stay");
            assert_preserved_stale_warning(&root, &paths, relative);
        }
        assert_eq!(
            fs::read(top_extra.join("top-level-sentinel.txt")).unwrap(),
            b"keep extra top"
        );
        assert_eq!(
            fs::read(files_extra.join("files/unrelated-sentinel.bin")).unwrap(),
            b"keep extra file"
        );
        assert_eq!(
            fs::read(nested_dir.join("files/00-nested/keep.bin")).unwrap(),
            b"keep nested"
        );
        assert_eq!(
            fs::read(invalid_marker.join(OWNER_MARKER)).unwrap(),
            b"not allocator marker"
        );
        assert_eq!(
            fs::read(
                invalid_marker_complete
                    .join("files/00-PandemoniumLoader.dll")
            )
            .unwrap(),
            bytes
        );
        assert_eq!(
            fs::read(complete_top_extra.join("top-level-sentinel.bin")).unwrap(),
            b"keep complete top extra"
        );
        assert!(
            fs::symlink_metadata(marker_directory.join(OWNER_MARKER))
                .is_ok_and(|metadata| metadata.is_dir()),
            "marker directory must be preserved"
        );
        #[cfg(unix)]
        {
            assert_eq!(
                fs::read(root.join("pending-manifest-target")).unwrap(),
                b"{\"version\":\"1.2.0\"}"
            );
            assert_eq!(
                fs::read(root.join("staged-payload-target")).unwrap(),
                b"keep payload target"
            );
        }
        assert!(!marker_only.exists(), "marker-only owned temp must be cleaned");
        assert!(
            !marker_empty_files.exists(),
            "owned empty files temp must be cleaned"
        );
        assert!(
            !interrupted_manifest.exists(),
            "owned interrupted manifest temp must be cleaned"
        );
        assert!(
            !complete_with_marker.exists(),
            "owned complete temp with marker must be cleaned"
        );
        let mut expected_leftovers: Vec<String> = preserved
            .iter()
            .map(|(resource, _)| {
                resource
                    .strip_prefix("update/")
                    .unwrap()
                    .to_string()
            })
            .collect();
        expected_leftovers.sort();
        assert_eq!(
            update_entries(&paths),
            expected_leftovers,
            "only ambiguous marker fixtures may remain"
        );

        // Retry after the failed fetch still preserves every ambiguous tree
        // and publishes a clean pending tree without the internal marker.
        let staged = stage(&paths, &release, |_| Ok(bytes.to_vec()))
            .expect("retry after failed fetch and marker cleanup");
        assert_eq!(staged.files.len(), 1);
        assert_eq!(
            fs::read(paths.pending_files().join("00-PandemoniumLoader.dll")).unwrap(),
            bytes
        );
        let mut pending_top: Vec<String> = fs::read_dir(paths.pending_dir())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().to_string())
            .collect();
        pending_top.sort();
        assert_eq!(pending_top, ["files".to_string(), "pending.json".to_string()]);
        assert!(!paths.pending_dir().join(OWNER_MARKER).exists());
        assert_eq!(update_entries(&paths), expected_leftovers);
        for (relative, tree) in &preserved {
            assert!(tree.is_dir(), "{relative} must stay after retry");
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn write_and_flush_failures_preserve_previous_and_allow_retry() {
        for fail_write in [true, false] {
            let root = temp_root("file-io");
            let paths = test_paths(&root);
            seed_previous(&paths);
            let release = manifest(vec![file("PandemoniumLoader.dll", b"new")]);
            let error = stage_with_writer(
                &paths,
                &release,
                |_| Ok(b"new".to_vec()),
                |dir, path, bytes| {
                    write_file(
                        dir,
                        path,
                        |f| {
                            f.write_all(&bytes[..1])?;
                            if fail_write {
                                return Err(io::Error::from_raw_os_error(5));
                            }
                            f.write_all(&bytes[1..])
                        },
                        |_| Err(io::Error::from_raw_os_error(5)),
                    )
                },
            )
            .unwrap_err()
            .to_string();
            let op = if fail_write { "write" } else { "flush" };
            assert!(
                error.starts_with(&format!("{op} staging file update/")),
                "{error}"
            );
            assert!(error.contains("os error 5"));
            assert_previous(&paths);
            assert!(update_entries(&paths).is_empty());
            stage(&paths, &release, |_| Ok(b"new".to_vec())).unwrap();
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn directory_sync_failure_reports_what_the_shim_will_find() {
        for (fail_sync, fail_revert) in [(1, false), (2, false), (2, true)] {
            let root = temp_root("directory-sync");
            let paths = test_paths(&root);
            seed_previous(&paths);
            let parent = paths.loader_dir().join("update");
            let mut temp = OwnedTempDir::create(&parent, ".pending").unwrap();
            fs::write(temp.path().join("pending.json"), b"new").unwrap();
            let temp_path = temp.path().to_owned();
            let calls = std::cell::Cell::new(0);
            let result = publish_staged(
                &paths,
                paths.loader_dir(),
                &mut temp,
                |from, to| {
                    if fail_revert && to == temp_path {
                        return Err(io::Error::from_raw_os_error(5));
                    }
                    rename_durable(from, to)
                },
                |_, _| {
                    calls.set(calls.get() + 1);
                    if calls.get() == fail_sync {
                        return Err(Error::new("injected sync failure"));
                    }
                    Ok(())
                },
                remove_path,
                None,
            );
            drop(temp);
            if fail_revert {
                result.unwrap();
                assert_eq!(fs::read(paths.pending_manifest()).unwrap(), b"new");
                assert!(owned_staged_backup(&parent.join(BACKUP)));
                assert_eq!(
                    fs::read(
                        parent
                            .join(BACKUP)
                            .join("files/00-PandemoniumLoader.dll")
                    )
                    .unwrap(),
                    b"old-payload"
                );
            } else {
                assert!(result
                    .unwrap_err()
                    .to_string()
                    .contains("injected sync failure"));
                assert_eq!(calls.get(), fail_sync + 1);
                assert_previous(&paths);
                assert!(update_entries(&paths).is_empty());
            }
            fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn write_failure_reports_operation_relative_path_and_os_error() {
        let root = temp_root("write-fail");
        let blocked = root.join("blocked");
        fs::create_dir_all(&blocked).unwrap();
        let error = write_synced(&root, &blocked, b"bytes").unwrap_err();
        let text = error.to_string();
        assert!(text.starts_with("create staging file blocked:"), "{text}");
        assert!(
            text.contains("os error")
                || text.to_lowercase().contains("denied")
                || text.to_lowercase().contains("directory")
                || text.to_lowercase().contains("is a directory"),
            "{text}"
        );
        assert!(
            !text.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {text}"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unix_directory_sync_errors_are_reported_with_operation_and_relative_path() {
        let root = temp_root("sync-error");
        let paths = test_paths(&root);
        let missing = paths.pending_dir().join("missing");
        let error = sync_directory(paths.loader_dir(), &missing).unwrap_err();
        let text = error.to_string();
        assert!(
            text.starts_with("open directory for sync update/pending/missing:"),
            "{text}"
        );
        assert!(text.contains("os error"), "{text}");
        assert!(
            !text.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {text}"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn denied_staging_directory_reports_error_preserves_candidate_and_retries() {
        use std::os::unix::fs::PermissionsExt;
        let root = temp_root("denied-dir");
        let paths = test_paths(&root);
        seed_previous(&paths);
        let update = paths.pending_dir().parent().unwrap().to_path_buf();
        fs::set_permissions(&update, fs::Permissions::from_mode(0o555)).unwrap();
        let enforced = fs::create_dir(update.join(".permission-probe")).is_err();
        if !enforced {
            fs::set_permissions(&update, fs::Permissions::from_mode(0o755)).unwrap();
            fs::remove_dir_all(root).unwrap();
            return;
        }
        let dll = b"new loader";
        let release = manifest(vec![file("PandemoniumLoader.dll", dll)]);
        let error = stage(&paths, &release, |_| Ok(dll.to_vec())).unwrap_err();
        let text = error.to_string();
        assert!(
            text.starts_with("create staging directory update:"),
            "{text}"
        );
        assert!(text.contains("os error"), "{text}");
        assert!(
            !text.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {text}"
        );
        assert_previous(&paths);
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );

        fs::set_permissions(&update, fs::Permissions::from_mode(0o755)).unwrap();
        let staged = stage(&paths, &release, |_| Ok(dll.to_vec()))
            .expect("retry after clearing denied write");
        assert_eq!(staged.version, "1.2.0");
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn windows_stage_does_not_flush_directory_handles_and_locked_publish_retries() {
        let root = temp_root("windows");
        let paths = test_paths(&root);
        let dll = b"windows loader payload";
        let release = manifest(vec![file("PandemoniumLoader.dll", dll)]);
        // The old read-only directory flush reproduced OS error 5 under Wine.
        let staged = stage(&paths, &release, |_| Ok(dll.to_vec()))
            .expect("Windows staging must not call FlushFileBuffers on directory handles");
        assert_eq!(staged.version, "1.2.0");
        assert_eq!(
            fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
            dll
        );

        // A lock on a child file need not prevent renaming its parent. Deny
        // delete sharing on the exact directory the publisher must rename.
        let old = b"old windows loader";
        let previous = fs::read(paths.pending_manifest()).unwrap();
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_FLAG_BACKUP_SEMANTICS, FILE_SHARE_READ, FILE_SHARE_WRITE,
        };
        let error = {
            let _lock = fs::OpenOptions::new()
                .read(true)
                .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
                .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
                .open(paths.pending_dir())
                .unwrap();
            let next = manifest(vec![file("PandemoniumLoader.dll", old)]);
            stage(&paths, &next, |_| Ok(old.to_vec())).unwrap_err()
        };
        let text = error.to_string();
        assert!(
            text.starts_with("rename previous staged update update/pending:"),
            "{text}"
        );
        assert!(
            text.contains("(os error 5)") || text.contains("(os error 32)"),
            "{text}"
        );
        assert!(
            !text.contains(&root.to_string_lossy().to_string()),
            "leaked absolute path: {text}"
        );
        assert_eq!(fs::read(paths.pending_manifest()).unwrap(), previous);
        assert_eq!(
            fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
            dll
        );
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );

        let next = manifest(vec![file("PandemoniumLoader.dll", old)]);
        let staged = stage(&paths, &next, |_| Ok(old.to_vec())).expect("retry after unlock");
        assert_eq!(staged.version, "1.2.0");
        assert_eq!(
            fs::read(paths.pending_files().join(&staged.files[0].staged)).unwrap(),
            old
        );
        assert!(
            update_entries(&paths).is_empty(),
            "unexpected leftover temp entries: {:?}",
            update_entries(&paths)
        );
        fs::remove_dir_all(root).unwrap();
    }
}
