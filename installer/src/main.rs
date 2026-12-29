#![cfg_attr(windows, windows_subsystem = "windows")]

//! PandemoniumInstaller: find a PUKEY GODDESS SHOT TRICK install, then
//! install, update, repair or uninstall Pandemonium.
//!
//! One binary provides both the egui UI (no arguments) and the CLI
//! (`--status`, `--install --yes`, `--uninstall`, `--game-dir`).

mod cli;
mod discovery;
mod error;
mod gui;
mod inspect;
mod installed;
mod install;
mod legacy;
mod manifest;
mod modtools;
mod overlays;
mod pak;
mod precheck;
mod registry;
mod release;
mod status;
mod vdf;
mod zip;

pub use error::Error;

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let exe_name = std::env::args()
        .next()
        .and_then(|path| {
            std::path::Path::new(&path)
                .file_stem()
                .map(|stem| stem.to_string_lossy().into_owned())
        })
        .unwrap_or_default();
    let invoked_as_pndm = exe_name.eq_ignore_ascii_case("pndm");
    #[cfg(windows)]
    if invoked_as_pndm || !args.is_empty() {
        use windows_sys::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole};
        // GUI subsystem avoids creating a console. CLI calls reuse the shell if present.
        unsafe {
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }
    if invoked_as_pndm || args.first().is_some_and(|arg| arg == "pndm") {
        if !invoked_as_pndm {
            args.remove(0);
        }
        return match modtools::run(&args) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("error: {err}");
                ExitCode::FAILURE
            }
        };
    }

    let options = match cli::parse(args) {
        Ok(options) => options,
        Err(err) => {
            eprintln!("{err}");
            return ExitCode::from(2);
        }
    };

    if options.command == cli::Command::Gui {
        // GUI mode can also be selected by options without a CLI action.
        // Detach this process only, leaving the launching shell untouched.
        #[cfg(windows)]
        unsafe {
            windows_sys::Win32::System::Console::FreeConsole();
        }

        #[cfg(target_os = "linux")]
        if std::env::var_os("DISPLAY").is_none() && std::env::var_os("WAYLAND_DISPLAY").is_none() {
            eprintln!(
                "No graphical session detected. Use --status, --install --yes or --uninstall."
            );
            return ExitCode::FAILURE;
        }
        if let Err(err) = gui::run() {
            eprintln!("Could not start the installer UI: {err}");
            return ExitCode::FAILURE;
        }
        return ExitCode::SUCCESS;
    }

    match cli::run(options) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("error: {err}");
            ExitCode::FAILURE
        }
    }
}
