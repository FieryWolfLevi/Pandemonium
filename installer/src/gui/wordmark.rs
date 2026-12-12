//! Use the shipped export of brand/wordmark.svg, including the scroll and crest.
use eframe::egui::{self, Color32, ColorImage, Rect, TextureHandle, Ui, pos2, vec2};

pub struct Wordmark {
    full: TextureHandle,
    empty: TextureHandle,
}

impl Wordmark {
    pub fn new(ctx: &egui::Context) -> Self {
        let mut icon = eframe::icon_data::from_png_bytes(include_bytes!(
            "../../../brand/png/wordmark-installer-1200.png"
        ))
        .expect("embedded wordmark");
        let texture = |name, pixels: &[u8]| {
            let image = ColorImage::from_rgba_unmultiplied(
                [icon.width as usize, icon.height as usize],
                pixels,
            );
            ctx.load_texture(name, image, egui::TextureOptions::LINEAR)
        };
        let full = texture("wordmark", &icon.rgba);
        // Only mute the title band. The engraved surround and subtitle stay intact.
        for row in icon
            .rgba
            .chunks_exact_mut(icon.width as usize * 4)
            .take(450)
            .skip(192)
        {
            for pixel in row.chunks_exact_mut(4) {
                if pixel[0].saturating_sub(pixel[1]) > 12 {
                    let shade = pixel[0] / 3;
                    pixel[..3].copy_from_slice(&[shade, shade * 3 / 4, shade]);
                }
            }
        }
        Self {
            full,
            empty: texture("empty wordmark", &icon.rgba),
        }
    }

    pub fn draw(
        &self,
        ui: &mut Ui,
        progress: f32,
        expansion: f32,
        expanded_layout: bool,
        time: f32,
    ) {
        let height = ui.ctx().content_rect().height();
        let aspect = self.full.aspect_ratio();
        let small = ((height - 505.) * aspect)
            .clamp(180., 490.)
            .min(ui.available_width());
        let large = ((height - 330.) * aspect)
            .clamp(300., 800.)
            .min(ui.available_width());
        let width = egui::lerp(small..=large, expansion);
        let progress = egui::lerp(1.0..=progress, expansion);
        // Change the layout only when the panels are transparent. The painted
        // crest can grow independently without moving the controls below it.
        let slot_width = if expanded_layout { large } else { small };
        let (slot, _) =
            ui.allocate_exact_size(vec2(slot_width, slot_width / aspect), egui::Sense::hover());
        let rect = Rect::from_min_size(
            pos2(slot.center().x - width / 2., slot.top()),
            vec2(width, width / aspect),
        );
        if progress >= 1.0 || progress <= 0.0 {
            let texture = if progress >= 1.0 {
                &self.full
            } else {
                &self.empty
            };
            ui.painter().image(
                texture.id(),
                rect,
                Rect::from_min_max(pos2(0., 0.), pos2(1., 1.)),
                Color32::WHITE,
            );
            return;
        }

        // Split each strip at the liquid surface in texture space. Both halves
        // sample the same coordinates so the letters never move or double up.
        let mut dry = egui::Mesh::with_texture(self.empty.id());
        let mut wet = egui::Mesh::with_texture(self.full.id());
        for i in 0..160 {
            let x = i as f32 / 160.;
            let wave = (x * 26. + time * 3.).sin() + 0.5 * (x * 47. - time * 4.).sin();
            let level = (450. - 258. * progress) / 702. + wave * 0.04 * progress.min(1. - progress);
            for (mesh, top, bottom) in [(&mut dry, 0., level), (&mut wet, level, 1.)] {
                let uv = Rect::from_min_max(pos2(x, top), pos2((i + 1) as f32 / 160., bottom));
                let dst = Rect::from_min_max(
                    rect.lerp_inside(uv.min.to_vec2()),
                    rect.lerp_inside(uv.max.to_vec2()),
                );
                mesh.add_rect_with_uv(dst, uv, Color32::WHITE);
            }
        }
        ui.painter().add(dry);
        ui.painter().add(wet);
        ui.ctx()
            .request_repaint_after(std::time::Duration::from_millis(33));
    }
}
