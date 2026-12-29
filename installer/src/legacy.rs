//! Detection and backup of an older, different script loader.
//!
//! A legacy install is recognised generically: a proxy DLL named
//! [`LEGACY_PROXY`] next to the game executable whose PE import table names a
//! DLL that lives in a sibling directory below `Binaries/Win64` containing
//! `Mods/mods.txt`. Both the loader directory and the imported DLL are found by
//! scanning; neither is hard-coded.
//!
//! Nothing is deleted. The old loader directory and the proxy DLL are moved to
//! `<game>/<Project>/Binaries/Win64/PandemoniumLoader/legacy-backup-<timestamp>/`, so the user can
//! recover them if they change their mind.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::discovery::bin64_dir;
use crate::error::{Context, Error, Result};

/// Proxy DLL used by the older script loader.  The literal is required to find
/// the file; it is not used as a product or folder name anywhere else.
pub const LEGACY_PROXY: &str = "dwmapi.dll";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LegacyInstall {
    pub proxy: PathBuf,
    pub directory: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LegacyBackup {
    /// Where the old loader directory and proxy DLL were moved.
    pub backup_dir: PathBuf,
    pub proxy_moved: bool,
    pub directory_moved: bool,
}

impl LegacyInstall {
    /// The old loader folder's name, for display.
    pub fn directory_name(&self) -> String {
        self.directory
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| self.directory.display().to_string())
    }
}

/// Return the legacy install for `root`, if `Binaries/Win64` still has both the
/// proxy DLL and a sibling loader directory whose `Mods/mods.txt` exists and
/// which contains a DLL imported by the proxy.
pub fn detect(root: &Path) -> Option<LegacyInstall> {
    let win64 = bin64_dir(root);
    let proxy = win64.join(LEGACY_PROXY);
    if !proxy.is_file() {
        return None;
    }

    let proxy_bytes = std::fs::read(&proxy).ok()?;
    let imports = pe_imports(&proxy_bytes);
    if imports.is_empty() {
        return None;
    }
    let imports: BTreeSet<String> = imports
        .into_iter()
        .map(|name| name.to_ascii_lowercase())
        .collect();

    let mut candidates = std::fs::read_dir(&win64)
        .ok()?
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .filter(|path| path.join("Mods").join("mods.txt").is_file())
        .filter(|path| directory_has_imported_dll(path, &imports))
        .collect::<Vec<_>>();
    candidates.sort();

    let directory = candidates.into_iter().next()?;
    Some(LegacyInstall { proxy, directory })
}

fn directory_has_imported_dll(dir: &Path, imports: &BTreeSet<String>) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return false;
    };
    entries.flatten().any(|entry| {
        let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
        imports.contains(&name) && entry.path().is_file()
    })
}

/// Move the proxy DLL and the old loader directory into a backup under
/// `<game>/<Project>/Binaries/Win64/PandemoniumLoader/`.  User mods live in
/// `<game root>/Mods`, not
/// here, so they are untouched.
pub fn remove(
    root: &Path,
    legacy: &LegacyInstall,
    progress: &mut dyn FnMut(&str, f32),
) -> Result<LegacyBackup> {
    let win64 = bin64_dir(root);
    if !legacy.proxy.starts_with(&win64)
        || !legacy.directory.starts_with(&win64)
        || legacy.directory == win64
    {
        return Err(Error::new(
            "Refusing to move a legacy path outside Binaries/Win64.",
        ));
    }

    let loader_dir = crate::discovery::loader_dir(root);
    std::fs::create_dir_all(&loader_dir)
        .context(|| format!("Could not create {}", loader_dir.display()))?;
    let backup_dir = unique_backup_dir(&loader_dir);

    progress("Moving the legacy proxy DLL to a backup", 0.2);
    let proxy_moved = if legacy.proxy.is_file() {
        let name = legacy
            .proxy
            .file_name()
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(LEGACY_PROXY));
        move_path(&legacy.proxy, &backup_dir.join(name))?;
        true
    } else {
        false
    };

    progress("Moving the old loader folder to a backup", 0.55);
    let directory_moved = if legacy.directory.is_dir() {
        let name = legacy
            .directory
            .file_name()
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("legacy-loader"));
        move_path(&legacy.directory, &backup_dir.join(name))?;
        true
    } else {
        false
    };

    if !proxy_moved && !directory_moved {
        let _ = std::fs::remove_dir(&backup_dir);
    }
    progress("Done", 1.0);
    Ok(LegacyBackup {
        backup_dir,
        proxy_moved,
        directory_moved,
    })
}

fn unique_backup_dir(base: &Path) -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    for attempt in 0..1000 {
        let name = if attempt == 0 {
            format!("legacy-backup-{stamp}")
        } else {
            format!("legacy-backup-{stamp}-{attempt}")
        };
        let candidate = base.join(name);
        if !candidate.exists() {
            return candidate;
        }
    }
    base.join(format!("legacy-backup-{stamp}-{}", std::process::id()))
}

/// Rename `from` to `to`, falling back to copy + delete when the rename fails
/// (for example when the backup is on another filesystem).
fn move_path(from: &Path, to: &Path) -> Result<()> {
    if let Some(parent) = to.parent() {
        std::fs::create_dir_all(parent)
            .context(|| format!("Could not create {}", parent.display()))?;
    }
    if std::fs::rename(from, to).is_ok() {
        return Ok(());
    }

    if let Err(err) = copy_path(from, to) {
        if to.is_dir() {
            let _ = std::fs::remove_dir_all(to);
        } else {
            let _ = std::fs::remove_file(to);
        }
        return Err(Error::new(format!(
            "Could not copy {} to {}: {err}",
            from.display(),
            to.display()
        )));
    }
    let removed = if from.is_dir() {
        std::fs::remove_dir_all(from)
    } else {
        std::fs::remove_file(from)
    };
    removed.context(|| {
        format!(
            "Copied {} to the backup, but could not remove the original",
            from.display()
        )
    })
}

fn copy_path(from: &Path, to: &Path) -> std::io::Result<()> {
    let metadata = std::fs::symlink_metadata(from)?;
    if metadata.is_dir() {
        std::fs::create_dir_all(to)?;
        for entry in std::fs::read_dir(from)? {
            let entry = entry?;
            copy_path(&entry.path(), &to.join(entry.file_name()))?;
        }
    } else {
        if let Some(parent) = to.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(from, to)?;
    }
    Ok(())
}

/// Read the names of DLLs in a PE file's import table. Returns an empty vector
/// for anything that is not a readable PE image; the caller treats that as "no
/// evidence" rather than guessing from the file name.
pub(crate) fn pe_imports(bytes: &[u8]) -> Vec<String> {
    parse_pe_imports(bytes).unwrap_or_default()
}

pub(crate) fn pe_machine(bytes: &[u8]) -> Option<u16> {
    if bytes.len() < 0x40 || &bytes[..2] != b"MZ" {
        return None;
    }
    let pe = u32_at(bytes, 0x3c)? as usize;
    if pe.checked_add(24)? > bytes.len() || &bytes[pe..pe + 4] != b"PE\0\0" {
        return None;
    }
    u16_at(bytes, pe + 4)
}

fn parse_pe_imports(bytes: &[u8]) -> Option<Vec<String>> {
    if bytes.len() < 0x40 || &bytes[..2] != b"MZ" {
        return None;
    }
    let pe = u32_at(bytes, 0x3c)? as usize;
    if pe + 24 > bytes.len() || &bytes[pe..pe + 4] != b"PE\0\0" {
        return None;
    }
    let coff = pe + 4;
    let section_count = u16_at(bytes, coff + 2)? as usize;
    let optional_size = u16_at(bytes, coff + 16)? as usize;
    let optional = coff + 20;
    let magic = u16_at(bytes, optional)?;
    let data_directories = match magic {
        0x10b => optional + 96,  // PE32
        0x20b => optional + 112, // PE32+
        _ => return None,
    };
    if data_directories + 16 > bytes.len() {
        return None;
    }
    // Import directory is data-directory entry 1.
    let import_rva = u32_at(bytes, data_directories + 8)?;
    let import_size = u32_at(bytes, data_directories + 12)?;
    if import_rva == 0 {
        return Some(Vec::new());
    }

    let sections_start = optional + optional_size;
    let mut sections = Vec::with_capacity(section_count);
    for index in 0..section_count {
        let offset = sections_start + index * 40;
        if offset + 40 > bytes.len() {
            return None;
        }
        let virtual_size = u32_at(bytes, offset + 8)?;
        let virtual_address = u32_at(bytes, offset + 12)?;
        let raw_size = u32_at(bytes, offset + 16)?;
        let raw_offset = u32_at(bytes, offset + 20)?;
        sections.push((virtual_address, virtual_size.max(raw_size), raw_offset));
    }

    let end = import_rva.checked_add(import_size.max(20))?;
    let mut rva = import_rva;
    let mut names = Vec::new();
    for _ in 0..4096 {
        if import_size != 0 && rva >= end {
            break;
        }
        let Some(offset) = rva_to_offset(rva, &sections) else {
            break;
        };
        if offset + 20 > bytes.len() {
            break;
        }
        let original_first_thunk = u32_at(bytes, offset)?;
        let name_rva = u32_at(bytes, offset + 12)?;
        let first_thunk = u32_at(bytes, offset + 16)?;
        if original_first_thunk == 0 && name_rva == 0 && first_thunk == 0 {
            break;
        }
        if name_rva != 0 {
            if let Some(name) = read_c_string(name_rva, &sections, bytes) {
                if !name.is_empty() {
                    names.push(name);
                }
            }
        }
        rva = rva.checked_add(20)?;
    }
    Some(names)
}

fn rva_to_offset(rva: u32, sections: &[(u32, u32, u32)]) -> Option<usize> {
    for &(virtual_address, size, raw_offset) in sections {
        if rva >= virtual_address && rva < virtual_address.checked_add(size)? {
            return (raw_offset as usize).checked_add((rva - virtual_address) as usize);
        }
    }
    None
}

fn read_c_string(rva: u32, sections: &[(u32, u32, u32)], bytes: &[u8]) -> Option<String> {
    let offset = rva_to_offset(rva, sections)?;
    let rest = bytes.get(offset..)?;
    let end = rest.iter().position(|byte| *byte == 0)?;
    std::str::from_utf8(&rest[..end]).ok().map(ToOwned::to_owned)
}

fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    let slice = bytes.get(offset..offset + 2)?;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    let slice = bytes.get(offset..offset + 4)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "pndm-legacy-{label}-{}-{stamp}",
                std::process::id()
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn fake_game(temp: &TempDir) -> PathBuf {
        let root = temp.0.join("steamapps/common/PUKEY_GODDESS_SHOT_TRICK");
        let win64 = bin64_dir(&root);
        std::fs::create_dir_all(&win64).unwrap();
        std::fs::write(win64.join("PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe"), b"exe")
            .unwrap();
        std::fs::create_dir_all(root.join("Mods/MyMod")).unwrap();
        std::fs::write(root.join("Mods/MyMod/mod.json"), b"user mod").unwrap();
        root
    }

    /// A minimal PE32 image with one section and one imported DLL name.
    fn fake_proxy_pe(imported_dll: &str) -> Vec<u8> {
        const PE_OFFSET: usize = 0x40;
        const OPTIONAL_OFFSET: usize = PE_OFFSET + 4 + 20;
        const OPTIONAL_SIZE: usize = 0xe0;
        const SECTION_OFFSET: usize = OPTIONAL_OFFSET + OPTIONAL_SIZE;
        const RAW_OFFSET: usize = 0x200;
        const IMAGE_RVA: u32 = 0x1000;
        const NAME_RVA: u32 = 0x1040;

        let mut bytes = vec![0u8; RAW_OFFSET + 0x200];
        bytes[..2].copy_from_slice(b"MZ");
        bytes[0x3c..0x40].copy_from_slice(&(PE_OFFSET as u32).to_le_bytes());
        bytes[PE_OFFSET..PE_OFFSET + 4].copy_from_slice(b"PE\0\0");

        let coff = PE_OFFSET + 4;
        bytes[coff..coff + 2].copy_from_slice(&0x14cu16.to_le_bytes()); // i386
        bytes[coff + 2..coff + 4].copy_from_slice(&1u16.to_le_bytes()); // sections
        bytes[coff + 16..coff + 18].copy_from_slice(&(OPTIONAL_SIZE as u16).to_le_bytes());

        bytes[OPTIONAL_OFFSET..OPTIONAL_OFFSET + 2].copy_from_slice(&0x10bu16.to_le_bytes());
        let data_directories = OPTIONAL_OFFSET + 96;
        bytes[data_directories + 8..data_directories + 12]
            .copy_from_slice(&IMAGE_RVA.to_le_bytes());
        bytes[data_directories + 12..data_directories + 16]
            .copy_from_slice(&40u32.to_le_bytes());

        bytes[SECTION_OFFSET..SECTION_OFFSET + 8].copy_from_slice(b".rdata\0\0");
        bytes[SECTION_OFFSET + 8..SECTION_OFFSET + 12]
            .copy_from_slice(&0x200u32.to_le_bytes());
        bytes[SECTION_OFFSET + 12..SECTION_OFFSET + 16]
            .copy_from_slice(&IMAGE_RVA.to_le_bytes());
        bytes[SECTION_OFFSET + 16..SECTION_OFFSET + 20]
            .copy_from_slice(&0x200u32.to_le_bytes());
        bytes[SECTION_OFFSET + 20..SECTION_OFFSET + 24]
            .copy_from_slice(&(RAW_OFFSET as u32).to_le_bytes());

        // Import descriptor: Name RVA at +12, FirstThunk at +16.
        bytes[RAW_OFFSET + 12..RAW_OFFSET + 16].copy_from_slice(&NAME_RVA.to_le_bytes());
        bytes[RAW_OFFSET + 16..RAW_OFFSET + 20].copy_from_slice(&1u32.to_le_bytes());

        let name_offset = RAW_OFFSET + (NAME_RVA - IMAGE_RVA) as usize;
        bytes[name_offset..name_offset + imported_dll.len()]
            .copy_from_slice(imported_dll.as_bytes());
        bytes[name_offset + imported_dll.len()] = 0;
        bytes
    }

    #[test]
    fn reads_pe_imports() {
        let pe = fake_proxy_pe("FakeLoader.dll");
        assert_eq!(pe_imports(&pe), vec!["FakeLoader.dll".to_owned()]);
        assert!(pe_imports(b"not a pe").is_empty());
    }

    #[test]
    fn detects_a_proxy_plus_a_sibling_mods_folder() {
        let temp = TempDir::new("detect");
        let root = fake_game(&temp);
        let win64 = bin64_dir(&root);

        assert!(detect(&root).is_none(), "nothing legacy is installed yet");

        let legacy_dir = win64.join("SomeOldLoader");
        std::fs::create_dir_all(legacy_dir.join("Mods")).unwrap();
        std::fs::write(legacy_dir.join("Mods/mods.txt"), b"Loader : 1\n").unwrap();
        std::fs::write(legacy_dir.join("FakeLoader.dll"), b"loader").unwrap();
        std::fs::write(win64.join(LEGACY_PROXY), fake_proxy_pe("FakeLoader.dll")).unwrap();

        let legacy = detect(&root).expect("legacy install should be detected");
        assert_eq!(legacy.proxy, win64.join(LEGACY_PROXY));
        assert_eq!(legacy.directory, legacy_dir);
        assert_eq!(legacy.directory_name(), "SomeOldLoader");
    }

    #[test]
    fn proxy_without_a_sibling_mods_folder_is_not_legacy() {
        let temp = TempDir::new("proxy-only");
        let root = fake_game(&temp);
        std::fs::write(
            bin64_dir(&root).join(LEGACY_PROXY),
            fake_proxy_pe("FakeLoader.dll"),
        )
        .unwrap();
        assert!(detect(&root).is_none());
    }

    #[test]
    fn proxy_without_a_matching_import_is_not_legacy() {
        let temp = TempDir::new("import-only");
        let root = fake_game(&temp);
        let win64 = bin64_dir(&root);
        let legacy_dir = win64.join("SomeOldLoader");
        std::fs::create_dir_all(legacy_dir.join("Mods")).unwrap();
        std::fs::write(legacy_dir.join("Mods/mods.txt"), b"Loader : 1\n").unwrap();
        std::fs::write(legacy_dir.join("Unrelated.dll"), b"loader").unwrap();
        std::fs::write(win64.join(LEGACY_PROXY), fake_proxy_pe("Missing.dll")).unwrap();
        assert!(detect(&root).is_none());
    }

    #[test]
    fn removal_moves_the_legacy_dir_to_a_backup_and_keeps_user_mods() {
        let temp = TempDir::new("remove");
        let root = fake_game(&temp);
        let win64 = bin64_dir(&root);
        let legacy_dir = win64.join("OldLoader");
        std::fs::create_dir_all(legacy_dir.join("Mods")).unwrap();
        std::fs::write(legacy_dir.join("Mods/mods.txt"), b"Loader : 1\n").unwrap();
        std::fs::write(legacy_dir.join("FakeLoader.dll"), b"loader").unwrap();
        std::fs::write(win64.join(LEGACY_PROXY), fake_proxy_pe("FakeLoader.dll")).unwrap();

        let legacy = detect(&root).unwrap();
        let backup = remove(&root, &legacy, &mut |_, _| {}).unwrap();
        assert!(backup.proxy_moved);
        assert!(backup.directory_moved);
        assert!(backup
            .backup_dir
            .starts_with(crate::discovery::loader_dir(&root)));
        assert!(backup
            .backup_dir
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("legacy-backup-"));
        assert!(!win64.join(LEGACY_PROXY).exists());
        assert!(!legacy_dir.exists());
        assert!(backup.backup_dir.join(LEGACY_PROXY).is_file());
        assert!(backup
            .backup_dir
            .join("OldLoader/Mods/mods.txt")
            .is_file());
        assert!(root.join("Mods/MyMod/mod.json").is_file());
    }

    #[test]
    fn removal_refuses_paths_outside_win64() {
        let temp = TempDir::new("outside");
        let root = fake_game(&temp);
        let outside = temp.0.join("elsewhere");
        std::fs::create_dir_all(&outside).unwrap();
        let legacy = LegacyInstall {
            proxy: bin64_dir(&root).join(LEGACY_PROXY),
            directory: outside,
        };
        assert!(remove(&root, &legacy, &mut |_, _| {}).is_err());
    }
}
