//! Bounded run-log rotation.
//!
//! The loader keeps `PandemoniumLoader.log` for the current session and up to
//! two previous sessions as `PandemoniumLoader.log.1` (newest) and
//! `PandemoniumLoader.log.2` (oldest).  Startup rotation, opening the new
//! current log and safe-start metadata updates are serialized by a boot-time
//! ownership lock.  Rotation never truncates the current log before its final
//! rename succeeds; if rotation or opening fails, logging is disabled and the
//! game still starts.  Completed backup moves/removals are not rolled back
//! after a later failure, so callers reconcile crash-record claims from the
//! actual operation history.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Number of previous sessions kept next to the current run log.
pub const PREVIOUS_SESSIONS: usize = 2;

/// `path` with `.{index}` appended to its file name, e.g. `.log.1`.
pub fn rotated_path(path: &Path, index: usize) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(format!(".{index}"));
    PathBuf::from(name)
}

/// Files moved or dropped by [`rotate`].
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Rotation {
    /// Existing log sessions renamed from `old` to `new`.
    pub renames: Vec<(PathBuf, PathBuf)>,
    /// Older sessions removed because retention is bounded.
    pub removed: Vec<PathBuf>,
}

impl Rotation {
    pub fn is_empty(&self) -> bool {
        self.renames.is_empty() && self.removed.is_empty()
    }
}

/// The fallible mutations used by rotation and metadata publication.
///
/// Production uses std::fs directly. Tests override individual calls to
/// reproduce Windows sharing failures at a chosen operation boundary.
trait FileOps {
    fn remove_file(&mut self, path: &Path) -> io::Result<()> {
        fs::remove_file(path)
    }

    fn rename(&mut self, from: &Path, to: &Path) -> io::Result<()> {
        fs::rename(from, to)
    }

    fn publish_record(&mut self, path: &Path, text: &str) -> io::Result<()> {
        atomic_write_record(path, text)
    }
}

struct SystemFileOps;

impl FileOps for SystemFileOps {}

/// Shift the current log to `.1`, `.1` to `.2`, and drop anything older.
///
/// Returns the renames and removals that were performed, so the caller can
/// keep crash records pointing at a moved session or stop claiming a file
/// that retention dropped.  When the current log does not exist nothing is
/// rotated and no error is returned.  Any failure is returned before the
/// current log is moved or truncated.
///
/// Callers that maintain `crash/last.json` must use [`rotate_for_startup`].
pub fn rotate(path: &Path) -> io::Result<Rotation> {
    let mut rotation = Rotation::default();
    let mut ops = SystemFileOps;
    rotate_inner(path, &mut rotation, &mut ops)?;
    Ok(rotation)
}

fn rotate_inner(
    path: &Path,
    rotation: &mut Rotation,
    ops: &mut impl FileOps,
) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(_) => {}
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return Ok(())
        }
        Err(err) => return Err(err),
    }

    prune_older_backups(path, rotation, ops)?;

    let first = rotated_path(path, 1);
    match fs::symlink_metadata(&first) {
        Ok(_) => {
            if PREVIOUS_SESSIONS > 1 {
                let second = rotated_path(path, 2);
                if remove_if_present(&second, ops)? {
                    rotation.removed.push(second.clone());
                }
                ops.rename(&first, &second)?;
                rotation.renames.push((first.clone(), second));
            } else if remove_if_present(&first, ops)? {
                rotation.removed.push(first.clone());
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }

    let first = rotated_path(path, 1);
    ops.rename(path, &first)?;
    rotation.renames.push((path.to_path_buf(), first));
    Ok(())
}

fn remove_if_present(path: &Path, ops: &mut impl FileOps) -> io::Result<bool> {
    match ops.remove_file(path) {
        Ok(()) => Ok(true),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}

/// Remove backups beyond [`PREVIOUS_SESSIONS`] (for example a stray `.3`).
fn prune_older_backups(
    path: &Path,
    rotation: &mut Rotation,
    ops: &mut impl FileOps,
) -> io::Result<()> {
    let Some(parent) = path.parent() else {
        return Ok(());
    };
    let Some(name) = path.file_name() else {
        return Ok(());
    };
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let prefix = format!("{}.", name.to_string_lossy());
    let entries = match fs::read_dir(parent) {
        Ok(entries) => entries,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(err),
    };
    let mut stale = Vec::new();
    for entry in entries {
        let entry = entry?;
        let entry_name = entry.file_name();
        let text = entry_name.to_string_lossy();
        let Some(suffix) = text.strip_prefix(&prefix) else {
            continue;
        };
        if suffix.is_empty() || !suffix.bytes().all(|byte| byte.is_ascii_digit()) {
            continue;
        }
        let Ok(index) = suffix.parse::<usize>() else {
            continue;
        };
        if index > PREVIOUS_SESSIONS {
            stale.push((index, entry.path()));
        }
    }
    stale.sort_by_key(|(index, _)| *index);
    for (_, path) in stale {
        if remove_if_present(&path, ops)? {
            rotation.removed.push(path);
        }
    }
    Ok(())
}

/// Fallible staged-publication operations with deterministic fault seams.
trait StageOps {
    fn create(&mut self, path: &Path) -> io::Result<fs::File> {
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(path)
    }

    fn write_all(&mut self, file: &mut fs::File, bytes: &[u8]) -> io::Result<()> {
        file.write_all(bytes)
    }

    fn sync_all(&mut self, file: &mut fs::File) -> io::Result<()> {
        file.sync_all()
    }

    fn rename(&mut self, from: &Path, to: &Path) -> io::Result<()> {
        fs::rename(from, to)
    }

    fn remove_stage(&mut self, path: &Path) -> io::Result<()> {
        fs::remove_file(path)
    }
}

struct SystemStageOps;

impl StageOps for SystemStageOps {}

/// Publish a complete record without truncating the live last.json.
///
/// A unique staging file is created in the same directory as the destination
/// with create_new, so this protocol never follows or deletes an unrelated
/// pre-existing file or symlink. Only the stage file it created is cleaned
/// up on failure. The stage is closed and synced before replacement. A write,
/// sync, replacement or cleanup failure never replaces or truncates the old
/// destination; a failed cleanup leaves only the uniquely named stage and the
/// old destination intact for retry.
fn atomic_write_record(path: &Path, text: &str) -> io::Result<()> {
    let mut ops = SystemStageOps;
    atomic_write_record_with(path, text, &mut ops)
}

fn atomic_write_record_with(
    path: &Path,
    text: &str,
    ops: &mut impl StageOps,
) -> io::Result<()> {
    static NEXT_STAGE: AtomicU64 = AtomicU64::new(0);

    let mut last_error = None;
    for _ in 0..32 {
        let nonce = NEXT_STAGE.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let mut name = path
            .file_name()
            .map(|name| name.to_os_string())
            .unwrap_or_else(|| "last.json".into());
        name.push(format!(".{pid}.{nanos}.{nonce}.rotation.tmp"));
        let temporary = path.with_file_name(name);

        let mut file = match ops.create(&temporary) {
            Ok(file) => file,
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
                last_error = Some(err);
                continue;
            }
            Err(err) => return Err(err),
        };

        let write_result = (|| -> io::Result<()> {
            ops.write_all(&mut file, text.as_bytes())?;
            ops.sync_all(&mut file)
        })();
        drop(file);

        if let Err(err) = write_result {
            let _ = ops.remove_stage(&temporary);
            return Err(err);
        }

        match ops.rename(&temporary, path) {
            Ok(()) => return Ok(()),
            Err(err) => {
                let _ = ops.remove_stage(&temporary);
                return Err(err);
            }
        }
    }

    Err(last_error.unwrap_or_else(|| {
        io::Error::new(
            io::ErrorKind::AlreadyExists,
            "cannot allocate a crash-record staging file",
        )
    }))
}

const LOCK_TIMEOUT: Duration = Duration::from_secs(3);

/// Boot-only cross-process ownership for log rotation, session-log opening
/// and safe-start metadata updates.
///
/// The lock lives in the crash directory and is released when this guard is
/// dropped or the process exits. Competing startups wait for a bounded time
/// and then disable logging/skip metadata maintenance instead of mutating
/// shared evidence. The same guard must stay alive across
/// [`rotate_for_startup`](Self::rotate_for_startup) and the caller's
/// create/truncate-open of the new current log, and across the subsequent
/// safe-start `last.json`/`streak.json` read/write/ack sequence.
pub struct StartupLock {
    file: fs::File,
    loader_dir: PathBuf,
    crash_dir: PathBuf,
}

#[cfg(unix)]
fn is_link_or_reparse(_path: &Path, metadata: &fs::Metadata, _allow_wine_alias: bool) -> bool {
    metadata.file_type().is_symlink()
}

#[cfg(unix)]
fn is_directory(metadata: &fs::Metadata) -> bool {
    metadata.is_dir()
}

#[cfg(windows)]
fn running_under_wine() -> bool {
    use std::sync::OnceLock;
    static WINE: OnceLock<bool> = OnceLock::new();
    *WINE.get_or_init(|| {
        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
        let ntdll: [u16; 11] = [
            b'n' as u16, b't' as u16, b'd' as u16, b'l' as u16, b'l' as u16,
            b'.' as u16, b'd' as u16, b'l' as u16, b'l' as u16, 0, 0,
        ];
        // SAFETY: the module name is NUL-terminated and lives for the call.
        let module = unsafe { GetModuleHandleW(ntdll.as_ptr()) };
        if module.is_null() {
            false
        } else {
            use windows_sys::Win32::System::LibraryLoader::GetProcAddress;
            // SAFETY: Wine's ntdll exports this query; a missing export means
            // this is not Wine.
            unsafe { GetProcAddress(module, b"wine_get_version\0".as_ptr()) }.is_some()
        }
    })
}

#[cfg(windows)]
fn reparse_tag(path: &Path) -> Option<u32> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::Storage::FileSystem::{FindClose, FindFirstFileW, WIN32_FIND_DATAW};
    let mut wide: Vec<u16> = path.as_os_str().encode_wide().collect();
    wide.push(0);
    // SAFETY: all-zero is a valid initial value for WIN32_FIND_DATAW.
    let mut data: WIN32_FIND_DATAW = unsafe { core::mem::zeroed() };
    // SAFETY: `wide` is NUL-terminated and lives for the call.
    let handle = unsafe { FindFirstFileW(wide.as_ptr(), &mut data) };
    if handle == INVALID_HANDLE_VALUE {
        return None;
    }
    // SAFETY: `handle` was returned by FindFirstFileW and is closed once.
    unsafe { FindClose(handle) };
    Some(data.dwReserved0)
}

#[cfg(any(windows, test))]
fn classify_reparse(
    attributes: u32,
    file_type_is_symlink: bool,
    tag: Option<u32>,
    allow_wine_alias: bool,
    under_wine: bool,
) -> bool {
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xA000_0003;
    if under_wine {
        // Wine maps bwrap/drive mount points to MOUNT_POINT directories
        // while Unix symlinks are LX_SYMLINK reparse entries. Accept only a
        // mount-point directory alias for components up to loader_dir;
        // reject all other tags and any uncertain metadata fallback.
        if let Some(tag) = tag {
            if tag != 0 {
                // A non-zero tag is accepted only for a mount-point
                // directory alias where allow_wine_alias is true.
                return !(allow_wine_alias
                    && tag == IO_REPARSE_TAG_MOUNT_POINT
                    && attributes & FILE_ATTRIBUTE_DIRECTORY != 0);
            }
            // Tag 0 returns a normal/target entry; fall through so an
            // uncertain metadata reparse/symlink flag still rejects.
        }
    }
    file_type_is_symlink || (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
}

#[cfg(windows)]
fn is_link_or_reparse(path: &Path, metadata: &fs::Metadata, allow_wine_alias: bool) -> bool {
    use std::os::windows::fs::MetadataExt;
    let under_wine = running_under_wine();
    let tag = if under_wine { reparse_tag(path) } else { None };
    classify_reparse(
        metadata.file_attributes(),
        metadata.file_type().is_symlink(),
        tag,
        allow_wine_alias,
        under_wine,
    )
}

#[cfg(windows)]
fn is_directory(metadata: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    // Under Wine, Rust classifies the bwrap mount point as a symlink
    // `FileType`, so `Metadata::is_dir()` is false even though its
    // directory attribute is set; use the directory attribute directly.
    (metadata.file_attributes() & FILE_ATTRIBUTE_DIRECTORY) != 0
}

#[cfg(not(any(unix, windows)))]
fn is_link_or_reparse(_path: &Path, metadata: &fs::Metadata, _allow_wine_alias: bool) -> bool {
    metadata.file_type().is_symlink()
}

#[cfg(not(any(unix, windows)))]
fn is_directory(metadata: &fs::Metadata) -> bool {
    metadata.is_dir()
}

fn crash_dir_for(path: &Path) -> io::Result<PathBuf> {
    let parent = path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "run log has no parent directory",
        )
    })?;
    Ok(parent.join("crash"))
}

fn invalid_metadata_path(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

/// Check one existing path prefix without following a linked leaf. Returns
/// whether the path exists; a missing prefix means later components cannot
/// exist yet.
fn check_existing_component(path: &Path, allow_wine_alias: bool) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => {
            if is_link_or_reparse(path, &metadata, allow_wine_alias) {
                return Err(invalid_metadata_path("path contains a symlink/reparse component"));
            }
            Ok(true)
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}

/// Validate every existing ancestor and the leaf of an absolute loader path.
/// Wine's own bwrap/drive mount alias is accepted only for components leading
/// to `loader_dir`; all other symlink/reparse components are refused.
fn validate_path_components(path: &Path, allow_wine_alias: bool) -> io::Result<()> {
    if path.as_os_str().is_empty() {
        return Err(invalid_metadata_path("path is empty"));
    }
    let mut current = PathBuf::new();
    let mut saw_normal = false;
    for part in path.components() {
        match part {
            Component::Prefix(_) | Component::RootDir => {
                current.push(part.as_os_str());
            }
            Component::CurDir => {}
            Component::ParentDir => {
                return Err(invalid_metadata_path("path contains parent traversal"));
            }
            Component::Normal(name) => {
                current.push(name);
                saw_normal = true;
                if !check_existing_component(&current, allow_wine_alias)? {
                    break;
                }
            }
        }
    }
    if !saw_normal {
        return Err(invalid_metadata_path("path has no loader-owned component"));
    }
    Ok(())
}

/// Validate components below an already-validated loader directory. No Wine
/// mount alias is accepted below `loader_dir`.
fn validate_relative_components(
    loader_dir: &Path,
    relative: &Path,
    allow_wine_alias: bool,
) -> io::Result<()> {
    if relative.as_os_str().is_empty() {
        return Err(invalid_metadata_path("path has no metadata component"));
    }
    if relative.components().any(|part| {
        matches!(
            part,
            Component::Prefix(_) | Component::RootDir | Component::ParentDir
        )
    }) {
        return Err(invalid_metadata_path("path is outside the loader directory"));
    }
    let mut current = loader_dir.to_path_buf();
    for part in relative.components() {
        match part {
            Component::CurDir => {}
            Component::Normal(name) => {
                current.push(name);
                if !check_existing_component(&current, allow_wine_alias)? {
                    break;
                }
            }
            Component::Prefix(_) | Component::RootDir | Component::ParentDir => {
                return Err(invalid_metadata_path("path is outside the loader directory"));
            }
        }
    }
    Ok(())
}

/// Whether the crash handler must use `CREATE_NEW` so it cannot follow or
/// overwrite an existing destination. Under Wine, existing Unix file
/// symlinks are resolved by Win32 before metadata APIs can distinguish them;
/// refusing to overwrite an existing file and using `CREATE_NEW` for a missing
/// one keeps the handler from writing through a link. Native Windows keeps
/// `CREATE_ALWAYS` after the boot-time link validation.
pub(crate) fn crash_record_requires_create_new() -> bool {
    #[cfg(windows)]
    {
        running_under_wine()
    }
    #[cfg(not(windows))]
    {
        false
    }
}

/// Under Wine an existing crash-record leaf cannot be proven not to be a
/// Unix file symlink through Win32 metadata; fail closed by refusing the
/// report target rather than letting the handler open it.
pub(crate) fn wine_existing_crash_record_is_uncertain(path: &Path) -> bool {
    #[cfg(windows)]
    {
        running_under_wine() && fs::symlink_metadata(path).is_ok()
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        false
    }
}

/// Validate the boot-time crash-report destination (and its loader ancestry)
/// before the exception handler precomputes it. A linked `last.json`, crash
/// directory or ancestor refuses the report target instead of writing through
/// the link.
pub(crate) fn validate_report_destination(
    log_path: &Path,
    record_path: &Path,
) -> io::Result<()> {
    let loader_dir = log_path.parent().ok_or_else(|| {
        invalid_metadata_path("run log has no parent directory")
    })?;
    validate_path_components(loader_dir, true)?;
    let relative = record_path
        .strip_prefix(loader_dir)
        .map_err(|_| invalid_metadata_path("report path is outside the loader directory"))?;
    if relative.components().next().map(|part| part.as_os_str()) != Some("crash".as_ref()) {
        return Err(invalid_metadata_path("report path is not in crash/"));
    }
    validate_relative_components(loader_dir, relative, false)?;
    Ok(())
}

/// Create/open the crash directory without traversing an existing symlink or
/// reparse point. The full loader path and crash leaf are checked before any
/// lock file is created.
fn ensure_owned_crash_dir(log_path: &Path, crash_dir: &Path) -> io::Result<()> {
    let loader_dir = log_path.parent().ok_or_else(|| {
        invalid_metadata_path("run log has no parent directory")
    })?;
    validate_path_components(loader_dir, true)?;
    match fs::symlink_metadata(loader_dir) {
        Ok(metadata) if !is_directory(&metadata) => {
            return Err(invalid_metadata_path("loader directory is not a directory"));
        }
        Ok(_) => {}
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(loader_dir)?;
            validate_path_components(loader_dir, true)?;
            let metadata = fs::symlink_metadata(loader_dir)?;
            if is_link_or_reparse(loader_dir, &metadata, true) || !is_directory(&metadata) {
                return Err(invalid_metadata_path("loader directory is a link/reparse point"));
            }
        }
        Err(err) => return Err(err),
    }
    let relative_crash = crash_dir.strip_prefix(loader_dir).map_err(|_| {
        invalid_metadata_path("crash directory is outside the loader directory")
    })?;
    if relative_crash != Path::new("crash") {
        return Err(invalid_metadata_path("crash directory is not the owned crash leaf"));
    }
    validate_relative_components(loader_dir, relative_crash, false)?;
    match fs::symlink_metadata(crash_dir) {
        Ok(metadata) if !is_directory(&metadata) => {
            Err(invalid_metadata_path("crash directory is a link/reparse point"))
        }
        Ok(_) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            // The parent was verified above, so create only this directory and
            // recheck it rather than create_dir_all through a new link.
            fs::create_dir(crash_dir)?;
            validate_relative_components(loader_dir, relative_crash, false)?;
            let metadata = fs::symlink_metadata(crash_dir)?;
            if is_link_or_reparse(crash_dir, &metadata, false) || !is_directory(&metadata) {
                return Err(invalid_metadata_path("crash directory is a link/reparse point"));
            }
            Ok(())
        }
        Err(err) => Err(err),
    }
}

fn open_owned_lock_file(loader_dir: &Path, path: &Path) -> io::Result<fs::File> {
    let relative = path.strip_prefix(loader_dir).map_err(|_| {
        invalid_metadata_path("startup lock is outside the loader directory")
    })?;
    if relative != Path::new("crash/.rotation.lock") {
        return Err(invalid_metadata_path("startup lock is not the owned lock leaf"));
    }
    validate_relative_components(loader_dir, relative, false)?;
    match fs::symlink_metadata(path) {
        Ok(metadata) if is_link_or_reparse(path, &metadata, false) || !metadata.file_type().is_file() => {
            Err(invalid_metadata_path("startup lock is a link/reparse point"))
        }
        Ok(_) => OpenOptions::new().read(true).write(true).open(path),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            match OpenOptions::new()
                .read(true)
                .write(true)
                .create_new(true)
                .open(path)
            {
                Ok(file) => Ok(file),
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
                    validate_relative_components(loader_dir, relative, false)?;
                    let metadata = fs::symlink_metadata(path)?;
                    if is_link_or_reparse(path, &metadata, false)
                        || !metadata.file_type().is_file()
                    {
                        return Err(invalid_metadata_path(
                            "startup lock is a link/reparse point",
                        ));
                    }
                    OpenOptions::new().read(true).write(true).open(path)
                }
                Err(err) => Err(err),
            }
        }
        Err(err) => Err(err),
    }
}

impl StartupLock {
    /// Acquire startup ownership for the loader directory of `log_path`.
    pub fn acquire(log_path: &Path) -> io::Result<Self> {
        Self::acquire_for(log_path, LOCK_TIMEOUT)
    }

    fn acquire_for(log_path: &Path, timeout: Duration) -> io::Result<Self> {
        let crash_dir = crash_dir_for(log_path)?;
        ensure_owned_crash_dir(log_path, &crash_dir)?;
        let loader_dir = log_path
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_default();
        let path = crash_dir.join(".rotation.lock");
        let file = open_owned_lock_file(&loader_dir, &path)?;
        let deadline = Instant::now() + timeout;
        loop {
            match file.try_lock() {
                Ok(()) => {
                    return Ok(Self { file, loader_dir, crash_dir });
                }
                Err(fs::TryLockError::WouldBlock) => {
                    if Instant::now() >= deadline {
                        return Err(io::Error::new(
                            io::ErrorKind::WouldBlock,
                            "another startup owns the run logs",
                        ));
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(fs::TryLockError::Error(err)) => return Err(err),
            }
        }
    }

    /// Whether this ownership guard belongs to `log_path`'s loader directory.
    pub fn is_for(&self, log_path: &Path) -> bool {
        crash_dir_for(log_path)
            .map(|crash_dir| crash_dir == self.crash_dir)
            .unwrap_or(false)
    }

    fn check_scope(&self, path: &Path) -> io::Result<()> {
        if self.is_for(path) {
            Ok(())
        } else {
            Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "startup lock belongs to a different loader directory",
            ))
        }
    }

    fn check_metadata_scope(&self, path: &Path) -> io::Result<()> {
        let invalid = || {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "path is not an owned loader metadata file",
            )
        };
        if path == self.loader_dir
            || path
                .components()
                .any(|part| matches!(part, Component::ParentDir))
        {
            return Err(invalid());
        }
        let relative = path.strip_prefix(&self.loader_dir).map_err(|_| invalid())?;
        let allowed = relative == Path::new("crash/last.json")
            || relative == Path::new("crash/streak.json")
            || relative == Path::new("crash/safe-start.json")
            || relative == Path::new("config/state.json");
        if !allowed {
            return Err(invalid());
        }
        // Recheck loader_dir itself and every existing ancestor, then each
        // metadata component including the leaf. A missing prefix is fine for
        // a not-yet-created metadata file, but an existing symlink/reparse is
        // refused before any read/write/remove. Concurrent replacement
        // between this preflight and the operation remains a documented
        // check/use race (see docs/api/loader.md).
        validate_path_components(&self.loader_dir, true).map_err(|_| invalid())?;
        validate_relative_components(&self.loader_dir, relative, false).map_err(|_| invalid())?;
        Ok(())
    }

    /// Rotate and reconcile crash-record claims while this ownership is held.
    pub fn rotate_for_startup(&self, path: &Path) -> io::Result<()> {
        let mut ops = SystemFileOps;
        self.rotate_for_startup_with(path, &mut ops)
    }

    fn rotate_for_startup_with(
        &self,
        path: &Path,
        ops: &mut impl FileOps,
    ) -> io::Result<()> {
        self.check_scope(path)?;
        let record_path = self.crash_dir.join("last.json");
        // Rotation reads and replaces last.json directly through ops; enforce
        // the same intended-path/symlink/reparse scope as metadata accessors.
        self.check_metadata_scope(&record_path)?;

        let claim = match fs::read_to_string(&record_path) {
            Ok(text) => crate::safeboot::managed_log_claim(&text, path)?,
            Err(err) if err.kind() == io::ErrorKind::NotFound => None,
            Err(err) => return Err(err),
        };

        let protected = if let Some(claim) = claim {
            let existed = session_exists(&claim.source)?;

            // Prepare and commit the safe state BEFORE any log mutation.
            let cleared = claim.with_log(None)?;
            self.check_metadata_scope(&record_path)?;
            ops.publish_record(&record_path, &cleared)?;

            Some((claim, existed))
        } else {
            None
        };

        let mut rotation = Rotation::default();

        // Do not use ? here. Successfully completed operations still matter
        // when a later remove or rename fails.
        let rotation_result = rotate_inner(path, &mut rotation, ops);

        if let Some((claim, existed)) = protected {
            if let Some(destination) =
                surviving_session(&claim.source, existed, &rotation)
            {
                // Do not manufacture a surviving claim for a vanished source.
                // If this check itself fails, the published record is already
                // safely detached.
                if session_exists(&destination)? {
                    let updated = claim.with_log(Some(&destination))?;
                    self.check_metadata_scope(&record_path)?;
                    ops.publish_record(&record_path, &updated)?;
                }
            }
        }

        rotation_result
    }

    /// Rotate the old session and then run `open` for the new current log
    /// while retaining ownership.
    ///
    /// The closure is called only after rotation succeeds and must perform the
    /// caller's create/truncate-open. Returning the guard to the caller keeps
    /// competing startups out across the open and any following safe-start
    /// metadata transaction.
    pub fn rotate_then<T>(
        &self,
        path: &Path,
        open: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        let mut ops = SystemFileOps;
        self.rotate_then_with(path, &mut ops, open)
    }

    fn rotate_then_with<T>(
        &self,
        path: &Path,
        ops: &mut impl FileOps,
        open: impl FnOnce() -> io::Result<T>,
    ) -> io::Result<T> {
        self.rotate_for_startup_with(path, ops)?;
        open()
    }

    /// Read safe-start metadata only while this startup ownership is held and
    /// only from inside the owned loader directory.
    pub fn read_metadata(&self, path: &Path) -> io::Result<String> {
        self.check_metadata_scope(path)?;
        fs::read_to_string(path)
    }

    /// Atomically replace safe-start metadata only while ownership is held and
    /// only inside the owned loader directory.
    pub fn write_metadata(&self, path: &Path, text: &str) -> io::Result<()> {
        self.check_metadata_scope(path)?;
        atomic_write_record(path, text)
    }

    /// Remove safe-start metadata only while ownership is held and only inside
    /// the owned loader directory.
    pub fn remove_metadata(&self, path: &Path) -> io::Result<()> {
        self.check_metadata_scope(path)?;
        fs::remove_file(path)
    }
}

impl Drop for StartupLock {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

/// True only for an existing regular session file. Missing evidence is not
/// permission to attach a record to whatever later occupies that name.
fn session_exists(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_file() => Ok(true),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "managed crash-log source is not a regular file",
        )),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}

fn paths_match(left: &Path, right: &Path) -> bool {
    let left = left.to_string_lossy();
    let right = right.to_string_lossy();
    crate::safeboot::same_log_path(&left, &right)
}

/// Derive the surviving location of the original session, not the identity
/// of whichever file now occupies its original pathname.
///
/// Rotation removes older sessions before moving newer ones into their
/// slots. Removal therefore takes precedence over subsequent name reuse.
fn surviving_session(
    source: &Path,
    existed: bool,
    rotation: &Rotation,
) -> Option<PathBuf> {
    if !existed || rotation.removed.iter().any(|path| paths_match(path, source)) {
        return None;
    }

    let mut location = source.to_path_buf();
    for (old, new) in &rotation.renames {
        if paths_match(&location, old) {
            location = new.clone();
        }
    }
    Some(location)
}

/// One-shot rotation with crash-record identity protection.
///
/// This compatibility wrapper acquires and releases ownership for the rotation
/// only. Callers that open a session log or keep crash reporting alive must
/// retain a [`StartupLock`] and use its methods instead.
pub fn rotate_for_startup(path: &Path) -> io::Result<()> {
    let lock = StartupLock::acquire(path)?;
    lock.rotate_for_startup(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static NEXT: AtomicUsize = AtomicUsize::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new() -> Self {
            let id = NEXT.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "pndm-logfile-{}-{id}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }

        fn log(&self) -> PathBuf {
            self.0.join("PandemoniumLoader.log")
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn launch(dir: &TempDir, text: &str) -> io::Result<Rotation> {
        let log = dir.log();
        let rotation = rotate(&log)?;
        fs::write(&log, text)?;
        Ok(rotation)
    }

    fn previous(dir: &TempDir, index: usize) -> PathBuf {
        rotated_path(&dir.log(), index)
    }

    #[derive(Default)]
    struct Faults {
        lock_current: Option<PathBuf>,
        fail_rename_from: Option<PathBuf>,
        fail_remove: Option<PathBuf>,
        fail_publication: Option<usize>,
        publications: usize,
    }

    impl Faults {
        fn blocked() -> io::Error {
            io::Error::new(
                io::ErrorKind::PermissionDenied,
                "injected sharing or publication failure",
            )
        }
    }

    impl FileOps for Faults {
        fn remove_file(&mut self, path: &Path) -> io::Result<()> {
            if self.fail_remove.as_deref() == Some(path) {
                return Err(Self::blocked());
            }
            fs::remove_file(path)
        }

        fn rename(&mut self, from: &Path, to: &Path) -> io::Result<()> {
            if self.lock_current.as_deref() == Some(from)
                || self.fail_rename_from.as_deref() == Some(from)
            {
                return Err(Self::blocked());
            }
            fs::rename(from, to)
        }

        fn publish_record(&mut self, path: &Path, text: &str) -> io::Result<()> {
            self.publications += 1;
            if self.fail_publication == Some(self.publications) {
                return Err(Self::blocked());
            }
            atomic_write_record(path, text)
        }
    }

    fn last_json(dir: &TempDir) -> PathBuf {
        dir.0.join("crash").join("last.json")
    }

    fn seed_sessions(dir: &TempDir) {
        fs::write(dir.log(), "SESSION-C").unwrap();
        fs::write(previous(dir, 1), "SESSION-B").unwrap();
        fs::write(previous(dir, 2), "SESSION-A").unwrap();
    }

    fn write_record(dir: &TempDir, log: &Path) {
        let record = crate::safeboot::CrashRecord {
            time: 1_700_000_000,
            code: 0xc000_0005,
            step: "test-step".to_string(),
            detail: "original crash evidence".to_string(),
            mod_id: "test-mod".to_string(),
            log: log.to_string_lossy().into_owned(),
            acknowledged: false,
        };
        let path = last_json(dir);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, record.to_json()).unwrap();
    }

    fn read_record(dir: &TempDir) -> crate::safeboot::CrashRecord {
        let text = fs::read_to_string(last_json(dir)).unwrap();
        crate::safeboot::CrashRecord::parse(&text).unwrap()
    }

    fn marker(path: &Path) -> String {
        fs::read_to_string(path).unwrap()
    }

    #[test]
    fn legacy_partial_rotation_loses_session_identity() {
        for initial_slot in [1, 2] {
            let dir = TempDir::new();
            seed_sessions(&dir);
            write_record(&dir, &previous(&dir, initial_slot));

            let mut ops = Faults {
                lock_current: Some(dir.log()),
                ..Faults::default()
            };
            let mut discarded = Rotation::default();
            assert!(rotate_inner(&dir.log(), &mut discarded, &mut ops).is_err());
            drop(discarded);

            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert!(!previous(&dir, 1).exists());
            assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
            let record = read_record(&dir);
            let claimed = PathBuf::from(&record.log);
            if initial_slot == 1 {
                assert!(!claimed.exists());
            } else {
                assert_eq!(marker(&claimed), "SESSION-B");
            }

            let rotation = rotate(&dir.log()).unwrap();
            let record_path = last_json(&dir);
            let text = fs::read_to_string(&record_path).unwrap();
            if let Some(updated) = crate::safeboot::retarget_record_log(
                &text,
                &rotation.renames,
                &rotation.removed,
            ) {
                fs::write(&record_path, updated).unwrap();
            }
            fs::write(dir.log(), "SESSION-D").unwrap();
            let claimed = PathBuf::from(read_record(&dir).log);
            if initial_slot == 1 {
                assert_eq!(marker(&claimed), "SESSION-C");
                assert_ne!(marker(&claimed), "SESSION-B");
            } else {
                assert_eq!(marker(&claimed), "SESSION-B");
                assert_ne!(marker(&claimed), "SESSION-A");
            }
        }
    }

    fn assert_claim(dir: &TempDir, expected: Option<(&Path, &str)>) {
        let record = read_record(dir);
        assert_eq!(record.time, 1_700_000_000);
        assert_eq!(record.code, 0xc000_0005);
        assert_eq!(record.step, "test-step");
        assert_eq!(record.detail, "original crash evidence");
        assert_eq!(record.mod_id, "test-mod");
        assert!(!record.acknowledged);
        match expected {
            Some((path, contents)) => {
                assert_eq!(PathBuf::from(&record.log), path);
                assert_eq!(marker(Path::new(&record.log)), contents);
            }
            None => assert!(record.log.is_empty()),
        }
    }

    fn startup_open_with(
        dir: &TempDir,
        text: &str,
        ops: &mut impl FileOps,
        open: impl FnOnce() -> io::Result<()>,
    ) -> io::Result<()> {
        let lock = StartupLock::acquire(&dir.log())?;
        lock.rotate_then_with(&dir.log(), ops, || {
            open()?;
            fs::write(dir.log(), text)
        })
    }

    fn startup_launch(
        dir: &TempDir,
        text: &str,
        ops: &mut impl FileOps,
    ) -> io::Result<()> {
        startup_open_with(dir, text, ops, || Ok(()))
    }

    #[test]
    fn startup_partial_rotation_keeps_first_session_identity_on_retry() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));

        let mut ops = Faults {
            lock_current: Some(dir.log()),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert!(!previous(&dir, 1).exists());
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        for _ in 0..3 {
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert!(!previous(&dir, 1).exists());
            assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));
        }

        ops.lock_current = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        startup_launch(&dir, "SESSION-E", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-C");
        assert_claim(&dir, None);
        assert!(!previous(&dir, 3).exists());
    }

    #[test]
    fn startup_partial_rotation_clears_removed_second_immediately() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 2));

        let mut ops = Faults {
            lock_current: Some(dir.log()),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert!(!previous(&dir, 1).exists());
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);

        for _ in 0..3 {
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert_claim(&dir, None);
        }

        ops.lock_current = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_locked_current_retains_its_own_claim() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &dir.log());

        let mut ops = Faults {
            lock_current: Some(dir.log()),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_claim(&dir, Some((&dir.log(), "SESSION-C")));

        ops.lock_current = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_claim(&dir, Some((&previous(&dir, 1), "SESSION-C")));
    }

    #[test]
    fn startup_failed_initial_publication_changes_no_log_files() {
        for slot in [1, 2] {
            let dir = TempDir::new();
            seed_sessions(&dir);
            write_record(&dir, &previous(&dir, slot));
            let original = fs::read(last_json(&dir)).unwrap();
            let mut ops = Faults {
                fail_publication: Some(1),
                ..Faults::default()
            };
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert_eq!(fs::read(last_json(&dir)).unwrap(), original);
            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
            assert_eq!(marker(&previous(&dir, 2)), "SESSION-A");
            let expected = if slot == 1 {
                "SESSION-B"
            } else {
                "SESSION-A"
            };
            assert_claim(&dir, Some((&previous(&dir, slot), expected)));
        }
    }

    #[test]
    fn startup_failed_final_publication_leaves_safe_empty_claim() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults {
            fail_publication: Some(2),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert!(!dir.log().exists());
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
        assert_eq!(ops.publications, 2);

        startup_launch(&dir, "SESSION-E", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-E");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_failed_rotation_and_failed_reconciliation_stay_truthful() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults {
            lock_current: Some(dir.log()),
            fail_publication: Some(2),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
        assert_eq!(ops.publications, 2);

        ops.lock_current = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_failed_removal_does_not_disown_existing_second() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 2));
        let mut ops = Faults {
            fail_remove: Some(previous(&dir, 2)),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-A")));

        ops.fail_remove = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_failed_first_rename_accounts_for_completed_removal() {
        for slot in [1, 2] {
            let dir = TempDir::new();
            seed_sessions(&dir);
            write_record(&dir, &previous(&dir, slot));
            let mut ops = Faults {
                fail_rename_from: Some(previous(&dir, 1)),
                ..Faults::default()
            };
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
            assert!(!previous(&dir, 2).exists());
            if slot == 1 {
                assert_claim(&dir, Some((&previous(&dir, 1), "SESSION-B")));
            } else {
                assert_claim(&dir, None);
            }

            ops.fail_rename_from = None;
            startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
            if slot == 1 {
                assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));
            } else {
                assert_claim(&dir, None);
            }
        }
    }

    #[test]
    fn startup_partial_pruning_reconciles_only_completed_removals() {
        for claimed_slot in [3, 9] {
            let dir = TempDir::new();
            seed_sessions(&dir);
            fs::write(previous(&dir, 3), "SESSION-OLD-3").unwrap();
            fs::write(previous(&dir, 9), "SESSION-OLD-9").unwrap();
            write_record(&dir, &previous(&dir, claimed_slot));
            let mut ops = Faults {
                fail_remove: Some(previous(&dir, 9)),
                ..Faults::default()
            };
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert!(!previous(&dir, 3).exists());
            assert_eq!(marker(&previous(&dir, 9)), "SESSION-OLD-9");
            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
            assert_eq!(marker(&previous(&dir, 2)), "SESSION-A");
            if claimed_slot == 3 {
                assert_claim(&dir, None);
            } else {
                assert_claim(&dir, Some((&previous(&dir, 9), "SESSION-OLD-9")));
            }

            ops.fail_remove = None;
            startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
            assert!(!previous(&dir, 3).exists());
            assert!(!previous(&dir, 9).exists());
            assert_claim(&dir, None);
        }
    }

    #[test]
    fn startup_missing_first_cannot_claim_reused_first() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        fs::remove_file(previous(&dir, 1)).unwrap();
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-A");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_missing_second_cannot_claim_first_moved_into_second() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        fs::remove_file(previous(&dir, 2)).unwrap();
        write_record(&dir, &previous(&dir, 2));
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_missing_current_cannot_claim_new_current() {
        let dir = TempDir::new();
        write_record(&dir, &dir.log());
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_missing_current_preserves_existing_backup_claim() {
        let dir = TempDir::new();
        fs::write(previous(&dir, 2), "SESSION-A").unwrap();
        write_record(&dir, &previous(&dir, 2));
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-A")));
    }

    #[test]
    fn startup_malformed_metadata_is_not_overwritten_or_rotated() {
        for malformed in [
            "",
            "{",
            "null",
            "{}",
            r#"{"time":1,"code":23,"log":42}"#,
            r#"{"time":1,"code":4294967296,"log":"x"}"#,
        ] {
            let dir = TempDir::new();
            seed_sessions(&dir);
            let record = last_json(&dir);
            fs::create_dir_all(record.parent().unwrap()).unwrap();
            fs::write(&record, malformed).unwrap();
            let mut ops = Faults::default();
            assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
            assert_eq!(fs::read_to_string(&record).unwrap(), malformed);
            assert_eq!(marker(&dir.log()), "SESSION-C");
            assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
            assert_eq!(marker(&previous(&dir, 2)), "SESSION-A");
            assert_eq!(ops.publications, 0);
        }
    }

    #[test]
    fn startup_unreadable_metadata_is_not_treated_as_absent() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        fs::create_dir_all(last_json(&dir)).unwrap();
        let mut ops = Faults::default();
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert!(last_json(&dir).is_dir());
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-B");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-A");
        assert_eq!(ops.publications, 0);
    }

    #[test]
    fn startup_absent_record_preserves_normal_bounded_rotation() {
        let dir = TempDir::new();
        let mut ops = Faults::default();
        for session in ["SESSION-A", "SESSION-B", "SESSION-C", "SESSION-D"] {
            startup_launch(&dir, session, &mut ops).unwrap();
        }
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert!(!previous(&dir, 3).exists());
        assert!(!last_json(&dir).exists());
        assert_eq!(ops.publications, 0);
    }

    #[test]
    fn startup_unrelated_record_is_byte_for_byte_unchanged() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        let unrelated = dir.0.join("another-loader.log");
        fs::write(&unrelated, "OTHER-SESSION").unwrap();
        write_record(&dir, &unrelated);
        let original = fs::read(last_json(&dir)).unwrap();
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(fs::read(last_json(&dir)).unwrap(), original);
        assert_eq!(ops.publications, 0);
        assert_eq!(marker(&unrelated), "OTHER-SESSION");
    }

    #[test]
    fn startup_preserves_acknowledgement_and_unknown_record_fields() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let path = last_json(&dir);
        let mut before: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        before["acknowledged"] = serde_json::Value::Bool(true);
        before["future_field"] =
            serde_json::Value::String("must survive log rotation".to_string());
        fs::write(&path, serde_json::to_string(&before).unwrap()).unwrap();

        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        let after: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        before["log"] = serde_json::Value::String(
            previous(&dir, 2).to_string_lossy().into_owned(),
        );
        assert_eq!(after, before);
        assert!(read_record(&dir).acknowledged);
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
    }

    #[test]
    fn startup_interrupted_after_invalidation_never_revives_a_claim() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let record_path = last_json(&dir);
        let original = fs::read_to_string(&record_path).unwrap();
        let claim = crate::safeboot::managed_log_claim(&original, &dir.log())
            .unwrap()
            .unwrap();
        atomic_write_record(&record_path, &claim.with_log(None).unwrap()).unwrap();
        fs::remove_file(previous(&dir, 2)).unwrap();
        fs::rename(previous(&dir, 1), previous(&dir, 2)).unwrap();
        assert_claim(&dir, None);
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");

        let mut fresh_ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut fresh_ops).unwrap();
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_detached_crash_claim_stays_empty_on_successful_retry() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, Path::new(""));
        let original = fs::read(last_json(&dir)).unwrap();
        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(fs::read(last_json(&dir)).unwrap(), original);
        let record = read_record(&dir);
        assert_eq!(record.log, "");
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert!(!previous(&dir, 3).exists());

        // Another successful startup still cannot attach the empty claim to the
        // newly rotated bytes.
        startup_launch(&dir, "SESSION-E", &mut ops).unwrap();
        assert_eq!(fs::read(last_json(&dir)).unwrap(), original);
        assert_eq!(read_record(&dir).log, "");
        assert_eq!(marker(&dir.log()), "SESSION-E");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-C");
        assert!(!previous(&dir, 3).exists());
    }

    #[test]
    fn failed_rotation_new_crash_detached_claim_survives_retry() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults {
            lock_current: Some(dir.log()),
            ..Faults::default()
        };
        assert!(startup_launch(&dir, "SESSION-D", &mut ops).is_err());
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        // Model a new crash during the failed startup after the loader opened
        // no session log: its claim is empty while metadata/safe-start fields
        // are still written.
        write_record(&dir, Path::new(""));
        let crashed = fs::read(last_json(&dir)).unwrap();
        let record = read_record(&dir);
        assert_eq!(record.log, "");
        assert!(!record.acknowledged);

        ops.lock_current = None;
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(fs::read(last_json(&dir)).unwrap(), crashed);
        assert_eq!(read_record(&dir).log, "");
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert!(!previous(&dir, 3).exists());
    }

    #[test]
    fn startup_stale_staging_files_are_ignored_and_preserved() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let fixed = last_json(&dir).with_file_name("last.json.rotation.tmp");
        fs::create_dir_all(&fixed).unwrap();
        fs::write(fixed.join("unrelated"), "keep me").unwrap();
        #[cfg(unix)]
        let link_target = dir.0.join("unrelated-target");
        #[cfg(unix)]
        {
            fs::write(&link_target, "must not be followed").unwrap();
            std::os::unix::fs::symlink(&link_target, dir.0.join("last.json.link.tmp"))
                .unwrap();
        }

        let mut ops = Faults::default();
        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));
        assert!(fixed.is_dir());
        assert_eq!(marker(&fixed.join("unrelated")), "keep me");
        #[cfg(unix)]
        assert_eq!(marker(&link_target), "must not be followed");
        let leftovers: Vec<_> = fs::read_dir(dir.0.join("crash"))
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".rotation.tmp"))
            .collect();
        assert_eq!(leftovers, vec!["last.json.rotation.tmp".to_string()]);
    }

    #[test]
    fn atomic_record_publication_failure_removes_only_its_stage() {
        let dir = TempDir::new();
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let destination = crash.join("last.json");
        fs::create_dir(&destination).unwrap();
        let before: Vec<_> = fs::read_dir(&crash)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert!(atomic_write_record(&destination, "{}").is_err());
        assert!(destination.is_dir());
        let after: Vec<_> = fs::read_dir(&crash)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(after.len(), before.len());
        assert!(!after
            .iter()
            .any(|name| name.to_string_lossy().contains("rotation.tmp")));
    }

    #[derive(Default)]
    struct StageFaults {
        fail_create: bool,
        create_collisions: usize,
        fail_write: bool,
        fail_sync: bool,
        fail_rename: bool,
        fail_cleanup: bool,
    }

    impl StageFaults {
        fn blocked() -> io::Error {
            Faults::blocked()
        }
    }

    impl StageOps for StageFaults {
        fn create(&mut self, path: &Path) -> io::Result<fs::File> {
            if self.create_collisions > 0 {
                self.create_collisions -= 1;
                return Err(io::Error::new(io::ErrorKind::AlreadyExists, "injected collision"));
            }
            if self.fail_create {
                return Err(Self::blocked());
            }
            OpenOptions::new().write(true).create_new(true).open(path)
        }

        fn write_all(&mut self, file: &mut fs::File, bytes: &[u8]) -> io::Result<()> {
            if self.fail_write {
                return Err(Self::blocked());
            }
            file.write_all(bytes)
        }

        fn sync_all(&mut self, file: &mut fs::File) -> io::Result<()> {
            if self.fail_sync {
                return Err(Self::blocked());
            }
            file.sync_all()
        }

        fn rename(&mut self, from: &Path, to: &Path) -> io::Result<()> {
            if self.fail_rename {
                return Err(Self::blocked());
            }
            fs::rename(from, to)
        }

        fn remove_stage(&mut self, path: &Path) -> io::Result<()> {
            if self.fail_cleanup {
                return Err(Self::blocked());
            }
            fs::remove_file(path)
        }
    }

    fn stage_leftovers(dir: &Path) -> Vec<String> {
        fs::read_dir(dir)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".rotation.tmp"))
            .collect()
    }

    #[test]
    fn atomic_publication_write_sync_rename_failures_retain_old_and_retry() {
        let dir = TempDir::new();
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let record = crash.join("last.json");

        for fault in 0..3 {
            fs::write(&record, "old complete record").unwrap();
            let mut ops = StageFaults::default();
            match fault {
                0 => ops.fail_write = true,
                1 => ops.fail_sync = true,
                _ => ops.fail_rename = true,
            }
            assert!(atomic_write_record_with(&record, "new record", &mut ops).is_err());
            assert_eq!(fs::read_to_string(&record).unwrap(), "old complete record");
            assert!(stage_leftovers(&crash).is_empty());

            let mut retry = StageFaults::default();
            atomic_write_record_with(&record, "new record", &mut retry).unwrap();
            assert_eq!(fs::read_to_string(&record).unwrap(), "new record");
            assert!(stage_leftovers(&crash).is_empty());
        }
    }

    #[test]
    fn atomic_publication_cleanup_failure_retains_old_and_retry_publishes() {
        for fault in 0..3 {
            let dir = TempDir::new();
            let crash = dir.0.join("crash");
            fs::create_dir_all(&crash).unwrap();
            let record = crash.join("last.json");
            fs::write(&record, "old complete record").unwrap();
            let mut ops = StageFaults {
                fail_cleanup: true,
                fail_write: fault == 0,
                fail_sync: fault == 1,
                fail_rename: fault == 2,
                ..StageFaults::default()
            };
            assert!(atomic_write_record_with(&record, "new record", &mut ops).is_err());
            assert_eq!(fs::read_to_string(&record).unwrap(), "old complete record");
            assert_eq!(stage_leftovers(&crash).len(), 1);

            // Retrying with working cleanup publishes without deleting an
            // unrelated/abandoned stage from the failed attempt.
            let mut retry = StageFaults::default();
            atomic_write_record_with(&record, "retried record", &mut retry).unwrap();
            assert_eq!(fs::read_to_string(&record).unwrap(), "retried record");
            assert_eq!(stage_leftovers(&crash).len(), 1);
        }
    }

    #[test]
    fn atomic_publication_create_failure_and_collision_exhaustion_retain_old() {
        let dir = TempDir::new();
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let record = crash.join("last.json");
        fs::write(&record, "old complete record").unwrap();

        let mut fail_create = StageFaults {
            fail_create: true,
            ..StageFaults::default()
        };
        assert!(atomic_write_record_with(&record, "new", &mut fail_create).is_err());
        assert_eq!(fs::read_to_string(&record).unwrap(), "old complete record");
        assert!(stage_leftovers(&crash).is_empty());

        let mut exhausted = StageFaults {
            create_collisions: 32,
            ..StageFaults::default()
        };
        let err = atomic_write_record_with(&record, "new", &mut exhausted).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read_to_string(&record).unwrap(), "old complete record");
        assert!(stage_leftovers(&crash).is_empty());

        let mut retried = StageFaults {
            create_collisions: 2,
            ..StageFaults::default()
        };
        atomic_write_record_with(&record, "new", &mut retried).unwrap();
        assert_eq!(fs::read_to_string(&record).unwrap(), "new");
        assert!(stage_leftovers(&crash).is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn full_rotation_refuses_symlink_record_and_crash_directory_before_mutation() {
        let dir = TempDir::new();
        let outside = TempDir::new();
        seed_sessions(&dir);
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let outside_record = outside.0.join("outside-record.json");
        let record = crate::safeboot::CrashRecord {
            time: 1_700_000_000,
            code: 0xc000_0005,
            step: "outside-record".into(),
            detail: "outside record".into(),
            mod_id: "outside".into(),
            log: previous(&dir, 1).to_string_lossy().into_owned(),
            acknowledged: false,
        };
        let original_target = record.to_json();
        fs::write(&outside_record, &original_target).unwrap();
        std::os::unix::fs::symlink(&outside_record, crash.join("last.json")).unwrap();
        let seed_current = fs::read(dir.log()).unwrap();
        let seed_first = fs::read(previous(&dir, 1)).unwrap();
        let seed_second = fs::read(previous(&dir, 2)).unwrap();

        let lock = StartupLock::acquire(&dir.log()).unwrap();
        let mut ops = Faults::default();
        let mut opened = false;
        assert!(lock
            .rotate_then_with(&dir.log(), &mut ops, || -> io::Result<()> {
                opened = true;
                Ok(())
            })
            .is_err());
        assert!(!opened);
        assert_eq!(fs::read(dir.log()).unwrap(), seed_current);
        assert_eq!(fs::read(previous(&dir, 1)).unwrap(), seed_first);
        assert_eq!(fs::read(previous(&dir, 2)).unwrap(), seed_second);
        assert_eq!(fs::read_to_string(&outside_record).unwrap(), original_target);
        assert_eq!(ops.publications, 0);
        assert!(crash.join("last.json").symlink_metadata().unwrap().file_type().is_symlink());

        // Existing linked crash directory: lock acquisition fails before
        // creating .rotation.lock or any loader log in the linked directory.
        let linked = TempDir::new();
        let outside_crash = TempDir::new();
        fs::write(linked.log(), "SESSION-C").unwrap();
        std::os::unix::fs::symlink(&outside_crash.0, linked.0.join("crash")).unwrap();
        let before: Vec<_> = fs::read_dir(&outside_crash.0)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert!(StartupLock::acquire(&linked.log()).is_err());
        assert!(rotate_for_startup(&linked.log()).is_err());
        let after: Vec<_> = fs::read_dir(&outside_crash.0)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(after.len(), before.len());
        assert!(!outside_crash.0.join(".rotation.lock").exists());
        assert_eq!(marker(&linked.log()), "SESSION-C");
        assert!(!linked.0.join("crash/last.json").exists());
    }

    #[cfg(unix)]
    #[test]
    fn startup_lock_refuses_symlinked_lock_file() {
        let dir = TempDir::new();
        let outside = TempDir::new();
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let target = outside.0.join("lock-target");
        fs::write(&target, "outside lock target").unwrap();
        std::os::unix::fs::symlink(&target, crash.join(".rotation.lock")).unwrap();
        assert!(StartupLock::acquire(&dir.log()).is_err());
        assert_eq!(marker(&target), "outside lock target");
    }

    #[test]
    fn wine_reparse_classification_only_accepts_mount_point_directory_aliases_up_to_loader_dir() {
        const REPARSE: u32 = 0x400;
        const DIRECTORY: u32 = 0x10;
        const MOUNT_POINT: u32 = 0xA000_0003;
        const LX_SYMLINK: u32 = 0xA000_001D;
        const SYMLINK: u32 = 0xA000_000C;

        // Native Windows always rejects reparse points/symlinks.
        assert!(classify_reparse(REPARSE | DIRECTORY, false, Some(MOUNT_POINT), true, false));
        assert!(classify_reparse(0, true, Some(LX_SYMLINK), true, false));
        assert!(!classify_reparse(0, false, Some(0), true, false));

        // Wine accepts only MOUNT_POINT directory aliases for components up
        // to loader_dir (allow=true).
        assert!(!classify_reparse(REPARSE | DIRECTORY, true, Some(MOUNT_POINT), true, true));
        // A mount boundary below loader_dir (allow=false) is refused.
        assert!(classify_reparse(REPARSE | DIRECTORY, true, Some(MOUNT_POINT), false, true));
        // A mount-point tag without the directory attribute is refused.
        assert!(classify_reparse(REPARSE, true, Some(MOUNT_POINT), true, true));
        // Actual links and every other tag are refused even where an alias
        // would be allowed.
        assert!(classify_reparse(REPARSE | DIRECTORY, true, Some(LX_SYMLINK), true, true));
        assert!(classify_reparse(REPARSE | DIRECTORY, true, Some(SYMLINK), true, true));
        assert!(classify_reparse(REPARSE | DIRECTORY, true, Some(0xA000_0009), true, true));
        // Uncertain tag 0 falls back to metadata flags and stays fail-closed.
        assert!(classify_reparse(REPARSE | DIRECTORY, true, Some(0), true, true));
        assert!(classify_reparse(REPARSE, false, None, true, true));
        // Normal entries reported with tag 0 are accepted.
        assert!(!classify_reparse(0, false, Some(0), false, true));
        assert!(!classify_reparse(DIRECTORY, false, Some(0), false, true));
    }

    #[cfg(unix)]
    #[test]
    fn startup_lock_and_rotation_refuse_symlinked_loader_directory_and_ancestors() {
        use std::os::unix::fs::symlink;

        // Loader directory itself is a symlink: refuse before creating the
        // lock or touching the linked crash directory.
        let root = TempDir::new();
        let outside = TempDir::new();
        fs::create_dir_all(outside.0.join("crash")).unwrap();
        let linked_loader = root.0.join("loader");
        symlink(&outside.0, &linked_loader).unwrap();
        let log = linked_loader.join("PandemoniumLoader.log");
        assert!(StartupLock::acquire(&log).is_err());
        assert!(rotate_for_startup(&log).is_err());
        assert!(!outside.0.join("crash/.rotation.lock").exists());
        assert!(!outside.0.join("crash/last.json").exists());

        // An ancestor of the loader directory is a symlink: still refused
        // before lock creation or rotation in the real tree.
        let root2 = TempDir::new();
        let real = root2.0.join("real");
        fs::create_dir_all(real.join("loader/crash")).unwrap();
        symlink(&real, root2.0.join("alias")).unwrap();
        let ancestor_log = root2.0.join("alias/loader/PandemoniumLoader.log");
        assert!(StartupLock::acquire(&ancestor_log).is_err());
        assert!(rotate_for_startup(&ancestor_log).is_err());
        assert!(!real.join("loader/crash/.rotation.lock").exists());
        assert!(!real.join("loader/crash/last.json").exists());
    }

    #[cfg(unix)]
    #[test]
    fn metadata_scope_rechecks_loader_directory_after_ownership_acquired() {
        use std::os::unix::fs::symlink;

        let dir = TempDir::new();
        let outside = TempDir::new();
        fs::create_dir_all(dir.0.join("crash")).unwrap();
        fs::create_dir_all(dir.0.join("config")).unwrap();
        fs::write(dir.log(), "SESSION").unwrap();
        fs::create_dir_all(outside.0.join("crash")).unwrap();
        let outside_record = outside.0.join("crash/last.json");
        fs::write(&outside_record, "outside complete record").unwrap();

        let lock = StartupLock::acquire(&dir.log()).unwrap();
        let record = last_json(&dir);
        let moved = dir.0.with_extension("moved");
        fs::rename(&dir.0, &moved).unwrap();
        symlink(&outside.0, &dir.0).unwrap();

        // The lock was acquired before loader_dir became a symlink; every
        // scoped metadata operation must recheck loader_dir itself and refuse.
        assert!(lock.read_metadata(&record).is_err());
        assert!(lock.write_metadata(&record, "changed").is_err());
        assert!(lock.remove_metadata(&record).is_err());
        let mut ops = Faults::default();
        let mut opened = false;
        assert!(lock
            .rotate_then_with(&dir.log(), &mut ops, || -> io::Result<()> {
                opened = true;
                Ok(())
            })
            .is_err());
        assert!(!opened);
        assert_eq!(ops.publications, 0);
        assert_eq!(marker(&outside_record), "outside complete record");

        fs::remove_file(&dir.0).unwrap();
        fs::rename(&moved, &dir.0).unwrap();
        drop(lock);
    }

    #[test]
    fn startup_metadata_accessors_enforce_intended_paths_and_symlink_scope() {
        let dir = TempDir::new();
        let outside = TempDir::new();
        let lock = StartupLock::acquire(&dir.log()).unwrap();
        let crash = dir.0.join("crash");
        let config = dir.0.join("config");
        fs::create_dir_all(&crash).unwrap();
        fs::create_dir_all(&config).unwrap();
        let outside_metadata = outside.0.join("outside.txt");
        fs::write(&outside_metadata, "outside").unwrap();

        for invalid in [
            outside_metadata.clone(),
            dir.0.join("config").join("..").join("..").join("outside.txt"),
            dir.0.join("PandemoniumLoader.log"),
            dir.0.join("config").join("other.json"),
            dir.0.join("crash").join("last.json.bak"),
            dir.0.join("crash"),
            dir.0.join("other").join("last.json"),
            dir.0.join("config").join("State.json"),
            dir.0.join("crash").join("LAST.json"),
            PathBuf::from("/last.json"),
            PathBuf::from("crash/last.json"),
        ] {
            assert!(lock.read_metadata(&invalid).is_err(), "{invalid:?}");
            assert!(lock.write_metadata(&invalid, "changed").is_err(), "{invalid:?}");
            assert!(lock.remove_metadata(&invalid).is_err(), "{invalid:?}");
        }
        assert_eq!(marker(&outside_metadata), "outside");
        assert!(!dir.0.join("other").exists());
        assert!(!config.join("State.json").exists());
        assert!(!crash.join("LAST.json").exists());

        for allowed in [
            crash.join("last.json"),
            crash.join("streak.json"),
            crash.join("safe-start.json"),
            config.join("state.json"),
        ] {
            lock.write_metadata(&allowed, "{\"ok\":true}").unwrap();
            assert_eq!(lock.read_metadata(&allowed).unwrap(), "{\"ok\":true}");
            lock.remove_metadata(&allowed).unwrap();
            assert!(!allowed.exists());
        }

        #[cfg(unix)]
        {
            // A metadata-file symlink and an intermediate-directory symlink are
            // both refused without touching their targets.
            let second = TempDir::new();
            let second_lock = StartupLock::acquire(&second.log()).unwrap();
            fs::create_dir_all(second.0.join("crash")).unwrap();
            fs::create_dir_all(second.0.join("config")).unwrap();
            let target = outside.0.join("target.txt");
            fs::write(&target, "symlink target").unwrap();
            let linked_record = second.0.join("crash").join("last.json");
            std::os::unix::fs::symlink(&target, &linked_record).unwrap();
            assert!(second_lock.read_metadata(&linked_record).is_err());
            assert!(second_lock.write_metadata(&linked_record, "changed").is_err());
            assert!(second_lock.remove_metadata(&linked_record).is_err());
            assert_eq!(marker(&target), "symlink target");

            let third = TempDir::new();
            fs::create_dir_all(third.0.join("crash")).unwrap();
            let outside_config = outside.0.join("config");
            fs::create_dir_all(&outside_config).unwrap();
            let state = outside_config.join("state.json");
            fs::write(&state, "state target").unwrap();
            std::os::unix::fs::symlink(&outside_config, third.0.join("config")).unwrap();
            let third_lock = StartupLock::acquire(&third.log()).unwrap();
            let traversing = third.0.join("config").join("state.json");
            assert!(third_lock.read_metadata(&traversing).is_err());
            assert!(third_lock.write_metadata(&traversing, "changed").is_err());
            assert!(third_lock.remove_metadata(&traversing).is_err());
            assert_eq!(marker(&state), "state target");
        }
    }

    #[test]
    fn refused_rotation_then_safe_start_preserves_malformed_metadata() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        let crash = dir.0.join("crash");
        fs::create_dir_all(&crash).unwrap();
        let record = last_json(&dir);
        let streak = crash.join("streak.json");
        fs::write(&record, "{malformed-record").unwrap();
        fs::write(&streak, "{malformed-streak").unwrap();
        let seed_current = fs::read(dir.log()).unwrap();

        let owner = StartupLock::acquire(&dir.log()).unwrap();
        let mut ops = Faults::default();
        let mut opened = false;
        assert!(owner
            .rotate_then_with(&dir.log(), &mut ops, || -> io::Result<()> {
                opened = true;
                Ok(())
            })
            .is_err());
        assert!(!opened);
        assert_eq!(fs::read(dir.log()).unwrap(), seed_current);
        assert_eq!(marker(&record), "{malformed-record");
        assert_eq!(marker(&streak), "{malformed-streak");

        // Full startup safe_start runs under the same owner lock after refused
        // rotation; unusable metadata refuses all writes/removal/ack.
        let inspection = crate::safeboot::prepare_checked_safe_start(&owner, &record, &streak).unwrap();
        assert!(!inspection.metadata_valid);
        assert_eq!(marker(&record), "{malformed-record");
        assert_eq!(marker(&streak), "{malformed-streak");
        let _ = opened;
    }

    #[test]
    fn safe_start_refuses_malformed_streak_without_acknowledging_record() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let crash = dir.0.join("crash");
        let streak = crash.join("streak.json");
        fs::write(&streak, "not-json").unwrap();
        let record = last_json(&dir);

        let owner = StartupLock::acquire(&dir.log()).unwrap();
        let mut ops = Faults::default();
        owner
            .rotate_then_with(&dir.log(), &mut ops, || fs::write(dir.log(), "SESSION-D"))
            .unwrap();
        let pending = fs::read(&record).unwrap();
        let inspection = crate::safeboot::prepare_checked_safe_start(&owner, &record, &streak).unwrap();
        assert!(!inspection.metadata_valid);
        assert_eq!(marker(&streak), "not-json");
        assert_eq!(fs::read(&record).unwrap(), pending);
        assert!(!read_record(&dir).acknowledged);
        assert!(!previous(&dir, 3).exists());
    }

    #[test]
    fn concurrent_startups_hold_ownership_across_rotation_and_open() {
        use std::sync::mpsc;

        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));

        let (in_open_tx, in_open_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let (a_done_tx, a_done_rx) = mpsc::channel();
        let a_log = dir.log();
        let a_record = last_json(&dir);
        let first = std::thread::spawn(move || {
            let lock = StartupLock::acquire(&a_log).unwrap();
            let mut ops = Faults::default();
            let result = lock.rotate_then_with(&a_log, &mut ops, || {
                // The first startup is in the real rotation->open window.
                assert!(!a_log.exists());
                assert_eq!(marker(&rotated_path(&a_log, 1)), "SESSION-C");
                assert_eq!(marker(&rotated_path(&a_log, 2)), "SESSION-B");
                let record_text = fs::read_to_string(&a_record).unwrap();
                let record = crate::safeboot::CrashRecord::parse(&record_text).unwrap();
                assert_eq!(PathBuf::from(&record.log), rotated_path(&a_log, 2));
                assert_eq!(marker(Path::new(&record.log)), "SESSION-B");
                in_open_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                fs::write(&a_log, "SESSION-D")
            });
            a_done_tx.send(()).unwrap();
            result
        });

        in_open_rx.recv().unwrap();
        let (b_started_tx, b_started_rx) = mpsc::channel();
        let (b_done_tx, b_done_rx) = mpsc::channel();
        let b_log = dir.log();
        let second = std::thread::spawn(move || {
            b_started_tx.send(()).unwrap();
            let lock = StartupLock::acquire(&b_log).unwrap();
            let mut ops = Faults::default();
            let result = lock.rotate_then_with(&b_log, &mut ops, || {
                fs::write(&b_log, "SESSION-E")
            });
            b_done_tx.send(()).unwrap();
            result
        });

        b_started_rx.recv().unwrap();
        std::thread::sleep(Duration::from_millis(100));
        assert!(b_done_rx.try_recv().is_err());
        // The second startup cannot rotate or truncate while the first holds
        // ownership between rotation and opening the new current log.
        assert!(!dir.log().exists());
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        release_tx.send(()).unwrap();
        a_done_rx.recv().unwrap();
        assert!(first.join().unwrap().is_ok());
        b_done_rx.recv().unwrap();
        assert!(second.join().unwrap().is_ok());

        assert_eq!(marker(&dir.log()), "SESSION-E");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-C");
        assert!(!previous(&dir, 3).exists());
        assert_claim(&dir, None);
    }

    #[test]
    fn startup_partial_rotation_does_not_open_or_truncate_current() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults {
            lock_current: Some(dir.log()),
            ..Faults::default()
        };
        let mut open_called = false;
        assert!(startup_open_with(&dir, "SESSION-D", &mut ops, || {
            open_called = true;
            Ok(())
        })
        .is_err());
        assert!(!open_called);
        assert_eq!(marker(&dir.log()), "SESSION-C");
        assert!(!previous(&dir, 1).exists());
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));
    }

    #[test]
    fn startup_open_failure_after_rotation_reconciles_and_retry_recovers() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let mut ops = Faults::default();
        assert!(startup_open_with(&dir, "SESSION-D", &mut ops, || {
            Err(Faults::blocked())
        })
        .is_err());
        assert!(!dir.log().exists());
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        startup_launch(&dir, "SESSION-D", &mut ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));
    }

    fn safe_start_update_under_lock(
        log_path: &Path,
        record_path: &Path,
        streak_path: &Path,
        processed: &AtomicUsize,
    ) {
        let lock = StartupLock::acquire(log_path).unwrap();
        safe_start_update_locked(&lock, record_path, streak_path, processed);
    }

    fn safe_start_update_locked(
        lock: &StartupLock,
        record_path: &Path,
        streak_path: &Path,
        processed: &AtomicUsize,
    ) {
        use crate::safeboot::{self, CrashRecord, Streak};

        let record = lock
            .read_metadata(record_path)
            .ok()
            .and_then(|text| CrashRecord::parse(&text));
        let unacknowledged = record.filter(|record| !record.acknowledged);
        let previous = lock
            .read_metadata(streak_path)
            .ok()
            .and_then(|text| Streak::parse(&text));
        let streak = safeboot::next_streak(
            previous.as_ref(),
            unacknowledged.as_ref().map(|record| record.culprit()),
        );
        if unacknowledged.is_some() {
            processed.fetch_add(1, Ordering::Relaxed);
        }
        match &streak {
            Some(streak) => lock
                .write_metadata(streak_path, &streak.to_json())
                .unwrap(),
            None => match lock.remove_metadata(streak_path) {
                Ok(()) => {}
                Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                Err(err) => panic!("cannot remove streak: {err}"),
            },
        }
        if unacknowledged.is_some() {
            // Widen the decision/dialog/ack window; ownership must keep a
            // competing startup from processing the same crash again.
            std::thread::sleep(Duration::from_millis(80));
        }
        if let Some(acked) = lock
            .read_metadata(record_path)
            .ok()
            .and_then(|text| safeboot::acknowledge(&text))
        {
            lock.write_metadata(record_path, &acked).unwrap();
        }
    }

    fn try_safe_start_update(
        log_path: &Path,
        record_path: &Path,
        streak_path: &Path,
        processed: &AtomicUsize,
        timeout: Duration,
    ) -> bool {
        let Ok(lock) = StartupLock::acquire_for(log_path, timeout) else {
            return false;
        };
        safe_start_update_locked(&lock, record_path, streak_path, processed);
        true
    }

    #[test]
    fn concurrent_safe_start_metadata_updates_are_serialized() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &dir.log());
        let processed = std::sync::Arc::new(AtomicUsize::new(0));
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let log = dir.log();
        let record = last_json(&dir);
        let streak = dir.0.join("crash").join("streak.json");
        let mut threads = Vec::new();
        for _ in 0..2 {
            let (log, record, streak) = (log.clone(), record.clone(), streak.clone());
            let (processed, barrier) = (processed.clone(), barrier.clone());
            threads.push(std::thread::spawn(move || {
                barrier.wait();
                safe_start_update_under_lock(&log, &record, &streak, &processed);
            }));
        }
        for thread in threads {
            thread.join().unwrap();
        }
        assert_eq!(processed.load(Ordering::Relaxed), 1);
        let record = read_record(&dir);
        assert!(record.acknowledged);
        assert_eq!(record.log, dir.log().to_string_lossy());
        assert!(!streak.exists());
    }

    #[test]
    fn post_start_ownership_blocks_competing_startup_until_process_exit() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let record_path = last_json(&dir);
        let streak_path = dir.0.join("crash").join("streak.json");

        // Process owner completes rotation/open and safe-start, then keeps its
        // StartupLock in process-lifetime state after safe_start/worker return.
        let owner = StartupLock::acquire(&dir.log()).unwrap();
        let mut ops = Faults::default();
        owner
            .rotate_then_with(&dir.log(), &mut ops, || fs::write(dir.log(), "SESSION-D"))
            .unwrap();
        let processed = AtomicUsize::new(0);
        safe_start_update_locked(&owner, &record_path, &streak_path, &processed);
        assert_eq!(processed.load(Ordering::Relaxed), 1);
        assert_eq!(marker(&dir.log()), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        let record_after_safe_start = read_record(&dir);
        assert_eq!(PathBuf::from(&record_after_safe_start.log), previous(&dir, 2));
        assert_eq!(marker(Path::new(&record_after_safe_start.log)), "SESSION-B");
        assert!(record_after_safe_start.acknowledged);
        let current = fs::read(dir.log()).unwrap();
        let record = fs::read(&record_path).unwrap();
        let streak = fs::read(&streak_path).unwrap();

        // A competing launch after safe-start (while the owner's game/crash
        // reporting is still active) cannot rotate the delete-shared current
        // log or touch the owner's record/streak.
        let competing_processed = AtomicUsize::new(0);
        assert!(!try_safe_start_update(
            &dir.log(),
            &record_path,
            &streak_path,
            &competing_processed,
            Duration::from_millis(50),
        ));
        assert_eq!(competing_processed.load(Ordering::Relaxed), 0);
        assert_eq!(fs::read(dir.log()).unwrap(), current);
        assert_eq!(fs::read(&record_path).unwrap(), record);
        assert_eq!(fs::read(&streak_path).unwrap(), streak);
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");

        // Only after the process ownership ends can the next startup rotate.
        drop(owner);
        let mut next_ops = Faults::default();
        startup_launch(&dir, "SESSION-E", &mut next_ops).unwrap();
        assert_eq!(marker(&dir.log()), "SESSION-E");
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-D");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-C");
        let record_after_next = read_record(&dir);
        assert!(record_after_next.log.is_empty());
        assert!(record_after_next.acknowledged);
    }

    #[test]
    fn competing_startup_cannot_mutate_metadata_while_owner_acknowledges() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        let record_path = last_json(&dir);
        let streak_path = dir.0.join("crash").join("streak.json");

        let owner = StartupLock::acquire(&dir.log()).unwrap();
        let mut ops = Faults::default();
        owner
            .rotate_then_with(&dir.log(), &mut ops, || fs::write(dir.log(), "SESSION-D"))
            .unwrap();
        // Owner has written the streak and is paused in its safe-start dialog
        // before acknowledging the crash record. Ownership remains held.
        let record = owner
            .read_metadata(&record_path)
            .ok()
            .and_then(|text| crate::safeboot::CrashRecord::parse(&text))
            .unwrap();
        assert!(!record.acknowledged);
        let streak = crate::safeboot::next_streak(
            None,
            Some(record.culprit()),
        )
        .unwrap();
        owner
            .write_metadata(&streak_path, &streak.to_json())
            .unwrap();
        let pending_record = fs::read(&record_path).unwrap();
        let pending_streak = fs::read(&streak_path).unwrap();

        // A competing launch cannot enter safe-start, double-process the
        // streak or overwrite/acknowledge the pending record.
        let competing_processed = AtomicUsize::new(0);
        assert!(!try_safe_start_update(
            &dir.log(),
            &record_path,
            &streak_path,
            &competing_processed,
            Duration::from_millis(50),
        ));
        assert_eq!(competing_processed.load(Ordering::Relaxed), 0);
        assert_eq!(fs::read(&record_path).unwrap(), pending_record);
        assert_eq!(fs::read(&streak_path).unwrap(), pending_streak);
        assert!(!read_record(&dir).acknowledged);
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");

        // The owner completes its own acknowledgement.
        let acked = crate::safeboot::acknowledge(
            &owner.read_metadata(&record_path).unwrap(),
        )
        .unwrap();
        owner.write_metadata(&record_path, &acked).unwrap();
        assert!(read_record(&dir).acknowledged);
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert!(!previous(&dir, 3).exists());
    }

    #[test]
    fn rotate_for_startup_wrapper_holds_and_releases_process_scope() {
        let dir = TempDir::new();
        seed_sessions(&dir);
        write_record(&dir, &previous(&dir, 1));
        rotate_for_startup(&dir.log()).unwrap();
        assert_eq!(marker(&previous(&dir, 1)), "SESSION-C");
        assert_eq!(marker(&previous(&dir, 2)), "SESSION-B");
        assert_claim(&dir, Some((&previous(&dir, 2), "SESSION-B")));

        let lock = StartupLock::acquire(&dir.log()).unwrap();
        assert!(lock.is_for(&dir.log()));
        let other = TempDir::new();
        assert!(!lock.is_for(&other.log()));
        let mut ops = Faults::default();
        assert!(lock
            .rotate_then_with(&dir.log(), &mut ops, || Err::<(), _>(Faults::blocked()))
            .is_err());
        assert!(!dir.log().exists());
    }

    #[test]
    fn startup_lock_scope_cannot_be_reused_for_another_loader_directory() {
        let first = TempDir::new();
        let second = TempDir::new();
        let lock = StartupLock::acquire(&first.log()).unwrap();
        assert!(lock.rotate_for_startup(&second.log()).is_err());
        assert!(!second.log().exists());
        assert!(!second.0.join("crash").exists());
    }

    #[test]
    fn zero_sessions_rotates_without_old_files() {
        let dir = TempDir::new();
        assert_eq!(rotate(&dir.log()).unwrap(), Rotation::default());
        assert!(!dir.log().exists());
        assert!(!previous(&dir, 1).exists());
        launch(&dir, "session 1").unwrap();
        assert_eq!(fs::read_to_string(dir.log()).unwrap(), "session 1");
        assert!(!previous(&dir, 1).exists());
        assert!(!previous(&dir, 2).exists());
    }

    #[test]
    fn one_session_becomes_first_previous() {
        let dir = TempDir::new();
        fs::write(dir.log(), "session 1").unwrap();
        let rotation = launch(&dir, "session 2").unwrap();
        assert_eq!(
            rotation,
            Rotation {
                renames: vec![(dir.log(), previous(&dir, 1))],
                removed: Vec::new(),
            }
        );
        assert_eq!(fs::read_to_string(dir.log()).unwrap(), "session 2");
        assert_eq!(fs::read_to_string(previous(&dir, 1)).unwrap(), "session 1");
        assert!(!previous(&dir, 2).exists());
    }

    #[test]
    fn two_sessions_shift_without_losing_evidence() {
        let dir = TempDir::new();
        fs::write(dir.log(), "session 1").unwrap();
        fs::write(previous(&dir, 1), "session 0").unwrap();
        let rotation = launch(&dir, "session 2").unwrap();
        assert_eq!(
            rotation,
            Rotation {
                renames: vec![
                    (previous(&dir, 1), previous(&dir, 2)),
                    (dir.log(), previous(&dir, 1)),
                ],
                removed: Vec::new(),
            }
        );
        assert_eq!(fs::read_to_string(dir.log()).unwrap(), "session 2");
        assert_eq!(fs::read_to_string(previous(&dir, 1)).unwrap(), "session 1");
        assert_eq!(fs::read_to_string(previous(&dir, 2)).unwrap(), "session 0");
    }

    #[test]
    fn four_launches_keep_current_and_two_previous_in_order() {
        let dir = TempDir::new();
        launch(&dir, "session 1").unwrap();
        launch(&dir, "session 2").unwrap();
        launch(&dir, "session 3").unwrap();
        launch(&dir, "session 4").unwrap();
        assert_eq!(fs::read_to_string(dir.log()).unwrap(), "session 4");
        assert_eq!(fs::read_to_string(previous(&dir, 1)).unwrap(), "session 3");
        assert_eq!(fs::read_to_string(previous(&dir, 2)).unwrap(), "session 2");
        assert!(!previous(&dir, 3).exists());
        let mut names: Vec<String> = fs::read_dir(&dir.0)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        assert_eq!(
            names,
            vec![
                "PandemoniumLoader.log".to_string(),
                "PandemoniumLoader.log.1".to_string(),
                "PandemoniumLoader.log.2".to_string(),
            ]
        );
    }

    #[test]
    fn stale_older_backups_are_pruned_and_gaps_are_kept() {
        let dir = TempDir::new();
        fs::write(dir.log(), "current").unwrap();
        fs::write(previous(&dir, 3), "stale 3").unwrap();
        fs::write(previous(&dir, 9), "stale 9").unwrap();
        fs::write(previous(&dir, 2), "older 2").unwrap();
        // `.1` is missing: current becomes `.1` and the existing `.2` stays.
        let rotation = launch(&dir, "next").unwrap();
        assert_eq!(
            rotation.removed,
            vec![previous(&dir, 3), previous(&dir, 9)]
        );
        assert_eq!(rotation.renames, vec![(dir.log(), previous(&dir, 1))]);
        assert_eq!(fs::read_to_string(dir.log()).unwrap(), "next");
        assert_eq!(fs::read_to_string(previous(&dir, 1)).unwrap(), "current");
        assert_eq!(fs::read_to_string(previous(&dir, 2)).unwrap(), "older 2");
        assert!(!previous(&dir, 3).exists());
        assert!(!previous(&dir, 9).exists());
    }

    #[test]
    fn rotation_failure_leaves_current_log_untouched() {
        let dir = TempDir::new();
        fs::write(dir.log(), "old evidence session").unwrap();
        fs::write(previous(&dir, 1), "previous session").unwrap();
        // A directory in the next backup slot cannot be removed or replaced
        // as a file, so rotation must fail before moving the current log.
        fs::create_dir(previous(&dir, 2)).unwrap();
        fs::write(previous(&dir, 2).join("blocker"), "x").unwrap();
        let err = rotate(&dir.log()).unwrap_err();
        assert_ne!(err.kind(), io::ErrorKind::NotFound);
        assert_eq!(
            fs::read_to_string(dir.log()).unwrap(),
            "old evidence session"
        );
    }

    #[cfg(unix)]
    #[test]
    fn unwritable_directory_fails_rotation_without_truncation() {
        use std::os::unix::fs::PermissionsExt;

        let dir = TempDir::new();
        let log = dir.log();
        fs::write(&log, "old evidence session").unwrap();
        fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o500)).unwrap();
        let result = rotate(&log);
        // Running as root can bypass directory permissions; only assert the
        // protected outcome when the filesystem actually enforces them.
        if let Err(err) = result {
            assert_ne!(err.kind(), io::ErrorKind::NotFound);
            fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o700)).unwrap();
            assert_eq!(
                fs::read_to_string(&log).unwrap(),
                "old evidence session"
            );
        } else {
            fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
}
