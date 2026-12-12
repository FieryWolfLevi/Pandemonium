//! Finding the game: Steam roots -> `libraryfolders.vdf` -> app manifest ->
//! `Binaries/Win64/...-Shipping.exe`.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use crate::vdf;

pub const APP_ID: &str = "4150720";
pub const PROJECT_DIR: &str = "PUKEY_GODDESS_SHOT_TRICK";
pub const GAME_EXE: &str = "PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe";
pub const GAME_NAME: &str = "PUKEY GODDESS SHOT TRICK";

#[derive(Debug, Clone)]
pub struct GameInstall {
    /// The folder Steam calls the install directory (contains `PUKEY_GODDESS_SHOT_TRICK/`).
    pub root: PathBuf,
    /// `<library>/steamapps`, used to find `compatdata` on Linux.
    pub steamapps: Option<PathBuf>,
    pub steam_root: Option<PathBuf>,
    pub build_id: Option<String>,
    pub app_name: Option<String>,
}

impl GameInstall {
    #[allow(dead_code)]
    pub fn exe(&self) -> PathBuf {
        exe_path(&self.root)
    }
}

pub fn exe_path(root: &Path) -> PathBuf {
    root.join(PROJECT_DIR)
        .join("Binaries")
        .join("Win64")
        .join(GAME_EXE)
}

pub fn bin64_dir(root: &Path) -> PathBuf {
    root.join(PROJECT_DIR).join("Binaries").join("Win64")
}

/// `<game>/<Project>/Binaries/Win64/PandemoniumLoader`.
pub fn loader_dir(root: &Path) -> PathBuf {
    bin64_dir(root).join("PandemoniumLoader")
}

/// The installer manifest inside the loader folder.
pub fn loader_manifest(root: &Path) -> PathBuf {
    loader_dir(root).join("install.json")
}

/// Validate a folder and turn it into a [`GameInstall`].
///
/// Also accepts the inner `PUKEY_GODDESS_SHOT_TRICK` folder by walking one
/// level up, which makes hand-picked folders forgiving without changing the
/// meaning of `root` everywhere else.
pub fn validate_root(root: &Path) -> Result<GameInstall, String> {
    let mut root = root.to_path_buf();
    if !exe_path(&root).is_file() {
        let inner_exe = root.join("Binaries").join("Win64").join(GAME_EXE);
        if inner_exe.is_file()
            && root
                .file_name()
                .is_some_and(|n| n.eq_ignore_ascii_case(PROJECT_DIR))
        {
            if let Some(parent) = root.parent() {
                root = parent.to_path_buf();
            }
        }
    }

    let exe = exe_path(&root);
    if !exe.is_file() {
        return Err(format!(
            "{} was not found.\nExpected a PUKEY GODDESS SHOT TRICK install with \
             {PROJECT_DIR}/Binaries/Win64/{GAME_EXE}.",
            exe.display()
        ));
    }

    let root = root.canonicalize().unwrap_or(root);
    let steamapps = steamapps_dir(&root);
    let mut build_id = None;
    let mut app_name = None;
    let mut steam_root = None;

    if let Some(apps) = &steamapps {
        let manifest = apps.join(format!("appmanifest_{APP_ID}.acf"));
        if let Ok(text) = std::fs::read_to_string(&manifest) {
            if let Ok(tree) = vdf::parse(&text) {
                if let Some(app) = tree.get_table("AppState") {
                    build_id = app.get_str("buildid").map(ToOwned::to_owned);
                    app_name = app.get_str("name").map(ToOwned::to_owned);
                }
            }
        }
        steam_root = apps.parent().map(Path::to_path_buf);
    }

    Ok(GameInstall {
        root,
        steamapps,
        steam_root,
        build_id,
        app_name,
    })
}

fn steamapps_dir(root: &Path) -> Option<PathBuf> {
    root.ancestors()
        .find(|p| {
            p.file_name()
                .is_some_and(|n| n.eq_ignore_ascii_case("steamapps"))
        })
        .map(Path::to_path_buf)
}

/// Steam roots to inspect, in priority order.
pub fn steam_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();

    #[cfg(windows)]
    {
        if let Some(path) = windows_steam_path() {
            roots.push(path);
        }
        // A registry miss should not make discovery useless.
        if let Some(pf) = std::env::var_os("ProgramFiles(x86)") {
            roots.push(PathBuf::from(pf).join("Steam"));
        }
        if let Some(pf) = std::env::var_os("ProgramFiles") {
            roots.push(PathBuf::from(pf).join("Steam"));
        }
    }

    #[cfg(not(windows))]
    {
        if let Some(home) = home_dir() {
            roots.push(home.join(".steam").join("steam"));
            roots.push(home.join(".steam").join("root"));
            roots.push(home.join(".local").join("share").join("Steam"));
            // Flatpak
            roots.push(
                home.join(".var/app/com.valvesoftware.Steam/.local/share/Steam"),
            );
            roots.push(home.join(".var/app/com.valvesoftware.Steam/.steam/steam"));
            // Snap
            roots.push(home.join("snap/steam/common/.local/share/Steam"));
            roots.push(home.join("snap/steam/common/.steam/steam"));
        }
        roots.push(PathBuf::from("/usr/local/share/Steam"));
        roots.push(PathBuf::from("/usr/share/steam"));
    }

    let mut seen = HashSet::new();
    roots
        .into_iter()
        .filter(|p| p.is_dir())
        .filter(|p| {
            let key = p.canonicalize().unwrap_or_else(|_| p.clone());
            seen.insert(key)
        })
        .collect()
}

#[cfg(not(windows))]
fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

#[cfg(windows)]
fn windows_steam_path() -> Option<PathBuf> {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let key = RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey("Software\\Valve\\Steam")
        .ok()?;
    let path: String = key.get_value("SteamPath").ok()?;
    let path = path.trim();
    if path.is_empty() {
        None
    } else {
        Some(PathBuf::from(path))
    }
}

#[derive(Debug, Default)]
pub struct Discovery {
    pub games: Vec<GameInstall>,
    /// Non-fatal notes ("could not parse ..."), useful on the Find game screen.
    pub notes: Vec<String>,
}

pub fn discover() -> Discovery {
    let mut discovery = Discovery::default();
    let mut seen = HashSet::new();

    for root in steam_roots() {
        let found = discover_in_steam_root(&root);
        discovery.notes.extend(found.notes);
        for game in found.games {
            let key = game.root.canonicalize().unwrap_or_else(|_| game.root.clone());
            if seen.insert(key) {
                discovery.games.push(game);
            }
        }
    }

    discovery
}

/// Scan one Steam root (a folder containing `steamapps/`).
pub fn discover_in_steam_root(steam_root: &Path) -> Discovery {
    let mut discovery = Discovery::default();
    let main_steamapps = steam_root.join("steamapps");
    let mut libraries = vec![steam_root.to_path_buf()];

    let library_file = main_steamapps.join("libraryfolders.vdf");
    if let Ok(text) = std::fs::read_to_string(&library_file) {
        match vdf::parse(&text) {
            Ok(tree) => {
                if let Some(folders) = tree.get_table("libraryfolders") {
                    for (key, value) in folders.iter() {
                        let path = match value {
                            vdf::Value::Table(t) => t.get_str("path").map(ToOwned::to_owned),
                            // Pre-Steam-2021 flat layout: "1" "/path".
                            vdf::Value::Str(s) if key.parse::<u32>().is_ok() => {
                                Some(s.to_owned())
                            }
                            _ => None,
                        };
                        if let Some(path) = path {
                            if !path.trim().is_empty() {
                                libraries.push(PathBuf::from(path));
                            }
                        }
                    }
                }
            }
            Err(err) => discovery.notes.push(format!(
                "Could not parse {}: {err}",
                library_file.display()
            )),
        }
    }

    let mut seen = HashSet::new();
    for library in libraries {
        if !seen.insert(library.canonicalize().unwrap_or_else(|_| library.clone())) {
            continue;
        }
        let apps = library.join("steamapps");
        let manifest = apps.join(format!("appmanifest_{APP_ID}.acf"));

        let mut installdir = None;
        let mut build_id = None;
        let mut app_name = None;
        if manifest.is_file() {
            match std::fs::read_to_string(&manifest) {
                Ok(text) => match vdf::parse(&text) {
                    Ok(tree) => {
                        if let Some(app) = tree.get_table("AppState") {
                            installdir = app.get_str("installdir").map(ToOwned::to_owned);
                            build_id = app.get_str("buildid").map(ToOwned::to_owned);
                            app_name = app.get_str("name").map(ToOwned::to_owned);
                        }
                    }
                    Err(err) => discovery.notes.push(format!(
                        "Could not parse {}: {err}",
                        manifest.display()
                    )),
                },
                Err(err) => discovery.notes.push(format!(
                    "Could not read {}: {err}",
                    manifest.display()
                )),
            }
        }

        let candidates: Vec<PathBuf> = match &installdir {
            Some(dir) => vec![apps.join("common").join(dir)],
            None => vec![
                apps.join("common").join(GAME_NAME),
                apps.join("common").join(PROJECT_DIR),
            ],
        };

        let mut matched = false;
        for candidate in candidates {
            if !exe_path(&candidate).is_file() {
                continue;
            }
            match validate_root(&candidate) {
                Ok(mut game) => {
                    if game.build_id.is_none() {
                        game.build_id = build_id.clone();
                    }
                    if game.app_name.is_none() {
                        game.app_name = app_name.clone();
                    }
                    if game.steam_root.is_none() {
                        game.steam_root = Some(steam_root.to_path_buf());
                    }
                    discovery.games.push(game);
                    matched = true;
                }
                Err(err) => discovery.notes.push(err),
            }
        }

        if !matched && manifest.is_file() && installdir.is_some() {
            discovery.notes.push(format!(
                "App manifest in {} points to a missing game folder.",
                apps.display()
            ));
        }
    }

    discovery
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "pndm-discovery-{label}-{}-{stamp}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn finds_game_through_library_folders() {
        let temp = TempDir::new("lib");
        let steam = temp.0.join("Steam");
        let library = temp.0.join("SteamLibrary");
        fs::create_dir_all(steam.join("steamapps")).unwrap();
        fs::create_dir_all(library.join("steamapps/common")).unwrap();

        fs::write(
            steam.join("steamapps/libraryfolders.vdf"),
            format!(
                "\"libraryfolders\" {{\n \"0\" {{ \"path\" \"{}\" }}\n \"1\" {{ \"path\" \"{}\" }}\n}}",
                steam.display(),
                library.display()
            ),
        )
        .unwrap();
        fs::write(
            library.join(format!("steamapps/appmanifest_{APP_ID}.acf")),
            format!(
                "\"AppState\" {{ \"appid\" \"{APP_ID}\" \"name\" \"{GAME_NAME}\" \
                 \"installdir\" \"{GAME_NAME}\" \"buildid\" \"987654\" }}"
            ),
        )
        .unwrap();

        let root = library.join("steamapps/common").join(GAME_NAME);
        let bin = bin64_dir(&root);
        fs::create_dir_all(&bin).unwrap();
        fs::write(bin.join(GAME_EXE), b"fake exe").unwrap();

        let found = discover_in_steam_root(&steam);
        assert_eq!(found.games.len(), 1, "notes: {:?}", found.notes);
        let game = &found.games[0];
        assert_eq!(game.build_id.as_deref(), Some("987654"));
        assert_eq!(game.app_name.as_deref(), Some(GAME_NAME));
        assert!(game.exe().is_file());
        assert_eq!(
            game.steamapps.as_deref(),
            Some(library.join("steamapps").as_path())
        );
    }

    #[test]
    fn validates_inner_project_folder() {
        let temp = TempDir::new("inner");
        let root = temp.0.join("SteamApps/common").join(GAME_NAME);
        let bin = bin64_dir(&root);
        fs::create_dir_all(&bin).unwrap();
        fs::write(bin.join(GAME_EXE), b"fake exe").unwrap();

        let inner = root.join(PROJECT_DIR);
        let game = validate_root(&inner).expect("inner project folder should resolve");
        assert_eq!(game.root, root.canonicalize().unwrap());
    }

    #[test]
    fn rejects_folders_without_the_exe() {
        let temp = TempDir::new("missing");
        fs::create_dir_all(temp.0.join(PROJECT_DIR).join("Binaries/Win64")).unwrap();
        assert!(validate_root(&temp.0).is_err());
    }
}
