//! `pndm-scan` - offline UE symbol scanner.
//!
//! Usage:
//!   pndm-scan [--json] [--exe PATH] [PATH]
//!   PNDM_GAME_EXE=/path/to/game.exe pndm-scan --json

use pndm_scan::resolve::SYMBOLS;
use pndm_scan::{resolve_all_timed, FileImage};
use std::path::PathBuf;
use std::process::ExitCode;

const DEFAULT_GAME_EXE: &str =
    "steamapps/common/PUKEY_GODDESS_SHOT_TRICK/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe";

fn usage() -> &'static str {
    "usage: pndm-scan [--json] [--exe PATH] [PATH]\n\
     \n\
     PATH / --exe PATH   game executable (default: $PNDM_GAME_EXE)\n\
     --json              print Offsets as JSON instead of a table"
}

fn common_steam_paths() -> Vec<PathBuf> {
    let mut out = Vec::new();
    for var in ["HOME", "USERPROFILE"] {
        let Some(home) = std::env::var_os(var) else {
            continue;
        };
        let home = PathBuf::from(home);
        for root in [
            ".steam/steam",
            ".local/share/Steam",
            ".steam/root",
            "Library/Application Support/Steam",
        ] {
            out.push(home.join(root).join(DEFAULT_GAME_EXE));
        }
    }
    out
}

fn pick_exe(explicit: Option<PathBuf>) -> Result<PathBuf, String> {
    if let Some(path) = explicit {
        if path.is_file() {
            return Ok(path);
        }
        return Err(format!("executable not found: {}", path.display()));
    }
    if let Some(path) = std::env::var_os("PNDM_GAME_EXE") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Ok(path);
        }
        return Err(format!(
            "PNDM_GAME_EXE points at a missing file: {}",
            path.display()
        ));
    }
    for path in common_steam_paths() {
        if path.is_file() {
            return Ok(path);
        }
    }
    Err("no executable given; pass a path, set PNDM_GAME_EXE, or install the game in a standard Steam library".into())
}

fn main() -> ExitCode {
    let mut json = false;
    let mut explicit: Option<PathBuf> = None;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--json" => json = true,
            "--exe" | "-e" => match args.next() {
                Some(path) => explicit = Some(PathBuf::from(path)),
                None => {
                    eprintln!("error: --exe needs a path\n\n{}", usage());
                    return ExitCode::from(2);
                }
            },
            "-h" | "--help" => {
                println!("{}", usage());
                return ExitCode::SUCCESS;
            }
            other if other.starts_with('-') => {
                eprintln!("error: unknown option {other}\n\n{}", usage());
                return ExitCode::from(2);
            }
            other => {
                if explicit.is_some() {
                    eprintln!("error: more than one executable path given\n\n{}", usage());
                    return ExitCode::from(2);
                }
                explicit = Some(PathBuf::from(other));
            }
        }
    }

    let path = match pick_exe(explicit) {
        Ok(path) => path,
        Err(err) => {
            eprintln!("error: {err}");
            return ExitCode::from(2);
        }
    };

    let image = match FileImage::open(&path) {
        Ok(image) => image,
        Err(err) => {
            eprintln!("error: cannot read {}: {err}", path.display());
            return ExitCode::from(2);
        }
    };

    let (offsets, timings) = resolve_all_timed(&image);
    if json {
        match serde_json::to_string_pretty(&offsets) {
            Ok(text) => println!("{text}"),
            Err(err) => {
                eprintln!("error: cannot serialize offsets: {err}");
                return ExitCode::from(2);
            }
        }
    } else {
        println!("exe:    {}", path.display());
        println!("sha256: {}", offsets.exe_sha256);
        println!(
            "engine: {}",
            if offsets.engine.is_empty() {
                "?"
            } else {
                &offsets.engine
            }
        );
        if !offsets.failures.is_empty() {
            println!(
                "status: {} of {} symbols resolved",
                offsets.rva.len(),
                SYMBOLS.len()
            );
        }
        println!();
        println!(
            "{:<34} {:>12} {:>10}  strategy/result",
            "symbol", "RVA", "time"
        );
        println!("{}", "-".repeat(86));
        for (name, elapsed) in &timings {
            let time = format!("{:.2}ms", elapsed.as_secs_f64() * 1000.0);
            if *name == "EngineVersion" {
                let value = if offsets.engine.is_empty() {
                    "FAILED".to_string()
                } else {
                    offsets.engine.clone()
                };
                println!("{name:<34} {value:>12} {time:>10}");
                continue;
            }
            match offsets.rva.get(*name) {
                Some(rva) => println!("{name:<34} {:>12} {time:>10}", format!("{rva:#010x}")),
                None => {
                    let reason = offsets
                        .failures
                        .get(*name)
                        .map(String::as_str)
                        .unwrap_or("unknown error");
                    println!("{name:<34} {:>12} {time:>10}  {reason}", "FAILED");
                }
            }
        }
        println!("{}", "-".repeat(86));
        let total: f64 = timings.iter().map(|(_, d)| d.as_secs_f64() * 1000.0).sum();
        println!(
            "resolved {}/{} symbols in {:.2}ms",
            offsets.rva.len(),
            SYMBOLS.len(),
            total
        );
        for (name, reason) in &offsets.failures {
            println!("  {name}: {reason}");
        }
    }

    if offsets.failures.is_empty() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
