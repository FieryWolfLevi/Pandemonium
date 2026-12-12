//! Brand styling: embedded fonts, chalk backdrop, frame and widget helpers.

use std::sync::Arc;

use eframe::egui::{self, Color32, FontFamily, FontId, Response, RichText, Stroke, StrokeKind, Ui};

// The brand fonts are embedded so the single binary is self-contained.
const OSWALD: &[u8] = include_bytes!("../../../brand/fonts/Oswald.ttf");
const OSWALD_SEMIBOLD: &[u8] = include_bytes!("../../../brand/fonts/Oswald-SemiBold.ttf");

pub const PINK: Color32 = Color32::from_rgb(0xff, 0x2e, 0x8a);
pub const PINK_SOFT: Color32 = Color32::from_rgb(0xff, 0x7a, 0xb4);
pub const PINK_DIM: Color32 = Color32::from_rgb(0x8a, 0x1e, 0x50);
pub const BG: Color32 = Color32::from_rgb(0x0d, 0x0b, 0x10);
pub const BG_SOFT: Color32 = Color32::from_rgb(0x13, 0x10, 0x16);
pub const CARD: Color32 = Color32::from_rgb(0x18, 0x14, 0x1d);
pub const BORDER: Color32 = Color32::from_rgb(0x56, 0x44, 0x50);
pub const TEXT: Color32 = Color32::from_rgb(0xe9, 0xe1, 0xe8);
pub const MUTED: Color32 = Color32::from_rgb(0xbc, 0xaf, 0xba);
pub const GOOD: Color32 = Color32::from_rgb(0x7a, 0xd6, 0x9a);
pub const DANGER: Color32 = Color32::from_rgb(0xff, 0x6b, 0x7a);

const SEMIBOLD_FAMILY: &str = "Oswald SemiBold";

pub fn body(text: impl Into<String>, size: f32) -> RichText {
    RichText::new(text)
        .font(FontId::new(size, FontFamily::Proportional))
        .color(TEXT)
}

pub fn muted(text: impl Into<String>, size: f32) -> RichText {
    RichText::new(text)
        .font(FontId::new(size, FontFamily::Proportional))
        .color(MUTED)
}

pub fn semibold(text: impl Into<String>, size: f32) -> RichText {
    RichText::new(text)
        .font(FontId::new(size, FontFamily::Name(SEMIBOLD_FAMILY.into())))
        .color(TEXT)
}

pub fn setup(ctx: &egui::Context) {
    install_fonts(ctx);

    let mut style = (*ctx.style_of(egui::Theme::Dark)).clone();
    style.visuals = egui::Visuals::dark();
    style.visuals.panel_fill = BG;
    style.visuals.window_fill = CARD;
    style.visuals.faint_bg_color = BG_SOFT;
    style.visuals.extreme_bg_color = Color32::from_rgb(0x08, 0x06, 0x0a);
    style.visuals.override_text_color = Some(TEXT);
    style.visuals.hyperlink_color = PINK;
    style.visuals.selection.bg_fill = Color32::from_rgb(0x58, 0x18, 0x3c);
    style.visuals.selection.stroke = Stroke::new(1.0, PINK_SOFT);
    style.visuals.widgets.noninteractive.bg_fill = CARD;
    style.visuals.widgets.noninteractive.bg_stroke = Stroke::new(1.0, BORDER);
    style.visuals.widgets.noninteractive.fg_stroke = Stroke::new(1.0, TEXT);
    style.visuals.widgets.inactive.bg_fill = BG_SOFT;
    style.visuals.widgets.inactive.weak_bg_fill = BG_SOFT;
    style.visuals.widgets.inactive.bg_stroke = Stroke::new(1.0, BORDER);
    style.visuals.widgets.inactive.fg_stroke = Stroke::new(1.0, TEXT);
    style.visuals.widgets.inactive.corner_radius = egui::CornerRadius::same(4);
    style.visuals.widgets.hovered.bg_fill = Color32::from_rgb(0x2a, 0x14, 0x23);
    style.visuals.widgets.hovered.weak_bg_fill = Color32::from_rgb(0x2a, 0x14, 0x23);
    style.visuals.widgets.hovered.bg_stroke = Stroke::new(1.0, PINK);
    style.visuals.widgets.hovered.fg_stroke = Stroke::new(1.0, Color32::WHITE);
    style.visuals.widgets.hovered.corner_radius = egui::CornerRadius::same(4);
    style.visuals.widgets.active.bg_fill = Color32::from_rgb(0x44, 0x16, 0x32);
    style.visuals.widgets.active.weak_bg_fill = Color32::from_rgb(0x44, 0x16, 0x32);
    style.visuals.widgets.active.bg_stroke = Stroke::new(1.0, PINK_SOFT);
    style.visuals.widgets.active.fg_stroke = Stroke::new(1.0, Color32::WHITE);
    style.visuals.widgets.active.corner_radius = egui::CornerRadius::same(4);
    style.visuals.widgets.open.bg_fill = BG_SOFT;

    style.spacing.item_spacing = egui::vec2(10.0, 9.0);
    style.spacing.button_padding = egui::vec2(16.0, 9.0);
    style.text_styles.insert(
        egui::TextStyle::Heading,
        FontId::new(32.0, FontFamily::Name(SEMIBOLD_FAMILY.into())),
    );
    style.text_styles.insert(
        egui::TextStyle::Body,
        FontId::new(17.0, FontFamily::Proportional),
    );
    style.text_styles.insert(
        egui::TextStyle::Button,
        FontId::new(17.0, FontFamily::Proportional),
    );
    style.text_styles.insert(
        egui::TextStyle::Small,
        FontId::new(13.0, FontFamily::Proportional),
    );
    style.text_styles.insert(
        egui::TextStyle::Monospace,
        FontId::new(14.0, FontFamily::Monospace),
    );
    ctx.set_theme(egui::Theme::Dark);
    ctx.set_style_of(egui::Theme::Dark, style);
}

fn install_fonts(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    fonts.font_data.insert(
        "oswald".to_owned(),
        Arc::new(egui::FontData::from_static(OSWALD)),
    );
    fonts.font_data.insert(
        "oswald-semibold".to_owned(),
        Arc::new(egui::FontData::from_static(OSWALD_SEMIBOLD)),
    );

    fonts.families.insert(
        FontFamily::Name(SEMIBOLD_FAMILY.into()),
        vec!["oswald-semibold".to_owned(), "oswald".to_owned()],
    );
    fonts
        .families
        .entry(FontFamily::Proportional)
        .or_default()
        .insert(0, "oswald".to_owned());

    ctx.set_fonts(fonts);
}

#[derive(Clone, Copy)]
enum ButtonKind {
    Primary,
    Secondary,
    Danger,
}

// The --brush outline in site/style.css, in its original 200 × 50 viewBox.
const BRUSH: &[(u8, u8)] = &[
    (6, 4),
    (30, 2),
    (58, 4),
    (90, 1),
    (122, 3),
    (150, 1),
    (176, 3),
    (195, 2),
    (197, 9),
    (193, 15),
    (199, 22),
    (194, 30),
    (198, 38),
    (195, 46),
    (170, 48),
    (140, 46),
    (110, 49),
    (80, 47),
    (50, 49),
    (22, 47),
    (4, 48),
    (6, 41),
    (1, 34),
    (5, 26),
    (1, 18),
    (5, 11),
];

fn brush_button(ui: &mut Ui, label: &str, kind: ButtonKind, enabled: bool) -> Response {
    // Let egui handle keyboard navigation, disabled text, sizing and accessibility.
    let background = ui.painter().add(egui::Shape::Noop);
    let response = ui.add_enabled(
        enabled,
        egui::Button::new(semibold(label, 16.).color(Color32::WHITE))
            .fill(Color32::TRANSPARENT)
            .stroke(Stroke::NONE)
            .min_size(egui::vec2(150., 46.)),
    );
    let active = response.hovered() || response.has_focus();
    let colors = match (kind, active) {
        _ if !enabled => [0x463843, 0x382934, 0x271c25],
        (ButtonKind::Primary, false) => [0xff3d7f, 0xec1561, 0xb80b49],
        (ButtonKind::Primary, true) => [0xff5c94, 0xff2a71, 0xd0105a],
        (ButtonKind::Secondary, false) => [0x594652, 0x392c38, 0x281e28],
        (ButtonKind::Secondary, true) => [0x98516f, 0x75334f, 0x552138],
        (ButtonKind::Danger, false) => [0xad364c, 0x87243a, 0x591326],
        (ButtonKind::Danger, true) => [0xda4457, 0xb02240, 0x891129],
    };
    let [top, mid, bottom] =
        colors.map(|rgb: u32| Color32::from_rgb((rgb >> 16) as u8, (rgb >> 8) as u8, rgb as u8));
    let rect = response.rect;
    let mut mesh = egui::Mesh::default();
    mesh.colored_vertex(rect.lerp_inside(egui::vec2(0.5, 0.55)), mid);
    for (i, &(x, y)) in BRUSH.iter().enumerate() {
        let t = egui::vec2(x as f32 / 200., y as f32 / 50.);
        let color = if t.y < 0.55 {
            top.lerp_to_gamma(mid, t.y / 0.55)
        } else {
            mid.lerp_to_gamma(bottom, (t.y - 0.55) / 0.45)
        };
        mesh.colored_vertex(rect.lerp_inside(t), color);
        mesh.add_triangle(0, i as u32 + 1, ((i + 1) % BRUSH.len()) as u32 + 1);
    }
    ui.painter().set(background, mesh);
    response
}

pub fn primary_button(ui: &mut Ui, label: &str) -> Response {
    primary_button_enabled(ui, label, true)
}

pub fn primary_button_enabled(ui: &mut Ui, label: &str, enabled: bool) -> Response {
    brush_button(ui, label, ButtonKind::Primary, enabled)
}

pub fn secondary_button(ui: &mut Ui, label: &str) -> Response {
    brush_button(ui, label, ButtonKind::Secondary, true)
}

pub fn danger_button(ui: &mut Ui, label: &str) -> Response {
    brush_button(ui, label, ButtonKind::Danger, true)
}

pub fn card<R>(ui: &mut Ui, add: impl FnOnce(&mut Ui) -> R) -> R {
    egui::Frame::NONE
        .fill(CARD)
        .stroke(Stroke::new(1.0, BORDER))
        .corner_radius(egui::CornerRadius::same(3))
        .inner_margin(egui::Margin::symmetric(18, 14))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add(ui)
        })
        .inner
}

/// Dark chalkboard with faint chalk scratches and a mauve glow.
pub fn paint_backdrop(ui: &Ui) {
    let rect = ui.max_rect();
    let painter = ui.painter();
    painter.rect_filled(rect, 0.0, BG);

    let glow_center = egui::pos2(rect.center().x, rect.top() + rect.height() * 0.18);
    for step in (1..=14).rev() {
        let t = step as f32 / 14.0;
        painter.circle_filled(
            glow_center,
            rect.width() * 0.62 * t,
            Color32::from_rgba_unmultiplied(104, 18, 62, 2),
        );
    }

    // Deterministic "chalk" scratches.
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let mut next = move || {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        ((state >> 33) as f32) / ((1u64 << 31) as f32)
    };
    for _ in 0..90 {
        let x = rect.left() + next() * rect.width();
        let y = rect.top() + next() * rect.height();
        let len = 6.0 + next() * 80.0;
        let dy = (next() - 0.5) * 14.0;
        let alpha = 2 + (next() * 6.0) as u8;
        painter.line_segment(
            [egui::pos2(x, y), egui::pos2(x + len, y + dy)],
            Stroke::new(0.7, Color32::from_rgba_unmultiplied(232, 222, 238, alpha)),
        );
    }
    for _ in 0..70 {
        let x = rect.left() + next() * rect.width();
        let y = rect.top() + next() * rect.height();
        let alpha = 3 + (next() * 8.0) as u8;
        painter.circle_filled(
            egui::pos2(x, y),
            0.7 + next() * 1.2,
            Color32::from_rgba_unmultiplied(236, 228, 240, alpha),
        );
    }

    paint_frame(ui);
}

fn paint_frame(ui: &Ui) {
    let rect = ui.max_rect().shrink(10.0);
    let painter = ui.painter();
    painter.rect_stroke(
        rect,
        egui::CornerRadius::same(8),
        Stroke::new(1.0, Color32::from_rgb(0x76, 0x60, 0x6a)),
        StrokeKind::Inside,
    );
    painter.rect_stroke(
        rect.shrink(4.0),
        egui::CornerRadius::same(6),
        Stroke::new(0.5, Color32::from_rgba_unmultiplied(255, 46, 138, 34)),
        StrokeKind::Inside,
    );
    for corner in [
        rect.left_top(),
        rect.right_top(),
        rect.left_bottom(),
        rect.right_bottom(),
    ] {
        painter.circle_filled(corner, 2.2, PINK_DIM);
        painter.circle_filled(corner, 1.0, PINK_SOFT);
    }
}

pub fn section(ui: &mut Ui, title: &str) {
    ui.vertical_centered(|ui| {
        ui.label(semibold(title.to_uppercase(), 18.));
    });
    let (line, _) =
        ui.allocate_exact_size(egui::vec2(ui.available_width(), 1.), egui::Sense::hover());
    ui.painter().rect_filled(line, 0., PINK_DIM);
}
