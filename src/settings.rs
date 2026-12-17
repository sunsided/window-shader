//! What the control panel edits: the tower, its rooms, the light and the debug views.

/// Width of one window cell along the facade, in metres. Rooms are this wide.
pub const CELL_WIDTH: f32 = 3.6;

/// Height of one storey, in metres.
pub const CELL_HEIGHT: f32 = 3.2;

/// Every user-facing knob of the demo, read by the renderer each frame.
#[derive(Clone, Debug)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "independent panel toggles, each bound to its own checkbox"
)]
pub struct Settings {
    /// Time of day in `[0, 1)`: 0 is midnight, 0.25 sunrise, 0.5 noon, 0.75 sunset.
    pub time_of_day: f32,
    /// Advance [`Self::time_of_day`] on its own, a full day every [`DAY_SECONDS`].
    pub animate_time: bool,
    /// Chance, in `[0, 1]`, that a 2x2 block of the floor plan merges into larger rooms
    /// spanning several windows.
    pub open_plan: f32,
    /// Chance, in `[0, 1]`, that an interior wall segment has a door.
    pub doors: f32,
    /// Fraction of rooms with their lamp switched on, in `[0, 1]`.
    pub lights_on: f32,
    /// How strongly the glass mirrors the sky, in `[0, 1]`; scaled further by Fresnel.
    pub reflectivity: f32,
    /// Ray-trace furniture inside the rooms.
    pub furniture: bool,
    /// Hang curtains and blinds behind some windows.
    pub curtains: bool,
    /// How the rooms behind the glass are drawn.
    pub interior: Interior,
    /// Residents switch their lamps on at dusk and off at bedtime, each room on its own
    /// schedule, and shops light up during opening hours. Off, [`Self::lights_on`] alone
    /// decides.
    pub lights_follow_clock: bool,
    /// A silhouette of a resident walks about in some lit rooms.
    pub people: bool,
    /// Surround the tower with a block of eight neighbours across the streets.
    pub city: bool,
    /// Shops with wide display windows on the ground floor of most buildings.
    pub shops: bool,
    /// Fraction of windows above the ground floor with a balcony, in `[0, 1]`.
    pub balconies: f32,
    /// Outline the triangles of every face, to show the facades are flat quads.
    pub wireframe: bool,
    /// Picks a different set of rooms: wallpaper, layout, lamps. Any value.
    pub seed: u32,
    /// Window columns on the front and back facades. At least 1.
    pub columns_x: u32,
    /// Window columns on the side facades. At least 1.
    pub columns_z: u32,
    /// Storeys. At least 1.
    pub floors: u32,
    /// Shape of the windows and the look of the facade.
    pub window_style: WindowStyle,
}

/// Window shape and facade of the tower.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum WindowStyle {
    /// Wide rectangles in a concrete facade, mullions per window.
    #[default]
    Modern,
    /// Tall Berlin casements with a T or + frame, stucco lintels, pastel plaster.
    Altbau,
    /// Round-top windows with fan glazing and keystones.
    Arched,
    /// Altbau, with arched windows on the ground and top floors.
    Gruenderzeit,
    /// Exposed brick (a generated texture) with soldier-course lintels over Altbau windows.
    Brick,
}

/// How the rooms behind the glass are drawn.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Interior {
    /// No interior mapping: the back wall as a flat decal on the glass, which is what the
    /// effect replaces.
    Flat,
    /// Every room ray-traced through the floor plan, doors and neighbouring rooms included.
    #[default]
    Traced,
    /// Classic interior cubemaps: each room shows one of a few prebaked rooms, looked up by
    /// direction from an atlas. Cheaper, but rooms no longer connect across windows.
    Atlas,
}

impl Interior {
    /// Every mode, in panel order.
    pub const ALL: [Self; 3] = [Self::Flat, Self::Traced, Self::Atlas];

    /// Label shown in the panel.
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Flat => "Flat decal",
            Self::Traced => "Traced",
            Self::Atlas => "Cubemap atlas",
        }
    }

    /// Parse a mode from `flat`, `traced` or `atlas`, ignoring case.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|m| {
            m.label()
                .split_whitespace()
                .any(|w| w.eq_ignore_ascii_case(name))
        })
    }

    /// The mode's index for the shader (`mode.x` in `scene.wgsl`).
    #[must_use]
    pub fn shader_index(self) -> f32 {
        match self {
            Self::Flat => 0.0,
            Self::Traced => 1.0,
            Self::Atlas => 2.0,
        }
    }
}

impl WindowStyle {
    /// Every style, in panel order.
    pub const ALL: [Self; 5] = [
        Self::Modern,
        Self::Altbau,
        Self::Arched,
        Self::Gruenderzeit,
        Self::Brick,
    ];

    /// Label shown in the panel.
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Modern => "Modern",
            Self::Altbau => "Altbau",
            Self::Arched => "Arched",
            Self::Gruenderzeit => "Gründerzeit",
            Self::Brick => "Brick",
        }
    }

    /// Parse a style from its label, ignoring case; `gruenderzeit` also matches.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        if name.eq_ignore_ascii_case("gruenderzeit") {
            return Some(Self::Gruenderzeit);
        }

        Self::ALL
            .into_iter()
            .find(|s| s.label().eq_ignore_ascii_case(name))
    }

    /// The style's index for the shader (`mode.z` in `scene.wgsl`).
    #[must_use]
    pub fn shader_index(self) -> f32 {
        match self {
            Self::Modern => 0.0,
            Self::Altbau => 1.0,
            Self::Arched => 2.0,
            Self::Gruenderzeit => 3.0,
            Self::Brick => 4.0,
        }
    }
}

/// Length of a full simulated day while [`Settings::animate_time`] is on, in seconds.
pub const DAY_SECONDS: f32 = 90.0;

impl Default for Settings {
    fn default() -> Self {
        Self {
            time_of_day: 0.83,
            animate_time: false,
            open_plan: 0.5,
            doors: 0.6,
            lights_on: 0.7,
            reflectivity: 0.6,
            furniture: true,
            curtains: true,
            interior: Interior::default(),
            lights_follow_clock: true,
            people: false,
            city: true,
            shops: true,
            balconies: 0.25,
            wireframe: false,
            seed: 7,
            columns_x: 7,
            columns_z: 5,
            floors: 10,
            window_style: WindowStyle::default(),
        }
    }
}

impl Settings {
    /// Half the tower's extent along x and z, and its height, in metres.
    #[must_use]
    pub fn building_extent(&self) -> [f32; 3] {
        [
            cells(self.columns_x) * CELL_WIDTH * 0.5,
            cells(self.columns_z) * CELL_WIDTH * 0.5,
            ground_height(self.window_style, self.shops) + (cells(self.floors) - 1.0) * CELL_HEIGHT,
        ]
    }

    /// Unit vector from the ground towards the sun for [`Self::time_of_day`]: rising in the
    /// east (+x) at 0.25, highest at noon, setting in the west at 0.75.
    #[must_use]
    pub fn sun_direction(&self) -> [f32; 3] {
        let angle = (self.time_of_day - 0.25) * std::f32::consts::TAU;
        let v = [angle.cos(), angle.sin() * 0.85, 0.45];
        let len = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
        [v[0] / len, v[1] / len, v[2] / len]
    }

    /// Daylight in `[0, 1]`: 0 at night, 1 once the sun is well above the horizon.
    #[must_use]
    pub fn daylight(&self) -> f32 {
        smoothstep(-0.12, 0.2, self.sun_direction()[1])
    }

    /// Time of day as `HH:MM`, for the panel.
    #[must_use]
    pub fn clock(&self) -> String {
        let minutes = clock_minutes(self.time_of_day);
        format!("{:02}:{:02}", minutes / 60, minutes % 60)
    }
}

/// Height of the ground storey of a building in `style`, in metres: taller under shops and
/// in the historic styles, whose ground floors held shops and workshops.
#[must_use]
pub fn ground_height(style: WindowStyle, shops: bool) -> f32 {
    if shops {
        4.4
    } else if style == WindowStyle::Modern {
        CELL_HEIGHT
    } else {
        4.2
    }
}

/// Whole minutes since midnight for a time of day in `[0, 1)`, wrapping at 24 h.
fn clock_minutes(time_of_day: f32) -> u32 {
    let wrapped = time_of_day.rem_euclid(1.0);
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "wrapped is in [0, 1), so the product is in [0, 1440)"
    )]
    let minutes = (wrapped * 1440.0) as u32;

    minutes.min(1439)
}

/// A cell count as a float, never below one.
pub fn cells(n: u32) -> f32 {
    #[expect(
        clippy::cast_precision_loss,
        reason = "counts are tiny, far below 2^24"
    )]
    let n = n.max(1) as f32;

    n
}

/// GLSL's `smoothstep`: 0 below `a`, 1 above `b`, a smooth cubic between.
fn smoothstep(a: f32, b: f32, x: f32) -> f32 {
    let t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Noon is bright with the sun high, midnight dark with the sun below the horizon.
    #[test]
    fn sun_follows_the_clock() {
        let mut s = Settings {
            time_of_day: 0.5,
            ..Settings::default()
        };
        assert!(s.sun_direction()[1] > 0.8);
        assert!(s.daylight() > 0.99);

        s.time_of_day = 0.0;
        assert!(s.sun_direction()[1] < -0.8);
        assert!(s.daylight() < 0.01);
    }

    /// The clock wraps and never shows 24:00.
    #[test]
    fn clock_formats_and_wraps() {
        let s = |t| Settings {
            time_of_day: t,
            ..Settings::default()
        };
        assert_eq!(s(0.5).clock(), "12:00");
        assert_eq!(s(0.999_999).clock(), "23:59");
        assert_eq!(s(1.25).clock(), "06:00");
    }
}
