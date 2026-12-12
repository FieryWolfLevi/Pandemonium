//! Read the loader's shared Lua sources on the existing bootstrap worker.
//! The game thread still owns compilation, execution and all engine state.
use mlua::{Function, Lua, Table};
use std::collections::HashMap;
use std::io::Read;
use std::path::Path;

#[derive(Default)]
pub struct Sources(HashMap<String, (String, String)>);

impl Sources {
    pub fn read(root: &Path) -> Self {
        let mut files = HashMap::new();
        let mut left = 4 * 1024 * 1024;
        for group in ["core", "api", "ui"] {
            let Ok(entries) = std::fs::read_dir(root.join(group)) else {
                continue;
            };
            for entry in entries.take(256).flatten() {
                let path = entry.path();
                if path.extension().and_then(|s| s.to_str()) != Some("lua")
                    || !entry.file_type().is_ok_and(|t| t.is_file())
                {
                    continue;
                }
                let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                    continue;
                };
                if !stem.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
                    continue;
                }
                let Ok(file) = std::fs::File::open(&path) else {
                    continue;
                };
                let limit = left.min(512 * 1024);
                let mut text = String::new();
                if file.take(limit + 1).read_to_string(&mut text).is_err()
                    || text.len() as u64 > limit
                    || text.starts_with(['#', '\u{feff}'])
                {
                    continue;
                }
                left -= text.len() as u64;
                files.insert(
                    format!("{group}.{stem}"),
                    (super::path_for_lua(&path), text),
                );
                if left == 0 {
                    return Self(files);
                }
            }
        }
        Self(files)
    }

    pub fn count(&self) -> usize {
        self.0.len()
    }

    pub(super) fn during<T>(self, lua: &Lua, run: impl FnOnce() -> T) -> mlua::Result<T> {
        if self.0.is_empty() {
            return Ok(run());
        }
        let package: Table = lua.globals().get("package")?;
        let path: String = package.get("path")?;
        let searchers: Table = package.get("searchers")?;
        // Keep package.preload first. Fall through to the normal file searcher
        // for missing sources, changed search paths and subsequent reloads.
        lua.scope(|scope| {
            let search = scope.create_function_mut(|lua, key: String| {
                let current: mlua::LuaString = package.get("path")?;
                if current.as_bytes() != path.as_bytes() {
                    return Ok((None, None));
                }
                let Some((filename, text)) = self.0.get(&key) else {
                    return Ok((None, None));
                };
                let chunk = lua
                    .load(text)
                    .set_name(format!("@{filename}"))
                    .into_function()?;
                Ok((Some(chunk), Some(filename.clone())))
            })?;
            searchers.raw_insert(2, search.clone())?;
            let result = run();
            for index in 1..=searchers.raw_len() {
                if searchers
                    .raw_get::<Function>(index)
                    .is_ok_and(|f| f == search)
                {
                    searchers.raw_remove(index)?;
                    break;
                }
            }
            Ok(result)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn temporary_sources_respect_preload_and_cleanup() {
        let lua = Lua::new();
        let sources = Sources(HashMap::from([
            (
                "core.sample".into(),
                ("Scripts/core/sample.lua".into(), "return 42".into()),
            ),
            (
                "core.other".into(),
                ("unused".into(), "error('shadowed')".into()),
            ),
        ]));
        lua.load("package.preload['core.other'] = function() return 7 end")
            .exec()
            .unwrap();
        let n: usize = lua.load("return #package.searchers").eval().unwrap();
        sources
            .during(&lua, || {
                lua.load(
                    r#"
            local v, path = require('core.sample')
            assert(v == 42 and path == 'Scripts/core/sample.lua')
            assert(require('core.other') == 7)
            package.loaded['core.sample'] = nil
            package.path = ''
            assert(not pcall(require, 'core.sample'))
        "#,
                )
                .exec()
            })
            .unwrap()
            .unwrap();
        assert_eq!(
            lua.load("return #package.searchers")
                .eval::<usize>()
                .unwrap(),
            n
        );
    }

    #[test]
    fn reads_only_loader_modules() {
        let root =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../loader/PandemoniumLoader/Scripts");
        let files = Sources::read(&root);
        assert!(files.0.contains_key("core.registry"));
        assert!(!files.0.contains_key("main"));
        assert!(!files.0.contains_key("ui.badge"));
    }
}
