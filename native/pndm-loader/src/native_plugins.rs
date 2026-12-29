//! Windows mapping of explicit per-mod native entries (H49).
//!
//! All validation, duplicate/conflict checks, safe-boot bypass and durable
//! status bookkeeping live in host-tested `pndm_common::native`.  This module
//! only calls `LoadLibraryW` once per queued entry on the loader worker,
//! verifies the mapped module path matches the contained file, and logs the
//! final result.  No entry is ever unloaded or reloaded in-process.

use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use pndm_common::native::{self, NativeLoad};
use pndm_common::LoaderPaths;
use windows_sys::Win32::Foundation::GetLastError;
use windows_sys::Win32::System::LibraryLoader::LoadLibraryW;

use crate::Log;

fn wide(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain(Some(0)).collect()
}

fn same_path(left: &Path, right: &Path) -> bool {
    if let (Ok(a), Ok(b)) = (left.canonicalize(), right.canonicalize()) {
        return a == b;
    }
    let norm = |p: &Path| p.to_string_lossy().replace('\\', "/").to_ascii_lowercase();
    norm(left) == norm(right)
}

fn load_one(load: &NativeLoad) -> Result<(), String> {
    let _context = pndm_common::safeboot::enter_context(&load.id);
    let path = wide(&load.path);
    // SAFETY: `path` is a NUL-terminated UTF-16 string that lives across the call.
    let module = unsafe { LoadLibraryW(path.as_ptr()) };
    if module.is_null() {
        let code = unsafe { GetLastError() };
        return Err(format!("LoadLibraryW failed (win32 error {code})"));
    }
    let mapped = pndm_common::module_path(module as *mut c_void)
        .ok_or_else(|| "mapped module path unavailable".to_string())?;
    if !same_path(&mapped, &load.path) {
        return Err(format!(
            "mapped module identity mismatch: requested {}, got {}",
            load.path.display(),
            mapped.display()
        ));
    }
    Ok(())
}

pub fn start(
    paths: &LoaderPaths,
    game_exe_sha256: Option<&str>,
    bypass_reason: Option<&str>,
    log: &mut Log,
) {
    let mut plan = native::plan(paths, game_exe_sha256, bypass_reason);
    let result = native::execute(paths, &mut plan, load_one);
    match result {
        Ok(()) => {}
        Err(err) => log.log(&format!("native: status bookkeeping failed: {err}")),
    }
    log.log(&format!(
        "native: plan entries={} loads={} bypassed={} interrupted_previous={}",
        plan.status.entries.len(),
        plan.loads.len(),
        plan.status.bypassed,
        plan.status.interrupted_previous
    ));
    for entry in &plan.status.entries {
        log.log(&format!(
            "native: {} {} (path={}, sha256={}, reason={})",
            entry.id, entry.phase, entry.path, entry.sha256, entry.reason
        ));
    }
}
