//! Boot-time protection: safe start after a crash and automatic save backups.
//!
//! The decisions themselves are pure and unit tested in
//! `pndm_common::safeboot` / `pndm_common::backup`; this module only reads and
//! writes the files and shows the dialogs.

#![cfg(windows)]

use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use pndm_common::backup;
use pndm_common::logfile::StartupLock;
use pndm_common::safeboot::{self, Choice, CrashRecord};
use pndm_common::LoaderPaths;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, IDCANCEL, IDNO, MB_ICONERROR, MB_ICONINFORMATION, MB_ICONQUESTION, MB_OK,
    MB_OKCANCEL, MB_SETFOREGROUND, MB_TOPMOST, MB_YESNOCANCEL,
};

use crate::crash;

fn message_box(text: &str, title: &str, flags: u32) -> i32 {
    let wide = |value: &str| -> Vec<u16> {
        std::ffi::OsStr::new(value)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    };
    let (text, title) = (wide(text), wide(title));
    // SAFETY: both buffers are NUL-terminated and live across the call.
    unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), flags) }
}

fn log(text: &str) {
    crash::write_line(&format!("[PandemoniumLoader] {text}"));
}

fn who(record: &CrashRecord) -> String {
    match record.culprit_id() {
        None => "PandemoniumLoader".to_string(),
        Some(id) => match id.strip_prefix(safeboot::FEATURE_PREFIX) {
            Some(feature) => format!("the built-in feature \"{feature}\""),
            None => format!("the mod \"{id}\""),
        },
    }
}

struct WindowsUi;

impl safeboot::SafeStartUi for WindowsUi {
    fn log(&mut self, text: &str) {
        log(text);
    }

    fn crash_prompt(&mut self, record: &CrashRecord, log_hint: &str) -> Choice {
        let culprit = who(record);
        let (text, flags, can_disable) = if record.culprit_id().is_some() {
            (
                format!(
                    "The game crashed last time while running {culprit}.\n\n\
                     Yes: start normally\n\
                     No: start with {culprit} disabled\n\
                     Cancel: start without any mods this time{log_hint}"
                ),
                MB_YESNOCANCEL,
                true,
            )
        } else {
            (
                format!(
                    "The game crashed last time ({culprit}).\n\n\
                     OK: start normally\n\
                     Cancel: start without any mods this time{log_hint}"
                ),
                MB_OKCANCEL,
                false,
            )
        };
        let answer = message_box(
            &text,
            "PandemoniumLoader - safe start",
            flags | MB_ICONQUESTION | MB_TOPMOST | MB_SETFOREGROUND,
        );
        if answer == IDCANCEL {
            Choice::NoMods
        } else if answer == IDNO && can_disable {
            Choice::DisableCulprit
        } else {
            Choice::Normal
        }
    }

    fn feature_disabled(&mut self, feature: &str, state_path: &Path, log_hint: &str) {
        message_box(
            &format!(
                "The built-in feature \"{feature}\" crashed the game twice in a row, so it was switched off. \
                 The game starts without it. To turn it back on, set \"{feature}\" to true under \"features\" in {}.{log_hint}",
                state_path.display()
            ),
            "PandemoniumLoader - feature disabled",
            MB_ICONINFORMATION | MB_OK | MB_TOPMOST | MB_SETFOREGROUND,
        );
    }

    fn state_write_failed(&mut self, state_path: &Path, err: &std::io::Error) {
        message_box(
            &format!("Could not update {}: {err}", state_path.display()),
            "PandemoniumLoader",
            MB_ICONERROR | MB_OK | MB_TOPMOST | MB_SETFOREGROUND,
        );
    }
}

/// Run before mods load under the caller's startup ownership. The host-tested
/// `pndm_common::safeboot::run_safe_start` flow handles strict metadata
/// classification, pending crash identity, state validation/update, streak and
/// acknowledgement while this module supplies only the Windows dialogs/logging.
pub fn safe_start(paths: &LoaderPaths, startup: Option<&StartupLock>) {
    if pndm_common::safeboot::session_no_mods() {
        log("safe start: session already has no Lua mods (Safe Mode), skipping crash prompt");
        return;
    }
    let Some(startup) = startup else {
        return;
    };
    let mut ui = WindowsUi;
    let _ = safeboot::run_safe_start(startup, paths, &mut ui);
}

/// Back up the save folder on a background thread (newest [`backup::KEEP`]
/// are kept; skipped when nothing changed).  Never blocks boot.
pub fn spawn_save_backup(paths: &LoaderPaths) {
    let root = paths.backups_dir();
    let spawned = std::thread::Builder::new()
        .name("pndm-save-backup".into())
        .spawn(move || {
            let env = |name: &str| std::env::var(name).ok();
            let candidates = backup::save_dir_candidates(
                env("PNDM_SAVE_DIR").as_deref(),
                backup::known_local_low().as_deref(),
                env("LOCALAPPDATA").as_deref(),
                env("USERPROFILE").as_deref(),
                pndm_common::PROJECT_DIR,
            );
            let Some(save_dir) = backup::find_save_dir(&candidates) else {
                log("save backup: no save folder found");
                return;
            };
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_secs());
            match backup::backup_boot(&save_dir, &root, now) {
                Ok(backup::Outcome::NoSaves) => log("save backup: save folder is empty"),
                Ok(backup::Outcome::Unchanged(name)) => {
                    log(&format!("save backup: unchanged since {name}"))
                }
                Ok(backup::Outcome::Created { name, files, removed }) => log(&format!(
                    "save backup: {files} file(s) -> {} (removed {removed} old)",
                    root.join(name).display()
                )),
                Err(err) => log(&format!("save backup: failed: {err}")),
            }
        });
    if let Err(err) = spawned {
        log(&format!("save backup: cannot start thread: {err}"));
    }
}
