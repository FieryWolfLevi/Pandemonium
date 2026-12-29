//! Black-box CLI regression tests for the H46 read-only installed preview.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::Value;

const PROJECT: &str = "PUKEY_GODDESS_SHOT_TRICK";

fn temp_dir(label: &str) -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let path = std::env::temp_dir().join(format!(
        "pndm-h46-cli-{label}-{}-{stamp}",
        std::process::id()
    ));
    fs::create_dir_all(&path).unwrap();
    path
}

fn write(root: &Path, rel: &str, bytes: &[u8]) {
    let path = root.join(rel);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
}

fn run(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_PandemoniumInstaller"))
        .args(args)
        .output()
        .unwrap()
}

fn snapshot(root: &Path) -> Vec<(String, Vec<u8>)> {
    fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
        let mut entries: Vec<_> = fs::read_dir(dir).unwrap().flatten().collect();
        entries.sort_by_key(|entry| entry.path());
        for entry in entries {
            let path = entry.path();
            if path.is_dir() {
                walk(base, &path, out);
            } else {
                out.push((
                    path.strip_prefix(base)
                        .unwrap()
                        .to_string_lossy()
                        .replace('\\', "/"),
                    fs::read(&path).unwrap(),
                ));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, root, &mut out);
    out
}

#[test]
fn installed_preview_and_json_are_read_only_and_accept_extra_roots() {
    let game = temp_dir("game");
    let extra = temp_dir("extra");
    write(
        &game,
        &format!("{PROJECT}/Binaries/Win64/{PROJECT}-Win64-Shipping.exe"),
        b"MZ",
    );
    write(
        &game,
        &format!("{PROJECT}/Binaries/Win64/version.dll"),
        b"MZ",
    );
    write(
        &game,
        &format!("{PROJECT}/Binaries/Win64/AsiLoader.ini"),
        b"[loader]\n",
    );
    for ext in ["pak", "utoc", "ucas"] {
        write(
            &extra,
            &format!("Other/Content/Paks/~mods/Extra_P.{ext}"),
            b"inert",
        );
    }
    let before_game = snapshot(&game);
    let before_extra = snapshot(&extra);
    let game_arg = game.to_string_lossy().to_string();
    let extra_arg = extra.to_string_lossy().to_string();

    let preview = run(&[
        "--installed-preview",
        "--game-dir",
        &game_arg,
        "--extra-root",
        &extra_arg,
    ]);
    assert!(preview.status.success(), "stderr: {}", String::from_utf8_lossy(&preview.stderr));
    let text = String::from_utf8(preview.stdout).unwrap();
    assert!(text.contains("Pandemonium installed mods preview (schema 1, read-only)"));
    assert!(text.contains("kind=explicit"), "extra root missing from preview");
    assert!(text.contains("Proxy conflicts (before launch, read-only"));
    assert!(text.contains("startup_owner="));
    assert!(text.contains("next_action="));
    assert!(text.contains("Priority: unknown"));
    assert!(text.contains("Winner: unknown"));

    let json_run = run(&[
        "--installed-json",
        &format!("--game-dir={game_arg}"),
        &format!("--extra-root={extra_arg}"),
    ]);
    assert!(json_run.status.success(), "stderr: {}", String::from_utf8_lossy(&json_run.stderr));
    let data: Value = serde_json::from_slice(&json_run.stdout).unwrap();
    assert_eq!(data["schema"], 1);
    assert_eq!(data["kind"], "pandemonium.installed-view");
    assert!(data["rows"].as_array().unwrap().iter().any(|row| {
        row["root_kind"] == "explicit"
            && row["name"].as_str().unwrap_or("").contains("Extra_P")
    }));
    assert!(data["proxy_conflicts"].as_array().unwrap().len() >= 1);
    assert_eq!(data["rows"][0]["priority"], "unknown");
    assert_eq!(data["rows"][0]["winner"], "unknown");

    assert_eq!(snapshot(&game), before_game, "CLI preview must not write the game tree");
    assert_eq!(snapshot(&extra), before_extra, "CLI preview must not write extra roots");
    fs::remove_dir_all(game).ok();
    fs::remove_dir_all(extra).ok();
}
