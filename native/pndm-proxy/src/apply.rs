//! Staged-update state machine and the tiny boot/rollback protocol.
//!
//! `version.dll` calls [`prepare`] before mapping `PandemoniumLoader.dll`.
//! It is deliberately `std`-only:
//!
//! 1. an interrupted apply is rolled back first;
//! 2. a previously applied version that never wrote `boot-ok` is counted, and
//!    after two failed boots the `previous/` tree is restored;
//! 3. a complete `pending/` is swapped into place;
//! 4. `boot.json` records how to undo that swap until `boot-ok` appears.
//!
//! The loader writes `<loader dir>/update/boot-ok` after the title screen (the
//! call is `pndm_update::mark_boot_ok(&game_root)`; the shim only checks the
//! file).  The loader dir is the `PandemoniumLoader/` folder next to the DLL.

use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::json;
use crate::zip;

/// Number of boots a freshly applied version gets to write `boot-ok`.
const MAX_BOOT_ATTEMPTS: u32 = 2;

#[derive(Debug, Default)]
pub struct BootReport {
    /// Human-readable actions for the shim log.
    pub actions: Vec<String>,
    pub rolled_back: bool,
    pub applied: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    File,
    Dir,
}

#[derive(Debug, Clone)]
struct AppliedFile {
    /// Game-root-relative path with forward slashes.
    dest: String,
    kind: Kind,
    /// A copy was moved into `previous/` before installing.
    had_previous: bool,
    /// For directory installs: the top-level entries the zip replaces.
    roots: Vec<String>,
}

#[derive(Debug, Clone)]
struct BootState {
    version: String,
    attempts: u32,
    applied_at: u64,
    files: Vec<AppliedFile>,
}

struct PlannedFile {
    applied: AppliedFile,
    target: PathBuf,
    /// Staged file to move into place (DLLs).
    staged: Option<PathBuf>,
    /// Decompressed entries (script zip).
    entries: Option<Vec<zip::Entry>>,
}

struct Planned {
    version: String,
    files: Vec<PlannedFile>,
    /// Assets deliberately not installed by the shim.
    skipped: Vec<String>,
}

/// `<game>/<Project>/Binaries/Win64/PandemoniumLoader`.
pub fn loader_dir(game_root: &Path) -> PathBuf {
    pndm_common::LoaderPaths::from_game_root(game_root).into_loader_dir()
}

/// Loader dir for the module that is running (the shim resolves its own path).
pub fn loader_dir_from_module(module: &Path) -> PathBuf {
    pndm_common::LoaderPaths::from_module_path(module).into_loader_dir()
}

/// Derive the game root from `.../<Project>/Binaries/Win64/version.dll`.
///
/// Falls back to walking up for a `Mods/` folder, then to the DLL folder.
pub fn game_root_from_dll(dll: &Path) -> PathBuf {
    if let Some(root) = pndm_common::game_root_from_executable(dll) {
        return root;
    }
    let win64 = dll.parent().unwrap_or_else(|| Path::new("."));
    let mut current = win64;
    for _ in 0..6 {
        if current.join("Mods").is_dir() {
            return current.to_path_buf();
        }
        match current.parent() {
            Some(parent) if !parent.as_os_str().is_empty() => current = parent,
            _ => break,
        }
    }
    win64.to_path_buf()
}

/// Run the whole pre-load sequence. Errors are collected in the report and
/// never propagated: the game must start even if an update is broken.
pub fn prepare(game_root: &Path) -> BootReport {
    prepare_at(game_root, &loader_dir(game_root))
}

/// Like [`prepare`] but with the loader directory resolved from the shim's own
/// module path.
pub fn prepare_at(game_root: &Path, loader: &Path) -> BootReport {
    let loader = loader.to_path_buf();
    let mut report = BootReport::default();

    // A previous process died between "backups made" and "boot.json written".
    // Put the known-good generation back rather than loading a half swap.
    if let Some(state) = read_state(&loader.join("update/applying.json")) {
        let detail = rollback(game_root, &loader, &state, "previous update apply was interrupted");
        report.rolled_back = true;
        report
            .actions
            .push(format!("rolled back interrupted apply: {detail}"));
        return report;
    }

    match read_state(&loader.join("update/boot.json")) {
        Some(mut state) => {
            if loader.join("update/boot-ok").is_file() {
                let _ = fs::remove_file(loader.join("update/boot-ok"));
                let _ = fs::remove_file(loader.join("update/boot.json"));
                report
                    .actions
                    .push(format!("boot confirmed for {}", state.version));
            } else if state.attempts >= MAX_BOOT_ATTEMPTS {
                let reason = format!(
                    "{} did not reach the title screen after {} boots",
                    state.version, state.attempts
                );
                let detail = rollback(game_root, &loader, &state, &reason);
                report.rolled_back = true;
                report
                    .actions
                    .push(format!("rolled back {}: {detail}", state.version));
                return report;
            } else {
                state.attempts += 1;
                match write_state(&loader.join("update/boot.json"), &state) {
                    Ok(()) => report.actions.push(format!(
                        "boot attempt {} for {}",
                        state.attempts, state.version
                    )),
                    Err(error) => report
                        .actions
                        .push(format!("cannot update boot.json: {error}")),
                }
            }
        }
        None => {
            // No update awaiting confirmation: a marker from an ordinary run
            // is stale and the shim consumes it.
            let _ = fs::remove_file(loader.join("update/boot-ok"));
        }
    }

    // A `boot.json` that still exists here is unconfirmed: either this version
    // is on its first/second boot attempt.  Never replace `previous/` with a
    // new pending generation until the running version has confirmed itself
    // (the match above removes `boot.json`) or was rolled back.
    let boot_state = loader.join("update/boot.json");
    if boot_state.exists() {
        if let Some(state) = read_state(&boot_state) {
            // A leftover staging directory for the already-applied version is
            // not a new generation; consume it instead of applying it again
            // later.
            if read_pending(game_root, &loader).is_ok_and(|planned| planned.version == state.version) {
                let _ = remove_path(&loader.join("update/pending"));
                report.actions.push(format!(
                    "removed duplicate staging for unconfirmed {}",
                    state.version
                ));
            } else {
                report.actions.push(
                    "leaving staged update pending: the applied version has not confirmed boot yet"
                        .into(),
                );
            }
        } else {
            report.actions.push(
                "leaving staged update pending: boot.json is unreadable and therefore unconfirmed"
                    .into(),
            );
        }
        return report;
    }

    if pending_is_complete_at(game_root, &loader) {
        match apply_pending_at(game_root, &loader) {
            Ok(version) => {
                report.applied = Some(version.clone());
                report
                    .actions
                    .push(format!("applied staged update {version}"));
            }
            Err(error) => report
                .actions
                .push(format!("staged update was not applied: {error}")),
        }
    }

    report
}

/// True when `pending/pending.json` and every staged file are present,
/// inside the installer allowlist, and still match the manifest SHA-256.
/// Signature verification happened at download time; the shim re-hashes the
/// local bytes before trusting them.
pub fn pending_is_complete(game_root: &Path) -> bool {
    read_pending(game_root, &loader_dir(game_root)).is_ok()
}

fn pending_is_complete_at(game_root: &Path, loader: &Path) -> bool {
    read_pending(game_root, loader).is_ok()
}

/// Install a complete `pending/` tree and record how to roll it back.
pub fn apply_pending(game_root: &Path) -> Result<String, String> {
    apply_pending_at(game_root, &loader_dir(game_root))
}

/// Like [`apply_pending`] with the loader directory resolved by the caller.
pub fn apply_pending_at(game_root: &Path, loader: &Path) -> Result<String, String> {
    let pending_dir = loader.join("update/pending");
    let mut planned = read_pending(game_root, loader)?;

    for name in &planned.skipped {
        log_line_at(
            loader,
            &format!("skipped {name}: the version.dll shim is updated by the installer only"),
        );
    }

    // If this exact version is already waiting for its boot marker, a previous
    // process applied it but failed to delete pending/. Do not swap it again:
    // that would replace the rollback copy with the unconfirmed version.
    if let Some(state) = read_state(&loader.join("update/boot.json")) {
        if state.version == planned.version {
            let _ = remove_path(&pending_dir);
            return Ok(planned.version);
        }
    }

    if planned.files.is_empty() {
        // Everything in the manifest was installer-owned (for example the
        // shim). Consume the staging directory so it is not retried forever.
        remove_path(&pending_dir).map_err(|error| format!("removing pending/: {error}"))?;
        return Ok(planned.version);
    }

    let previous = loader.join("update/previous");
    // A new generation starts here: the old rollback copy is no longer needed
    // because this version has already booted successfully (or never applied).
    if previous.exists() {
        remove_path(&previous).map_err(|error| format!("clearing previous/: {error}"))?;
    }

    for file in &mut planned.files {
        file.applied.had_previous = file.target.exists();
    }
    let state = BootState {
        version: planned.version.clone(),
        attempts: 1,
        applied_at: now_unix(),
        files: planned
            .files
            .iter()
            .map(|file| file.applied.clone())
            .collect(),
    };
    write_state(&loader.join("update/applying.json"), &state)
        .map_err(|error| format!("writing applying.json: {error}"))?;

    for file in &planned.files {
        if let Err(error) = install_one(&previous, loader, file) {
            // Do not leave a half-old/half-new tree on disk until the next
            // process starts.  Restore `previous/` and discard the staging
            // directory in this same boot.
            let detail = rollback(game_root, loader, &state, &format!("install failed: {error}"));
            return Err(format!("{error}; rolled back: {detail}"));
        }
    }

    write_state(&loader.join("update/boot.json"), &state)
        .map_err(|error| format!("writing boot.json: {error}"))?;
    let _ = fs::remove_file(loader.join("update/applying.json"));
    // The new version must prove itself again.
    let _ = fs::remove_file(loader.join("update/boot-ok"));
    remove_path(&pending_dir).map_err(|error| format!("removing pending/: {error}"))?;
    Ok(planned.version)
}

fn entry_roots(entries: &[zip::Entry]) -> Vec<String> {
    let mut roots = Vec::new();
    for entry in entries {
        let Some(relative) = zip::safe_relative(&entry.name) else {
            continue;
        };
        let Some(first) = relative.iter().next() else {
            continue;
        };
        let name = first.to_string_lossy().to_string();
        if !roots.iter().any(|root| root == &name) {
            roots.push(name);
        }
    }
    roots
}

fn install_one(previous: &Path, loader: &Path, file: &PlannedFile) -> Result<(), String> {
    let relative = zip::safe_relative(&file.applied.dest).ok_or("unsafe destination path")?;
    let backup = previous.join(&relative);

    match file.applied.kind {
        Kind::File => {
            if !backup.exists() && file.target.exists() {
                move_path(&file.target, &backup)
                    .map_err(|error| format!("backing up {}: {error}", file.target.display()))?;
            }
            let staged = file
                .staged
                .as_ref()
                .ok_or("planned file has no staged source")?;
            if staged.is_file() {
                if file.target.exists() {
                    remove_path(&file.target)
                        .map_err(|error| format!("replacing {}: {error}", file.target.display()))?;
                }
                move_path(staged, &file.target)
                    .map_err(|error| format!("installing {}: {error}", file.target.display()))?;
            } else if !file.target.exists() {
                return Err(format!("staged file {} disappeared", staged.display()));
            }
        }
        Kind::Dir => {
            let entries = file
                .entries
                .as_ref()
                .ok_or("planned directory has no zip entries")?;
            if file.target == loader {
                // The loader state (`update/`, `config/`, `cache/`, logs and
                // switches) lives inside this same folder.  Replace only the
                // top-level entries the zip actually provides so staging and
                // rollback data survive the swap.
                for root in &file.applied.roots {
                    let target = file.target.join(root);
                    if target.exists() {
                        let saved = backup.join(root);
                        if saved.exists() {
                            remove_path(&saved).map_err(|error| {
                                format!("clearing backup {}: {error}", saved.display())
                            })?;
                        }
                        move_path(&target, &saved).map_err(|error| {
                            format!("backing up {}: {error}", target.display())
                        })?;
                    }
                }
            } else {
                if !backup.exists() && file.target.exists() {
                    move_path(&file.target, &backup)
                        .map_err(|error| format!("backing up {}: {error}", file.target.display()))?;
                }
                if file.target.exists() {
                    remove_path(&file.target)
                        .map_err(|error| format!("replacing {}: {error}", file.target.display()))?;
                }
            }
            zip::extract_to(entries, &file.target)
                .map_err(|error| format!("extracting into {}: {error}", file.target.display()))?;
        }
    }
    Ok(())
}

fn rollback(game_root: &Path, loader: &Path, state: &BootState, reason: &str) -> String {
    let previous = loader.join("update/previous");
    let mut errors = Vec::new();

    for record in state.files.iter().rev() {
        let Some(relative) = zip::safe_relative(&record.dest) else {
            errors.push(format!("unsafe rollback path {:?}", record.dest));
            continue;
        };
        let target = game_root.join(&relative);
        let backup = previous.join(&relative);
        let result = match (record.kind, backup.exists()) {
            (Kind::File, true) => remove_path(&target).and_then(|()| move_path(&backup, &target)),
            (Kind::File, false) if !record.had_previous => remove_path(&target),
            (Kind::File, false) => Ok(()),
            (Kind::Dir, _) if target == loader => {
                let mut result = Ok(());
                for root in &record.roots {
                    let installed = target.join(root);
                    let saved = backup.join(root);
                    if installed.exists() {
                        if let Err(error) = remove_path(&installed) {
                            result = Err(error);
                            continue;
                        }
                    }
                    if saved.exists() {
                        if let Err(error) = move_path(&saved, &installed) {
                            result = Err(error);
                        }
                    }
                }
                result
            }
            (Kind::Dir, true) => remove_path(&target).and_then(|()| move_path(&backup, &target)),
            (Kind::Dir, false) if !record.had_previous => remove_path(&target),
            (Kind::Dir, false) => Ok(()),
        };
        if let Err(error) = result {
            errors.push(format!("{}: {error}", target.display()));
        }
    }

    let detail = if errors.is_empty() {
        format!("restored {} file(s)", state.files.len())
    } else {
        format!("restored with errors: {}", errors.join("; "))
    };
    let report = format!(
        "PandemoniumLoader update rolled back\nversion: {}\ntime: {}\nreason: {}\n{}",
        state.version,
        now_unix(),
        reason,
        errors
            .iter()
            .map(|error| format!("error: {error}\n"))
            .collect::<String>()
    );
    let _ = fs::create_dir_all(loader);
    let _ = fs::write(loader.join("update/rollback.txt"), report);
    if let Ok(mut file) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(loader.join("update/denylist"))
    {
        let _ = writeln!(file, "{}", state.version);
    }

    let _ = fs::remove_file(loader.join("update/boot.json"));
    let _ = fs::remove_file(loader.join("update/applying.json"));
    let _ = fs::remove_file(loader.join("update/boot-ok"));
    let _ = fs::remove_dir_all(loader.join("update/pending"));
    let _ = fs::remove_dir_all(&previous);
    detail
}

fn read_pending(game_root: &Path, loader: &Path) -> Result<Planned, String> {
    let pending_dir = loader.join("update/pending");
    let text = fs::read_to_string(pending_dir.join("pending.json"))
        .map_err(|error| format!("no readable pending.json: {error}"))?;
    let value = json::parse(&text).map_err(|error| format!("invalid pending.json: {error}"))?;

    let version = value
        .get("version")
        .and_then(json::Value::as_str)
        .ok_or("pending.json has no version")?
        .to_string();
    let files = value
        .get("files")
        .and_then(json::Value::as_array)
        .ok_or("pending.json has no files array")?;
    if files.is_empty() {
        return Err("pending.json lists no files".into());
    }

    let mut planned = Vec::with_capacity(files.len());
    let mut skipped = Vec::new();
    for entry in files {
        let staged = entry
            .get("staged")
            .and_then(json::Value::as_str)
            .ok_or("pending file has no staged name")?;
        let name = entry
            .get("name")
            .and_then(json::Value::as_str)
            .ok_or("pending file has no name")?;
        let dest = entry
            .get("dest")
            .and_then(json::Value::as_str)
            .ok_or("pending file has no dest")?;
        let size = entry
            .get("size")
            .and_then(json::Value::as_u64)
            .ok_or("pending file has no size")?;
        let sha256 = entry
            .get("sha256")
            .and_then(json::Value::as_str)
            .ok_or("pending file has no sha256")?;
        let unzip = entry
            .get("unzip")
            .and_then(json::Value::as_bool)
            .unwrap_or(false);

        if !is_component(staged) || !is_component(name) {
            return Err(format!(
                "unsafe staged/name in pending.json: {staged:?} {name:?}"
            ));
        }
        if !dest.is_empty() && zip::safe_relative(dest).is_none() {
            return Err(format!("unsafe destination in pending.json: {dest:?}"));
        }
        if !is_allowed_destination(dest, name, unzip) {
            return Err(format!(
                "pending.json destination {dest:?} for {name:?} is outside the installer allowlist"
            ));
        }
        if !is_sha256(sha256) {
            return Err(format!("pending file {name:?} has an invalid sha256"));
        }

        // The shim itself is only updated by the
        // installer. Replacing a mapped version.dll is unreliable, so leave it
        // alone; the installer picks it up on its next run.
        if !unzip && name.eq_ignore_ascii_case("version.dll") {
            skipped.push(name.to_string());
            continue;
        }

        let staged_path = pending_dir.join("files").join(staged);
        let metadata = fs::metadata(&staged_path)
            .map_err(|error| format!("staged file {}: {error}", staged_path.display()))?;
        if metadata.len() != size {
            return Err(format!(
                "staged file {} is {} bytes, expected {size}",
                staged_path.display(),
                metadata.len()
            ));
        }
        // The updater verified the hash before publishing `pending/`, but the
        // shim trusts local files only after checking them again (a truncated
        // or replaced staging file must never be installed).
        let actual = if unzip {
            let bytes = fs::read(&staged_path)
                .map_err(|error| format!("reading {}: {error}", staged_path.display()))?;
            let digest = sha256_hex(&bytes);
            if !digest.eq_ignore_ascii_case(sha256) {
                return Err(format!(
                    "staged file {} sha256 mismatch (expected {sha256}, got {digest})",
                    staged_path.display()
                ));
            }
            (Some(bytes), digest)
        } else {
            let digest = sha256_file(&staged_path)
                .map_err(|error| format!("hashing {}: {error}", staged_path.display()))?;
            if !digest.eq_ignore_ascii_case(sha256) {
                return Err(format!(
                    "staged file {} sha256 mismatch (expected {sha256}, got {digest})",
                    staged_path.display()
                ));
            }
            (None, digest)
        };

        let target_relative = join_dest(dest, if unzip { None } else { Some(name) });
        let target =
            game_root.join(zip::safe_relative(&target_relative).ok_or("unsafe install target")?);

        let (staged_source, entries) = if unzip {
            let bytes = actual.0.unwrap_or_default();
            let entries = zip::read(&bytes)
                .map_err(|error| format!("reading {}: {error}", staged_path.display()))?;
            if entries.is_empty() {
                return Err(format!("{} contains no files", staged_path.display()));
            }
            (None, Some(entries))
        } else {
            (Some(staged_path), None)
        };
        let roots = entries
            .as_deref()
            .map(entry_roots)
            .unwrap_or_default();

        planned.push(PlannedFile {
            applied: AppliedFile {
                dest: target_relative,
                kind: if unzip { Kind::Dir } else { Kind::File },
                had_previous: false,
                roots,
            },
            target,
            staged: staged_source,
            entries,
        });
    }

    Ok(Planned {
        version,
        files: planned,
        skipped,
    })
}

fn is_component(value: &str) -> bool {
    !value.is_empty()
        && value != "."
        && value != ".."
        && !value.contains(['/', '\\'])
        && !value.contains(':')
        && !value.chars().any(|ch| ch.is_control())
}

/// The only two destination directories the shim will ever write into.
const WIN64_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64";
const LOADER_DEST: &str = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader";

fn normalized_dest(value: &str) -> String {
    value
        .replace('\\', "/")
        .trim_end_matches('/')
        .to_ascii_lowercase()
}

/// One of the two installer-owned destinations:
///
/// * `.../Win64/` may receive only `version.dll` or `PandemoniumLoader.dll`;
/// * `.../Win64/PandemoniumLoader/` may be the root of an unzipped asset.
fn is_allowed_destination(dest: &str, name: &str, unzip: bool) -> bool {
    let dest = normalized_dest(dest);
    if unzip {
        return dest == LOADER_DEST.to_ascii_lowercase();
    }
    dest == WIN64_DEST.to_ascii_lowercase()
        && (name.eq_ignore_ascii_case("version.dll")
            || name.eq_ignore_ascii_case("PandemoniumLoader.dll"))
}

fn is_sha256(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn sha256_file(path: &Path) -> io::Result<String> {
    let bytes = fs::read(path)?;
    Ok(sha256_hex(&bytes))
}

/// Minimal std-only SHA-256 (the shim has no dependencies).
fn sha256_hex(input: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut state = [
        0x6a09e667u32,
        0xbb67ae85,
        0x3c6ef372,
        0xa54ff53a,
        0x510e527f,
        0x9b05688c,
        0x1f83d9ab,
        0x5be0cd19,
    ];
    let mut message = input.to_vec();
    let bit_len = (message.len() as u64).wrapping_mul(8);
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in message.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (index, word) in w.iter_mut().take(16).enumerate() {
            let offset = index * 4;
            *word = u32::from_be_bytes([
                chunk[offset],
                chunk[offset + 1],
                chunk[offset + 2],
                chunk[offset + 3],
            ]);
        }
        for index in 16..64 {
            let s0 = w[index - 15].rotate_right(7)
                ^ w[index - 15].rotate_right(18)
                ^ (w[index - 15] >> 3);
            let s1 = w[index - 2].rotate_right(17)
                ^ w[index - 2].rotate_right(19)
                ^ (w[index - 2] >> 10);
            w[index] = w[index - 16]
                .wrapping_add(s0)
                .wrapping_add(w[index - 7])
                .wrapping_add(s1);
        }
        let mut a = state[0];
        let mut b = state[1];
        let mut c = state[2];
        let mut d = state[3];
        let mut e = state[4];
        let mut f = state[5];
        let mut g = state[6];
        let mut h = state[7];
        for index in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[index])
                .wrapping_add(w[index]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }

    let mut out = String::with_capacity(64);
    for word in state {
        out.push_str(&format!("{word:08x}"));
    }
    out
}

fn join_dest(dest: &str, name: Option<&str>) -> String {
    let mut out = dest.replace('\\', "/");
    while out.ends_with('/') {
        out.pop();
    }
    if let Some(name) = name {
        if !out.is_empty() {
            out.push('/');
        }
        out.push_str(name);
    }
    out
}

fn read_state(path: &Path) -> Option<BootState> {
    let text = fs::read_to_string(path).ok()?;
    let value = json::parse(&text).ok()?;
    let version = value.get("version")?.as_str()?.to_string();
    let attempts = value.get("attempts")?.as_u64()? as u32;
    let applied_at = value
        .get("applied_at")
        .and_then(json::Value::as_u64)
        .unwrap_or(0);
    let files = value.get("files")?.as_array()?;
    let mut applied = Vec::with_capacity(files.len());
    for entry in files {
        let dest = entry.get("dest")?.as_str()?.to_string();
        zip::safe_relative(&dest)?;
        let kind = match entry.get("kind")?.as_str()? {
            "dir" => Kind::Dir,
            _ => Kind::File,
        };
        let had_previous = entry.get("had_previous")?.as_bool()?;
        let roots = entry
            .get("roots")
            .and_then(json::Value::as_array)
            .map(|values| {
                values
                    .iter()
                    .filter_map(json::Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        applied.push(AppliedFile {
            dest,
            kind,
            had_previous,
            roots,
        });
    }
    Some(BootState {
        version,
        attempts,
        applied_at,
        files: applied,
    })
}

fn write_state(path: &Path, state: &BootState) -> io::Result<()> {
    let mut text = String::new();
    text.push_str("{\n");
    text.push_str(&format!(
        "  \"version\": {},\n",
        json::quote(&state.version)
    ));
    text.push_str(&format!("  \"attempts\": {},\n", state.attempts));
    text.push_str(&format!("  \"applied_at\": {},\n", state.applied_at));
    text.push_str("  \"files\": [\n");
    for (index, file) in state.files.iter().enumerate() {
        let comma = if index + 1 == state.files.len() {
            ""
        } else {
            ","
        };
        text.push_str(&format!(
            "    {{\"dest\": {}, \"kind\": {}, \"had_previous\": {}, \"roots\": [{}]}}{}\n",
            json::quote(&file.dest),
            json::quote(if file.kind == Kind::Dir {
                "dir"
            } else {
                "file"
            }),
            file.had_previous,
            file.roots
                .iter()
                .map(|root| json::quote(root))
                .collect::<Vec<_>>()
                .join(", "),
            comma
        ));
    }
    text.push_str("  ]\n}\n");

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, text)?;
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

fn move_path(from: &Path, to: &Path) -> io::Result<()> {
    if let Some(parent) = to.parent() {
        fs::create_dir_all(parent)?;
    }
    match fs::rename(from, to) {
        Ok(()) => Ok(()),
        Err(first) => {
            if from.is_dir() {
                copy_dir(from, to)?;
            } else {
                fs::copy(from, to)?;
            }
            remove_path(from).map_err(|_| first)?;
            Ok(())
        }
    }
}

fn copy_dir(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let source = entry.path();
        let target = to.join(entry.file_name());
        if source.is_dir() {
            copy_dir(&source, &target)?;
        } else {
            fs::copy(&source, &target)?;
        }
    }
    Ok(())
}

fn remove_path(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

fn log_line_at(loader: &Path, message: &str) {
    if fs::create_dir_all(loader).is_err() {
        return;
    }
    if let Ok(mut file) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(loader.join("update/shim.log"))
    {
        let _ = writeln!(file, "update: {message}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "pndm-proxy-{}-{tag}-{}",
                std::process::id(),
                now_unix()
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn write_pending(root: &Path, version: &str, files: &[(&str, &str, &[u8], bool)]) {
        let loader = loader_dir(root);
        let pending = loader.join("update/pending");
        let files_dir = pending.join("files");
        fs::create_dir_all(&files_dir).unwrap();
        let mut entries = Vec::new();
        for (index, (name, dest, bytes, unzip)) in files.iter().enumerate() {
            let staged = format!("{index:02}-{name}");
            fs::write(files_dir.join(&staged), bytes).unwrap();
            entries.push(format!(
                "{{\"staged\":{},\"name\":{},\"dest\":{},\"sha256\":{},\"size\":{},\"unzip\":{}}}",
                json::quote(&staged),
                json::quote(name),
                json::quote(dest),
                json::quote(&sha256_hex(bytes)),
                bytes.len(),
                unzip
            ));
        }
        let manifest = format!(
            "{{\"version\":{},\"channel\":\"stable\",\"created_at\":0,\"files\":[{}]}}",
            json::quote(version),
            entries.join(",")
        );
        fs::write(pending.join("pending.json"), manifest).unwrap();
    }

    /// The shim/updater transaction state quarantined by the public manual
    /// recovery steps. Keep this list in sync with
    /// `docs/MODDING.md#manual-loader-update`: settings, cache, live logs,
    /// denylist, mods and saves are unrelated state and must stay in place.
    const TRANSACTION_STATE: &[&str] = &[
        "pending",
        ".pending-old",
        "previous",
        "applying.json",
        "boot.json",
        "boot-ok",
    ];

    fn is_staging_temp_name(name: &str) -> bool {
        let Some(rest) = name.strip_prefix(".pending-") else {
            return false;
        };
        let mut parts = rest.split('-');
        let (Some(pid), Some(nanos), Some(attempt), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return false;
        };
        [
            (pid, u32::MAX as u128),
            (nanos, u128::MAX),
            (attempt, u32::MAX as u128),
        ]
        .iter()
        .all(|&(part, max)| {
            !part.is_empty()
                && part.bytes().all(|byte| byte.is_ascii_digit())
                && part.parse::<u128>().is_ok_and(|value| value <= max)
        })
            && pid.parse::<u32>().is_ok_and(|value| value != 0)
    }

    fn quarantine_update_transaction_state(root: &Path) -> PathBuf {
        let update = loader_dir(root).join("update");
        let quarantine = update.join(format!("manual-recovery-{}", now_unix()));
        fs::create_dir_all(&quarantine).unwrap();
        for &name in TRANSACTION_STATE {
            let source = update.join(name);
            if source.exists() {
                fs::rename(&source, quarantine.join(name)).unwrap();
            }
        }
        if let Ok(entries) = fs::read_dir(&update) {
            for entry in entries.filter_map(|entry| entry.ok()) {
                let name = entry.file_name();
                let Some(name) = name.to_str() else {
                    continue;
                };
                if is_staging_temp_name(name) {
                    fs::rename(entry.path(), quarantine.join(name)).unwrap();
                }
            }
        }
        quarantine
    }

    fn seed_stale_manual_recovery_state(root: &Path) -> (PathBuf, PathBuf) {
        let dll = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        let loader = loader_dir(root);
        let script = loader.join("Scripts/main.lua");
        fs::create_dir_all(dll.parent().unwrap()).unwrap();
        fs::create_dir_all(script.parent().unwrap()).unwrap();
        fs::write(&dll, b"installed old loader").unwrap();
        fs::write(&script, b"-- installed old script").unwrap();

        let update = loader.join("update");
        fs::create_dir_all(&update).unwrap();
        fs::write(update.join("update.json"), b"{\"channel\":\"stable\"}").unwrap();
        fs::write(update.join("update-cache.json"), b"{\"cached\":true}").unwrap();
        fs::write(update.join("update-status.json"), b"{\"state\":\"staged\"}").unwrap();
        fs::write(update.join("update.log"), b"update log").unwrap();
        fs::write(update.join("shim.log"), b"shim log").unwrap();
        fs::write(update.join("denylist"), b"1.1.1\n").unwrap();
        fs::write(update.join("rollback.txt"), b"version: 1.1.0\n").unwrap();
        fs::create_dir_all(loader.join("config")).unwrap();
        fs::write(loader.join("config/state.json"), b"{\"enabled\":[]}").unwrap();
        fs::create_dir_all(loader.join("cache")).unwrap();
        fs::write(loader.join("cache/offsets.json"), b"{\"offsets\":true}").unwrap();
        fs::write(loader.join("install.json"), b"{\"version\":\"1.1.1\"}").unwrap();
        fs::create_dir_all(root.join("Mods/Canary")).unwrap();
        fs::write(root.join("Mods/Canary/mod.json"), b"{\"id\":\"Canary\"}").unwrap();
        fs::create_dir_all(root.join("Saves")).unwrap();
        fs::write(root.join("Saves/slot1.sav"), b"save canary").unwrap();

        let stale_zip = stored_zip("Scripts/main.lua", b"-- stale staged script");
        write_pending(
            root,
            "1.2.0",
            &[
                (
                    "PandemoniumLoader.dll",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                    b"stale staged loader",
                    false,
                ),
                (
                    "loader-scripts.zip",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/",
                    &stale_zip,
                    true,
                ),
            ],
        );
        prepare(root); // installs stale 1.2.0; previous now holds old files
        assert_eq!(fs::read(&dll).unwrap(), b"stale staged loader");
        prepare(root); // failed boot: no boot-ok, attempts reaches two
        assert_eq!(
            read_state(&update.join("boot.json")).unwrap().attempts,
            MAX_BOOT_ATTEMPTS
        );
        // Leave a new stale pending behind after the failed boot.
        write_pending(
            root,
            "1.2.0",
            &[
                (
                    "PandemoniumLoader.dll",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                    b"stale staged loader",
                    false,
                ),
                (
                    "loader-scripts.zip",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/",
                    &stale_zip,
                    true,
                ),
            ],
        );
        (dll, script)
    }

    fn assert_manual_recovery_canaries(root: &Path) {
        let loader = loader_dir(root);
        let update = loader.join("update");
        assert_eq!(
            fs::read(update.join("update.json")).unwrap(),
            b"{\"channel\":\"stable\"}"
        );
        assert_eq!(
            fs::read(update.join("update-cache.json")).unwrap(),
            b"{\"cached\":true}"
        );
        assert_eq!(
            fs::read(update.join("update-status.json")).unwrap(),
            b"{\"state\":\"staged\"}"
        );
        assert_eq!(fs::read(update.join("update.log")).unwrap(), b"update log");
        assert_eq!(fs::read(update.join("shim.log")).unwrap(), b"shim log");
        assert_eq!(fs::read(update.join("denylist")).unwrap(), b"1.1.1\n");
        assert_eq!(
            fs::read(loader.join("config/state.json")).unwrap(),
            b"{\"enabled\":[]}"
        );
        assert_eq!(
            fs::read(loader.join("cache/offsets.json")).unwrap(),
            b"{\"offsets\":true}"
        );
        assert_eq!(
            fs::read(loader.join("install.json")).unwrap(),
            b"{\"version\":\"1.1.1\"}"
        );
        assert_eq!(
            fs::read(root.join("Mods/Canary/mod.json")).unwrap(),
            b"{\"id\":\"Canary\"}"
        );
        assert_eq!(
            fs::read(root.join("Saves/slot1.sav")).unwrap(),
            b"save canary"
        );
    }

    #[test]
    fn documented_cold_manual_recovery_preserves_newer_files_and_state() {
        let temp = TempDir::new("manual-recovery");
        let root = temp.path();
        let (dll, script) = seed_stale_manual_recovery_state(root);

        let update = loader_dir(root).join("update");
        fs::write(
            update.join("applying.json"),
            fs::read(update.join("boot.json")).unwrap(),
        )
        .unwrap();
        fs::write(update.join("boot-ok"), b"").unwrap();
        fs::create_dir(update.join(".pending-old")).unwrap();
        fs::create_dir(update.join(".pending-4242-123456-0")).unwrap();
        fs::write(update.join(".pending-4242-123456-0/stale.bin"), b"stale").unwrap();

        let quarantine = quarantine_update_transaction_state(root);
        assert!(quarantine.join(".pending-old").is_dir());
        assert!(quarantine.join(".pending-4242-123456-0/stale.bin").is_file());
        assert!(!update.join(".pending-4242-123456-0").exists());
        assert!(quarantine.join("pending/pending.json").is_file());
        assert!(quarantine.join("applying.json").is_file());
        assert!(quarantine.join("boot-ok").is_file());
        assert!(quarantine
            .join("previous/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll")
            .is_file());
        assert_eq!(
            read_state(&quarantine.join("boot.json")).unwrap().attempts,
            MAX_BOOT_ATTEMPTS
        );
        let pending = fs::read_to_string(quarantine.join("pending/pending.json")).unwrap();
        assert!(pending.contains("\"version\":\"1.2.0\""), "{pending}");

        fs::write(&dll, b"manual newer loader").unwrap();
        fs::write(&script, b"-- manual newer script").unwrap();
        let report = prepare(root);
        assert!(report.applied.is_none(), "{:?}", report.actions);
        assert!(!report.rolled_back, "{:?}", report.actions);
        assert_eq!(fs::read(&dll).unwrap(), b"manual newer loader");
        assert_eq!(fs::read(&script).unwrap(), b"-- manual newer script");
        assert!(quarantine.is_dir());
        assert_manual_recovery_canaries(root);
        assert!(!update.join("pending").exists());
        assert!(!update.join("previous").exists());
        assert!(!update.join("applying.json").exists());
        assert!(!update.join("boot.json").exists());
        assert!(!update.join("boot-ok").exists());
        assert_eq!(fs::read(update.join("rollback.txt")).unwrap(), b"version: 1.1.0\n");
    }

    #[test]
    fn unquarantined_failed_boot_overwrites_newer_manual_files() {
        let temp = TempDir::new("manual-recovery-control");
        let root = temp.path();
        let (dll, script) = seed_stale_manual_recovery_state(root);

        fs::write(&dll, b"manual newer loader").unwrap();
        fs::write(&script, b"-- manual newer script").unwrap();

        let report = prepare(root);
        assert!(report.rolled_back, "{:?}", report.actions);
        assert_eq!(fs::read(&dll).unwrap(), b"installed old loader");
        assert_eq!(fs::read(&script).unwrap(), b"-- installed old script");
        assert!(!loader_dir(root).join("update/pending").exists());
        assert!(!loader_dir(root).join("update/boot.json").exists());
    }

    #[test]
    fn unquarantined_stale_pending_replaces_newer_manual_files() {
        let temp = TempDir::new("manual-recovery-pending-control");
        let root = temp.path();
        let dll = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(dll.parent().unwrap()).unwrap();
        fs::write(&dll, b"installed old loader").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"stale staged loader",
                false,
            )],
        );
        fs::write(&dll, b"manual newer loader").unwrap();

        let report = prepare(root);
        assert_eq!(
            report.applied.as_deref(),
            Some("1.2.0"),
            "{:?}",
            report.actions
        );
        assert_eq!(fs::read(&dll).unwrap(), b"stale staged loader");
    }

    #[test]
    fn derives_game_root_from_binaries_win64() {
        let root = Path::new("/games/Pandemonium");
        let dll = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll");
        assert_eq!(game_root_from_dll(&dll), root);
    }

    #[test]
    fn applies_and_confirms_a_dll_update() {
        let temp = TempDir::new("apply");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, b"old loader").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"new loader",
                false,
            )],
        );

        let report = prepare(root);
        assert_eq!(
            report.applied.as_deref(),
            Some("1.2.0"),
            "{:?}",
            report.actions
        );
        assert_eq!(fs::read(&target).unwrap(), b"new loader");
        let previous = loader_dir(root)
            .join("update/previous/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        assert_eq!(fs::read(previous).unwrap(), b"old loader");
        assert!(!loader_dir(root).join("update/pending").exists());

        let state = read_state(&loader_dir(root).join("update/boot.json")).unwrap();
        assert_eq!(state.version, "1.2.0");
        assert_eq!(state.attempts, 1);

        // The loader reached the title screen.
        fs::write(loader_dir(root).join("update/boot-ok"), b"").unwrap();
        let report = prepare(root);
        assert!(!report.rolled_back);
        assert!(!loader_dir(root).join("update/boot.json").exists());
    }

    #[test]
    fn rolls_back_after_two_missed_boot_markers() {
        let temp = TempDir::new("rollback");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, b"old").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"new",
                false,
            )],
        );

        prepare(root);
        assert_eq!(fs::read(&target).unwrap(), b"new");

        // First failed boot: attempt 2, still load the new version.
        prepare(root);
        assert_eq!(fs::read(&target).unwrap(), b"new");
        // Second failed boot: roll back before loading.
        let report = prepare(root);
        assert!(report.rolled_back);
        assert_eq!(fs::read(&target).unwrap(), b"old");
        let text = fs::read_to_string(loader_dir(root).join("update/rollback.txt")).unwrap();
        assert!(text.contains("title screen"));
        assert!(text.contains("1.2.0"));
        assert_eq!(
            fs::read_to_string(loader_dir(root).join("update/denylist"))
                .unwrap()
                .trim(),
            "1.2.0"
        );
        assert!(!loader_dir(root).join("update/boot.json").exists());
        assert!(!loader_dir(root).join("update/previous").exists());
    }

    #[test]
    fn new_file_is_removed_on_rollback() {
        let temp = TempDir::new("newfile");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"added",
                false,
            )],
        );
        prepare(root);
        assert!(target.is_file());
        prepare(root); // attempt 2
        prepare(root); // rollback
        assert!(!target.exists());
    }

    #[test]
    fn never_replaces_the_loaded_version_dll() {
        let temp = TempDir::new("shim");
        let root = temp.path();
        let shim = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll");
        let loader = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(shim.parent().unwrap()).unwrap();
        fs::write(&shim, b"old shim").unwrap();
        fs::write(&loader, b"old loader").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[
                (
                    "version.dll",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                    b"new shim",
                    false,
                ),
                (
                    "PandemoniumLoader.dll",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                    b"new loader",
                    false,
                ),
            ],
        );

        prepare(root);
        assert_eq!(fs::read(&shim).unwrap(), b"old shim");
        assert_eq!(fs::read(&loader).unwrap(), b"new loader");
        let log = fs::read_to_string(loader_dir(root).join("update/shim.log")).unwrap();
        assert!(log.contains("skipped version.dll"));
    }

    #[test]
    fn applies_script_zip_and_restores_the_old_directory() {
        let temp = TempDir::new("zip");
        let root = temp.path();
        let scripts = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader");
        fs::create_dir_all(scripts.join("Scripts")).unwrap();
        fs::write(scripts.join("Scripts/old.lua"), b"old").unwrap();

        // Reuse the fixture bytes from the zip tests via a tiny stored zip.
        let zip_bytes = stored_zip("Scripts/new.lua", b"print('new')");
        write_pending(
            root,
            "1.3.0",
            &[(
                "loader-scripts.zip",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/",
                &zip_bytes,
                true,
            )],
        );
        prepare(root);
        assert_eq!(
            fs::read(scripts.join("Scripts/new.lua")).unwrap(),
            b"print('new')"
        );
        assert!(!scripts.join("Scripts/old.lua").exists());
        // Loader-owned state inside the folder survives the scripts swap.
        assert!(!loader_dir(root).join("update/pending").exists());

        prepare(root);
        prepare(root);
        assert_eq!(fs::read(scripts.join("Scripts/old.lua")).unwrap(), b"old");
        assert!(!scripts.join("Scripts/new.lua").exists());
    }

    #[test]
    fn incomplete_pending_is_left_for_a_later_download() {
        let temp = TempDir::new("incomplete");
        let root = temp.path();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"abc",
                false,
            )],
        );
        let staged = loader_dir(root).join("update/pending/files/00-PandemoniumLoader.dll");
        fs::remove_file(&staged).unwrap();
        let report = prepare(root);
        assert!(report.applied.is_none());
        assert!(loader_dir(root).join("update/pending/pending.json").exists());
        assert!(!loader_dir(root).join("update/boot.json").exists());
    }

    #[test]
    fn interrupted_apply_is_rolled_back_before_loading() {
        let temp = TempDir::new("interrupted");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, b"old").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"new",
                false,
            )],
        );
        prepare(root);
        assert_eq!(fs::read(&target).unwrap(), b"new");

        // Pretend the process died before boot.json: applying.json remains.
        let loader = loader_dir(root);
        fs::rename(loader.join("update/boot.json"), loader.join("update/applying.json")).unwrap();
        let report = prepare(root);
        assert!(report.rolled_back);
        assert_eq!(fs::read(&target).unwrap(), b"old");
        assert!(!loader.join("update/applying.json").exists());
        assert!(!loader.join("update/pending").exists());
    }

    #[test]
    fn sha256_matches_a_known_vector() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn rejects_a_destination_outside_the_installer_allowlist() {
        let temp = TempDir::new("allowlist");
        let root = temp.path();
        write_pending(
            root,
            "1.2.0",
            &[("PandemoniumLoader.dll", "Mods/", b"new", false)],
        );
        let report = prepare(root);
        assert!(report.applied.is_none());
        assert!(!loader_dir(root).join("update/boot.json").exists());
        assert!(loader_dir(root).join("update/pending/pending.json").exists());
    }

    #[test]
    fn rehashes_staged_files_before_applying() {
        let temp = TempDir::new("rehash");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, b"old").unwrap();
        write_pending(
            root,
            "1.2.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"new",
                false,
            )],
        );
        fs::write(
            loader_dir(root).join("update/pending/files/00-PandemoniumLoader.dll"),
            b"bad",
        )
        .unwrap();
        let report = prepare(root);
        assert!(report.applied.is_none());
        assert_eq!(fs::read(&target).unwrap(), b"old");
        assert!(!loader_dir(root).join("update/boot.json").exists());
    }

    #[test]
    fn install_failure_rolls_back_in_the_same_boot() {
        let temp = TempDir::new("midapply");
        let root = temp.path();
        let loader = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        let scripts = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader");
        fs::create_dir_all(loader.parent().unwrap()).unwrap();
        fs::create_dir_all(scripts.join("Scripts")).unwrap();
        fs::write(&loader, b"old loader").unwrap();
        fs::write(scripts.join("Scripts/old.lua"), b"old").unwrap();

        // A component longer than the filesystem allows makes extraction fail
        // after the first file has already been installed.
        let long_name = format!("{}.lua", "a".repeat(300));
        let zip_bytes = stored_zip(&long_name, b"x");
        write_pending(
            root,
            "1.2.0",
            &[
                (
                    "PandemoniumLoader.dll",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                    b"new loader",
                    false,
                ),
                (
                    "loader-scripts.zip",
                    "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/",
                    &zip_bytes,
                    true,
                ),
            ],
        );

        let report = prepare(root);
        assert!(report.applied.is_none());
        assert_eq!(fs::read(&loader).unwrap(), b"old loader");
        assert_eq!(fs::read(scripts.join("Scripts/old.lua")).unwrap(), b"old");
        assert!(!loader_dir(root).join("update/applying.json").exists());
        assert!(!loader_dir(root).join("update/boot.json").exists());
        assert!(!loader_dir(root).join("update/pending").exists());
        assert!(loader_dir(root).join("update/rollback.txt").is_file());
    }

    #[test]
    fn never_applies_new_pending_until_boot_is_confirmed() {
        let temp = TempDir::new("unconfirmed");
        let root = temp.path();
        let target = root.join("PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader.dll");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, b"old").unwrap();

        write_pending(
            root,
            "1.0.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"first",
                false,
            )],
        );
        prepare(root);
        assert_eq!(fs::read(&target).unwrap(), b"first");

        // A second generation arrives before the first confirmed boot.
        write_pending(
            root,
            "2.0.0",
            &[(
                "PandemoniumLoader.dll",
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/",
                b"second",
                false,
            )],
        );
        let report = prepare(root);
        assert!(report.applied.is_none());
        assert_eq!(fs::read(&target).unwrap(), b"first");
        assert!(loader_dir(root).join("update/pending/pending.json").is_file());
        let state = read_state(&loader_dir(root).join("update/boot.json")).unwrap();
        assert_eq!(state.version, "1.0.0");

        // Confirming the running version lets the new pending generation in.
        fs::write(loader_dir(root).join("update/boot-ok"), b"").unwrap();
        let report = prepare(root);
        assert_eq!(report.applied.as_deref(), Some("2.0.0"));
        assert_eq!(fs::read(&target).unwrap(), b"second");
    }

    fn stored_zip(name: &str, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        let crc = crc32(data);
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(data);
        let cd_offset = out.len() as u32;

        out.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(name.as_bytes());
        let cd_size = out.len() as u32 - cd_offset;

        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xffff_ffffu32;
        for &byte in data {
            crc ^= byte as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }
}
