//! Orbit camera around the tower: drag to orbit, scroll to zoom, presets for good angles.

use game_toolkit::prelude::{Camera3D, Input, MouseButton};

/// Radians of orbit per pixel of mouse drag.
const DRAG_SPEED: f32 = 0.005;

/// Lowest the eye may go, in metres above the ground.
const MIN_EYE_HEIGHT: f32 = 1.2;

/// Closest the eye may get to the tower's walls, in metres.
const WALL_CLEARANCE: f32 = 2.5;

/// A camera circling the tower's vertical axis, looking at a point on that axis.
#[derive(Clone, Debug)]
pub struct OrbitCamera {
    /// Angle around the y axis in radians; 0 looks at the front (+z) facade.
    pub yaw: f32,
    /// Elevation in radians; positive looks down at the tower.
    pub pitch: f32,
    /// Distance from the eye to the look-at point, in metres.
    pub distance: f32,
    /// Height of the look-at point on the tower's axis, in metres.
    pub target_height: f32,
    /// Vertical field of view in degrees.
    pub fov_deg: f32,
    /// Circle the tower on its own.
    pub auto_orbit: bool,
    /// Speed of [`Self::auto_orbit`], in radians per second.
    pub orbit_speed: f32,
    /// Neighbouring buildings the eye must not enter, as boxes (min x, min z, max x, max z,
    /// height). Set with [`Self::set_obstacles`].
    obstacles: Vec<[f32; 5]>,
    /// Distance from the look-at point to the eye actually used. Eases towards
    /// [`Self::arm_limit`] in [`Self::update`], so orbiting past a neighbour glides rather
    /// than jumps. 0 until first set.
    arm: f32,
    /// [`Self::distance`], shortened when a neighbour stands in between. Recomputed by
    /// [`Self::constrain`].
    arm_limit: f32,
}

/// Camera positions that show the effect well, picked from the panel.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Preset {
    /// Standing at the foot of the tower, looking up past the corner.
    Street,
    /// Close to one facade at a steep angle: the side walls of each room show the most.
    Oblique,
    /// The whole tower from across the plaza.
    Corner,
    /// From above, looking down into the rooms.
    Aerial,
}

impl Preset {
    /// Every preset, in panel order.
    pub const ALL: [Self; 4] = [Self::Street, Self::Oblique, Self::Corner, Self::Aerial];

    /// Label shown on the preset's button.
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Street => "Street",
            Self::Oblique => "Oblique",
            Self::Corner => "Corner",
            Self::Aerial => "Aerial",
        }
    }

    /// Parse a preset from its lower-case label, for the command line.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL
            .into_iter()
            .find(|p| p.label().eq_ignore_ascii_case(name))
    }
}

impl Default for OrbitCamera {
    fn default() -> Self {
        let mut cam = Self {
            yaw: 0.0,
            pitch: 0.0,
            distance: 0.0,
            target_height: 0.0,
            fov_deg: 50.0,
            auto_orbit: true,
            orbit_speed: 0.05,
            obstacles: Vec::new(),
            arm: 0.0,
            arm_limit: 0.0,
        };
        cam.apply_preset(Preset::Corner, [12.6, 9.0, 32.0]);
        cam
    }
}

impl OrbitCamera {
    /// Jump to `preset` for a tower of `extent` (half x, half z, height).
    pub fn apply_preset(&mut self, preset: Preset, extent: [f32; 3]) {
        let reach = extent[0].hypot(extent[1]);
        let (yaw, pitch, distance, height) = match preset {
            Preset::Street => (0.7, -0.3, reach + 16.0, extent[2] * 0.6),
            Preset::Oblique => (1.05, 0.05, reach + 14.0, extent[2] * 0.3),
            Preset::Corner => (0.62, 0.12, reach * 2.6 + extent[2] * 0.6, extent[2] * 0.5),
            Preset::Aerial => (0.4, 0.75, reach * 2.4 + extent[2], extent[2] * 0.4),
        };
        self.yaw = yaw;
        self.pitch = pitch;
        self.distance = distance;
        self.target_height = height;
        self.constrain(extent);
        self.arm = self.arm_limit;
    }

    /// Orbit on left drag, raise and lower the look-at point on right drag, zoom on scroll.
    /// Call only when the UI does not want the pointer.
    pub fn handle_input(&mut self, input: &Input, extent: [f32; 3]) {
        let (dx, dy) = input.mouse_delta();
        if input.mouse_held(MouseButton::Left) {
            self.yaw -= dx * DRAG_SPEED;
            self.pitch += dy * DRAG_SPEED;
            self.auto_orbit = false;
        }

        if input.mouse_held(MouseButton::Right) {
            self.target_height += dy * self.distance * 0.002;
        }

        let scroll = input.scroll().1;
        if scroll != 0.0 {
            self.distance *= 0.9_f32.powf(scroll);
        }

        self.constrain(extent);
    }

    /// Advance the automatic orbit by `dt` seconds.
    pub fn update(&mut self, dt: f32, extent: [f32; 3]) {
        if self.auto_orbit {
            self.yaw += self.orbit_speed * dt;
        }

        self.yaw = self.yaw.rem_euclid(std::f32::consts::TAU);
        self.constrain(extent);
        self.arm = if self.arm > 0.0 {
            self.arm + (self.arm_limit - self.arm) * (1.0 - (-6.0 * dt).exp())
        } else {
            self.arm_limit
        };
    }

    /// Replace the neighbours the eye stays out of: boxes as (min x, min z, max x, max z,
    /// height) in metres. The tower itself is handled by [`Self::constrain`].
    pub fn set_obstacles(&mut self, obstacles: impl IntoIterator<Item = [f32; 5]>) {
        self.obstacles.clear();
        self.obstacles.extend(obstacles);
    }

    /// Keep the eye outside the tower and above the ground, and in front of any neighbour
    /// between it and the tower.
    pub fn constrain(&mut self, extent: [f32; 3]) {
        self.pitch = self.pitch.clamp(-1.2, 1.45);
        self.target_height = self.target_height.clamp(0.0, extent[2] + 5.0);
        self.distance = self.distance.clamp(3.0, 400.0);

        // The eye must sit outside the circle around the tower's footprint...
        let reach = extent[0].hypot(extent[1]) + WALL_CLEARANCE;
        let above_roof = self.eye()[1] > extent[2] + WALL_CLEARANCE;
        if !above_roof {
            self.distance = self.distance.max(reach / self.pitch.cos().max(0.05));
        }

        // ...and above the ground.
        let lowest = (MIN_EYE_HEIGHT - self.target_height) / self.distance;
        self.pitch = self.pitch.max(lowest.clamp(-1.0, 1.0).asin());

        self.arm_limit = self.distance;
        let dir = self.direction();
        let from = self.target();
        for b in &self.obstacles {
            let c = WALL_CLEARANCE;
            let lo = [b[0] - c, -1.0, b[1] - c];
            let hi = [b[2] + c, b[4] + c, b[3] + c];
            if let Some(t) = ray_enters_box(from, dir, lo, hi) {
                self.arm_limit = self.arm_limit.min(t.max(3.0));
            }
        }

        // Zooming in takes effect at once; only neighbours ease the arm in.
        self.arm = self.arm.min(self.distance);
    }

    /// Unit vector from the look-at point towards the eye.
    fn direction(&self) -> [f32; 3] {
        let (sy, cy) = self.yaw.sin_cos();
        let (sp, cp) = self.pitch.sin_cos();
        [cp * sy, sp, cp * cy]
    }

    /// The eye position in world space, in metres.
    #[must_use]
    pub fn eye(&self) -> [f32; 3] {
        let d = self.direction();
        let arm = if self.arm > 0.0 {
            self.arm
        } else {
            self.distance
        };

        [
            d[0] * arm,
            (self.target_height + d[1] * arm).max(MIN_EYE_HEIGHT),
            d[2] * arm,
        ]
    }

    /// The look-at point on the tower's axis.
    #[must_use]
    pub fn target(&self) -> [f32; 3] {
        [0.0, self.target_height, 0.0]
    }

    /// Write this view into the toolkit camera, keeping its aspect ratio.
    pub fn apply(&self, cam: &mut Camera3D) {
        cam.eye = self.eye();
        cam.target = self.target();
        cam.up = [0.0, 1.0, 0.0];
        cam.fov_y = self.fov_deg.to_radians();
        cam.near = 0.1;
        cam.far = 2000.0;
    }

    /// Unit forward, right and up vectors of the view, for rays through each pixel.
    #[must_use]
    pub fn basis(&self) -> [[f32; 3]; 3] {
        let forward = normalize(sub(self.target(), self.eye()));
        let right = normalize(cross(forward, [0.0, 1.0, 0.0]));
        let up = cross(right, forward);
        [forward, right, up]
    }
}

/// Distance along the unit ray `from` + t `dir` where it enters the box [`lo`, `hi`], if it
/// does at a positive distance. A ray starting inside reports nothing.
fn ray_enters_box(from: [f32; 3], dir: [f32; 3], lo: [f32; 3], hi: [f32; 3]) -> Option<f32> {
    let mut near = f32::NEG_INFINITY;
    let mut far = f32::INFINITY;
    for i in 0..3 {
        if dir[i].abs() < 1e-6 {
            if from[i] < lo[i] || from[i] > hi[i] {
                return None;
            }

            continue;
        }

        let a = (lo[i] - from[i]) / dir[i];
        let b = (hi[i] - from[i]) / dir[i];
        near = near.max(a.min(b));
        far = far.min(a.max(b));
    }

    (near <= far && near > 0.0).then_some(near)
}

/// `a - b`.
fn sub(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

/// The cross product `a x b`.
fn cross(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    ]
}

/// `v` scaled to unit length. `v` must not be zero.
fn normalize(v: [f32; 3]) -> [f32; 3] {
    let len = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
    [v[0] / len, v[1] / len, v[2] / len]
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tower used by the tests: 12.6 x 9 m footprint halves, 32 m tall.
    const EXTENT: [f32; 3] = [12.6, 9.0, 32.0];

    /// No preset and no amount of zooming puts the eye inside the tower or under the ground.
    #[test]
    fn eye_stays_outside_and_above() {
        for preset in Preset::ALL {
            let mut cam = OrbitCamera::default();
            cam.apply_preset(preset, EXTENT);
            cam.distance = 0.0;
            cam.pitch = -1.0;
            cam.constrain(EXTENT);

            let eye = cam.eye();
            let inside = eye[0].abs() < EXTENT[0] && eye[2].abs() < EXTENT[1] && eye[1] < EXTENT[2];
            assert!(!inside, "{preset:?} eye {eye:?} is inside the tower");
            assert!(
                eye[1] >= MIN_EYE_HEIGHT - 1e-3,
                "{preset:?} eye {eye:?} is underground"
            );
        }
    }

    /// A neighbour between the tower and the eye pulls the eye in front of it, and letting
    /// go of it restores the chosen distance.
    #[test]
    fn neighbours_shorten_the_arm() {
        let mut cam = OrbitCamera {
            yaw: 0.0,
            pitch: 0.0,
            distance: 80.0,
            auto_orbit: false,
            ..OrbitCamera::default()
        };
        let settle = |cam: &mut OrbitCamera| {
            for _ in 0..200 {
                cam.update(0.05, EXTENT);
            }
        };
        cam.set_obstacles([[-10.0, 40.0, 10.0, 60.0, 30.0]]);
        settle(&mut cam);
        let eye = cam.eye();
        assert!(
            eye[2] < 40.0 - WALL_CLEARANCE + 1e-3,
            "eye {eye:?} is inside the neighbour"
        );

        cam.set_obstacles([]);
        settle(&mut cam);
        assert!((cam.eye()[2] - 80.0).abs() < 1e-3);
    }

    /// The basis is orthonormal and looks at the target.
    #[test]
    fn basis_is_orthonormal() {
        let [f, r, u] = OrbitCamera::default().basis();
        let dot = |a: [f32; 3], b: [f32; 3]| a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
        assert!(dot(f, r).abs() < 1e-5 && dot(f, u).abs() < 1e-5 && dot(r, u).abs() < 1e-5);
        assert!((dot(u, u) - 1.0).abs() < 1e-5);
        assert!(u[1] > 0.0);
    }
}
