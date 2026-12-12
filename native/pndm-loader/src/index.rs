//! Filesystem index for the Lua loader.
//!
//! Under Proton every `io.popen`/`os.execute` in the Lua loader opens a console
//! window.  The native loader therefore writes `cache/fsindex.txt` once at
//! startup so the Lua side can answer its directory listings without spawning
//! `cmd.exe`.
//!
//! The file has one entry per line:
//!
//! ```text
//! D<TAB><path relative to GAME_ROOT>
//! F<TAB><path relative to GAME_ROOT><TAB><size>
//! ```
//!
//! Paths always use forward slashes.  Entries cover the direct children of
//! `Mods/` and up to [`MAX_MOD_DEPTH`] levels inside each mod folder, plus the
//! game's `<Project>/Content/Paks/~mods` folder.
//!
//! [`list_dir`] is the process-spawn-free primitive for the native Lua host.

use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};

use pndm_common::LoaderPaths;

/// Levels included below each mod folder (1 = files directly in the mod).
pub const MAX_MOD_DEPTH: usize = 3;

/// One directory entry returned by [`list_dir`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirEntry {
    /// File name only (not the full path).
    pub name: String,
    /// Full path of the entry.
    pub path: PathBuf,
    pub is_dir: bool,
    /// File size in bytes; `0` for directories.
    pub size: u64,
}

/// List a directory with `std::fs` only (no process spawn).
pub fn list_dir(path: &Path) -> io::Result<Vec<DirEntry>> {
    let mut children = read_sorted(path)?;
    let mut out = Vec::with_capacity(children.len());
    for entry in children.drain(..) {
        let file_type = entry.file_type()?;
        let size = if file_type.is_file() {
            entry.metadata()?.len()
        } else {
            0
        };
        out.push(DirEntry {
            name: entry.file_name().to_string_lossy().into_owned(),
            path: entry.path(),
            is_dir: file_type.is_dir(),
            size,
        });
    }
    Ok(out)
}

/// Write `cache/fsindex.txt` below the loader folder, atomically.
///
/// Also makes sure `Mods/`, the loader cache folder and the pak folder exist so
/// the Lua `mkdirs` calls find them already present and never need
/// `os.execute`.
///
/// Returns the number of entries written.  A missing mods/pak folder is not an
/// error: the index then simply contains fewer entries.
pub fn write_fs_index(paths: &LoaderPaths) -> io::Result<usize> {
    let root = paths.game_root();
    let mods = paths.mods_dir();
    let cache_dir = paths.cache_dir();
    fs::create_dir_all(&mods)?;
    fs::create_dir_all(&cache_dir)?;
    if let Some(pak) = paths.pak_dir() {
        let _ = fs::create_dir_all(pak);
    }

    let mut lines = Vec::new();

    if let Some(rel) = relative_path(root, &mods) {
        // Also mark the mods root itself so an empty Mods/ folder is covered.
        lines.push(format!("D\t{rel}"));
    }

    if let Ok(children) = read_sorted(&mods) {
        for entry in children {
            if !entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                continue;
            }
            let Some(rel) = relative_path(root, &entry.path()) else {
                continue;
            };
            lines.push(format!("D\t{rel}"));
            walk_mod(root, &entry.path(), 1, &mut lines);
        }
    }

    if let Some(pak) = paths.pak_dir() {
        if let Ok(children) = read_sorted(&pak) {
            if let Some(rel) = relative_path(root, &pak) {
                // A directory marker keeps an empty ~mods "covered" on the Lua
                // side (otherwise it would spawn a console just to learn that
                // there are no files).
                lines.push(format!("D\t{rel}"));
            }
            for entry in children {
                if entry.file_type().map(|t| t.is_file()).unwrap_or(false) {
                    let Some(rel) = relative_path(root, &entry.path()) else {
                        continue;
                    };
                    let size = entry.metadata().map(|m| m.len()).unwrap_or(0);
                    lines.push(format!("F\t{rel}\t{size}"));
                }
            }
        }
    }

    let count = lines.len();
    lines.sort();
    let mut text = String::with_capacity(lines.iter().map(|l| l.len() + 1).sum());
    for line in &lines {
        text.push_str(line);
        text.push('\n');
    }

    let path = paths.fsindex();
    let tmp = path.with_extension("txt.tmp");
    fs::write(&tmp, text.as_bytes())?;
    // Windows refuses to rename over an existing file.
    match fs::rename(&tmp, &path) {
        Ok(()) => Ok(count),
        Err(first) => {
            let _ = fs::remove_file(&path);
            match fs::rename(&tmp, &path) {
                Ok(()) => Ok(count),
                Err(_) => {
                    let _ = fs::remove_file(&tmp);
                    Err(first)
                }
            }
        }
    }
}

fn read_sorted(path: &Path) -> io::Result<Vec<fs::DirEntry>> {
    let mut children = fs::read_dir(path)?.collect::<Result<Vec<_>, _>>()?;
    children.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    Ok(children)
}

fn walk_mod(root: &Path, dir: &Path, depth: usize, lines: &mut Vec<String>) {
    if depth > MAX_MOD_DEPTH {
        return;
    }
    let Ok(children) = read_sorted(dir) else {
        return;
    };
    for entry in children {
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        let Some(rel) = relative_path(root, &entry.path()) else {
            continue;
        };
        if file_type.is_dir() {
            lines.push(format!("D\t{rel}"));
            walk_mod(root, &entry.path(), depth + 1, lines);
        } else if file_type.is_file() {
            let size = entry.metadata().map(|m| m.len()).unwrap_or(0);
            lines.push(format!("F\t{rel}\t{size}"));
        }
    }
}

/// `GAME_ROOT`-relative path with forward slashes.
fn relative_path(root: &Path, path: &Path) -> Option<String> {
    let rel = path.strip_prefix(root).ok()?;
    let mut out = String::new();
    for component in rel.components() {
        let Component::Normal(part) = component else {
            continue;
        };
        if !out.is_empty() {
            out.push('/');
        }
        out.push_str(&part.to_string_lossy());
    }
    (!out.is_empty()).then_some(out)
}
