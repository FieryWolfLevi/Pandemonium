//! Install pre-checks: the game must be closed, the game folder writable and,
//! on Linux, the Proton prefix must already exist.

use std::io::Write;
use std::path::{Path, PathBuf};

use crate::discovery::{self, GameInstall};
use crate::error::{Context, Error, Result};

#[cfg(target_os = "linux")]
pub const PROTON_PREFIX_HINT: &str = "Start the game once, then run the installer again.";

#[derive(Debug, Clone, Default)]
pub struct Precheck {
    pub user_reg: Option<PathBuf>,
}

pub fn check(game: &GameInstall) -> Result<Precheck> {
    if let Some((pid, name)) = running_process() {
        return Err(Error::new(format!(
            "The game is running ({name}, pid {pid}). Close PUKEY GODDESS SHOT TRICK before installing."
        )));
    }

    writable_dir(&game.root)
        .context(|| "The game folder is not writable".to_owned())?;
    let bin64 = discovery::bin64_dir(&game.root);
    writable_dir(&bin64).context(|| "The game binaries folder is not writable".to_owned())?;

    #[cfg(target_os = "linux")]
    {
        let prefix = find_prefix(game).ok_or_else(|| {
            Error::new(format!(
                "The Proton prefix for app {} was not found.\n{PROTON_PREFIX_HINT}",
                discovery::APP_ID
            ))
        })?;
        let user_reg = prefix.join("user.reg");
        if !user_reg.is_file() {
            return Err(Error::new(format!(
                "{} is missing.\n{PROTON_PREFIX_HINT}",
                user_reg.display()
            )));
        }
        if user_reg
            .metadata()
            .map(|m| m.permissions().readonly())
            .unwrap_or(false)
        {
            return Err(Error::new(format!(
                "{} is read-only; cannot add the DLL override.",
                user_reg.display()
            )));
        }
        writable_dir(&prefix).context(|| {
            format!(
                "The Proton prefix {} is not writable; cannot create a registry backup",
                prefix.display()
            )
        })?;
        Ok(Precheck {
            user_reg: Some(user_reg),
        })
    }

    #[cfg(not(target_os = "linux"))]
    {
        Ok(Precheck::default())
    }
}

/// Find `compatdata/4150720/pfx`, first next to the game, then in known Steam
/// libraries (covers manually picked non-Steam folders).
#[cfg(target_os = "linux")]
pub fn find_prefix(game: &GameInstall) -> Option<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(apps) = &game.steamapps {
        candidates.push(apps.join("compatdata").join(discovery::APP_ID).join("pfx"));
    }
    for root in discovery::steam_roots() {
        candidates.push(
            root.join("steamapps")
                .join("compatdata")
                .join(discovery::APP_ID)
                .join("pfx"),
        );
    }
    candidates.into_iter().find(|p| p.is_dir())
}

#[cfg(target_os = "linux")]
pub fn user_reg(game: &GameInstall) -> Option<PathBuf> {
    let path = find_prefix(game)?.join("user.reg");
    path.is_file().then_some(path)
}

fn writable_dir(dir: &Path) -> Result<()> {
    if !dir.is_dir() {
        return Err(Error::new(format!("{} is not a folder", dir.display())));
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let probe = dir.join(format!(
        ".pandemonium-write-test-{}-{stamp}",
        std::process::id()
    ));
    let result = (|| -> std::io::Result<()> {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&probe)?;
        file.write_all(b"ok")?;
        drop(file);
        std::fs::remove_file(&probe)
    })();
    match result {
        Ok(()) => Ok(()),
        Err(err) => {
            let _ = std::fs::remove_file(&probe);
            Err(Error::new(format!(
                "Could not write to {}: {err}",
                dir.display()
            )))
        }
    }
}

#[cfg(target_os = "linux")]
fn running_process() -> Option<(u32, String)> {
    let entries = std::fs::read_dir("/proc").ok()?;
    for entry in entries.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|s| s.parse::<u32>().ok())
        else {
            continue;
        };
        if pid == std::process::id() {
            continue;
        }
        // Only the executable (argv[0]), not every argument, so a shell or
        // file manager that merely mentions the folder is not mistaken for
        // the game. Wine puts the .exe path in argv[0].
        let cmdline = std::fs::read(entry.path().join("cmdline")).unwrap_or_default();
        let first = cmdline
            .split(|b| *b == 0)
            .next()
            .map(|arg| String::from_utf8_lossy(arg).to_ascii_lowercase())
            .unwrap_or_default();
        let comm = std::fs::read_to_string(entry.path().join("comm"))
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        let is_game = first.contains("pukey_goddess_shot_trick")
            || first.contains("pukey goddess shot trick")
            || comm.starts_with("pukey_goddess");
        if is_game {
            let display = first
                .rsplit(['/', '\\'])
                .next()
                .filter(|s| !s.is_empty())
                .unwrap_or("PUKEY GODDESS SHOT TRICK")
                .to_owned();
            return Some((pid, display));
        }
    }
    None
}

#[cfg(windows)]
fn running_process() -> Option<(u32, String)> {
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW,
        TH32CS_SNAPPROCESS,
    };

    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return None;
        }
        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
        let mut ok = Process32FirstW(snapshot, &mut entry);
        while ok != 0 {
            let len = entry
                .szExeFile
                .iter()
                .position(|c| *c == 0)
                .unwrap_or(entry.szExeFile.len());
            let name = String::from_utf16_lossy(&entry.szExeFile[..len]);
            let lower = name.to_ascii_lowercase();
            if lower.contains("pukey_goddess_shot_trick")
                || lower == discovery::GAME_EXE.to_ascii_lowercase()
            {
                CloseHandle(snapshot);
                return Some((entry.th32ProcessID, name));
            }
            ok = Process32NextW(snapshot, &mut entry);
        }
        CloseHandle(snapshot);
    }
    None
}

#[cfg(not(any(target_os = "linux", windows)))]
fn running_process() -> Option<(u32, String)> {
    None
}
