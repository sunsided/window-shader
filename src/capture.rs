//! Headless-ish verification: render a few frames from a fixed view, save one, quit.

use game_toolkit::prelude::Context;

use crate::camera::{OrbitCamera, Preset};
use crate::settings::{Interior, Settings, WindowStyle};

/// Frame on which the screenshot is requested; earlier frames let the pipelines warm up.
const SHOT_FRAME: u32 = 40;

/// Frame on which the app quits, after the screenshot frame was presented.
const QUIT_FRAME: u32 = 44;

/// A one-shot screenshot run configured from the environment.
#[derive(Debug)]
pub struct Capture {
    /// Where to write the PNG.
    path: String,
    /// Camera preset to shoot from.
    preset: Preset,
    /// Time of day to shoot at, if given.
    time_of_day: Option<f32>,
    /// Show the debug view: triangles outlined, interior mapping off.
    debug: bool,
    /// Window style to shoot, if given.
    style: Option<WindowStyle>,
    /// Interior mode to shoot, if given.
    interior: Option<Interior>,
    /// Frames seen so far.
    frame: u32,
}

impl Capture {
    /// A capture when `WINDOW_SHADER_SCREENSHOT` is set. `WINDOW_SHADER_PRESET` and
    /// `WINDOW_SHADER_TIME` pick the view and time, and `WINDOW_SHADER_DEBUG` (any value)
    /// turns on the debug view, `WINDOW_SHADER_STYLE` (`modern`, `altbau`, `arched`,
    /// `gruenderzeit`) the window style, `WINDOW_SHADER_INTERIOR` (`flat`, `traced`,
    /// `atlas`) the interior mode; unknown or unparsable values fall back to
    /// the corner preset and the default time.
    pub fn from_env() -> Option<Self> {
        let path = std::env::var("WINDOW_SHADER_SCREENSHOT").ok()?;
        let preset = std::env::var("WINDOW_SHADER_PRESET")
            .ok()
            .and_then(|name| Preset::from_name(&name))
            .unwrap_or(Preset::Corner);
        let time_of_day = std::env::var("WINDOW_SHADER_TIME")
            .ok()
            .and_then(|t| t.parse().ok());

        Some(Self {
            path,
            preset,
            time_of_day,
            debug: std::env::var_os("WINDOW_SHADER_DEBUG").is_some(),
            style: std::env::var("WINDOW_SHADER_STYLE")
                .ok()
                .and_then(|name| WindowStyle::from_name(&name)),
            interior: std::env::var("WINDOW_SHADER_INTERIOR")
                .ok()
                .and_then(|name| Interior::from_name(&name)),
            frame: 0,
        })
    }

    /// Fix the view for the shot: the preset, the time, and no orbiting.
    pub fn configure(&self, settings: &mut Settings, camera: &mut OrbitCamera) {
        if let Some(t) = self.time_of_day {
            settings.time_of_day = t.rem_euclid(1.0);
        }

        if let Some(style) = self.style {
            settings.window_style = style;
        }

        if let Some(interior) = self.interior {
            settings.interior = interior;
        }

        if self.debug {
            settings.wireframe = true;
            settings.interior = Interior::Flat;
        }

        camera.apply_preset(self.preset, settings.building_extent());
        camera.auto_orbit = false;
    }

    /// Count a frame; request the screenshot and quit when their frames come.
    pub fn tick(&mut self, ctx: &mut Context) {
        self.frame += 1;
        if self.frame == SHOT_FRAME {
            ctx.gfx.request_screenshot(&self.path);
        }

        if self.frame >= QUIT_FRAME {
            ctx.quit();
        }
    }
}
