//! The control panel: a dark, glassy egui theme and the window with every setting.

use game_toolkit::prelude::egui::{
    self, Align2, Color32, CornerRadius, FontId, Margin, RichText, Stroke, TextStyle, Vec2,
};

use crate::camera::{OrbitCamera, Preset};
use crate::settings::{Interior, Settings, WindowStyle};

/// Warm lamp-light amber, the theme's accent.
const ACCENT: Color32 = Color32::from_rgb(255, 184, 92);

/// Panel background: deep blue-black, opaque so widgets read over a bright daytime scene.
const PANEL_FILL: Color32 = Color32::from_rgb(14, 16, 24);

/// Secondary text: hints and units.
const MUTED: Color32 = Color32::from_rgb(140, 146, 162);

/// Install the demo's look on `ctx`: dark glass panels, rounded corners, amber accents and
/// roomier spacing than egui's defaults. Call once.
pub fn install_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.window_fill = PANEL_FILL;
    visuals.panel_fill = PANEL_FILL;
    visuals.window_corner_radius = CornerRadius::same(14);
    visuals.window_stroke = Stroke::new(1.0, Color32::from_rgba_premultiplied(255, 255, 255, 18));
    visuals.window_shadow = egui::Shadow {
        offset: [0, 8],
        blur: 28,
        spread: 0,
        color: Color32::from_black_alpha(140),
    };
    visuals.extreme_bg_color = Color32::from_rgb(8, 9, 14);
    visuals.selection.bg_fill = ACCENT.linear_multiply(0.85);
    visuals.selection.stroke = Stroke::new(1.0, Color32::from_rgb(30, 20, 8));
    visuals.hyperlink_color = ACCENT;
    visuals.slider_trailing_fill = true;

    let radius = CornerRadius::same(8);
    for w in [
        &mut visuals.widgets.noninteractive,
        &mut visuals.widgets.inactive,
        &mut visuals.widgets.hovered,
        &mut visuals.widgets.active,
        &mut visuals.widgets.open,
    ] {
        w.corner_radius = radius;
    }

    visuals.widgets.inactive.bg_fill = Color32::from_rgb(34, 38, 52);
    visuals.widgets.inactive.weak_bg_fill = Color32::from_rgb(30, 33, 46);
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0, Color32::from_rgb(58, 64, 84));
    visuals.widgets.hovered.bg_fill = Color32::from_rgb(48, 54, 74);
    visuals.widgets.hovered.weak_bg_fill = Color32::from_rgb(44, 49, 68);
    visuals.widgets.hovered.bg_stroke = Stroke::new(1.0, ACCENT.linear_multiply(0.6));
    visuals.widgets.active.bg_fill = ACCENT;
    visuals.widgets.active.weak_bg_fill = ACCENT.linear_multiply(0.8);

    ctx.set_visuals(visuals);
    ctx.all_styles_mut(|style| {
        style.spacing.item_spacing = Vec2::new(10.0, 8.0);
        style.spacing.button_padding = Vec2::new(10.0, 5.0);
        style.spacing.slider_width = 170.0;
        style.spacing.window_margin = Margin::same(16);
        style
            .text_styles
            .insert(TextStyle::Body, FontId::proportional(14.0));
        style
            .text_styles
            .insert(TextStyle::Button, FontId::proportional(14.0));
        style
            .text_styles
            .insert(TextStyle::Small, FontId::proportional(11.5));
        style
            .text_styles
            .insert(TextStyle::Heading, FontId::proportional(22.0));
    });
}

/// Show the control panel and the frame-rate badge. Returns the camera preset clicked, if
/// any, for the caller to apply with the tower's current size.
pub fn show(
    ctx: &egui::Context,
    settings: &mut Settings,
    camera: &mut OrbitCamera,
    fps: f32,
) -> Option<Preset> {
    let mut preset = None;
    // Fit short windows: scroll the sections rather than run off the screen.
    let max_height = ctx.content_rect().height() - 120.0;
    egui::Window::new("window-shader")
        .title_bar(false)
        .resizable(false)
        .anchor(Align2::LEFT_TOP, [16.0, 16.0])
        .default_width(300.0)
        .show(ctx, |ui| {
            header(ui);
            egui::ScrollArea::vertical()
                .max_height(max_height)
                .min_scrolled_height(max_height)
                .show(ui, |ui| {
                    section(ui, "Time of day", |ui| time_section(ui, settings));
                    section(ui, "Rooms", |ui| rooms_section(ui, settings));
                    section(ui, "Tower", |ui| tower_section(ui, settings));
                    section(ui, "Camera", |ui| preset = camera_section(ui, camera));
                    section(ui, "Behind the trick", |ui| debug_section(ui, settings));
                });
        });
    fps_badge(ctx, fps);

    preset
}

/// Title, subtitle and the one-line explanation of the effect.
fn header(ui: &mut egui::Ui) {
    ui.label(
        RichText::new("Interior Mapping")
            .heading()
            .strong()
            .color(Color32::WHITE),
    );
    ui.label(
        RichText::new("Every facade is one flat quad. The rooms are ray-traced per pixel.")
            .small()
            .color(MUTED),
    );
    ui.add_space(4.0);
}

/// A collapsible group with an accent-coloured title, open by default.
fn section(ui: &mut egui::Ui, title: &str, body: impl FnOnce(&mut egui::Ui)) {
    ui.separator();
    egui::CollapsingHeader::new(RichText::new(title).strong().color(ACCENT))
        .default_open(true)
        .show(ui, body);
}

/// Clock slider and day-cycle toggle.
fn time_section(ui: &mut egui::Ui, s: &mut Settings) {
    ui.horizontal(|ui| {
        ui.label(
            RichText::new(s.clock())
                .monospace()
                .size(20.0)
                .color(Color32::WHITE),
        );
        ui.label(RichText::new(day_phase(s.time_of_day)).color(MUTED));
    });
    ui.add(egui::Slider::new(&mut s.time_of_day, 0.0..=0.9999).show_value(false));
    ui.checkbox(&mut s.animate_time, "Run the day cycle");
}

/// Name of the part of the day, for the clock's caption.
fn day_phase(t: f32) -> &'static str {
    match t {
        t if t < 0.22 => "night",
        t if t < 0.32 => "dawn",
        t if t < 0.70 => "day",
        t if t < 0.80 => "dusk",
        _ => "night",
    }
}

/// Floor plan, lamps, glass, furniture, curtains and the seed.
fn rooms_section(ui: &mut egui::Ui, s: &mut Settings) {
    ui.add(
        egui::Slider::new(&mut s.open_plan, 0.0..=1.0)
            .text("open plan")
            .show_value(false),
    );
    ui.add(
        egui::Slider::new(&mut s.doors, 0.0..=1.0)
            .text("doors")
            .show_value(false),
    );
    ui.add(
        egui::Slider::new(&mut s.lights_on, 0.0..=1.0)
            .text("lights on")
            .show_value(false),
    );
    ui.add(
        egui::Slider::new(&mut s.reflectivity, 0.0..=1.0)
            .text("glass")
            .show_value(false),
    );
    ui.horizontal_wrapped(|ui| {
        ui.toggle_value(&mut s.furniture, "Furniture");
        ui.toggle_value(&mut s.curtains, "Curtains");
        ui.toggle_value(&mut s.people, "People");
    });
    ui.checkbox(&mut s.lights_follow_clock, "Lamps follow the clock");
    ui.horizontal(|ui| {
        ui.label(
            RichText::new(format!("seed {}", s.seed))
                .monospace()
                .color(MUTED),
        );
        if ui.button("New tenants").clicked() {
            s.seed = s.seed.wrapping_mul(2_654_435_761).wrapping_add(97) % 100_000;
        }
    });
}

/// Window style and grid of the tower, and the block around it.
fn tower_section(ui: &mut egui::Ui, s: &mut Settings) {
    ui.horizontal_wrapped(|ui| {
        for style in WindowStyle::ALL {
            ui.selectable_value(&mut s.window_style, style, style.label());
        }
    });
    ui.add(egui::Slider::new(&mut s.floors, 1..=30).text("storeys"));
    ui.add(egui::Slider::new(&mut s.columns_x, 1..=16).text("front windows"));
    ui.add(egui::Slider::new(&mut s.columns_z, 1..=16).text("side windows"));
    ui.add(
        egui::Slider::new(&mut s.balconies, 0.0..=1.0)
            .text("balconies")
            .show_value(false),
    );
    ui.horizontal(|ui| {
        ui.toggle_value(&mut s.city, "City block");
        ui.toggle_value(&mut s.shops, "Shops");
    });
}

/// Preset buttons, auto-orbit and field of view. Returns the preset clicked.
fn camera_section(ui: &mut egui::Ui, cam: &mut OrbitCamera) -> Option<Preset> {
    let mut picked = None;
    ui.horizontal(|ui| {
        for p in Preset::ALL {
            if ui.button(p.label()).clicked() {
                picked = Some(p);
            }
        }
    });
    ui.horizontal(|ui| {
        ui.checkbox(&mut cam.auto_orbit, "Orbit");
        ui.add_enabled(
            cam.auto_orbit,
            egui::Slider::new(&mut cam.orbit_speed, -0.3..=0.3).show_value(false),
        );
    });
    ui.add(
        egui::Slider::new(&mut cam.fov_deg, 20.0..=90.0)
            .text("fov")
            .suffix("°"),
    );
    ui.label(
        RichText::new("Drag to orbit, right-drag to pan up, scroll to zoom.")
            .small()
            .color(MUTED),
    );

    picked
}

/// Switches that take the illusion apart.
fn debug_section(ui: &mut egui::Ui, s: &mut Settings) {
    ui.horizontal_wrapped(|ui| {
        for mode in Interior::ALL {
            ui.selectable_value(&mut s.interior, mode, mode.label());
        }
    });
    ui.checkbox(&mut s.wireframe, "Show the triangles");
    ui.label(
        RichText::new(
            "Flat shows the same room as a decal on the glass. The atlas is the classic \
             cubemap trick: cheaper, but rooms no longer connect.",
        )
        .small()
        .color(MUTED),
    );
}

/// Frames per second in a small pill at the top right.
fn fps_badge(ctx: &egui::Context, fps: f32) {
    egui::Area::new(egui::Id::unique("fps"))
        .anchor(Align2::RIGHT_TOP, [-16.0, 16.0])
        .interactable(false)
        .show(ctx, |ui| {
            egui::Frame::new()
                .fill(PANEL_FILL)
                .corner_radius(CornerRadius::same(255))
                .inner_margin(Margin::symmetric(12, 6))
                .show(ui, |ui| {
                    ui.label(
                        RichText::new(format!("{fps:.0} fps"))
                            .monospace()
                            .color(ACCENT),
                    );
                });
        });
}
