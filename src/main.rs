//! Interior mapping demo: a city block whose facades are flat quads, yet every window shows a
//! furnished room with depth, parallax and its own lamp, from any angle.
//!
//! The technique (as in Marvel's Spider-Man and the Matrix Awakens city) traces each view
//! ray into a virtual box behind the glass in the fragment shader; see `scene.wgsl`.
//!
//! Set `WINDOW_SHADER_SCREENSHOT=out.png` to save one frame and quit, optionally with
//! `WINDOW_SHADER_PRESET` (`street`, `oblique`, `corner`, `aerial`) and
//! `WINDOW_SHADER_TIME` (time of day in `[0, 1)`), `WINDOW_SHADER_STYLE`,
//! `WINDOW_SHADER_INTERIOR` and `WINDOW_SHADER_DEBUG` (triangles on, interior mapping off).

#![forbid(unsafe_code)]

mod camera;
mod capture;
mod city;
mod panel;
mod renderer;
mod settings;

use game_toolkit::prelude::*;

use crate::camera::OrbitCamera;
use crate::capture::Capture;
use crate::city::{Building, MAX_BUILDINGS};
use crate::renderer::{BuildingGpu, Globals, Renderer, Scene};
use crate::settings::{CELL_HEIGHT, CELL_WIDTH, DAY_SECONDS, Interior, Settings};

/// The demo's state between frames.
struct App {
    /// egui integration; the panel draws through it.
    ui: Ui,
    /// Sky, ground and tower pipelines.
    renderer: Renderer,
    /// Where the viewer stands.
    camera: OrbitCamera,
    /// Everything the panel edits.
    settings: Settings,
    /// Seconds since start, for animated details such as TV flicker.
    elapsed: f32,
    /// Frames per second, smoothed over about half a second.
    fps: f32,
    /// One-shot screenshot run, when requested through the environment.
    capture: Option<Capture>,
}

impl Game for App {
    fn init(ctx: &mut Context) -> Result<Self> {
        let ui = Ui::new(&ctx.gfx)?;
        panel::install_theme(&ui.ctx);
        let mut settings = Settings::default();
        let mut camera = OrbitCamera::default();
        let capture = Capture::from_env();
        if let Some(c) = &capture {
            c.configure(&mut settings, &mut camera);
        }

        Ok(Self {
            ui,
            renderer: Renderer::new(ctx.gfx.device(), ctx.gfx.queue()),
            camera,
            settings,
            elapsed: 0.0,
            fps: 60.0,
            capture,
        })
    }

    fn raw_window_event(&mut self, _ctx: &mut Context, event: &winit::event::WindowEvent) -> bool {
        self.ui.on_window_event(event)
    }

    fn update(&mut self, ctx: &mut Context, dt: f32) {
        if ctx.input.key_pressed(Key::Escape) {
            ctx.quit();
        }

        self.elapsed += dt;
        if dt > 0.0 {
            self.fps += (1.0 / dt - self.fps) * (dt * 2.0).min(1.0);
        }

        if self.settings.animate_time {
            self.settings.time_of_day = (self.settings.time_of_day + dt / DAY_SECONDS).fract();
        }

        let extent = self.settings.building_extent();
        self.camera
            .set_obstacles(city::layout(&self.settings).iter().skip(1).map(|b| {
                let [x, z] = b.centre;
                let [hw, hd] = b.half;
                [x - hw, z - hd, x + hw, z + hd, b.height()]
            }));
        if !self.ui.ctx.egui_wants_pointer_input() {
            self.camera.handle_input(&ctx.input, extent);
        }

        self.camera.update(dt, extent);
        self.camera.apply(&mut ctx.gfx.camera3d);

        if let Some(capture) = &mut self.capture {
            capture.tick(ctx);
        }
    }

    fn render(&mut self, ctx: &mut Context, frame: &mut Frame) {
        let city = city::layout(&self.settings);
        let globals = self.globals(&ctx.gfx.camera3d, &city);
        let scene = Scene {
            buildings: u32::try_from(city.len()).expect("at most MAX_BUILDINGS buildings"),
            balconies: self.settings.balconies > 0.0,
            bake_atlas: self.settings.interior == Interior::Atlas,
        };
        frame.custom(&mut ctx.gfx, |pass| {
            self.renderer.draw(pass, &globals, scene);
        });

        let (settings, camera, fps) = (&mut self.settings, &mut self.camera, self.fps);
        let mut preset = None;
        self.ui.run(&mut ctx.gfx, frame, |ectx| {
            preset = panel::show(ectx, settings, camera, fps);
        });
        if let Some(p) = preset {
            self.camera.apply_preset(p, self.settings.building_extent());
        }
    }
}

impl App {
    /// The shader's uniforms for this frame, from the settings, the camera `cam` and the
    /// buildings of `city`.
    fn globals(&self, cam: &Camera3D, city: &[Building]) -> Globals {
        let s = &self.settings;
        let [forward, right, up] = self.camera.basis();
        let tan_half = (cam.fov_y * 0.5).tan();
        let sun = s.sun_direction();
        let daylight = s.daylight();
        let flag = |on: bool| if on { 1.0 } else { 0.0 };
        let mut buildings = [BuildingGpu::default(); MAX_BUILDINGS];
        for (gpu, b) in buildings.iter_mut().zip(city) {
            *gpu = building_gpu(b);
        }

        #[expect(
            clippy::cast_precision_loss,
            reason = "at most MAX_BUILDINGS, exact in f32"
        )]
        let count = city.len().min(MAX_BUILDINGS) as f32;

        Globals {
            view_proj: cam.view_proj(),
            eye: with_w(cam.eye, self.elapsed),
            cam_right: with_w(right, tan_half * cam.aspect),
            cam_up: with_w(up, tan_half),
            cam_fwd: with_w(forward, 1.4 - 0.4 * daylight),
            sun: with_w(sun, daylight),
            cell: [CELL_WIDTH, CELL_HEIGHT, s.time_of_day, s.lights_on],
            look: [
                s.reflectivity,
                flag(s.furniture),
                flag(s.curtains),
                flag(s.wireframe),
            ],
            mode: [
                s.interior.shader_index(),
                s.doors,
                count,
                flag(s.lights_follow_clock),
            ],
            extra: [flag(s.people), 0.0, 0.0, 0.0],
            buildings,
        }
    }
}

/// `b` laid out for the shader.
fn building_gpu(b: &Building) -> BuildingGpu {
    #[expect(
        clippy::cast_precision_loss,
        reason = "the seed is masked to 24 bits, exact in f32; it only perturbs a hash"
    )]
    let seed = (b.seed & 0x00FF_FFFF) as f32;
    let flag = |on: bool| if on { 1.0 } else { 0.0 };

    BuildingGpu {
        place: [b.centre[0], b.centre[1], b.half[0], b.half[1]],
        shape: [b.height(), seed, b.style.shader_index(), b.open_plan],
        floors: [b.ground, flag(b.shops), b.balconies, 0.0],
    }
}

/// `v` extended by a fourth component `w`.
fn with_w(v: [f32; 3], w: f32) -> [f32; 4] {
    [v[0], v[1], v[2], w]
}

/// Open the window and run the demo until Escape or the window closes.
fn main() -> Result<()> {
    #[cfg(not(target_arch = "wasm32"))]
    env_logger::init();

    run::<App>(AppConfig {
        title: "window-shader · interior mapping".into(),
        width: 1440,
        height: 900,
        msaa_samples: 4,
        // Buildings hide one another through the depth test; without a format the toolkit
        // attaches no depth buffer at all.
        depth_format: Some(wgpu::TextureFormat::Depth24Plus),
        // Web: render into the page's full-window canvas, and fetch no asset manifest (the
        // demo has no files to load).
        canvas_id: Some("window-shader".into()),
        web_css_size: true,
        web_preload: Some(Vec::new()),
        ..Default::default()
    })
}
