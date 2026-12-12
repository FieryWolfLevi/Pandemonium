//! Every path the update service touches.
//!
//! All of them live below `<game>/<Project>/Binaries/Win64/PandemoniumLoader/`
//! (see [`pndm_common::LoaderPaths`]), which is also where the `version.dll`
//! shim looks for a staged update.

use std::path::{Path, PathBuf};

use pndm_common::LoaderPaths;

/// Layout rooted at the loader-owned directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Paths {
    loader: LoaderPaths,
}

impl Paths {
    /// Resolve from the game install root and the loader folder.  The loader
    /// folder is the authoritative location; the game root is accepted for
    /// callers that already have it.
    pub fn new(_game_root: impl Into<PathBuf>, loader_dir: impl Into<PathBuf>) -> Self {
        Self::from_loader_dir(loader_dir)
    }

    /// Resolve from the game install root.
    pub fn from_game_root(game_root: impl Into<PathBuf>) -> Self {
        Self::from_loader_paths(LoaderPaths::from_game_root(&game_root.into()))
    }

    /// Resolve from the module path of `PandemoniumLoader.dll`.
    pub fn from_module_path(module: &Path) -> Self {
        Self::from_loader_paths(LoaderPaths::from_module_path(module))
    }

    pub fn from_loader_dir(loader_dir: impl Into<PathBuf>) -> Self {
        let loader_dir = loader_dir.into();
        let root = pndm_common::game_root_from_loader_dir(&loader_dir).unwrap_or_default();
        let project = pndm_common::win64_dir(&root)
            .parent()
            .and_then(Path::parent)
            .map(Path::to_path_buf);
        Self::from_loader_paths(LoaderPaths::new(loader_dir, project, root))
    }

    fn from_loader_paths(loader: LoaderPaths) -> Self {
        Self { loader }
    }

    pub fn loader_paths(&self) -> &LoaderPaths {
        &self.loader
    }

    pub fn loader_paths_owned(&self) -> LoaderPaths {
        self.loader.clone()
    }

    /// `<game>/<Project>/Binaries/Win64/PandemoniumLoader/`.
    pub fn loader_dir(&self) -> &Path {
        self.loader.loader_dir()
    }

    /// User settings (`update/update.json`).
    pub fn settings(&self) -> PathBuf {
        self.loader.update_settings()
    }

    /// ETag cache (`update/update-cache.json`).
    pub fn cache(&self) -> PathBuf {
        self.loader.update_cache()
    }

    /// Staging directory (`update/pending/`), consumed by the shim.
    pub fn pending_dir(&self) -> PathBuf {
        self.loader.pending_dir()
    }

    /// `update/pending/pending.json`.
    pub fn pending_manifest(&self) -> PathBuf {
        self.loader.pending_manifest()
    }

    /// Downloaded files referenced by `pending.json`.
    pub fn pending_files(&self) -> PathBuf {
        self.pending_dir().join("files")
    }

    /// Previous version kept for rollback (`update/previous/`).
    pub fn previous_dir(&self) -> PathBuf {
        self.loader.previous_dir()
    }

    /// Written by the shim when an update is applied (`update/boot.json`).
    pub fn boot_state(&self) -> PathBuf {
        self.loader.boot_state()
    }

    /// Boot-success marker written by the loader after the title screen.
    pub fn boot_ok(&self) -> PathBuf {
        self.loader.boot_ok()
    }

    /// Human-readable rollback reason (`update/rollback.txt`).
    pub fn rollback_report(&self) -> PathBuf {
        self.loader.rollback_report()
    }

    /// Versions that were rolled back (`update/denylist`).
    pub fn denylist(&self) -> PathBuf {
        self.loader.denylist()
    }

    /// Update diagnostics (`update/update.log`).
    pub fn log(&self) -> PathBuf {
        self.loader.update_log()
    }

    /// Last check result for the Lua UI (`update/update-status.json`).
    pub fn status(&self) -> PathBuf {
        self.loader.update_status()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layout_is_next_to_the_loader_dll() {
        let paths = Paths::from_game_root("/game");
        let loader = Path::new("/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader");
        assert_eq!(paths.loader_dir(), loader);
        assert_eq!(
            paths.pending_manifest(),
            loader.join("update/pending/pending.json")
        );
        assert_eq!(paths.boot_ok(), loader.join("update/boot-ok"));
        assert_eq!(paths.settings(), loader.join("update/update.json"));
        assert_eq!(paths.cache(), loader.join("update/update-cache.json"));
        assert_eq!(paths.denylist(), loader.join("update/denylist"));
    }

    #[test]
    fn module_path_resolves_the_same_tree() {
        let dll = Path::new("/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        let paths = Paths::from_module_path(dll);
        assert_eq!(
            paths.loader_dir(),
            Path::new("/game/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader")
        );
        assert_eq!(paths.previous_dir(), paths.loader_dir().join("update/previous"));
    }
}
