//! Shared path layout for the PandemoniumLoader runtime.
//!
//! Everything the loader owns lives next to `PandemoniumLoader.dll` in
//! `<game>/<Project>/Binaries/Win64/PandemoniumLoader/`.  The loader dir is
//! resolved from the module path of the DLL by the runtime, the `version.dll`
//! shim (from its own module path) and the update service.
//!
//! `Mods/` stays `<game>/Mods` and contains only mods and their data.

use std::path::{Path, PathBuf};

pub mod backup;
pub mod early;
pub mod linebuf;
pub mod logfile;
pub mod native;
pub mod retained;
pub mod safeboot;

/// Release shown by the loader, Lua host and updater, independent of crate versions.
pub fn loader_version() -> &'static str {
    include_str!("../../../VERSION").trim()
}

/// Game project folder below the install root.
pub const PROJECT_DIR: &str = "PUKEY_GODDESS_SHOT_TRICK";
/// Loader-owned folder next to the two runtime DLLs.
pub const LOADER_FOLDER: &str = "PandemoniumLoader";

/// Paths of the loader-owned directory tree plus the game root it belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoaderPaths {
    loader_dir: PathBuf,
    game_root: PathBuf,
    project_dir: Option<PathBuf>,
    pak_dir: Option<PathBuf>,
}

impl LoaderPaths {
    /// Wrap an already-resolved loader directory with the game root (and,
    /// when known, the `<Project>` folder).  The packages folder is derived
    /// from the project folder.
    pub fn new<P: Into<PathBuf>, G: Into<PathBuf>>(
        loader_dir: impl Into<PathBuf>,
        project_dir: Option<P>,
        game_root: G,
    ) -> Self {
        let project_dir = project_dir.map(Into::into);
        let pak_dir = project_dir
            .as_ref()
            .map(|project| project.join("Content/Paks/~mods"));
        Self {
            loader_dir: loader_dir.into(),
            game_root: game_root.into(),
            project_dir,
            pak_dir,
        }
    }

    /// Resolve from the module path of `PandemoniumLoader.dll` (or any module
    /// next to it).  `game_root` and `project_dir` are known by the caller
    /// already and keep the `<game>/Mods` and pak paths exact.
    pub fn from_module(
        module: &Path,
        game_root: &Path,
        project_dir: Option<&Path>,
    ) -> Self {
        let dir = module.parent().unwrap_or_else(|| Path::new("."));
        let loader_dir = dir.join(LOADER_FOLDER);
        let pak_dir = project_dir.map(|project| project.join("Content/Paks/~mods"));
        Self {
            loader_dir,
            game_root: game_root.to_path_buf(),
            project_dir: project_dir.map(Path::to_path_buf),
            pak_dir,
        }
    }

    /// Resolve `<module dir>/PandemoniumLoader` for a loaded DLL or shim.
    pub fn from_module_path(module: &Path) -> Self {
        let dir = module.parent().unwrap_or_else(|| Path::new("."));
        Self::from_win64(dir)
    }

    /// `<Win64>/PandemoniumLoader`, with the game root derived from `<Win64>`.
    pub fn from_win64(win64: &Path) -> Self {
        let loader_dir = win64.join(LOADER_FOLDER);
        let game_root = game_root_from_win64(win64).unwrap_or_default();
        let pak_dir = win64
            .parent()
            .and_then(Path::parent)
            .map(|project| project.join("Content/Paks/~mods"));
        Self {
            loader_dir,
            game_root,
            project_dir: win64.parent().and_then(Path::parent).map(Path::to_path_buf),
            pak_dir,
        }
    }

    /// `<game>/<Project>/Binaries/Win64/PandemoniumLoader`.
    pub fn from_game_root(game_root: &Path) -> Self {
        Self::from_win64(&win64_dir(game_root))
    }

    /// `<Win64>/PandemoniumLoader/Scripts`.
    pub fn from_scripts_dir(scripts_dir: &Path) -> Self {
        let loader = scripts_dir
            .parent()
            .unwrap_or_else(|| Path::new(LOADER_FOLDER));
        let game_root = game_root_from_loader_dir(loader).unwrap_or_default();
        let project_dir = win64_dir(&game_root)
            .parent()
            .and_then(Path::parent)
            .map(Path::to_path_buf);
        Self::new(loader, project_dir, game_root)
    }

    pub fn loader_dir(&self) -> &Path {
        &self.loader_dir
    }

    pub fn into_loader_dir(self) -> PathBuf {
        self.loader_dir
    }

    /// Game install root (the folder that contains `<Project>/` and `Mods/`).
    pub fn game_root(&self) -> &Path {
        &self.game_root
    }

    /// `<game>/Mods`.
    pub fn mods_dir(&self) -> PathBuf {
        self.game_root.join("Mods")
    }

    /// `.../<Project>`, when the layout is known.
    pub fn project_dir(&self) -> Option<&Path> {
        self.project_dir.as_deref()
    }

    /// `.../<Project>/Content/Paks/~mods`, when the project folder is known.
    pub fn pak_dir(&self) -> Option<&Path> {
        self.pak_dir.as_deref()
    }

    /// This same layout, for callers that take `&LoaderPaths`.
    pub fn loader_paths(&self) -> &Self {
        self
    }

    pub fn scripts_dir(&self) -> PathBuf {
        self.loader_dir.join("Scripts")
    }

    /// Current loader run log; previous sessions are rotated to `.log.1`
    /// and `.log.2` before a new run starts.
    pub fn log(&self) -> PathBuf {
        self.loader_dir.join("PandemoniumLoader.log")
    }

    pub fn config_dir(&self) -> PathBuf {
        self.loader_dir.join("config")
    }

    /// Enabled flags, load order and loader settings.
    pub fn state(&self) -> PathBuf {
        self.config_dir().join("state.json")
    }

    pub fn cache_dir(&self) -> PathBuf {
        self.loader_dir.join("cache")
    }

    /// Cached engine offsets, keyed by the executable hash.
    pub fn offsets(&self) -> PathBuf {
        self.cache_dir().join("offsets.json")
    }

    /// Snapshot of `Mods/` and `Content/Paks/~mods` written at startup.
    pub fn fsindex(&self) -> PathBuf {
        self.cache_dir().join("fsindex.txt")
    }

    /// All update state (settings, cache, staging, rollback).
    pub fn update_dir(&self) -> PathBuf {
        self.loader_dir.join("update")
    }

    pub fn update_settings(&self) -> PathBuf {
        self.update_dir().join("update.json")
    }

    pub fn update_cache(&self) -> PathBuf {
        self.update_dir().join("update-cache.json")
    }

    pub fn update_log(&self) -> PathBuf {
        self.update_dir().join("update.log")
    }

    pub fn update_status(&self) -> PathBuf {
        self.update_dir().join("update-status.json")
    }

    /// Staging directory consumed by the `version.dll` shim.
    pub fn pending_dir(&self) -> PathBuf {
        self.update_dir().join("pending")
    }

    pub fn pending_manifest(&self) -> PathBuf {
        self.pending_dir().join("pending.json")
    }

    /// Previous version kept for rollback.
    pub fn previous_dir(&self) -> PathBuf {
        self.update_dir().join("previous")
    }

    /// Written by the shim when an update is applied.
    pub fn boot_state(&self) -> PathBuf {
        self.update_dir().join("boot.json")
    }

    /// Written by the shim while an update is being applied.
    pub fn applying_state(&self) -> PathBuf {
        self.update_dir().join("applying.json")
    }

    /// Boot-success marker written after the title screen.
    pub fn boot_ok(&self) -> PathBuf {
        self.update_dir().join("boot-ok")
    }

    /// Alias used by the update service.
    pub fn update_boot_ok(&self) -> PathBuf {
        self.boot_ok()
    }

    /// Human-readable rollback report.
    pub fn rollback_report(&self) -> PathBuf {
        self.update_dir().join("rollback.txt")
    }

    /// Versions the shim rolled back (also parsed from the report).
    pub fn denylist(&self) -> PathBuf {
        self.update_dir().join("denylist")
    }

    /// Alias used by the update service.
    pub fn update_denylist(&self) -> PathBuf {
        self.denylist()
    }

    pub fn shim_log(&self) -> PathBuf {
        self.update_dir().join("shim.log")
    }

    pub fn crash_dir(&self) -> PathBuf {
        self.loader_dir.join("crash")
    }

    /// Crash record written by the exception handler (`crash/last.json`).
    pub fn crash_record(&self) -> PathBuf {
        self.crash_dir().join("last.json")
    }

    /// Consecutive-crash counter used by the safe-start logic.
    pub fn crash_streak(&self) -> PathBuf {
        self.crash_dir().join("streak.json")
    }

    /// Automatic whole-save-folder backups (`backups/<timestamp>/`).
    pub fn backups_dir(&self) -> PathBuf {
        self.loader_dir.join("backups")
    }

    /// Installer manifest.
    pub fn install_manifest(&self) -> PathBuf {
        self.loader_dir.join("install.json")
    }

    /// Save backups made before a save-touching mod first runs.
    pub fn savebackup_dir(&self) -> PathBuf {
        self.loader_dir.join("savebackup")
    }

    /// Reflection dumps produced by the debug API.
    pub fn dump_dir(&self) -> PathBuf {
        self.loader_dir.join("dump")
    }

    /// Native per-mod plugin state (H49).  Standalone plugin metadata is
    /// validated and loaded by the loader worker; only `in-progress.json` and
    /// `status.json` live here, never copied third-party payloads.
    pub fn native_dir(&self) -> PathBuf {
        self.loader_dir.join("native")
    }

    /// Durable last-startup result shown in the Mods panel.
    pub fn native_status(&self) -> PathBuf {
        self.native_dir().join("status.json")
    }

    /// Written immediately before a plugin entry is mapped and removed after
    /// all queued entries finish, so the next boot can detect an interrupted
    /// startup without guessing from a mapped module.
    pub fn native_in_progress(&self) -> PathBuf {
        self.native_dir().join("in-progress.json")
    }

    /// A switch/marker file such as `debug`, `perf` or `no-lua`.
    pub fn switch(&self, name: &str) -> PathBuf {
        self.loader_dir.join(name)
    }

    /// Frame-time attribution CSV.
    pub fn perf_csv(&self) -> PathBuf {
        self.loader_dir.join("perf.csv")
    }

    /// Create the loader-owned directories.  Existing files are left alone.
    pub fn create_dirs(&self) -> std::io::Result<()> {
        for dir in [
            self.loader_dir.clone(),
            self.config_dir(),
            self.cache_dir(),
            self.update_dir(),
            self.crash_dir(),
        ] {
            std::fs::create_dir_all(dir)?;
        }
        Ok(())
    }
}

/// `<game>/<Project>/Binaries/Win64` for an install root.
pub fn win64_dir(game_root: &Path) -> PathBuf {
    game_root
        .join(PROJECT_DIR)
        .join("Binaries")
        .join("Win64")
}

/// `<game>/Mods` for an install root.
pub fn mods_dir(game_root: &Path) -> PathBuf {
    game_root.join("Mods")
}

/// `.../<Project>/Content/Paks/~mods` for an install root.
pub fn pak_dir(game_root: &Path) -> PathBuf {
    game_root
        .join(PROJECT_DIR)
        .join("Content")
        .join("Paks")
        .join("~mods")
}

/// Forward-slash form used when publishing a path to Lua.
pub fn lua_path(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

/// `<game>/<Project>/Binaries/Win64/<exe>` -> `<game>`.
pub fn game_root_from_executable(exe: &Path) -> Option<PathBuf> {
    let win64 = exe.parent()?; // .../Binaries/Win64
    game_root_from_win64(win64)
}

/// `.../<Project>/Binaries/Win64` -> `<game>`.
pub fn game_root_from_win64(win64: &Path) -> Option<PathBuf> {
    let binaries = win64.parent()?; // .../Binaries
    let project = binaries.parent()?; // .../<Project>
    let root = project.parent()?; // .../<game>
    Some(root.to_path_buf())
}

/// `.../PandemoniumLoader` -> `<game>`.
pub fn game_root_from_loader_dir(loader_dir: &Path) -> Option<PathBuf> {
    let win64 = loader_dir.parent()?; // .../Binaries/Win64
    game_root_from_win64(win64)
}

/// Full path of a loaded module, or of the host executable for a null handle.
#[cfg(windows)]
pub fn module_path(module: *mut core::ffi::c_void) -> Option<PathBuf> {
    use std::ffi::OsString;
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::System::LibraryLoader::GetModuleFileNameW;

    let mut buf = vec![0u16; 260];
    loop {
        let len = unsafe { GetModuleFileNameW(module, buf.as_mut_ptr(), buf.len() as u32) };
        if len == 0 {
            return None;
        }
        let len = len as usize;
        if len < buf.len() {
            return Some(PathBuf::from(OsString::from_wide(&buf[..len])));
        }
        if buf.len() >= 32 * 1024 {
            return None;
        }
        buf.resize(buf.len() * 2, 0);
    }
}

/// Non-Windows builds have no module path; callers fall back to file layout.
#[cfg(not(windows))]
pub fn module_path(_module: *mut core::ffi::c_void) -> Option<PathBuf> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn module_layout_is_next_to_the_dll() {
        let root = Path::new("/games/Pandemonium");
        let dll = root.join(
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll",
        );
        let project = dll.parent().and_then(Path::parent).and_then(Path::parent);
        let paths = LoaderPaths::from_module(&dll, root, project);
        assert_eq!(
            paths.loader_dir(),
            Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader"
            )
        );
        assert_eq!(paths.game_root(), root);
        assert_eq!(paths.mods_dir(), Path::new("/games/Pandemonium/Mods"));
        assert_eq!(
            paths.pak_dir(),
            Some(Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods"
            ))
        );
        assert_eq!(
            paths.scripts_dir(),
            Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/Scripts"
            )
        );
        assert_eq!(
            paths.state(),
            Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/config/state.json"
            )
        );
        assert_eq!(
            paths.fsindex(),
            Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/cache/fsindex.txt"
            )
        );
        assert_eq!(
            paths.update_boot_ok(),
            Path::new(
                "/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/update/boot-ok"
            )
        );
    }

    #[test]
    fn game_root_round_trips_from_loader_dir_and_executable() {
        let root = Path::new("/games/Pandemonium");
        let win64 = win64_dir(root);
        assert_eq!(game_root_from_win64(&win64), Some(root.to_path_buf()));
        let loader = LoaderPaths::from_game_root(root);
        assert_eq!(loader.game_root(), root);
        assert_eq!(
            game_root_from_loader_dir(loader.loader_dir()),
            Some(root.to_path_buf())
        );
        let exe = win64.join("PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe");
        assert_eq!(
            game_root_from_executable(&exe),
            Some(root.to_path_buf())
        );
        assert_eq!(mods_dir(root), Path::new("/games/Pandemonium/Mods"));
        assert_eq!(
            pak_dir(root),
            Path::new("/games/Pandemonium/PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods")
        );
    }

    #[test]
    fn update_state_lives_under_update() {
        let paths = LoaderPaths::new("/loader", None::<PathBuf>, "/game");
        assert_eq!(
            paths.update_settings(),
            Path::new("/loader/update/update.json")
        );
        assert_eq!(
            paths.pending_manifest(),
            Path::new("/loader/update/pending/pending.json")
        );
        assert_eq!(paths.previous_dir(), Path::new("/loader/update/previous"));
        assert_eq!(paths.denylist(), Path::new("/loader/update/denylist"));
        assert_eq!(paths.install_manifest(), Path::new("/loader/install.json"));
        assert_eq!(paths.switch("debug"), Path::new("/loader/debug"));
    }
}
