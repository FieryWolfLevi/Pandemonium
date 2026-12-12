//! Windows-only half of the proxy: export forwarding, `DllMain` and the
//! worker that applies updates and then maps `PandemoniumLoader.dll`.
//!
//! `DllMain` only calls `DisableThreadLibraryCalls` and `CreateThread`; every
//! filesystem operation happens on the worker, outside the loader lock.

#![allow(non_snake_case)]

use std::ffi::c_void;
use std::fs::OpenOptions;
use std::io::Write;
use std::mem::transmute_copy;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use windows_sys::core::{BOOL, PCSTR, PCWSTR, PSTR, PWSTR};
use windows_sys::Win32::Foundation::{SetLastError, ERROR_PROC_NOT_FOUND, HANDLE, HMODULE};
use windows_sys::Win32::System::LibraryLoader::{
    DisableThreadLibraryCalls, GetProcAddress, LoadLibraryW,
};
use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows_sys::Win32::System::SystemServices::DLL_PROCESS_ATTACH;
use windows_sys::Win32::System::Threading::CreateThread;

/// Read-only view of the real `version.dll` entry points.
///
/// Every field is `None` when the system DLL could not be loaded or the export
/// could not be resolved; the corresponding wrapper then fails cleanly.
struct VerApi {
    GetFileVersionInfoA: Option<unsafe extern "system" fn(PCSTR, u32, u32, *mut c_void) -> BOOL>,
    GetFileVersionInfoW: Option<unsafe extern "system" fn(PCWSTR, u32, u32, *mut c_void) -> BOOL>,
    GetFileVersionInfoByHandle:
        Option<unsafe extern "system" fn(u32, HANDLE, *mut *mut c_void, *mut u32) -> BOOL>,
    GetFileVersionInfoExW:
        Option<unsafe extern "system" fn(u32, PCWSTR, u32, u32, *mut c_void) -> BOOL>,
    GetFileVersionInfoExA:
        Option<unsafe extern "system" fn(u32, PCSTR, u32, u32, *mut c_void) -> BOOL>,
    GetFileVersionInfoSizeA: Option<unsafe extern "system" fn(PCSTR, *mut u32) -> u32>,
    GetFileVersionInfoSizeW: Option<unsafe extern "system" fn(PCWSTR, *mut u32) -> u32>,
    GetFileVersionInfoSizeExA: Option<unsafe extern "system" fn(u32, PCSTR, *mut u32) -> u32>,
    GetFileVersionInfoSizeExW: Option<unsafe extern "system" fn(u32, PCWSTR, *mut u32) -> u32>,
    VerFindFileA: Option<
        unsafe extern "system" fn(u32, PCSTR, PCSTR, PCSTR, PSTR, *mut u32, PSTR, *mut u32) -> u32,
    >,
    VerFindFileW: Option<
        unsafe extern "system" fn(
            u32,
            PCWSTR,
            PCWSTR,
            PCWSTR,
            PWSTR,
            *mut u32,
            PWSTR,
            *mut u32,
        ) -> u32,
    >,
    VerInstallFileA: Option<
        unsafe extern "system" fn(u32, PCSTR, PCSTR, PCSTR, PCSTR, PCSTR, PSTR, *mut u32) -> u32,
    >,
    VerInstallFileW: Option<
        unsafe extern "system" fn(
            u32,
            PCWSTR,
            PCWSTR,
            PCWSTR,
            PCWSTR,
            PCWSTR,
            PWSTR,
            *mut u32,
        ) -> u32,
    >,
    VerLanguageNameA: Option<unsafe extern "system" fn(u32, PSTR, u32) -> u32>,
    VerLanguageNameW: Option<unsafe extern "system" fn(u32, PWSTR, u32) -> u32>,
    VerQueryValueA:
        Option<unsafe extern "system" fn(*const c_void, PCSTR, *mut *mut c_void, *mut u32) -> BOOL>,
    VerQueryValueW: Option<
        unsafe extern "system" fn(*const c_void, PCWSTR, *mut *mut c_void, *mut u32) -> BOOL,
    >,
}

impl VerApi {
    const fn empty() -> Self {
        Self {
            GetFileVersionInfoA: None,
            GetFileVersionInfoW: None,
            GetFileVersionInfoByHandle: None,
            GetFileVersionInfoExW: None,
            GetFileVersionInfoExA: None,
            GetFileVersionInfoSizeA: None,
            GetFileVersionInfoSizeW: None,
            GetFileVersionInfoSizeExA: None,
            GetFileVersionInfoSizeExW: None,
            VerFindFileA: None,
            VerFindFileW: None,
            VerInstallFileA: None,
            VerInstallFileW: None,
            VerLanguageNameA: None,
            VerLanguageNameW: None,
            VerQueryValueA: None,
            VerQueryValueW: None,
        }
    }
}

static API: OnceLock<VerApi> = OnceLock::new();

fn api() -> &'static VerApi {
    API.get_or_init(load_api)
}

/// `%SystemRoot%\System32\version.dll`, NUL terminated.
fn system_version_path() -> Option<Vec<u16>> {
    let mut buf = vec![0u16; 260];
    loop {
        let len = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) };
        if len == 0 {
            return None;
        }
        let len = len as usize;
        if len < buf.len() {
            let mut path: Vec<u16> = Vec::with_capacity(len + 16);
            path.extend_from_slice(&buf[..len]);
            path.extend("\\version.dll".encode_utf16());
            path.push(0);
            return Some(path);
        }
        if buf.len() >= 32 * 1024 {
            return None;
        }
        buf.resize(buf.len() * 2, 0);
    }
}

/// Resolve one export of the real `version.dll` as an arbitrary fn pointer.
///
/// # Safety
/// `F` must be the correct signature for the named export.
unsafe fn resolve<F: Copy>(module: HMODULE, name: &'static [u8]) -> Option<F> {
    let proc = GetProcAddress(module, name.as_ptr())?;
    let raw = proc as usize;
    Some(transmute_copy::<usize, F>(&raw))
}

fn load_api() -> VerApi {
    let mut api = VerApi::empty();
    let Some(dir) = system_version_path() else {
        return api;
    };
    let module = unsafe { LoadLibraryW(dir.as_ptr()) };
    if module.is_null() {
        return api;
    }
    unsafe {
        api.GetFileVersionInfoA = resolve(module, b"GetFileVersionInfoA\0");
        api.GetFileVersionInfoW = resolve(module, b"GetFileVersionInfoW\0");
        api.GetFileVersionInfoByHandle = resolve(module, b"GetFileVersionInfoByHandle\0");
        api.GetFileVersionInfoExW = resolve(module, b"GetFileVersionInfoExW\0");
        api.GetFileVersionInfoExA = resolve(module, b"GetFileVersionInfoExA\0");
        api.GetFileVersionInfoSizeA = resolve(module, b"GetFileVersionInfoSizeA\0");
        api.GetFileVersionInfoSizeW = resolve(module, b"GetFileVersionInfoSizeW\0");
        api.GetFileVersionInfoSizeExA = resolve(module, b"GetFileVersionInfoSizeExA\0");
        api.GetFileVersionInfoSizeExW = resolve(module, b"GetFileVersionInfoSizeExW\0");
        api.VerFindFileA = resolve(module, b"VerFindFileA\0");
        api.VerFindFileW = resolve(module, b"VerFindFileW\0");
        api.VerInstallFileA = resolve(module, b"VerInstallFileA\0");
        api.VerInstallFileW = resolve(module, b"VerInstallFileW\0");
        api.VerLanguageNameA = resolve(module, b"VerLanguageNameA\0");
        api.VerLanguageNameW = resolve(module, b"VerLanguageNameW\0");
        api.VerQueryValueA = resolve(module, b"VerQueryValueA\0");
        api.VerQueryValueW = resolve(module, b"VerQueryValueW\0");
    }
    api
}

/// Generate one `#[no_mangle]` forwarding wrapper.
macro_rules! forward {
    ($name:ident ($($arg:ident: $ty:ty),* $(,)?) -> $ret:ty, $fail:expr) => {
        #[no_mangle]
        pub extern "system" fn $name($($arg: $ty),*) -> $ret {
            match api().$name {
                Some(real) => unsafe { real($($arg),*) },
                None => {
                    unsafe { SetLastError(ERROR_PROC_NOT_FOUND) };
                    $fail
                }
            }
        }
    };
}

forward!(
    GetFileVersionInfoA(name: PCSTR, handle: u32, len: u32, data: *mut c_void) -> BOOL,
    0
);
forward!(
    GetFileVersionInfoW(name: PCWSTR, handle: u32, len: u32, data: *mut c_void) -> BOOL,
    0
);
forward!(
    GetFileVersionInfoByHandle(
        flags: u32,
        file: HANDLE,
        data: *mut *mut c_void,
        len: *mut u32,
    ) -> BOOL,
    0
);
forward!(
    GetFileVersionInfoExA(
        flags: u32,
        name: PCSTR,
        handle: u32,
        len: u32,
        data: *mut c_void,
    ) -> BOOL,
    0
);
forward!(
    GetFileVersionInfoExW(
        flags: u32,
        name: PCWSTR,
        handle: u32,
        len: u32,
        data: *mut c_void,
    ) -> BOOL,
    0
);
forward!(
    GetFileVersionInfoSizeA(name: PCSTR, handle: *mut u32) -> u32,
    0
);
forward!(
    GetFileVersionInfoSizeW(name: PCWSTR, handle: *mut u32) -> u32,
    0
);
forward!(
    GetFileVersionInfoSizeExA(flags: u32, name: PCSTR, handle: *mut u32) -> u32,
    0
);
forward!(
    GetFileVersionInfoSizeExW(flags: u32, name: PCWSTR, handle: *mut u32) -> u32,
    0
);
forward!(
    VerFindFileA(
        flags: u32,
        file: PCSTR,
        windir: PCSTR,
        appdir: PCSTR,
        curdir: PSTR,
        curdir_len: *mut u32,
        destdir: PSTR,
        destdir_len: *mut u32,
    ) -> u32,
    0
);
forward!(
    VerFindFileW(
        flags: u32,
        file: PCWSTR,
        windir: PCWSTR,
        appdir: PCWSTR,
        curdir: PWSTR,
        curdir_len: *mut u32,
        destdir: PWSTR,
        destdir_len: *mut u32,
    ) -> u32,
    0
);
forward!(
    VerInstallFileA(
        flags: u32,
        src: PCSTR,
        dest: PCSTR,
        srcdir: PCSTR,
        destdir: PCSTR,
        curdir: PCSTR,
        tmpfile: PSTR,
        tmpfile_len: *mut u32,
    ) -> u32,
    0
);
forward!(
    VerInstallFileW(
        flags: u32,
        src: PCWSTR,
        dest: PCWSTR,
        srcdir: PCWSTR,
        destdir: PCWSTR,
        curdir: PCWSTR,
        tmpfile: PWSTR,
        tmpfile_len: *mut u32,
    ) -> u32,
    0
);
forward!(
    VerLanguageNameA(lang: u32, buffer: PSTR, len: u32) -> u32,
    0
);
forward!(
    VerLanguageNameW(lang: u32, buffer: PWSTR, len: u32) -> u32,
    0
);
forward!(
    VerQueryValueA(
        block: *const c_void,
        sub: PCSTR,
        buffer: *mut *mut c_void,
        len: *mut u32,
    ) -> BOOL,
    0
);
forward!(
    VerQueryValueW(
        block: *const c_void,
        sub: PCWSTR,
        buffer: *mut *mut c_void,
        len: *mut u32,
    ) -> BOOL,
    0
);

/// Full path of a loaded module, or of the host executable for a null handle.
fn module_path(module: HMODULE) -> Option<PathBuf> {
    pndm_common::module_path(module)
}

fn wide_path(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

fn log_report(loader_dir: &Path, report: &crate::apply::BootReport) {
    if report.actions.is_empty() {
        return;
    }
    let dir = loader_dir;
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("update/shim.log"))
    else {
        return;
    };
    for action in &report.actions {
        let _ = writeln!(file, "update: {action}");
    }
}

/// Worker thread: apply a staged update, then load `PandemoniumLoader.dll`
/// from our own folder.
///
/// Missing DLL, missing folder, a failed update or the `.disabled` marker all
/// mean "the game starts normally"; none of them block the process.
fn load_runtime(instance: HMODULE) {
    let Some(own_path) = module_path(instance) else {
        return;
    };
    let Some(folder) = own_path.parent() else {
        return;
    };

    // Both operations are on the worker thread, before the runtime is mapped.
    // The loader dir comes from this shim's own module path, exactly like the
    // runtime resolves it from PandemoniumLoader.dll.
    let game_root = crate::apply::game_root_from_dll(&own_path);
    let loader_dir = crate::apply::loader_dir_from_module(&own_path);
    let report = crate::apply::prepare_at(&game_root, &loader_dir);
    log_report(&loader_dir, &report);

    if folder.join("PandemoniumLoader.disabled").exists() {
        return;
    }
    let runtime = folder.join("PandemoniumLoader.dll");
    if !runtime.is_file() {
        return;
    }
    let path = wide_path(&runtime);
    unsafe { LoadLibraryW(path.as_ptr()) };
}

unsafe extern "system" fn worker_main(parameter: *mut c_void) -> u32 {
    if parameter.is_null() {
        return 0;
    }
    // `prepare` performs file I/O and update bookkeeping; isolate any panic so
    // it cannot unwind through the Windows thread entry point and abort the
    // game.
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        load_runtime(parameter as HMODULE);
    }));
    0
}

extern "system" fn dll_main(instance: HMODULE, reason: u32, _reserved: *mut c_void) -> BOOL {
    if reason == DLL_PROCESS_ATTACH {
        // Loader lock: only cheap, non-blocking setup here.
        unsafe {
            DisableThreadLibraryCalls(instance);
            let _ = CreateThread(
                std::ptr::null(),
                0,
                Some(worker_main),
                instance,
                0,
                std::ptr::null_mut(),
            );
        }
    }
    1
}

// The CRT calls `DllMain` by name, but the real `version.dll` does not export
// it. Defining the entry symbol in assembly keeps it out of the cdylib export
// table (rustc exports every `#[no_mangle]` Rust symbol), so the DLL exposes
// exactly the 17 version.dll functions.
std::arch::global_asm!(
    ".globl DllMain",
    ".def DllMain; .scl 2; .type 32; .endef",
    ".section .text",
    "DllMain:",
    "jmp {handler}",
    handler = sym dll_main,
);
