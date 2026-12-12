//! `release.json`: fetching, minisign verification, validating, resolving files
//! and SHA-256 checks.
//!
//! Every `files[]` entry names a **directory** in `dest`, relative to the game
//! root and conventionally ending in `/`. The installed target is
//! `dest + name`; when `unzip` is true the asset is a zip that is extracted
//! into `dest` itself. Duplicate detection uses that final target, never the
//! shared directory string. The allowlist matches `native/pndm-update` and
//! `native/pndm-proxy`: `.../Win64/` may receive only `version.dll` and
//! `PandemoniumLoader.dll`, and `.../Win64/PandemoniumLoader/` may be the root
//! of an extracted asset. The manifest is written by
//! `tools/make_release_json.py`.
//!
//! The schema is intentionally forward-compatible: unknown fields are ignored
//! and `api`/`game` are kept as JSON so P2 can tighten them without breaking
//! older installers.

use std::cmp::Ordering;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::Duration;

use minisign_verify::{PublicKey, Signature};
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::error::{Context, Error, Result};

mod embedded {
    include!(concat!(env!("OUT_DIR"), "/release_pubkey.rs"));
}

pub const RELEASE_JSON_URL: &str =
    "https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/release.json";
pub const RELEASE_BASE_URL: &str =
    "https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/";
const MAX_RELEASE_JSON: u64 = 2 * 1024 * 1024;
const MAX_SIGNATURE_BYTES: u64 = 64 * 1024;
const MAX_FILE_BYTES: u64 = 512 * 1024 * 1024;
const USER_AGENT: &str = concat!(
    "PandemoniumInstaller/",
    env!("PNDM_RELEASE_VERSION"),
    " (+https://github.com/FieryWolfLevi/Pandemonium)"
);

#[derive(Debug, Clone, Deserialize)]
pub struct Release {
    pub version: String,
    #[serde(default)]
    pub files: Vec<ReleaseFile>,
    #[serde(default)]
    pub api: Option<Value>,
    #[serde(default)]
    pub game: Option<Value>,
    #[serde(default)]
    pub notes: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReleaseFile {
    pub name: String,
    pub url: String,
    pub sha256: String,
    /// Directory relative to the game root. The installed target is
    /// `dest + name` unless `unzip` is set, in which case this is the
    /// extraction root.
    pub dest: String,
    /// Extract this asset as a zip into `dest` instead of copying it.
    #[serde(default)]
    pub unzip: bool,
    /// Optional size metadata used by other consumers of the same manifest.
    #[serde(default)]
    pub size: u64,
}

/// The only directory in which the two loader DLLs may be installed.
pub const WIN64_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
/// The only directory that may be the root of an extracted asset.
pub const LOADER_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader";

fn normalized_dest(value: &str) -> String {
    value
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_ascii_lowercase()
}

/// One of the two installer-owned destination directories.
pub fn is_allowed_destination(dest: &str, name: &str, unzip: bool) -> bool {
    let dest = normalized_dest(dest);
    if unzip {
        return dest == LOADER_DEST.to_ascii_lowercase();
    }
    dest == WIN64_DEST.to_ascii_lowercase()
        && (name.eq_ignore_ascii_case("version.dll")
            || name.eq_ignore_ascii_case("PandemoniumLoader.dll"))
}

#[derive(Debug, Clone)]
pub enum Source {
    Remote { base: String },
    Local { dir: PathBuf },
}

impl Source {
    pub fn label(&self) -> String {
        match self {
            Source::Remote { .. } => "GitHub Releases".to_owned(),
            Source::Local { dir } => format!("Local folder: {}", dir.display()),
        }
    }
}

#[derive(Debug, Clone)]
pub struct LoadedRelease {
    pub release: Release,
    pub source: Source,
}

#[derive(Debug, Clone)]
pub struct Compatibility {
    /// `None` when the declaration is informational only.
    pub compatible: Option<bool>,
    pub declared: String,
}

impl Release {
    pub fn validate(&self) -> Result<()> {
        if self.version.trim().is_empty() {
            return Err(Error::new("release.json has an empty \"version\""));
        }
        if self.files.is_empty() {
            return Err(Error::new("release.json contains no files"));
        }

        let mut seen = std::collections::HashSet::new();
        for file in &self.files {
            if file.name.trim().is_empty() {
                return Err(Error::new("release.json has a file with an empty name"));
            }
            if file.name.contains(['/', '\\', ':'])
                || matches!(file.name.as_str(), "." | "..")
                || file.name.chars().any(|ch| ch.is_control())
            {
                return Err(Error::new(format!(
                    "release.json file name \"{}\" must be one safe path component",
                    file.name
                )));
            }
            if !is_sha256(&file.sha256) {
                return Err(Error::new(format!(
                    "release.json has an invalid sha256 for \"{}\"",
                    file.name
                )));
            }
            safe_rel_path(&file.dest)?;
            if !is_allowed_destination(&file.dest, &file.name, file.unzip) {
                return Err(Error::new(format!(
                    "release.json dest \"{}\" for \"{}\" is outside the installer allowlist \
                     ({WIN64_DEST}/ for version.dll/PandemoniumLoader.dll, \
                     {LOADER_DEST}/ for an unzipped asset)",
                    file.dest, file.name
                )));
            }
            // Duplicates are judged on what would actually be written: the
            // directory plus the asset name, or the extraction root itself.
            let target = file.target_rel()?;
            if !seen.insert(target.to_string_lossy().to_ascii_lowercase()) {
                return Err(Error::new(format!(
                    "release.json lists the target \"{}\" twice",
                    target.display()
                )));
            }
        }

        for required in ["version.dll", "PandemoniumLoader.dll"] {
            let Some(file) = self
                .files
                .iter()
                .find(|f| f.name.eq_ignore_ascii_case(required))
            else {
                return Err(Error::new(format!(
                    "release.json is missing {required}; refusing a partial install"
                )));
            };
            if !is_allowed_destination(&file.dest, &file.name, file.unzip) {
                return Err(Error::new(format!(
                    "release.json must install {required} into {WIN64_DEST}/ (got \"{}\")",
                    file.dest
                )));
            }
        }
        Ok(())
    }

    pub fn compatibility(&self, build_id: Option<&str>) -> Compatibility {
        let Some(game) = &self.game else {
            return Compatibility {
                compatible: None,
                declared: "unrestricted".to_owned(),
            };
        };

        match game {
            Value::Null => Compatibility {
                compatible: None,
                declared: "unrestricted".to_owned(),
            },
            Value::String(s) => Compatibility {
                compatible: None,
                declared: if s.trim().is_empty() {
                    "unrestricted".to_owned()
                } else {
                    s.clone()
                },
            },
            Value::Object(map) => {
                let current = build_id.and_then(|b| b.trim().parse::<u64>().ok());
                let mut compatible = None;
                let mut parts = Vec::new();

                for key in ["buildid", "build_id", "build"] {
                    if let Some(value) = map.get(key) {
                        let declared = json_scalar(value);
                        if let (Some(current), Some(wanted)) =
                            (current, declared.trim().parse::<u64>().ok())
                        {
                            compatible = Some(current == wanted);
                        }
                        parts.push(format!("build {declared}"));
                        break;
                    }
                }

                for (key, label) in [("min_buildid", "min build"), ("max_buildid", "max build")] {
                    if let Some(value) = map.get(key) {
                        let declared = json_scalar(value);
                        if let (Some(current), Some(bound)) =
                            (current, declared.trim().parse::<u64>().ok())
                        {
                            let ok = if key == "min_buildid" {
                                current >= bound
                            } else {
                                current <= bound
                            };
                            compatible = Some(compatible.unwrap_or(true) && ok);
                        }
                        parts.push(format!("{label} {declared}"));
                    }
                }

                if let Some(values) = map.get("builds").and_then(Value::as_array) {
                    let builds: Vec<u64> = values
                        .iter()
                        .filter_map(|v| json_scalar(v).parse::<u64>().ok())
                        .collect();
                    if let Some(current) = current {
                        compatible = Some(builds.contains(&current));
                    }
                    parts.push(format!(
                        "builds {}",
                        values.iter().map(json_scalar).collect::<Vec<_>>().join(", ")
                    ));
                }

                for (key, label) in [("min", "min"), ("max", "max")] {
                    if let Some(value) = map.get(key) {
                        parts.push(format!("{label} {}", json_scalar(value)));
                    }
                }

                if parts.is_empty() {
                    parts.push(
                        serde_json::to_string(game)
                            .unwrap_or_else(|_| "declared range".to_owned()),
                    );
                }
                Compatibility {
                    compatible,
                    declared: parts.join(", "),
                }
            }
            other => Compatibility {
                compatible: None,
                declared: serde_json::to_string(other)
                    .unwrap_or_else(|_| "declared range".to_owned()),
            },
        }
    }
}

impl ReleaseFile {
    /// Path relative to the game root that this entry writes.
    ///
    /// * normal asset: `dest/name` (one file)
    /// * `unzip` asset: `dest` (a directory tree)
    pub fn target_rel(&self) -> Result<PathBuf> {
        if self.name.contains(['/', '\\', ':'])
            || matches!(self.name.as_str(), "" | "." | "..")
            || self.name.chars().any(|ch| ch.is_control())
        {
            return Err(Error::new(format!(
                "release.json file name \"{}\" must be one safe path component",
                self.name
            )));
        }
        let dir = safe_rel_path(&self.dest)?;
        if self.unzip {
            Ok(dir)
        } else {
            Ok(dir.join(&self.name))
        }
    }
}

fn json_scalar(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

pub fn load_latest(allow_unsigned: bool) -> Result<LoadedRelease> {
    let bytes = http_get(RELEASE_JSON_URL, MAX_RELEASE_JSON, None)
        .context(|| format!("Could not download {RELEASE_JSON_URL}"))?;
    verify_remote_signature(&bytes, allow_unsigned)?;

    let release: Release = serde_json::from_slice(&bytes)
        .context(|| "release.json is not valid JSON".to_owned())?;
    release.validate()?;
    Ok(LoadedRelease {
        release,
        source: Source::Remote {
            base: RELEASE_BASE_URL.to_owned(),
        },
    })
}

fn verify_remote_signature(release_json: &[u8], allow_unsigned: bool) -> Result<()> {
    let Some(key) = embedded_key() else {
        if allow_unsigned {
            eprintln!(
                "warning: this installer has no embedded release public key; \
                 the GitHub release is NOT signature-verified (--allow-unsigned)"
            );
            return Ok(());
        }
        return Err(Error::new(
            "This installer was built without the release signing key \
             (api/release-pubkey.minisign), so it cannot verify GitHub releases.\n\
             Reinstall a signed build, or pass --allow-unsigned to install anyway.",
        ));
    };

    let url = format!("{RELEASE_JSON_URL}.minisig");
    let signature = http_get(&url, MAX_SIGNATURE_BYTES, None)
        .context(|| format!("Could not download {url}"))?;
    verify_with_key(key, release_json, &signature)
}

pub fn load_from_dir(dir: impl AsRef<Path>) -> Result<LoadedRelease> {
    let dir = dir.as_ref();
    let json_path = dir.join("release.json");
    let bytes = std::fs::read(&json_path)
        .context(|| format!("Could not read {}", json_path.display()))?;

    let sig_path = dir.join("release.json.minisig");
    if sig_path.is_file() {
        let signature = std::fs::read(&sig_path)
            .context(|| format!("Could not read {}", sig_path.display()))?;
        verify_release_signature(&bytes, Some(&signature))?;
    }

    let release: Release =
        serde_json::from_slice(&bytes).context(|| "release.json is not valid JSON".to_owned())?;
    release.validate()?;
    Ok(LoadedRelease {
        release,
        source: Source::Local {
            dir: dir.to_path_buf(),
        },
    })
}

/// The minisign public key compiled into this build, if any.
pub fn embedded_key() -> Option<&'static str> {
    embedded::RELEASE_PUBKEY
}

/// Verify `release.json` with the public key compiled into the installer.
///
/// Local `--from-dir` installs only call this when a `.minisig` file is
/// actually present. A signed build rejects a signature that does not match;
/// an unsigned build (no embedded key) cannot verify and therefore ignores a
/// local signature with a warning.
pub fn verify_release_signature(release_json: &[u8], signature: Option<&[u8]>) -> Result<()> {
    let Some(signature) = signature else {
        return Ok(());
    };
    let Some(key) = embedded_key() else {
        eprintln!(
            "warning: this installer has no embedded release public key; \
             the local signature was not verified"
        );
        return Ok(());
    };
    verify_with_key(key, release_json, signature)
}

fn verify_with_key(key_text: &str, release_json: &[u8], signature_bytes: &[u8]) -> Result<()> {
    let key = PublicKey::decode(key_text)
        .map_err(|error| Error::new(format!("invalid minisign public key: {error}")))?;
    let signature_text = std::str::from_utf8(signature_bytes)
        .map_err(|_| Error::new("release.json.minisig is not valid UTF-8"))?;
    let signature = Signature::decode(signature_text)
        .map_err(|error| Error::new(format!("invalid minisign signature: {error}")))?;
    key.verify(release_json, &signature, true)
        .map_err(|error| Error::new(format!("release.json signature rejected: {error}")))
}

impl LoadedRelease {
    /// Download one release file. Verification is a separate step so the UI
    /// can show download and verify as distinct weighted phases.
    pub fn file_bytes(
        &self,
        file: &ReleaseFile,
        mut progress: impl FnMut(f32),
    ) -> Result<Vec<u8>> {
        match &self.source {
            Source::Local { dir } => {
                let path = local_file(dir, file)?;
                let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                if size > MAX_FILE_BYTES {
                    return Err(Error::new(format!(
                        "{} is unexpectedly large ({size} bytes)",
                        path.display()
                    )));
                }
                let bytes = std::fs::read(&path)
                    .context(|| format!("Could not read {}", path.display()))?;
                progress(1.0);
                Ok(bytes)
            }
            Source::Remote { base } => {
                let url = if file.url.starts_with("https://") {
                    file.url.clone()
                } else if file.url.starts_with("http://") {
                    return Err(Error::new(
                        "release.json points at an insecure http:// URL; refusing",
                    ));
                } else {
                    format!(
                        "{}/{}",
                        base.trim_end_matches('/'),
                        file.url.trim_start_matches("./")
                    )
                };
                http_get(&url, MAX_FILE_BYTES, Some(&mut progress))
                    .context(|| format!("Could not download {}", file.name))
            }
        }
    }
}

fn local_file(dir: &Path, file: &ReleaseFile) -> Result<PathBuf> {
    let mut candidates = vec![file.name.clone()];
    let url_name = file
        .url
        .split(['?', '#'])
        .next()
        .unwrap_or(&file.url)
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .to_owned();
    if !url_name.is_empty() {
        candidates.push(url_name);
    }
    let dest_name = file
        .dest
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .to_owned();
    if !dest_name.is_empty() {
        candidates.push(dest_name);
    }

    for name in candidates {
        if name.contains('/') || name.contains('\\') || name.is_empty() {
            continue;
        }
        let path = dir.join(name);
        if path.is_file() {
            return Ok(path);
        }
    }
    Err(Error::new(format!(
        "{} is missing from {}",
        file.name,
        dir.display()
    )))
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

pub fn verify_sha256(bytes: &[u8], expected: &str) -> Result<()> {
    let actual = sha256_hex(bytes);
    if actual.eq_ignore_ascii_case(expected.trim()) {
        Ok(())
    } else {
        Err(Error::new(format!(
            "SHA-256 mismatch: expected {}, got {}",
            expected.trim().to_ascii_lowercase(),
            actual
        )))
    }
}

fn is_sha256(value: &str) -> bool {
    value.trim().len() == 64 && value.trim().chars().all(|c| c.is_ascii_hexdigit())
}

/// Turn a `dest` from release.json into a relative path, rejecting traversal,
/// absolute paths and Windows drive prefixes.
pub fn safe_rel_path(dest: &str) -> Result<PathBuf> {
    let dest = dest.trim();
    if dest.is_empty() {
        return Err(Error::new("release.json has an empty \"dest\""));
    }
    let normalized = dest.replace('\\', "/");
    if normalized.starts_with('/') {
        return Err(Error::new(format!(
            "release.json dest \"{dest}\" must be relative"
        )));
    }
    let mut path = PathBuf::new();
    for segment in normalized.split('/') {
        if segment.is_empty() || segment == "." {
            continue;
        }
        if segment == ".." {
            return Err(Error::new(format!(
                "release.json dest \"{dest}\" must not contain \"..\""
            )));
        }
        if segment.contains(':') {
            return Err(Error::new(format!(
                "release.json dest \"{dest}\" must not contain a drive or stream prefix"
            )));
        }
        if segment.chars().any(|ch| ch.is_control()) {
            return Err(Error::new(format!(
                "release.json dest \"{dest}\" must not contain control characters"
            )));
        }
        path.push(segment);
    }
    if path.as_os_str().is_empty() {
        return Err(Error::new(format!(
            "release.json dest \"{dest}\" is not a file path"
        )));
    }
    Ok(path)
}

/// Numeric semver-ish comparison, tolerant of a leading `v` and prereleases.
pub fn version_cmp(a: &str, b: &str) -> Ordering {
    fn core(v: &str) -> (Vec<u64>, Option<&str>) {
        let v = v.trim().trim_start_matches('v');
        let (core, pre) = match v.split_once('-') {
            Some((core, pre)) => (core, Some(pre)),
            None => (v, None),
        };
        let nums = core
            .split('.')
            .map(|p| {
                p.chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect::<String>()
                    .parse::<u64>()
                    .unwrap_or(0)
            })
            .collect::<Vec<_>>();
        (nums, pre)
    }

    let (mut an, apre) = core(a);
    let (mut bn, bpre) = core(b);
    let len = an.len().max(bn.len());
    an.resize(len, 0);
    bn.resize(len, 0);
    match an.cmp(&bn) {
        Ordering::Equal => match (apre, bpre) {
            (None, None) => Ordering::Equal,
            (None, Some(_)) => Ordering::Greater,
            (Some(_), None) => Ordering::Less,
            (Some(a), Some(b)) => a.cmp(b),
        },
        other => other,
    }
}

fn allowed_host(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    let host = rest
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("")
        .rsplit('@')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("");
    host.eq_ignore_ascii_case("github.com") || host.to_ascii_lowercase().ends_with(".githubusercontent.com")
}

fn redirect_location(current: &str, response: &ureq::Response) -> Result<String> {
    let status = response.status();
    let location = response
        .header("location")
        .ok_or_else(|| Error::new(format!("HTTP {status} without a Location header")))?;
    let next = resolve_location(current, location);
    if !allowed_host(&next) {
        return Err(Error::new(format!(
            "Refusing a redirect outside GitHub: {next}"
        )));
    }
    Ok(next)
}

fn resolve_location(base: &str, location: &str) -> String {    if location.starts_with("https://") || location.starts_with("http://") {
        return location.to_owned();
    }
    if location.starts_with('/') {
        if let Some(scheme_end) = base.find("://") {
            let after_scheme = &base[scheme_end + 3..];
            if let Some(host_end) = after_scheme.find('/') {
                return format!("{}{}", &base[..scheme_end + 3 + host_end], location);
            }
        }
        return location.to_owned();
    }
    match base.rfind('/') {
        Some(idx) => format!("{}/{}", &base[..idx], location),
        None => location.to_owned(),
    }
}

fn agent() -> &'static ureq::Agent {
    static AGENT: std::sync::OnceLock<ureq::Agent> = std::sync::OnceLock::new();
    AGENT.get_or_init(|| {
        ureq::builder()
            .user_agent(USER_AGENT)
            .redirects(0)
            .timeout_connect(Duration::from_secs(10))
            .timeout_read(Duration::from_secs(30))
            .timeout_write(Duration::from_secs(30))
            .build()
    })
}

fn http_get(
    url: &str,
    max_bytes: u64,
    mut progress: Option<&mut dyn FnMut(f32)>,
) -> Result<Vec<u8>> {
    let mut current = url.to_owned();
    for _ in 0..6 {
        if !allowed_host(&current) {
            return Err(Error::new(format!(
                "Refusing to download from a host that is not GitHub: {current}"
            )));
        }
        let response = match agent().get(&current).call() {
            Ok(response) => response,
            Err(ureq::Error::Status(code, response)) => {
                if (300..400).contains(&code) {
                    current = redirect_location(&current, &response)?;
                    continue;
                }
                return Err(Error::new(format!(
                    "HTTP {code} {} for {current}",
                    response.status_text()
                )));
            }
            Err(err) => return Err(Error::new(format!("Request failed for {current}: {err}"))),
        };

        let status = response.status();
        if (300..400).contains(&status) {
            current = redirect_location(&current, &response)?;
            continue;
        }
        if !(200..300).contains(&status) {
            return Err(Error::new(format!(
                "HTTP {status} {} for {current}",
                response.status_text()
            )));
        }

        let total = response
            .header("content-length")
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|n| *n > 0);
        if let Some(total) = total {
            if total > max_bytes {
                return Err(Error::new(format!(
                    "Download is too large ({total} bytes): {current}"
                )));
            }
        }

        let mut reader = response.into_reader().take(max_bytes + 1);
        let mut bytes = Vec::with_capacity(total.unwrap_or(64 * 1024) as usize);
        let mut chunk = [0u8; 64 * 1024];
        loop {
            let read = reader
                .read(&mut chunk)
                .context(|| format!("Download interrupted: {current}"))?;
            if read == 0 {
                break;
            }
            bytes.extend_from_slice(&chunk[..read]);
            if bytes.len() as u64 > max_bytes {
                return Err(Error::new(format!("Download is too large: {current}")));
            }
            if let (Some(cb), Some(total)) = (progress.as_deref_mut(), total) {
                cb((bytes.len() as f32 / total as f32).clamp(0.0, 1.0));
            }
        }
        if let Some(cb) = progress.as_deref_mut() {
            cb(1.0);
        }
        return Ok(bytes);
    }
    Err(Error::new("Too many redirects"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_json() -> String {
        format!(
            r#"{{
                "version": "0.2.0",
                "files": [
                    {{"name":"version.dll","url":"https://github.com/x/y/releases/download/v0.2.0/version.dll","sha256":"{}","dest":"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"}},
                    {{"name":"PandemoniumLoader.dll","url":"PandemoniumLoader.dll","sha256":"{}","dest":"PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"}}
                ],
                "api": {{"major": 1}},
                "game": {{"min_buildid": 17700000, "max_buildid": 17800000}}
            }}"#,
            "a".repeat(64),
            "b".repeat(64)
        )
    }

    #[test]
    fn parses_and_validates_release_json() {
        let release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.validate().unwrap();
        assert_eq!(release.version, "0.2.0");
        assert_eq!(release.files.len(), 2);
        assert_eq!(release.files[0].dest, "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/");
        assert_eq!(
            release.files[0].target_rel().unwrap(),
            PathBuf::from("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll")
        );

        let compat = release.compatibility(Some("17750441"));
        assert_eq!(compat.compatible, Some(true));
        assert!(compat.declared.contains("min build"));
        assert_eq!(release.compatibility(Some("19000000")).compatible, Some(false));
        assert_eq!(release.compatibility(None).compatible, None);
    }

    #[test]
    fn destination_is_a_directory_and_unzip_extracts_into_it() {
        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.files.push(ReleaseFile {
            name: "loader-scripts.zip".into(),
            url: "loader-scripts.zip".into(),
            sha256: "c".repeat(64),
            dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/".into(),
            unzip: true,
            size: 0,
        });
        release.validate().unwrap();
        assert_eq!(
            release.files[2].target_rel().unwrap(),
            PathBuf::from("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader")
        );

        // Two unzipped assets share the same final target directory.
        let mut duplicate = release.clone();
        duplicate.files.push(ReleaseFile {
            name: "scripts-again.zip".into(),
            url: "scripts-again.zip".into(),
            sha256: "d".repeat(64),
            dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/".into(),
            unzip: true,
            size: 0,
        });
        let err = duplicate.validate().unwrap_err().to_string();
        assert!(err.contains("lists the target"), "{err}");
    }

    #[test]
    fn rejects_destinations_outside_the_native_allowlist() {
        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();

        // A file path instead of a directory is not the contract.
        release.files[0].dest =
            "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll".into();
        assert!(release.validate().is_err());

        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.files[0].dest = "Mods/".into();
        assert!(release.validate().is_err());

        // An unzipped asset may only target the PandemoniumLoader folder.
        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.files.push(ReleaseFile {
            name: "loader-scripts.zip".into(),
            url: "loader-scripts.zip".into(),
            sha256: "c".repeat(64),
            dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/".into(),
            unzip: true,
            size: 0,
        });
        assert!(release.validate().is_err());
    }

    #[test]
    fn rejects_unsafe_destinations() {
        assert!(safe_rel_path("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/install.json").is_ok());
        assert!(safe_rel_path("../outside.dll").is_err());
        assert!(safe_rel_path("a/../../b").is_err());
        assert!(safe_rel_path("/etc/passwd").is_err());
        assert!(safe_rel_path("C:\\Windows\\system32\\x.dll").is_err());
        assert!(safe_rel_path("").is_err());
    }

    #[test]
    fn rejects_partial_or_bad_releases() {
        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.files.pop();
        assert!(release.validate().is_err());

        let mut release: Release = serde_json::from_str(&sample_json()).unwrap();
        release.files[0].sha256 = "xyz".to_owned();
        assert!(release.validate().is_err());
    }

    #[test]
    fn compares_versions() {
        assert_eq!(version_cmp("0.2.0", "0.1.9"), Ordering::Greater);
        assert_eq!(version_cmp("v1.0.0", "1.0.0"), Ordering::Equal);
        assert_eq!(version_cmp("1.0.0-beta.1", "1.0.0"), Ordering::Less);
        assert_eq!(version_cmp("1.0.0-beta.2", "1.0.0-beta.1"), Ordering::Greater);
        assert_eq!(version_cmp("1.10.0", "1.9.9"), Ordering::Greater);
    }

    #[test]
    fn hashes_known_value() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn only_github_hosts_are_allowed() {
        assert!(allowed_host("https://github.com/x/y"));
        assert!(allowed_host(
            "https://objects.githubusercontent.com/a/b?x=1"
        ));
        assert!(allowed_host(
            "https://release-assets.githubusercontent.com/github/x"
        ));
        assert!(!allowed_host("https://evil.example/x"));
        assert!(!allowed_host("https://github.com.evil.example/x"));
        assert!(!allowed_host("http://github.com/x"));
        assert!(!allowed_host("https://evilgithubusercontent.com/x"));
    }

    #[test]
    fn resolves_relative_redirects_on_the_same_host() {
        assert_eq!(
            resolve_location(
                "https://github.com/a/b/release.json",
                "https://objects.githubusercontent.com/x"
            ),
            "https://objects.githubusercontent.com/x"
        );
        assert_eq!(
            resolve_location("https://github.com/a/b/release.json", "file.bin"),
            "https://github.com/a/b/file.bin"
        );
    }

    #[test]
    fn loads_local_release() {        let dir = std::env::temp_dir().join(format!(
            "pndm-release-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("release.json"), sample_json()).unwrap();
        let loaded = load_from_dir(&dir).expect("local release");
        assert_eq!(loaded.release.version, "0.2.0");
        match loaded.source {
            Source::Local { dir: ref d } => assert_eq!(d, &dir),
            _ => panic!("wrong source"),
        }
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn verifies_a_generated_minisign_keypair() {
        use base64::Engine;
        use base64::engine::general_purpose::STANDARD as BASE64;
        use ed25519_dalek::{Signer, SigningKey};

        let message = br#"{"version":"1.2.3"}"#;
        let signing = SigningKey::from_bytes(&[7u8; 32]);
        let key_id = [1u8, 2, 3, 4, 5, 6, 7, 8];

        let mut key_blob = Vec::new();
        key_blob.extend_from_slice(b"Ed");
        key_blob.extend_from_slice(&key_id);
        key_blob.extend_from_slice(signing.verifying_key().as_bytes());
        let key_text = format!(
            "untrusted comment: minisign public key\n{}\n",
            BASE64.encode(key_blob)
        );

        let signature = signing.sign(message).to_bytes();
        let trusted_comment = "timestamp:1700000000\tfile:release.json";
        let mut signature_blob = Vec::new();
        signature_blob.extend_from_slice(b"Ed");
        signature_blob.extend_from_slice(&key_id);
        signature_blob.extend_from_slice(&signature);
        let global = signing.sign(
            &[signature.as_slice(), trusted_comment.as_bytes()].concat(),
        );
        let signature_text = format!(
            "untrusted comment: signature from test minisign key\n{}\ntrusted comment: {}\n{}\n",
            BASE64.encode(signature_blob),
            trusted_comment,
            BASE64.encode(global.to_bytes())
        );

        verify_with_key(&key_text, message, signature_text.as_bytes())
            .expect("valid signature");
        assert!(verify_with_key(&key_text, b"tampered", signature_text.as_bytes()).is_err());
    }

    #[test]
    fn local_signature_is_optional_but_checked_when_present() {
        let dir = std::env::temp_dir().join(format!(
            "pndm-release-sig-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("release.json"), sample_json()).unwrap();
        std::fs::write(dir.join("release.json.minisig"), b"not a signature").unwrap();
        // When no key is embedded the local file stays usable; when a key is
        // embedded the malformed signature must be rejected.
        let result = load_from_dir(&dir);
        if embedded_key().is_some() {
            assert!(result.is_err());
        } else {
            assert!(result.is_ok());
        }
        std::fs::remove_dir_all(&dir).ok();
    }
}
