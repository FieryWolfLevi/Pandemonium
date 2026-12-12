//! Development-only file snapshots. No engine state is changed here.
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::time::UNIX_EPOCH;

const MAX_DEPTH: usize = 16;
const MAX_ENTRIES: usize = 10_000;

/// Snapshot the configured entry script and JSON data, without following
/// symlinks. `config.json` and `data.json` are loader-managed persistent state;
/// changes to those files must not trigger a reload loop.
pub fn snapshot(root: &Path, script: &str) -> Result<BTreeMap<String, String>, String> {
    let mut files = BTreeMap::new();
    let mut entries = 0;
    visit(root, root, script, 0, &mut entries, &mut files)?;
    Ok(files)
}

fn visit(
    root: &Path,
    dir: &Path,
    script: &str,
    depth: usize,
    entries: &mut usize,
    files: &mut BTreeMap<String, String>,
) -> Result<(), String> {
    if depth > MAX_DEPTH {
        return Err("hot reload directory depth exceeded".into());
    }
    let iter = fs::read_dir(dir).map_err(|e| format!("cannot list {}: {e}", dir.display()))?;
    for item in iter {
        let item = item.map_err(|e| format!("cannot read directory entry: {e}"))?;
        *entries += 1;
        if *entries > MAX_ENTRIES {
            return Err("hot reload entry limit exceeded".into());
        }
        let file_type = item
            .file_type()
            .map_err(|e| format!("cannot inspect entry: {e}"))?;
        if file_type.is_symlink() {
            continue;
        }
        let path = item.path();
        if file_type.is_dir() {
            visit(root, &path, script, depth + 1, entries, files)?;
            continue;
        }
        if !file_type.is_file() {
            continue;
        }
        let relative = path.strip_prefix(root).map_err(|e| e.to_string())?;
        let Some(relative) = relative.to_str() else {
            return Err("non-UTF-8 path in mod folder".into());
        };
        let relative = relative.replace('\\', "/");
        if relative == "data.json" || relative == "config.json" {
            continue;
        }
        if relative != script.replace('\\', "/")
            && !relative.to_ascii_lowercase().ends_with(".json")
        {
            continue;
        }
        let meta = item
            .metadata()
            .map_err(|e| format!("cannot stat {relative}: {e}"))?;
        let modified = meta
            .modified()
            .map_err(|e| format!("cannot read mtime of {relative}: {e}"))?
            .duration_since(UNIX_EPOCH)
            .map_err(|e| format!("invalid mtime of {relative}: {e}"))?;
        files.insert(
            relative,
            format!(
                "{}:{}:{}",
                modified.as_secs(),
                modified.subsec_nanos(),
                meta.len()
            ),
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn includes_new_and_nested_json_but_excludes_saved_state() {
        let root = std::env::temp_dir().join(format!(
            "pndm-watch-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(root.join("nested")).unwrap();
        for path in [
            "main.lua",
            "config.json",
            "data.json",
            "mod.json",
            "nested/items.json",
            "nested/other.lua",
        ] {
            fs::write(root.join(path), "test").unwrap();
        }
        let first = snapshot(&root, "main.lua").unwrap();
        assert_eq!(
            first.keys().map(String::as_str).collect::<Vec<_>>(),
            ["main.lua", "mod.json", "nested/items.json"]
        );
        fs::write(root.join("data.json"), "changed state").unwrap();
        assert_eq!(snapshot(&root, "main.lua").unwrap(), first);
        fs::write(root.join("nested/new.json"), "new").unwrap();
        let with_new = snapshot(&root, "main.lua").unwrap();
        assert!(with_new.contains_key("nested/new.json"));
        fs::remove_file(root.join("nested/items.json")).unwrap();
        assert_ne!(snapshot(&root, "main.lua").unwrap(), with_new);
        fs::remove_dir_all(&root).unwrap();
        assert!(snapshot(&root, "main.lua").is_err());
    }
}
