//! The PANDEMONIUM progress wordmark: dim outline, filled left-to-right,
//! with a short glow pulse at 100%.

use eframe::egui::{self, Align2, Color32, FontId, Rect, Stroke, Ui};

use super::theme;

const WORD: &str = "PANDEMONIUM";

/// Draw the wordmark and reserve its space.
///
/// `progress` is 0..=1. `glow` is an optional 0..=1 pulse phase used on
/// completion; the caller animates it and requests repaints.
pub fn progress_wordmark(ui: &mut Ui, progress: f32, glow: Option<f32>) {
    let progress = progress.clamp(0.0, 1.0);
    let avail = ui.available_width().clamp(200.0, 900.0);
    let family = theme::cinzel_family();

    let base_size = 120.0;
    let measured = ui.painter().layout_no_wrap(
        WORD.to_owned(),
        FontId::new(base_size, family.clone()),
        Color32::WHITE,
    );
    let scale = avail / measured.size().x.max(1.0);
    let size = (base_size * scale).clamp(18.0, 190.0);
    let font = FontId::new(size, family);
    let galley = ui
        .painter()
        .layout_no_wrap(WORD.to_owned(), font.clone(), Color32::WHITE);

    let cell = egui::vec2(avail, galley.size().y * 1.18 + 18.0);
    let (rect, _) = ui.allocate_exact_size(cell, egui::Sense::hover());
    let text_pos = egui::pos2(
        rect.center().x - galley.size().x / 2.0,
        rect.center().y - galley.size().y / 2.0,
    );

    let painter = ui.painter();
    let outline = Color32::from_rgb(0x40, 0x2e, 0x3b);
    let inner = Color32::from_rgb(0x1e, 0x16, 0x20);
    for (dx, dy) in [
        (-1.8, 0.0),
        (1.8, 0.0),
        (0.0, -1.8),
        (0.0, 1.8),
        (-1.25, -1.25),
        (1.25, -1.25),
        (-1.25, 1.25),
        (1.25, 1.25),
    ] {
        painter.text(
            text_pos + egui::vec2(dx, dy),
            Align2::LEFT_TOP,
            WORD,
            font.clone(),
            outline,
        );
    }
    painter.text(text_pos, Align2::LEFT_TOP, WORD, font.clone(), inner);

    if progress > 0.0 {
        let clip = Rect::from_min_max(
            rect.min,
            egui::pos2(rect.left() + rect.width() * progress, rect.max.y),
        );
        let filled = painter.with_clip_rect(clip);
        filled.text(text_pos, Align2::LEFT_TOP, WORD, font.clone(), theme::PINK);
        // A thin lighter top edge sells the "filled in" look.
        filled.text(
            text_pos + egui::vec2(0.0, -1.0),
            Align2::LEFT_TOP,
            WORD,
            font.clone(),
            Color32::from_rgba_unmultiplied(255, 138, 190, 90),
        );
        // Bright leading edge.
        let edge_x = rect.left() + rect.width() * progress;
        filled.line_segment(
            [
                egui::pos2(edge_x, rect.top() + rect.height() * 0.2),
                egui::pos2(edge_x, rect.bottom() - rect.height() * 0.2),
            ],
            Stroke::new(1.3, Color32::from_rgba_unmultiplied(255, 160, 205, 120)),
        );

        if let Some(phase) = glow {
            let pulse = (phase * std::f32::consts::PI).sin().max(0.0);
            if pulse > 0.01 {
                let alpha = (92.0 * pulse) as u8;
                let glow_color = Color32::from_rgba_unmultiplied(255, 46, 138, alpha);
                let glow_painter = painter.with_clip_rect(clip);
                for radius in [2.0f32, 4.0, 7.0] {
                    for (dx, dy) in [
                        (-radius, 0.0),
                        (radius, 0.0),
                        (0.0, -radius),
                        (0.0, radius),
                        (-radius * 0.7, -radius * 0.7),
                        (radius * 0.7, -radius * 0.7),
                        (-radius * 0.7, radius * 0.7),
                        (radius * 0.7, radius * 0.7),
                    ] {
                        glow_painter.text(
                            text_pos + egui::vec2(dx, dy),
                            Align2::LEFT_TOP,
                            WORD,
                            font.clone(),
                            glow_color,
                        );
                    }
                }
            }
        }
    }
}
