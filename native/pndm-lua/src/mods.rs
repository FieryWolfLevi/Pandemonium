//! Mod-script discovery for the native Lua host.
//!
//! The loader scripts ship inside `<loader>/Scripts`, next to the runtime DLL,
//! so discovery is a single path check.  A missing `main.lua` is reported
//! rather than guessed, and the caller decides whether to keep running.

use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Discovery {
    /// `<loader>/Scripts`
    pub scripts_dir: PathBuf,
    /// `<loader>/Scripts/main.lua`
    pub main_script: PathBuf,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DiscoverResult {
    /// The loader script is present.
    Enabled(Discovery),
    /// The loader script is missing.
    ScriptMissing(PathBuf),
}

/// Locate the loader scripts below `loader_dir`
/// (`<Win64>/PandemoniumLoader`).
pub fn discover(loader_dir: &Path) -> DiscoverResult {
    let scripts_dir = loader_dir.join("Scripts");
    let main_script = scripts_dir.join("main.lua");
    if !main_script.is_file() {
        return DiscoverResult::ScriptMissing(main_script);
    }

    DiscoverResult::Enabled(Discovery {
        scripts_dir,
        main_script,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "pndm-lua-mods-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn missing_script_is_reported() {
        let root = temp_dir("missing");
        let loader = root.join("Binaries/Win64/PandemoniumLoader");
        let expected = loader.join("Scripts/main.lua");
        assert_eq!(discover(&loader), DiscoverResult::ScriptMissing(expected));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn enabled_with_the_loader_scripts_next_to_the_executable() {
        let root = temp_dir("enabled");
        let loader = root.join("Binaries/Win64/PandemoniumLoader");
        let scripts = loader.join("Scripts");
        std::fs::create_dir_all(&scripts).unwrap();
        std::fs::write(scripts.join("main.lua"), "print('x')").unwrap();
        match discover(&loader) {
            DiscoverResult::Enabled(discovery) => {
                assert_eq!(discovery.scripts_dir, scripts);
                assert_eq!(discovery.main_script, scripts.join("main.lua"));
            }
            other => panic!("unexpected {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&root);
    }
}
