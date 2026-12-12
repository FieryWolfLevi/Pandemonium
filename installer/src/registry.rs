//! Editing Wine's `user.reg` for the Proton DLL override.
//!
//! Only `[Software\\Wine\\DllOverrides]` is touched. A timestamped backup is
//! made before the first change, and repeated installs are no-ops.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::{Context, Error, Result};

pub const DLL_OVERRIDES_SECTION: &str = "Software\\\\Wine\\\\DllOverrides";

#[derive(Debug, Clone)]
pub struct OverrideChange {
    pub changed: bool,
    /// Value before our edit, if any. Recorded in the install manifest.
    pub previous: Option<String>,
    pub backup: Option<PathBuf>,
}

/// Read the current override value, if the prefix file has one.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn get_override(user_reg: &Path, name: &str) -> Result<Option<String>> {
    let text = read_reg(user_reg)?;
    let lines = split_lines(&text);
    Ok(find_section(&lines, DLL_OVERRIDES_SECTION)
        .and_then(|(start, end)| find_value(&lines, start + 1, end, name))
        .map(|(_, value)| value))
}

/// Ensure `"name"="value"` exists. Idempotent.
pub fn ensure_override(user_reg: &Path, name: &str, value: &str) -> Result<OverrideChange> {
    let original = read_reg(user_reg)?;
    let eol = detect_eol(&original);
    let mut lines = split_lines(&original);
    let mut changed = false;
    let mut previous = None;

    match find_section(&lines, DLL_OVERRIDES_SECTION) {
        Some((start, end)) => match find_value(&lines, start + 1, end, name) {
            Some((index, current)) => {
                previous = Some(current.clone());
                if current != value {
                    lines[index] = format!("\"{name}\"=\"{value}\"");
                    changed = true;
                }
            }
            None => {
                let mut insert_at = end;
                while insert_at > start + 1 && lines[insert_at - 1].trim().is_empty() {
                    insert_at -= 1;
                }
                lines.insert(insert_at, format!("\"{name}\"=\"{value}\""));
                changed = true;
            }
        },
        None => {
            if !lines.is_empty() && !lines.last().is_some_and(|l| l.trim().is_empty()) {
                lines.push(String::new());
            }
            lines.push(format!("[{DLL_OVERRIDES_SECTION}]"));
            lines.push(format!("\"{name}\"=\"{value}\""));
            changed = true;
        }
    }

    if !changed {
        return Ok(OverrideChange {
            changed: false,
            previous,
            backup: None,
        });
    }

    let backup = create_backup(user_reg, &original)?;
    write_reg(user_reg, &lines, eol)?;
    Ok(OverrideChange {
        changed: true,
        previous,
        backup: Some(backup),
    })
}

/// Undo [`ensure_override`]. Restores `previous` when it was set before the
/// install, otherwise removes the value; removes the section if it becomes
/// empty. Missing files or values are treated as already clean.
pub fn remove_override(
    user_reg: &Path,
    name: &str,
    previous: Option<&str>,
) -> Result<OverrideChange> {
    if !user_reg.is_file() {
        return Ok(OverrideChange {
            changed: false,
            previous: previous.map(ToOwned::to_owned),
            backup: None,
        });
    }

    let original = read_reg(user_reg)?;
    let eol = detect_eol(&original);
    let mut lines = split_lines(&original);
    let Some((start, end)) = find_section(&lines, DLL_OVERRIDES_SECTION) else {
        return Ok(OverrideChange {
            changed: false,
            previous: previous.map(ToOwned::to_owned),
            backup: None,
        });
    };
    let Some((index, current)) = find_value(&lines, start + 1, end, name) else {
        return Ok(OverrideChange {
            changed: false,
            previous: previous.map(ToOwned::to_owned),
            backup: None,
        });
    };

    let mut changed = false;
    match previous {
        Some(previous) if previous != current => {
            lines[index] = format!("\"{name}\"=\"{previous}\"");
            changed = true;
        }
        Some(_) => {
            // It already has the value it had before us; leave it alone.
        }
        None => {
            lines.remove(index);
            changed = true;
            if section_is_empty(&lines, start) {
                lines.remove(start);
            }
        }
    }

    if !changed {
        return Ok(OverrideChange {
            changed: false,
            previous: previous.map(ToOwned::to_owned),
            backup: None,
        });
    }

    let backup = create_backup(user_reg, &original)?;
    write_reg(user_reg, &lines, eol)?;
    Ok(OverrideChange {
        changed: true,
        previous: previous.map(ToOwned::to_owned),
        backup: Some(backup),
    })
}

fn read_reg(path: &Path) -> Result<String> {
    let bytes = std::fs::read(path).context(|| {
        format!(
            "Could not read {}. Is the Proton prefix present? Start the game once, then retry.",
            path.display()
        )
    })?;
    String::from_utf8(bytes).map_err(|_| {
        Error::new(format!(
            "{} is not valid UTF-8; refusing to edit it",
            path.display()
        ))
    })
}

fn detect_eol(text: &str) -> &'static str {
    if text.contains("\r\n") { "\r\n" } else { "\n" }
}

fn split_lines(text: &str) -> Vec<String> {
    text.split('\n')
        .map(|line| line.strip_suffix('\r').unwrap_or(line).to_owned())
        .collect()
}

fn find_section(lines: &[String], section: &str) -> Option<(usize, usize)> {
    let mut start = None;
    for (index, line) in lines.iter().enumerate() {
        let trimmed = line.trim_start();
        if !trimmed.starts_with('[') {
            continue;
        }
        let Some(close) = trimmed.find(']') else {
            continue;
        };
        let name = &trimmed[1..close];
        if let Some(previous_start) = start {
            // The section we were inside ended here.
            return Some((previous_start, index));
        }
        if name.eq_ignore_ascii_case(section) {
            start = Some(index);
        }
    }
    start.map(|start| (start, lines.len()))
}

/// Find `"name"=value` between `start` (exclusive) and `end` (exclusive).
fn find_value(
    lines: &[String],
    start: usize,
    end: usize,
    name: &str,
) -> Option<(usize, String)> {
    for index in start..end.min(lines.len()) {
        let line = lines[index].trim_start();
        if !line.starts_with('"') {
            continue;
        }
        let (key, rest) = parse_quoted(line)?;
        if !key.eq_ignore_ascii_case(name) {
            continue;
        }
        let rest = rest.trim_start();
        let Some(rest) = rest.strip_prefix('=') else {
            continue;
        };
        let rest = rest.trim_start();
        let value = if rest.starts_with('"') {
            parse_quoted(rest).map(|(v, _)| v).unwrap_or_default()
        } else {
            rest.split(['\r', '\n'])
                .next()
                .unwrap_or("")
                .trim()
                .to_owned()
        };
        return Some((index, value));
    }
    None
}

fn parse_quoted(text: &str) -> Option<(String, &str)> {
    let mut chars = text.char_indices();
    if chars.next()?.1 != '"' {
        return None;
    }
    let mut out = String::new();
    while let Some((index, ch)) = chars.next() {
        match ch {
            '"' => return Some((out, &text[index + 1..])),
            '\\' => {
                if let Some((_, escaped)) = chars.next() {
                    out.push(escaped);
                }
            }
            other => out.push(other),
        }
    }
    None
}

fn section_is_empty(lines: &[String], header: usize) -> bool {
    lines
        .iter()
        .skip(header + 1)
        .take_while(|line| !line.trim_start().starts_with('['))
        .all(|line| line.trim().is_empty())
}

fn write_reg(path: &Path, lines: &[String], eol: &str) -> Result<()> {
    let mut text = String::new();
    for line in lines {
        text.push_str(line);
        text.push_str(eol);
    }
    // Write to a sibling temp file, fsync it, then rename over user.reg so a
    // crash cannot leave the Proton prefix with a half-written registry.
    crate::manifest::atomic_write(path, text.as_bytes())
}

fn create_backup(path: &Path, original: &str) -> Result<PathBuf> {
    let stamp = utc_stamp();
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "user.reg".to_owned());
    for attempt in 0..100 {
        let suffix = if attempt == 0 {
            format!(".pandemonium-{stamp}.bak")
        } else {
            format!(".pandemonium-{stamp}-{attempt}.bak")
        };
        let candidate = path.with_file_name(format!("{file_name}{suffix}"));
        if !candidate.exists() {
            std::fs::write(&candidate, original)
                .context(|| format!("Could not write backup {}", candidate.display()))?;
            return Ok(candidate);
        }
    }
    Err(Error::new(format!(
        "Could not find a free backup name next to {}",
        path.display()
    )))
}

fn utc_stamp() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}{month:02}{day:02}-{:02}{:02}{:02}",
        rem / 3600,
        (rem % 3600) / 60,
        rem % 60
    )
}

/// Howard Hinnant's civil_from_days (UTC, days since 1970-01-01).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let stamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "pndm-reg-{label}-{}-{stamp}",
                std::process::id()
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const BASE: &str = "WINE REGISTRY Version 2\n\
;; All keys relative to \\\\User\\\\S-1-5-21-0-0-0-1000\n\n\
[Software\\\\Wine\\\\DllOverrides] 1700000000\n\
#time=1a2b3c4d5e6f\n\
\"winmm\"=\"native,builtin\"\n\n\
[Software\\\\Wine\\\\Version] 1700000000\n\
#time=1a2b3c4d5e6f\n\
\"Version\"=\"win10\"\n";

    fn temp_reg(label: &str, content: &str) -> (TempDir, PathBuf) {
        let temp = TempDir::new(label);
        let path = temp.0.join("user.reg");
        std::fs::write(&path, content).unwrap();
        (temp, path)
    }

    #[test]
    fn adds_override_and_makes_a_backup() {
        let (temp, path) = temp_reg("add", BASE);
        let change = ensure_override(&path, "version", "native,builtin").unwrap();
        assert!(change.changed);
        assert_eq!(change.previous, None);
        let backup = change.backup.expect("backup");
        assert!(backup.is_file());
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), BASE);

        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("\"version\"=\"native,builtin\""));
        assert!(text.find("\"version\"").unwrap() < text.find("[Software\\\\Wine\\\\Version]").unwrap());
        assert_eq!(
            get_override(&path, "version").unwrap().as_deref(),
            Some("native,builtin")
        );
        drop(temp);
    }

    #[test]
    fn is_idempotent() {
        let (temp, path) = temp_reg("idem", BASE);
        let first = ensure_override(&path, "version", "native,builtin").unwrap();
        assert!(first.changed);
        let after_first = std::fs::read_to_string(&path).unwrap();

        let second = ensure_override(&path, "version", "native,builtin").unwrap();
        assert!(!second.changed);
        assert!(second.backup.is_none());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), after_first);
        drop(temp);
    }

    #[test]
    fn replaces_an_existing_value() {
        let content = BASE.replace(
            "\"winmm\"=\"native,builtin\"",
            "\"winmm\"=\"native,builtin\"\n\"version\"=\"builtin\"",
        );
        let (temp, path) = temp_reg("replace", &content);
        let change = ensure_override(&path, "version", "native,builtin").unwrap();
        assert!(change.changed);
        assert_eq!(change.previous.as_deref(), Some("builtin"));
        assert!(std::fs::read_to_string(&path)
            .unwrap()
            .contains("\"version\"=\"native,builtin\""));
        drop(temp);
    }

    #[test]
    fn creates_the_section_when_missing() {
        let content = "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Version]\n\"Version\"=\"win10\"\n";
        let (temp, path) = temp_reg("section", content);
        let change = ensure_override(&path, "version", "native,builtin").unwrap();
        assert!(change.changed);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("[Software\\\\Wine\\\\DllOverrides]"));
        assert!(text.contains("\"version\"=\"native,builtin\""));
        drop(temp);
    }

    #[test]
    fn removes_only_our_value_and_restores_previous() {
        let (temp, path) = temp_reg("remove", BASE);
        ensure_override(&path, "version", "native,builtin").unwrap();
        let change = remove_override(&path, "version", None).unwrap();
        assert!(change.changed);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.contains("\"version\""));
        assert!(text.contains("\"winmm\"=\"native,builtin\""));
        drop(temp);

        // Restoring a previous value.
        let content = BASE.replace(
            "\"winmm\"=\"native,builtin\"",
            "\"winmm\"=\"native,builtin\"\n\"version\"=\"builtin\"",
        );
        let (temp, path) = temp_reg("restore", &content);
        ensure_override(&path, "version", "native,builtin").unwrap();
        remove_override(&path, "version", Some("builtin")).unwrap();
        assert_eq!(
            get_override(&path, "version").unwrap().as_deref(),
            Some("builtin")
        );
        drop(temp);
    }

    #[test]
    fn removing_from_a_clean_file_is_a_noop() {
        let (temp, path) = temp_reg("clean", BASE);
        let change = remove_override(&path, "version", None).unwrap();
        assert!(!change.changed);
        assert!(change.backup.is_none());
        drop(temp);
    }
}
