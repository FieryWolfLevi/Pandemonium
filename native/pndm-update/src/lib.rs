//! Signed, staged self-update for `PandemoniumLoader.dll`.
//!
//! This crate implements a background HTTPS
//! check against GitHub Releases, a 6-hour ETag cache, minisign verification
//! of `release.json`, SHA-256 verification of every asset, and atomic staging
//! into `<Win64>/PandemoniumLoader/update/pending/` for the `version.dll` shim
//! to apply before the loader DLL is mapped.
//!
//! Everything is best-effort: network failures, bad signatures, full disks
//! and malformed JSON are logged to `update/update.log` and reported in
//! `update/update-status.json`; none of them abort the game.
//!
//! # pndm-loader integration
//!
//! Call [`start`] once on the loader worker after the loader paths are known.
//! It loads `update/update.json`, reads the user's mode/channel/network
//! settings and returns immediately with a background thread:
//!
//! ```ignore
//! // In pndm-loader, after `LoaderPaths` has been computed and the worker
//! // thread is outside `DllMain`:
//! let _update_thread = pndm_update::start(
//!     &paths,
//!     env!("CARGO_PKG_VERSION"),
//!     game_build,                  // Option<u64>, from appmanifest/ACF
//! );
//! ```
//!
//! The thread writes `update/update-status.json` (state, versions, notes, error) for
//! the Lua Mods panel. To run a user-requested "Check now", use [`check_now`]
//! the same way; to force a particular channel use [`check`].
//!
//! After the title screen is reachable, write the boot-success marker. The
//! shim counts failed boots and restores `update/previous/` after two misses:
//!
//! ```ignore
//! // Call this on a normal game-thread tick once the title screen is up.
//! // It is cheap: one atomic file write, and it is ignored on failure.
//! pndm_update::mark_boot_ok(paths.loader_paths());
//! ```
//!
//! No part of this crate may be called from `DllMain`: it does file and
//! network I/O.

mod cache;
mod error;
mod http;
mod paths;
mod release;
mod settings;
mod signature;
mod stage;

use std::borrow::Cow;
use std::fs;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};

use std::thread::{self, JoinHandle};

use serde::Serialize;

use pndm_common::LoaderPaths;

pub use cache::{now_unix, CHECK_INTERVAL_SECS};
pub use error::{Error, Result};
pub use paths::Paths;
pub use release::{
    eligible_for_channel, is_newer, parse_version, select_update, BuildValue, GameCompat, Release,
    ReleaseFile, GAME_APPID,
};
pub use settings::{Channel, Mode, Settings};
pub use stage::{sha256_hex, PendingFile, PendingManifest};

use cache::Cache;
use http::{Fetched, Http, HttpClient};
use release::{newest_prerelease, ApiRelease};

/// Stable-channel manifest (`/releases/latest` excludes prereleases).
pub const STABLE_RELEASE_JSON: &str =
    "https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/release.json";

/// Beta-channel discovery endpoint. The unauthenticated limit is 60/h; the
/// 6-hour interval keeps us far below it.
pub const RELEASES_API: &str =
    "https://api.github.com/repos/FieryWolfLevi/Pandemonium/releases?per_page=20";

const RELEASE_JSON: &str = "release.json";
const RELEASE_SIGNATURE: &str = "release.json.minisig";

/// Outcome category shown in the Mods panel.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum State {
    /// `mode: "off"` or the network switch is off with no cached offer.
    Disabled,
    /// Network is disabled and there is no cached offer.
    Offline,
    /// Running the newest release for this channel.
    UpToDate,
    /// A newer, compatible release is available (or already staged).
    Available,
    /// Downloading and verifying an update into `pending/`.
    Installing,
    /// Verified files are waiting in `pending/`.
    Staged,
    /// A newer release exists but does not support this game build.
    Incompatible,
    /// Something failed; the game keeps running and the error is logged.
    Error,
}

/// Result of one check, also serialized to `update/update-status.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct UpdateStatus {
    pub state: State,
    pub current_version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latest_version: Option<String>,
    pub channel: Channel,
    pub mode: Mode,
    /// `release.json` had a valid minisign signature from the embedded key.
    pub verified: bool,
    /// Auto mode may stage this release (key present and signature valid).
    pub can_apply: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub api: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Unix time of the check.
    pub checked_at: u64,
    /// Answered without a network request.
    pub from_cache: bool,
}

impl UpdateStatus {
    fn base(current: &str, channel: Channel, mode: Mode, now: u64, from_cache: bool) -> Self {
        Self {
            state: State::UpToDate,
            current_version: current.to_string(),
            latest_version: None,
            channel,
            mode,
            verified: false,
            can_apply: false,
            notes: None,
            api: None,
            warning: None,
            error: None,
            checked_at: now,
            from_cache,
        }
    }
}

/// Check for an update on the calling thread (which must not be the game
/// thread). This is the function behind the background worker.
///
/// `game_build` is the Steam build id when known; releases with a higher
/// `game.min_build` are reported as [`State::Incompatible`].
pub fn check(
    paths: &Paths,
    channel: Channel,
    current_version: &str,
    game_build: Option<u64>,
) -> UpdateStatus {
    check_impl(paths.clone(), channel, current_version, game_build, false)
}

/// Like [`check`] but ignores the 6-hour interval (the "Check now" button).
pub fn check_now(
    paths: &Paths,
    channel: Channel,
    current_version: &str,
    game_build: Option<u64>,
) -> UpdateStatus {
    check_impl(paths.clone(), channel, current_version, game_build, true)
}

/// Start the update check on a named background thread.
///
/// Settings are read from `update/update.json`. Returns `None` when the
/// mode is `Off` or the thread could not be created; this function never
/// blocks and never panics the game.
pub fn start(
    paths: &Paths,
    current_version: &str,
    game_build: Option<u64>,
) -> Option<JoinHandle<UpdateStatus>> {
    let paths = paths.clone();
    let (settings, settings_error) = Settings::try_load(&paths.settings());
    if let Some(error) = settings_error {
        log(&paths, "warn", &format!("settings: {error}"));
    }
    if settings.mode == Mode::Off {
        return None;
    }

    let channel = settings.channel;
    let current = current_version.to_string();
    let worker_paths = paths.clone();
    match thread::Builder::new()
        .name("pndm-update".into())
        .spawn(move || check_impl(worker_paths, channel, &current, game_build, false))
    {
        Ok(handle) => Some(handle),
        Err(error) => {
            log(
                &paths,
                "error",
                &format!("cannot start update thread: {error}"),
            );
            None
        }
    }
}

static STAGING_IN_FLIGHT: AtomicBool = AtomicBool::new(false);

struct InFlightGuard<'a>(&'a AtomicBool);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Download, verify, and stage the newest compatible release on a background
/// thread (`"pndm-update-stage"`).
///
/// Writes [`State::Installing`] to `update/update-status.json` immediately and
/// transitions to [`State::Staged`] or [`State::Error`] when finished.
/// Concurrent calls and unverified builds (missing embedded minisign key or
/// invalid signature) are refused cleanly without panicking.
pub fn stage_now(
    paths: &Paths,
    current_version: &str,
    game_build: Option<u64>,
) -> std::result::Result<(), String> {
    stage_now_with(
        paths,
        current_version,
        game_build,
        signature::embedded_key().map(Cow::Borrowed),
        HttpClient::new,
        &STAGING_IN_FLIGHT,
    )
    .map(|_| ())
}

pub(crate) fn stage_now_with<H, F>(
    paths: &Paths,
    current_version: &str,
    game_build: Option<u64>,
    pubkey: Option<Cow<'static, str>>,
    client_factory: F,
    in_flight: &'static AtomicBool,
) -> std::result::Result<JoinHandle<UpdateStatus>, String>
where
    H: Http + 'static,
    F: FnOnce() -> H + Send + 'static,
{
    if in_flight
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return Err("update installation is already in progress".into());
    }
    let guard = InFlightGuard(in_flight);

    let paths = paths.clone();
    let now = now_unix();
    let (settings, settings_error) = Settings::try_load(&paths.settings());
    if let Some(error) = settings_error {
        log(&paths, "warn", &format!("settings: {error}"));
    }
    let cache = Cache::load(&paths.cache());
    let cached_version = cache.release.as_ref().map(|release| release.version.clone());

    let Some(pubkey) = pubkey else {
        let message = "cannot install update: no release public key in this build";
        let mut status =
            UpdateStatus::base(current_version, settings.channel, settings.mode, now, true);
        status.state = State::Error;
        status.latest_version = cached_version;
        status.error = Some(message.into());
        log(&paths, "error", message);
        write_status(&paths, &status);
        return Err(message.into());
    };

    if !settings.network {
        let message = "cannot install update: network checks are turned off";
        let mut status =
            UpdateStatus::base(current_version, settings.channel, settings.mode, now, true);
        status.state = State::Error;
        status.latest_version = cached_version;
        status.error = Some(message.into());
        log(&paths, "error", message);
        write_status(&paths, &status);
        return Err(message.into());
    }

    let mut installing =
        UpdateStatus::base(current_version, settings.channel, settings.mode, now, false);
    installing.state = State::Installing;
    installing.latest_version = cached_version.clone();
    installing.verified = cache.signature_ok;
    installing.can_apply = signature::can_auto_apply(true, cache.signature_ok);
    installing.notes = cache
        .release
        .as_ref()
        .and_then(|release| (!release.notes.is_empty()).then(|| release.notes.clone()));
    installing.api = cache
        .release
        .as_ref()
        .and_then(|release| (!release.api.is_empty()).then(|| release.api.clone()));
    write_status(&paths, &installing);

    let worker_paths = paths.clone();
    let worker_cached = cached_version.clone();
    let current = current_version.to_string();
    let channel = settings.channel;
    let mode = settings.mode;
    match thread::Builder::new()
        .name("pndm-update-stage".into())
        .spawn(move || {
            let _guard = guard;
            stage_impl(
                worker_paths,
                channel,
                mode,
                &current,
                game_build,
                &pubkey,
                worker_cached,
                client_factory,
            )
        }) {
        Ok(handle) => Ok(handle),
        Err(error) => {
            let message = format!("cannot start update thread: {error}");
            let mut status = UpdateStatus::base(current_version, channel, mode, now, false);
            status.state = State::Error;
            status.latest_version = cached_version;
            status.error = Some(message.clone());
            log(&paths, "error", &message);
            write_status(&paths, &status);
            Err(message)
        }
    }
}

/// Write `update/boot-ok` after the title screen is reached.
///
/// The shim deletes this marker when it applies an update and restores the
/// previous DLLs if the marker does not appear within two boots. A failure to
/// write is not fatal and is returned only for diagnostics.
pub fn mark_boot_ok(paths: &LoaderPaths) -> std::io::Result<()> {
    let path = paths.update_boot_ok();
    fs::create_dir_all(path.parent().unwrap_or(paths.loader_dir()))?;
    let body = format!("{}\n", now_unix());
    let tmp = path.with_extension("ok.tmp");
    fs::write(&tmp, body)?;
    match fs::rename(&tmp, &path) {
        Ok(()) => Ok(()),
        Err(first) => {
            let _ = fs::remove_file(&path);
            match fs::rename(&tmp, &path) {
                Ok(()) => Ok(()),
                Err(_) => {
                    let _ = fs::remove_file(&tmp);
                    Err(first)
                }
            }
        }
    }
}

/// Append one line to `update/update.log`. Errors are ignored.
pub fn log(paths: &Paths, level: &str, message: &str) {
    let path = paths.log();
    let _ = fs::create_dir_all(path.parent().unwrap_or(paths.loader_dir()));
    let line = format!("[{}] {level}: {message}\n", now_unix());
    use std::io::Write;
    if let Ok(mut file) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
    {
        let _ = file.write_all(line.as_bytes());
    }
}

fn check_impl(
    paths: Paths,
    channel: Channel,
    current_version: &str,
    game_build: Option<u64>,
    force: bool,
) -> UpdateStatus {
    let now = now_unix();
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        check_inner(&paths, channel, current_version, game_build, force, now)
    }));
    let status = match outcome {
        Ok(status) => status,
        Err(_) => {
            log(
                &paths,
                "error",
                "update check panicked; continuing without updates",
            );
            let mut status = UpdateStatus::base(current_version, channel, Mode::Notify, now, false);
            status.state = State::Error;
            status.error = Some("internal error in update check".into());
            status
        }
    };
    write_status(&paths, &status);
    status
}

fn check_inner(
    paths: &Paths,
    channel: Channel,
    current_version: &str,
    game_build: Option<u64>,
    force: bool,
    now: u64,
) -> UpdateStatus {
    let (settings, settings_error) = Settings::try_load(&paths.settings());
    if let Some(error) = settings_error {
        log(paths, "warn", &format!("settings: {error}"));
    }
    if settings.mode == Mode::Off {
        let mut status = UpdateStatus::base(current_version, channel, settings.mode, now, true);
        status.state = State::Disabled;
        return status;
    }

    let cache = Cache::load(&paths.cache());
    let key_present = signature::embedded_key().is_some();

    if !settings.network {
        if let Some(release) = cache.release.clone() {
            let mut status = evaluate(
                paths,
                channel,
                current_version,
                game_build,
                settings.mode,
                release,
                cache.signature_ok,
                true,
                now,
                None,
            );
            status.warning = Some("network checks are turned off; showing cached result".into());
            return status;
        }
        let mut status = UpdateStatus::base(current_version, channel, settings.mode, now, true);
        status.state = State::Offline;
        return status;
    }

    if !force && cache.is_fresh(now, channel) {
        if let Some(release) = cache.release.clone() {
            let client = HttpClient::new();
            return evaluate(
                paths,
                channel,
                current_version,
                game_build,
                settings.mode,
                release,
                cache.signature_ok,
                true,
                now,
                Some(&client),
            );
        }
        let mut status = UpdateStatus::base(current_version, channel, settings.mode, now, true);
        status.state = State::Offline;
        status.warning =
            Some("the last update check failed; retrying after the 6-hour interval".into());
        return status;
    }

    let client = HttpClient::new();
    match fetch_release(&client, channel, &cache, signature::embedded_key()) {
        Ok(fetched) => {
            let updated_cache = Cache {
                checked_at: now,
                channel: Some(channel),
                etag: fetched.etag.clone(),
                api_etag: fetched.api_etag.clone(),
                release_url: fetched.release_url.clone(),
                signature_url: fetched.signature_url.clone(),
                signature_ok: fetched.signature_ok,
                release: Some(fetched.release.clone()),
            };
            if let Err(error) = updated_cache.save(&paths.cache()) {
                log(
                    paths,
                    "warn",
                    &format!("cannot save update-cache.json: {error}"),
                );
            }

            let mut status = evaluate(
                paths,
                channel,
                current_version,
                game_build,
                settings.mode,
                fetched.release,
                fetched.signature_ok,
                !fetched.from_network,
                now,
                Some(&client),
            );
            if !key_present {
                status.warning = Some(
                    "no release public key in this build; automatic updates are disabled".into(),
                );
            }
            status
        }
        Err(error) => {
            log(paths, "warn", &format!("check failed: {error}"));
            // Record the attempt so a broken connection is not retried on
            // every single launch. "Check now" still bypasses this.
            let failed = Cache {
                checked_at: now,
                channel: Some(channel),
                etag: cache.etag.clone(),
                api_etag: cache.api_etag.clone(),
                release_url: cache.release_url.clone(),
                signature_url: cache.signature_url.clone(),
                signature_ok: cache.signature_ok,
                release: cache.release.clone(),
            };
            if let Err(error) = failed.save(&paths.cache()) {
                log(
                    paths,
                    "warn",
                    &format!("cannot save update-cache.json: {error}"),
                );
            }
            if let Some(release) = cache.release.clone() {
                let mut status = evaluate(
                    paths,
                    channel,
                    current_version,
                    game_build,
                    settings.mode,
                    release,
                    cache.signature_ok,
                    true,
                    now,
                    None,
                );
                status.warning = Some(format!("network check failed: {error}"));
                return status;
            }
            let mut status =
                UpdateStatus::base(current_version, channel, settings.mode, now, false);
            status.state = State::Error;
            status.error = Some(error.to_string());
            status
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn stage_impl<H, F>(
    paths: Paths,
    channel: Channel,
    mode: Mode,
    current_version: &str,
    game_build: Option<u64>,
    pubkey: &str,
    cached_version: Option<String>,
    client_factory: F,
) -> UpdateStatus
where
    H: Http,
    F: FnOnce() -> H,
{
    let now = now_unix();
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        stage_inner(
            &paths,
            channel,
            mode,
            current_version,
            game_build,
            pubkey,
            cached_version.as_deref(),
            client_factory,
            now,
        )
    }));
    let status = match outcome {
        Ok(status) => status,
        Err(_) => {
            log(
                &paths,
                "error",
                "update staging panicked; continuing without updates",
            );
            let mut status = UpdateStatus::base(current_version, channel, mode, now, false);
            status.state = State::Error;
            status.latest_version = cached_version;
            status.error = Some("internal error in update staging".into());
            status
        }
    };
    write_status(&paths, &status);
    status
}

#[allow(clippy::too_many_arguments)]
fn stage_inner<H, F>(
    paths: &Paths,
    channel: Channel,
    mode: Mode,
    current_version: &str,
    game_build: Option<u64>,
    pubkey: &str,
    cached_version: Option<&str>,
    client_factory: F,
    now: u64,
) -> UpdateStatus
where
    H: Http,
    F: FnOnce() -> H,
{
    let client = client_factory();
    let fetched = match fetch_release(&client, channel, &Cache::default(), Some(pubkey)) {
        Ok(fetched) => fetched,
        Err(error) => {
            log(paths, "error", &format!("staging failed: {error}"));
            let mut status = UpdateStatus::base(current_version, channel, mode, now, false);
            status.state = State::Error;
            status.latest_version = cached_version.map(str::to_string);
            status.error = Some(error.to_string());
            return status;
        }
    };

    let updated_cache = Cache {
        checked_at: now,
        channel: Some(channel),
        etag: fetched.etag.clone(),
        api_etag: fetched.api_etag.clone(),
        release_url: fetched.release_url.clone(),
        signature_url: fetched.signature_url.clone(),
        signature_ok: fetched.signature_ok,
        release: Some(fetched.release.clone()),
    };
    if let Err(error) = updated_cache.save(&paths.cache()) {
        log(
            paths,
            "warn",
            &format!("cannot save update-cache.json: {error}"),
        );
    }

    let mut status = UpdateStatus::base(current_version, channel, mode, now, false);
    status.verified = fetched.signature_ok;
    status.can_apply = signature::can_auto_apply(true, fetched.signature_ok);
    status.latest_version = Some(fetched.release.version.clone());
    status.notes = (!fetched.release.notes.is_empty()).then(|| fetched.release.notes.clone());
    status.api = (!fetched.release.api.is_empty()).then(|| fetched.release.api.clone());

    if !status.can_apply {
        let message = "cannot install update: release.json is not signed by the embedded key";
        log(paths, "error", message);
        status.state = State::Error;
        status.error = Some(message.into());
        return status;
    }

    if rolled_back_versions(paths)
        .iter()
        .any(|version| version == &fetched.release.version)
    {
        let message = format!(
            "cannot install update: version {} was rolled back after a failed boot",
            fetched.release.version
        );
        log(paths, "warn", &message);
        status.state = State::Error;
        status.error = Some(message);
        return status;
    }

    if !eligible_for_channel(&fetched.release, channel)
        || !is_newer(current_version, &fetched.release.version)
    {
        status.state = State::UpToDate;
        return status;
    }

    if let Some(reason) = fetched.release.incompatibility(game_build) {
        status.state = State::Incompatible;
        status.error = Some(reason);
        return status;
    }

    if pending_version(paths).as_deref() == Some(fetched.release.version.as_str()) {
        status.state = State::Staged;
        return status;
    }

    match stage::stage(paths, &fetched.release, |file| client.get_bytes(&file.url)) {
        Ok(manifest) => {
            log(
                paths,
                "info",
                &format!("staged {} for the next launch", manifest.version),
            );
            status.state = State::Staged;
        }
        Err(error) => {
            log(paths, "error", &format!("staging failed: {error}"));
            status.state = State::Error;
            status.error = Some(format!("staging failed: {error}"));
        }
    }
    status
}

struct FetchedRelease {
    release: Release,
    release_url: String,
    signature_url: String,
    etag: Option<String>,
    api_etag: Option<String>,
    signature_ok: bool,
    /// False when a 304 let us reuse the cached manifest.
    from_network: bool,
}

fn fetch_release<H: Http + ?Sized>(
    client: &H,
    channel: Channel,
    cache: &Cache,
    pubkey: Option<&str>,
) -> Result<FetchedRelease> {
    let mut api_etag = cache.api_etag.clone();
    let mut manifest_url = STABLE_RELEASE_JSON.to_string();
    let mut manifest_sig = format!("{manifest_url}.minisig");

    if channel == Channel::Beta {
        let api_response = client.get(RELEASES_API, cache.api_etag.as_deref())?;
        match api_response {
            Fetched::NotModified => {
                if let Some(release) = cache.release.clone() {
                    return Ok(FetchedRelease {
                        release,
                        release_url: cache.release_url.clone(),
                        signature_url: if cache.signature_url.is_empty() {
                            format!("{}.minisig", cache.release_url)
                        } else {
                            cache.signature_url.clone()
                        },
                        etag: cache.etag.clone(),
                        api_etag,
                        signature_ok: cache.signature_ok,
                        from_network: false,
                    });
                }
            }
            Fetched::Ok { body, etag } => {
                api_etag = etag;
                let releases: Vec<ApiRelease> = serde_json::from_slice(&body).map_err(|error| {
                    Error::new(format!("invalid GitHub releases list: {error}"))
                })?;
                if let Some(prerelease) = newest_prerelease(&releases) {
                    let Some(url) = prerelease.asset(RELEASE_JSON) else {
                        return Err(Error::new(format!(
                            "beta release {} has no release.json asset",
                            prerelease.tag_name
                        )));
                    };
                    manifest_url = url.to_string();
                    manifest_sig = prerelease
                        .asset(RELEASE_SIGNATURE)
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("{manifest_url}.minisig"));
                }
            }
        }
    }

    let same_manifest = cache.release_url == manifest_url;
    let etag = if same_manifest {
        cache.etag.as_deref()
    } else {
        None
    };
    match client.get(&manifest_url, etag)? {
        Fetched::NotModified => {
            let Some(release) = cache.release.clone() else {
                // The ETag matched but the cache body is gone (for example the
                // user deleted update-cache.json between requests). Ask again
                // without the conditional header.
                let Fetched::Ok { body, etag } = client.get(&manifest_url, None)? else {
                    return Err(Error::new(format!("unexpected 304 for {manifest_url}")));
                };
                let signature_ok =
                    verify_manifest_signature(client, &manifest_sig, &body, pubkey)?;
                return Ok(FetchedRelease {
                    release: Release::parse(&body)?,
                    release_url: manifest_url,
                    signature_url: manifest_sig,
                    etag,
                    api_etag,
                    signature_ok,
                    from_network: true,
                });
            };
            Ok(FetchedRelease {
                release,
                release_url: manifest_url,
                signature_url: manifest_sig,
                etag: cache.etag.clone(),
                api_etag,
                signature_ok: cache.signature_ok,
                from_network: false,
            })
        }
        Fetched::Ok { body, etag } => {
            let signature_ok =
                verify_manifest_signature(client, &manifest_sig, &body, pubkey)?;
            Ok(FetchedRelease {
                release: Release::parse(&body)?,
                release_url: manifest_url,
                signature_url: manifest_sig,
                etag,
                api_etag,
                signature_ok,
                from_network: true,
            })
        }
    }
}

fn verify_manifest_signature<H: Http + ?Sized>(
    client: &H,
    signature_url: &str,
    body: &[u8],
    pubkey: Option<&str>,
) -> Result<bool> {
    let Some(key) = pubkey else {
        return Ok(false);
    };
    let signature_bytes = client.get_bytes(signature_url)?;
    let signature_text = String::from_utf8(signature_bytes)
        .map_err(|error| Error::new(format!("release.json.minisig is not UTF-8: {error}")))?;
    signature::verify_with_key(key, &signature_text, body)?;
    Ok(true)
}

#[allow(clippy::too_many_arguments)]
fn evaluate(
    paths: &Paths,
    channel: Channel,
    current_version: &str,
    game_build: Option<u64>,
    mode: Mode,
    release: Release,
    signature_ok: bool,
    from_cache: bool,
    now: u64,
    client: Option<&HttpClient>,
) -> UpdateStatus {
    let mut status = UpdateStatus::base(current_version, channel, mode, now, from_cache);
    status.verified = signature_ok;
    status.latest_version = Some(release.version.clone());
    status.notes = (!release.notes.is_empty()).then(|| release.notes.clone());
    status.api = (!release.api.is_empty()).then(|| release.api.clone());

    // The shim writes the rolled-back version into `rollback.txt`.  Never
    // stage or offer that exact version again: doing so would apply it on the
    // next boot, fail again, and roll back forever.
    if rolled_back_versions(paths)
        .iter()
        .any(|version| version == &release.version)
    {
        status.state = State::UpToDate;
        status.warning = Some(format!(
            "version {} was rolled back after a failed boot; skipping it",
            release.version
        ));
        return status;
    }

    let key_present = signature::embedded_key().is_some();
    status.can_apply = signature::can_auto_apply(key_present, signature_ok);

    if !eligible_for_channel(&release, channel) {
        status.state = State::UpToDate;
        return status;
    }
    if !is_newer(current_version, &release.version) {
        status.state = State::UpToDate;
        return status;
    }
    if let Some(reason) = release.incompatibility(game_build) {
        status.state = State::Incompatible;
        status.error = Some(reason);
        return status;
    }

    if pending_version(paths).as_deref() == Some(release.version.as_str()) {
        status.state = State::Staged;
        return status;
    }

    if mode == Mode::Auto && status.can_apply {
        if let Some(client) = client {
            match stage::stage(paths, &release, |file| client.get_bytes(&file.url)) {
                Ok(manifest) => {
                    log(
                        paths,
                        "info",
                        &format!("staged {} for the next launch", manifest.version),
                    );
                    status.state = State::Staged;
                }
                Err(error) => {
                    log(paths, "error", &format!("staging failed: {error}"));
                    status.state = State::Error;
                    status.error = Some(format!("staging failed: {error}"));
                }
            }
            return status;
        }
    }

    status.state = State::Available;
    if mode == Mode::Auto && !status.can_apply {
        status.warning =
            Some("automatic update refused: release.json is not signed by the embedded key".into());
    }
    status
}

fn pending_version(paths: &Paths) -> Option<String> {
    let bytes = fs::read(paths.pending_manifest()).ok()?;
    let manifest: PendingManifest = serde_json::from_slice(&bytes).ok()?;
    Some(manifest.version)
}

/// Versions named in `update/denylist` (one per line) or in the shim's
/// `update/rollback.txt` report.
///
/// The report starts with `version: <semver>`; unknown lines are ignored so a
/// human-edited file cannot break update checks.
fn rolled_back_versions(paths: &Paths) -> Vec<String> {
    let mut versions = Vec::new();
    if let Ok(text) = fs::read_to_string(paths.denylist()) {
        versions.extend(
            text.lines()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .map(str::to_string),
        );
    }
    if let Ok(text) = fs::read_to_string(paths.rollback_report()) {
        versions.extend(
            text.lines()
                .filter_map(|line| line.trim().strip_prefix("version:"))
                .map(str::trim)
                .filter(|version| !version.is_empty())
                .map(str::to_string),
        );
    }
    versions
}

fn write_status(paths: &Paths, status: &UpdateStatus) {
    let path = paths.status();
    if fs::create_dir_all(path.parent().unwrap_or(paths.loader_dir())).is_err() {
        return;
    }
    let Ok(bytes) = serde_json::to_vec_pretty(status) else {
        return;
    };
    let tmp = path.with_extension("json.tmp");
    if fs::write(&tmp, bytes).is_err() {
        return;
    }
    if fs::rename(&tmp, &path).is_err() {
        let _ = fs::remove_file(&path);
        let _ = fs::rename(&tmp, &path);
    }
}

/// True when `update/boot-ok` exists.
///
/// Exposed for tests and for the loader if it wants to check before writing;
/// the shim does not depend on this crate.
pub fn boot_marker_exists(paths: &LoaderPaths) -> bool {
    paths.update_boot_ok().is_file()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    fn temp_root(tag: &str) -> std::path::PathBuf {
        let root = std::env::temp_dir().join(format!(
            "pndm-update-lib-{}-{tag}-{}",
            std::process::id(),
            now_unix()
        ));
        fs::create_dir_all(&root).unwrap();
        root
    }

    fn test_paths(root: &Path) -> Paths {
        Paths::new(
            root,
            root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader"),
        )
    }

    fn release(version: &str) -> Release {
        Release {
            version: version.into(),
            channel: "stable".into(),
            api: "2.0.0".into(),
            game: Some(GameCompat {
                appid: Some(GAME_APPID),
                min_build: None,
            }),
            files: vec![ReleaseFile {
                name: "PandemoniumLoader.dll".into(),
                url: "https://github.com/FieryWolfLevi/Pandemonium/releases/download/v1/PandemoniumLoader.dll".into(),
                sha256: sha256_hex(b"dll"),
                size: 3,
                dest: "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/".into(),
                unzip: false,
            }],
            notes: "hello".into(),
        }
    }

    #[test]
    fn off_mode_never_touches_the_network() {
        let root = temp_root("off");
        let paths = test_paths(&root);
        Settings {
            mode: Mode::Off,
            ..Settings::default()
        }
        .save(&paths.settings())
        .unwrap();
        let status = check(&paths, Channel::Stable, "0.1.0", None);
        assert_eq!(status.state, State::Disabled);
        assert!(status.from_cache);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn network_off_without_cache_is_offline() {
        let root = temp_root("offline");
        let paths = test_paths(&root);
        Settings {
            network: false,
            ..Settings::default()
        }
        .save(&paths.settings())
        .unwrap();
        let status = check(&paths, Channel::Stable, "0.1.0", None);
        assert_eq!(status.state, State::Offline);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn cached_release_is_reused_without_network() {
        let root = temp_root("cached");
        let paths = test_paths(&root);
        Settings {
            network: false,
            ..Settings::default()
        }
        .save(&paths.settings())
        .unwrap();
        Cache {
            checked_at: now_unix(),
            channel: Some(Channel::Stable),
            release: Some(release("9.0.0")),
            signature_ok: false,
            ..Cache::default()
        }
        .save(&paths.cache())
        .unwrap();

        let status = check(&paths, Channel::Stable, "0.1.0", None);
        assert_eq!(status.state, State::Available);
        assert!(status.from_cache);
        assert_eq!(status.latest_version.as_deref(), Some("9.0.0"));
        assert!(status.warning.unwrap().contains("network"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rolled_back_versions_are_never_offered_again() {
        let root = temp_root("denylist");
        let paths = test_paths(&root);
        Settings::default().save(&paths.settings()).unwrap();
        Cache {
            checked_at: now_unix(),
            channel: Some(Channel::Stable),
            release: Some(release("9.0.0")),
            signature_ok: false,
            ..Cache::default()
        }
        .save(&paths.cache())
        .unwrap();
        fs::write(
            paths.rollback_report(),
            "PandemoniumLoader update rolled back\nversion: 9.0.0\nreason: test\n",
        )
        .unwrap();

        let status = check(&paths, Channel::Stable, "0.1.0", None);
        assert_eq!(status.state, State::UpToDate);
        assert!(status.warning.unwrap().contains("rolled back"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn pending_version_is_reported_as_staged() {
        let root = temp_root("staged");
        let paths = test_paths(&root);
        fs::create_dir_all(paths.pending_dir()).unwrap();
        let manifest = PendingManifest {
            version: "9.0.0".into(),
            channel: Channel::Stable,
            created_at: 0,
            files: Vec::new(),
        };
        fs::write(
            paths.pending_manifest(),
            serde_json::to_vec_pretty(&manifest).unwrap(),
        )
        .unwrap();
        Cache {
            checked_at: now_unix(),
            channel: Some(Channel::Stable),
            release: Some(release("9.0.0")),
            signature_ok: false,
            ..Cache::default()
        }
        .save(&paths.cache())
        .unwrap();
        Settings {
            network: false,
            ..Settings::default()
        }
        .save(&paths.settings())
        .unwrap();

        let status = check(&paths, Channel::Stable, "0.1.0", None);
        assert_eq!(status.state, State::Staged);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn boot_marker_round_trip() {
        let root = temp_root("boot");
        let paths = test_paths(&root);
        assert!(!boot_marker_exists(paths.loader_paths()));
        mark_boot_ok(paths.loader_paths()).unwrap();
        assert!(boot_marker_exists(paths.loader_paths()));
        fs::remove_dir_all(root).unwrap();
    }

    struct MockHttp {
        routes: std::collections::HashMap<String, Vec<u8>>,
        block_url: Option<String>,
        entered: Option<std::sync::mpsc::Sender<()>>,
        release_rx: Option<std::sync::Mutex<std::sync::mpsc::Receiver<()>>>,
    }

    impl Http for MockHttp {
        fn get(&self, url: &str, _etag: Option<&str>) -> Result<Fetched> {
            if self.block_url.as_deref() == Some(url) {
                if let Some(tx) = &self.entered {
                    let _ = tx.send(());
                }
                if let Some(rx) = &self.release_rx {
                    let _ = rx.lock().unwrap().recv();
                }
            }
            match self.routes.get(url) {
                Some(body) => Ok(Fetched::Ok {
                    body: body.clone(),
                    etag: None,
                }),
                None => Err(Error::new(format!("GET {url}: HTTP 404"))),
            }
        }
    }

    fn signed_release_fixture(
        seed: u8,
        version: &str,
        dll_bytes: &[u8],
    ) -> (String, Release, Vec<u8>, Vec<u8>) {
        let mut rel = release(version);
        rel.files[0].sha256 = sha256_hex(dll_bytes);
        rel.files[0].size = dll_bytes.len() as u64;
        let manifest_bytes = serde_json::to_vec_pretty(&rel).unwrap();
        let (pubkey, sig_text, _) =
            signature::tests::signed_blob(seed, [1, 2, 3, 4, 5, 6, 7, 8], &manifest_bytes);
        (pubkey, rel, manifest_bytes, sig_text.into_bytes())
    }

    #[test]
    fn stage_now_transitions_installing_to_staged_and_stages_verified_files() {
        static IN_FLIGHT: AtomicBool = AtomicBool::new(false);
        let root = temp_root("stage-ok");
        let paths = test_paths(&root);
        let dll = b"MZ verified loader payload";
        let (pubkey, rel, manifest_bytes, sig_bytes) = signed_release_fixture(11, "9.0.0", dll);

        Cache {
            checked_at: now_unix(),
            channel: Some(Channel::Stable),
            release: Some(rel.clone()),
            signature_ok: true,
            ..Cache::default()
        }
        .save(&paths.cache())
        .unwrap();

        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (unblock_tx, unblock_rx) = std::sync::mpsc::channel();
        let asset_url = rel.files[0].url.clone();
        let mut routes = std::collections::HashMap::new();
        routes.insert(STABLE_RELEASE_JSON.to_string(), manifest_bytes);
        routes.insert(format!("{STABLE_RELEASE_JSON}.minisig"), sig_bytes);
        routes.insert(asset_url.clone(), dll.to_vec());

        let client = MockHttp {
            routes,
            block_url: Some(asset_url),
            entered: Some(entered_tx),
            release_rx: Some(std::sync::Mutex::new(unblock_rx)),
        };

        let handle = stage_now_with(
            &paths,
            "0.1.0",
            None,
            Some(Cow::Owned(pubkey)),
            move || client,
            &IN_FLIGHT,
        )
        .expect("stage_now should start");

        // Wait until the worker enters the blocked download, then check status on disk.
        entered_rx.recv().unwrap();
        let mid: serde_json::Value =
            serde_json::from_slice(&fs::read(paths.status()).unwrap()).unwrap();
        assert_eq!(mid["state"], "installing");
        assert_eq!(mid["latest_version"], "9.0.0");

        unblock_tx.send(()).unwrap();
        let final_status = handle.join().unwrap();
        assert_eq!(final_status.state, State::Staged);
        assert!(final_status.verified);
        assert!(final_status.can_apply);

        let disk: serde_json::Value =
            serde_json::from_slice(&fs::read(paths.status()).unwrap()).unwrap();
        assert_eq!(disk["state"], "staged");
        assert_eq!(disk["latest_version"], "9.0.0");

        let pending: PendingManifest =
            serde_json::from_slice(&fs::read(paths.pending_manifest()).unwrap()).unwrap();
        assert_eq!(pending.version, "9.0.0");
        assert_eq!(
            fs::read(paths.pending_files().join(&pending.files[0].staged)).unwrap(),
            dll
        );
        assert!(!IN_FLIGHT.load(Ordering::Acquire));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stage_now_rejects_concurrent_runs() {
        static IN_FLIGHT: AtomicBool = AtomicBool::new(false);
        let root = temp_root("stage-concurrent");
        let paths = test_paths(&root);
        let dll = b"MZ payload";
        let (pubkey, rel, manifest_bytes, sig_bytes) = signed_release_fixture(12, "9.1.0", dll);

        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (unblock_tx, unblock_rx) = std::sync::mpsc::channel();
        let asset_url = rel.files[0].url.clone();
        let mut routes = std::collections::HashMap::new();
        routes.insert(STABLE_RELEASE_JSON.to_string(), manifest_bytes);
        routes.insert(format!("{STABLE_RELEASE_JSON}.minisig"), sig_bytes);
        routes.insert(asset_url.clone(), dll.to_vec());

        let client = MockHttp {
            routes,
            block_url: Some(asset_url),
            entered: Some(entered_tx),
            release_rx: Some(std::sync::Mutex::new(unblock_rx)),
        };

        let handle = stage_now_with(
            &paths,
            "0.1.0",
            None,
            Some(Cow::Owned(pubkey.clone())),
            move || client,
            &IN_FLIGHT,
        )
        .expect("first run starts");
        entered_rx.recv().unwrap();

        let err = stage_now_with(
            &paths,
            "0.1.0",
            None,
            Some(Cow::Owned(pubkey)),
            || MockHttp {
                routes: std::collections::HashMap::new(),
                block_url: None,
                entered: None,
                release_rx: None,
            },
            &IN_FLIGHT,
        )
        .unwrap_err();
        assert!(err.contains("already"));

        unblock_tx.send(()).unwrap();
        let status = handle.join().unwrap();
        assert_eq!(status.state, State::Staged);
        assert!(!IN_FLIGHT.load(Ordering::Acquire));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn stage_now_refuses_missing_key_and_invalid_signature() {
        static IN_FLIGHT_KEY: AtomicBool = AtomicBool::new(false);
        static IN_FLIGHT_SIG: AtomicBool = AtomicBool::new(false);

        // Missing embedded public key refuses synchronously and records State::Error.
        let root_key = temp_root("stage-nokey");
        let paths_key = test_paths(&root_key);
        let err = stage_now_with(
            &paths_key,
            "0.1.0",
            None,
            None,
            || -> MockHttp { panic!("must not contact network without key") },
            &IN_FLIGHT_KEY,
        )
        .unwrap_err();
        assert!(err.contains("public key"));
        let disk_key: serde_json::Value =
            serde_json::from_slice(&fs::read(paths_key.status()).unwrap()).unwrap();
        assert_eq!(disk_key["state"], "error");
        assert_eq!(disk_key["can_apply"], false);
        assert!(disk_key["error"].as_str().unwrap().contains("public key"));
        assert!(!paths_key.pending_dir().exists());
        assert!(!IN_FLIGHT_KEY.load(Ordering::Acquire));
        fs::remove_dir_all(root_key).unwrap();

        // Wrong minisign signature fails verification and writes State::Error.
        let root_sig = temp_root("stage-badsig");
        let paths_sig = test_paths(&root_sig);
        let dll = b"MZ payload";
        let (pubkey_expected, rel, manifest_bytes, _) = signed_release_fixture(21, "9.2.0", dll);
        let (_, _, _, wrong_sig_bytes) = signed_release_fixture(99, "9.2.0", dll);

        let mut routes = std::collections::HashMap::new();
        routes.insert(STABLE_RELEASE_JSON.to_string(), manifest_bytes);
        routes.insert(format!("{STABLE_RELEASE_JSON}.minisig"), wrong_sig_bytes);
        routes.insert(rel.files[0].url.clone(), dll.to_vec());

        let handle = stage_now_with(
            &paths_sig,
            "0.1.0",
            None,
            Some(Cow::Owned(pubkey_expected)),
            move || MockHttp {
                routes,
                block_url: None,
                entered: None,
                release_rx: None,
            },
            &IN_FLIGHT_SIG,
        )
        .expect("worker starts and verifies signature");
        let status = handle.join().unwrap();
        assert_eq!(status.state, State::Error);
        assert!(!status.verified);
        assert!(!status.can_apply);
        assert!(status.error.as_deref().unwrap().contains("signature"));
        let disk_sig: serde_json::Value =
            serde_json::from_slice(&fs::read(paths_sig.status()).unwrap()).unwrap();
        assert_eq!(disk_sig["state"], "error");
        assert_eq!(disk_sig["can_apply"], false);
        assert!(!paths_sig.pending_dir().exists());
        assert!(!IN_FLIGHT_SIG.load(Ordering::Acquire));
        fs::remove_dir_all(root_sig).unwrap();
    }

    #[test]
    fn stage_now_public_entry_refuses_when_network_disabled() {
        let root = temp_root("stage-offline");
        let paths = test_paths(&root);
        Settings {
            network: false,
            ..Settings::default()
        }
        .save(&paths.settings())
        .unwrap();
        let err = stage_now(&paths, "0.1.0", None).unwrap_err();
        let disk: serde_json::Value =
            serde_json::from_slice(&fs::read(paths.status()).unwrap()).unwrap();
        assert_eq!(disk["state"], "error");
        assert!(!err.is_empty());
        fs::remove_dir_all(root).unwrap();
    }
}
