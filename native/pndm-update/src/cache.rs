//! `PandemoniumLoader/update/update-cache.json` - ETag and last-check bookkeeping.
//!
//! The cache stores the raw manifest that was verified last time. It lets an
//! offline game still show "update available" and keeps the 6-hour check
//! interval cheap: a re-check sends `If-None-Match` and GitHub answers 304.

use std::fs;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::release::Release;
use crate::settings::Channel;

/// Minimum time between network checks.
pub const CHECK_INTERVAL_SECS: u64 = 6 * 60 * 60;

/// Seconds since the Unix epoch, saturating at 0 before 1970.
pub fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

/// Persisted check state.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Cache {
    /// Unix time of the last successful network check.
    #[serde(default)]
    pub checked_at: u64,
    /// Channel the cached release belongs to.
    #[serde(default)]
    pub channel: Option<Channel>,
    /// ETag of the manifest response (`release.json`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub etag: Option<String>,
    /// ETag of the beta releases-list response.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_etag: Option<String>,
    /// URL the manifest came from.
    #[serde(default)]
    pub release_url: String,
    /// URL of the matching minisign signature.
    #[serde(default)]
    pub signature_url: String,
    /// Signature verified successfully when the manifest was fetched.
    #[serde(default)]
    pub signature_ok: bool,
    /// Last verified manifest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release: Option<Release>,
}

impl Cache {
    /// Load the cache; a missing or corrupt file is simply an empty cache.
    pub fn load(path: &Path) -> Self {
        fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    /// Save atomically. Errors are returned so the caller can log them, but
    /// they never change the outcome of a check.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let Some(parent) = path.parent() else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "cache path has no parent",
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

    /// True when a check ran within the last six hours for this channel.
    ///
    /// A failed attempt also counts, so a broken network does not make every
    /// launch retry immediately.
    pub fn is_fresh(&self, now: u64, channel: Channel) -> bool {
        self.checked_at != 0
            && self.channel == Some(channel)
            && now.saturating_sub(self.checked_at) < CHECK_INTERVAL_SECS
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::release::Release;

    fn sample_release() -> Release {
        Release {
            version: "1.2.3".into(),
            channel: "stable".into(),
            api: "2.0.0".into(),
            game: None,
            files: Vec::new(),
            notes: "notes".into(),
        }
    }

    #[test]
    fn freshness_boundary_and_channel() {
        let now = 1_000_000;
        let mut cache = Cache {
            checked_at: now - CHECK_INTERVAL_SECS + 1,
            channel: Some(Channel::Stable),
            release: Some(sample_release()),
            ..Cache::default()
        };
        assert!(cache.is_fresh(now, Channel::Stable));
        assert!(!cache.is_fresh(now, Channel::Beta));

        cache.checked_at = now - CHECK_INTERVAL_SECS;
        assert!(!cache.is_fresh(now, Channel::Stable));

        // A clock that jumped backwards must not force a network request.
        cache.checked_at = now + 60;
        assert!(cache.is_fresh(now, Channel::Stable));

        // A recent failed attempt (no cached manifest) also suppresses
        // another network request until the interval passes.
        let failed = Cache {
            checked_at: now - 10,
            channel: Some(Channel::Stable),
            release: None,
            ..Cache::default()
        };
        assert!(failed.is_fresh(now, Channel::Stable));
    }

    #[test]
    fn round_trip_cache() {
        let dir = std::env::temp_dir().join(format!(
            "pndm-update-cache-{}-{}",
            std::process::id(),
            now_unix()
        ));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("update-cache.json");
        let cache = Cache {
            checked_at: 42,
            channel: Some(Channel::Beta),
            etag: Some("\"abc\"".into()),
            api_etag: Some("\"api\"".into()),
            release_url: "https://github.com/x/y/release.json".into(),
            signature_url: "https://github.com/x/y/release.json.minisig".into(),
            signature_ok: true,
            release: Some(sample_release()),
        };
        cache.save(&path).unwrap();
        assert_eq!(Cache::load(&path), cache);

        fs::write(&path, b"broken").unwrap();
        assert_eq!(Cache::load(&path), Cache::default());
        fs::remove_dir_all(dir).unwrap();
    }
}
