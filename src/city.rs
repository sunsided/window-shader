//! The city block: the tower the panel edits in the middle, and with
//! [`Settings::city`] eight neighbours around it across the streets, each with its own
//! size, storeys, style and tenants.
//!
//! Buildings sit on a 3x3 grid. Every building in a grid column shares its width and every
//! building in a grid row its depth, so whatever the random sizes, the streets between them
//! stay [`STREET`] wide and nothing overlaps.

use crate::settings::{CELL_HEIGHT, CELL_WIDTH, Settings, WindowStyle, cells, ground_height};

/// Most buildings drawn at once: the tower and its eight neighbours.
pub const MAX_BUILDINGS: usize = 9;

/// Width of the streets between buildings, in metres.
const STREET: f32 = 24.0;

/// One building of the block.
#[derive(Clone, Debug, PartialEq)]
pub struct Building {
    /// Centre of the footprint on the ground (x, z), in metres.
    pub centre: [f32; 2],
    /// Half the footprint along x and z, in metres; whole window cells.
    pub half: [f32; 2],
    /// Storeys, at least 1.
    pub floors: u32,
    /// Height of the ground storey in metres; the others are [`CELL_HEIGHT`].
    pub ground: f32,
    /// Seeds the rooms, tenants and plaster colour.
    pub seed: u32,
    /// Window shape and facade.
    pub style: WindowStyle,
    /// Chance that a 2x2 block of the floor plan merges into larger rooms.
    pub open_plan: f32,
    /// Shops on the ground floor.
    pub shops: bool,
    /// Fraction of upper windows with a balcony.
    pub balconies: f32,
}

impl Building {
    /// Height of the roof above the ground, in metres.
    #[must_use]
    pub fn height(&self) -> f32 {
        self.ground + (cells(self.floors) - 1.0) * CELL_HEIGHT
    }
}

/// The buildings to draw for `s`: the tower first, then its neighbours when
/// [`Settings::city`] is on. Never more than [`MAX_BUILDINGS`].
#[must_use]
pub fn layout(s: &Settings) -> Vec<Building> {
    let [hw, hd, _] = s.building_extent();
    let tower = Building {
        centre: [0.0, 0.0],
        half: [hw, hd],
        floors: s.floors.max(1),
        ground: ground_height(s.window_style, s.shops),
        seed: s.seed,
        style: s.window_style,
        open_plan: s.open_plan,
        shops: s.shops,
        balconies: s.balconies,
    };
    let mut out = vec![tower];
    if !s.city {
        return out;
    }

    // Half widths of the grid columns and half depths of the rows; index 1 is the tower's.
    let mut rng = Rng(u64::from(s.seed) ^ 0x5EED_C17E);
    let columns = [half_cells(rng.range(3, 7)), hw, half_cells(rng.range(3, 7))];
    let rows = [half_cells(rng.range(3, 6)), hd, half_cells(rng.range(3, 6))];
    let offset = |i: usize, sizes: &[f32; 3]| match i {
        0 => -(sizes[1] + STREET + sizes[0]),
        2 => sizes[1] + STREET + sizes[2],
        _ => 0.0,
    };

    for row in 0..3 {
        for column in 0..3 {
            if row == 1 && column == 1 {
                continue;
            }

            let style = WindowStyle::ALL[rng.range(0, 4) as usize];
            let shops = s.shops && rng.range(0, 2) != 0;
            out.push(Building {
                centre: [offset(column, &columns), offset(row, &rows)],
                half: [columns[column], rows[row]],
                floors: rng.range(4, 14),
                ground: ground_height(style, shops),
                seed: s.seed.wrapping_mul(31).wrapping_add(rng.range(1, 1 << 20)),
                style,
                open_plan: s.open_plan,
                shops,
                balconies: s.balconies,
            });
        }
    }

    out
}

/// Half the length of `n` window cells, in metres.
fn half_cells(n: u32) -> f32 {
    cells(n) * CELL_WIDTH * 0.5
}

/// A tiny deterministic generator (`SplitMix64`), so a seed always builds the same block.
struct Rng(u64);

impl Rng {
    /// The next 64 random bits.
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// A uniform integer in `lo..=hi`.
    fn range(&mut self, lo: u32, hi: u32) -> u32 {
        let span = u64::from(hi - lo) + 1;
        let pick = u32::try_from(self.next() % span).expect("span fits in u32");

        lo + pick
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Footprints never overlap and keep at least a street between them, for many seeds and
    /// tower sizes.
    #[test]
    fn buildings_keep_their_streets() {
        for seed in 0..200 {
            let s = Settings {
                seed,
                columns_x: 1 + seed % 16,
                columns_z: 1 + (seed / 3) % 16,
                ..Settings::default()
            };
            let city = layout(&s);
            assert_eq!(city.len(), MAX_BUILDINGS);
            for (i, a) in city.iter().enumerate() {
                for b in &city[i + 1..] {
                    let gap_x = (a.centre[0] - b.centre[0]).abs() - a.half[0] - b.half[0];
                    let gap_z = (a.centre[1] - b.centre[1]).abs() - a.half[1] - b.half[1];
                    assert!(
                        gap_x.max(gap_z) >= STREET - 1e-3,
                        "seed {seed}: {a:?} {b:?}"
                    );
                }
            }
        }
    }

    /// Without the city only the tower is drawn, and the same seed builds the same block.
    #[test]
    fn layout_is_deterministic() {
        let s = Settings::default();
        assert_eq!(layout(&s), layout(&s));
        let alone = Settings {
            city: false,
            ..Settings::default()
        };
        assert_eq!(layout(&alone).len(), 1);
    }
}
