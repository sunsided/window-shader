//! The brick facade texture, generated on the CPU at start-up: running-bond bricks in varied
//! reds and browns with a few dark clinkers, in light mortar, plus its mip chain.
//!
//! One tile covers [`TILE_METRES`] of wall on a side; the building shader repeats it. The
//! window openings are not part of the texture: they still come from the authored window
//! layout, so the texture is only a material.

/// Texels along each side of the largest mip level.
pub const SIZE: u32 = 512;

/// Wall covered by one tile of the texture, in metres on a side: ten bricks across and thirty
/// courses up. The shader's `BRICK_TILE` must match.
#[cfg(test)]
const TILE_METRES: f32 = 2.43;

/// Bricks per course across the tile.
const BRICKS: u32 = 10;

/// Courses up the tile.
const COURSES: u32 = 30;

/// Mortar joint width as a fraction of a course height.
const JOINT: f32 = 0.14;

/// The largest level as sRGB8 RGBA texels, row by row.
#[must_use]
pub fn texels() -> Vec<[u8; 4]> {
    let mut out = Vec::with_capacity((SIZE * SIZE) as usize);
    for y in 0..SIZE {
        for x in 0..SIZE {
            out.push(texel(x, y));
        }
    }

    out
}

/// The colour at texel (`x`, `y`) of the largest level.
#[expect(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "texel coordinates and counts are small and non-negative"
)]
fn texel(x: u32, y: u32) -> [u8; 4] {
    let course_h = SIZE as f32 / COURSES as f32;
    let brick_w = SIZE as f32 / BRICKS as f32;
    let fy = y as f32 / course_h;
    let course = fy.floor() as u32;
    // Running bond: every other course shifts by half a brick.
    let shift = if course % 2 == 1 { brick_w * 0.5 } else { 0.0 };
    let fx = ((x as f32 + shift) / brick_w).rem_euclid(BRICKS as f32);
    let brick = fx.floor() as u32;

    let joint_y = fy.fract().min(1.0 - fy.fract());
    let joint_x = fx.fract().min(1.0 - fx.fract()) * brick_w / course_h;
    let grain = hash(x, y, 3) * 0.08 - 0.04;
    if joint_y < JOINT * 0.5 || joint_x < JOINT * 0.5 {
        let mortar = 0.74 + grain;
        return srgb([mortar, mortar * 0.98, mortar * 0.94]);
    }

    let pick = hash(brick, course, 1);
    let tone = 0.85 + 0.3 * hash(brick, course, 2);
    let base = if pick < 0.08 {
        // Clinker: a dark, glazed brick.
        [0.22, 0.12, 0.09]
    } else if pick < 0.35 {
        [0.58, 0.30, 0.18]
    } else if pick < 0.7 {
        [0.66, 0.27, 0.17]
    } else {
        [0.52, 0.24, 0.16]
    };

    srgb(base.map(|c| (c * tone + grain * 0.5).clamp(0.0, 1.0)))
}

/// Halve a level of side `size` by averaging 2x2 blocks.
#[must_use]
pub fn downsample(level: &[[u8; 4]], size: u32) -> Vec<[u8; 4]> {
    let half = size / 2;
    let mut out = Vec::with_capacity((half * half) as usize);
    for y in 0..half {
        for x in 0..half {
            let at = |dx: u32, dy: u32| level[((y * 2 + dy) * size + x * 2 + dx) as usize];
            let block = [at(0, 0), at(1, 0), at(0, 1), at(1, 1)];
            let mut px = [0u8; 4];
            for (c, out) in px.iter_mut().enumerate() {
                let sum: u32 = block.iter().map(|p| u32::from(p[c])).sum();
                *out = u8::try_from((sum + 2) / 4).expect("an average of bytes fits a byte");
            }

            out.push(px);
        }
    }

    out
}

/// A linear colour in `[0, 1]` as an opaque sRGB8 texel.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "the value is clamped to [0, 255.5) first"
)]
fn srgb(c: [f32; 3]) -> [u8; 4] {
    let encode = |v: f32| {
        let s = if v <= 0.003_130_8 {
            v * 12.92
        } else {
            1.055 * v.powf(1.0 / 2.4) - 0.055
        };
        (s.clamp(0.0, 1.0) * 255.0 + 0.5) as u8
    };

    [encode(c[0]), encode(c[1]), encode(c[2]), 255]
}

/// A uniform number in `[0, 1)` from three integers.
#[expect(clippy::cast_precision_loss, reason = "24 bits, exact in f32")]
fn hash(a: u32, b: u32, c: u32) -> f32 {
    let mut h =
        a.wrapping_mul(0x9E37_79B1) ^ b.wrapping_mul(0x85EB_CA77) ^ c.wrapping_mul(0xC2B2_AE3D);
    h ^= h >> 15;
    h = h.wrapping_mul(0x2C1B_3C6D);
    h ^= h >> 12;
    h = h.wrapping_mul(0x297A_2D39);
    h ^= h >> 15;

    (h >> 8) as f32 / 16_777_216.0
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shader repeats the texture at the size it was drawn for.
    #[test]
    fn shader_tiles_at_the_same_size() {
        let line = format!("const BRICK_TILE: f32 = {TILE_METRES};");
        assert!(
            super::super::SHADER.contains(&line),
            "scene.wgsl lacks `{line}`"
        );
    }

    /// The texture has mortar and brick, and the mip chain halves down to one texel.
    #[test]
    fn bricks_and_mortar_down_to_one_texel() {
        let top = texels();
        assert_eq!(top.len(), (SIZE * SIZE) as usize);
        let light = top.iter().filter(|p| p[0] > 200).count();
        let red = top
            .iter()
            .filter(|p| p[0] > p[2].saturating_add(40))
            .count();
        assert!(light > top.len() / 20, "too little mortar");
        assert!(red > top.len() / 2, "too few bricks");

        let mut size = SIZE;
        let mut level = top;
        while size > 1 {
            level = downsample(&level, size);
            size /= 2;
            assert_eq!(level.len(), (size * size) as usize);
        }
    }
}
