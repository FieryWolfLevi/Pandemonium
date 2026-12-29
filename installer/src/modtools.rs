//! Mod-authoring commands shipped inside the installer: `pndm validate` and
//! `pndm pack`.
//!
//! The checks here mirror `loader/PandemoniumLoader/Scripts/core/manifest.lua`
//! and `api/mod.schema.json`. Keeping them in the same binary means mod authors
//! do not need a second tool to build a release.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

use crate::discovery;
use crate::error::{Context, Error, Result};
use crate::overlays;
use crate::release::sha256_hex;

pub fn usage() -> &'static str {
    "pndm - Pandemonium mod authoring tools

USAGE:
    PandemoniumInstaller pndm validate <dir>
    PandemoniumInstaller pndm pack <dir> [--out DIR]
    PandemoniumInstaller pndm overlays build [--game DIR] [--force]
    PandemoniumInstaller pndm overlays status [--game DIR]

COMMANDS:
    validate  Check mod.json against the mod schema and the loader's rules
    pack      Build <id>-<version>.zip plus SHA256SUMS
    overlays  Pre-composite enabled video overlays against the game pak cache

The same commands also work when the binary is named `pndm`."
}

pub fn run(args: &[String]) -> Result<()> {
    let Some(command) = args.first() else {
        println!("{}", usage());
        return Ok(());
    };
    match command.as_str() {
        "validate" => cmd_validate(&args[1..]),
        "pack" => cmd_pack(&args[1..]),
        "overlays" => cmd_overlays(&args[1..]),
        "help" | "-h" | "--help" => {
            println!("{}", usage());
            Ok(())
        }
        other => Err(Error::new(format!(
            "unknown pndm command: {other}\n\n{}",
            usage()
        ))),
    }
}

fn resolve_game_dir(explicit: Option<PathBuf>) -> Result<PathBuf> {
    if let Some(dir) = explicit {
        return Ok(dir);
    }
    let found = discovery::discover();
    found
        .games
        .first()
        .map(|inst| inst.root.clone())
        .ok_or_else(|| {
            Error::new(
                "could not auto-detect PUKEY GODDESS SHOT TRICK install; pass --game <dir>",
            )
        })
}

fn cmd_overlays(args: &[String]) -> Result<()> {
    let Some(sub) = args.first() else {
        return Err(Error::new(format!(
            "pndm overlays needs a subcommand (build or status)\n\n{}",
            usage()
        )));
    };
    match sub.as_str() {
        "build" => {
            let mut game_dir: Option<PathBuf> = None;
            let mut force = false;
            let mut iter = args[1..].iter();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--game" | "--game-dir" => {
                        game_dir = Some(PathBuf::from(
                            iter.next()
                                .ok_or_else(|| Error::new("--game needs a directory"))?,
                        ));
                    }
                    "--force" => force = true,
                    "--help" | "-h" => {
                        println!("{}", usage());
                        return Ok(());
                    }
                    other => {
                        return Err(Error::new(format!(
                            "unknown option for pndm overlays build: {other}"
                        )));
                    }
                }
            }
            let game = resolve_game_dir(game_dir)?;
            let summary = overlays::build_overlays(&game, force)?;
            for warning in &summary.warnings {
                eprintln!("warning: {warning}");
            }
            println!(
                "Overlays cache ready at {}: {} matched, {} built, {} cached, {} pruned",
                summary.cache_dir.display(),
                summary.matched,
                summary.built,
                summary.cached,
                summary.pruned
            );
            Ok(())
        }
        "status" => {
            let mut game_dir: Option<PathBuf> = None;
            let mut iter = args[1..].iter();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--game" | "--game-dir" => {
                        game_dir = Some(PathBuf::from(
                            iter.next()
                                .ok_or_else(|| Error::new("--game needs a directory"))?,
                        ));
                    }
                    "--help" | "-h" => {
                        println!("{}", usage());
                        return Ok(());
                    }
                    other => {
                        return Err(Error::new(format!(
                            "unknown option for pndm overlays status: {other}"
                        )));
                    }
                }
            }
            let game = resolve_game_dir(game_dir)?;
            let summary = overlays::status_overlays(&game)?;
            for warning in &summary.warnings {
                eprintln!("warning: {warning}");
            }
            println!(
                "Overlays cache {}: {} matched, {} cached, {} pending",
                summary.cache_dir.display(),
                summary.matched,
                summary.cached,
                summary.pending
            );
            Ok(())
        }
        "help" | "-h" | "--help" => {
            println!("{}", usage());
            Ok(())
        }
        other => Err(Error::new(format!(
            "unknown pndm overlays subcommand: {other}\n\n{}",
            usage()
        ))),
    }
}

fn cmd_validate(args: &[String]) -> Result<()> {
    let mut path: Option<PathBuf> = None;
    for arg in args {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{}", usage());
                return Ok(());
            }
            other if other.starts_with('-') => {
                return Err(Error::new(format!(
                    "unknown option for pndm validate: {other}"
                )));
            }
            other => {
                if path.is_some() {
                    return Err(Error::new("pndm validate takes exactly one folder"));
                }
                path = Some(PathBuf::from(other));
            }
        }
    }
    let path = path.ok_or_else(|| Error::new("pndm validate needs a mod folder"))?;
    let (id, version) = validate_dir(&path)?;
    println!("OK {} (id {}, version {})", path.display(), id, version);
    Ok(())
}

fn cmd_pack(args: &[String]) -> Result<()> {
    let mut path: Option<PathBuf> = None;
    let mut out_dir: Option<PathBuf> = None;
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--out" | "-o" => {
                out_dir = Some(PathBuf::from(
                    args.next()
                        .ok_or_else(|| Error::new("--out needs a directory"))?,
                ));
            }
            "--help" | "-h" => {
                println!("{}", usage());
                return Ok(());
            }
            other if other.starts_with('-') => {
                return Err(Error::new(format!("unknown option for pndm pack: {other}")));
            }
            other => {
                if path.is_some() {
                    return Err(Error::new("pndm pack takes exactly one folder"));
                }
                path = Some(PathBuf::from(other));
            }
        }
    }
    let path = path.ok_or_else(|| Error::new("pndm pack needs a mod folder"))?;
    let (zip_path, sums_path, files) = pack(&path, out_dir.as_deref())?;
    println!(
        "Packed {} file(s) into {}",
        files,
        zip_path.display()
    );
    println!("Checksums: {}", sums_path.display());
    Ok(())
}

fn validate_dir(dir: &Path) -> Result<(String, String)> {
    if !dir.is_dir() {
        return Err(Error::new(format!("{} is not a folder", dir.display())));
    }
    let manifest_path = dir.join("mod.json");
    let text = fs::read_to_string(&manifest_path)
        .context(|| format!("Could not read {}", manifest_path.display()))?;
    // The loader's JSON decoder accepts one leading UTF-8 BOM.
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let value: Value = serde_json::from_str(text)
        .context(|| format!("{} is not valid JSON", manifest_path.display()))?;
    let folder = dir
        .canonicalize()
        .ok()
        .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
        .or_else(|| dir.file_name().map(|n| n.to_string_lossy().into_owned()));
    validate_manifest(&value, folder.as_deref())
}

fn pack(dir: &Path, out_dir: Option<&Path>) -> Result<(PathBuf, PathBuf, usize)> {
    let root = dir
        .canonicalize()
        .context(|| format!("Could not open {}", dir.display()))?;
    let (id, version) = validate_dir(&root)?;
    let out_dir = out_dir
        .map(Path::to_path_buf)
        .unwrap_or(std::env::current_dir().context(|| "Could not read the current directory".to_owned())?);
    fs::create_dir_all(&out_dir)
        .context(|| format!("Could not create {}", out_dir.display()))?;
    let zip_name = format!("{id}-{version}.zip");
    let zip_path = out_dir.join(&zip_name);
    let sums_path = out_dir.join("SHA256SUMS");

    let mut skip = BTreeSet::new();
    if let Ok(out_canon) = out_dir.canonicalize() {
        if let Ok(relative) = out_canon.strip_prefix(&root) {
            let prefix = relative.to_string_lossy().replace('\\', "/");
            let inside = |name: &str| {
                if prefix.is_empty() {
                    name.to_owned()
                } else {
                    format!("{prefix}/{name}")
                }
            };
            skip.insert(inside("SHA256SUMS"));
            skip.insert(inside(&zip_name));
        }
    }

    let ignore = Ignore::load(&root)?;
    let mut files = BTreeMap::new();
    collect_files(&root, &root, &skip, &ignore, &mut files)?;
    if files.is_empty() {
        return Err(Error::new("the mod folder contains no files"));
    }

    let zip = make_zip(&files)?;
    fs::write(&zip_path, &zip).context(|| format!("Could not write {}", zip_path.display()))?;
    let sums = format!("{}  {}\n", sha256_hex(&zip), zip_name);
    fs::write(&sums_path, sums.as_bytes())
        .context(|| format!("Could not write {}", sums_path.display()))?;
    Ok((zip_path, sums_path, files.len()))
}

#[derive(Debug, Default)]
struct Ignore {
    patterns: Vec<String>,
}

impl Ignore {
    fn load(root: &Path) -> Result<Self> {
        let path = root.join(".pndmignore");
        let text = match fs::read_to_string(&path) {
            Ok(text) => text,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(err) => {
                return Err(Error::new(format!(
                    "Could not read {}: {err}",
                    path.display()
                )));
            }
        };
        let patterns = text
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
            .map(|line| line.replace('\\', "/"))
            .collect();
        Ok(Self { patterns })
    }

    fn matches(&self, relative: &str, is_dir: bool) -> bool {
        let relative = relative.trim_start_matches("./");
        let mut probes = vec![relative.to_owned()];
        if is_dir {
            probes.push(format!("{relative}/"));
        }
        for pattern in &self.patterns {
            let anchored = pattern.starts_with('/');
            let mut pattern = pattern.as_str();
            if anchored {
                pattern = &pattern[1..];
            }
            let dir_only = pattern.ends_with('/');
            pattern = pattern.trim_end_matches('/');
            if pattern.is_empty() {
                continue;
            }

            if anchored || pattern.contains('/') {
                if probes
                    .iter()
                    .any(|probe| glob_match(pattern.as_bytes(), probe.as_bytes()))
                {
                    return true;
                }
            } else {
                // A pattern without a slash matches a name at any depth, like
                // a .gitignore entry.
                for candidate in probes.iter() {
                    if candidate
                        .split('/')
                        .any(|part| glob_match(pattern.as_bytes(), part.as_bytes()))
                    {
                        return true;
                    }
                }
            }
            if dir_only && relative == pattern {
                return true;
            }
        }
        false
    }
}

fn glob_match(pattern: &[u8], text: &[u8]) -> bool {
    if pattern.is_empty() {
        return text.is_empty();
    }
    match pattern[0] {
        b'*' => {
            if pattern.get(1) == Some(&b'*') {
                let mut rest = 2;
                while pattern.get(rest) == Some(&b'*') {
                    rest += 1;
                }
                if rest == pattern.len() {
                    return true;
                }
                for index in 0..=text.len() {
                    if glob_match(&pattern[rest..], &text[index..]) {
                        return true;
                    }
                }
                false
            } else {
                for index in 0..=text.len() {
                    if index > 0 && text[index - 1] == b'/' {
                        break;
                    }
                    if glob_match(&pattern[1..], &text[index..]) {
                        return true;
                    }
                }
                false
            }
        }
        b'?' => {
            !text.is_empty()
                && text[0] != b'/'
                && glob_match(&pattern[1..], &text[1..])
        }
        byte => !text.is_empty() && text[0] == byte && glob_match(&pattern[1..], &text[1..]),
    }
}

fn is_pack_output(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower == "sha256sums" || lower.ends_with(".zip")
}

fn collect_files(
    root: &Path,
    dir: &Path,
    skip: &BTreeSet<String>,
    ignore: &Ignore,
    out: &mut BTreeMap<String, PathBuf>,
) -> Result<()> {
    let mut entries: Vec<_> = fs::read_dir(dir)
        .context(|| format!("Could not read {}", dir.display()))?
        .collect::<std::io::Result<Vec<_>>>()
        .context(|| format!("Could not read {}", dir.display()))?;
    entries.sort_by_key(|entry| entry.file_name());

    for entry in entries {
        let path = entry.path();
        let file_name = entry.file_name();
        let name = file_name.to_string_lossy();
        // Dotfiles and dot-directories are never part of a packed mod.
        if name.starts_with('.') {
            continue;
        }
        if is_pack_output(&name) {
            continue;
        }

        let relative = path
            .strip_prefix(root)
            .map_err(|_| Error::new(format!("{} is outside the mod folder", path.display())))?;
        let relative = relative.to_string_lossy().replace('\\', "/");

        let metadata = fs::symlink_metadata(&path)
            .context(|| format!("Could not inspect {}", path.display()))?;
        if metadata.file_type().is_symlink() {
            let target = fs::canonicalize(&path)
                .context(|| format!("Could not resolve {}", path.display()))?;
            if !target.starts_with(root) {
                return Err(Error::new(format!(
                    "Refusing to pack {}: it points outside {}",
                    path.display(),
                    root.display()
                )));
            }
            if target.is_dir() {
                return Err(Error::new(format!(
                    "Refusing to pack {}: symlinked folders are not supported",
                    path.display()
                )));
            }
            if ignore.matches(&relative, false) {
                continue;
            }
        } else if metadata.is_dir() {
            if ignore.matches(&relative, true) {
                continue;
            }
            collect_files(root, &path, skip, ignore, out)?;
            continue;
        } else if !metadata.is_file() {
            continue;
        }

        let canonical = fs::canonicalize(&path)
            .context(|| format!("Could not resolve {}", path.display()))?;
        if !canonical.starts_with(root) {
            return Err(Error::new(format!(
                "Refusing to pack {}: it is outside {}",
                path.display(),
                root.display()
            )));
        }
        if skip.contains(&relative) || ignore.matches(&relative, false) {
            continue;
        }
        out.insert(relative, canonical);
    }
    Ok(())
}

fn make_zip(files: &BTreeMap<String, PathBuf>) -> Result<Vec<u8>> {
    if files.len() > u16::MAX as usize {
        return Err(Error::new("too many files for a zip archive"));
    }
    let mut out = Vec::new();
    let mut central = Vec::new();

    for (name, path) in files {
        let data = fs::read(path).context(|| format!("Could not read {}", path.display()))?;
        let name = name.as_bytes();
        if name.len() > u16::MAX as usize {
            return Err(Error::new("a file name in the mod is too long"));
        }
        if data.len() > u32::MAX as usize {
            return Err(Error::new(format!(
                "{} is larger than 4 GiB",
                path.display()
            )));
        }
        let offset = out.len();
        if offset > u32::MAX as usize {
            return Err(Error::new("the packed mod is larger than 4 GiB"));
        }
        let crc = crc32(&data);
        let size = data.len() as u32;
        let name_len = name.len() as u16;

        // Local file header. Method 0 (stored) keeps this tool dependency-free.
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 names
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&33u16.to_le_bytes()); // 1980-01-01
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name);
        out.extend_from_slice(&data);

        // Central directory entry.
        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0x0800u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&33u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&name_len.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u32.to_le_bytes());
        central.extend_from_slice(&(offset as u32).to_le_bytes());
        central.extend_from_slice(name);
    }

    let cd_offset = out.len();
    let cd_size = central.len();
    if cd_offset > u32::MAX as usize || cd_size > u32::MAX as usize {
        return Err(Error::new("the packed mod is larger than 4 GiB"));
    }
    out.extend_from_slice(&central);
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(files.len() as u16).to_le_bytes());
    out.extend_from_slice(&(files.len() as u16).to_le_bytes());
    out.extend_from_slice(&(cd_size as u32).to_le_bytes());
    out.extend_from_slice(&(cd_offset as u32).to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    Ok(out)
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xffff_ffffu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xedb8_8320 & mask);
        }
    }
    !crc
}

/// Mirrors the loader JSON decoder: null values inside objects are dropped
/// (so an optional field set to null behaves as absent), while nulls inside
/// arrays remain values and are still type-checked.
fn loader_json_view(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut out = Map::new();
            for (key, item) in map {
                if !item.is_null() {
                    out.insert(key.clone(), loader_json_view(item));
                }
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|item| {
                    if item.is_null() {
                        Value::Null
                    } else {
                        loader_json_view(item)
                    }
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

fn valid_permission(value: &str) -> bool {
    let bytes = value.as_bytes();
    let Some(first) = bytes.first() else {
        return false;
    };
    first.is_ascii_lowercase()
        && bytes.iter().all(|byte| {
            byte.is_ascii_lowercase()
                || byte.is_ascii_digit()
                || matches!(byte, b'_' | b'.' | b'-')
        })
}

pub(crate) fn validate_manifest(raw: &Value, folder: Option<&str>) -> Result<(String, String)> {
    let normalized = loader_json_view(raw);
    let m = &normalized;
    let obj = m
        .as_object()
        .ok_or_else(|| Error::new("mod.json must contain a JSON object"))?;
    if obj.get("format").and_then(Value::as_f64) != Some(1.0) {
        return Err(Error::new(format!(
            "'format' must be 1 (got {})",
            scalar(obj.get("format"))
        )));
    }
    let id = required_str(obj, "id")?;
    if !valid_id(id) {
        return Err(Error::new(
            "'id' is required and may only contain letters, digits and underscores",
        ));
    }
    if let Some(folder) = folder {
        if id != folder {
            return Err(Error::new(format!(
                "'id' ({id}) must equal the folder name ({folder})"
            )));
        }
    }
    let name = required_str(obj, "name")?;
    if name.is_empty() {
        return Err(Error::new("'name' is required (non-empty text)"));
    }
    let version = required_str(obj, "version")?;
    if version.is_empty() {
        return Err(Error::new(
            "'version' is required (text such as \"1.0.0\")",
        ));
    }
    for key in ["author", "description"] {
        optional_str(obj, key)?;
    }
    for key in ["homepage", "issues"] {
        if let Some(url) = optional_str(obj, key)? {
            if !is_https_url(url) {
                return Err(Error::new(format!("'{key}' must be an https:// URL")));
            }
        }
    }
    if let Some(license) = optional_str(obj, "license")? {
        if license.is_empty() {
            return Err(Error::new("'license' must be text"));
        }
    }
    if let Some(authors) = obj.get("authors") {
        let list = authors
            .as_array()
            .ok_or_else(|| Error::new("'authors' must be an array of names"))?;
        for (index, author) in list.iter().enumerate() {
            match author.as_str() {
                Some(text) if !text.is_empty() => {}
                _ => {
                    return Err(Error::new(format!(
                        "'authors' entry #{} must be non-empty text",
                        index + 1
                    )))
                }
            }
        }
    }
    if let Some(touches_save) = obj.get("touchesSave")
        && !touches_save.is_boolean()
    {
        return Err(Error::new("'touchesSave' must be true or false"));
    }
    if let Some(permissions) = obj.get("permissions") {
        let list = permissions
            .as_array()
            .ok_or_else(|| Error::new("'permissions' must be an array of permission names"))?;
        let mut seen = BTreeSet::new();
        for (index, permission) in list.iter().enumerate() {
            let name = permission
                .as_str()
                .filter(|name| valid_permission(name))
                .ok_or_else(|| {
                    Error::new(format!(
                        "'permissions' entry #{} must be a lowercase name such as \"network\"",
                        index + 1
                    ))
                })?;
            if !seen.insert(name) {
                return Err(Error::new(format!("duplicate permission '{name}'")));
            }
        }
    }
    let _ = effective_api_range_inner(m)?;
    if let Some(game) = obj.get("game") {
        let game = game
            .as_str()
            .ok_or_else(|| Error::new("'game' must be a version such as \"1.0.0\""))?;
        if parse_version(game).is_none() {
            return Err(Error::new("'game' must be a version such as \"1.0.0\""));
        }
    }
    for key in ["lua", "icon"] {
        if let Some(path) = optional_str(obj, key)? {
            if path.is_empty() || bad_path(path) {
                return Err(Error::new(format!(
                    "'{key}' must be a relative file path inside the mod folder"
                )));
            }
        }
    }
    if let Some(paks) = obj.get("paks") {
        if !paks.is_boolean() {
            return Err(Error::new("'paks' must be true or false"));
        }
    }
    if let Some(stage) = obj.get("loadStage")
        && !matches!(stage.as_str(), Some("ready" | "early"))
    {
        return Err(Error::new(
            "'loadStage' must be \"ready\" or \"early\"",
        ));
    }
    if let Some(mode) = obj.get("luaCompat")
        && !matches!(mode.as_str(), Some("extlua-4.0-subset-v1"))
    {
        return Err(Error::new(
            "'luaCompat' must be \"extlua-4.0-subset-v1\"",
        ));
    }
    if let Some(namespace) = obj.get("saveNamespace") {
        let valid = namespace.as_str().is_some_and(|text| {
            !text.is_empty()
                && text.len() <= 64
                && text != "."
                && text != ".."
                && text.bytes().all(|byte| {
                    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-')
                })
        });
        if !valid {
            return Err(Error::new(
                "'saveNamespace' must be 1..64 characters of letters, digits, '_', '-', or '.'",
            ));
        }
    }
    if let Some(dependencies) = obj.get("dependencies") {
        let list = dependencies
            .as_array()
            .ok_or_else(|| Error::new("'dependencies' must be an array of mod ids"))?;
        let mut seen = BTreeSet::new();
        for (index, dependency) in list.iter().enumerate() {
            match dependency.as_str() {
                Some(dep) if valid_id(dep) => {
                    if dep == id {
                        return Err(Error::new("a mod cannot depend on itself"));
                    }
                    if !seen.insert(dep) {
                        return Err(Error::new(format!("duplicate dependency '{dep}'")));
                    }
                }
                _ => {
                    return Err(Error::new(format!(
                        "'dependencies' entry #{} is not a valid mod id",
                        index + 1
                    )))
                }
            }
        }
    }
    if let Some(load_after) = obj.get("loadAfter") {
        let list = load_after
            .as_array()
            .ok_or_else(|| Error::new("'loadAfter' must be an array of mod ids"))?;
        let mut seen = BTreeSet::new();
        for (index, entry) in list.iter().enumerate() {
            match entry.as_str() {
                Some(dep) if valid_id(dep) => {
                    if dep == id {
                        return Err(Error::new("a mod cannot loadAfter itself"));
                    }
                    if !seen.insert(dep) {
                        return Err(Error::new(format!("duplicate loadAfter entry '{dep}'")));
                    }
                }
                _ => {
                    return Err(Error::new(format!(
                        "'loadAfter' entry #{} is not a valid mod id",
                        index + 1
                    )))
                }
            }
        }
    }
    if let Some(native_entry) = obj.get("nativeEntry") {
        validate_native_entry(native_entry)?;
    }
    if let Some(update) = obj.get("update") {
        validate_update(update, id)?;
    }
    if let Some(settings) = obj.get("settings") {
        let list = settings
            .as_array()
            .ok_or_else(|| Error::new("'settings' must be an array"))?;
        let mut seen = BTreeSet::new();
        for (index, setting) in list.iter().enumerate() {
            let key = validate_setting(setting)
                .map_err(|err| Error::new(format!("settings[{}]: {err}", index + 1)))?;
            if !seen.insert(key.clone()) {
                return Err(Error::new(format!("duplicate setting key '{key}'")));
            }
        }
    }
    Ok((id.to_owned(), version.to_owned()))
}

/// Validate and normalize the shared `api` / `apiVersion` manifest alias.
/// `api` and `apiVersion` may both be present only when they agree exactly;
/// the returned range is the effective API range used by validation and inspection.
pub(crate) fn effective_api_range(m: &Value) -> Result<Option<String>> {
    let normalized = loader_json_view(m);
    effective_api_range_inner(&normalized)
}

fn effective_api_range_inner(m: &Value) -> Result<Option<String>> {
    let Some(obj) = m.as_object() else {
        return Ok(None);
    };
    let mut api: Option<&str> = None;
    if let Some(value) = obj.get("api") {
        let text = value
            .as_str()
            .ok_or_else(|| Error::new("'api' must be a version range such as \"^1.0\""))?;
        validate_range(text)
            .map_err(|err| Error::new(format!("'api' is not a valid version range: {err}")))?;
        api = Some(text);
    }
    let mut api_version: Option<&str> = None;
    if let Some(value) = obj.get("apiVersion") {
        let text = value.as_str().ok_or_else(|| {
            Error::new("'apiVersion' must be a version or range such as \"1.0.0\" or \"^1.0\"")
        })?;
        validate_range(text).map_err(|err| {
            Error::new(format!("'apiVersion' is not a valid version or range: {err}"))
        })?;
        api_version = Some(text);
    }
    if let (Some(api), Some(api_version)) = (api, api_version)
        && api != api_version
    {
        return Err(Error::new("'api' and 'apiVersion' cannot disagree"));
    }
    Ok(api.or(api_version).map(ToOwned::to_owned))
}

fn valid_native_rel(value: &str, require_dll_ext: bool) -> Option<String> {
    if value.is_empty() {
        return None;
    }
    if value.starts_with('/')
        || value.starts_with('\\')
        || value.contains(':')
        || value.chars().any(|c| matches!(c, '<' | '>' | '|' | '"' | '?' | '*' | '\0'))
    {
        return None;
    }
    let normalized = value.replace('\\', "/");
    let parts: Vec<&str> = normalized.split('/').collect();
    if parts.is_empty() || parts.iter().any(|p| p.is_empty() || *p == "." || *p == "..") {
        return None;
    }
    if require_dll_ext {
        let last = parts.last()?;
        let ext = last.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase());
        if !matches!(ext.as_deref(), Some("dll" | "asi")) {
            return None;
        }
    }
    Some(parts.join("/"))
}

fn hex64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn validate_native_entry(entry: &Value) -> Result<()> {
    let entry = entry
        .as_object()
        .ok_or_else(|| Error::new("'nativeEntry' must be an object"))?;
    for key in entry.keys() {
        if !matches!(
            key.as_str(),
            "path" | "sha256" | "architecture" | "role" | "settings" | "gameBuildSha256"
        ) {
            return Err(Error::new(format!(
                "unknown 'nativeEntry' field '{key}'"
            )));
        }
    }
    let required = |key: &str| -> Result<&str> {
        entry
            .get(key)
            .and_then(Value::as_str)
            .ok_or_else(|| Error::new(format!("'nativeEntry.{key}' is required text")))
    };
    if valid_native_rel(required("path")?, true).is_none() {
        return Err(Error::new(
            "'nativeEntry.path' must be a relative .dll/.asi file path inside the mod folder",
        ));
    }
    if !hex64(required("sha256")?) {
        return Err(Error::new(
            "'nativeEntry.sha256' must be 64 hex characters",
        ));
    }
    if !matches!(required("architecture")?, "x64" | "x86" | "arm64") {
        return Err(Error::new(
            "'nativeEntry.architecture' must be \"x64\", \"x86\" or \"arm64\"",
        ));
    }
    if !matches!(required("role")?, "standalone" | "proxy") {
        return Err(Error::new(
            "'nativeEntry.role' must be \"standalone\" or \"proxy\"",
        ));
    }
    if let Some(settings) = entry.get("settings") {
        let list = settings
            .as_array()
            .ok_or_else(|| Error::new("'nativeEntry.settings' must be an array"))?;
        if list.len() > 16 {
            return Err(Error::new("'nativeEntry.settings' has too many entries"));
        }
        let mut seen = BTreeSet::new();
        for (index, item) in list.iter().enumerate() {
            let text = item.as_str().ok_or_else(|| {
                Error::new(format!(
                    "'nativeEntry.settings' entry #{} must be a relative path inside the mod folder",
                    index + 1
                ))
            })?;
            let Some(normalized) = valid_native_rel(text, false) else {
                return Err(Error::new(format!(
                    "'nativeEntry.settings' entry #{} must be a relative path inside the mod folder",
                    index + 1
                )));
            };
            if !seen.insert(normalized.to_ascii_lowercase()) {
                return Err(Error::new(format!(
                    "'nativeEntry.settings' has duplicate entry '{normalized}'"
                )));
            }
        }
    }
    if let Some(pin) = entry.get("gameBuildSha256") {
        let text = pin
            .as_str()
            .ok_or_else(|| Error::new("'nativeEntry.gameBuildSha256' must be 64 hex characters"))?;
        if !hex64(text) {
            return Err(Error::new(
                "'nativeEntry.gameBuildSha256' must be 64 hex characters",
            ));
        }
    }
    Ok(())
}

fn validate_update(update: &Value, id: &str) -> Result<()> {
    let update = update
        .as_object()
        .ok_or_else(|| Error::new("'update' must be an object"))?;
    let github = update.get("github");
    let url = update.get("url");
    if github.is_some() == url.is_some() {
        return Err(Error::new(
            "'update' must have either 'github' or 'url' (not both)",
        ));
    }
    for key in update.keys() {
        if key != "github" && key != "asset" && key != "url" {
            return Err(Error::new(format!(
                "unknown 'update' field '{key}'"
            )));
        }
    }
    if let Some(github) = github {
        let github = github
            .as_str()
            .ok_or_else(|| Error::new("'update.github' must look like \"owner/repo\""))?;
        if !is_github_repo(github) {
            return Err(Error::new(
                "'update.github' must look like \"owner/repo\"",
            ));
        }
        if let Some(asset) = update.get("asset") {
            let asset = asset
                .as_str()
                .ok_or_else(|| Error::new(format!(
                    "'update.asset' must be a file-name glob such as \"{id}-*.zip\""
                )))?;
            if asset.is_empty() || asset.contains('/') || asset.contains('\\') || asset.contains("..")
            {
                return Err(Error::new(format!(
                    "'update.asset' must be a file-name glob such as \"{id}-*.zip\""
                )));
            }
        }
    } else if let Some(url) = url {
        let url = url
            .as_str()
            .ok_or_else(|| Error::new("'update.url' must be an https:// URL"))?;
        if !is_https_url(url) {
            return Err(Error::new("'update.url' must be an https:// URL"));
        }
    }
    Ok(())
}

fn validate_setting(setting: &Value) -> Result<String> {
    let setting = setting
        .as_object()
        .ok_or_else(|| Error::new("setting must be an object"))?;
    let key = required_str(setting, "key")?;
    if !valid_id(key) {
        return Err(Error::new(
            "setting 'key' must be a string of letters, digits or underscores",
        ));
    }
    let where_ = format!("setting '{key}': ");
    let kind = required_str(setting, "type")?;
    if !matches!(kind, "bool" | "number" | "choice" | "key" | "string") {
        return Err(Error::new(format!(
            "{where_}'type' must be one of bool, number, choice, key, string"
        )));
    }
    optional_str(setting, "label")?;
    optional_str(setting, "description")?;

    let mut choices: Vec<&str> = Vec::new();
    match kind {
        "number" => {
            let mut min: Option<f64> = None;
            let mut max: Option<f64> = None;
            for field in ["min", "max", "step"] {
                if let Some(value) = setting.get(field) {
                    let number = value
                        .as_f64()
                        .filter(|n| n.is_finite())
                        .ok_or_else(|| Error::new(format!("{where_}'{field}' must be a number")))?;
                    match field {
                        "min" => min = Some(number),
                        "max" => max = Some(number),
                        _ => {
                            if number <= 0.0 {
                                return Err(Error::new(format!(
                                    "{where_}'step' must be greater than 0"
                                )));
                            }
                        }
                    }
                }
            }
            if let (Some(min), Some(max)) = (min, max) {
                if min > max {
                    return Err(Error::new(format!("{where_}'min' is greater than 'max'")));
                }
            }
        }
        "choice" => {
            let list = setting
                .get("choices")
                .and_then(Value::as_array)
                .filter(|list| !list.is_empty())
                .ok_or_else(|| {
                    Error::new(format!("{where_}'choices' must be a non-empty array of strings"))
                })?;
            let mut seen = BTreeSet::new();
            for choice in list {
                let text = choice.as_str().ok_or_else(|| {
                    Error::new(format!("{where_}'choices' must contain only strings"))
                })?;
                if !seen.insert(text) {
                    return Err(Error::new(format!(
                        "{where_}duplicate choice '{text}'"
                    )));
                }
                choices.push(text);
            }
        }
        "string" => {
            if let Some(value) = setting.get("maxLength") {
                let number = value
                    .as_f64()
                    .filter(|n| n.is_finite() && *n >= 1.0)
                    .ok_or_else(|| {
                        Error::new(format!(
                            "{where_}'maxLength' must be a positive number"
                        ))
                    })?;
                let _ = number;
            }
        }
        _ => {}
    }

    let default = setting.get("default");
    match kind {
        "bool" => {
            if let Some(value) = default {
                if !value.is_boolean() {
                    return Err(Error::new(format!(
                        "{where_}invalid 'default': expected true or false"
                    )));
                }
            }
        }
        "number" => {
            if let Some(value) = default {
                if value.as_f64().filter(|n| n.is_finite()).is_none() {
                    return Err(Error::new(format!(
                        "{where_}invalid 'default': expected a number"
                    )));
                }
            }
        }
        "choice" => {
            let first = choices
                .first()
                .ok_or_else(|| Error::new(format!("{where_}'choices' is empty")))?;
            let text = match default {
                Some(value) => value.as_str().ok_or_else(|| {
                    Error::new(format!(
                        "{where_}invalid 'default': expected one of: {}",
                        choices.join(", ")
                    ))
                })?,
                None => first,
            };
            if !choices.contains(&text) {
                return Err(Error::new(format!(
                    "{where_}invalid 'default': '{text}' is not one of: {}",
                    choices.join(", ")
                )));
            }
        }
        "key" => {
            let text = default.and_then(Value::as_str).ok_or_else(|| {
                Error::new(format!(
                    "{where_}'default' is required for key settings"
                ))
            })?;
            if !valid_id(text) {
                return Err(Error::new(format!(
                    "{where_}invalid 'default': unknown key name {text}"
                )));
            }
        }
        "string" => {
            let text = match default {
                Some(value) => value.as_str().ok_or_else(|| {
                    Error::new(format!("{where_}invalid 'default': expected text"))
                })?,
                None => "",
            };
            let max = setting
                .get("maxLength")
                .and_then(Value::as_f64)
                .filter(|n| n.is_finite() && *n >= 1.0)
                .map(|n| n.floor() as usize)
                .unwrap_or(256);
            if text.len() > max {
                return Err(Error::new(format!(
                    "{where_}invalid 'default': text is too long (max {max})"
                )));
            }
        }
        _ => unreachable!(),
    }
    Ok(key.to_owned())
}

fn required_str<'a>(obj: &'a Map<String, Value>, key: &str) -> Result<&'a str> {
    obj.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| Error::new(format!("'{key}' is required")))
}

fn optional_str<'a>(obj: &'a Map<String, Value>, key: &str) -> Result<Option<&'a str>> {
    match obj.get(key) {
        None => Ok(None),
        Some(value) => value
            .as_str()
            .map(Some)
            .ok_or_else(|| Error::new(format!("'{key}' must be text"))),
    }
}

fn scalar(value: Option<&Value>) -> String {
    match value {
        Some(Value::String(text)) => format!("\"{text}\""),
        Some(other) => other.to_string(),
        None => "missing".to_owned(),
    }
}

fn valid_id(value: &str) -> bool {
    !value.is_empty()
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn bad_path(path: &str) -> bool {
    path.starts_with('/')
        || path.starts_with('\\')
        || path.contains("..")
        || (path.len() >= 2
            && path.as_bytes()[0].is_ascii_alphabetic()
            && path.as_bytes()[1] == b':')
        || path
            .chars()
            .any(|c| matches!(c, '<' | '>' | '|' | '"' | '?' | '*'))
}

fn is_https_url(value: &str) -> bool {
    if value.chars().any(char::is_whitespace) {
        return false;
    }
    let Some(rest) = value.strip_prefix("https://") else {
        return false;
    };
    let host = rest
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    !host.is_empty() && !host.contains('@')
}

fn is_github_repo(value: &str) -> bool {
    let mut parts = value.split('/');
    let (Some(owner), Some(repo), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let owner_ok = (1..=39).contains(&owner.len())
        && owner
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric())
        && owner
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-')
        && !owner.ends_with('-');
    let repo_ok = (1..=100).contains(&repo.len())
        && repo
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        && repo != "."
        && repo != "..";
    owner_ok && repo_ok
}

fn parse_version(value: &str) -> Option<(u64, u64, u64, usize)> {
    let value = value.trim();
    let value = value.strip_prefix('v').unwrap_or(value);
    let core = value.split(['-', '+']).next().unwrap_or("");
    if core.is_empty() || core.ends_with('.') || core.contains("..") {
        return None;
    }
    let parts: Vec<&str> = core.split('.').collect();
    if parts.is_empty() || parts.len() > 3 {
        return None;
    }
    let mut numbers = [0u64; 3];
    for (index, part) in parts.iter().enumerate() {
        if part.is_empty() || !part.chars().all(|c| c.is_ascii_digit()) {
            return None;
        }
        numbers[index] = part.parse().ok()?;
    }
    Some((numbers[0], numbers[1], numbers[2], parts.len()))
}

fn validate_range(text: &str) -> std::result::Result<(), String> {
    let text = text.trim();
    if text.is_empty() {
        return Err("empty range".to_owned());
    }
    for token in text.split_whitespace() {
        validate_range_token(token)?;
    }
    Ok(())
}

fn validate_range_token(token: &str) -> std::result::Result<(), String> {
    if matches!(token, "*" | "x" | "X") {
        return Ok(());
    }
    let (op, rest) = if let Some(rest) = token.strip_prefix(">=") {
        (">=", rest)
    } else if let Some(rest) = token.strip_prefix("<=") {
        ("<=", rest)
    } else if let Some(rest) = token.strip_prefix(['>', '<', '^', '~', '=']) {
        (&token[..1], rest)
    } else {
        ("=", token)
    };
    let mut stripped = rest.to_owned();
    let mut wild = false;
    for _ in 0..2 {
        for suffix in [".x", ".X", ".*"] {
            if let Some(prefix) = stripped.strip_suffix(suffix) {
                stripped = prefix.to_owned();
                wild = true;
                break;
            }
        }
    }
    if parse_version(&stripped).is_none() {
        return Err(format!("invalid version '{token}'"));
    }
    if wild && op != "=" {
        return Err(format!(
            "wildcards are only allowed in exact ranges ('{token}')"
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(label: &str) -> PathBuf {
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "pndm-modtools-{label}-{}-{stamp}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn write_mod(root: &Path, extra: &str) {
        let json = format!(
            r#"{{"format":1,"id":"{}","name":"Test Mod","version":"1.2.3","api":"^1.0","game":"1.0.0"{}}}"#,
            root.file_name().unwrap().to_string_lossy(),
            extra
        );
        fs::write(root.join("mod.json"), json).unwrap();
        fs::write(root.join("main.lua"), "Mod.log('hello')\n").unwrap();
    }

    #[test]
    fn validates_update_fields_like_the_loader() {
        let base = temp_dir("validate");
        let root = base.join("A");
        fs::create_dir_all(&root).unwrap();
        write_mod(
            &root,
            r#","homepage":"https://example.com","issues":"https://example.com/i","license":"MIT","authors":["Ada"],"update":{"github":"owner/repo"}"#,
        );
        validate_dir(&root).unwrap();

        let cases = [
            r#","update":{"url":"http://example.com/x.json"}"#,
            r#","update":{"url":"https://example.com/x.json","github":"a/b"}"#,
            r#","update":{"github":"owner"}"#,
            r#","update":{"github":"owner/repo/extra"}"#,
            r#","update":{"github":"a/b","asset":"sub/x.zip"}"#,
            r#","homepage":"http://example.com""#,
            r#","authors":"Ada""#,
        ];
        for extra in cases {
            write_mod(&root, extra);
            assert!(validate_dir(&root).is_err(), "should reject {extra}");
        }
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn settings_are_checked() {
        let base = temp_dir("settings");
        let root = base.join("S");
        fs::create_dir_all(&root).unwrap();
        write_mod(
            &root,
            r#","settings":[{"key":"x","type":"bool","default":true},{"key":"y","type":"choice","default":"a","choices":["a","b"]}]"#,
        );
        validate_dir(&root).unwrap();

        for settings in [
            r#","settings":[{"key":"x","type":"bool","default":true},{"key":"x","type":"bool"}]"#,
            r#","settings":[{"key":"x","type":"zzz"}]"#,
            r#","settings":[{"key":"x","type":"choice","default":"c","choices":["a"]}]"#,
            r#","settings":[{"key":"x","type":"key"}]"#,
        ] {
            write_mod(&root, settings);
            assert!(validate_dir(&root).is_err(), "should reject {settings}");
        }
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn packs_zip_and_sha256sums() {
        let base = temp_dir("pack");
        let root = base.join("MyMod");
        let out = base.join("out");
        fs::create_dir_all(root.join("art")).unwrap();
        write_mod(&root, r#","update":{"github":"owner/repo"}"#);
        fs::write(root.join("art/picture.txt"), b"hello").unwrap();

        let (zip_path, sums_path, count) = pack(&root, Some(&out)).unwrap();
        assert_eq!(count, 3);
        assert_eq!(zip_path.file_name().unwrap(), "MyMod-1.2.3.zip");
        let zip = fs::read(&zip_path).unwrap();
        assert_eq!(&zip[..4], b"PK\x03\x04");
        let text = String::from_utf8_lossy(&zip);
        assert!(text.contains("mod.json"));
        assert!(text.contains("art/picture.txt"));

        let sums = fs::read_to_string(&sums_path).unwrap();
        let expected = sha256_hex(&zip);
        assert!(sums.starts_with(&expected));
        assert!(sums.ends_with("MyMod-1.2.3.zip\n"));
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn pack_skips_dotfiles_zips_and_sha256sums() {
        let base = temp_dir("pack-skip");
        let root = base.join("MyMod");
        let out = base.join("out");
        fs::create_dir_all(root.join(".git")).unwrap();
        fs::create_dir_all(root.join(".github/workflows")).unwrap();
        write_mod(&root, "");
        fs::write(root.join(".hidden"), b"secret").unwrap();
        fs::write(root.join(".git/config"), b"secret").unwrap();
        fs::write(root.join("old.zip"), b"zip").unwrap();
        fs::write(root.join("SHA256SUMS"), b"sums").unwrap();

        let (_, _, count) = pack(&root, Some(&out)).unwrap();
        assert_eq!(count, 2, "only mod.json and main.lua should be packed");
        let zip = String::from_utf8_lossy(&fs::read(out.join("MyMod-1.2.3.zip")).unwrap()).into_owned();
        assert!(!zip.contains(".hidden"));
        assert!(!zip.contains(".git/"));
        assert!(!zip.contains("old.zip"));
        assert!(!zip.contains("SHA256SUMS"));
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn pack_honours_pndmignore_globs() {
        let base = temp_dir("pack-ignore");
        let root = base.join("MyMod");
        let out = base.join("out");
        fs::create_dir_all(root.join("secret/nested")).unwrap();
        fs::create_dir_all(root.join("keep")).unwrap();
        write_mod(&root, "");
        fs::write(root.join(".pndmignore"), b"secret/**\n*.tmp\n# comment\n").unwrap();
        fs::write(root.join("secret/nested/file.txt"), b"secret").unwrap();
        fs::write(root.join("drop.tmp"), b"temp").unwrap();
        fs::write(root.join("keep/file.txt"), b"keep").unwrap();

        let (_, _, count) = pack(&root, Some(&out)).unwrap();
        assert_eq!(count, 3, "mod.json, main.lua and keep/file.txt");
        let zip = String::from_utf8_lossy(&fs::read(out.join("MyMod-1.2.3.zip")).unwrap()).into_owned();
        assert!(!zip.contains("secret/"));
        assert!(!zip.contains("drop.tmp"));
        assert!(zip.contains("keep/file.txt"));
        fs::remove_dir_all(base).ok();
    }

    #[cfg(unix)]
    #[test]
    fn pack_refuses_files_outside_the_mod_dir() {
        let base = temp_dir("escape");
        let root = base.join("MyMod");
        let outside = base.join("secret.txt");
        fs::create_dir_all(&root).unwrap();
        write_mod(&root, "");
        fs::write(&outside, b"secret").unwrap();
        std::os::unix::fs::symlink(&outside, root.join("link.txt")).unwrap();

        let err = pack(&root, Some(&base.join("out"))).unwrap_err();
        assert!(err.to_string().contains("outside"));
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn update_helpers_match_the_manifest_rules() {
        assert!(is_github_repo("owner/repo"));
        assert!(is_github_repo("Owner-1/repo.name"));
        assert!(!is_github_repo("owner"));
        assert!(!is_github_repo("owner/repo/extra"));
        assert!(!is_github_repo("-owner/repo"));
        assert!(!is_github_repo("owner/.."));
        assert!(is_https_url("https://example.com/x.json"));
        assert!(!is_https_url("http://example.com/x.json"));
        assert!(!is_https_url("https:///x"));
        assert!(validate_range("^1.0").is_ok());
        assert!(validate_range(">=1.1 <2").is_ok());
        assert!(validate_range("1.1.x").is_ok());
        assert!(validate_range("^^").is_err());
        assert!(validate_range("").is_err());
    }
    #[test]
    fn api_alias_fields_are_validated_and_conflicts_are_rejected() {
        let base = temp_dir("alias");
        let root = base.join("FieldOnly");
        fs::create_dir_all(&root).unwrap();
        let cases = [
            (
                r#"{"format":1,"id":"FieldOnly","name":"Field Only","version":"1.0.0","apiVersion":"^1.5"}"#,
                true,
                Some("^1.5"),
            ),
            (
                r#"{"format":1,"id":"FieldOnly","name":"Both","version":"1.0.0","api":"^1.4","apiVersion":"^1.4"}"#,
                true,
                Some("^1.4"),
            ),
            (
                r#"{"format":1,"id":"FieldOnly","name":"Conflict","version":"1.0.0","api":"^1.4","apiVersion":"^1.5"}"#,
                false,
                None,
            ),
            (
                r#"{"format":1,"id":"FieldOnly","name":"Bad Alias","version":"1.0.0","apiVersion":"not-a-range"}"#,
                false,
                None,
            ),
            (
                r#"{"format":1,"id":"FieldOnly","name":"Wrong Type","version":"1.0.0","apiVersion":15}"#,
                false,
                None,
            ),
            (
                r#"{"format":1,"id":"FieldOnly","name":"Bad API","version":"1.0.0","api":"not-a-range"}"#,
                false,
                None,
            ),
        ];
        for (json, ok, effective) in cases {
            let value: Value = serde_json::from_str(json).unwrap();
            let result = validate_manifest(&value, Some("FieldOnly"));
            assert_eq!(result.is_ok(), ok, "unexpected result for {json}: {result:?}");
            if ok {
                assert_eq!(
                    effective_api_range(&value).unwrap().as_deref(),
                    effective,
                    "effective range for {json}"
                );
                fs::write(root.join("mod.json"), json).unwrap();
                validate_dir(&root).unwrap_or_else(|err| panic!("{json}: {err}"));
            } else {
                let err = result.unwrap_err().to_string();
                if json.contains("cannot disagree") || json.contains("Conflict") {
                    assert!(err.contains("cannot disagree"), "{json}: {err}");
                }
                if json.contains("not-a-range") && json.contains("apiVersion") {
                    assert!(err.contains("apiVersion"), "{json}: {err}");
                }
            }
        }
        fs::remove_dir_all(base).ok();
    }

    fn manifest_with(id: &str, extra: &str) -> Value {
        serde_json::from_str(&format!(
            r#"{{"format":1,"id":"{id}","name":"Test Mod","version":"1.2.3"{extra}}}"#
        ))
        .unwrap()
    }

    fn manifest_error(id: &str, extra: &str) -> String {
        validate_manifest(&manifest_with(id, extra), Some(id))
            .expect_err(&format!("should reject extra {extra}"))
            .to_string()
    }

    fn assert_rejected(extra: &str, expected: &str) {
        let error = manifest_error("MyMod", extra);
        assert!(
            error.contains(expected),
            "{extra}: expected '{expected}' in '{error}'"
        );
    }

    #[test]
    fn manifest_rejects_duplicate_dependencies() {
        validate_manifest(
            &manifest_with("MyMod", r#","dependencies":["Dep_A","Dep_B"]"#),
            Some("MyMod"),
        )
        .unwrap();
        assert_rejected(r#","dependencies":["B","B"]"#, "duplicate dependency");
        assert_rejected(r#","dependencies":["B","MyMod"]"#, "cannot depend on itself");
        assert_rejected(r#","dependencies":["bad/id"]"#, "not a valid mod id");
        assert_rejected(r#","dependencies":"B""#, "array of mod ids");
        assert_rejected(r#","dependencies":[null]"#, "not a valid mod id");
        validate_manifest(
            &manifest_with("MyMod", r#","dependencies":[]"#),
            Some("MyMod"),
        )
        .unwrap();
    }

    #[test]
    fn manifest_checks_load_after_shape_ids_self_and_duplicates() {
        validate_manifest(
            &manifest_with("MyMod", r#","loadAfter":["Opt_A","Opt_B"]"#),
            Some("MyMod"),
        )
        .unwrap();
        assert_rejected(r#","loadAfter":["B","B"]"#, "duplicate loadAfter");
        assert_rejected(r#","loadAfter":["MyMod"]"#, "loadAfter itself");
        assert_rejected(r#","loadAfter":["bad/id"]"#, "not a valid mod id");
        assert_rejected(r#","loadAfter":"B""#, "array of mod ids");
        assert_rejected(r#","loadAfter":1"#, "array of mod ids");
        assert_rejected(r#","loadAfter":["B",1]"#, "not a valid mod id");
        validate_manifest(
            &manifest_with("MyMod", r#","loadAfter":[]"#),
            Some("MyMod"),
        )
        .unwrap();
    }

    #[test]
    fn manifest_checks_explicit_native_entry() {
        let sha = "a".repeat(64);
        validate_manifest(
            &manifest_with(
                "MyMod",
                &format!(
                    r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","settings":["Fov.ini","sub\\More.ini"],"gameBuildSha256":"{sha}"}}"#
                ),
            ),
            Some("MyMod"),
        )
        .unwrap();
        validate_manifest(
            &manifest_with(
                "MyMod",
                &format!(
                    r#","nativeEntry":{{"path":"plugin.asi","sha256":"{sha}","architecture":"x64","role":"proxy"}}"#
                ),
            ),
            Some("MyMod"),
        )
        .unwrap();
        let bad = [
            r#","nativeEntry":{"path":"../version.dll","sha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","architecture":"x64","role":"standalone"}"#.to_owned(),
            format!(r#","nativeEntry":{{"path":"plugin.exe","sha256":"{sha}","architecture":"x64","role":"standalone"}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"xyz","architecture":"x64","role":"standalone"}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"mips","role":"standalone"}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"host"}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","settings":["../x.ini"]}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","settings":["a.ini","A.INI"]}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","gameBuildSha256":"short"}}"#),
            format!(r#","nativeEntry":{{"path":"version.dll","sha256":"{sha}","architecture":"x64","role":"standalone","extra":1}}"#),
            format!(r#","nativeEntry":"version.dll""#),
        ];
        for extra in bad {
            assert!(
                validate_manifest(&manifest_with("MyMod", &extra), Some("MyMod")).is_err(),
                "should reject {extra}"
            );
        }
    }

    #[test]
    fn manifest_checks_explicit_lua_compat_mode() {
        validate_manifest(
            &manifest_with("MyMod", r#","luaCompat":"extlua-4.0-subset-v1""#),
            Some("MyMod"),
        )
        .unwrap();
        for bad in [
            r#","luaCompat":"extlua-4.0""#,
            r#","luaCompat":"extlua""#,
            r#","luaCompat":"""#,
            r#","luaCompat":5"#,
        ] {
            let error = manifest_error("MyMod", bad);
            assert!(error.contains("luaCompat"), "{bad}: {error}");
        }
    }

    #[test]
    fn manifest_checks_load_stage_and_save_namespace() {
        validate_manifest(
            &manifest_with(
                "MyMod",
                r#","loadStage":"ready","saveNamespace":"shared_ns-1.0""#,
            ),
            Some("MyMod"),
        )
        .unwrap();
        validate_manifest(
            &manifest_with("MyMod", r#","loadStage":"early""#),
            Some("MyMod"),
        )
        .unwrap();
        let max_namespace = "a".repeat(64);
        validate_manifest(
            &manifest_with("MyMod", &format!(r#","saveNamespace":"{max_namespace}""#)),
            Some("MyMod"),
        )
        .unwrap();
        assert_rejected(r#","loadStage":"late""#, "loadStage");
        assert_rejected(r#","loadStage":123"#, "loadStage");
        let long_namespace = "a".repeat(65);
        assert_rejected(r#","saveNamespace":"""#, "saveNamespace");
        assert_rejected(
            &format!(r#","saveNamespace":"{long_namespace}""#),
            "saveNamespace",
        );
        assert_rejected(r#","saveNamespace":".""#, "saveNamespace");
        assert_rejected(r#","saveNamespace":"..""#, "saveNamespace");
        assert_rejected(r#","saveNamespace":"bad/name""#, "saveNamespace");
        assert_rejected(r#","saveNamespace":5"#, "saveNamespace");
    }

    #[test]
    fn manifest_checks_touches_save_and_permissions() {
        validate_manifest(
            &manifest_with(
                "MyMod",
                r#","touchesSave":true,"permissions":["network","files.read","future.cap"]"#,
            ),
            Some("MyMod"),
        )
        .unwrap();
        validate_manifest(
            &manifest_with("MyMod", r#","touchesSave":false"#),
            Some("MyMod"),
        )
        .unwrap();
        assert_rejected(r#","touchesSave":"true""#, "touchesSave");
        assert_rejected(r#","touchesSave":1"#, "touchesSave");
        assert_rejected(r#","permissions":"network""#, "permissions");
        assert_rejected(r#","permissions":["Network"]"#, "lowercase name");
        assert_rejected(r#","permissions":["file read"]"#, "lowercase name");
        assert_rejected(r#","permissions":[""]"#, "lowercase name");
        assert_rejected(
            r#","permissions":["network","network"]"#,
            "duplicate permission",
        );
        assert_rejected(r#","permissions":["network",1]"#, "lowercase name");
        assert_rejected(r#","permissions":["1network"]"#, "lowercase name");
        validate_manifest(
            &manifest_with("MyMod", r#","permissions":["a"]"#),
            Some("MyMod"),
        )
        .unwrap();
    }

    #[test]
    fn settings_string_default_length_counts_utf8_bytes() {
        validate_manifest(
            &manifest_with(
                "MyMod",
                r#","settings":[{"key":"x","type":"string","maxLength":6,"default":"ééé"}]"#,
            ),
            Some("MyMod"),
        )
        .unwrap();
        validate_manifest(
            &manifest_with(
                "MyMod",
                r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"éé"}]"#,
            ),
            Some("MyMod"),
        )
        .unwrap();
        assert_rejected(
            r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"ééé"}]"#,
            "text is too long",
        );
        assert_rejected(
            r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"abcde"}]"#,
            "text is too long",
        );
        // Decimal maxLength is floored by the loader and remains accepted
        // even though the editor schema requires an integer.
        validate_manifest(
            &manifest_with(
                "MyMod",
                r#","settings":[{"key":"d","type":"string","maxLength":1.5,"default":"a"}]"#,
            ),
            Some("MyMod"),
        )
        .unwrap();
    }

    #[test]
    fn manifest_accepts_legacy_unknown_and_loader_valid_edges() {
        let valid = vec![
            "".to_owned(),
            r#","authors":["Ada","Ada"],"somethingNew":true,"affectsBalance":false"#
                .to_owned(),
            r#","settings":[{"key":"n","type":"number","min":5,"max":10,"default":99},{"key":"b","type":"bool","default":true,"customField":1}]"#
                .to_owned(),
            r#","loadStage":null,"saveNamespace":null,"touchesSave":null,"permissions":null,"loadAfter":null,"dependencies":null,"settings":null,"authors":null,"update":null,"game":null,"api":null,"apiVersion":null,"license":null,"homepage":null,"issues":null"#
                .to_owned(),
            r#","settings":[{"key":"x","type":"string","maxLength":1,"default":null}]"#
                .to_owned(),
            r#","update":{"github":"a/b","url":null}"#.to_owned(),
            r#","update":{"github":null,"url":"https://example.com/u.json"}"#.to_owned(),
        ];
        for extra in valid {
            validate_manifest(&manifest_with("MyMod", &extra), Some("MyMod"))
                .unwrap_or_else(|err| panic!("should accept {extra}: {err}"));
        }

        // The loader treats `{}` as an empty table, while the schema and
        // pndm validate require arrays. Keep the strict array shape.
        for extra in [
            r#","loadAfter":{}"#,
            r#","permissions":{}"#,
            r#","dependencies":{}"#,
            r#","authors":{}"#,
            r#","settings":{}"#,
        ] {
            assert!(
                validate_manifest(&manifest_with("MyMod", extra), Some("MyMod")).is_err(),
                "empty object should not substitute for an array: {extra}"
            );
        }
    }

    #[test]
    fn manifest_format_json_and_unknown_field_policy() {
        for extra in [
            r#","format":2"#,
            r#","format":"1""#,
            r#","format":true"#,
            r#","format":null"#,
        ] {
            let value = manifest_with("MyMod", extra);
            assert!(
                validate_manifest(&value, Some("MyMod")).is_err(),
                "should reject {extra}"
            );
        }
        let one_float: Value =
            serde_json::from_str(r#"{"format":1.0,"id":"MyMod","name":"M","version":"1"}"#)
                .unwrap();
        validate_manifest(&one_float, Some("MyMod")).unwrap();

        let base = temp_dir("format-json");
        let root = base.join("MyMod");
        fs::create_dir_all(&root).unwrap();
        for bad in ["{oops", r#"{"format":1,}"#, r#"{"format":NaN}"#] {
            fs::write(root.join("mod.json"), bad).unwrap();
            assert!(
                validate_dir(&root).is_err(),
                "should reject malformed JSON {bad}"
            );
        }
        let bom = "\u{feff}{\"format\":1,\"id\":\"MyMod\",\"name\":\"M\",\"version\":\"1\"}";
        fs::write(root.join("mod.json"), bom).unwrap();
        validate_dir(&root).unwrap_or_else(|err| panic!("UTF-8 BOM should match loader: {err}"));
        let double_bom =
            "\u{feff}\u{feff}{\"format\":1,\"id\":\"MyMod\",\"name\":\"M\",\"version\":\"1\"}";
        fs::write(root.join("mod.json"), double_bom).unwrap();
        assert!(validate_dir(&root).is_err(), "loader strips only one BOM");

        let unknown_update = manifest_with("MyMod", r#","update":{"github":"a/b","extra":1}"#);
        assert!(
            validate_manifest(&unknown_update, Some("MyMod"))
                .unwrap_err()
                .to_string()
                .contains("unknown 'update' field")
        );
        fs::remove_dir_all(base).ok();
    }

    #[test]
    fn pack_rejection_preserves_outputs_and_avoids_fresh_destination() {
        let base = temp_dir("pack-reject");
        let root = base.join("MyMod");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("main.lua"), "Mod.log('hello')\n").unwrap();
        let zip_name = "MyMod-1.2.3.zip";
        let invalid = [
            r#","dependencies":["B","B"]"#,
            r#","loadAfter":["MyMod"]"#,
            r#","loadStage":"late""#,
            r#","saveNamespace":"bad/name""#,
            r#","touchesSave":"true""#,
            r#","permissions":["Network"]"#,
            r#","settings":[{"key":"x","type":"string","maxLength":4,"default":"ééé"}]"#,
        ];
        for (index, extra) in invalid.iter().enumerate() {
            let json = format!(
                r#"{{"format":1,"id":"MyMod","name":"Test Mod","version":"1.2.3"{extra}}}"#
            );
            fs::write(root.join("mod.json"), &json).unwrap();
            assert!(
                validate_dir(&root).is_err(),
                "validate_dir should reject {extra}"
            );

            let existing = base.join(format!("existing-{index}"));
            fs::create_dir_all(&existing).unwrap();
            let zip_path = existing.join(zip_name);
            let sums_path = existing.join("SHA256SUMS");
            fs::write(&zip_path, b"prior zip bytes").unwrap();
            fs::write(&sums_path, b"prior sums bytes\n").unwrap();
            let err = pack(&root, Some(&existing)).unwrap_err();
            assert!(!err.to_string().is_empty());
            assert_eq!(fs::read(&zip_path).unwrap(), b"prior zip bytes");
            assert_eq!(fs::read(&sums_path).unwrap(), b"prior sums bytes\n");
            let mut names: Vec<String> = fs::read_dir(&existing)
                .unwrap()
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            assert_eq!(names, vec!["MyMod-1.2.3.zip".to_owned(), "SHA256SUMS".to_owned()]);

            let fresh = base.join(format!("fresh-{index}"));
            assert!(pack(&root, Some(&fresh)).is_err());
            assert!(!fresh.exists(), "rejection created {fresh:?}");
        }

        fs::write(
            root.join("mod.json"),
            r#"{"format":1,"id":"MyMod","name":"Test Mod","version":"1.2.3"}"#,
        )
        .unwrap();
        let existing = base.join("valid-overwrite");
        fs::create_dir_all(&existing).unwrap();
        fs::write(existing.join(zip_name), b"prior zip bytes").unwrap();
        fs::write(existing.join("SHA256SUMS"), b"prior sums bytes\n").unwrap();
        let (zip_path, sums_path, count) = pack(&root, Some(&existing)).unwrap();
        assert_eq!(count, 2);
        assert_eq!(zip_path.file_name().unwrap(), zip_name);
        assert_ne!(fs::read(&zip_path).unwrap(), b"prior zip bytes");
        let sums = fs::read_to_string(&sums_path).unwrap();
        assert!(sums.ends_with(&format!("  {zip_name}\n")));
        fs::remove_dir_all(base).ok();
    }
}
