//! The eframe/egui app: Find game → Status → progress → Done.

#[cfg(target_os = "linux")]
mod desktop;
mod theme;
mod wordmark;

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
    InstalledPreview {
        generation: u64,
        result: std::result::Result<String, String>,
    },
    Progress(String, f32),
}

const ICON: &[u8] = include_bytes!("../../../brand/png/pandemonium-256.png");

pub fn run() -> eframe::Result<()> {
    #[cfg(target_os = "linux")]
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        if let Err(error) = desktop::register() {
            eprintln!("Could not register Wayland icon: {error}");
        }
    }
    let viewport = egui::ViewportBuilder::default()
        .with_app_id("PandemoniumInstaller")
        .with_resizable(true)
        .with_inner_size([1040.0, 734.0])
        .with_min_inner_size([720.0, 520.0])
        .with_title("Pandemonium Installer")
        .with_icon(eframe::icon_data::from_png_bytes(ICON).expect("embedded installer icon"));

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

// Work in OS logical pixels, before egui zoom. Leave ordinary window sizes
// at native DPI and quantize resize steps to avoid rebuilding fonts per pixel.
fn window_scale(size: egui::Vec2) -> f32 {
    let compact = (size.x / 900.).min(size.y / 670.).min(1.);
    let roomy = (size.x / 1100.).min(size.y / 780.);
    (compact.max(roomy).clamp(0.8, 2.) * 40.).round() / 40.
}

struct App {
    auto_scale: f32,
    logo: wordmark::Wordmark,
    screen: Screen,
    games: Vec<GameInstall>,
    notes: Vec<String>,
    game: Option<GameInstall>,
    latest: Option<LoadedRelease>,
    latest_error: Option<String>,
    loading_release: bool,
    status: Option<Status>,
    legacy: Option<crate::legacy::LegacyInstall>,
    installed_preview: Option<String>,
    installed_preview_loading: bool,
    installed_preview_error: Option<String>,
    installed_preview_generation: u64,
    tx: Sender<Msg>,
    rx: Receiver<Msg>,
    job: Option<Job>,
    progress: f32,
    stage: String,
    error: Option<String>,
    completion_note: Option<String>,
    completed_at: Option<f64>,
    removal_progress: f32,
    confirm_uninstall: bool,
    confirm_migration: bool,
}

impl App {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        theme::setup(&cc.egui_ctx);
        let (tx, rx) = mpsc::channel();
        let found = discovery::discover();
        let mut app = Self {
            auto_scale: 1.,
            logo: wordmark::Wordmark::new(&cc.egui_ctx),
            screen: Screen::Find,
            games: found.games,
            notes: found.notes,
            game: None,
            latest: None,
            latest_error: None,
            loading_release: false,
            status: None,
            legacy: None,
            installed_preview: None,
            installed_preview_loading: false,
            installed_preview_error: None,
            installed_preview_generation: 0,
            tx,
            rx,
            job: None,
            progress: 0.0,
            stage: String::new(),
            error: None,
            completion_note: None,
            completed_at: None,
            removal_progress: 0.,
            confirm_uninstall: false,
            confirm_migration: false,
        };
        if app.games.len() == 1 {
            app.select_game(app.games[0].clone());
        }
        app
    }

    fn spawn_installed_preview(&mut self) {
        let Some(game) = self.game.clone() else {
            self.installed_preview = None;
            self.installed_preview_loading = false;
            self.installed_preview_error = None;
            return;
        };
        self.installed_preview_generation = self.installed_preview_generation.wrapping_add(1);
        let generation = self.installed_preview_generation;
        self.installed_preview = None;
        self.installed_preview_loading = true;
        self.installed_preview_error = None;
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let result = crate::installed::inspect_installed(
                &game.root,
                &crate::installed::InstalledOptions::default(),
            )
            .map(|view| crate::installed::preview_installed(&view))
            .map_err(|err| err.to_string());
            let _ = tx.send(Msg::InstalledPreview { generation, result });
        });
    }

    fn select_game(&mut self, game: GameInstall) {
        self.legacy = crate::legacy::detect(&game.root);
        self.game = Some(game);
        self.spawn_installed_preview();
        self.screen = if self.legacy.is_some() {
            Screen::Migration
        } else {
            Screen::Status
        };
        self.error = None;
        self.completion_note = None;
        self.completed_at = None;
        self.removal_progress = 0.;
        self.confirm_uninstall = false;
        self.confirm_migration = false;
        self.refresh_status();
        if self.latest.is_none() && !self.loading_release {
            self.spawn_release();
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

    fn spawn_release(&mut self) {
        if self.loading_release || self.job.is_some() {
            return;
        }
        self.loading_release = true;
        self.latest_error = None;
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let result = release::load_latest(false).map_err(|e| e.to_string());
            let _ = tx.send(Msg::Release(result));
        });
    }

    fn begin_job(&mut self, job: Job) {
        self.screen = Screen::Progress;
        self.job = Some(job);
        self.progress = 0.0;
        self.stage = "Preparing".to_owned();
        self.error = None;
        self.completion_note = None;
        self.completed_at = None;
        self.removal_progress = 0.;
    }

    fn start_install(&mut self) {
        let (Some(game), Some(loaded)) = (self.game.clone(), self.latest.clone()) else {
            self.error =
                Some("No release information yet. Check your connection and try again.".to_owned());
            return;
        };
        self.begin_job(Job::Install);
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
        self.begin_job(Job::Uninstall);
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
        self.begin_job(Job::Migration);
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

    fn complete(&mut self, now: f64, note: Option<String>) {
        self.progress = 1.;
        self.stage = "Done".into();
        self.completed_at = Some(now);
        self.completion_note = note;
        self.refresh_status();
        self.spawn_installed_preview();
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
            Msg::Installed(Ok(_)) => self.complete(now, None),
            Msg::Installed(Err(err)) | Msg::Uninstalled(Err(err)) => {
                self.screen = Screen::Status;
                self.error = Some(err);
                self.refresh_status();
            }
            Msg::Uninstalled(Ok(report)) => {
                let mut notes = Vec::new();
                if let Some(leftover) = report.override_leftover.filter(|_| cfg!(target_os = "linux")) {
                    notes.push(format!(
                        "Proton prefix/user.reg was missing. Remove {leftover} from user.reg if the prefix is recreated."
                    ));
                }
                if !report.preserved.is_empty() {
                    notes.push(format!("Preserved modified/foreign file(s): {}", report.preserved.join(", ")));
                }
                let note = (!notes.is_empty()).then(|| notes.join(" "));
                self.complete(now, note);
            }
            Msg::Migrated(Ok(backup)) => {
                self.legacy = None;
                self.complete(
                    now,
                    Some(format!("Legacy backup: {}", backup.backup_dir.display())),
                );
            }
            Msg::Migrated(Err(err)) => {
                self.screen = Screen::Migration;
                self.error = Some(err);
            }
            Msg::InstalledPreview { generation, result } => {
                if generation == self.installed_preview_generation {
                    self.installed_preview_loading = false;
                    match result {
                        Ok(preview) => {
                            self.installed_preview = Some(preview);
                            self.installed_preview_error = None;
                        }
                        Err(err) => {
                            self.installed_preview = None;
                            self.installed_preview_error = Some(err);
                        }
                    }
                }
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
                if !self.games.iter().any(|g| g.root == game.root) {
                    self.games.push(game.clone());
                }
                self.select_game(game);
            }
            Err(err) => self.error = Some(err),
        }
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
        ui.label(theme::semibold("FIND YOUR GAME", 26.0));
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
                    "Choose the game folder manually, or install the game in Steam and scan again.",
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
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if theme::primary_button(ui, "Use this folder").clicked() {
                                chosen = Some(index);
                            }
                        });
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

        ui.label(theme::semibold("LEGACY LOADER DETECTED", 26.0));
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

        ui.horizontal(|ui| {
            ui.set_height(42.);
            ui.label(theme::semibold("GAME PATH", 15.0).color(theme::PINK_SOFT));
            let path = game.root.display().to_string();
            ui.add_sized(
                [ui.available_width() - 160., 38.],
                egui::Label::new(theme::body(&path, 15.)).truncate(),
            )
            .on_hover_text(path);
            if theme::secondary_button(ui, "Change folder").clicked() {
                self.browse_game();
            }
        });
        ui.add_space(6.);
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
                    #[cfg(target_os = "linux")]
                    let message = "This removes the loader and restores any Proton override it changed. Your mods and settings will stay in place.";
                    #[cfg(not(target_os = "linux"))]
                    let message = "This removes the loader. Your mods and settings will stay in place.";
                    ui.label(theme::body(message, 15.0));
                    ui.add_space(10.0);
                    ui.horizontal_wrapped(|ui| {
                        if theme::danger_button(ui, "Yes, uninstall").clicked() {
                            self.start_uninstall();
                        }
                        if theme::secondary_button(ui, "Cancel").clicked() {
                            self.confirm_uninstall = false;
                        }
                    });
                });
            return;
        }

        // Reserve room for the card margins, action row and bottom frame.
        let panel_height =
            (ui.ctx().content_rect().height() - (ui.cursor().top() - ui.max_rect().top()) - 150.)
                .max(245.);
        ui.columns(2, |columns| {
            theme::card(&mut columns[0], |ui| {
                ui.set_min_height(panel_height);
                theme::section(ui, "Status & configuration");
                egui::ScrollArea::vertical()
                    .id_salt("status_details")
                    .max_height(panel_height - 46.)
                    .show(ui, |ui| {
                        egui::Grid::new("status_grid")
                            .num_columns(2)
                            .max_col_width(ui.available_width() - 125.)
                            .spacing([12.0, 6.0])
                            .show(ui, |ui| {
                                info_row(
                                    ui,
                                    "Build",
                                    game.build_id.as_deref().unwrap_or("unknown"),
                                    theme::TEXT,
                                );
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
                                    (None, None) if self.loading_release => {
                                        "Checking...".to_owned()
                                    }
                                    (None, None) => "Unknown".to_owned(),
                                };
                                info_row(ui, "Latest release", &latest, theme::TEXT);

                                #[cfg(target_os = "linux")]
                                {
                                    let (text, color) = match status.override_set {
                                        Some(true) => ("version = native,builtin", theme::GOOD),
                                        Some(false) if status.override_expected => {
                                            ("Missing - run Repair", theme::DANGER)
                                        }
                                        Some(false) => ("Not set", theme::MUTED),
                                        None => {
                                            ("Prefix not found - start the game once", theme::MUTED)
                                        }
                                    };
                                    info_row(ui, "Proton override", text, color);
                                }

                                let declared = &status.compatibility.declared;
                                let compat = if declared.starts_with('{') {
                                    status.compatibility_text().to_string()
                                } else {
                                    format!("{} · {declared}", status.compatibility_text())
                                };
                                let compat_color = match status.compatibility.compatible {
                                    Some(true) => theme::GOOD,
                                    Some(false) => theme::DANGER,
                                    None => theme::TEXT,
                                };
                                info_row(ui, "Compatibility", &compat, compat_color)
                                    .on_hover_text(declared);

                                if let Some(latest) = &self.latest {
                                    if let Some(api) = &latest.release.api {
                                        let version = api
                                            .as_str()
                                            .map(str::to_owned)
                                            .unwrap_or_else(|| api.to_string());
                                        info_row(ui, "Loader API", &version, theme::TEXT);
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

                        if self.installed_preview_loading {
                            ui.add_space(10.0);
                            ui.label(theme::muted(
                                "Scanning installed external entries (read-only, background)...",
                                12.5,
                            ));
                        } else if let Some(err) = &self.installed_preview_error {
                            ui.add_space(10.0);
                            ui.label(theme::muted(
                                format!("Installed external preview unavailable: {err}"),
                                12.5,
                            ));
                        } else if let Some(preview) = &self.installed_preview {
                            ui.add_space(10.0);
                            egui::CollapsingHeader::new("Before launch: installed external mods (read-only)")
                                .id_salt("installed_preview")
                                .show(ui, |ui| {
                                    egui::ScrollArea::vertical()
                                        .id_salt("installed_preview_scroll")
                                        .max_height(180.0)
                                        .show(ui, |ui| {
                                            ui.label(theme::muted(preview, 12.5));
                                        });
                                });
                        }

                        if !status.missing.is_empty() {
                            ui.add_space(8.0);
                            ui.label(theme::muted(
                                "Repair reinstalls the missing files listed below.",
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
            });

            theme::card(&mut columns[1], |ui| {
                ui.set_min_height(panel_height);
                theme::section(ui, "Release notes");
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
                    }
                });

                if let Some(err) = &self.latest_error {
                    ui.add_space(6.0);
                    ui.label(theme::muted(
                        format!("Latest release unavailable: {err}"),
                        13.0,
                    ));
                }
                if let Some(notes) = self
                    .latest
                    .as_ref()
                    .and_then(|latest| latest.release.notes.as_deref())
                    .map(str::trim)
                    .filter(|notes| !notes.is_empty())
                {
                    ui.add_space(6.0);
                    egui::ScrollArea::vertical()
                        .max_height(panel_height - 108.)
                        .show(ui, |ui| {
                            ui.label(theme::body(notes, 15.0));
                        });
                } else if self.latest.is_some() {
                    ui.label(theme::muted("No notes for this release.", 15.));
                }
            });
        });
        ui.add_space(14.0);
        let mut start_install = false;
        let mut start_uninstall = false;

        let release_ready = self.latest.is_some() && !self.loading_release;
        ui.horizontal(|ui| {
            let label = if !status.installed() {
                "Install"
            } else if status.needs_repair() {
                "Repair"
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
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let label = if self.loading_release {
                    "Checking..."
                } else if self.latest_error.is_some() {
                    "Retry release check"
                } else {
                    "Check again"
                };
                ui.add_enabled_ui(!self.loading_release, |ui| {
                    if theme::secondary_button(ui, label).clicked() {
                        self.spawn_release();
                    }
                });
            });
        });

        if !release_ready {
            ui.add_space(4.0);
            ui.label(theme::muted(
                if self.loading_release {
                    "Checking for a release..."
                } else {
                    "Check your connection and retry the release check."
                },
                13.0,
            ));
        }

        if start_install {
            self.start_install();
        } else if start_uninstall {
            self.confirm_uninstall = true;
        }
    }

    fn screen_progress(&self, ui: &mut egui::Ui, progress: f32) {
        // Phase boundaries follow the callbacks in install.rs and legacy.rs.
        let (heading, steps): (&str, &[(f32, &str)]) = match self.job {
            Some(Job::Uninstall) => (
                "Removing Pandemonium",
                &[(0., "Prepare"), (0.02, "Remove files"), (0.86, "Clean up")],
            ),
            Some(Job::Migration) => (
                "Moving the legacy loader",
                &[
                    (0., "Prepare"),
                    (0.20, "Back up proxy"),
                    (0.55, "Back up loader"),
                ],
            ),
            _ => (
                "Installing Pandemonium",
                &[
                    (0., "Prepare"),
                    (0.03, "Load files"),
                    (0.53, "Verify"),
                    (0.70, "Install"),
                    (0.92, "Configure"),
                ],
            ),
        };

        ui.vertical_centered(|ui| {
            ui.label(theme::semibold(heading, 26.));
            ui.label(
                theme::semibold(format!("{:.0}%", progress * 100.), 36.).color(theme::PINK_SOFT),
            );
        });
        ui.add_space(10.);
        theme::card(ui, |ui| {
            let current = steps
                .partition_point(|(start, _)| *start <= progress)
                .saturating_sub(1);
            let spacing = ui.spacing().item_spacing.x;
            ui.columns(steps.len(), |columns| {
                for (i, (column, (_, label))) in columns.iter_mut().zip(steps).enumerate() {
                    let complete = i < current || progress >= 1.;
                    let active = i == current && !complete;
                    let color = if complete {
                        theme::PINK
                    } else if active {
                        theme::PINK_SOFT
                    } else {
                        theme::BORDER
                    };
                    let (track, _) = column.allocate_exact_size(
                        egui::vec2(column.available_width(), 18.),
                        egui::Sense::hover(),
                    );
                    let center = track.center();
                    let painter = column.painter();
                    let half = (track.width() + spacing) * 0.5;
                    if i > 0 {
                        painter.hline(
                            center.x - half..=center.x,
                            center.y,
                            Stroke::new(1.5, color),
                        );
                    }
                    if i + 1 < steps.len() {
                        painter.hline(
                            center.x..=center.x + half,
                            center.y,
                            Stroke::new(1.5, if complete { theme::PINK } else { theme::BORDER }),
                        );
                    }
                    painter.circle(
                        center,
                        6.,
                        if complete { color } else { theme::CARD },
                        Stroke::new(2., color),
                    );
                    if active {
                        painter.circle_filled(center, 2.5, color);
                    }
                    column.vertical_centered(|ui| {
                        ui.label(theme::semibold(*label, 16.).color(if active {
                            color
                        } else if complete {
                            theme::TEXT
                        } else {
                            theme::MUTED
                        }));
                    });
                }
            });
            ui.separator();
            egui::Grid::new("activity")
                .num_columns(2)
                .spacing([20., 7.])
                .max_col_width(ui.available_width() - 122.)
                .show(ui, |ui| {
                    let task = if self.job == Some(Job::Uninstall)
                        && self.completed_at.is_some()
                        && progress < 1.
                    {
                        "Keeping Mods and settings"
                    } else {
                        &self.stage
                    };
                    info_row(ui, "Current task", task, theme::TEXT);
                    if let Some(game) = &self.game {
                        info_row(
                            ui,
                            "Game folder",
                            &game.root.display().to_string(),
                            theme::TEXT,
                        );
                    }
                });
        });
    }

    fn screen_done(&mut self, ui: &mut egui::Ui) {
        ui.add_space(38.);
        ui.vertical_centered(|ui| {
            ui.label(theme::semibold("100%", 36.).color(theme::PINK_SOFT));
            if let Some(note) = &self.completion_note {
                ui.label(theme::body(note, 16.));
            }
        });
        ui.add_space(32.);
        ui.vertical_centered(|ui| {
            ui.allocate_ui_with_layout(
                egui::vec2(ui.available_width().min(540.), 46.),
                egui::Layout::top_down(egui::Align::Center),
                |ui| {
                    ui.columns(3, |columns| {
                        columns[0].vertical_centered(|ui| {
                            if self.job == Some(Job::Install) {
                                if theme::primary_button(ui, "Launch game").clicked() {
                                    self.error = launch_game().err();
                                }
                            } else if theme::primary_button(ui, "Back to installer").clicked() {
                                self.error = None;
                                self.screen = Screen::Status;
                                self.refresh_status();
                            }
                        });
                        columns[1].vertical_centered(|ui| {
                            if theme::secondary_button(ui, "Open Mods folder").clicked() {
                                if let Some(game) = &self.game {
                                    self.error = open_mods_folder(&game.root).err();
                                }
                            }
                        });
                        columns[2].vertical_centered(|ui| {
                            if theme::secondary_button(ui, "Close").clicked() {
                                ui.ctx().send_viewport_cmd(egui::ViewportCommand::Close);
                            }
                        });
                    });
                },
            );
        });
        self.error_banner(ui);
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let now = ctx.input(|i| i.time);
        let scale = window_scale(ctx.content_rect().size() * ctx.zoom_factor());
        if scale != self.auto_scale {
            // Keep any user-selected zoom relative to the automatic scale.
            ctx.set_zoom_factor(ctx.zoom_factor() * scale / self.auto_scale);
            self.auto_scale = scale;
        }

        let entering = matches!(self.screen, Screen::Progress | Screen::Done);
        let phase =
            ctx.animate_bool_with_time(egui::Id::unique("progress_transition"), entering, 0.44);
        let showing_progress = phase >= 0.5;
        // The worker is already running. Keep the outgoing view intact until
        // it fades away, even if a short job has already queued its result.
        if !entering || showing_progress {
            if entering {
                self.confirm_migration = false;
                self.confirm_uninstall = false;
            }
            while let Ok(msg) = self.rx.try_recv() {
                self.handle(msg, now);
            }
        }
        // A fast uninstall can deliver every file callback in one frame.
        // Ease the display toward real progress without slowing the worker.
        let removing = self.job == Some(Job::Uninstall);
        let progress = if removing {
            let dt = ctx.input(|i| i.stable_dt);
            self.removal_progress = drain_progress(self.removal_progress, self.progress, dt);
            if self.removal_progress < self.progress {
                ctx.request_repaint();
            }
            self.removal_progress
        } else {
            self.progress
        };
        if let Some(start) = self.completed_at {
            if self.screen == Screen::Progress && progress >= 1. && now - start >= 0.55 {
                self.screen = Screen::Done;
            }
        }
        let finish = ctx.animate_bool_with_time(
            egui::Id::unique("completion_fade"),
            self.screen == Screen::Done,
            0.36,
        );
        let visible = if showing_progress {
            if finish >= 0.5 || (!entering && self.completed_at.is_some()) {
                Screen::Done
            } else {
                Screen::Progress
            }
        } else if entering {
            if self.job == Some(Job::Migration) {
                Screen::Migration
            } else {
                Screen::Status
            }
        } else {
            self.job = None;
            self.screen
        };
        if self.screen == Screen::Progress || self.loading_release {
            ctx.request_repaint_after(Duration::from_millis(100));
        }

        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(theme::BG))
            .show(ui, |ui| {
                theme::paint_backdrop(ui);
                egui::ScrollArea::vertical()
                    .id_salt(showing_progress)
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        ui.add_space(18.0);
                        ui.horizontal(|ui| {
                            let available = ui.available_width();
                            let content = 1080.0_f32.min(available - 90.0).max(320.0);
                            let side = ((available - content) / 2.0).max(24.0);
                            ui.add_space(side);
                            ui.vertical(|ui| {
                                ui.set_width(content);
                                let expansion =
                                    smoothstep(egui::remap_clamp(phase, 0.18..=1., 0.0..=1.));
                                ui.vertical_centered(|ui| {
                                    let fill = if removing {
                                        1. - progress
                                    } else {
                                        ctx.animate_value_with_time(
                                            egui::Id::unique("wordmark_fill"),
                                            self.progress,
                                            0.12,
                                        )
                                    };
                                    self.logo.draw(
                                        ui,
                                        fill,
                                        expansion,
                                        showing_progress,
                                        now as f32,
                                    );
                                });
                                let fade = if phase == 1. { finish } else { phase };
                                if (fade > 0. && fade < 1.) || (phase == 0. && entering) {
                                    ui.disable();
                                    ui.set_opacity(smoothstep(egui::remap_clamp(
                                        (fade - 0.5).abs(),
                                        0.08..=0.5,
                                        0.0..=1.,
                                    )));
                                }
                                if !showing_progress {
                                    if ui.ctx().content_rect().height() >= 710. {
                                        ui.add_space(6.0);
                                        ui.separator();
                                        ui.add_space(14.0);
                                    }
                                    self.error_banner(ui);
                                }
                                match visible {
                                    Screen::Find => self.screen_find(ui),
                                    Screen::Migration => self.screen_migration(ui),
                                    Screen::Status => self.screen_status(ui),
                                    Screen::Progress => {
                                        self.screen_progress(ui, progress);
                                    }
                                    Screen::Done => self.screen_done(ui),
                                }
                                if self.screen != visible {
                                    ctx.request_repaint();
                                }
                                ui.add_space(18.0);
                            });
                        });
                    });
            });
    }
}

fn drain_progress(displayed: f32, actual: f32, dt: f32) -> f32 {
    (displayed + dt.min(0.1) / 1.6).min(actual)
}

fn smoothstep(t: f32) -> f32 {
    t * t * (3. - 2. * t)
}

fn info_row(ui: &mut egui::Ui, label: &str, value: &str, color: Color32) -> egui::Response {
    ui.label(theme::muted(label, 14.0));
    let response = ui.label(
        RichText::new(value)
            .font(egui::FontId::new(15.0, egui::FontFamily::Proportional))
            .color(color),
    );
    ui.end_row();
    response
}

fn ensure_mods_folder(root: &std::path::Path) -> Result<std::path::PathBuf, String> {
    let mods = root.join("Mods");
    if let Err(err) = std::fs::create_dir(&mods) {
        if !mods.is_dir() {
            return Err(format!("Could not create {}: {err}", mods.display()));
        }
    }
    Ok(mods)
}

fn open_mods_folder(root: &std::path::Path) -> Result<(), String> {
    let mods = ensure_mods_folder(root)?;
    #[cfg(windows)]
    let opener = "explorer.exe";
    #[cfg(not(windows))]
    let opener = "xdg-open";
    std::process::Command::new(opener)
        .arg(&mods)
        .spawn()
        .map(|_| ())
        .map_err(|err| format!("Could not open {}: {err}", mods.display()))
}

fn launch_game() -> std::result::Result<(), String> {
    const URL: &str = "steam://rungameid/4150720";
    #[cfg(windows)]
    let mut command = {
        let mut command = std::process::Command::new("cmd");
        use std::os::windows::process::CommandExt;
        command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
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

#[test]
fn automatic_scale_fits_both_dimensions_and_respects_native_size() {
    use egui::vec2;
    assert_eq!(window_scale(vec2(1040., 734.)), 1.);
    assert_eq!(window_scale(vec2(720., 520.)), 0.8);
    assert_eq!(window_scale(vec2(720., 1200.)), 0.8);
    assert_eq!(window_scale(vec2(1920., 520.)), 0.8);
    assert!(window_scale(vec2(1440., 1000.)) > 1.);
    assert_eq!(window_scale(vec2(3840., 2160.)), 2.);
}

#[test]
fn removal_animation_follows_the_worker_and_drains_even_for_instant_success() {
    let mut displayed = 0.;
    for _ in 0..60 {
        displayed = drain_progress(displayed, 0.25, 1. / 60.);
    }
    assert_eq!(displayed, 0.25);
    displayed = 0.;
    for _ in 0..48 {
        displayed = drain_progress(displayed, 1., 1. / 60.);
    }
    assert!((displayed - 0.5).abs() < 0.001);
    for _ in 0..50 {
        displayed = drain_progress(displayed, 1., 1. / 60.);
    }
    assert_eq!(1. - displayed, 0.);
}

#[test]
fn mods_shortcut_creates_only_the_game_level_directory_and_preserves_contents() {
    use std::fs;
    let root = std::env::temp_dir().join(format!("pand game {}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let mods = ensure_mods_folder(&root).unwrap();
    assert_eq!(mods, root.join("Mods"));
    fs::write(mods.join("existing"), "keep").unwrap();
    assert_eq!(ensure_mods_folder(&root).unwrap(), mods);
    assert_eq!(fs::read_to_string(mods.join("existing")).unwrap(), "keep");
    fs::remove_dir_all(&root).unwrap();
    assert!(ensure_mods_folder(&root).is_err());
}
