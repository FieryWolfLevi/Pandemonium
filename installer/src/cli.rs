//! Command-line mode. No GUI is started when one of the action flags is used.

use std::io::{BufRead, IsTerminal, Write};
use std::path::PathBuf;

use crate::discovery::{self, GameInstall};
use crate::error::{Error, Result};
use crate::install::{self, UninstallReport};
use crate::legacy;
use crate::release::{self, LoadedRelease};
use crate::status;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Command {
    Gui,
    Status,
    Install,
    Uninstall,
    RemoveLegacy,
    Inspect,
    InspectJson,
    InstalledPreview,
    InstalledJson,
}

#[derive(Debug, Clone)]
pub struct Options {
    pub command: Command,
    pub game_dir: Option<PathBuf>,
    pub from_dir: Option<PathBuf>,
    pub yes: bool,
    pub allow_unsigned: bool,
    /// Keep `<Win64>/PandemoniumLoader/config/` on uninstall.
    pub keep_config: bool,
    pub inspect_path: Option<PathBuf>,
    pub extra_roots: Vec<PathBuf>,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            command: Command::Gui,
            game_dir: None,
            from_dir: None,
            yes: false,
            allow_unsigned: false,
            keep_config: false,
            inspect_path: None,
            extra_roots: Vec::new(),
        }
    }
}

pub fn usage() -> &'static str {
    "PandemoniumInstaller - install Pandemonium for PUKEY GODDESS SHOT TRICK

USAGE:
    PandemoniumInstaller                 Open the installer UI
    PandemoniumInstaller --status        Show game and loader status
    PandemoniumInstaller --install --yes Install or update (no prompt)
    PandemoniumInstaller --uninstall     Remove the loader folder (asks twice)
    PandemoniumInstaller --remove-legacy Move an old loader to the loader folder (asks)
    PandemoniumInstaller --inspect PATH    Read-only preview of folders or ZIPs
    PandemoniumInstaller --inspect-json PATH
                                     Read-only versioned inspection report JSON
    PandemoniumInstaller --installed-preview [--game-dir PATH] [--extra-root PATH]
                                     Read-only pre-launch preview of installed external entries
    PandemoniumInstaller --installed-json [--game-dir PATH] [--extra-root PATH]
                                     Read-only installed-view JSON (schema 1)
    PandemoniumInstaller --game-dir PATH Use a specific game folder
    --extra-root PATH   Additional explicit read-only external root (repeatable)
    PandemoniumInstaller pndm <command>  Mod authoring: new, validate, pack

OPTIONS:
    --game-dir PATH     Game install folder (contains PUKEY_GODDESS_SHOT_TRICK)
    --from-dir PATH     Install from a local release folder (release.json + files)
    --yes               Do not ask for confirmation
    --keep-config       Keep the loader config/ folder on uninstall
    --allow-unsigned    Install a GitHub release without a signature check
    -h, --help          Show this help
    -V, --version       Show the installer version"
}

pub fn parse(args: impl IntoIterator<Item = String>) -> std::result::Result<Options, String> {
    let mut options = Options::default();
    let mut action: Option<Command> = None;
    let mut args = args.into_iter();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--status" => set_action(&mut action, Command::Status)?,
            "--install" => set_action(&mut action, Command::Install)?,
            "--uninstall" => set_action(&mut action, Command::Uninstall)?,
            "--remove-legacy" => set_action(&mut action, Command::RemoveLegacy)?,
            "--inspect" => {
                set_action(&mut action, Command::Inspect)?;
                options.inspect_path = Some(PathBuf::from(args.next().ok_or("--inspect needs a path")?));
            }
            "--inspect-json" => {
                set_action(&mut action, Command::InspectJson)?;
                options.inspect_path = Some(PathBuf::from(args.next().ok_or("--inspect-json needs a path")?));
            }
            "--installed-preview" => set_action(&mut action, Command::InstalledPreview)?,
            "--installed-json" => set_action(&mut action, Command::InstalledJson)?,
            "--extra-root" => {
                options.extra_roots.push(PathBuf::from(
                    args.next().ok_or("--extra-root needs a path")?,
                ));
            }
            "--yes" | "-y" => options.yes = true,
            "--keep-config" => options.keep_config = true,
            "--allow-unsigned" => options.allow_unsigned = true,
            "--game-dir" => {
                options.game_dir = Some(PathBuf::from(
                    args.next().ok_or("--game-dir needs a path")?,
                ));
            }
            "--from-dir" => {
                options.from_dir = Some(PathBuf::from(
                    args.next().ok_or("--from-dir needs a path")?,
                ));
            }
            "--help" | "-h" => {
                println!("{}", usage());
                std::process::exit(0);
            }
            "--version" | "-V" => {
                println!("PandemoniumInstaller {}", env!("PNDM_RELEASE_VERSION"));
                std::process::exit(0);
            }
            other => {
                if let Some(value) = other.strip_prefix("--inspect=") {
                    set_action(&mut action, Command::Inspect)?;
                    options.inspect_path = Some(PathBuf::from(value));
                } else if let Some(value) = other.strip_prefix("--inspect-json=") {
                    set_action(&mut action, Command::InspectJson)?;
                    options.inspect_path = Some(PathBuf::from(value));
                } else if let Some(value) = other.strip_prefix("--game-dir=") {
                    options.game_dir = Some(PathBuf::from(value));
                } else if let Some(value) = other.strip_prefix("--from-dir=") {
                    options.from_dir = Some(PathBuf::from(value));
                } else if let Some(value) = other.strip_prefix("--extra-root=") {
                    options.extra_roots.push(PathBuf::from(value));
                } else {
                    return Err(format!("unknown argument: {other}\n\n{}", usage()));
                }
            }
        }
    }

    options.command = action.unwrap_or(Command::Gui);
    Ok(options)
}

fn set_action(current: &mut Option<Command>, command: Command) -> std::result::Result<(), String> {
    if let Some(existing) = current {
        if *existing != command {
            return Err(
                "choose only one of --status, --install, --uninstall, --remove-legacy, --inspect, --inspect-json, --installed-preview or --installed-json"
                    .to_owned(),
            );
        }
    }
    *current = Some(command);
    Ok(())
}

pub fn run(options: Options) -> Result<()> {
    match options.command {
        Command::Gui => unreachable!("GUI is launched by main"),
        Command::Status => run_status(&options),
        Command::Install => run_install(&options),
        Command::Uninstall => run_uninstall(&options),
        Command::RemoveLegacy => run_remove_legacy(&options),
        Command::Inspect => run_inspect(&options, false),
        Command::InspectJson => run_inspect(&options, true),
        Command::InstalledPreview => run_installed(&options, false),
        Command::InstalledJson => run_installed(&options, true),
    }
}

fn resolve_game(options: &Options) -> Result<GameInstall> {
    if let Some(dir) = &options.game_dir {
        return discovery::validate_root(dir).map_err(Error::new);
    }

    let found = discovery::discover();
    match found.games.len() {
        0 => Err(Error::new(format!(
            "Could not find PUKEY GODDESS SHOT TRICK. Looked in:\n{}\n\
             Use --game-dir <path> to point at the game folder.",
            discovery::steam_roots()
                .iter()
                .map(|p| format!("  {}", p.display()))
                .collect::<Vec<_>>()
                .join("\n")
        ))),
        1 => Ok(found.games.into_iter().next().expect("one game")),
        _ => Err(Error::new(format!(
            "Found more than one game install. Pick one with --game-dir:\n{}",
            found
                .games
                .iter()
                .map(|g| format!("  {}", g.root.display()))
                .collect::<Vec<_>>()
                .join("\n")
        ))),
    }
}

fn load_release(options: &Options) -> Result<LoadedRelease> {
    match &options.from_dir {
        Some(dir) => release::load_from_dir(dir),
        None => release::load_latest(options.allow_unsigned),
    }
}

fn run_status(options: &Options) -> Result<()> {
    let game = resolve_game(options)?;
    let latest = match load_release(options) {
        Ok(release) => Some(release),
        Err(err) => {
            eprintln!("warning: no release information: {err}");
            None
        }
    };
    let status = status::status(&game, latest.as_ref())?;

    println!("PandemoniumInstaller {}", env!("PNDM_RELEASE_VERSION"));
    println!("Game:          {}", game.root.display());
    println!(
        "Build:         {}",
        game.build_id.as_deref().unwrap_or("unknown")
    );
    match &status.installed_version {
        Some(version) => println!(
            "Loader:        {version} installed, {} latest",
            status.latest_version.as_deref().unwrap_or("unknown")
        ),
        None => println!(
            "Loader:        not installed, {} latest",
            status.latest_version.as_deref().unwrap_or("unknown")
        ),
    }
    println!(
        "Update:        {}",
        if status.update_available {
            format!(
                "available ({})",
                status.latest_version.as_deref().unwrap_or("?")
            )
        } else if status.installed() {
            "up to date".to_owned()
        } else {
            "not installed".to_owned()
        }
    );
    if cfg!(target_os = "linux") {
        println!(
            "Override:      {}",
            match status.override_set {
                Some(true) => "set",
                Some(false) if status.override_expected => "missing (Repair)",
                Some(false) => "not set",
                None => "unknown (Proton prefix not found)",
            }
        );
    }
    println!(
        "Compatibility: {} (declared: {})",
        status.compatibility_text(),
        status.compatibility.declared
    );
    if let Some(latest) = &latest {
        if let Some(api) = &latest.release.api {
            println!("Loader API:    {api}");
        }
        if let Some(notes) = &latest.release.notes {
            let notes = notes.trim();
            if !notes.is_empty() {
                println!("Notes:         {}", notes.replace('\n', " "));
            }
        }
    }
    if let Some(manifest) = &status.manifest {
        let total = manifest.files.len();
        println!(
            "Files:         {}/{} present{}",
            total.saturating_sub(status.missing.len()),
            total,
            if status.missing.is_empty() {
                ""
            } else {
                " (Repair)"
            }
        );
        for missing in status.missing.iter().take(8) {
            println!("               missing: {missing}");
        }
        if status.missing.len() > 8 {
            println!("               ... and {} more", status.missing.len() - 8);
        }
    } else {
        println!("Files:         not installed");
    }
    Ok(())
}

fn run_install(options: &Options) -> Result<()> {
    let game = resolve_game(options)?;
    if !options.yes && !confirm(&format!(
        "Install Pandemonium into {}?",
        game.root.display()
    ))? {
        return Err(Error::new("Cancelled"));
    }

    let loaded = load_release(options)?;
    println!(
        "Installing Pandemonium {} from {}...",
        loaded.release.version,
        loaded.source.label()
    );
    let mut console = ConsoleProgress::new();
    let report = install::install(&loaded, &game, &mut |stage, value| {
        console.update(stage, value)
    })?;
    console.finish();

    println!(
        "Installed Pandemonium {} ({} files) into {}",
        report.version,
        report.files,
        game.root.display()
    );
    if report.carried_over > 0 {
        println!(
            "Kept {} file(s) from the previous install for future uninstalls.",
            report.carried_over
        );
    }
    #[cfg(target_os = "linux")]
    {
        println!(
            "Proton DLL override: {}",
            if report.override_changed {
                "added"
            } else {
                "already set"
            }
        );
        if let Some(backup) = &report.override_backup {
            println!("Registry backup: {}", backup.display());
        }
    }
    println!("Launch the game from Steam to load Pandemonium.");
    Ok(())
}

fn run_uninstall(options: &Options) -> Result<()> {
    let game = resolve_game(options)?;
    if !options.yes
        && !confirm(&format!(
            "Remove Pandemonium from {}? Mods and their data are kept.",
            game.root.display()
        ))?
    {
        return Err(Error::new("Cancelled"));
    }

    let keep_config = if options.keep_config {
        true
    } else if options.yes {
        false
    } else {
        confirm(&format!(
            "Keep your Pandemonium settings in {}?",
            discovery::loader_dir(&game.root).join("config").display()
        ))?
    };

    let mut console = ConsoleProgress::new();
    let report: UninstallReport = install::uninstall(&game, keep_config, &mut |stage, value| {
        console.update(stage, value)
    })?;
    console.finish();

    println!(
        "Removed Pandemonium {} ({} file(s) removed, {} already missing).",
        report.version, report.removed, report.already_missing
    );
    if keep_config {
        println!(
            "Settings kept in {}.",
            discovery::loader_dir(&game.root).join("config").display()
        );
    }
    if report.override_removed {
        println!(
            "Proton DLL override: {}",
            if report.override_changed {
                "restored"
            } else {
                "was already clean"
            }
        );
    } else if let Some(leftover) = &report.override_leftover {
        println!("Proton DLL override: not removed (the Proton prefix/user.reg was not found).");
        println!("Remove this line from user.reg manually if the prefix reappears: {leftover}");
    }
    if !report.preserved.is_empty() {
        println!("Preserved modified/foreign file(s) not removed: {}", report.preserved.join(", "));
    }
    println!("Mods/ and your mod data were left untouched.");
    Ok(())
}

fn run_inspect(options: &Options, json: bool) -> Result<()> {
    let path = options
        .inspect_path
        .as_ref()
        .ok_or_else(|| Error::new("inspection needs a folder or ZIP path"))?;
    let report = crate::inspect::inspect(path)?;
    if json {
        print!("{}", crate::inspect::to_json_pretty(&report)?);
    } else {
        print!("{}", crate::inspect::preview(&report));
    }
    Ok(())
}

fn run_installed(options: &Options, json: bool) -> Result<()> {
    let game = resolve_game(options)?;
    let opts = crate::installed::InstalledOptions {
        explicit_roots: options.extra_roots.clone(),
        ..Default::default()
    };
    let view = crate::installed::inspect_installed(&game.root, &opts)?;
    if json {
        print!("{}", crate::installed::to_json_pretty(&view)?);
    } else {
        print!("{}", crate::installed::preview_installed(&view));
    }
    Ok(())
}

fn run_remove_legacy(options: &Options) -> Result<()> {
    let game = resolve_game(options)?;
    let Some(legacy) = legacy::detect(&game.root) else {
        println!("No legacy script loader was found in {}.", game.root.display());
        return Ok(());
    };
    if !options.yes
        && !confirm(&format!(
            "Move the legacy loader ({} and {}) to a backup under the loader folder?",
            legacy.directory_name(),
            legacy.proxy.display()
        ))?
    {
        return Err(Error::new("Cancelled"));
    }

    let mut console = ConsoleProgress::new();
    let backup = legacy::remove(&game.root, &legacy, &mut |stage, value| {
        console.update(stage, value)
    })?;
    console.finish();
    println!(
        "Moved the legacy script loader to {}.",
        backup.backup_dir.display()
    );
    println!("Mods/ and your mod data were left untouched.");
    Ok(())
}

fn confirm(question: &str) -> Result<bool> {
    if !std::io::stdin().is_terminal() {
        return Err(Error::new(
            "This is not an interactive terminal. Pass --yes to confirm.",
        ));
    }
    eprint!("{question} [y/N] ");
    std::io::stderr().flush().ok();
    let mut line = String::new();
    std::io::stdin()
        .lock()
        .read_line(&mut line)
        .map_err(|e| Error::new(format!("Could not read the answer: {e}")))?;
    Ok(matches!(
        line.trim().to_ascii_lowercase().as_str(),
        "y" | "yes"
    ))
}

struct ConsoleProgress {
    tty: bool,
    last_stage: String,
    last_bucket: i32,
    active: bool,
}

impl ConsoleProgress {
    fn new() -> Self {
        Self {
            tty: std::io::stdout().is_terminal(),
            last_stage: String::new(),
            last_bucket: -1,
            active: false,
        }
    }

    fn update(&mut self, stage: &str, value: f32) {
        self.active = true;
        let value = value.clamp(0.0, 1.0);
        if self.tty {
            print!("\r{:<58} {:3.0}%", stage, value * 100.0);
            std::io::stdout().flush().ok();
        } else {
            let bucket = (value * 10.0).floor() as i32;
            if stage != self.last_stage || bucket != self.last_bucket {
                println!("{stage} ({}%)", (value * 100.0).round() as i32);
                self.last_stage = stage.to_owned();
                self.last_bucket = bucket;
            }
        }
    }

    fn finish(&mut self) {
        if self.active && self.tty {
            println!();
        }
        self.active = false;
    }
}
