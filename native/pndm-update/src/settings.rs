//! `PandemoniumLoader/update/update.json` - the user-facing update settings.
//!
//! ```json
//! { "mode": "notify", "channel": "stable", "network": true }
//! ```
//!
//! Missing or malformed files fall back to the defaults (Notify / stable /
//! network on) instead of failing the update check.

use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

/// What to do when a newer loader is available.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// Tell the user, never download on our own. The default.
    #[default]
    Notify,
    /// Download, verify and stage; the shim applies it on the next launch.
    Auto,
    /// Do not check or download at all.
    Off,
}

/// Release channel.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Channel {
    /// `vX.Y.Z` tags only.
    #[default]
    Stable,
    /// Newest `vX.Y.Z-beta.N` prerelease, falling back to stable.
    Beta,
}

/// Persisted update settings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    #[serde(default)]
    pub mode: Mode,
    #[serde(default)]
    pub channel: Channel,
    /// When false no network request is made; a cached offer is still shown.
    #[serde(default = "default_true")]
    pub network: bool,
}

fn default_true() -> bool {
    true
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            mode: Mode::Notify,
            channel: Channel::Stable,
            network: true,
        }
    }
}

impl Settings {
    /// Load settings, falling back to defaults for a missing or invalid file.
    pub fn load(path: &Path) -> Self {
        match fs::read(path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_default(),
            Err(_) => Self::default(),
        }
    }

    /// Load settings and report why the file could not be used.
    pub fn try_load(path: &Path) -> (Self, Option<String>) {
        match fs::read(path) {
            Ok(bytes) => match serde_json::from_slice(&bytes) {
                Ok(settings) => (settings, None),
                Err(error) => (
                    Self::default(),
                    Some(format!("{}: {error}", path.display())),
                ),
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (Self::default(), None),
            Err(error) => (
                Self::default(),
                Some(format!("{}: {error}", path.display())),
            ),
        }
    }

    /// Write the settings atomically (temp file + rename).
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let Some(parent) = path.parent() else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "settings path has no parent",
            ));
        };
        fs::create_dir_all(parent)?;
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, bytes)?;
        match fs::rename(&tmp, path) {
            Ok(()) => Ok(()),
            Err(first) => {
                // Windows refuses to rename over an existing file.
                let _ = fs::remove_file(path);
                match fs::rename(&tmp, path) {
                    Ok(()) => Ok(()),
                    Err(_) => {
                        let _ = fs::remove_file(&tmp);
                        Err(first)
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "pndm-update-settings-{}-{tag}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn defaults_are_notify_stable_online() {
        let settings = Settings::default();
        assert_eq!(settings.mode, Mode::Notify);
        assert_eq!(settings.channel, Channel::Stable);
        assert!(settings.network);
    }

    #[test]
    fn round_trip_and_lowercase_names() {
        let dir = temp_dir("roundtrip");
        let path = dir.join("update.json");
        let settings = Settings {
            mode: Mode::Auto,
            channel: Channel::Beta,
            network: false,
        };
        settings.save(&path).unwrap();
        let text = fs::read_to_string(&path).unwrap();
        assert!(text.contains("\"auto\""));
        assert!(text.contains("\"beta\""));
        assert_eq!(Settings::load(&path), settings);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn invalid_file_falls_back_to_defaults() {
        let dir = temp_dir("invalid");
        let path = dir.join("update.json");
        fs::write(&path, b"{ not json").unwrap();
        assert_eq!(Settings::load(&path), Settings::default());
        let (settings, error) = Settings::try_load(&path);
        assert_eq!(settings, Settings::default());
        assert!(error.is_some());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn partial_file_keeps_defaults() {
        let dir = temp_dir("partial");
        let path = dir.join("update.json");
        fs::write(&path, br#"{"mode":"off"}"#).unwrap();
        let settings = Settings::load(&path);
        assert_eq!(settings.mode, Mode::Off);
        assert_eq!(settings.channel, Channel::Stable);
        assert!(settings.network);
        fs::remove_dir_all(dir).unwrap();
    }
}
