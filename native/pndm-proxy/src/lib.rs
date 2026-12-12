//! `version.dll` proxy for the PandemoniumLoader runtime.
//!
//! The game statically imports `version.dll`, so dropping this file next to the
//! executable gets us loaded at process start on Windows. The DLL:
//!
//! * forwards all 17 exports of the real `version.dll` (loaded from
//!   `%SystemRoot%\System32\version.dll` by full path),
//! * applies a staged loader update from `<Win64>/PandemoniumLoader/update/pending/` (and rolls
//!   back after two failed boots) **before** mapping the runtime,
//! * and on `DLL_PROCESS_ATTACH` spawns a worker thread that loads
//!   `PandemoniumLoader.dll` from the same folder (unless a
//!   `PandemoniumLoader.disabled` marker exists).
//!
//! No work other than thread creation happens inside `DllMain` because it runs
//! under the loader lock. The update/rollback code lives in [`apply`] and is
//! `std`-only; it has no network or hashing dependencies.

pub mod apply;
pub mod json;
pub mod zip;

#[cfg(windows)]
#[allow(non_snake_case)]
#[allow(clippy::too_many_arguments)]
mod shim;
