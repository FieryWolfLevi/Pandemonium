//! `release.json` parsing, semver/channel selection and game compatibility.
//!
//! The manifest format is produced by `tools/make_release_json.py`.  It is only
//! trusted after its minisign signature has
//! been verified; this module performs the second half of the trust check:
//! structural validation, channel filtering and SHA-256 metadata.

use std::cmp::Ordering;

use semver::Version;
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};
use crate::settings::Channel;

/// Steam appid of PUKEY GODDESS SHOT TRICK.
pub const GAME_APPID: u64 = 4_150_720;

/// One release manifest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Release {
    pub version: String,
    #[serde(default)]
    pub channel: String,
    #[serde(default)]
    pub api: String,
    #[serde(default)]
    pub game: Option<GameCompat>,
    #[serde(default)]
    pub files: Vec<ReleaseFile>,
    #[serde(default)]
    pub notes: String,
}

/// `"game": { "appid": 4150720, "min_build": 1234567 }`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GameCompat {
    #[serde(default)]
    pub appid: Option<u64>,
    #[serde(default)]
    pub min_build: Option<BuildValue>,
}

/// `min_build` is written as a number when it is numeric, but the generator
/// accepts a string too. Both forms are equivalent here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum BuildValue {
    Number(u64),
    Text(String),
}

impl BuildValue {
    pub fn as_u64(&self) -> Option<u64> {
        match self {
            BuildValue::Number(value) => Some(*value),
            BuildValue::Text(text) => text.trim().parse().ok(),
        }
    }
}

/// One downloadable asset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReleaseFile {
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub size: u64,
    /// Install destination relative to the game root, ending in `/`.
    #[serde(default)]
    pub dest: String,
    /// Extract the asset as a zip into `dest` instead of copying it.
    #[serde(default)]
    pub unzip: bool,
}

impl Release {
    /// Parse and structurally validate a manifest body.
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let release: Release = serde_json::from_slice(bytes)
            .map_err(|error| Error::new(format!("invalid release.json: {error}")))?;
        release.validate()?;
        Ok(release)
    }

    /// Reject manifests that could write outside the game folder or that are
    /// missing the checksums the shim relies on.
    pub fn validate(&self) -> Result<()> {
        self.semver()?;
        if !self.channel.is_empty()
            && !self.channel.eq_ignore_ascii_case("stable")
            && !self.channel.eq_ignore_ascii_case("beta")
        {
            return Err(Error::new(format!(
                "release.json has unknown channel {:?}",
                self.channel
            )));
        }

        if self.files.is_empty() {
            return Err(Error::new("release.json lists no files"));
        }
        for file in &self.files {
            validate_file(file)?;
        }
        if let Some(game) = &self.game {
            validate_appid(game.appid)?;
        }
        Ok(())
    }

    pub fn semver(&self) -> Result<Version> {
        parse_version(&self.version)
    }

    pub fn is_prerelease(&self) -> bool {
        self.semver()
            .map(|version| !version.pre.is_empty())
            .unwrap_or_else(|_| self.version.contains('-'))
    }

    /// Human-readable reason why this release does not support the running
    /// game build, or `None` when it does.
    pub fn incompatibility(&self, game_build: Option<u64>) -> Option<String> {
        let Some(game) = &self.game else {
            return None;
        };
        if let Some(appid) = game.appid {
            if appid != GAME_APPID {
                return Some(format!(
                    "release.json is for appid {appid}, expected {GAME_APPID}"
                ));
            }
        }
        let min = game.min_build.as_ref().and_then(BuildValue::as_u64)?;
        match game_build {
            Some(build) if build < min => Some(format!(
                "requires game build {min} or newer, running {build}"
            )),
            // An unknown build cannot be proven incompatible. The offer is
            // still shown; the runtime can warn in its UI.
            _ => None,
        }
    }
}

fn validate_appid(appid: Option<u64>) -> Result<()> {
    if let Some(appid) = appid {
        if appid != GAME_APPID {
            return Err(Error::new(format!(
                "release.json is for appid {appid}, expected {GAME_APPID}"
            )));
        }
    }
    Ok(())
}

fn validate_file(file: &ReleaseFile) -> Result<()> {
    if file.name.is_empty() || !is_safe_component(&file.name) {
        return Err(Error::new(format!(
            "release.json has unsafe file name {:?}",
            file.name
        )));
    }
    if !is_safe_relative_dir(&file.dest) {
        return Err(Error::new(format!(
            "release.json has unsafe destination {:?} for {}",
            file.dest, file.name
        )));
    }
    if !is_allowed_destination(&file.dest, &file.name, file.unzip) {
        return Err(Error::new(format!(
            "release.json destination {:?} for {} is outside the installer allowlist",
            file.dest, file.name
        )));
    }
    if !file.url.starts_with("https://") {
        return Err(Error::new(format!(
            "release.json file {} does not use https",
            file.name
        )));
    }
    if !is_sha256(&file.sha256) {
        return Err(Error::new(format!(
            "release.json file {} has an invalid sha256",
            file.name
        )));
    }
    Ok(())
}

pub(crate) fn is_sha256(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

/// One path component (file name): no separators, no drive colons.
pub(crate) fn is_safe_component(value: &str) -> bool {
    !value.is_empty()
        && value != "."
        && value != ".."
        && !value.contains('/')
        && !value.contains('\\')
        && !value.contains(':')
        && !value.chars().any(|ch| ch.is_control())
}

/// A relative directory path (`a/b/` or ``). Rejects `..`, absolute paths and
/// Windows drive prefixes.
pub fn is_safe_relative_dir(value: &str) -> bool {
    if value.starts_with('/') || value.starts_with('\\') {
        return false;
    }
    for part in value.split(['/', '\\']) {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." || part.contains(':') {
            return false;
        }
        if part.chars().any(|ch| ch.is_control()) {
            return false;
        }
    }
    true
}

const WIN64_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
const LOADER_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader";

fn normalized_dest(value: &str) -> String {
    value
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_ascii_lowercase()
}

/// Only the loader DLL, the shim DLL and the script tree may be installed.
pub fn is_allowed_destination(dest: &str, name: &str, unzip: bool) -> bool {
    let dest = normalized_dest(dest);
    if unzip {
        return dest == LOADER_DEST.to_ascii_lowercase();
    }
    dest == WIN64_DEST.to_ascii_lowercase()
        && (name.eq_ignore_ascii_case("version.dll")
            || name.eq_ignore_ascii_case("PandemoniumLoader.dll"))
}

/// Parse `1.2.3` or `v1.2.3`.
pub fn parse_version(value: &str) -> Result<Version> {
    let trimmed = value.trim();
    let trimmed = trimmed.strip_prefix('v').unwrap_or(trimmed);
    Version::parse(trimmed)
        .map_err(|error| Error::new(format!("invalid version {value:?}: {error}")))
}

/// True when `candidate` is a strictly newer semver than `current`.
pub fn is_newer(current: &str, candidate: &str) -> bool {
    match (parse_version(current), parse_version(candidate)) {
        (Ok(current), Ok(candidate)) => candidate > current,
        _ => false,
    }
}

/// True when a release may be offered on this channel.
pub fn eligible_for_channel(release: &Release, channel: Channel) -> bool {
    let Ok(version) = release.semver() else {
        return false;
    };
    match channel {
        Channel::Stable => version.pre.is_empty() && !release.channel.eq_ignore_ascii_case("beta"),
        // The beta channel accepts stable releases and prereleases; the
        // highest semver wins.
        Channel::Beta => true,
    }
}

/// Pick the newest compatible release that is newer than `current`.
///
/// Stable candidates must have an empty prerelease component. Beta accepts
/// any channel but still compares by semver, so `1.2.0` beats
/// `1.2.0-beta.9` and `1.3.0-beta.1` beats `1.2.0`.
pub fn select_update(
    current: &str,
    channel: Channel,
    game_build: Option<u64>,
    candidates: &[Release],
) -> Option<Release> {
    let current = parse_version(current).ok()?;
    candidates
        .iter()
        .filter(|release| eligible_for_channel(release, channel))
        .filter(|release| release.incompatibility(game_build).is_none())
        .filter_map(|release| release.semver().ok().map(|version| (version, release)))
        .filter(|(version, _)| *version > current)
        .max_by(|(left, _), (right, _)| left.cmp(right))
        .map(|(_, release)| release.clone())
}

// ---------------------------------------------------------------------------
// GitHub releases API (beta channel discovery)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct ApiRelease {
    #[serde(default)]
    pub tag_name: String,
    #[serde(default)]
    pub prerelease: bool,
    #[serde(default)]
    pub draft: bool,
    #[serde(default)]
    pub assets: Vec<ApiAsset>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct ApiAsset {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub browser_download_url: String,
}

impl ApiRelease {
    pub fn version(&self) -> Option<Version> {
        parse_version(&self.tag_name).ok()
    }

    pub fn asset(&self, name: &str) -> Option<&str> {
        self.assets
            .iter()
            .find(|asset| asset.name == name)
            .map(|asset| asset.browser_download_url.as_str())
    }
}

/// Newest non-draft prerelease in the API response (GitHub returns newest
/// first, but we compare versions instead of trusting the order).
pub(crate) fn newest_prerelease(releases: &[ApiRelease]) -> Option<&ApiRelease> {
    releases
        .iter()
        .filter(|release| release.prerelease && !release.draft)
        .filter_map(|release| release.version().map(|version| (version, release)))
        .max_by(|(left, _), (right, _)| compare_versions(left, right))
        .map(|(_, release)| release)
}

fn compare_versions(left: &Version, right: &Version) -> Ordering {
    left.cmp(right)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn release(version: &str, channel: &str, build: Option<u64>) -> Release {
        Release {
            version: version.into(),
            channel: channel.into(),
            api: "2.0.0".into(),
            game: Some(GameCompat {
                appid: Some(GAME_APPID),
                min_build: build.map(BuildValue::Number),
            }),
            files: vec![ReleaseFile {
                name: "PandemoniumLoader.dll".into(),
                url: "https://github.com/FieryWolfLevi/Pandemonium/releases/download/v1/PandemoniumLoader.dll".into(),
                sha256: "a".repeat(64),
                size: 10,
                dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/".into(),
                unzip: false,
            }],
            notes: String::new(),
        }
    }

    #[test]
    fn stable_ignores_prereleases_beta_accepts_them() {
        let candidates = vec![
            release("1.2.0", "stable", None),
            release("1.3.0-beta.1", "beta", None),
            release("1.3.0-beta.2", "beta", None),
        ];
        let stable = select_update("1.1.0", Channel::Stable, None, &candidates).unwrap();
        assert_eq!(stable.version, "1.2.0");

        let beta = select_update("1.1.0", Channel::Beta, None, &candidates).unwrap();
        assert_eq!(beta.version, "1.3.0-beta.2");
    }

    #[test]
    fn beta_prefers_stable_at_same_version() {
        let candidates = vec![
            release("1.2.0-beta.9", "beta", None),
            release("1.2.0", "stable", None),
        ];
        let picked = select_update("1.1.0", Channel::Beta, None, &candidates).unwrap();
        assert_eq!(picked.version, "1.2.0");
    }

    #[test]
    fn equal_or_older_is_not_offered() {
        let candidates = vec![release("1.2.0", "stable", None)];
        assert!(select_update("1.2.0", Channel::Stable, None, &candidates).is_none());
        assert!(select_update("1.3.0", Channel::Stable, None, &candidates).is_none());
        assert!(select_update("not-a-version", Channel::Stable, None, &candidates).is_none());
    }

    #[test]
    fn game_build_filters_updates() {
        let candidates = vec![
            release("1.2.0", "stable", Some(100)),
            release("1.3.0", "stable", Some(200)),
        ];
        let picked = select_update("1.1.0", Channel::Stable, Some(150), &candidates).unwrap();
        assert_eq!(picked.version, "1.2.0");
        // Unknown build: cannot prove incompatible, so the newest is offered.
        let picked = select_update("1.1.0", Channel::Stable, None, &candidates).unwrap();
        assert_eq!(picked.version, "1.3.0");
    }

    #[test]
    fn wrong_appid_is_incompatible() {
        let mut candidate = release("1.2.0", "stable", None);
        candidate.game.as_mut().unwrap().appid = Some(1);
        assert!(candidate.incompatibility(None).is_some());
        assert!(select_update("1.0.0", Channel::Stable, None, &[candidate]).is_none());
    }

    #[test]
    fn picks_newest_api_prerelease_by_semver() {
        let api = vec![
            ApiRelease {
                tag_name: "v1.3.0-beta.1".into(),
                prerelease: true,
                draft: false,
                assets: Vec::new(),
            },
            ApiRelease {
                tag_name: "v1.3.0-beta.3".into(),
                prerelease: true,
                draft: false,
                assets: Vec::new(),
            },
            ApiRelease {
                tag_name: "v1.2.0".into(),
                prerelease: false,
                draft: false,
                assets: Vec::new(),
            },
            ApiRelease {
                tag_name: "v9.9.9".into(),
                prerelease: true,
                draft: true,
                assets: Vec::new(),
            },
        ];
        assert_eq!(newest_prerelease(&api).unwrap().tag_name, "v1.3.0-beta.3");
    }

    #[test]
    fn unsafe_manifest_paths_are_rejected() {
        let mut candidate = release("1.2.0", "stable", None);
        candidate.files[0].dest = "../outside/".into();
        assert!(candidate.validate().is_err());

        candidate.files[0].dest = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/".into();
        candidate.files[0].name = "../PandemoniumLoader.dll".into();
        assert!(candidate.validate().is_err());

        candidate.files[0].name = "PandemoniumLoader.dll".into();
        candidate.files[0].sha256 = "xyz".into();
        assert!(candidate.validate().is_err());

        // Safe relative paths are still rejected when they are outside the two
        // installer-owned destinations.
        candidate.files[0].sha256 = "a".repeat(64);
        candidate.files[0].dest = "Mods/".into();
        assert!(candidate.validate().is_err());

        candidate.files[0].dest = WIN64_DEST.into();
        candidate.files[0].name = "SomeOther.dll".into();
        assert!(candidate.validate().is_err());

        candidate.files[0].name = "PandemoniumLoader.dll".into();
        candidate.validate().unwrap();
    }

    #[test]
    fn min_build_accepts_text_form() {
        let candidate: Release = serde_json::from_str(
            r#"{
                "version": "1.2.0",
                "channel": "stable",
                "game": {"appid": 4150720, "min_build": "123"},
                "files": [{
                    "name": "version.dll",
                    "url": "https://github.com/x/y/version.dll",
                    "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    "size": 1,
                    "dest": "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"
                }]
            }"#,
        )
        .unwrap();
        candidate.validate().unwrap();
        assert!(candidate.incompatibility(Some(122)).is_some());
        assert_eq!(candidate.incompatibility(Some(123)), None);
    }
}
