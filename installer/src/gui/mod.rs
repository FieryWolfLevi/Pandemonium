//! The eframe/egui app: Find game → Status → progress → Done.

mod theme;
mod wordmark;

use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::Duration;

use eframe::egui::{self, Color32, RichText, Stroke};

use crate::discovery::{self, GameInstall};
use crate::install::{self, InstallReport, UninstallReport};
use crate::release::{self, LoadedRelease};
use crate::status::{self, Status};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Screen {
    Find,
    Migration,
    Status,
    Progress,
    Done,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Job {
    Install,
    Uninstall,
    Migration,
}

enum Msg {
    Release(std::result::Result<LoadedRelease, String>),
    Installed(std::result::Result<InstallReport, String>),
    Uninstalled(std::result::Result<UninstallReport, String>),
    Migrated(std::result::Result<crate::legacy::LegacyBackup, String>),
    Progress(String, f32),
}

#[derive(Debug, Clone)]
struct DoneInfo {
    heading: String,
    detail: String,
    uninstalled: bool,
}

pub fn run() -> eframe::Result<()> {
    let mut viewport = egui::ViewportBuilder::default()
        .with_inner_size([1040.0, 740.0])
        .with_min_inner_size([780.0, 580.0])
        .with_title("Pandemonium Installer");
    if let Ok(icon) = eframe::icon_data::from_png_bytes(include_bytes!(
        "../../../brand/png/pandemonium-256.png"
    )) {
        viewport = viewport.with_icon(icon);
    }

    let options = eframe::NativeOptions {
        viewport,
        ..Default::default()
    };
    eframe::run_native(
        "Pandemonium Installer",
        options,
        Box::new(|cc| Ok(Box::new(App::new(cc)))),
    )
}

struct App {
    screen: Screen,
    games: Vec<GameInstall>,
    notes: Vec<String>,
    game: Option<GameInstall>,
    latest: Option<LoadedRelease>,
    latest_error: Option<String>,
    loading_release: bool,
    status: Option<Status>,
    legacy: Option<crate::legacy::LegacyInstall>,
    tx: Sender<Msg>,
    rx: Receiver<Msg>,
    job: Option<Job>,
    progress: f32,
    stage: String,
    error: Option<String>,
    done: Option<DoneInfo>,
    pending_done: Option<DoneInfo>,
    glow_start: Option<f64>,
    confirm_uninstall: bool,
    confirm_migration: bool,
}

impl App {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        theme::setup(&cc.egui_ctx);
        let (tx, rx) = mpsc::channel();
        let found = discovery::discover();
        let mut app = Self {
            screen: Screen::Find,
            games: found.games,
            notes: found.notes,
            game: None,
            latest: None,
            latest_error: None,
            loading_release: false,
            status: None,
            legacy: None,
            tx,
            rx,
            job: None,
            progress: 0.0,
            stage: String::new(),
            error: None,
            done: None,
            pending_done: None,
            glow_start: None,
            confirm_uninstall: false,
            confirm_migration: false,
        };
        if app.games.len() == 1 {
            app.select_game(app.games[0].clone());
        }
        app
    }

    fn select_game(&mut self, game: GameInstall) {
        self.legacy = crate::legacy::detect(&game.root);
        self.game = Some(game);
        self.screen = if self.legacy.is_some() {
            Screen::Migration
        } else {
            Screen::Status
        };
        self.error = None;
        self.done = None;
        self.pending_done = None;
        self.glow_start = None;
        self.confirm_uninstall = false;
        self.confirm_migration = false;
        self.refresh_status();
        if self.latest.is_none() && !self.loading_release {
            self.spawn_release(None);
        }
    }

    fn refresh_status(&mut self) {
        let Some(game) = self.game.clone() else {
            self.status = None;
            return;
        };
        match status::status(&game, self.latest.as_ref()) {
            Ok(value) => self.status = Some(value),
            Err(err) => {
                self.status = None;
                self.error = Some(err.to_string());
            }
        }
    }

    fn spawn_release(&mut self, source: Option<PathBuf>) {
        if self.loading_release || self.job.is_some() {
            return;
        }
        self.loading_release = true;
        self.latest_error = None;
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let result = match source {
                Some(dir) => release::load_from_dir(dir),
                None => release::load_latest(false),
            }
            .map_err(|e| e.to_string());
            let _ = tx.send(Msg::Release(result));
        });
    }

    fn start_install(&mut self) {
        let (Some(game), Some(loaded)) = (self.game.clone(), self.latest.clone()) else {
            self.error = Some(
                "No release information yet. Check your connection, or use Install from folder."
                    .to_owned(),
            );
            return;
        };
        self.screen = Screen::Progress;
        self.job = Some(Job::Install);
        self.progress = 0.0;
        self.stage = "Preparing".to_owned();
        self.error = None;
        self.done = None;
        self.pending_done = None;
        self.glow_start = None;
        self.confirm_uninstall = false;
        self.confirm_migration = false;

        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let progress_tx = tx.clone();
            let result = install::install(&loaded, &game, &mut |stage, value| {
                let _ = progress_tx.send(Msg::Progress(stage.to_owned(), value));
            })
            .map_err(|e| e.to_string());
            let _ = tx.send(Msg::Installed(result));
        });
    }

    fn start_uninstall(&mut self) {
        let Some(game) = self.game.clone() else {
            return;
        };
        self.screen = Screen::Progress;
        self.job = Some(Job::Uninstall);
        self.progress = 0.0;
        self.stage = "Preparing".to_owned();
        self.error = None;
        self.done = None;
        self.pending_done = None;
        self.glow_start = None;
        self.confirm_uninstall = false;
        self.confirm_migration = false;

        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let progress_tx = tx.clone();
            let result = install::uninstall(&game, true, &mut |stage, value| {
                let _ = progress_tx.send(Msg::Progress(stage.to_owned(), value));
            })
            .map_err(|e| e.to_string());
            let _ = tx.send(Msg::Uninstalled(result));
        });
    }

    fn start_migration(&mut self) {
        let (Some(game), Some(legacy)) = (self.game.clone(), self.legacy.clone()) else {
            return;
        };
        self.screen = Screen::Progress;
        self.job = Some(Job::Migration);
        self.progress = 0.0;
        self.stage = "Preparing".to_owned();
        self.error = None;
        self.done = None;
        self.pending_done = None;
        self.glow_start = None;
        self.confirm_uninstall = false;
        self.confirm_migration = false;

        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let progress_tx = tx.clone();
            let result = crate::legacy::remove(&game.root, &legacy, &mut |stage, value| {
                let _ = progress_tx.send(Msg::Progress(stage.to_owned(), value));
            })
            .map_err(|e| e.to_string());
            let _ = tx.send(Msg::Migrated(result));
        });
    }

    fn handle(&mut self, msg: Msg, now: f64) {
        match msg {
            Msg::Release(Ok(loaded)) => {
                self.latest = Some(loaded);
                self.latest_error = None;
                self.loading_release = false;
                self.refresh_status();
            }
            Msg::Release(Err(err)) => {
                self.latest_error = Some(err);
                self.loading_release = false;
                self.refresh_status();
            }
            Msg::Progress(stage, value) => {
                self.stage = stage;
                self.progress = value.clamp(0.0, 1.0);
            }
            Msg::Installed(Ok(report)) => {
                let root = self
                    .game
                    .as_ref()
                    .map(|g| g.root.display().to_string())
                    .unwrap_or_default();
                self.job = None;
                self.progress = 1.0;
                self.stage = "Done".to_owned();
                self.refresh_status();
                self.pending_done = Some(DoneInfo {
                    heading: "PANDEMONIUM AWAKENS".to_owned(),
                    detail: format!(
                        "Pandemonium {} is installed in {}. Start the game from Steam and look for the Mods button.",
                        report.version, root
                    ),
                    uninstalled: false,
                });
                self.glow_start = Some(now);
            }
            Msg::Installed(Err(err)) => {
                self.job = None;
                self.screen = Screen::Status;
                self.error = Some(err);
                self.refresh_status();
            }
            Msg::Uninstalled(Ok(report)) => {
                self.job = None;
                self.progress = 1.0;
                self.stage = "Done".to_owned();
                self.refresh_status();
                let mut detail = format!(
                    "Pandemonium {} was removed. Mods/ and your settings were left untouched.",
                    report.version
                );
                if let Some(leftover) = &report.override_leftover {
                    detail.push_str(&format!(
                        " The Proton prefix/user.reg was not found; remove {leftover} from user.reg manually if the prefix is recreated."
                    ));
                }
                self.pending_done = Some(DoneInfo {
                    heading: "THE GATES CLOSE".to_owned(),
                    detail,
                    uninstalled: true,
                });
                self.glow_start = Some(now);
            }
            Msg::Uninstalled(Err(err)) => {
                self.job = None;
                self.screen = Screen::Status;
                self.error = Some(err);
                self.refresh_status();
            }
            Msg::Migrated(Ok(backup)) => {
                self.job = None;
                self.progress = 1.0;
                self.stage = "Done".to_owned();
                self.legacy = None;
                self.refresh_status();
                self.pending_done = Some(DoneInfo {
                    heading: "OLD GATES CLEARED".to_owned(),
                    detail: format!(
                        "The legacy script loader was moved to {}. Mods/ and your settings were left untouched.",
                        backup.backup_dir.display()
                    ),
                    uninstalled: false,
                });
                self.glow_start = Some(now);
            }
            Msg::Migrated(Err(err)) => {
                self.job = None;
                self.screen = Screen::Migration;
                self.error = Some(err);
            }
        }
    }

    fn browse_game(&mut self) {
        let Some(dir) = rfd::FileDialog::new()
            .set_title("Select the PUKEY GODDESS SHOT TRICK game folder")
            .pick_folder()
        else {
            return;
        };
        match discovery::validate_root(&dir) {
            Ok(game) => {
                if !self
                    .games
                    .iter()
                    .any(|g| g.root == game.root)
                {
                    self.games.push(game.clone());
                }
                self.select_game(game);
            }
            Err(err) => self.error = Some(err),
        }
    }

    fn browse_release(&mut self) {
        let Some(dir) = rfd::FileDialog::new()
            .set_title("Select a release folder (contains release.json)")
            .pick_folder()
        else {
            return;
        };
        self.spawn_release(Some(dir));
    }

    fn rescan(&mut self) {
        let found = discovery::discover();
        self.games = found.games;
        self.notes = found.notes;
        match self.game.clone() {
            Some(current) if self.games.iter().any(|g| g.root == current.root) => {}
            _ => {
                if let Some(first) = self.games.first().cloned() {
                    self.select_game(first);
                } else {
                    self.game = None;
                    self.status = None;
                    self.screen = Screen::Find;
                }
            }
        }
    }

    fn top_bar(&self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.vertical(|ui| {
                ui.label(theme::heading("PANDEMONIUM", 25.0).color(theme::PINK));
                ui.label(theme::muted("I N S T A L L E R", 11.0));
            });
            ui.with_layout(
                egui::Layout::right_to_left(egui::Align::Center),
                |ui| {
                    ui.label(theme::muted(
                        format!("v{}", env!("CARGO_PKG_VERSION")),
                        12.0,
                    ));
                },
            );
        });
    }

    fn error_banner(&self, ui: &mut egui::Ui) {
        let Some(error) = &self.error else {
            return;
        };
        egui::Frame::NONE
            .fill(Color32::from_rgb(0x2a, 0x11, 0x18))
            .stroke(Stroke::new(1.0, theme::DANGER))
            .corner_radius(egui::CornerRadius::same(5))
            .inner_margin(egui::Margin::symmetric(14, 10))
            .show(ui, |ui| {
                ui.set_width(ui.available_width());
                ui.horizontal_wrapped(|ui| {
                    ui.label(theme::body("!", 16.0).color(theme::DANGER).strong());
                    ui.label(theme::body(error, 14.0));
                });
            });
        ui.add_space(8.0);
    }

    fn screen_find(&mut self, ui: &mut egui::Ui) {
        ui.label(theme::heading("FIND YOUR GAME", 38.0));
        ui.add_space(4.0);
        ui.label(theme::body(
            "Pandemonium is installed next to PUKEY GODDESS SHOT TRICK. Pick the Steam install below or browse for the game folder.",
            17.0,
        ));
        ui.add_space(14.0);

        if self.games.is_empty() {
            theme::card(ui, |ui| {
                ui.label(theme::semibold("No Steam install found", 19.0).color(theme::PINK_SOFT));
                ui.add_space(4.0);
                ui.label(theme::body(
                    "Steam's libraries were searched (Windows registry, ~/.steam, ~/.local/share/Steam, Flatpak and Snap). If the game lives somewhere else, browse to it.",
                    15.0,
                ));
            });
        } else {
            let mut chosen = None;
            for (index, game) in self.games.clone().iter().enumerate() {
                theme::card(ui, |ui| {
                    ui.horizontal(|ui| {
                        ui.vertical(|ui| {
                            ui.label(
                                theme::semibold(
                                    game.app_name
                                        .clone()
                                        .unwrap_or_else(|| discovery::GAME_NAME.to_owned()),
                                    19.0,
                                )
                                .color(theme::PINK_SOFT),
                            );
                            ui.label(theme::muted(game.root.display().to_string(), 14.0));
                            ui.label(theme::muted(
                                format!(
                                    "Build {}  ·  {}",
                                    game.build_id.as_deref().unwrap_or("unknown"),
                                    game.steam_root
                                        .as_ref()
                                        .map(|p| p.display().to_string())
                                        .unwrap_or_else(|| "manual folder".to_owned())
                                ),
                                13.0,
                            ));
                        });
                        ui.with_layout(
                            egui::Layout::right_to_left(egui::Align::Center),
                            |ui| {
                                if theme::primary_button(ui, "Use this folder").clicked() {
                                    chosen = Some(index);
                                }
                            },
                        );
                    });
                });
                ui.add_space(8.0);
            }
            if let Some(index) = chosen {
                self.select_game(self.games[index].clone());
            }
        }

        ui.add_space(10.0);
        ui.horizontal_wrapped(|ui| {
            if theme::secondary_button(ui, "Scan again").clicked() {
                self.rescan();
            }
            if theme::secondary_button(ui, "Browse for game folder...").clicked() {
                self.browse_game();
            }
        });

        if !self.notes.is_empty() {
            ui.add_space(12.0);
            ui.collapsing("Discovery notes", |ui| {
                for note in &self.notes {
                    ui.label(theme::muted(note, 13.0));
                }
            });
        }
    }

    fn screen_migration(&mut self, ui: &mut egui::Ui) {
        let Some(legacy) = self.legacy.clone() else {
            self.screen = Screen::Status;
            return;
        };

        ui.label(theme::heading("LEGACY LOADER DETECTED", 38.0));
        ui.add_space(4.0);
        ui.label(theme::body(
            "An older script loader is still installed next to the game executable. It may conflict with Pandemonium.",
            17.0,
        ));
        ui.add_space(14.0);

        theme::card(ui, |ui| {
            ui.label(theme::semibold("Found in Binaries/Win64", 19.0).color(theme::PINK_SOFT));
            ui.add_space(4.0);
            ui.label(theme::body(legacy.proxy.display().to_string(), 15.0));
            ui.label(theme::body(
                format!("{}  (contains Mods/mods.txt)", legacy.directory_name()),
                15.0,
            ));
        });

        ui.add_space(12.0);
        ui.label(theme::body(
            "They are moved to a backup under the loader folder, keeping the game's Mods folder and your settings. You can also keep the old loader and continue; Pandemonium works either way.",
            15.0,
        ));
        ui.add_space(14.0);

        if self.confirm_migration {
            egui::Frame::NONE
                .fill(Color32::from_rgb(0x22, 0x12, 0x18))
                .stroke(Stroke::new(1.0, Color32::from_rgb(0x7a, 0x2c, 0x3c)))
                .corner_radius(egui::CornerRadius::same(6))
                .inner_margin(egui::Margin::symmetric(20, 16))
                .show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.label(
                        theme::semibold("Move the legacy loader to a backup?", 19.0)
                            .color(theme::PINK_SOFT),
                    );
                    ui.add_space(4.0);
                    ui.label(theme::body(
                        "The proxy DLL and old loader folder are moved to PandemoniumLoader/legacy-backup-<timestamp>. Nothing is deleted, and Mods/ and your settings stay.",
                        15.0,
                    ));
                    ui.add_space(10.0);
                    ui.horizontal_wrapped(|ui| {
                        if theme::danger_button(ui, "Yes, move to backup").clicked() {
                            self.start_migration();
                        }
                        if theme::secondary_button(ui, "Cancel").clicked() {
                            self.confirm_migration = false;
                        }
                    });
                });
            return;
        }

        let mut remove = false;
        let mut keep = false;
        ui.horizontal_wrapped(|ui| {
            if theme::primary_button(ui, "Move legacy loader to backup").clicked() {
                remove = true;
            }
            if theme::secondary_button(ui, "Keep and continue").clicked() {
                keep = true;
            }
        });

        if remove {
            self.confirm_migration = true;
        } else if keep {
            self.error = None;
            self.screen = Screen::Status;
        }
    }

    fn screen_status(&mut self, ui: &mut egui::Ui) {
        let Some(game) = self.game.clone() else {
            self.screen = Screen::Find;
            return;
        };
        let status = self.status.clone().unwrap_or_else(|| Status {
            manifest: None,
            installed_version: None,
            latest_version: None,
            update_available: false,
            missing: Vec::new(),
            override_set: None,
            override_expected: false,
            compatibility: crate::release::Compatibility {
                compatible: None,
                declared: "unrestricted".to_owned(),
            },
        });

        ui.label(theme::heading("STATUS", 38.0));
        ui.add_space(4.0);
        ui.label(theme::muted(game.root.display().to_string(), 14.0));
        ui.add_space(12.0);

        theme::card(ui, |ui| {
            egui::Grid::new("status_grid")
                .num_columns(2)
                .spacing([18.0, 9.0])
                .show(ui, |ui| {
                    info_row(ui, "Build", game.build_id.as_deref().unwrap_or("unknown"), theme::TEXT);
                    let loader = match &status.installed_version {
                        Some(version) => version.clone(),
                        None => "Not installed".to_owned(),
                    };
                    info_row(
                        ui,
                        "Loader",
                        &loader,
                        if status.installed() {
                            theme::GOOD
                        } else {
                            theme::MUTED
                        },
                    );
                    let latest = match (&status.latest_version, &self.latest_error) {
                        (Some(version), _) => version.clone(),
                        (None, Some(_)) => "Unavailable".to_owned(),
                        (None, None) if self.loading_release => "Checking...".to_owned(),
                        (None, None) => "Unknown".to_owned(),
                    };
                    info_row(ui, "Latest release", &latest, theme::TEXT);

                    let override_text = if cfg!(target_os = "linux") {
                        match status.override_set {
                            Some(true) => "version = native,builtin".to_owned(),
                            Some(false) if status.override_expected => {
                                "Missing - run Repair".to_owned()
                            }
                            Some(false) => "Not set".to_owned(),
                            None => "Prefix not found - start the game once".to_owned(),
                        }
                    } else {
                        "Not needed on Windows".to_owned()
                    };
                    let override_color = match status.override_set {
                        Some(true) => theme::GOOD,
                        Some(false) if status.override_expected => theme::DANGER,
                        _ => theme::MUTED,
                    };
                    info_row(ui, "Proton override", &override_text, override_color);

                    let compat = format!(
                        "{}  ·  declared: {}",
                        status.compatibility_text(),
                        status.compatibility.declared
                    );
                    let compat_color = match status.compatibility.compatible {
                        Some(true) => theme::GOOD,
                        Some(false) => theme::DANGER,
                        None => theme::TEXT,
                    };
                    info_row(ui, "Compatibility", &compat, compat_color);

                    if let Some(latest) = &self.latest {
                        if let Some(api) = &latest.release.api {
                            info_row(ui, "Loader API", &api.to_string(), theme::TEXT);
                        }
                    }

                    if let Some(manifest) = &status.manifest {
                        let total = manifest.files.len();
                        let present = total.saturating_sub(status.missing.len());
                        info_row(
                            ui,
                            "Files",
                            &format!("{present}/{total} present"),
                            if status.missing.is_empty() {
                                theme::GOOD
                            } else {
                                theme::DANGER
                            },
                        );
                    } else {
                        info_row(ui, "Files", "Nothing installed", theme::MUTED);
                    }
                });

            if !status.missing.is_empty() {
                ui.add_space(8.0);
                ui.label(theme::muted(
                    "Steam Verify or a game update removed files. Repair reinstalls them.",
                    13.0,
                ));
                for missing in status.missing.iter().take(5) {
                    ui.label(theme::muted(format!("· {missing}"), 12.0));
                }
                if status.missing.len() > 5 {
                    ui.label(theme::muted(
                        format!("· and {} more", status.missing.len() - 5),
                        12.0,
                    ));
                }
            }
        });

        ui.add_space(12.0);

        // Release source / fetch state.
        ui.horizontal_wrapped(|ui| {
            if self.loading_release {
                ui.spinner();
                ui.label(theme::muted("Checking GitHub Releases...", 14.0));
            } else if let Some(latest) = &self.latest {
                ui.label(theme::muted(
                    format!(
                        "Release {} · {}",
                        latest.release.version,
                        latest.source.label()
                    ),
                    13.0,
                ));
                if theme::secondary_button(ui, "Check again").clicked() {
                    let source = match &latest.source {
                        release::Source::Local { dir } => Some(dir.clone()),
                        release::Source::Remote { .. } => None,
                    };
                    self.spawn_release(source);
                }
            } else if self.latest_error.is_some() {
                if theme::secondary_button(ui, "Retry release check").clicked() {
                    self.spawn_release(None);
                }
            }
        });

        if let Some(err) = &self.latest_error {
            ui.add_space(6.0);
            ui.label(theme::muted(format!("Latest release unavailable: {err}"), 13.0));
        }
        if let Some(notes) = self
            .latest
            .as_ref()
            .and_then(|latest| latest.release.notes.as_deref())
            .map(str::trim)
            .filter(|notes| !notes.is_empty())
        {
            ui.add_space(6.0);
            ui.label(theme::muted(format!("Release notes: {notes}"), 13.0));
        }

        if self.confirm_uninstall {
            ui.add_space(12.0);
            egui::Frame::NONE
                .fill(Color32::from_rgb(0x22, 0x12, 0x18))
                .stroke(Stroke::new(1.0, Color32::from_rgb(0x7a, 0x2c, 0x3c)))
                .corner_radius(egui::CornerRadius::same(6))
                .inner_margin(egui::Margin::symmetric(20, 16))
                .show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.label(
                        theme::semibold("Uninstall Pandemonium?", 19.0).color(theme::PINK_SOFT),
                    );
                    ui.add_space(4.0);
                    ui.label(theme::body(
                        "The loader folder is removed, the Proton DLL override is restored, and Mods/ is kept. Your settings in config/ are kept.",
                        15.0,
                    ));
                    ui.add_space(10.0);
                    ui.horizontal_wrapped(|ui| {
                        if theme::danger_button(ui, "Yes, uninstall").clicked() {
                            self.start_uninstall();
                        }
                        if theme::secondary_button(ui, "Cancel").clicked() {
                            self.confirm_uninstall = false;
        self.confirm_migration = false;
                        }
                    });
                });
            return;
        }

        ui.add_space(14.0);
        let mut start_install = false;
        let mut start_uninstall = false;
        let mut browse_release = false;
        let mut browse_game = false;

        let release_ready = self.latest.is_some() && !self.loading_release;
        ui.horizontal_wrapped(|ui| {
            let label = if !status.installed() {
                "Install Pandemonium"
            } else if status.needs_repair() {
                "Repair install"
            } else if status.update_available {
                "Update"
            } else {
                "Reinstall"
            };
            if theme::primary_button_enabled(ui, label, release_ready).clicked() {
                start_install = true;
            }
            if status.installed() && theme::danger_button(ui, "Uninstall").clicked() {
                start_uninstall = true;
            }
            if theme::secondary_button(ui, "Install from folder...").clicked() {
                browse_release = true;
            }
            if theme::secondary_button(ui, "Change game folder").clicked() {
                browse_game = true;
            }
        });

        if !release_ready {
            ui.add_space(4.0);
            ui.label(theme::muted(
                if self.loading_release {
                    "Checking for a release..."
                } else {
                    "A release is needed to install. Check your connection or install from a folder."
                },
                13.0,
            ));
        }

        if start_install {
            self.start_install();
        } else if start_uninstall {
            self.confirm_uninstall = true;
        } else if browse_release {
            self.browse_release();
        } else if browse_game {
            self.browse_game();
        }
    }

    fn screen_progress(&mut self, ui: &mut egui::Ui, now: f64) {
        let heading = match self.job {
            Some(Job::Uninstall) => "REMOVING PANDEMONIUM",
            Some(Job::Migration) => "MOVING THE LEGACY LOADER",
            _ => "INSTALLING PANDEMONIUM",
        };
        ui.add_space(10.0);
        ui.label(theme::heading(heading, 34.0));
        ui.add_space(14.0);

        let glow = self
            .glow_start
            .map(|start| ((now - start) / 1.0).clamp(0.0, 1.0) as f32);
        wordmark::progress_wordmark(ui, self.progress, glow);
        ui.add_space(12.0);

        ui.horizontal_wrapped(|ui| {
            ui.label(
                theme::semibold(format!("{:.0}%", self.progress * 100.0), 18.0)
                    .color(theme::PINK_SOFT),
            );
            ui.label(theme::body(&self.stage, 15.0));
        });
        ui.add_space(4.0);
        ui.label(theme::muted(
            match self.job {
                Some(Job::Uninstall) => "Removing the loader folder and restoring the DLL override.",
                Some(Job::Migration) => "Moving the legacy proxy and old loader folder into PandemoniumLoader/.",
                _ => "Downloading, verifying SHA-256 and writing files.",
            },
            13.0,
        ));
    }

    fn screen_done(&mut self, ui: &mut egui::Ui) {
        let Some(done) = self.done.clone() else {
            self.screen = Screen::Status;
            return;
        };
        ui.add_space(8.0);
        ui.label(theme::heading(done.heading, 38.0));
        ui.add_space(8.0);
        ui.label(theme::body(done.detail, 16.0));
        ui.add_space(16.0);
        wordmark::progress_wordmark(ui, 1.0, None);
        ui.add_space(8.0);

        let mut launch = false;
        let mut status = false;
        ui.horizontal_wrapped(|ui| {
            if !done.uninstalled && theme::primary_button(ui, "Launch game").clicked() {
                launch = true;
            }
            if theme::secondary_button(ui, "View status").clicked() {
                status = true;
            }
            if theme::secondary_button(ui, "Close").clicked() {
                ui.ctx().send_viewport_cmd(egui::ViewportCommand::Close);
            }
        });

        if launch {
            if let Err(err) = launch_game() {
                self.error = Some(err);
            }
        }
        if status {
            self.screen = Screen::Status;
            self.refresh_status();
        }
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let now = ctx.input(|i| i.time);

        while let Ok(msg) = self.rx.try_recv() {
            self.handle(msg, now);
        }

        if let (Some(start), Some(done)) = (self.glow_start, self.pending_done.clone()) {
            if now - start >= 1.0 {
                self.screen = Screen::Done;
                self.done = Some(done);
                self.pending_done = None;
                self.glow_start = None;
            } else {
                ctx.request_repaint_after(Duration::from_millis(16));
            }
        }
        if self.job.is_some() || self.loading_release {
            ctx.request_repaint_after(Duration::from_millis(100));
        }

        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(theme::BG))
            .show(ui, |ui| {
                theme::paint_backdrop(ui);
                egui::ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        ui.add_space(34.0);
                        ui.horizontal(|ui| {
                            let available = ui.available_width();
                            let content = 820.0_f32.min(available - 48.0).max(320.0);
                            let side = ((available - content) / 2.0).max(24.0);
                            ui.add_space(side);
                            ui.vertical(|ui| {
                                ui.set_width(content);
                                self.top_bar(ui);
                                ui.add_space(6.0);
                                ui.separator();
                                ui.add_space(14.0);
                                self.error_banner(ui);
                                match self.screen {
                                    Screen::Find => self.screen_find(ui),
                                    Screen::Migration => self.screen_migration(ui),
                                    Screen::Status => self.screen_status(ui),
                                    Screen::Progress => self.screen_progress(ui, now),
                                    Screen::Done => self.screen_done(ui),
                                }
                                ui.add_space(30.0);
                            });
                        });
                    });
            });
    }
}

fn info_row(ui: &mut egui::Ui, label: &str, value: &str, color: Color32) {
    ui.label(theme::muted(label, 14.0));
    ui.label(
        RichText::new(value)
            .font(egui::FontId::new(15.0, egui::FontFamily::Proportional))
            .color(color),
    );
    ui.end_row();
}

fn launch_game() -> std::result::Result<(), String> {
    const URL: &str = "steam://rungameid/4150720";
    #[cfg(windows)]
    let mut command = {
        let mut command = std::process::Command::new("cmd");
        command.args(["/C", "start", "", URL]);
        command
    };
    #[cfg(not(windows))]
    let mut command = {
        let mut command = std::process::Command::new("xdg-open");
        command.arg(URL);
        command
    };
    command
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("Could not open Steam: {e}"))
}
