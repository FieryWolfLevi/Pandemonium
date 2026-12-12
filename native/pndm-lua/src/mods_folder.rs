//! The menu can open only the Mods directory selected at loader startup.
use std::path::{Path, PathBuf};

pub(crate) fn bind(
    lua: &mlua::Lua,
    directory: PathBuf,
    open: fn(&Path) -> Result<(), String>,
) -> mlua::Result<mlua::Function<'_>> {
    lua.create_function(move |_, (): ()| {
        let result = if directory.is_absolute() && directory.is_dir() {
            open(&directory)
        } else {
            Err("Mods folder is missing or inaccessible".to_owned())
        };
        Ok(match result {
            Ok(()) => (Some(true), None),
            Err(error) => (None, Some(error)),
        })
    })
}

#[cfg(windows)]
pub(crate) fn open(path: &Path) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use std::ptr::null;
    #[link(name = "shell32")]
    extern "system" {
        fn ShellExecuteW(
            hwnd: isize,
            verb: *const u16,
            file: *const u16,
            parameters: *const u16,
            directory: *const u16,
            show: i32,
        ) -> isize;
    }
    let file: Vec<_> = path.as_os_str().encode_wide().chain([0]).collect();
    let verb: Vec<_> = "open\0".encode_utf16().collect();
    // Both strings are NUL-terminated and live through the synchronous call.
    // No command line or executable path is supplied by Lua.
    let result = unsafe { ShellExecuteW(0, verb.as_ptr(), file.as_ptr(), null(), null(), 1) };
    if result > 32 {
        Ok(())
    } else {
        Err(format!("Could not open Mods folder (shell code {result})"))
    }
}

#[cfg(not(windows))]
pub(crate) fn open(_: &Path) -> Result<(), String> {
    Err("Opening the Mods folder requires Windows or Proton".to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    type Response = (Option<bool>, Option<String>);

    #[test]
    fn ignores_lua_path_arguments_and_returns_shell_errors() {
        let lua = mlua::Lua::new();
        let folder = std::env::temp_dir();
        let callback = bind(&lua, folder.clone(), |path| {
            assert_eq!(path, std::env::temp_dir());
            Ok(())
        })
        .unwrap();
        assert_eq!(
            callback.call::<_, Response>("another-folder").unwrap(),
            (Some(true), None)
        );
        let failure = bind(&lua, folder, |_| Err("denied".into())).unwrap();
        assert_eq!(
            failure.call::<_, Response>(()).unwrap(),
            (None, Some("denied".into()))
        );
    }

    #[test]
    fn invalid_directories_never_reach_shell() {
        let lua = mlua::Lua::new();
        for path in [PathBuf::from("."), std::env::current_exe().unwrap()] {
            let callback = bind(&lua, path, |_| panic!("unexpected shell request")).unwrap();
            let (success, reason): Response = callback.call(()).unwrap();
            assert!(success.is_none() && reason.is_some());
        }
    }
}
